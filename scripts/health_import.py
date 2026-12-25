"""Generate LifeBase HealthLog rows and daily archives from one pinned Skiros installation.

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
LOG_METRICS = {"step_count", "apple_stand_hour", "apple_exercise_time", "active_energy", "weight_body_mass"}
UNITS = {
    "step_count": "count", "apple_stand_hour": "count", "apple_exercise_time": "min",
    "active_energy": "kcal", "weight_body_mass": "lb", "sleep_analysis": "hr",
    "resting_heart_rate": "count/min", "heart_rate_variability": "ms", "heart_rate": "count/min",
    "apple_stand_time": "min", "apple_sleeping_wrist_temperature": "degF", "blood_oxygen_saturation": "%",
    "breathing_disturbances": "count", "flights_climbed": "count", "time_in_daylight": "min",
    "walking_asymmetry_percentage": "%", "walking_double_support_percentage": "%",
    "walking_heart_rate_average": "count/min", "walking_running_distance": "mi", "walking_speed": "mi/hr",
    "walking_step_length": "in", "running_stride_length": "m", "running_ground_contact_time": "ms",
    "running_vertical_oscillation": "cm", "running_speed": "mi/hr", "running_power": "W",
    "running_cadence": "count/min",
}


def unique_keys(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs))
    return obj


def invalid_constant(_):
    raise ValueError("invalid JSON number")


def read_json(raw):
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_keys, parse_constant=invalid_constant)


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


def snapshot(path, day, pin):
    require(not path.is_symlink() and path.is_file())
    with path.open("rb") as source:
        raw = source.read((16 << 20) + 1)
    require(len(raw) <= 16 << 20)
    doc = read_json(raw)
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
    by_name = {}
    totals = {}
    latest = None
    for metric in metrics:
        name = metric["name"]
        require(isinstance(name, str) and name.strip() and name not in by_name)
        require(isinstance(metric["units"], str) and metric["units"].strip())
        if name in UNITS:
            require(metric["units"] == UNITS[name])
        require(isinstance(metric["data"], list) and metric["data"])
        timestamp(doc["metricLastSampleAt"][name])
        by_name[name] = metric
        for point in metric["data"]:
            when = dt.datetime.strptime(point["date"], "%Y-%m-%d %H:%M:%S %z")
            require(when.date() == day)
            require(isinstance(point.get("source", ""), str))
            # Future server-validated metrics may have their own row shape.
            if name not in UNITS:
                continue
            fields = ("qty",)
            if name == "heart_rate":
                fields = ("Min", "Avg", "Max")
            elif name == "sleep_analysis":
                for field in ("sleepStart", "sleepEnd", "inBedStart", "inBedEnd"):
                    dt.datetime.strptime(point[field], "%Y-%m-%d %H:%M:%S %z")
                fields = ("totalSleep", "asleep", "awake", "inBed", "core", "deep", "rem")
            for field in fields:
                require(type(point[field]) in (int, float) and math.isfinite(point[field]))
            if name in LOG_METRICS:
                qty = point["qty"]
                require(qty >= 0)
                totals[name] = totals.get(name, 0.0) + qty
                if name == "weight_body_mass" and (latest is None or when > latest[0]):
                    latest = when, qty
    require(by_name.keys() == doc["metricLastSampleAt"].keys())
    return revision.isoformat(), raw, by_name, summary(day, totals, latest) if totals else None


def summary(day, totals, latest):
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
    return line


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


def archive_path(repo, day):
    # Validate the date before using any part of a state key as a path.
    require(dt.date.fromisoformat(day).isoformat() == day and day >= FIRST_DAY)
    folder = repo
    for component in ("Archive", "Health", day[:4]):
        folder /= component
        require(not folder.is_symlink() and (not folder.exists() or folder.is_dir()))
    path = folder / f"HealthAutoExport-{day}.json"
    require(not path.is_symlink() and (not path.exists() or path.is_file()))
    return path


def file_hash(raw):
    return hashlib.sha256(raw).hexdigest()


def records(obj, key):
    entries = obj[key]
    require(isinstance(entries, dict))
    for day, item in entries.items():
        require(dt.date.fromisoformat(day).isoformat() == day and day >= FIRST_DAY)
        require(set(item) == {"hash", "revision"} and re.fullmatch("[a-f0-9]{64}", item["hash"]))
        require(timestamp(item["revision"]).isoformat() == item["revision"])
    return entries


def run(source_dir, repo, state_dir, through, confirm=False):
    logs = repo / "Logs"
    require(repo.is_dir() and not repo.is_symlink() and not logs.is_symlink())
    pin = str(uuid.UUID(source_dir.name))
    require(not state_dir.is_symlink() and not state_dir.resolve().is_relative_to(repo.resolve()))
    owned_path = state_dir / "owned.json"
    pending_path = state_dir / "pending.json"
    months = {}

    def month(day):
        key = day[:7]
        if key not in months:
            months[key] = Month(logs / f"HealthLog-{key}.md")
        return months[key]

    def load(path):
        obj = read_json(path.read_bytes())
        if path == pending_path:
            require(obj["through"] == through.isoformat())
        require(obj["pin"] == pin)
        # The original row-only writer did not have an archives map.
        obj.setdefault("archives", {})
        return records(obj, "days"), records(obj, "archives")

    require(not owned_path.is_symlink() and not pending_path.is_symlink())
    owned, archives = load(owned_path) if owned_path.exists() else ({}, {})
    if confirm:
        # Confirm against the pushed checkout, never against mutable uploads.
        days, files = load(pending_path)
        for current, additions in ((owned, days), (archives, files)):
            for day, record in additions.items():
                require(day <= through.isoformat())
                if current is owned:
                    require(month(day).matches(day, record))
                else:
                    require(file_hash(archive_path(repo, day).read_bytes()) == record["hash"])
                if day in current:
                    require(record == current[day] or record["revision"] > current[day]["revision"])
                current[day] = record
        state = dict(pin=pin, days=owned, archives=archives)
        atomic_write(owned_path, json.dumps(state, sort_keys=True).encode())
        return

    require(source_dir.is_dir() and not source_dir.is_symlink())
    # Ownership survives gaps and partial uploads. Check the whole batch
    # before applying any corrections, even for days absent from the source.
    cutoff = through.isoformat()
    for day, record in owned.items():
        if day <= cutoff and not month(day).matches(day, record):
            raise Conflict
    for day, record in archives.items():
        if day <= cutoff:
            target = archive_path(repo, day)
            if not target.exists() or file_hash(target.read_bytes()) != record["hash"]:
                raise Conflict

    planned, files, changes = {}, {}, []
    for path in sorted(source_dir.iterdir()):
        match = SOURCE.fullmatch(path.name)
        if not match or not FIRST_DAY <= match[1] <= cutoff:
            continue
        day = match[1]
        result = snapshot(path, dt.date.fromisoformat(day), pin)
        if result is None:
            continue
        revision, raw, metrics, line = result
        archived = archives.get(day)
        previous = owned.get(day)
        if archived and revision == archived["revision"]:
            continue
        target = archive_path(repo, day)
        before = target.read_bytes() if target.exists() else None
        if not archived and before is not None and before != raw:
            raise Conflict

        # Existing row-only ownership also establishes a lower bound on
        # the first raw export. Never roll either side back independently.
        if any(record and revision < record["revision"] for record in (previous, archived)):
            continue
        if archived:
            # Recheck the exact bytes used as the base for replacement.
            if before is None or file_hash(before) != archived["hash"]:
                raise Conflict
            old = {m["name"]: m for m in read_json(before)["data"]["metrics"]}
            if not old.keys() <= metrics.keys():
                continue
            if old == metrics:
                continue  # The phone queried again without changing measurements.
        if before != raw:
            changes.append((target, before, raw))
        files[day] = dict(hash=file_hash(raw), revision=revision)

        if line is None:
            continue
        log = month(day)
        if previous:
            if revision == previous["revision"]:
                require(previous["hash"] == digest(line))
                continue
        elif log.indices(day):
            continue
        log.put(day, line)
        planned[day] = dict(hash=digest(line), revision=revision)

    for log in months.values():
        data = log.changes()
        if data is not None:
            changes.append((log.path, log.original if log.path.exists() else None, data))
    plan = dict(pin=pin, through=through.isoformat(), days=planned, archives=files)
    publish(changes, pending_path, json.dumps(plan, sort_keys=True).encode())


def publish(changes, pending_path, plan):
    # Validate first. Roll back write errors. After a process crash the
    # wrapper discards this private checkout before generating again.
    written, created = [], []
    try:
        for path, original, data in changes:
            missing = []
            folder = path.parent
            while not folder.exists():
                missing.append(folder)
                folder = folder.parent
            for directory in reversed(missing):
                directory.mkdir(mode=0o700)
                created.append(directory)
            if path.is_symlink() or (path.read_bytes() if path.exists() else None) != original:
                raise Conflict
            atomic_write(path, data)
            written.append((path, original))
        if not pending_path.parent.exists():
            pending_path.parent.mkdir(mode=0o700, parents=True)
            created.append(pending_path.parent)
        atomic_write(pending_path, plan)
    except (Conflict, OSError):
        for path, original in reversed(written):
            if original is None:
                path.unlink()
            else:
                atomic_write(path, original)
        for directory in reversed(created):
            directory.rmdir()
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
