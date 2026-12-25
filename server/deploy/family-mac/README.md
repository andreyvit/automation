# Family Mac reminder

The dedicated SSH endpoint and GUI LaunchAgent passed a no-popup check on 25 December 2026. No live reminder, snooze or cancellation was tested. The existing GUI bridge accepts lock requests and keeps the helper running after disconnect. This separate bridge only launches the installed executable with `--remind` and one encoded warning.

## Installation

1. On the Mac verify `~/.local/bin/lifebase-bedtime-mac` and Python 3.9+. Install `reminder.py` as `~/.local/bin/family-reminder.py` (0700). The GUI user's `~/Library/LaunchAgents/local.family-reminder.plist` has label `local.family-reminder`, RunAtLoad and KeepAlive enabled, and LimitLoadToSessionType set to Aqua. ProgramArguments are `/usr/bin/python3`, `-I`, the absolute script path and `--serve`. Bootstrap it in that user's GUI domain. Keep the old service and socket intact.

2. On the server generate a dedicated Ed25519 identity in `/srv/automation-server/family-mac` (root:family-server 0750). The private key stays on the server (family-server 0600). Append only the public key to the Mac user's authorized_keys with the private source IP and forced command below. Keep other entries intact.

       from="<source-IP>",restrict,command="/usr/bin/python3 -I ~/.local/bin/family-reminder.py --client" ssh-ed25519 <public-key> family-reminder-only

3. Pin the verified Mac host key in known_hosts. Use root:family-server 0640 for known_hosts and ssh_config. No service home, SSH agent or additional group membership is needed.

       Host family-mac
           HostName <private-IP>
           User <GUI-user>
           IdentityFile /srv/automation-server/family-mac/id_ed25519
           UserKnownHostsFile /srv/automation-server/family-mac/known_hosts
           GlobalKnownHostsFile /dev/null
           UpdateHostKeys no
           BatchMode yes
           IdentitiesOnly yes
           IdentityAgent none
           StrictHostKeyChecking yes
           ClearAllForwardings yes
           ConnectTimeout 5
           RequestTTY no

## No-popup verification

Run as family-server on the server. Expect status 0 then 2. The forced command sends a fixed socket probe for the first request. The GUI agent checks that the helper is a regular executable file without running it. The second request must be refused before socket access. An unrestricted shell would return 1 for both.

    /usr/bin/ssh -F /srv/automation-server/family-mac/ssh_config -T family-mac /usr/bin/false check </dev/null
    /usr/bin/ssh -F /srv/automation-server/family-mac/ssh_config -T family-mac /usr/bin/false rejected </dev/null

Cancel the Show context on arrival. SSH stdin stays open after one raw URL-base64 line (up to 1024 UTF-8 bytes before encoding). EOF closes the socket and the GUI agent stops its child. Network loss may delay EOF. The GUI agent caps execution at 19 seconds and Show caps the whole attempt at 22 seconds. Exit 0 means dismissed or expired, 10 means snoozed. Treat other results as uncertain and avoid immediate retry.

Run `python3 -B -m unittest` here and `go test ./internal/familymac` in the server directory. Both use fakes.

## Rollback

Disable reminder dispatch and let active attempts finish. On the Mac remove only the authorized_keys line matching the server's dedicated id_ed25519.pub and the forced command above. Run `launchctl bootout gui/$(id -u)/local.family-reminder` as the GUI user. Remove the new plist, family-reminder.py and `~/Library/Application Support/FamilyReminder/reminder.sock`. Remove its directory if empty. Keep the original helper and LifeBase service. On the server remove only id_ed25519, id_ed25519.pub, ssh_config and known_hosts from the family-mac directory, then remove that directory if empty.
