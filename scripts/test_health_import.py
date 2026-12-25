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
        return {p: p.read_bytes() for root in (self.repo, self.state) for p in root.rglob("*") if p.is_file()}

    def test_swift_wire_fixture_matches_lifebase_rounding(self):
        fixture = Path(__file__).resolve().parents[1] / "server/testdata/mobile/health-day-2026-06-15.json"
        _, _, _, line = imp.snapshot(fixture, dt.date(2026, 6, 15), PIN)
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
        self.assertEqual(set(self.repo.rglob("*.json")), {self.archive("2026-12-19"), self.archive("2027-01-01")})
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

    def archive(self, day="2026-12-17"):
        return self.repo / "Archive" / "Health" / day[:4] / f"HealthAutoExport-{day}.json"

    def test_archive_upgrades_row_only_ownership_and_ignores_metadata(self):
        path = self.export("2026-12-17")
        self.cli()
        # Confirm a pre-upgrade plan, then simulate old state with only log hashes.
        pending = self.state / "pending.json"
        plan = json.loads(pending.read_bytes())
        del plan["archives"]
        pending.write_text(json.dumps(plan))
        self.archive().unlink()
        self.cli(True)
        owned = self.state / "owned.json"
        state = json.loads(owned.read_bytes())
        del state["archives"]
        owned.write_text(json.dumps(state))
        log = self.dec.read_bytes()
        self.cli()
        self.assertEqual(self.archive().read_bytes(), path.read_bytes())
        self.assertEqual(self.dec.read_bytes(), log)
        self.cli(True)
        before = self.archive().read_bytes(), owned.read_bytes()
        self.export("2026-12-17", version=2, queriedThrough="2026-12-18T00:00:01Z")
        self.cli()
        self.cli(True)
        self.assertEqual((self.archive().read_bytes(), owned.read_bytes()), before)

    def test_archive_only_day_and_same_log_correction(self):
        path = self.export("2026-12-17")
        doc = json.loads(path.read_bytes())
        name = "flights_climbed"
        doc["data"]["metrics"] = [dict(name=name, units="count", data=[
            dict(date="2026-12-17 12:00:00 +0000", qty=4)])]
        doc["metricLastSampleAt"] = {name: doc["queriedThrough"]}
        path.write_text(json.dumps(doc, indent=2) + "\n")
        self.cli()
        self.assertFalse(self.dec.exists())
        self.assertEqual(self.archive().read_bytes(), path.read_bytes())
        self.cli(True)
        doc["data"]["metrics"][0]["data"][0]["qty"] = 7
        doc["exportedAt"] = "2026-12-18T00:00:02Z"
        path.write_text(json.dumps(doc))
        self.cli()
        self.cli(True)
        self.assertEqual(self.archive().read_bytes(), path.read_bytes())
        self.assertFalse(self.dec.exists())

    def test_future_metric_and_correction_without_log_change(self):
        path = self.export("2026-12-17")
        doc = json.loads(path.read_bytes())
        point = dict(date="2026-12-17 10:00:00 +0000", systolic=120, diastolic=80)
        doc["data"]["metrics"].append(dict(name="blood_pressure", units="mmHg", data=[point]))
        doc["metricLastSampleAt"]["blood_pressure"] = doc["queriedThrough"]
        path.write_text(json.dumps(doc))
        self.cli()
        self.cli(True)
        row = self.dec.read_bytes()
        point["systolic"] += 1
        doc["exportedAt"] = "2026-12-18T00:00:02Z"
        path.write_text(json.dumps(doc))
        self.cli()
        self.cli(True)
        self.assertEqual(self.archive().read_bytes(), path.read_bytes())
        self.assertEqual(self.dec.read_bytes(), row)
        point["date"] = "2026-12-16 10:00:00 +0000"
        path.write_text(json.dumps(doc))
        self.cli(status=1)

    def test_no_legacy_or_duplicate_key_fallback(self):
        path = self.export("2026-12-17")
        original = path.read_bytes()
        for invalid in [b'{"data":{"metrics":[]}}', b'{"dayComplete":false,' + original[1:]]:
            path.write_bytes(invalid)
            self.cli(status=1)
            self.assertFalse(self.snapshot())

    def test_owned_archive_conflict_and_confirm_checks_exact_bytes(self):
        self.export("2026-12-17")
        self.cli()
        raw = self.archive().read_bytes()
        self.archive().write_bytes(raw + b" ")
        self.cli(True, status=1)
        self.assertFalse((self.state / "owned.json").exists())
        self.archive().write_bytes(raw)
        self.cli(True)
        self.export("2026-12-17", 100, 2)
        self.export("2027-01-01")
        for edit in (b"personal edit", None):
            if edit:
                self.archive().write_bytes(edit)
            else:
                self.archive().unlink()
            before = self.snapshot()
            self.cli(status=3)
            self.assertEqual(self.snapshot(), before)

    def test_conflicts_block_other_corrections_even_without_complete_upload(self):
        source = self.export("2026-12-17")
        self.export("2027-01-01")
        self.cli()
        self.cli(True)
        self.export("2027-01-01", 42, 2)
        for partial in (False, True):
            if partial:
                self.export("2026-12-17", dayComplete=False)
            else:
                source.unlink()
            for target in (self.dec, self.archive()):
                original = target.read_bytes()
                for delete in (False, True):
                    with self.subTest(partial=partial, target=target.name, delete=delete):
                        if delete:
                            target.unlink()
                        else:
                            target.write_bytes(original.replace(b"steps 11", b"steps 77")
                                               if target == self.dec else original + b" ")
                        before = self.snapshot()
                        self.cli(status=3)
                        self.assertEqual(self.snapshot(), before)
                    target.write_bytes(original)
        self.cli()
        self.cli(True)
        self.assertIn("steps 43,", self.jan.read_text())

    def test_ownership_checks_stop_at_through(self):
        self.export("2026-12-17")
        self.export("2027-01-01")
        self.cli()
        self.cli(True)
        self.jan.unlink()
        self.archive("2027-01-01").unlink()
        self.through = dt.date(2026, 12, 31)
        self.export("2026-12-17", 42, 2)
        self.cli()
        self.cli(True)
        self.assertIn("steps 43,", self.dec.read_text())

    def test_unowned_archive_can_only_adopt_identical_bytes(self):
        path = self.export("2026-12-17")
        self.archive().parent.mkdir(parents=True)
        self.archive().write_bytes(b"unowned")
        before = self.snapshot()
        self.cli(status=3)
        self.assertEqual(self.snapshot(), before)
        self.archive().write_bytes(path.read_bytes())
        self.cli()
        self.cli(True)
        self.assertIn("2026-12-17", json.loads((self.state / "owned.json").read_bytes())["archives"])

    def test_no_metric_loss_or_stale_correction(self):
        path = self.export("2026-12-17", version=2)
        self.cli()
        self.cli(True)
        old = self.dec.read_bytes(), self.archive().read_bytes()
        self.export("2026-12-17", 45, 1)
        self.cli()
        self.cli(True)
        self.assertEqual(old, (self.dec.read_bytes(), self.archive().read_bytes()))
        self.export("2026-12-17", 45, 3)
        doc = json.loads(path.read_bytes())
        del doc["metricLastSampleAt"][doc["data"]["metrics"].pop()["name"]]
        path.write_text(json.dumps(doc))
        self.cli()
        self.cli(True)
        self.assertEqual(old, (self.dec.read_bytes(), self.archive().read_bytes()))
        self.export("2026-12-17", 45, 4)
        self.cli()
        self.cli(True)
        self.assertIn("steps 46,", self.dec.read_text())
        self.assertEqual(path.read_bytes(), self.archive().read_bytes())

    def test_archive_component_symlinks(self):
        self.export("2026-12-17")
        outside = self.repo.parent / "elsewhere"
        outside.mkdir()
        for path in [self.repo / "Archive", self.repo / "Archive/Health", self.archive().parent, self.archive()]:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.symlink_to(outside)
            self.cli(status=1)
            self.assertFalse(list(outside.iterdir()))
            self.assertFalse(self.dec.exists())
            path.unlink()

    def test_corrupt_state_cannot_authorize_changes(self):
        self.export("2026-12-17")
        self.cli()
        self.cli(True)
        self.export("2026-12-17", 42, 3)
        owned = self.state / "owned.json"
        state = json.loads(owned.read_bytes())
        for damaged in (None, [], {"../../escape": {}}, {"2026-12-17": {"hash": "", "revision": "bad"}}):
            owned.write_text(json.dumps(dict(state, archives=damaged)))
            before = self.snapshot()
            self.cli(status=1)
            self.assertEqual(self.snapshot(), before)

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
