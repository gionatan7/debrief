# Debrief

A native macOS app for reviewing local Git changes, and for reading what a coding agent changed and why.

- Browse staged, unstaged, and combined changes, or compare against any commit or branch, in a split or unified diff.
- Coding agents use the `debrief` CLI and bundled skill to capture a review: a What/Why note for every changed block, proposed commits, and screenshot evidence. Proposals never stage, commit, or apply anything to your repository.
- Browse repositories with optional groups, manual ordering, and name or recent sorting. Worktrees appear under their shared repository and can be switched from the header menu.

Debrief works offline. Reviews and preferences stay in `~/Library/Application Support/Debrief`, readable only by your user, and the CLI talks to the app over a same-user local socket.

## Requirements

- macOS 14 or later, with Apple's Git available at `/usr/bin/git`. A fresh Mac may require [Apple's Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools).
- To build: full Xcode 26 or later, [Bun](https://bun.sh), and Python 3.

## Install a release

Download the Apple silicon app ZIP and its checksum from the matching [GitHub Release](https://github.com/gionatan7/debrief/releases). In the download directory, run `shasum -a 256 -c` with the checksum filename. Unzip the app and move Debrief to Applications before installing the CLI. The app is ad-hoc signed. If macOS blocks the first launch, follow [Apple’s per-app opening instructions](https://support.apple.com/en-us/102445). The matching corresponding-source archive and its checksum are published alongside the app.

## Build

```sh
bash scripts/build.sh        # builds build/Debrief.app
bash scripts/build.sh test   # runs the test suite
```

## Prepare a release

Debrief packages releases locally. Use an Apple silicon Mac with Xcode 27.2 (27B52), Bun 1.3.13, and Python 3.12 or later. After auditing the exact refs and choosing the version, tag the release commit to match the app version and run:

```sh
python3 scripts/prepare-release.py v0.2.0
```

The script builds from the corresponding-source archive, runs the Swift and web suites, checks the extracted app ZIP, and writes the app ZIP, source archive, checksums, and signed update feed to the tag's subdirectory in `build/release-candidate/`. Existing candidates are protected from overwrite. The release inventory under `scripts/release-sources.json` ties the shipped JavaScript packages to their upstream sources. Rebuild from the extracted source archive with `bash scripts/build.sh package`.

Attach the verified files to the matching GitHub draft. Download the exact draft assets through a browser on a separate supported Apple silicon Mac, verify the checksums, and exercise first launch, Git browsing, CLI and skill installation, and capture and validation of a fictional review. Record the result before publishing the draft. Give any changed published build a new version and tag.

## CLI and agent skill

In Debrief's Settings, use **Install CLI…** and **Install agent skill…** to add the `debrief` command and the skill to directories you choose. Run `debrief help` for the commands.

Set `DEBRIEF_DATA_DIR` to an absolute path to use a separate data directory; the app and CLI must use the same one.

## License

[GPL-3.0](LICENSE). The app bundle includes the licenses of its third-party components.
