#!/usr/bin/python3
"""Run --serve in the GUI login session and --client as the SSH forced command."""
import asyncio
import base64
import os
from pathlib import Path
import re
import select
import socket
import sys
import unicodedata

ROOT = Path.home() / "Library/Application Support/FamilyReminder"
SOCKET = str(ROOT / "reminder.sock")
HELPER = Path.home() / ".local/bin/lifebase-bedtime-mac"


def valid(line):
    if not re.fullmatch(rb"[A-Za-z0-9_-]{1,1366}\n", line):
        return False
    try:
        data = base64.urlsafe_b64decode(line[:-1] + b"===")
        text = data.decode()
    except ValueError:
        return False
    return (len(data) <= 1024 and text.strip() != "" and
            base64.urlsafe_b64encode(data).rstrip(b"=") == line[:-1] and
            all(c == "\n" or unicodedata.category(c) not in ("Cc", "Cf") for c in text))


def client():
    command = os.getenv("SSH_ORIGINAL_COMMAND")
    if command not in ("/usr/bin/false", "/usr/bin/false check"):
        return 2
    with socket.socket(socket.AF_UNIX) as conn:
        conn.settimeout(3)
        conn.connect(SOCKET)
        if command == "/usr/bin/false check":
            conn.sendall(b"!check\n")
            return 0 if conn.recv(1) == b"K" else 1
        while True:
            ready, _, _ = select.select([0, conn], [], [], 21)
            if not ready:
                return 1
            if 0 in ready:
                data = os.read(0, 1368)
                if not data:
                    return 1
                conn.sendall(data)
            if conn in ready:
                return {b"D": 0, b"S": 10}.get(conn.recv(1), 1)


async def handle(reader, writer):
    try:
        line = await asyncio.wait_for(reader.readline(), 3)
        if line == b"!check\n":
            if HELPER.is_file() and os.access(HELPER, os.X_OK):
                writer.write(b"K")
                await writer.drain()
            return
        if not valid(line):
            return
        proc = await asyncio.create_subprocess_exec(
            HELPER, "--remind", line[:-1].decode("ascii"), stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        watch = asyncio.create_task(reader.read(1))
        result = asyncio.create_task(proc.wait())
        try:
            done, _ = await asyncio.wait([watch, result], timeout=19,
                                         return_when=asyncio.FIRST_COMPLETED)
            if watch not in done and result in done:
                writer.write({0: b"D", 10: b"S"}.get(result.result(), b"E"))
                await writer.drain()
        finally:
            watch.cancel()
            if proc.returncode is None:
                try:
                    proc.kill()
                except ProcessLookupError:
                    pass
            await asyncio.gather(result, watch, return_exceptions=True)
    except (OSError, ValueError, asyncio.TimeoutError):
        pass
    finally:
        writer.close()


async def serve():
    os.umask(0o077)
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    Path(SOCKET).unlink(missing_ok=True)
    server = await asyncio.start_unix_server(handle, SOCKET, limit=1367)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    if sys.argv[1:] == ["--serve"]:
        asyncio.run(serve())
    elif sys.argv[1:] == ["--client"]:
        sys.exit(client())
    else:
        sys.exit(2)
