import json
import os
from pathlib import Path
import pwd
import stat
import tempfile
import unittest
from unittest.mock import patch

from export import SEED, export, reviewed_sections, revision, stopped
from install import install


class Migration(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dest = self.root / "etc"
        self.data = self.root / "state"
        (self.root / "lifebase.yaml").write_text(
            'state_file: "lifebase-state.json"\nsecrets_file: "lifebase-secrets.yaml"\n')
        (self.root / "lifebase-secrets.yaml").write_text(
            'TELEGRAM_BOT_TOKEN: "11:fake"\nTELEGRAM_CHAT_ID: "12"\n'
            'BEDTIME_TELEGRAM_CHAT_ID: 13\nOTHER: excluded\n')
        (self.root / "Details").mkdir()
        self.spec = self.root / "Details/WifeInteractions.md"
        self.document = ("# Overview\nexcluded overview\n"
                         "## Night reminders\nexcluded implementation notes\n"
                         "## Preferences\nexcluded instructions\n"
                         "## Changes\nexcluded history\n")
        self.spec.write_text(self.document)
        pin = patch("export.REVIEWED_REVISION", revision(reviewed_sections(self.document)))
        pin.start()
        self.addCleanup(pin.stop)
        self.night = dict(night="2026-01-01", button_sent=True,
                          last_reminder="2026-01-01T23:00:00Z")
        self.state()

    def state(self, **extra):
        (self.root / "lifebase-state.json").write_text(json.dumps(
            dict(bedtime=self.night, session="excluded", **extra)))

    def migrate(self, personal="99:fake"):
        install(self.dest, self.data, pwd.getpwuid(os.getuid()), export(self.root, "fixture"),
                {"enabled": True}, personal)

    def test_transfer(self):
        self.migrate()
        files = {p.name: p.read_text() for p in self.dest.iterdir()}
        self.assertEqual(set(files), {"config.json", "token", "spec.md", "rules.json"})
        self.assertNotIn("excluded", str(files))
        self.assertEqual(files["spec.md"], SEED)
        self.assertEqual(self.spec.read_text(), self.document)
        self.assertEqual(stat.S_IMODE(self.dest.stat().st_mode), 0o700)
        for p in self.dest.iterdir():
            self.assertEqual(stat.S_IMODE(p.stat().st_mode), 0o600)
        config = json.loads(files["config.json"])
        self.assertEqual(config["initialNight"], self.night)
        self.assertEqual(config["initialOffset"], 0)
        self.assertEqual(config["quarantineBefore"], "2026-12-25T12:13:36Z")
        self.assertEqual((config["ownerID"], config["memberID"]), (12, 13))
        self.assertEqual(config["memberName"], "fixture")
        self.assertEqual(config["thread"], "")
        self.assertNotIn("scribeKeyFile", config)
        with self.assertRaises(FileExistsError):
            self.migrate()

    def test_section_allowlist(self):
        self.spec.write_text(self.document + "## Unrelated\nexcluded data\n")
        self.assertEqual(export(self.root, "fixture")["spec"], SEED)
        for doc in (self.document.replace("excluded instructions", "new preference"),
                    self.document.replace("excluded implementation notes", "changed schedule"),
                    self.document.replace("## Preferences", "## Notes"),
                    self.document + "## Preferences\nmore entries\n",
                    self.document.replace("excluded instructions", "### Nested\nother text")):
            self.spec.write_text(doc)
            with self.assertRaises(ValueError):
                export(self.root, "fixture")

    def test_blockers(self):
        with self.assertRaises(ValueError):
            self.migrate("11:rotated")
        self.data.mkdir()
        (self.data / "state.db").touch()
        with self.assertRaises(ValueError):
            self.migrate()
        for key in ("fixture", "pending_telegram_images", "telegram_offset"):
            self.state(**{key: 1})
            with self.assertRaises(ValueError):
                export(self.root, "fixture")
        self.assertFalse(self.dest.exists())

    def test_member_key(self):
        for key in ("", "a" * 33, "UPPER", "a\n", "a.b", "a b", "a'"):
            with self.assertRaises(ValueError):
                export(self.root, key)
        self.state(second={"last_message_id": 1})
        with self.assertRaises(ValueError):
            export(self.root, "second")

    def test_stop_checks(self):
        with patch("subprocess.run") as run, patch("subprocess.check_output") as jobs:
            run.return_value.returncode = 0
            with self.assertRaises(ValueError):
                stopped()
            run.return_value.returncode = 1
            jobs.return_value = b"com.example.lifebase"
            with self.assertRaises(ValueError):
                stopped()
