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
- `Sources/DiscToPlexMedia` — runs tools and touches files. All writes are `Action`s through an `ActionPerformer` (`DryRunPerformer` / `LivePerformer`).
- `Tests/…` — swift-testing; fixtures in `Fixtures/`. Media integration tests need ffmpeg (Homebrew locally, `DISC_TO_PLEX_FFMPEG`/`_FFPROBE` override).
- `scripts/build-ffmpeg.sh` — pinned LGPL arm64 ffmpeg build with feature checks.

## Commands
- `make build`, `make test` (the Makefile adds a plugin path that the Command Line Tools need for swift-testing)
