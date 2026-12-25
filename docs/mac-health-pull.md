# Mac Health pull

The Mac stages finalized Automation Mobile snapshots privately. LifeBase still reads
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

The SSH reader runs in memory and reads only the pinned directory. A missing
directory or no complete days is a successful no-op. The agent does not delete
local days when server files disappear. It skips unchanged files using the
server inode, mtime and size, assuming atomic server replacement. A change of
Mac time zone triggers a refresh.

The Mac checks the contract envelope and phone midnight again. It trusts the
server's metric merge. It preserves JSON bytes, sets the file mtime to the latest
of queriedThrough and both next midnights, then atomically renames the synced
0600 temp file. A source marker in an extended attribute identifies files the
bridge owns. Unmarked exports, invalid snapshots and stale revisions fail closed.
A failure can defer later days until the next successful run.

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
A zero exit code confirms a successful check, not that uploads exist.

```sh
job="gui/$(id -u)/com.andreyvit.automation.health-pull"
launchctl print "$job" | grep -E 'runs =|last exit code|run interval'
launchctl kickstart "$job"  # request another check
```

To stop, run `launchctl bootout "$job"` and move
`~/Library/LaunchAgents/com.andreyvit.automation.health-pull.plist` outside
LaunchAgents. To reinstall, also move the installed `health_pull.py` out of
HealthPull, then run the installer. Keep the private day directories intact.
