import datetime as dt
import io
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo

import health_pull as bridge

DEVICE = "550e8400-e29b-41d4-a716-446655440000"
NAME = "HealthAutoExport-2026-12-18.json"
MAC = ZoneInfo("America/Los_Angeles")
NOW = dt.datetime(2026, 12, 19, 1, tzinfo=dt.timezone.utc)


def fixture(**changes):
    doc = dict(schemaVersion=1, day="2026-12-18", timeZone="Asia/Tbilisi",
               queriedThrough="2026-12-18T20:01:00Z", exportedAt="2026-12-18T20:02:00Z",
               dayComplete=True, data={"metrics": []})
    return json.dumps({**doc, **changes}, indent=2).encode() + b"\n"


class PullTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.folder = self.root / DEVICE
        self.folder.mkdir(mode=0o700)
        self.target = self.folder / NAME

        popen = subprocess.Popen

        def local_ssh(argv, **kwargs):
            self.assertEqual(argv[-2], "skiros")
            reader = shlex.split(argv[-1])
            self.assertEqual(reader[:2], ["python3", "-c"])
            self.assertTrue(Path(reader[3]).is_relative_to(self.root))
            return popen([sys.executable, *reader[1:]], **kwargs)

        ssh = patch.object(subprocess, "Popen", local_ssh)
        ssh.start()
        self.addCleanup(ssh.stop)

    def publish(self, raw, mac=MAC, now=NOW):
        bridge.publish(self.folder, DEVICE, NAME, [1, 2, len(raw)], raw, mac, now)

    def test_reader_and_cache(self):
        remote = self.folder / "remote"
        (remote / DEVICE).mkdir(parents=True)
        (remote / DEVICE / NAME).write_bytes(fixture())
        (remote / DEVICE / "HealthAutoExport-2026-12-17.json").write_bytes(
            fixture(dayComplete=False, day="2026-12-17"))
        other = remote / "550e8400-e29b-41d4-a716-446655440001"
        other.mkdir()
        (other / NAME).write_bytes(b"invalid")

        with patch.object(bridge, "REMOTE", str(remote)):
            bridge.pull(self.folder, DEVICE, MAC)
            with patch.object(bridge, "publish") as publish:
                bridge.pull(self.folder, DEVICE, MAC)
                publish.assert_not_called()
                bridge.pull(self.folder, DEVICE, ZoneInfo("Asia/Tbilisi"))
                publish.assert_called_once()
        self.assertEqual(self.target.read_bytes(), fixture())
        self.assertFalse((self.folder / "HealthAutoExport-2026-12-17.json").exists())
        with self.assertRaises(ValueError):
            bridge.source(self.target, other.name)
        self.assertEqual(bridge.installation(DEVICE.upper()), DEVICE)
        with self.assertRaises(ValueError):
            bridge.installation("../" + DEVICE)

    def test_mtime_and_newer_revision(self):
        self.publish(fixture())
        self.assertEqual(self.target.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.target.stat().st_mtime, bridge.timestamp("2026-12-19T08:00:00Z").timestamp())
        newer = fixture(exportedAt="2026-12-18T20:03:00Z")
        self.publish(newer, ZoneInfo("Asia/Tokyo"))
        self.assertEqual(self.target.stat().st_mtime, bridge.timestamp("2026-12-18T20:01:00Z").timestamp())
        with self.assertRaises(ValueError):
            self.publish(fixture())
        self.publish(fixture(dayComplete=False))
        self.assertEqual(self.target.read_bytes(), newer)

    def test_reject_invalid(self):
        self.publish(fixture(dayComplete=False))
        for flag in (1, "true"):
            with self.assertRaises(ValueError):
                self.publish(fixture(dayComplete=flag))
        for changes in (dict(day="2026-12-17"), dict(schemaVersion=True), dict(data={"metrics": {}}),
                        dict(queriedThrough="2026-12-18T19:59:59Z"), dict(exportedAt="2026-12-18T20:00:00Z"),
                        dict(installationID="550e8400-e29b-41d4-a716-446655440001")):
            with self.assertRaises(ValueError):
                self.publish(fixture(**changes))
        with self.assertRaises(ValueError):
            self.publish(fixture(), now=NOW-dt.timedelta(days=1))
        self.assertFalse(self.target.exists())

    def test_interruption_and_foreign_writer(self):
        header = json.dumps([NAME, [1, 2, 99]]).encode()
        with self.assertRaises(EOFError):
            bridge.receive(io.BytesIO(header + b"\n{"), self.folder, DEVICE, MAC)
        self.publish(fixture())
        with patch.object(os, "replace", side_effect=OSError), self.assertRaises(OSError):
            self.publish(fixture(exportedAt="2026-12-18T20:03:00Z"))
        self.assertEqual(list(self.folder.iterdir()), [self.target])
        self.assertEqual(self.target.read_bytes(), fixture())
        self.target.unlink()
        self.target.write_bytes(b"other writer")
        with self.assertRaises(OSError):
            self.publish(fixture())
        self.assertEqual(self.target.read_bytes(), b"other writer")


    def test_private_preview_and_completion(self):
        now = bridge.timestamp("2026-12-18T19:59:59Z")
        raw = fixture(dayComplete=False, queriedThrough="2026-12-18T19:58:00Z",
                      exportedAt="2026-12-18T19:59:00Z")
        self.publish(raw, now=now)
        path = bridge.preview_path(self.folder, DEVICE)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(list(self.folder.iterdir()), [])
        self.assertEqual(bridge.read_today(self.folder, DEVICE, now), raw)
        with self.assertRaises(ValueError):
            self.publish(fixture(dayComplete=False, queriedThrough="2026-12-18T19:56:00Z",
                                 exportedAt="2026-12-18T19:57:00Z"), now=now)
        self.assertEqual(path.read_bytes(), raw)
        # The phone reaches midnight while the Mac still has yesterday's date.
        self.assertIsNone(bridge.read_today(self.folder, DEVICE, now + dt.timedelta(seconds=1)))
        self.publish(fixture())
        self.assertIsNone(bridge.read_today(self.folder, DEVICE, now))
        with self.assertRaises(ValueError):
            self.publish(raw, now=now)
        self.assertEqual(self.target.read_bytes(), fixture())

    def test_partial_only_and_missing_remote(self):
        remote = self.root / "remote" / DEVICE
        remote.mkdir(parents=True)
        now = dt.datetime.now(dt.timezone.utc)
        stamp = now.isoformat(timespec="seconds")
        day = now.date().isoformat()
        name = f"HealthAutoExport-{day}.json"
        raw = fixture(day=day, timeZone="UTC", dayComplete=False, queriedThrough=stamp,
                      exportedAt=stamp)
        (remote / name).write_bytes(raw)
        with patch.object(bridge, "REMOTE", str(remote.parent)):
            self.assertEqual(bridge.pull(self.folder, DEVICE, MAC), set())
            self.assertEqual(bridge.read_today(self.folder, DEVICE, now), raw)
            self.assertFalse((self.folder / name).exists())
            (remote / name).unlink()
            self.assertEqual(bridge.pull(self.folder, DEVICE, MAC), {"no_matching_phone"})
            self.assertEqual(bridge.read_today(self.folder, DEVICE, now), raw)

    def test_bad_days_do_not_block_following_days(self):
        remote = self.root / "remote" / DEVICE
        remote.mkdir(parents=True)
        (remote / NAME.replace("18.", "14.")).write_bytes(b"invalid")
        (remote / NAME.replace("18.", "15.")).write_bytes(fixture(day="2026-12-15", timeZone="bogus"))
        foreign = NAME.replace("18.", "16.")
        (remote / foreign).write_bytes(fixture(day="2026-12-16"))
        (self.folder / foreign).write_bytes(b"foreign")
        (remote / NAME).write_bytes(fixture())
        with patch.object(bridge, "REMOTE", str(remote.parent)):
            self.assertEqual(bridge.pull(self.folder, DEVICE, MAC),
                             {"remote_day", "invalid_or_unwritable_day"})
        self.assertEqual(self.target.read_bytes(), fixture())
        self.assertEqual((self.folder / foreign).read_bytes(), b"foreign")

    def test_status_for_failed_day_and_expired_preview(self):
        remote = self.root / "remote" / DEVICE
        remote.mkdir(parents=True)
        (remote / NAME).write_bytes(fixture())
        broken = remote / NAME.replace("18.", "17.")
        broken.write_bytes(b"not json")
        self.publish(fixture(dayComplete=False, queriedThrough="2026-12-18T19:58:00Z",
                             exportedAt="2026-12-18T19:59:00Z"),
                     now=bridge.timestamp("2026-12-18T19:59:30Z"))
        pin = self.root / "pin"
        pin.write_text(DEVICE)
        mask = os.umask(0o077)
        self.addCleanup(os.umask, mask)
        with patch.object(bridge, "PIN", pin), patch.object(bridge, "ROOT", self.root), \
                patch.object(bridge, "REMOTE", str(remote.parent)):
            with self.assertRaises(RuntimeError):
                bridge.main()
            self.assertEqual(self.target.read_bytes(), fixture())
            self.assertFalse(bridge.preview_path(self.folder, DEVICE).exists())
            report = json.loads((self.root / "status.json").read_bytes())
            self.assertEqual(report["errors"], ["remote_day"])
            self.assertIsNone(report["lastSuccess"])
            broken.write_bytes(fixture(day="2026-12-17"))
            bridge.main()
            self.assertEqual(json.loads((self.root / "status.json").read_bytes())["errors"], [])

    def test_foreign_preview_and_future_partial(self):
        now = bridge.timestamp("2026-12-18T19:59:59.1Z")
        raw = fixture(dayComplete=False, queriedThrough="2026-12-18T19:58:00Z",
                      exportedAt="2026-12-18T19:59:00Z")
        with self.assertRaises(ValueError):
            self.publish(raw, now=now-dt.timedelta(minutes=1))
        path = bridge.preview_path(self.folder, DEVICE)
        path.parent.mkdir(parents=True, mode=0o700)
        path.parent.parent.chmod(0o700)
        path.write_bytes(b"foreign")
        with self.assertRaises(OSError):
            self.publish(raw, now=now)
        self.assertEqual(path.read_bytes(), b"foreign")

    def test_status_preserves_success_and_redacts_errors(self):
        pin = self.root / "pin"
        pin.write_text(DEVICE)
        status = self.root / "status.json"
        remote = self.root / "remote" / DEVICE
        mask = os.umask(0o077)
        self.addCleanup(os.umask, mask)
        with patch.object(bridge, "PIN", pin), patch.object(bridge, "ROOT", self.root), \
                patch.object(bridge, "REMOTE", str(remote.parent)):
            for _ in range(2):
                with self.assertRaises(RuntimeError):
                    bridge.main()
                self.assertEqual(json.loads(status.read_bytes())["errors"], ["no_matching_phone"])
                remote.mkdir(parents=True, exist_ok=True)
            (remote / NAME).write_bytes(fixture())
            bridge.main()
            report = json.loads(status.read_bytes())
            self.assertEqual(status.stat().st_mode & 0o777, 0o600)
            self.assertEqual(report["lastSuccess"], report["lastAttempt"])
            self.assertEqual(report["errors"], [])
            with patch.object(bridge, "pull", side_effect=RuntimeError("secret")):
                with self.assertRaises(RuntimeError):
                    bridge.main()
            self.assertEqual(json.loads(status.read_bytes())["errors"], ["transfer"])
            pin.write_text("invalid")
            with self.assertRaises(ValueError):
                bridge.main()
            failure = json.loads(status.read_bytes())
            self.assertEqual(failure["errors"], ["configuration"])
            self.assertEqual(failure["lastSuccess"], report["lastSuccess"])
            self.assertEqual(set(failure), {"lastSuccess", "lastAttempt", "errors"})
            self.assertNotIn(DEVICE, status.read_text())
            self.assertNotIn("secret", status.read_text())


if __name__ == "__main__":
    def only_local_python(event, args):
        if event == "subprocess.Popen" and args[0] != sys.executable:
            raise AssertionError("Only local fixture readers are permitted")

    sys.addaudithook(only_local_python)
    unittest.main()
