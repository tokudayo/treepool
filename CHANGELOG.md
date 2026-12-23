# Changelog

All notable changes to Treepool are documented here.

## Unreleased

## 0.3.0 - 2026-12-23

### Changed

- Speed up `twt start`, `twt new`, `twt switch`, `twt release`, and `twt list` by removing repeated Git calls, checking only the slots each command needs, and inspecting worktrees in parallel.
- Skip directories that cannot match `copyPatterns`, so a pattern such as `.env` no longer walks `node_modules`.
- Resume a branch with `twt start` even when an unrelated worktree cannot be read.
- Show slots with an unfinished rebase, merge, cherry-pick, revert, or bisect as `busy` in `twt list`, and add a `busy` field to its JSON output.
- Run `postAssign` hooks after freeing the repository lock, so a slow setup reserves only its own slot and other `twt` commands keep working. The slot shows as `busy` until its hooks finish.
- Make `twt release --force` discard all uncommitted changes, including staged changes and untracked files, instead of refusing them. Ignored files are kept, and changed submodules block it before anything is discarded.
- Create branches without upstream tracking, so `--from origin/main` no longer makes `git pull` merge from `origin/main`.

### Removed

- Remove the macOS menu-bar app, its DMG release artifact, and `TREEPOOL_APP_DIR`; Treepool is now CLI-only. `twt uninstall` no longer removes `Treepool.app`, so delete an existing copy from `/Applications` manually.

### Fixed

- Ignore inherited repository variables such as `GIT_DIR`, so running `twt` from a Git hook cannot detach the primary checkout instead of the slot.
- Never assign a slot with an unfinished Git operation, and refuse to release one before hooks run or `--force` discards anything.
- Rerun unfinished `copyPatterns` and `postAssign` work when `twt start` resumes a branch whose setup failed or was interrupted, instead of reporting the slot as ready.
- Skip idle slots holding commits that are not on any branch, with a warning, instead of abandoning those commits.
- Report unexpected failures as JSON when `--json` is used.

## 0.2.3 - 2026-12-07

### Added

- Distribute the Apple Silicon macOS menu-bar app as an ad-hoc-signed DMG with an Applications shortcut, release checksums, and build provenance.

### Changed

- Default source app installation and CLI app uninstallation to `/Applications`, matching the DMG destination; `TREEPOOL_APP_DIR` remains available for custom locations.
- Present the DMG as a drag-to-install Finder window with large Treepool and Applications icons and a directional arrow, without a separate installation text file.
- Inspect only the selected worktree's Git status when confirming or releasing a slot, so other worktrees do not delay or block the action.
- Combine overlapping menu refresh requests, prioritize expanded repositories, and show each repository as its refresh completes.

### Fixed

- Refuse menu-bar release if the slot no longer holds the confirmed branch, and show release progress while preventing duplicate requests for the same slot.
- Keep the menu responsive when adding a repository and show the last known worktree statuses with a retry action if a refresh fails.
- Report Git output capture failures so a failed status read cannot mark a worktree clean.

### Documentation

- Document DMG installation and the macOS Privacy & Security first-launch exception for the app.

## 0.2.2 - 2026-10-20

### Added

- Add `twt upgrade` to install the latest CLI release and refresh shell completions, with `--to VERSION` for a specific release; repository configuration, worktrees, and installed agent guidance are preserved.

### Changed

- Move agent guidance into a standard `skills/use-treepool-worktrees/SKILL.md` document, embedded in the standalone CLI at build time.

### Fixed

- Refuse force release when intent-to-add files (`git add -N`) are present before discarding any unstaged tracked changes.
- Refuse `copyPatterns` destinations with symbolic-link parent directories before copying any files, and anchor writes to the slot directory so copying cannot overwrite files outside the worktree through a destination symlink.
- Open and close the macOS menu popover immediately without its zoom/fade animation, and move release confirmation scans off the UI thread.
- Keep the macOS menu popover open while showing and responding to an attached release confirmation sheet, including Abort and Force Release.
- Wait for process exit notifications directly instead of run-loop polling to reduce delays in Git commands and worktree refreshes.

## 0.2.1 - 2026-10-09

### Added

- Automatically create an annotated version tag and start publication after a matching release branch is merged into main and its CI passes; validate the release branch, version, and dated changelog, reject conflicting tags, and support retries without duplicating active or published releases.
- Add `twt release --force` to discard unstaged tracked changes before releasing, and an Abort / Force Release warning for dirty slots in the macOS menu-bar app; staged changes, untracked files, ignored files, branches, and commits are preserved.
- Add an optional `.twt.json` `fingerprint` file that prefers an idle slot with an exact content hash or, when no hash matches, the smallest line diff to the branch being assigned.

## 0.2.0 - 2026-09-15

### Added

- Add `twt start` to resume an active pool branch, switch an existing local or configured-remote branch, or create a new branch without requiring callers to choose between `twt new` and `twt switch`.

### Changed

- Split TreepoolCore lifecycle, repository, inspection, configuration, and file-copy responsibilities, and separate the macOS menu app into focused state, application, and view components.

## 0.1.4 - 2026-09-09

### Added

- Add a "Release Slot" action to the macOS menu-bar app that releases a clean, active pool slot through the same non-destructive `TreepoolCore` path as `twt release` (runs `hooks.preRelease`, refuses dirty worktrees, preserves the branch).

## 0.1.3 - 2026-08-26

### Added

- Add `.twt.json` `hooks.postAssign` and `hooks.preRelease` command arrays for slot lifecycle automation.

## 0.1.2 - 2026-08-26

### Added

- Add optional `.twt.json` `copyPatterns` globs to mirror matching files from the primary checkout into slots assigned by `twt new` and `twt switch`.
- Add warnings for `copyPatterns` entries that match no files.

### Changed

- Always overwrite matching files in assigned slots instead of exposing an overwrite toggle.

### Documentation

- Restructure the README Configuration section into a table that lists every supported `.twt.json` option and its default, constraints, and behavior.

## 0.1.1 - 2026-07-14

- Add `--slot` to `twt new` and `twt switch` for explicit clean, detached slot selection.

## 0.1.0

- Safe, reusable Git worktree pool lifecycle.
- Committed policy provisioning with `twt setup`.
- Targeted missing-slot recovery with `twt repair`.
- Versioned JSON output and coding-agent workflow guidance.
- One-command installation, PATH guidance, and repository-independent `twt uninstall`.
- Base-branch defaults and actionable CLI error hints.
- macOS Apple Silicon and static Linux CLI releases.
