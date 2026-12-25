"""Pull finalized Skiros snapshots into a private, installation-specific Mac inbox."""
import ctypes
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import uuid
from zoneinfo import ZoneInfo

PIN = Path.home() / ".config/automation-mobile/health-installation-id"
ROOT = Path.home() / "Library/Application Support/Automation/HealthPull"
REMOTE = "/srv/automation-server/data/health"
NAME = re.compile(r"HealthAutoExport-([0-9]{4}-[0-9]{2}-[0-9]{2})\.json")
MARK = "user.com.andreyvit.automation.health-source"

# One SSH connection. Compare open-file metadata so a concurrent server rename
# cannot associate a new version with old bytes. Never send partial days.
READER = """
import json, os, re, sys
from pathlib import Path
root = Path(sys.argv[1])
known = json.load(sys.stdin)
if root.is_symlink():
    sys.exit(1)
out = sys.stdout.buffer
for path in sorted(root.iterdir() if root.exists() else []):
    if not re.fullmatch(sys.argv[2], path.name) or path.is_symlink() or not path.is_file():
        continue
    with path.open('rb') as f:
        st = os.fstat(f.fileno())
        version = [st.st_ino, st.st_mtime_ns, st.st_size]
        if known.get(path.name) == version:
            continue
        raw = f.read()
    if json.loads(raw).get('dayComplete') is True:
        out.write(json.dumps([path.name, version]).encode() + b'\\n')
        out.write(raw)
out.write(b'[]\\n')
"""


def installation(value):
    result = str(uuid.UUID(value))
    if result != value.lower():
        raise ValueError
    return result


def timestamp(value):
    if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})", value):
        raise ValueError
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


# Python exposes os.*xattr on Linux only. Use the Darwin ABI directly to
# avoid launching an xattr process per day on every sync.
def marker(path, value=None):
    if sys.platform != "darwin":
        if value is None:
            return os.getxattr(path, MARK)
        return os.setxattr(path, MARK, value)
    libc = ctypes.CDLL(None, use_errno=True)
    if value is None:
        buf = ctypes.create_string_buffer(1024)
        size = libc.getxattr(os.fsencode(path), MARK.encode(), buf, ctypes.c_size_t(len(buf)), 0, 0)
        if size >= 0:
            return buf.raw[:size]
    elif libc.setxattr(os.fsencode(path), MARK.encode(), value, ctypes.c_size_t(len(value)), 0, 0) == 0:
        return
    raise OSError(ctypes.get_errno(), "Health source marker unavailable")


def source(path, device):
    # Only replace our own files. A missing marker (including a symlink or
    # foreign file) stops replacement even if the JSON looks like our export.
    if path.is_symlink():
        raise ValueError
    owner, zone, version = json.loads(marker(path))
    if owner != device:
        raise ValueError
    return zone, version


def publish(folder, device, name, version, raw, mac, now):
    day = NAME.fullmatch(name).group(1)
    doc = json.loads(raw)
    if doc["dayComplete"] is not True:
        return
    if (type(doc["schemaVersion"]) is not int or doc["schemaVersion"] != 1
            or doc["day"] != day or not isinstance(doc["data"]["metrics"], list)
            or installation(doc.get("installationID", device)) != device):
        raise ValueError
    tomorrow = dt.date.fromisoformat(day) + dt.timedelta(days=1)
    phone_midnight = dt.datetime.combine(tomorrow, dt.time(), ZoneInfo(doc["timeZone"]))
    mac_midnight = dt.datetime.combine(tomorrow, dt.time(), mac)
    queried = timestamp(doc["queriedThrough"])
    exported = timestamp(doc["exportedAt"])
    if not phone_midnight <= queried <= exported or now < phone_midnight:
        raise ValueError

    target = folder / name
    if target.exists() or target.is_symlink():
        source(target, device)
        old = target.read_bytes()
        if old != raw and timestamp(json.loads(old)["exportedAt"]) >= exported:
            raise ValueError

    mtime = max(queried, phone_midnight, mac_midnight).timestamp()
    tmp = tempfile.NamedTemporaryFile(dir=folder, delete=False)
    path = Path(tmp.name)
    try:
        with tmp as f:
            f.write(raw)
            f.flush()
            marker(path, json.dumps([device, mac.key, version]).encode())
            os.utime(path, (mtime, mtime))
            os.fsync(f.fileno())
        os.replace(path, target)
    finally:
        path.unlink(missing_ok=True)


def receive(stream, folder, device, mac):
    while True:
        header = json.loads(stream.readline())
        if header == []:
            return
        name, version = header
        size = version[2]
        if type(size) is not int or size <= 0:
            raise ValueError
        raw = stream.read(size)
        if len(raw) != size:
            raise EOFError
        publish(folder, device, name, version, raw, mac, dt.datetime.now(dt.timezone.utc))


def pull(folder, device, mac):
    known = {}
    for path in folder.iterdir():
        if NAME.fullmatch(path.name):
            zone, version = source(path, device)
            if zone == mac.key:
                known[path.name] = version
    command = shlex.join(["python3", "-c", READER, REMOTE + "/" + device, NAME.pattern])
    with subprocess.Popen(["/usr/bin/ssh", "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                           "-oConnectTimeout=15", "-oServerAliveInterval=15",
                           "-oServerAliveCountMax=2", "skiros", command],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as ssh:
        ssh.stdin.write(json.dumps(known).encode())
        ssh.stdin.close()
        receive(ssh.stdout, folder, device, mac)
        if ssh.wait() != 0:
            raise RuntimeError


def main():
    os.umask(0o077)
    device = installation(PIN.read_text().strip())
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    if ROOT.is_symlink() or ROOT.stat().st_mode & 0o077:
        raise PermissionError
    with (ROOT / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        folder = ROOT / device
        folder.mkdir(mode=0o700, exist_ok=True)
        if folder.is_symlink() or folder.stat().st_mode & 0o077:
            raise PermissionError
        with open("/etc/localtime", "rb") as f:
            mac = ZoneInfo.from_file(f, key=os.path.realpath(f.name))
        pull(folder, device, mac)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        sys.exit("Health pull failed")
