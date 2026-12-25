import datetime as dt
import io
import json
import os
from pathlib import Path
import shlex
import subprocess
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
        self.folder = Path(tmp.name)
        self.target = self.folder / NAME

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

        popen = subprocess.Popen

        def local_ssh(argv, **kwargs):
            self.assertEqual(argv[-2], "skiros")
            return popen(shlex.split(argv[-1]), **kwargs)

        with patch.object(bridge, "REMOTE", str(remote)), patch.object(subprocess, "Popen", local_ssh):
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
        for flag in (False, 1, "true"):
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


if __name__ == "__main__":
    unittest.main()
