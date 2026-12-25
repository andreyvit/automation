#!/bin/bash
# One-time install on the server (Debian 13). Never touch the primary instance.
set -euo pipefail
cd "$(dirname "$0")"
[[ $EUID = 0 ]]
root=/var/lib/family-t3-root
runtime=/root/.t3/runtime/versions/0.1.17
vendor=/opt/node-v24.24.0/lib/node_modules/@openai/codex/node_modules/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin
for file in "$runtime/t3" "$vendor/codex" /usr/bin/socat /usr/bin/python3 /usr/lib/systemd/systemd-socket-proxyd; do
  test -x "$file"
done
[[ ! -e $root && ! -e /usr/local/sbin/family-t3-admin ]]
! getent passwd family-t3 >/dev/null || exit 1
for unit in family-t3.service family-t3-in.socket family-t3-in.service family-t3-out.socket family-t3-out@.service; do
  [[ ! -e /etc/systemd/system/$unit ]]
done
useradd --system --user-group --no-create-home --home-dir /home/family --shell /usr/sbin/nologin family-t3
install -d -m 0755 "$root"/{usr/bin,usr/lib,usr/lib64,usr/share/git-core,dev,proc,sys,run/egress,tmp,var/tmp,etc/ssl/certs,home,opt/bin}
ln -s usr/bin "$root/bin"
ln -s usr/lib "$root/lib"
ln -s usr/lib64 "$root/lib64"
cp -a "$runtime" "$root/opt/t3"
chown -hR root:root "$root/opt/t3"
chmod -R a+rX,go-w "$root/opt/t3"
install -m 0755 "$vendor/codex" "$root/opt/bin/codex"
install -m 0644 /etc/ssl/certs/ca-certificates.crt "$root/etc/ssl/certs/"
printf '127.0.0.1 localhost\n' > "$root/etc/hosts"
printf 'root:x:0:0:root:/root:/bin/false\n' > "$root/etc/passwd"
getent passwd family-t3 >> "$root/etc/passwd"
getent group family-t3 > "$root/etc/group"
home=$root/home/family
install -d -o family-t3 -g family-t3 -m 0700 "$home" "$home/project" "$home/.codex" "$home/.t3" "$home/.t3/userdata"
cat > "$home/.codex/config.toml" <<'EOF'
approval_policy = "never"
sandbox_mode = "read-only"
web_search = "disabled"
[features]
apps = false
plugins = false
hooks = false
shell_tool = false
unified_exec = false
browser_use = false
browser_use_external = false
computer_use = false
image_generation = false
multi_agent = false
EOF
echo '{"mcpGatewayEnabled":false,"mcpServers":{},"workflowsEnabled":false,"providerInstances":{"codex":{"driver":"codex","enabled":true}}}' > "$home/.t3/userdata/settings.json"
chown family-t3:family-t3 "$home/.t3/userdata/settings.json" "$home/.codex/config.toml"
install -D -m 0644 connect.py /usr/local/lib/family-t3/connect.py
install -m 0700 family-t3-admin /usr/local/sbin/
install -m 0644 *.service *.socket /etc/systemd/system/
systemctl daemon-reload
systemd-analyze verify /etc/systemd/system/family-t3*.{service,socket}
systemctl enable --now family-t3.service family-t3-in.socket
