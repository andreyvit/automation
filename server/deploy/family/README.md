# First family-server cutover

Only run this during an approved, supervised switch. The import does not start
either bot. Never restart LifeBase. Leave the personal automation service alone.

## Before switching

1. Keep the verified source frozen. On the source Mac check the process list, launchd
   jobs and any manual supervisors. Confirm LifeBase has stopped and cannot
   restart. Freeze edits to the shared interaction spec. Check that no other
   consumer or webhook owns the family bot. Do not probe with getUpdates.
2. On the destination server use a locked system account and group named family-server, no
   extra groups, home /var/lib/family-server, shell /usr/sbin/nologin. Install
   the reviewed Linux binary at /srv/family-server/bin/family-server and unit
   under /etc/systemd/system, both root-owned. Reload systemd. Leave the unit
   disabled and inactive. Verify the dedicated forced-command SSH setup at
   /srv/automation-server/family-mac is private and readable by family-server.
   Check the pinned host and Mac helper with synthetic data before activation.
3. Require a fresh /etc/family-server path and no existing state. For an
   upgrade, preserve the DB, its queue and matching private settings. Never
   repeat this import. Keep all private files out of Git, sync and logs.

## Supervised import

From this directory on the operator Mac, run `python3 -B -m unittest` and
`go test .`. Disable shell tracing and core dumps. Privately export
`FAMILY_LEGACY_MEMBER_KEY` using a hidden prompt. Use the exact legacy
conversation key (1–32 lowercase ASCII letters). This key also becomes
`memberName`, the authenticated actor label. Check spelling against the
source since the state may omit an empty conversation. Keep the value out
of command history and unset the variable immediately after the run.

Verify the SSH aliases `family-source` and `family-destination` and noninteractive
sudo on the destination server. Prepare a private, reviewed rules JSON file
with the legacy schedule, reminder text and `enabled` set to true. Run
`go run . --supervised-cutover < /private/path/rules.json` once.
Do not run the embedded scripts separately or capture the SSH stream.

The tool checks the source Mac twice and transfers only the shared bot token, two
distinct private chat IDs, the member label, five legacy bedtime fields
and a short, reviewed summary. The original Markdown stays on the source Mac.
The exporter checks only the reminder and preference sections against
their reviewed revision. If either changes, review both privately and
update the summary and revision together before importing. Never include
implementation notes, unconfirmed requests or change history in the seed.

The tool refuses unexpected progress or queued work. The destination server checks the personal bot identity locally and installs private
0600 files in a 0700 directory. No personal credentials, diary, sessions,
history or helper path move. Rules use the legacy schedule and are enabled
on first start. T3 and transcription stay unconfigured. The DB becomes
authoritative after initialization.

LifeBase kept the next update ID in RAM only. Start at zero to receive the
oldest available Telegram update. Never drop pending updates, seek to the
tail or replace a live DB with the seed. The partner's messages before
2026-12-25T12:13:36Z go to private review without replay. This boundary rounds
up the last source log write near termination. Callbacks use separate checks.
The retired diary route counts owner updates and discards their content.
Telegram may already have expired or acknowledged older updates.

## Activation and recovery

Recheck both hosts for competing consumers immediately before an approved
start. Verify the unit with systemd-analyze, then start family-server under
supervision. Check the running binary, private state directory and polling
progress. Use the binary's -config /etc/family-server/config.json -inspect as
the service user only in a private session. Never paste its output into logs
or chat. Check quarantine, counters and queue before configuring a thread.
Verify real delivery only with separate authorization. Enable on boot after
the checks pass.

On failure stop family-server. Exit 78 blocks automatic retries on polling
conflict. Locate the competing consumer before proceeding. Preserve partial
imports privately for diagnosis. Once polling has begun keep the latest DB
and queue together, even during rollback. Restore only a compatible binary
and matching settings. If compatibility is uncertain, stay stopped.
