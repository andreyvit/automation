"""Stage completed days and keep a separate private preview for Chief."""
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

MAX_BYTES = 16 << 20  # Same ceiling as the upload endpoint.

# Send complete frames only. A failed day never desynchronizes later frames.
# Compare the opened file's metadata to handle concurrent atomic replacements.
READER = r"""
import datetime, json, os, re, sys
from pathlib import Path
root = Path(sys.argv[1])
known = json.load(sys.stdin)
if root.is_symlink():
    sys.exit(1)
out = sys.stdout.buffer
matched = False
# All current phone-local dates fall within one day of UTC. The Mac checks
# the exact time zone again without requiring a server time-zone database.
today = datetime.datetime.now(datetime.timezone.utc).date()
possible = {(today + datetime.timedelta(days=i)).isoformat() for i in (-1, 0, 1)}
for path in sorted(root.iterdir() if root.exists() else []):
    if not re.fullmatch(sys.argv[2], path.name):
        continue
    matched = True
    try:
        if path.is_symlink() or not path.is_file():
            raise ValueError
        with path.open('rb') as f:
            st = os.fstat(f.fileno())
            version = [st.st_ino, st.st_mtime_ns, st.st_size]
            if known.get(path.name) == version:
                continue
            if not 0 < st.st_size <= int(sys.argv[3]):
                raise ValueError
            raw = f.read(st.st_size)
            if len(raw) != st.st_size:
                raise ValueError
        doc = json.loads(raw)
        if doc.get("dayComplete") is False and doc.get("day") not in possible:
            continue
    except (OSError, ValueError, TypeError, AttributeError, RecursionError):
        out.write(b'"read_error"\n')
        continue
    out.write(json.dumps([path.name, version]).encode() + b'\n')
    out.write(raw)
out.write(b'[]\n' if matched else b'"no_matching_phone"\n')
"""


def installation(value):
    result = str(uuid.UUID(value))
    if result != value.lower():
        raise ValueError
    return result


def timestamp(value):
    if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})", value):
        raise ValueError
    # Python 3.9 accepts only three or six fractional digits.
    value = re.sub(r"\.([0-9]+)", lambda m: "." + m[1][:6].ljust(6, "0"), value)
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


def private_dir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise PermissionError
    return path


def atomic_write(target, raw, metadata=None, mtime=None):
    tmp = tempfile.NamedTemporaryFile(dir=target.parent, delete=False)
    path = Path(tmp.name)
    try:
        with tmp as f:
            f.write(raw)
            f.flush()
            if metadata is not None:
                marker(path, json.dumps(metadata).encode())
            if mtime is not None:
                os.utime(path, (mtime, mtime))
            os.fsync(f.fileno())
        os.replace(path, target)
    finally:
        path.unlink(missing_ok=True)


def preview_path(folder, device):
    return folder.parent / "Chief" / device / "today.json"


def is_today(doc, now):
    return doc["day"] == now.astimezone(ZoneInfo(doc["timeZone"])).date().isoformat()


def read_today(folder, device, now):
    # Recheck at read time. A sleeping Mac can miss midnight or a final upload.
    path = preview_path(folder, device)
    if path.parent.parent.is_symlink() or path.parent.is_symlink():
        raise PermissionError
    if not path.exists():
        return None
    source(path, device)
    raw = path.read_bytes()
    doc = json.loads(raw)
    if doc["dayComplete"] is not False or not is_today(doc, now):
        return None
    if (folder / ("HealthAutoExport-" + doc["day"] + ".json")).exists():
        return None
    return raw


def publish(folder, device, name, version, raw, mac, now):
    match = NAME.fullmatch(name)
    if not match:
        raise ValueError
    day = match.group(1)
    doc = json.loads(raw)
    if (type(doc["schemaVersion"]) is not int or doc["schemaVersion"] != 1
            or doc["day"] != day or not isinstance(doc["data"]["metrics"], list)
            or installation(doc.get("installationID", device)) != device
            or type(doc["dayComplete"]) is not bool):
        raise ValueError
    date = dt.date.fromisoformat(day)
    phone = ZoneInfo(doc["timeZone"])
    tomorrow = date + dt.timedelta(days=1)
    phone_midnight = dt.datetime.combine(tomorrow, dt.time(), phone)
    queried = timestamp(doc["queriedThrough"])
    exported = timestamp(doc["exportedAt"])
    target = folder / name
    if queried > exported:
        raise ValueError
    if doc["dayComplete"]:
        if queried < phone_midnight or now < phone_midnight:
            raise ValueError
        mac_midnight = dt.datetime.combine(tomorrow, dt.time(), mac)
        mtime = max(queried, phone_midnight, mac_midnight).timestamp()
    else:
        if not is_today(doc, now):
            return
        if (queried.astimezone(phone).date() != date or exported > now
                or target.exists() or target.is_symlink()):
            raise ValueError
        target = preview_path(folder, device)
        private_dir(target.parent.parent)
        private_dir(target.parent)
        mtime = queried.timestamp()

    if target.exists() or target.is_symlink():
        source(target, device)
        old = target.read_bytes()
        if old == raw and not doc["dayComplete"]:
            return
        if old != raw and timestamp(json.loads(old)["exportedAt"]) >= exported:
            raise ValueError
    atomic_write(target, raw, [device, mac.key, version], mtime)


def receive(stream, folder, device, mac):
    errors = set()
    while True:
        header = json.loads(stream.readline(4096))
        if header == "no_matching_phone":
            return {"no_matching_phone"}
        if header == "read_error":
            errors.add("remote_day")
            continue
        if header == []:
            return errors
        name, version = header
        size = version[2]
        if type(size) is not int or not 0 < size <= MAX_BYTES:
            raise ValueError
        raw = stream.read(size)
        if len(raw) != size:
            raise EOFError
        try:
            publish(folder, device, name, version, raw, mac, dt.datetime.now(dt.timezone.utc))
        except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError):
            errors.add("invalid_or_unwritable_day")


def pull(folder, device, mac):
    known = {}
    for path in folder.iterdir():
        if NAME.fullmatch(path.name):
            try:
                zone, version = source(path, device)
            except (OSError, ValueError, TypeError, RecursionError):
                # Force revalidation on receipt. Never replace an unowned file.
                continue
            if zone == mac.key:
                known[path.name] = version
    command = shlex.join(["python3", "-c", READER, REMOTE + "/" + device, NAME.pattern, str(MAX_BYTES)])
    with subprocess.Popen(["/usr/bin/ssh", "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                           "-oConnectTimeout=15", "-oServerAliveInterval=15",
                           "-oServerAliveCountMax=2", "skiros", command],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as ssh:
        ssh.stdin.write(json.dumps(known).encode())
        ssh.stdin.close()
        errors = receive(ssh.stdout, folder, device, mac)
        if ssh.wait() != 0:
            raise RuntimeError
        try:
            path = preview_path(folder, device)
            if read_today(folder, device, dt.datetime.now(dt.timezone.utc)) is None and path.exists():
                # read_today checked ownership before treating an existing file as stale.
                source(path, device)
                path.unlink()
        except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError):
            errors.add("preview")
        return errors


def main():
    os.umask(0o077)
    private_dir(ROOT)
    with (ROOT / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        status = ROOT / "status.json"
        last_success = None
        if status.is_symlink():
            raise PermissionError
        if status.exists():
            try:
                previous = json.loads(status.read_bytes()).get("lastSuccess")
                if previous:
                    last_success = timestamp(previous).isoformat()
            except (ValueError, TypeError, AttributeError, RecursionError):
                pass
        errors = {"configuration"}
        try:
            device = installation(PIN.read_text().strip())
            folder = private_dir(ROOT / device)
            with open("/etc/localtime", "rb") as f:
                mac = ZoneInfo.from_file(f, key=os.path.realpath(f.name))
            errors = {"transfer"}
            errors = pull(folder, device, mac)
        finally:
            checked = dt.datetime.now(dt.timezone.utc).isoformat()
            report = dict(lastAttempt=checked, lastSuccess=last_success if errors else checked,
                          errors=sorted(errors))
            atomic_write(status, json.dumps(report).encode())
        if errors:
            raise RuntimeError


if __name__ == "__main__":
    try:
        main()
    except Exception:
        sys.exit("Health pull failed")
