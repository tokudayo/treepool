# Release checklist

1. Fast-forward local `main` from `origin/main` and create `release/vX.Y.Z`. Keep `VERSION` at the latest published version and record changes under `Unreleased` during development.
2. Once the release is ready, set `VERSION` to `X.Y.Z` and move the release notes into a dated changelog section.
3. Run `swift test` and release builds for `twt` and, on macOS, `TreepoolMenu`. Run `scripts/smoke-test.sh` with the release `twt` binary and verify the packaged macOS app.
4. Confirm the working tree is clean, open the release PR into `main`, and merge it once its CI passes. After CI passes on the merge commit, **Prepare release tag** validates the release branch, version, and changelog, creates the annotated `vX.Y.Z` tag, and starts the **Release** workflow. Leave tagging to that workflow.
5. Confirm the published release includes three CLI archives, the Apple Silicon DMG, `SHA256SUMS`, the dependency manifest, and build provenance. Include the dated changelog entry in the release notes. Verify the installer in a temporary prefix and run a lifecycle smoke test on the published binary.
