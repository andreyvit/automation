# Family T3 on the server

Review before provisioning. No part of the install pairs the existing T3, imports its home, changes Telegram polling, or starts family-server.

## Boundary

The installer creates a fresh non-login user, family-t3, separate from family-server. It copies the installed T3 0.1.17 runtime and native Codex 0.179.0 executable into a separate root. System binaries, libraries and Git templates mount read-only. Only the private family home and temporary storage are writable. T3 and its agents share this home, including their own login, history and T3 control plane. Keep all unrelated projects, personal skills, host secrets and bot files outside it.

The private network has only loopback. A systemd socket forwards host 127.0.0.1 port 18443 into that namespace. Local users can reach the authenticated endpoint. A second socket accepts CONNECT for a fixed list of provider names on 443. It rejects non-public IPv4 results. No host DNS, LAN, SSH agent, host loopback or device mounts are supplied to the guest. The proxy limits destination IPs, not encrypted content or shared CDN tenants. A provider that ignores HTTPS_PROXY will fail closed. Do not grant direct networking to fix this.

No peers or external MCPs are configured. The T3 gateway is off. This does **not** remove T3's internal tools or enforce one-thread access. Codex feature flags reduce tools by default. They are user-editable and do not enforce the boundary. If strict zero tools, no cross-thread reads, or protection of this instance's own login from its agents is required, stop here. Use a text-only provider with separate credential custody instead.

## Provision after approval

Use `family-host` as a placeholder for your SSH alias. From the server module on the Mac, with a fresh staging directory on the server, run

```sh
set -eu
stage=$(ssh family-host 'umask 077; mktemp -d /root/family-install.XXXXXXXX')
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o "$TMPDIR/family-t3-pair" ./deploy/family-t3
scp deploy/family-t3/{install.sh,family-t3-admin,connect.py,*.service,*.socket} "$TMPDIR/family-t3-pair" "family-host:$stage/"
ssh family-host "cd '$stage' && install -m 0755 family-t3-pair /usr/local/bin/ && bash install.sh"
```

Installer is for a fresh system account and install directory. Inspect partial installs before retrying. It starts only the new isolated environment. The T3 process discards startup output because serve can print a pairing credential. For a health check run

```sh
ssh family-host 'systemctl is-active family-t3.service family-t3-in.socket family-t3-out.socket && curl -fsS -o /dev/null http://127.0.0.1:18443/'
```

Before login check namespace separation and confirm only the two intended private listeners. In a root shell on the server run

```sh
pid=$(systemctl show family-t3 -p MainPID --value)
test "$pid" -gt 1
test "$(readlink /proc/$pid/ns/net)" != "$(readlink /proc/1/ns/net)"
nsenter -t "$pid" -n ip route
nsenter -t "$pid" -n ss -lnt
test ! -e /proc/$pid/root/root/.t3
test ! -e /proc/$pid/root/etc/family-server
test ! -e /proc/$pid/root/var/lib/family-server
test ! -e /proc/$pid/root/run/dbus
nsenter -t "$pid" -n curl -sS -o /dev/null --proxy http://127.0.0.1:18444 --noproxy "" --max-time 5 -w '%{http_connect}\n' https://example.org/
```

Expect no default route and a 403 CONNECT refusal with curl failure. Stop if these checks fail. Confirm the host listener binds only 127.0.0.1. Never test by sending private family content.

## Independent login and UI

1. In your own interactive terminal run `ssh -t family-host /usr/local/sbin/family-t3-admin login`. Authorize the displayed device flow in the intended ChatGPT account. Keep the code in that terminal. Do not forward it to an agent. If device login is disabled, the account owner must enable it or choose another supported login. Never copy root's auth file.
2. Run `ssh family-host '/usr/local/sbin/family-t3-admin status && systemctl restart family-t3.service'`. Check health again. The admin command enters the service namespaces and drops to the dedicated UID. It does not run inside the service cgroup.
3. Keep a Mac terminal open with `ssh -NT -o ExitOnForwardFailure=yes -L 127.0.0.1:18443:127.0.0.1:18443 family-host`. Use T3 Settings → Environments → Add environment, manual Host `http://127.0.0.1:18443`. In a second Mac terminal run `ssh -T family-host /usr/local/sbin/family-t3-admin ui | pbcopy`. Paste into Pairing code, submit and clear with `pbcopy </dev/null`. This creates a client connection. Never use environment link, SSH auto-install or Connect. Keep clipboard history off. The token expires in five minutes.
4. If the desktop requires broader permissions, first try the tunneled web UI at `http://127.0.0.1:18443/pair` with a fresh UI code. Both tokens deliberately grant only orchestration read and operate. Do not broaden the bridge. Verify project creation and provider selection before proceeding. Use `/home/family/project`, Codex, approval-required, a new thread and a synthetic turn. Verify the provider is authenticated, no peers or external MCPs appear, and the same thread survives a restart.

## Separate family-server pairing

After family-server has its own account and private state directory, run on the server while that service is stopped

```bash
set -o pipefail
/usr/local/sbin/family-t3-admin bridge | runuser -u family-server -- /usr/local/bin/family-t3-pair /var/lib/family-server/t3-session.json
```

The helper refuses root and existing files. It calls Pair and Check. If Check fails after Pair, investigate the new file and revoke the session before replacing it. Keep the existing migration and cutover procedure separate. Set T3URL to `http://127.0.0.1:18443`, T3CredentialFile to `/var/lib/family-server/t3-session.json` and Thread to the bare new thread ID in the private family-server config. Never use the primary bridge session. Verify the dedicated thread with synthetic data before enabling real traffic.

## Panel and limits

Use only a reviewed, family-specific instruction in the private project. For a local review, have T3 delegate independent Codex reviews inside this environment with approval-required, inspect the proposed change and let the owner decide. Check local delegate and wait with synthetic data first. T3 delegation uses its built-in orchestration tools, independent of Codex native multi-agent. No external MCP, remote delegation, peer link, device access or personal skills are needed. Other local threads can be visible. Keep only this family's material here. Codex-only review does not provide the full multi-provider Panel roster. Do not give agents the family-server approval socket. The owner approves through the separate review path.

To stop the new environment without removing data, run `systemctl disable --now family-t3-in.socket family-t3.service` then `systemctl stop family-t3-in.service family-t3-out.socket 'family-t3-out@*.service'`. Close the Mac tunnel. The separate home and sessions remain. Revoke them before retirement.
