"""Synthetic tests for the HealthLog wrapper. Local repositories only."""
import contextlib
import datetime as dt
import fcntl
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

import health_log_sync as wrapper

DEVICE = "00000000-0000-4000-8000-000000000001"
NOW = dt.datetime(2026, 12, 26, 6, tzinfo=dt.timezone.utc)
LOG = "Logs/HealthLog-2026-12.md"
HUMAN = "- 2026-12-22 23:59 Tue - steps 5, stand 1 h, exercise 0 min, active energy 9 kcal\n"


def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), "-c", "user.name=Person", "-c", "user.email=p@example.invalid",
                           "-c", "commit.gpgSign=false", *args], env=wrapper.GIT_ENV, check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout.decode()


class SyncTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.remote, self.person = self.tmp / "remote.git", self.tmp / "person"
        git(self.tmp, "init", "--quiet", "--bare", "--initial-branch=main", str(self.remote))
        git(self.tmp, "clone", "--quiet", str(self.remote), str(self.person))
        self.edit({LOG: HUMAN, "Notes.md": "mine\n", "Logs/HealthLog-2026-12-brief.md": "brief\n",
                   ".gitignore": "/Generated/\n"})
        self.source = self.tmp / "health"
        (self.source / DEVICE).mkdir(parents=True)
        self.pin = self.tmp / "pin"
        self.pin.write_text(DEVICE + "\n")
        self.root = self.tmp / "root"
        for day in (22, 23, 24, 25):
            self.export(day, 980 + day)
        self.export(26, 77777, complete=False)
        patch = mock.patch.object(wrapper.time, "sleep")
        patch.start()
        self.addCleanup(patch.stop)

    def edit(self, files):
        git(self.person, "fetch", "--quiet")
        if git(self.remote, "for-each-ref"):
            git(self.person, "reset", "--quiet", "--hard", "origin/main")
        for name, text in files.items():
            path = self.person / name
            path.parent.mkdir(exist_ok=True)
            path.write_text(text)
        git(self.person, "add", "-A")
        git(self.person, "commit", "--quiet", "-m", "Person")
        git(self.person, "push", "--quiet", "origin", "HEAD:main")

    def export(self, day, steps, complete=True, revision=5):
        date = dt.date(2026, 12, day)
        doc = {"schemaVersion": 1, "day": str(date), "timeZone": "Asia/Tbilisi", "dayComplete": complete,
               "exportedAt": "2026-12-26T0{}:00:00Z".format(revision),
               "queriedThrough": "2026-12-26T0{}:00:00Z".format(revision),
               "metricLastSampleAt": {"step_count": str(date) + "T12:00:00+04:00"},
               "data": {"metrics": [{"name": "step_count", "units": "count",
                                     "data": [{"date": str(date) + " 12:00:00 +0400", "qty": steps}]}]}}
        (self.source / DEVICE / "HealthAutoExport-{}.json".format(date)).write_text(json.dumps(doc))

    def run_sync(self, live=True, now=NOW, generator=wrapper.GENERATOR):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = wrapper.sync(live, self.root, self.source, self.pin, str(self.remote), generator, now)
        text = out.getvalue()
        self.assertEqual(text.count("\n"), 1)
        for private in (DEVICE, "1003", "steps", str(self.tmp)):
            self.assertNotIn(private, text)
        return code, text.strip()

    def generator(self, body):
        """Wrap the real generator. The body sees argv, args, real() and git()."""
        path = self.tmp / "generator.py"
        path.write_text("""import os, subprocess, sys
from pathlib import Path
argv = sys.argv[1:]
args = dict(zip(argv[::2], argv[1::2]))
repo, confirm = Path(args["--repo"]), "--confirm" in argv
def real():
    code = subprocess.run([sys.executable, "-B", {!r}, *argv]).returncode
    if code: sys.exit(code)
def once(name):
    path = Path({!r}) / name
    if path.exists(): return False
    path.touch()
    return True
""".format(str(wrapper.GENERATOR), str(self.tmp)) + body)
        return path

    def read(self, name=LOG):
        return git(self.remote, "show", "main:" + name)

    def commits(self):
        return int(git(self.remote, "rev-list", "--count", "main"))

    def owned(self):
        path = self.root / "ownership/owned.json"
        return set(json.loads(path.read_text())["days"]) if path.exists() else set()

    def status(self):
        return json.loads((self.root / "status.json").read_text())

    def test_adds_missing_complete_days_then_does_nothing(self):
        self.assertEqual(self.run_sync(), (0, "result=ok files=1 added=3 removed=0"))
        text = self.read()
        self.assertTrue(text.startswith(HUMAN))
        self.assertEqual([line[2:12] for line in text.splitlines()], ["2026-12-%d" % d for d in (22, 23, 24, 25)])
        self.assertNotIn("77777", text)
        self.assertEqual(self.owned(), {"2026-12-23", "2026-12-24", "2026-12-25"})
        self.assertEqual(git(self.remote, "diff", "--name-only", "main~1", "main"), LOG + "\n")
        self.assertEqual(git(self.remote, "log", "-1", "--format=%an|%s|%b", "main").strip(),
                         "Automation HealthLog|Update Health log|")
        self.assertEqual(self.run_sync(), (0, "result=ok files=0 added=0 removed=0"))
        self.assertEqual(self.commits(), 2)
        self.assertEqual(self.status(), {"lastAttempt": "2026-12-26T06:00:00Z", "error": None,
                                         "lastSuccess": "2026-12-26T06:00:00Z", "lastChange": "2026-12-26T06:00:00Z"})
        for path in (self.root, self.root / "repo", self.root / "ownership", self.root / "status.json"):
            self.assertEqual(path.stat().st_mode & 0o077, 0)

    def test_correction_replaces_only_its_row(self):
        self.run_sync()
        self.export(24, 2222, revision=6)
        self.assertEqual(self.run_sync(), (0, "result=ok files=1 added=1 removed=1"))
        self.assertIn("2026-12-24 23:59 Thu - steps 2222,", self.read())
        self.assertTrue(self.read().startswith(HUMAN))

    def test_push_race_regenerates_on_the_new_commit(self):
        generator = self.generator("""real()
if not confirm and once("raced"):
    person = {!r}
    Path(person, "Notes.md").write_text("newer\\n")
    for c in (["commit", "-qam", "Person"], ["push", "-q", "origin", "HEAD:main"]):
        subprocess.run(["git", "-C", person, "-c", "user.name=P", "-c", "user.email=p@example.invalid", *c], check=True)
""".format(str(self.person)))
        self.assertEqual(self.run_sync(generator=generator)[0], 0)
        self.assertEqual(self.read("Notes.md"), "newer\n")
        self.assertEqual(len(self.read().splitlines()), 4)
        self.assertEqual(self.commits(), 3)  # One linear commit from us, nothing overwritten.
        self.assertEqual(len(self.owned()), 3)

    def test_endless_races_stop_without_overwriting(self):
        generator = self.generator("""real()
if not confirm:
    person = {!r}
    with open(person + "/Notes.md", "a") as f: f.write("more\\n")
    for c in (["commit", "-qam", "Person"], ["push", "-q", "origin", "HEAD:main"]):
        subprocess.run(["git", "-C", person, "-c", "user.name=P", "-c", "user.email=p@example.invalid", *c], check=True)
""".format(str(self.person)))
        self.assertEqual(self.run_sync(generator=generator), (1, "result=push_race"))
        self.assertEqual(self.read(), HUMAN)
        self.assertEqual(self.owned(), set())
        self.assertEqual(self.run_sync()[0], 0)

    def test_human_edit_stops_everything_and_is_reported(self):
        self.run_sync()
        edited = self.read().replace("steps 1004", "steps 9")
        self.edit({LOG: edited})
        self.export(25, 4444, revision=6)
        before = self.commits()
        later = NOW + dt.timedelta(hours=1)
        self.assertEqual(self.run_sync(now=later), (3, "result=conflict"))
        self.assertEqual((self.read(), self.commits()), (edited, before))
        self.assertEqual(self.status(), {"lastAttempt": "2026-12-26T07:00:00Z", "error": "conflict",
                                         "lastSuccess": "2026-12-26T06:00:00Z", "lastChange": "2026-12-26T06:00:00Z"})

    def test_interrupted_confirmation_recovers_at_the_pushed_commit(self):
        generator = self.generator('if confirm and once("crashed"): os._exit(9)\nreal()\n')
        self.assertEqual(self.run_sync(generator=generator), (1, "result=confirm"))
        self.assertEqual((self.commits(), self.owned()), (2, set()))
        # Before the next run a person edits a row and the phone corrects another.
        self.edit({LOG: self.read().replace("steps 1003", "steps 9")})
        self.export(24, 2222, revision=6)
        self.assertEqual(self.run_sync(generator=generator), (3, "result=conflict"))
        self.assertEqual(len(self.owned()), 3)
        self.assertFalse((self.root / "pending.json").exists())
        self.assertIn("steps 9,", self.read())
        self.edit({LOG: self.read().replace("steps 9,", "steps 1003,")})
        self.assertEqual(self.run_sync(generator=generator), (0, "result=ok files=1 added=1 removed=1"))

    def test_dry_run_keeps_an_interrupted_confirmation_recoverable(self):
        generator = self.generator('if confirm and once("crashed"): os._exit(9)\nreal()\n')
        self.run_sync(generator=generator)
        self.export(24, 2222, revision=6)
        self.assertEqual(self.run_sync(live=False)[0], 0)
        self.assertEqual(self.run_sync(), (0, "result=ok files=1 added=1 removed=1"))

    def test_push_reported_as_failed_but_accepted(self):
        real = wrapper.git

        def flaky(repo, *args, code="git"):
            result = real(repo, *args, code=code)
            if args[0] == "push":
                raise wrapper.Failure("push")
            return result

        with mock.patch.object(wrapper, "git", flaky):
            self.assertEqual(self.run_sync()[0], 0)
        self.assertEqual((self.commits(), len(self.owned())), (2, 3))

    def test_push_that_lands_after_the_run_gave_up(self):
        real = wrapper.git

        def offline(repo, *args, code="git"):
            if args[0] == "push":
                raise wrapper.Failure("push")
            return real(repo, *args, code=code)

        with mock.patch.object(wrapper, "git", offline):
            self.assertEqual(self.run_sync(), (1, "result=push"))
        self.assertEqual(self.commits(), 1)
        git(self.root / "repo", "push", "--quiet", "origin", "HEAD:main")
        self.assertEqual(self.run_sync(), (0, "result=ok files=0 added=0 removed=0"))
        self.assertEqual((self.commits(), len(self.owned())), (2, 3))

    def test_failed_push_is_retried_next_time(self):
        hook = self.remote / "hooks/pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o755)
        self.assertEqual(self.run_sync(), (1, "result=push"))
        hook.unlink()
        self.assertEqual(self.run_sync()[0], 0)
        self.assertEqual((self.commits(), len(self.owned())), (2, 3))

    def test_dry_run_changes_nothing_outside_its_checkout(self):
        self.assertEqual(self.run_sync(live=False), (0, "result=dry_run files=1 added=3 removed=0"))
        self.assertEqual(self.commits(), 1)
        self.assertEqual(sorted(os.listdir(self.root)), ["lock", "ownership", "repo"])
        self.assertEqual(os.listdir(self.root / "ownership"), [])
        self.assertEqual(git(self.root / "repo", "status", "--porcelain"), "")

    def test_rejects_anything_but_a_monthly_log(self):
        for body in ('(repo / "Notes.md").write_text("x\\n")',
                     '(repo / "New.md").write_text("x\\n")',
                     '(repo / "Generated").mkdir(); (repo / "Generated/health.md").write_text("x\\n")',
                     '(repo / "Logs/HealthLog-2026-12-brief.md").write_text("x\\n")',
                     '(repo / "Logs/HealthLog-2026-11.md").write_text("x\\n")',  # No export from that month.
                     '(repo / "Logs/HealthLog-2026-12.md").unlink()',
                     '(repo / "Logs/HealthLog-2026-12.md").write_text("")',
                     '(repo / "Logs/HealthLog-2026-12.md").chmod(0o755)',
                     'p = repo / "Logs/HealthLog-2026-12.md"; p.unlink(); p.symlink_to("/etc/hosts")'):
            with self.subTest(body):
                self.assertEqual(self.run_sync(generator=self.generator(body)), (1, "result=unexpected_change"))
                self.assertEqual((self.commits(), self.read()), (1, HUMAN))
        self.assertEqual(self.run_sync()[0], 0)

    def test_generator_failure_is_not_published(self):
        for body in ('print("steps 1003"); sys.exit(1)', 'real(); os._exit(7)', 'raise Exception("steps 1003")'):
            with self.subTest(body):
                self.assertEqual(self.run_sync(generator=self.generator(body)), (1, "result=generator"))
                self.assertEqual(self.commits(), 1)

    def test_never_switches_phones(self):
        other = self.source / DEVICE.replace("1", "2")
        (self.source / DEVICE).rename(other)
        self.assertEqual(self.run_sync(), (1, "result=no_matching_phone"))
        for text in ("", "not a phone", "../" + DEVICE):
            self.pin.write_text(text)
            self.assertEqual(self.run_sync(), (1, "result=configuration"))
        self.pin.unlink()
        self.assertEqual(self.run_sync(), (1, "result=configuration"))
        self.assertEqual(self.commits(), 1)

    def test_yesterday_follows_the_phone_and_can_arrive_late(self):
        self.export(25, 1005, complete=False)
        self.assertEqual(self.run_sync()[0], 0)
        self.assertNotIn("2026-12-25", self.read())
        self.export(25, 1005)
        # 20:30 UTC on 25 December is already 26 December on the phone.
        self.assertEqual(self.run_sync(now=dt.datetime(2026, 12, 25, 19, 30, tzinfo=dt.timezone.utc)),
                         (0, "result=ok files=0 added=0 removed=0"))
        self.assertEqual(self.run_sync(now=dt.datetime(2026, 12, 25, 20, 30, tzinfo=dt.timezone.utc)),
                         (0, "result=ok files=1 added=1 removed=0"))

    def test_reports_a_phone_that_stopped_uploading(self):
        late = NOW + dt.timedelta(days=3)
        self.assertEqual(self.run_sync(now=late), (1, "result=stale_source files=1 added=3 removed=0"))
        self.assertEqual(self.commits(), 2)  # Available days are still published.
        self.assertEqual(self.status()["error"], "stale_source")

    def test_refuses_a_checkout_it_did_not_create(self):
        self.root.mkdir(mode=0o700)
        git(self.tmp, "clone", "--quiet", str(self.remote), str(self.root / "repo"))
        (self.root / "repo/Notes.md").write_text("unsaved\n")
        self.assertEqual(self.run_sync(), (1, "result=configuration"))
        self.assertEqual((self.root / "repo/Notes.md").read_text(), "unsaved\n")

    def test_recovers_from_a_killed_run(self):
        self.run_sync(live=False)
        (self.root / "repo/.git/index.lock").touch()
        refs = self.root / "repo/.git/refs/remotes/origin"
        refs.mkdir(parents=True, exist_ok=True)
        (refs / "main.lock").touch()
        (self.root / "repo.new").mkdir()
        (self.root / "repo" / LOG).write_text("half written")
        self.assertEqual(self.run_sync()[0], 0)
        self.assertEqual(len(self.read().splitlines()), 4)

    def test_only_one_run_at_a_time(self):
        self.root.mkdir(mode=0o700)
        with open(self.root / "lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(self.run_sync(), (0, "result=busy"))
        self.assertEqual(self.commits(), 1)


if __name__ == "__main__":
    unittest.main()
