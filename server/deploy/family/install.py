import json
import os
from pathlib import Path
import pwd
import subprocess
import sys


def install(root, state, account, payload, rules, personal):
    token = payload["token"]
    if not personal or personal.partition(":")[0] == token.partition(":")[0]:
        raise ValueError("bot identity check failed")
    if state.is_symlink() or (state.exists() and any(state.iterdir())):
        raise ValueError("existing state")
    config = dict(stateFile=str(state / "state.db"), initialOffset=0,
                  quarantineBefore="2026-12-25T12:13:36Z", thread="",
                  initialNight=payload["initialNight"],
                  memberName=payload["memberName"],
                  memberID=payload["memberID"], ownerID=payload["ownerID"],
                  tokenFile=str(root / "token"), specFile=str(root / "spec.md"),
                  rulesFile=str(root / "rules.json"))
    # Keep the directory root-only until all files are complete. Never replace.
    root.mkdir(mode=0o700)
    for name, text in [("token", token), ("spec.md", payload["spec"]),
                       ("rules.json", json.dumps(rules)),
                       ("config.json", json.dumps(config))]:
        with (root / name).open("x", encoding="utf-8") as f:
            os.fchmod(f.fileno(), 0o600)
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
            os.fchown(f.fileno(), account.pw_uid, account.pw_gid)
    os.chown(root, account.pw_uid, account.pw_gid)


if __name__ == "__main__":
    os.umask(0o077)
    payload, rules = map(json.loads, sys.stdin)
    account = pwd.getpwnam("family-server")
    personal = json.loads(Path("/etc/automation-server/config.json").read_bytes())["TelegramToken"]
    status = subprocess.check_output(["systemctl", "show", "family-server",
                                      "-p", "ActiveState", "--value"])
    if status.strip() != b"inactive" or subprocess.run(
            ["pgrep", "-x", "family-server"], stdout=subprocess.DEVNULL).returncode != 1:
        sys.exit(1)
    install(Path("/etc/family-server"), Path("/var/lib/family-server"),
            account, payload, rules, personal)
