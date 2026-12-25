"""Publish completed Health days to Git as HealthLog rows and raw exports.

health_import.py decides what the files say. This wrapper gives it a clean
private checkout, checks which files it changed, and pushes without force.
Runs unattended on Skiros. Prints result codes and line counts only.
"""
import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from zoneinfo import ZoneInfo

PIN = Path("/etc/health-log/installation-id")
SOURCE = Path("/srv/automation-server/data/health")
ROOT = Path("/var/lib/health-log")
REMOTE = "git@github.com:andreyvit/me.git"
BRANCH = "main"
GENERATOR = Path(__file__).resolve().with_name("health_import.py")

DAY = re.compile(r"HealthAutoExport-([0-9]{4}-[0-9]{2}-[0-9]{2})\.json")
LOG = re.compile(r"Logs/HealthLog-([0-9]{4}-(?:0[1-9]|1[0-2]))\.md")
RAW = re.compile(r"Archive/Health/([0-9]{4})/(HealthAutoExport-(\1-[0-9]{2}-[0-9]{2})\.json)")
FIRST_DAY = "2026-12-17"  # Earlier days belong to LifeBase and the old exporter.
MAX_BYTES = 16 << 20  # Same ceiling as the upload endpoint.
ATTEMPTS = 5
STALE_DAYS = 3
CONFLICT = 3

GIT_ENV = {
    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
    "HOME": str(Path.home()),
    "LC_ALL": "C",
    "GIT_TERMINAL_PROMPT": "0",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_SSH_COMMAND": "ssh -oBatchMode=yes -oStrictHostKeyChecking=yes -oConnectTimeout=15",
}


class Failure(Exception):
    """A short code that is safe to log."""


class PushRace(Exception):
    pass


def git(repo, *args, code="git"):
    try:
        return subprocess.run(["git", "-C", str(repo), "-c", "core.hooksPath=" + os.devnull,
                               "-c", "gc.autoDetach=false", "-c", "maintenance.autoDetach=false", *args],
                              env=GIT_ENV, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=120, check=True).stdout.decode()
    except (OSError, subprocess.SubprocessError):
        raise Failure(code) from None


def write_json(path, value):
    fd, name = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(value, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(name, path)
    except BaseException:
        Path(name).unlink(missing_ok=True)
        raise


def private_dir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise Failure("configuration")
    return path


def selected_source(source, pin):
    # Use only the phone in the pin file. Never pick one by scanning uploads.
    try:
        device = pin.read_text().strip().lower()
        if str(uuid.UUID(device)) != device:
            raise ValueError
    except (OSError, ValueError):
        raise Failure("configuration") from None
    return source / device


def read_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or not 0 < st.st_size <= MAX_BYTES:
            raise ValueError
        raw = f.read(st.st_size + 1)
        if len(raw) != st.st_size:
            raise ValueError
        return raw


def read_day(raw, day):
    """Return whether the day is complete and its time zone, or None for a bad export."""
    try:
        doc = json.loads(raw)
        if doc["day"] != day or type(doc["dayComplete"]) is not bool:
            return None
        return doc["dayComplete"], ZoneInfo(doc["timeZone"])
    except Exception:  # Untrusted JSON. The generator reports the bad day.
        return None


def survey(folder, now):
    """Return the last day to publish and the newest complete day."""
    try:
        days = sorted((m[1] for m in map(DAY.fullmatch, os.listdir(folder)) if m), reverse=True)
    except OSError:
        days = []
    zone = complete = None
    for day in days:
        try:
            found = read_day(read_file(folder / ("HealthAutoExport-" + day + ".json")), day)
        except (OSError, ValueError):
            continue
        if found:
            zone = zone or found[1]
            if found[0]:
                complete = dt.date.fromisoformat(day)
                break
    if zone is None:
        raise Failure("no_matching_phone")
    return now.astimezone(zone).date() - dt.timedelta(days=1), complete


def freeze(folder, root, through):
    """Copy the days in scope, so an upload during the run cannot mix two versions."""
    shutil.rmtree(root / "source", ignore_errors=True)
    copy = root / "source" / folder.name  # The generator checks the phone in the folder name.
    copy.mkdir(mode=0o700, parents=True)
    try:
        for name in sorted(os.listdir(folder)):
            match = DAY.fullmatch(name)
            if match and FIRST_DAY <= match[1] <= through:
                (copy / name).write_bytes(read_file(folder / name))
    except (OSError, ValueError):
        raise Failure("source") from None
    return copy


class Sync:
    def __init__(self, root, remote, folder, generator, through):
        self.root, self.repo = root, root / "repo"
        self.state = private_dir(root / "ownership")
        self.pending = root / "pending.json"
        self.remote, self.folder, self.generator = remote, folder, generator
        self.through = through

    def prepare(self):
        if not self.repo.exists() and not self.repo.is_symlink():
            new = self.root / "repo.new"
            shutil.rmtree(new, ignore_errors=True)
            git(self.root, "clone", "--quiet", "--no-tags", "--single-branch", "--no-checkout",
                "--branch", BRANCH, "--", self.remote, str(new), code="fetch")
            git(new, "config", "healthlog.private", "true")
            new.rename(self.repo)
        # The steps below discard local changes. Only ever do that to our own clone.
        if (self.repo.is_symlink() or not (self.repo / ".git").is_dir()
                or git(self.repo, "config", "--local", "--get", "healthlog.private", code="configuration").strip() != "true"
                or git(self.repo, "remote", "get-url", "origin", code="configuration").strip() != self.remote):
            raise Failure("configuration")
        for lock in (self.repo / ".git").rglob("*.lock"):
            lock.unlink()  # A killed run left it. Our own lock proves no Git is running here.

    def fetch(self):
        git(self.repo, "fetch", "--quiet", "--no-tags", "origin",
            "+refs/heads/{0}:refs/remotes/origin/{0}".format(BRANCH), code="fetch")
        return git(self.repo, "rev-parse", "refs/remotes/origin/" + BRANCH).strip()

    def checkout(self, commit):
        git(self.repo, "checkout", "--quiet", "--force", "--detach", commit)
        git(self.repo, "clean", "-ffdxq")

    def landed(self, commit):
        # A missing commit is not an ancestor either.
        try:
            git(self.repo, "merge-base", "--is-ancestor", commit, "refs/remotes/origin/" + BRANCH)
            return True
        except Failure:
            return False

    def generate(self, through, confirm=False):
        command = [sys.executable, "-B", str(self.generator), "--source-dir", str(self.folder),
                   "--repo", str(self.repo), "--state-dir", str(self.state), "--through", through]
        try:
            result = subprocess.run(command + ["--confirm"] * confirm, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300).returncode
        except (OSError, subprocess.SubprocessError):
            result = None
        if result == CONFLICT:
            raise Failure("conflict")
        if result != 0:
            raise Failure("confirm" if confirm else "generator")

    def recover(self, live):
        """Finish a run that stopped between its push and its confirmation."""
        try:
            pending = json.loads(self.pending.read_text())
            commit, through = pending["commit"], pending["through"]
        except FileNotFoundError:
            return
        except (OSError, ValueError, KeyError, TypeError):
            raise Failure("configuration") from None
        if self.landed(commit):
            # Later edits by people must not be recorded as ours.
            self.checkout(commit)
            self.generate(through, confirm=True)
        if live:
            self.pending.unlink()

    def raw_blob(self, name, day):
        """Return the Git object ID the archived copy of this export must have."""
        try:
            raw = (self.folder / name).read_bytes()
        except OSError:
            raise Failure("unexpected_change") from None
        found = read_day(raw, day)
        if not found or not found[0]:
            raise Failure("unexpected_change")
        return hashlib.sha1(b"blob %d\0" % len(raw) + raw).hexdigest()

    def changes(self):
        """Stage the generated files. Return the counts of logs, raw exports and log lines."""
        logs, raws = [], {}
        first, last = FIRST_DAY[:7], self.through[:7]
        for entry in git(self.repo, "status", "--porcelain", "-z", "--no-renames",
                         "--untracked-files=all", "--ignored").split("\0")[:-1]:
            kind, path = entry[:2], entry[3:]
            log, raw = LOG.fullmatch(path), RAW.fullmatch(path)
            if kind not in (" M", "??"):
                raise Failure("unexpected_change")
            if log and first <= log[1] <= last:
                logs.append(path)
            elif raw and FIRST_DAY <= raw[3] <= self.through:
                raws[path] = self.raw_blob(raw[2], raw[3])
            else:
                raise Failure("unexpected_change")
            st = os.lstat(self.repo / path)
            if not stat.S_ISREG(st.st_mode) or st.st_mode & 0o111 or st.st_nlink != 1:
                raise Failure("unexpected_change")
        if not logs and not raws:
            return 0, 0, 0, 0
        git(self.repo, "add", "--", *logs, *raws)
        # Check what Git will store. Attributes could rewrite the bytes on the way in.
        staged = {}
        for entry in git(self.repo, "ls-files", "--stage", "-z", "--", *logs, *raws).split("\0")[:-1]:
            info, path = entry.split("\t", 1)
            mode, blob, _ = info.split(" ")
            if mode != "100644":
                raise Failure("unexpected_change")
            staged[path] = blob
        if staged.keys() != {*logs, *raws} or any(staged[path] != blob for path, blob in raws.items()):
            raise Failure("unexpected_change")
        added = removed = 0
        # Raw exports are one line of any length. Line counts only protect the logs.
        for line in (git(self.repo, "diff", "--cached", "--numstat", "--no-renames", "--", *logs).splitlines()
                     if logs else []):
            plus, minus, _ = line.split("\t", 2)
            # A correction replaces a line. Nothing here should ever shorten a log.
            if "-" in (plus, minus) or int(minus) > int(plus):
                raise Failure("unexpected_change")
            added, removed = added + int(plus), removed + int(minus)
        return len(logs), len(raws), added, removed

    def push(self, base):
        git(self.repo, "-c", "user.name=Automation HealthLog", "-c", "user.email=health-log@skiros.invalid",
            "-c", "commit.gpgSign=false", "commit", "--quiet", "--no-verify", "-m", "Update Health days")
        commit = git(self.repo, "rev-parse", "HEAD").strip()
        write_json(self.pending, {"commit": commit, "through": self.through})
        try:
            git(self.repo, "push", "--quiet", "--no-verify", "origin", commit + ":refs/heads/" + BRANCH, code="push")
        except Failure:
            # The connection can drop after GitHub accepts a push. Ask before trying again.
            # Unless someone else pushed first, leave the pending record for the next run.
            head = self.fetch()
            if self.landed(commit):
                return
            if head != base:
                self.pending.unlink()
                raise PushRace from None
            raise

    def run(self, live):
        self.prepare()
        self.fetch()
        if not live:
            # Keep the live ownership and plan. A dry run confirms and replaces only this copy.
            copy = self.root / "ownership.dry-run"
            shutil.rmtree(copy, ignore_errors=True)
            shutil.copytree(self.state, copy)
            self.state = copy
        self.recover(live)
        for attempt in range(ATTEMPTS):
            if attempt:
                time.sleep(attempt)
            base = self.fetch()
            self.checkout(base)
            self.generate(self.through)
            counts = self.changes()
            if not live:
                self.checkout(base)
                shutil.rmtree(self.state)
                return counts
            if any(counts):
                try:
                    self.push(base)
                except PushRace:
                    continue
            self.generate(self.through, confirm=True)
            self.pending.unlink(missing_ok=True)
            return counts
        raise Failure("push_race")


def sync(live, root=ROOT, source=SOURCE, pin=PIN, remote=REMOTE, generator=GENERATOR, now=None):
    """Run once. Return an exit code."""
    now = now or dt.datetime.now(dt.timezone.utc)
    os.umask(0o077)
    try:
        private_dir(root)
        lock = os.open(root / "lock", os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)
    except (OSError, Failure):
        print("result=configuration")
        return 1
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print("result=busy")
            return 0
        counts, error = None, None
        try:
            folder = selected_source(source, pin)
            through, complete = survey(folder, now)
            frozen = freeze(folder, root, through.isoformat())
            counts = Sync(root, remote, frozen, generator, through.isoformat()).run(live)
            # Everything available was published. Still report a phone that stopped uploading.
            if complete is None or (through - complete).days >= STALE_DAYS:
                error = "stale_source"
        except Failure as failure:
            error = str(failure)
        except Exception:  # Details may contain private data.
            error = "internal"
        shutil.rmtree(root / "source", ignore_errors=True)
        if live:
            record(root / "status.json", now, error, any(counts or ()))
        summary = "logs={} raw={} added={} removed={}".format(*counts) if counts else None
        print(" ".join(filter(None, ["result=" + (error or ("ok" if live else "dry_run")), summary])))
        return CONFLICT if error == "conflict" else int(bool(error))
    finally:
        os.close(lock)


def record(path, now, error, changed):
    try:
        status = json.loads(path.read_text())
    except (OSError, ValueError):
        status = {}
    stamp = now.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    write_json(path, {"lastAttempt": stamp, "error": error,
                      "lastSuccess": status.get("lastSuccess") if error else stamp,
                      "lastChange": stamp if changed else status.get("lastChange")})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Publish completed Health days to HealthLog.")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true", help="generate and check, then discard")
    mode.add_argument("--push", action="store_true", help="commit and push to the live repository")
    sys.exit(sync(parser.parse_args().push))
