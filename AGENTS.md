Read [Automation by task](docs/spec/README.md) and the matching spec before changing user-visible behavior.
Update that spec when a user-visible decision changes. Keep its ID, reason, source and release status.

# Background work

- Use events instead of polling whenever possible.
- Skip work when its result is not needed. Start it when needed and stop it as soon as that changes. For example, pause UI updates while their view is hidden or occluded, and stop device work on disconnect.

# GitHub

- Commit and push each change to GitHub as soon as it is ready. Keep `origin/main` current, including server changes made in other worktrees. Merge each branch into main and push promptly.
- Check the diff and run relevant tests before pushing. Keep secrets, private data and unrelated work out of commits. Verify the remote commit. If a push fails, resolve it or report the blocker immediately.
