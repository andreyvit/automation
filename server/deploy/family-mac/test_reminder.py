import asyncio
import base64
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import reminder


class ReminderTest(unittest.IsolatedAsyncioTestCase):
    async def test_protocol(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as root:
            helper = Path(root) / "fake"
            helper.write_text("""#!/bin/sh
[ "$#" = 2 ] && [ "$1" = --remind ] || exit 2
case "$2" in
  YQ) exit 0 ;;
  Yg) exit 10 ;;
  Yw) echo $$ > "$0.pid"; exec sleep 5 ;;
  *) exit 1 ;;
esac
""")
            helper.chmod(0o700)
            path = root + "/test.sock"
            with patch.object(reminder, "HELPER", helper):
                async with await asyncio.start_unix_server(reminder.handle, path, limit=1367):
                    with patch.object(asyncio, "create_subprocess_exec") as launch:
                        for mode, expected in [(0o600, b""), (0o700, b"K")]:
                            helper.chmod(mode)
                            reader, writer = await asyncio.open_unix_connection(path)
                            writer.write(b"!check\n")
                            self.assertEqual(await reader.read(), expected)
                            writer.close()
                            await writer.wait_closed()
                        launch.assert_not_called()
                    for data, expected in [(b"a", b"D"), (b"b", b"S"), (b"d", b"E"),
                                           (b"\xff", b""), (b"x"*1025, b"")]:
                        reader, writer = await asyncio.open_unix_connection(path)
                        writer.write(base64.urlsafe_b64encode(data).rstrip(b"=") + b"\n")
                        self.assertEqual(await reader.read(), expected)
                        writer.close()
                        await writer.wait_closed()
                    reader, writer = await asyncio.open_unix_connection(path)
                    writer.write(b"Yw\n")
                    pidfile = Path(str(helper) + ".pid")
                    for _ in range(100):
                        if pidfile.exists() and pidfile.stat().st_size:
                            break
                        await asyncio.sleep(.01)
                    pid = int(pidfile.read_text())
                    writer.write_eof()
                    self.assertEqual(await asyncio.wait_for(reader.read(), 1), b"")
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)
                    writer.close()
                    await writer.wait_closed()

    async def test_forced_client(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as home:
            root = Path(home) / "Library/Application Support/FamilyReminder"
            root.mkdir(parents=True)
            closed = asyncio.Event()

            async def fake(reader, writer):
                line = await reader.readline()
                if line == b"!check\n":
                    writer.write(b"K")
                elif line == b"YQ\n":
                    writer.write(b"S")
                else:
                    await reader.read()
                    closed.set()
                writer.close()

            async with await asyncio.start_unix_server(fake, str(root / "reminder.sock")):
                for command, line, code in [("/usr/bin/false check", b"", 0), ("--lock", b"", 2), ("/usr/bin/false", b"YQ\n", 10),
                                            ("/usr/bin/false", b"Yg\n", 1)]:
                    proc = await asyncio.create_subprocess_exec(
                        sys.executable, "-B", reminder.__file__, "--client",
                        env=dict(os.environ, HOME=home, SSH_ORIGINAL_COMMAND=command),
                        stdin=asyncio.subprocess.PIPE)
                    proc.stdin.write(line)
                    if code == 1:
                        proc.stdin.close()
                    self.assertEqual(await asyncio.wait_for(proc.wait(), 3), code)
                    proc.stdin.close()
                await asyncio.wait_for(closed.wait(), 1)

    def test_input(self):
        for line in [b"--lock\n", b"YQ;echo\n", b"YQ==\n", b"AA\n", b"\n"]:
            self.assertFalse(reminder.valid(line))
        self.assertTrue(reminder.valid(base64.urlsafe_b64encode("🌙".encode()).rstrip(b"=")+b"\n"))
