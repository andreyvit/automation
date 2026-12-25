"""Synthetic fixtures only. Run python3 -B scripts/test_health_import.py."""
import datetime as dt
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import health_import as imp

PIN = "11111111-2222-4333-8444-555555555555"


class ImportTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        self.src = base / PIN
        self.repo = base / "repo"
        self.state = base / "state"
        self.logs = self.repo / "Logs"
        self.src.mkdir()
        self.logs.mkdir(parents=True)
        self.dec = self.logs / "HealthLog-2026-12.md"
        self.jan = self.logs / "HealthLog-2027-01.md"
        self.through = dt.date(2027, 1, 1)

    def export(self, day, steps=10, version=1, **fields):
        after = (dt.date.fromisoformat(day) + dt.timedelta(days=1)).isoformat()
        stamp = f"{after}T00:00:00Z"
        metrics = []
        for name, quantities in [("step_count", [steps, 0.5]), ("apple_stand_hour", [1, 1]),
                                 ("weight_body_mass", [110, 90]), ("apple_exercise_time", [2.5]),
                                 ("active_energy", [3, 8])]:
            points = [dict(date=f"{day} {12-i}:00:00 +0000", qty=q) for i, q in enumerate(quantities)]
            metrics.append(dict(name=name, units=imp.UNITS[name], data=points))
        doc = dict(schemaVersion=1, day=day, dayComplete=True, timeZone="UTC", queriedThrough=stamp,
                   exportedAt=f"{after}T00:00:0{version}Z", data=dict(metrics=metrics),
                   metricLastSampleAt={m["name"]: stamp for m in metrics})
        doc.update(fields)
        path = self.src / f"HealthAutoExport-{day}.json"
        path.write_text(json.dumps(doc))
        return path

    def cli(self, confirm=False, status=0):
        args = [sys.executable, "-B", imp.__file__, "--source-dir", self.src, "--state-dir", self.state,
                "--repo", self.repo, "--through", self.through.isoformat()]
        result = subprocess.run(args + (["--confirm"] if confirm else []), capture_output=True)
        self.assertEqual(result.returncode, status, result.stderr)
        self.assertEqual(result.stdout, b"")
        self.assertIn(result.stderr, (b"", b"Health import failed. Check snapshot, paths and ownership state.\n"))

    def snapshot(self):
        return {p: p.read_bytes() for root in (self.logs, self.state) for p in root.glob("*") if p.is_file()}

    def test_swift_wire_fixture_matches_lifebase_rounding(self):
        fixture = Path(__file__).resolve().parents[1] / "server/testdata/mobile/health-day-2026-06-15.json"
        _, line = imp.summary(fixture, dt.date(2026, 6, 15), PIN)
        self.assertEqual(line, "- 2026-06-15 23:59 Mon - steps 43, stand 2 h, weight 79.6 kg, "
                               "exercise 1 min, active energy 18 kcal")

    def test_pin_change_and_unconfirmed_plan_never_authorize_rewrites(self):
        self.export("2026-12-17")
        self.cli()
        self.cli(True)
        before = self.snapshot()
        self.src = self.src.rename(self.src.with_name("22222222-3333-4444-8555-666666666666"))
        self.cli(status=1)
        self.cli(True, status=1)
        self.assertEqual(self.snapshot(), before)

    def test_incomplete_replacement_does_not_change_ownership(self):
        self.export("2026-12-17")
        self.cli()
        self.cli(True)
        owned = self.state / "owned.json"
        before = self.dec.read_bytes(), owned.read_bytes()
        self.export("2026-12-17", 200, 3, dayComplete=False)
        self.cli()
        self.cli(True)
        self.assertEqual((self.dec.read_bytes(), owned.read_bytes()), before)

    def test_gaps_partials_boundary_late_days_and_exact_format(self):
        self.export("2026-12-16")  # Earlier history stays separate.
        self.export("2026-12-17", dayComplete=False)
        self.export("2026-12-19")
        self.export("2027-01-01")
        self.export("2027-01-02")
        self.cli()
        self.assertEqual(self.dec.read_text(), "- 2026-12-19 23:59 Sat - steps 11, stand 2 h, weight 49.9 kg, exercise 3 min, active energy 11 kcal\n")
        self.assertEqual(len(self.jan.read_text().splitlines()), 1)
        self.assertFalse((self.state / "owned.json").exists())
        self.cli(True)
        self.export("2026-12-17")
        self.export("2026-12-18")
        self.cli()
        self.cli(True)
        self.assertEqual([line[2:12] for line in self.dec.read_text().splitlines()],
                         ["2026-12-17", "2026-12-18", "2026-12-19"])
        self.cli()
        self.cli(True)
        before = self.snapshot()
        self.cli()
        self.cli(True)
        self.assertEqual(self.snapshot(), before)

    def test_confirm_pushed_revision_without_source_and_ignore_stale_replacement(self):
        self.export("2026-12-17")
        self.cli()
        away = self.src.rename(self.src.with_name("offline"))
        self.cli(True)
        self.cli(True)
        away.rename(self.src)
        self.export("2026-12-17", 40, 2)
        self.cli()
        self.cli(True)
        self.assertIn("steps 41,", self.dec.read_text())
        self.export("2026-12-17", 20, 1)
        self.cli()
        self.assertIn("steps 41,", self.dec.read_text())
        self.assertEqual(len(self.dec.read_text().splitlines()), 1)

    def test_unowned_rows_and_push_race(self):
        self.export("2026-12-18")
        self.cli()
        original = b"# Journal\r\n\r\n- 2026-12-18 23:59 Fri - steps 1, note  \r\n"
        self.dec.write_bytes(original)
        self.cli(True, status=1)
        self.cli()
        self.cli(True)
        self.assertEqual(json.loads((self.state / "owned.json").read_bytes())["days"], {})
        self.export("2026-12-18", 80, 2)
        self.export("2026-12-19")
        self.cli()
        self.assertTrue(self.dec.read_bytes().startswith(original))
        self.assertEqual(self.dec.read_text().count("2026-12-18"), 1)

    def test_human_conflict_aborts_all_months(self):
        self.export("2027-01-01")
        self.cli()
        self.cli(True)
        original = self.jan.read_bytes()
        self.export("2026-12-31")
        self.export("2027-01-01", 100, 2)
        for edited in (original + original, original.replace(b"steps", b"edited"), b""):
            self.jan.write_bytes(edited)
            before = self.snapshot()
            self.cli(status=3)
            self.assertEqual(self.snapshot(), before)

    def test_reject_invalid_metadata_units_and_symlinks(self):
        self.export("2026-12-17")
        for change in [dict(installationID="not-the-pin"), dict(dayComplete=None),
                       dict(timeZone="America/New_York"), dict(schemaVersion=True)]:
            self.export("2026-12-18", **change)
            self.cli(status=1)
            self.assertFalse(self.snapshot())
        path = self.export("2026-12-18")
        path.write_text(path.read_text().replace('"kcal"', '"kg"'))
        self.cli(status=1)
        self.export("2026-12-18")
        self.dec.symlink_to(path)
        self.cli(status=1)
        self.assertTrue(self.dec.is_symlink())

    def test_rollback_after_write_failure(self):
        self.export("2026-12-31")
        self.export("2027-01-01")
        self.dec.write_bytes(b"# Retain me")
        before = self.snapshot()
        write = imp.atomic_write

        def fail(path, data):
            if path == self.jan:
                raise OSError
            write(path, data)

        with patch.object(imp, "atomic_write", fail), self.assertRaises(OSError):
            imp.run(self.src, self.repo, self.state, self.through)
        self.assertEqual(self.snapshot(), before)


if __name__ == "__main__":
    unittest.main()
