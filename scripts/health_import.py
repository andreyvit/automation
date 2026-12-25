"""Generate LifeBase HealthLog rows from one pinned Skiros installation.

The caller serializes sync, generation, push and --confirm. Start each run
from a clean checkout of the remote branch. Never run on a live user tree.
"""
import argparse
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sys
import tempfile
import uuid
from zoneinfo import ZoneInfo

# Migration starts with the first approved Skiros day. Keep earlier history
# for a separate backfill even if the phone uploads older days later.
FIRST_DAY = "2026-12-17"
SOURCE = re.compile(r"HealthAutoExport-([0-9]{4}-[0-9]{2}-[0-9]{2})\.json")
ROW = re.compile(r"^\s*[-*+]\s+(\d{4}-\d{2}-\d{2})(?:\s|$)")
UNITS = {"step_count": "count", "apple_stand_hour": "count", "apple_exercise_time": "min",
         "active_energy": "kcal", "weight_body_mass": "lb"}


class Conflict(Exception):
    pass


def require(condition):
    if not condition:
        raise ValueError("invalid input or inconsistent import state")


def timestamp(value):
    # Python 3.9 accepts only three or six fractional digits.
    value = re.sub(r"\.(\d+)(?=Z|[+-])", lambda m: "." + m[1][:6].ljust(6, "0"), value)
    stamp = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(stamp.tzinfo is not None)
    return stamp.astimezone(dt.timezone.utc)


def summary(path, day, pin):
    require(not path.is_symlink() and path.is_file())
    with path.open("rb") as source:
        raw = source.read((16 << 20) + 1)
    require(len(raw) <= 16 << 20)
    doc = json.loads(raw)
    if doc["dayComplete"] is False:
        return None
    require(doc["dayComplete"] is True and type(doc["schemaVersion"]) is int and doc["schemaVersion"] == 1)
    require(doc["day"] == day.isoformat() and uuid.UUID(doc.get("installationID", pin)) == uuid.UUID(pin))
    zone = ZoneInfo(doc["timeZone"])
    midnight = dt.datetime.combine(day + dt.timedelta(days=1), dt.time(), zone)
    revision = timestamp(doc["exportedAt"])
    require(midnight <= timestamp(doc["queriedThrough"]) <= revision)
    metrics = doc["data"]["metrics"]
    require(isinstance(metrics, list) and isinstance(doc["metricLastSampleAt"], dict))
    totals = {}
    latest = None
    for metric in metrics:
        name = metric["name"]
        if name not in UNITS:
            continue
        require(name not in totals and metric["units"] == UNITS[name])
        require(isinstance(metric["data"], list) and metric["data"])
        timestamp(doc["metricLastSampleAt"][name])
        totals[name] = 0.0
        for point in metric["data"]:
            when = dt.datetime.strptime(point["date"], "%Y-%m-%d %H:%M:%S %z")
            require(when.date() == day)
            qty = point["qty"]
            require(type(qty) in (int, float) and math.isfinite(qty) and qty >= 0)
            totals[name] += qty
            if name == "weight_body_mass" and (latest is None or when > latest[0]):
                latest = when, qty
    if not totals:
        return None

    # LifeBase uses Go math.Round, which rounds positive halves up.
    def rounded(name):
        return math.floor(totals.get(name, 0) + 0.5)

    parts = [f"steps {rounded('step_count')}", f"stand {rounded('apple_stand_hour')} h"]
    if latest:
        kg = math.floor(latest[1] * 0.45359237 * 10 + 0.5) / 10
        parts.append(f"weight {kg:.1f} kg")
    parts.extend([f"exercise {rounded('apple_exercise_time')} min",
                  f"active energy {rounded('active_energy')} kcal"])
    weekday = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")[day.weekday()]
    line = f"- {day} 23:59 {weekday} - " + ", ".join(parts)
    return revision.isoformat(), line


def digest(line):
    return hashlib.sha256(line.rstrip("\r\n").encode()).hexdigest()


def atomic_write(path, data):
    fd, tmp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


class Month:
    def __init__(self, path):
        self.path = path
        require(not path.is_symlink() and (not path.exists() or path.is_file()))
        self.original = path.read_bytes() if path.exists() else b""
        self.lines = self.original.decode().splitlines(keepends=True)

    def indices(self, day):
        return [i for i, line in enumerate(self.lines) if (m := ROW.match(line)) and m[1] == day]

    def matches(self, day, record):
        found = self.indices(day)
        return len(found) == 1 and digest(self.lines[found[0]]) == record["hash"]

    def put(self, day, line):
        found = self.indices(day)
        if found:
            i = found[0]
            old = self.lines[i]
            self.lines[i] = line + old[len(old.rstrip("\r\n")):]
            return
        newline = "\r\n" if b"\r\n" in self.original else "\n"
        i = next((i for i, row in enumerate(self.lines) if (m := ROW.match(row)) and m[1] > day), len(self.lines))
        if i and not self.lines[i-1].endswith(("\r", "\n")):
            self.lines[i-1] += newline
        self.lines.insert(i, line + newline)

    def changes(self):
        data = "".join(self.lines).encode()
        if data != self.original:
            require(not self.path.is_symlink())
            require((self.path.read_bytes() if self.path.exists() else b"") == self.original)
            return data


def run(source_dir, repo, state_dir, through, confirm=False):
    logs = repo / "Logs"
    require(repo.is_dir() and not logs.is_symlink())
    pin = str(uuid.UUID(source_dir.name))
    require(not state_dir.is_symlink() and not state_dir.resolve().is_relative_to(repo.resolve()))
    owned_path = state_dir / "owned.json"
    pending_path = state_dir / "pending.json"
    months = {}

    def month(day):
        require(dt.date.fromisoformat(day).isoformat() == day)
        key = day[:7]
        if key not in months:
            months[key] = Month(logs / f"HealthLog-{key}.md")
        return months[key]

    require(not owned_path.is_symlink() and not pending_path.is_symlink())
    owned = {}
    if owned_path.exists():
        obj = json.loads(owned_path.read_bytes())
        require(obj["pin"] == pin and isinstance(obj["days"], dict))
        owned = obj["days"]

    if confirm:
        # The wrapper supplies the exact pushed checkout, including after a
        # crash. Never consult mutable phone exports when acknowledging it.
        plan = json.loads(pending_path.read_bytes())
        require(plan["pin"] == pin and plan["through"] == through.isoformat())
        for day, record in plan["days"].items():
            require(FIRST_DAY <= day <= through.isoformat() and month(day).matches(day, record))
            if day in owned:
                require(record == owned[day] or record["revision"] > owned[day]["revision"])
            owned[day] = record
        atomic_write(owned_path, json.dumps(dict(pin=pin, days=owned), sort_keys=True).encode())
        return

    require(source_dir.is_dir() and not source_dir.is_symlink())
    # Discard any previous proposal. It may have lost a push race.
    planned = {}
    for path in sorted(source_dir.iterdir()):
        match = SOURCE.fullmatch(path.name)
        if not match or not FIRST_DAY <= match[1] <= through.isoformat():
            continue
        day = match[1]
        result = summary(path, dt.date.fromisoformat(day), pin)
        if result is None:
            continue
        revision, line = result
        log = month(day)
        previous = owned.get(day)
        if previous:
            if not log.matches(day, previous):
                raise Conflict
            if revision <= previous["revision"]:
                continue
        elif log.indices(day):
            continue
        log.put(day, line)
        planned[day] = dict(hash=digest(line), revision=revision)

    # Validate the entire batch before publishing any month. The wrapper
    # discards the private checkout if the process dies between renames.
    changes = [(log, data) for log in months.values() if (data := log.changes()) is not None]
    written = []
    had_logs = logs.exists()
    had_state = state_dir.exists()
    try:
        if changes:
            logs.mkdir(mode=0o700, exist_ok=True)
        for log, data in changes:
            existed = log.path.exists()
            atomic_write(log.path, data)
            written.append((log, existed))
        state_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        plan = dict(pin=pin, through=through.isoformat(), days=planned)
        atomic_write(pending_path, json.dumps(plan, sort_keys=True).encode())
    except OSError:
        for log, existed in reversed(written):
            if existed:
                atomic_write(log.path, log.original)
            else:
                log.path.unlink()
        if not had_logs and logs.exists():
            logs.rmdir()
        if not had_state and state_dir.exists():
            state_dir.rmdir()
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("source-dir", "repo", "state-dir"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--through", type=dt.date.fromisoformat, required=True)
    parser.add_argument("--confirm", action="store_true")
    try:
        run(**vars(parser.parse_args()))
    except Conflict:
        sys.exit(3)
    except Exception:  # Never expose private values in tracebacks or logs.
        sys.exit("Health import failed. Check snapshot, paths and ownership state.")


if __name__ == "__main__":
    main()
