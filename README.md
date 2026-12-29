# Diff Bar

A macOS menu bar app that shows uncommitted and unpushed work across every git repo in `~/Documents`.

<img src="docs/screenshot.png" alt="Diff Bar's menu bar item above its panel, which lists three repos with their changed files and unpushed commits" width="440">

The menu bar item counts the repos with work, changed files, and unpushed commits. The bar below compares lines removed and added. (Sample repos shown.)

## Install

Requires macOS 15 or later and Swift 6 (Xcode or the Command Line Tools).

```sh
./bundle.sh
```

This builds the app, installs it to `/Applications`, and opens it.

## Use

| Action | Result |
| --- | --- |
| Click the menu bar item | Show repos with work, most recent first |
| Click a repo or file | Open it in [Zed](https://zed.dev), or in the default app if Zed isn't installed |
| Right-click a repo | Commit, Commit and Push, Push, Revert Changes, Reveal in Finder |
| Right-click a file | Reveal in Finder, Copy Path |
| Right-click the menu bar item | Refresh, Launch at Login, Quit |

- **Commit** stages everything, untracked files included, and writes a message from the file names.
- **Revert Changes** can't be undone. It resets tracked files and deletes untracked ones, without asking first.
- A solid badge means the file is staged. ↑ counts commits to push, and ↓ counts commits to pull as of your last `git fetch`. Diff Bar never fetches.

Diff Bar rescans a repo when its files change, and all repos every 5 minutes. It looks up to four folders deep and skips dependency and build folders such as `node_modules`.

## Test

```sh
swift test
```
