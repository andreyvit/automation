# Mac Health pull

The Mac stages completed days privately and keeps a separate preview for Chief. LifeBase still reads
the existing Health Auto Export writer's iCloud folder. This agent never writes
there or edits LifeBase config. Staging alone does **not** update HealthLog.
Before a separate cutover, check historical coverage and stop competing writers.
LifeBase skips days it has already logged, even after late Watch corrections.

## Source and destination

Supply the paired phone's installation UUID as the only line in
`~/.config/automation-mobile/health-installation-id` (mode 0600).
The agent reads the pin on each run and normalizes it to lowercase. It never
discovers devices by scanning uploads. A new pin gets a separate directory.

- Skiros via `ssh skiros` — `/srv/automation-server/data/health/<uuid>/`
- Mac — `~/Library/Application Support/Automation/HealthPull/<uuid>/`
- Both use `HealthAutoExport-YYYY-MM-DD.json`.

The SSH reader runs in memory and reads only the pinned directory. If the
directory is missing or contains no matching exports, the pull reports
`no_matching_phone`. Check the pin and the first phone upload. Never select
another phone automatically. A partial day alone can establish a match.
The agent does not delete local completed days when server files disappear.
It skips unchanged completed files using the
server inode, mtime and size, assuming atomic server replacement. A change of
Mac time zone triggers a refresh.

The Mac checks the contract envelope and phone midnight again. It trusts the
server's metric merge. It preserves JSON bytes, sets the file mtime to the latest
of queriedThrough and both next midnights, then atomically renames the synced
0600 temp file. A source marker in an extended attribute identifies files the
bridge owns. Unmarked exports, invalid snapshots and stale revisions fail closed.
A bad day fails the check but does not block later days. The next run retries
failed days. A broken connection can still interrupt the rest of a transfer.

## Today's preview for Chief

Only the pinned phone's incomplete snapshot for its current local date goes
to `HealthPull/Chief/<uuid>/today.json`. It is private, outside the completed
inbox, and never a LifeBase input. The next pull drops an expired preview.
Sleep or a failed pull can leave the file behind. Never rely on its name alone.

Use `health_pull.read_today(folder, device, now)` with the pinned device,
its complete-day folder and the current time with UTC offset. It returns the
original JSON bytes or no result after phone midnight or when a completed
file exists. Check `queriedThrough` before answering and identify the snapshot
as partial. A missing or stale preview does not mean zero activity.

## Status

`HealthPull/status.json` is a private report for the job. It contains only UTC
`lastAttempt`, `lastSuccess` (null until the first successful check), and
`errors`. A failed check retains the previous success. The times describe
the pull, not how current the measurements are. If the report stops updating,
check the job and directory permissions.

- `configuration` — check the pin, local directory and time zone.
- `transfer` — check SSH access and the server reader.
- `no_matching_phone` — no matching exports under the pinned installation.
- `remote_day` — a server file could not be read or decoded.
- `invalid_or_unwritable_day` — a snapshot failed validation or safe publication.
- `preview` — the helper could not safely check or retire the preview.

## Operation

Requires Mac Python 3.9+ with zoneinfo, Python 3 on Skiros, and working
noninteractive SSH with a known host key. From the repo root, run

```sh
/usr/bin/python3 -B scripts/test_health_pull.py
/usr/bin/python3 -B scripts/install_health_pull.py
```

The installer pulls once, copies the script outside the repo, and registers a
per-user LaunchAgent at login and hourly while logged in. It refuses to replace
an existing installation. No snapshot contents or device IDs go to logs.
A zero exit code can mean every completed file was already current.
Updating the checkout does not update an installed copy.

```sh
job="gui/$(id -u)/com.andreyvit.automation.health-pull"
launchctl print "$job" | grep -E 'runs =|last exit code|run interval'
launchctl kickstart "$job"  # request another check
```

To stop, run `launchctl bootout "$job"` and move
`~/Library/LaunchAgents/com.andreyvit.automation.health-pull.plist` outside
LaunchAgents. To reinstall, also move the installed `health_pull.py` out of
HealthPull, then run the installer. Keep the private day directories intact.
