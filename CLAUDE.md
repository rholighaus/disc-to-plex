# Disc to Plex

macOS menu-bar app: insert disc → confirm title → rip (MakeMKV) → encode (ffmpeg) → SRT sidecars → copy to Plex → scan → eject.

Read `docs/BRIEF.md` and `docs/DECISIONS.md` before proposing changes.

## Working rules
- Plan first; present the plan and wait for approval. Report findings before modifying anything.
- Every write/move/upload/delete goes through a dry-run-capable path. First run defaults to dry-run.
- Verify tool versions, file formats and API behaviour; don't assume. Record verified facts in `docs/DECISIONS.md`.
- The repo is public: never commit secrets, keys, tokens or personal hostnames.

## Layout
- `Sources/DiscToPlexCore` — pure logic, no side effects. Everything here is unit-tested.
- `Sources/DiscToPlexMedia` — runs tools and touches files. All writes are `Action`s through an `ActionPerformer` (`DryRunPerformer` / `LivePerformer`). SMB mounting (`SMBMounter`, NetFS), Plex sign-in (`PlexAccount`), scan and webhook (`LibraryUpdater`). Eject only ever targets optical media.
- `Sources/DiscToPlexApp` — SwiftUI menu-bar app over Media (views, `AppModel`). Keep logic out of it; `--snapshot <dir>` renders the views to PNGs for checking layouts.
- `Sources/LibraryTool` — `disc-to-plex-library`: moves a flat film library into a folder per film using Plex's matches (`plan` / `apply` / `undo`; dry run unless `--live`). `plan --tv` renames the episodes of a TV library. Planning logic is `LibraryMigration` and `SeriesMigration` in Core.
- `Tests/…` — swift-testing; fixtures in `Fixtures/`. Media integration tests need ffmpeg (Homebrew locally, `DISC_TO_PLEX_FFMPEG`/`_FFPROBE` override).
- `scripts/build-ffmpeg.sh` — pinned LGPL arm64 ffmpeg build with feature checks.
- `scripts/make-icon.swift` — draws the app icon into `Resources/AppIcon.icns` (run it by hand after changing it).
- `scripts/make-app.sh` — assembles and signs `Disc to Plex.app` (no Xcode project).

## Commands
- `make build`, `make test`, `make app`, `make run` (the Makefile adds a plugin path that the Command Line Tools need for swift-testing)
- `make release` (dry run) / `make release PUBLISH=1` (only when the user says so); `make test-update` runs a real update with a throwaway app
