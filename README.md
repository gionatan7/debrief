# Debrief

A native macOS app for reviewing local Git changes, and for reading what a coding agent changed and why.

- Browse staged, unstaged, and combined changes, or compare against any commit or branch, in a split or unified diff.
- Coding agents use the `debrief` CLI and bundled skill to capture a review: a What/Why note for every changed block, proposed commits, and screenshot evidence. Proposals never stage, commit, or apply anything to your repository.
- Browse repositories with optional groups, manual ordering, and name or recent sorting. Worktrees appear under their shared repository and can be switched from the header menu.

Debrief works offline. Reviews and preferences stay in `~/Library/Application Support/Debrief`, readable only by your user, and the CLI talks to the app over a same-user local socket.

## Requirements

- macOS 14 or later
- To build: Xcode 26 or later and [Bun](https://bun.sh)

## Build

```sh
bash scripts/build.sh        # builds build/Debrief.app
bash scripts/build.sh test   # runs the test suite
```

## CLI and agent skill

In Debrief's Settings, use **Install CLI…** and **Install agent skill…** to add the `debrief` command and the skill to directories you choose. Run `debrief help` for the commands.

Set `DEBRIEF_DATA_DIR` to an absolute path to use a separate data directory; the app and CLI must use the same one.

## License

[GPL-3.0](LICENSE). The app bundle includes the licenses of its third-party components.
