"""Install a new per-user LaunchAgent. Refuse to replace an existing install."""
import os
from pathlib import Path
import plistlib
import subprocess

from health_pull import ROOT, main

LABEL = "com.andreyvit.automation.health-pull"
job = Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")
script = ROOT / "health_pull.py"

if __name__ == "__main__":
    os.umask(0o077)
    if job.exists() or script.exists():
        raise SystemExit("Health pull already installed")
    try:
        main()  # Validate the pin, private folder and SSH before scheduling.
    except Exception:
        raise SystemExit("Health pull preflight failed")
    with script.open("xb") as dest:
        dest.write(Path(__file__).with_name(script.name).read_bytes())
    job.parent.mkdir(parents=True, exist_ok=True)
    with job.open("xb") as dest:
        plistlib.dump(dict(Label=LABEL,
                           ProgramArguments=["/usr/bin/python3", "-B", str(script)],
                           RunAtLoad=True, StartInterval=3600, ProcessType="Background",
                           StandardOutPath="/dev/null", StandardErrorPath="/dev/null"), dest)
    subprocess.run(["/bin/launchctl", "bootstrap", f"gui/{os.getuid()}", str(job)], check=True)
