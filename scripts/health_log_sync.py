"""Publish completed Health days to the monthly HealthLog files in Git.

health_import.py decides what the files say. This wrapper gives it a clean
private checkout, checks which files it changed, and pushes without force.
Runs unattended on Skiros. Prints result codes and line counts only.
"""
import argparse
import datetime as dt
import fcntl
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


def read_day(path):
    try:
        with path.open("rb") as f:
            st = os.fstat(f.fileno())
            if path.is_symlink() or not stat.S_ISREG(st.st_mode) or not 0 < st.st_size <= MAX_BYTES:
                raise ValueError
            doc = json.loads(f.read(MAX_BYTES))
        return doc["dayComplete"] is True, ZoneInfo(doc["timeZone"])
    except Exception:  # Untrusted JSON. The generator reports the bad day.
        return None


def survey(folder, now):
    """Return the last day to log, months that may change, and the newest complete day."""
    try:
        days = sorted((m[1] for m in map(DAY.fullmatch, os.listdir(folder)) if m), reverse=True)
    except OSError:
        days = []
    zone = complete = None
    for day in days:
        found = read_day(folder / ("HealthAutoExport-" + day + ".json"))
        if found:
            zone = zone or found[1]
            if found[0]:
                complete = dt.date.fromisoformat(day)
                break
    if zone is None:
        raise Failure("no_matching_phone")
    through = now.astimezone(zone).date() - dt.timedelta(days=1)
    return through, {day[:7] for day in days}, complete


class Sync:
    def __init__(self, root, remote, folder, generator, through, months):
        self.root, self.repo = root, root / "repo"
        self.state = private_dir(root / "ownership")
        self.pending = root / "pending.json"
        self.remote, self.folder, self.generator = remote, folder, generator
        self.through, self.months = through, months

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

    def recover(self):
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
        self.pending.unlink()

    def changes(self):
        """Stage the generated files. Return their paths and line counts."""
        paths = []
        for entry in git(self.repo, "status", "--porcelain", "-z", "--no-renames",
                         "--untracked-files=all", "--ignored").split("\0")[:-1]:
            kind, path = entry[:2], entry[3:]
            match = LOG.fullmatch(path)
            if kind not in (" M", "??") or not match or match[1] not in self.months:
                raise Failure("unexpected_change")
            st = os.lstat(self.repo / path)
            if not stat.S_ISREG(st.st_mode) or st.st_mode & 0o111 or st.st_nlink != 1:
                raise Failure("unexpected_change")
            paths.append(path)
        if not paths:
            return [], 0, 0
        git(self.repo, "add", "--", *paths)
        added = removed = 0
        for line in git(self.repo, "diff", "--cached", "--numstat", "--no-renames").splitlines():
            plus, minus, _ = line.split("\t", 2)
            # A correction replaces a line. Nothing here should ever shorten a log.
            if "-" in (plus, minus) or int(minus) > int(plus):
                raise Failure("unexpected_change")
            added, removed = added + int(plus), removed + int(minus)
        return paths, added, removed

    def push(self, base):
        git(self.repo, "-c", "user.name=Automation HealthLog", "-c", "user.email=health-log@skiros.invalid",
            "-c", "commit.gpgSign=false", "commit", "--quiet", "--no-verify", "-m", "Update Health log")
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
        if live:
            self.recover()
        else:
            # The generator saves its plan here. Keep the live plan for recovery.
            copy = self.root / "ownership.dry-run"
            shutil.rmtree(copy, ignore_errors=True)
            shutil.copytree(self.state, copy)
            self.state = copy
        for attempt in range(ATTEMPTS):
            if attempt:
                time.sleep(attempt)
            base = self.fetch()
            self.checkout(base)
            self.generate(self.through)
            paths, added, removed = self.changes()
            if not live:
                self.checkout(base)
                shutil.rmtree(self.state)
                return paths, added, removed
            if paths:
                try:
                    self.push(base)
                except PushRace:
                    continue
            self.generate(self.through, confirm=True)
            self.pending.unlink(missing_ok=True)
            return paths, added, removed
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
            through, months, complete = survey(folder, now)
            paths, added, removed = Sync(root, remote, folder, generator, through.isoformat(), months).run(live)
            counts = "files={} added={} removed={}".format(len(paths), added, removed)
            # Everything available was published. Still report a phone that stopped uploading.
            if complete is None or (through - complete).days >= STALE_DAYS:
                error = "stale_source"
        except Failure as failure:
            error = str(failure)
        except Exception:  # Details may contain private data.
            error = "internal"
        if live:
            record(root / "status.json", now, error, bool(counts and paths))
        print(" ".join(filter(None, ["result=" + (error or ("ok" if live else "dry_run")), counts])))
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
