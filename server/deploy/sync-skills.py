#!/usr/bin/python3
"""Maintain Skiros global skills without replacing unrelated entries."""
from pathlib import Path
import subprocess
import sys

home = Path.home()
env = home / "env"
extra = env / "skills.d"


def update(repo):
    def git(*args):
        return subprocess.check_output(["git", "-C", repo, *args], text=True).strip()
    if git("status", "--porcelain") or git("symbolic-ref", "--short", "HEAD") != git("symbolic-ref", "--short", "refs/remotes/origin/HEAD").removeprefix("origin/"):
        raise RuntimeError("local changes or non-default branch")
    git("pull", "--quiet", "--ff-only", "--no-recurse-submodules")


def reconcile():
    skills = {}
    for root in [env / "skills", *sorted(p for p in extra.glob("*") if p.is_symlink() and not p.name.startswith("."))]:
        for src in sorted(root.glob("*")):
            if src.name != "synced" and not src.name.startswith(".") and (src / "SKILL.md").is_file():
                skills.setdefault(src.name, src)
    for folder in [".agents/skills", ".claude/skills", ".grok/skills", ".cursor/skills", ".config/opencode/skills"]:
        dest = home / folder
        dest.mkdir(parents=True, exist_ok=True)
        for link in dest.iterdir():
            if not link.is_symlink() or link.name.startswith(".") or link.name == "synced":
                continue
            old = link.readlink()
            managed = old.name == link.name and (old.parent == env / "skills" or old.parent.parent == extra)
            if managed and old != skills.get(link.name):
                link.unlink()
        for name, src in skills.items():
            link = dest / name
            if not link.is_symlink() and not link.exists():
                link.symlink_to(src)
    config = home / ".gemini/config"
    for folder in [config, *home.glob(".t3/userdata/providers/antigravity/*/config")]:
        folder.mkdir(parents=True, exist_ok=True)
        link = folder / "skills.json"
        if not link.is_symlink() and not link.exists():
            link.symlink_to(env / "config/gemini-skills.json")
    print(f"Discovered {len(skills)} skills")


if __name__ == "__main__":
    failed = False
    for repo in [env, home / "Developer/andreyvit/zoo"]:
        try:
            update(repo)
        except (RuntimeError, subprocess.CalledProcessError) as error:
            print(f"Skipped {repo}: {error}", file=sys.stderr)
            failed = True
    reconcile()
    sys.exit(int(failed))
