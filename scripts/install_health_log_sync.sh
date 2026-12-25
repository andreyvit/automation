#!/bin/bash
# Install or update the HealthLog job on Skiros. Run from the Mac that holds the phone pin.
# Never starts the job, enables its timer or switches it to live pushes.
set -euo pipefail
cd "$(dirname "$0")"
pin="$HOME/.config/automation-mobile/health-installation-id"
files=(health_log_sync.py health_import.py health-log.service health-log.timer)
[[ -s $pin ]] || { echo "Missing phone pin" >&2; exit 1; }
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp "${files[@]}" "$stage/"
tr 'A-F' 'a-f' < "$pin" > "$stage/installation-id"
COPYFILE_DISABLE=1 tar -C "$stage" -cf - "${files[@]}" installation-id | ssh -T -oBatchMode=yes skiros '
set -euo pipefail
umask 077
in=$(mktemp -d)
trap "rm -rf \"$in\"" EXIT
tar -C "$in" --no-same-owner -xf -
# Changing phones needs a deliberate decision about existing rows.
if [[ -e /etc/health-log/installation-id ]] && ! cmp -s "$in/installation-id" /etc/health-log/installation-id; then
  echo "A different phone is already selected" >&2
  exit 1
fi
install -d -m 700 /etc/health-log
install -d -m 755 /usr/local/lib/health-log
install -m 600 "$in/installation-id" /etc/health-log/installation-id
install -m 644 "$in/health_log_sync.py" "$in/health_import.py" /usr/local/lib/health-log/
install -m 644 "$in/health-log.service" "$in/health-log.timer" /etc/systemd/system/
systemctl daemon-reload
echo "Installed. Timer: $(systemctl is-enabled health-log.timer || true)"
'
