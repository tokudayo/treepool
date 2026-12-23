# Treepool

- Swift 6 package; run `swift test` and `swift build -c release --product twt` before handoff.
- Treepool is CLI-only; keep lifecycle logic and its safety guarantees in `TreepoolCore`, exposed through `twt`.
- `twt release` must refuse dirty worktrees by default and preserve branches; explicit `--force` discards all uncommitted changes, including staged changes and untracked files, but must keep ignored files and commits. Failed hooks, unfinished Git operations, and submodule changes must block it before anything is discarded.
- Agent guidance is opt-in through `twt config --codex`, `--claude-code`, `--opencode`, or `--pi`.
- Update `skills/use-treepool-worktrees/SKILL.md` whenever commands or workflow behavior change; `Sources/twt/WorktreeSkill.swift` exposes the document embedded at build time.
- Start a release by fast-forwarding `main` from `origin/main` and creating `release/vX.Y.Z`; never develop releases on `main`.
- Merge only validated feature work into the release branch.
- During development, keep `VERSION` at the latest published version and changes under `CHANGELOG.md` → `Unreleased`.
- Once finalized, bump `VERSION`, create the dated changelog section, and raise a PR from the release branch to `main`.
- Keep changelog sections grouped under applicable `Added`, `Changed`, `Removed`, `Fixed`, and `Documentation` headings; never manually wrap bullets.
- After a `release/vX.Y.Z` PR merges into `main`, successful main push CI triggers `Prepare release tag`, which validates the branch, `VERSION`, and dated changelog, creates the annotated tag at the tested merge commit, and dispatches the Release workflow. Do not manually tag normal releases; tag/version mismatches and conflicting tags fail automation.
