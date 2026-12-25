import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys


def require(ok):
    if not ok:
        raise ValueError("source precondition failed")


def stopped():
    require(subprocess.run(["pgrep", "-ix", "lifebase"],
                           stdout=subprocess.DEVNULL).returncode == 1)
    jobs = subprocess.check_output(["launchctl", "list"])
    require(b"lifebase" not in jobs.lower())


def field(text, key):
    # Accept only the simple scalar syntax in the verified legacy files.
    lines = [line for line in text.splitlines() if line.startswith(key + ":")]
    require(len(lines) == 1)
    value = lines[0].split(":", 1)[1].strip()
    return json.loads(value) if value.startswith('"') else value


def reviewed_sections(document):
    # Match exactly one section per role. Reject ambiguous or nested material.
    sections = {}
    for block in re.split(r"(?m)^## ", document)[1:]:
        heading, _, body = block.partition("\n")
        for role, marker in (("behavior", "reminder"), ("preferences", "preference")):
            if marker in heading.casefold():
                require(role not in sections and body.strip())
                require(not re.search(r"(?m)^#", body))
                sections[role] = block.strip()
    require(set(sections) == {"behavior", "preferences"})
    return sections


def revision(sections):
    data = json.dumps(sections, sort_keys=True, ensure_ascii=False)
    return hashlib.sha256(data.encode()).hexdigest()


# Pin only the two reviewed sections. No legacy prose goes into the seed.
REVIEWED_REVISION = "a9b8a5ac247e6bb098e4b087babd9bab606b9b3b10bc8e948613dbdad1185098"

SEED = """# Current behavior

Use the active rules and night state for times and amounts. The member confirms
arrival. Stop reminders for that night on confirmation. A snooze delays the
next reminder only. The displayed fine is a joke and never a debt.

## Preferences

Keep reminders playful. Treat a request as a proposal until confirmed.
Do not assume that a one-night decision changes future nights.
"""


def seed(document):
    require(revision(reviewed_sections(document)) == REVIEWED_REVISION)
    return SEED


def export(root, member):
    require(re.fullmatch(r"[a-z]{1,32}", member))
    config = (root / "lifebase.yaml").read_text()
    require(field(config, "state_file") == "lifebase-state.json")
    require(field(config, "secrets_file") == "lifebase-secrets.yaml")
    secrets = (root / "lifebase-secrets.yaml").read_text()
    token = field(secrets, "TELEGRAM_BOT_TOKEN")
    require(re.fullmatch(r"[0-9]+:[a-zA-Z0-9_-]+", token))
    owner = int(field(secrets, "TELEGRAM_CHAT_ID"))
    partner = int(field(secrets, "BEDTIME_TELEGRAM_CHAT_ID"))
    require(owner != partner and min(owner, partner) > 0)
    state = json.loads((root / "lifebase-state.json").read_bytes())
    require(not state.get(member) and not state.get("pending_telegram_images"))
    require(not any("offset" in k.lower() for k in state))
    night = state["bedtime"]
    require(type(night["button_sent"]) is bool)
    require(set(night) <= {"night", "button_sent", "arrived_at", "last_reminder", "snoozed_until"})
    require(all(isinstance(v, str) for k, v in night.items() if k != "button_sent"))
    spec = seed((root / "Details/WifeInteractions.md").read_text())
    return dict(token=token, ownerID=owner, memberID=partner, memberName=member,
                initialNight=night, spec=spec)


if __name__ == "__main__":
    if sys.stdout.isatty():
        sys.exit(1)
    stopped()
    payload = export(Path.home() / "me", sys.stdin.read(33))
    stopped()
    json.dump(payload, sys.stdout)
