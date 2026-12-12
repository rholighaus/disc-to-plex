# Decisions

Newest last. Each entry says what was decided and why.

## 2026-12-12: fresh app, not a Frostscribe fork
Frostscribe (MIT) was reviewed. Its pipeline embeds image subtitles, encodes AAC + AC3, upscales DVDs to 720p, deinterlaces unconditionally, stores secrets in plain JSON, splits into three processes that talk through JSON files, and ships only CLI tarballs. Its MakeMKV attribute mapping also reads the language from attribute 14 (channel count). We start fresh and take ideas only (main-title scoring signals, interleaved segment-map detection for commentary playlists, DiskArbitration watcher pattern). See THIRD_PARTY_NOTICES.md.

## 2026-12-12: ffmpeg only
No HandBrakeCLI. ffmpeg gives exact per-stream control (EAC3 + original copy, subtitle extraction for OCR) and has `hevc_videotoolbox`.

## 2026-12-12: public repository
The repository is public so Sparkle can read the appcast and release assets without auth, and Actions minutes are free. Nothing secret is ever committed.

## 2026-12-12: audio rule
- Best primary-language track is AC3 or EAC3: copy it alone.
- Anything else (TrueHD, DTS-HD, lossy DTS, PCM, FLAC, …): EAC3 5.1 at 640 kb/s as the default track, then the original copied as a non-default second track. One "keep original audio" toggle controls the second track.
- 640 kb/s because every DD+ decoder accepts it.

## 2026-12-12: Phase 0 verification (ffmpeg 9.1, Homebrew, test only)
- `hevc_videotoolbox -profile:v main10` keeps BT.2020/PQ tags, mastering display metadata and content light level from an HDR10 source. Verified with a synthetic clip.
- `eac3 -ac 6 -b:a 640k` from 7.1 TrueHD works (layout `5.1(side)`).
- `dovi_rpu=strip=1` exists. **Not yet verified** on a real Dolby Vision source; also still to check that a re-encode carries no DOVI configuration record in the MKV.
- Vision OCR on rendered subtitle images: plain text, punctuation, brackets, accents read correctly. `♪` is misread and `—` becomes `-`. A post-OCR cleanup pass is needed; real PGS frames still to be tested.

## 2026-12-12: subtitle sidecars use the full video base name
The brief writes `Title (Year).en.srt`, but Plex only pairs a sidecar whose base name equals the video's. Since the video is `Title (Year) {tmdb-ID}.mkv`, sidecars are `Title (Year) {tmdb-ID}.en.srt`, `.en.sdh.srt`, `.en.forced.srt`.

## 2026-12-12: subtitle fallbacks (proposal, awaiting review)
Each wanted subtitle is a list of sources tried in order:
- English film, SDH: disc SDH (OCR) → OpenSubtitles hearing-impaired → disc regular English (written as `.en.srt`).
- Foreign film, English: disc regular English → OpenSubtitles → disc English SDH (written as `.en.sdh.srt`).
- Forced: disc forced English only.
When two unlabeled English tracks exist, the one with more events is taken as SDH; without event counts, the second track is SDH (common authoring order).

## 2026-12-12: only the primary-language audio is kept (proposal, awaiting review)
Other dubs and commentary tracks are dropped. Primary language = TMDB original language if the disc has it, else the disc's default track.

## Open questions
- UHD sources are already HEVC. The brief says re-encode by default; copying the video (DV stripped) keeps full quality at ~2–3× the size. Planner supports both via `copyHEVCSources` (default off, per brief).
- Default VideoToolbox quality (`-q:v`): 65 is a placeholder until calibrated on real discs in Phase 2.

## 2026-12-12: Phase 2 verification (ffmpeg 9.1)
- `hevc_videotoolbox -profile:v main10` rejects 8-bit input ("Invalid main10 profile with 8 bit input"); `-vf …,format=p010le` fixes it. The command builder always appends it.
- ffmpeg leaves the video stream's default flag off; we set `-disposition:v:0 default`.
- Anamorphic DVD (SAR 64:45, DAR 16:9) keeps its aspect through bwdif + VideoToolbox; output is progressive at 720×576/480.
- `idet` prints one summary per filter instance and the first can be all zeros; the parser takes the last non-empty "Multi frame detection" line.
- `ffmpeg -h filter=X` exits 0 for unknown filters, so the build script checks `-filters` instead.
- End-to-end live runs on sample MKVs (in the test suite) produce HEVC Main 10 + EAC3 5.1 (default) + TrueHD, SRT sidecars named for Plex, no leftovers.

## 2026-12-12: dry-run boundary
Reading never needs dry-run protection: `ffprobe`, `idet` and `makemkvcon info` run in both modes. Every write (tool runs that produce files, mkdir, copy, move, delete, HTTP with side effects, eject) is an `Action` handed to an `ActionPerformer`; `DryRunPerformer` only records. The live performer refuses deletes outside the working folder and never overwrites (copies go to `.partial`, then rename). The pipeline checks the library for the film before starting, so a duplicate fails in seconds, not after the encode.

## Still to verify
- Whether VideoToolbox HEVC works on GitHub's macOS runners; the live tests skip themselves if it doesn't.

## 2026-12-12: bundled ffmpeg build verified
- FFmpeg 9.1 tarball signature checked (GOODSIG) against the release key FCF986EA15E6E293A5644F10B4322F04D67658D8, the fingerprint published on ffmpeg.org/download.html. SHA-256 pinned in `scripts/ffmpeg.version`.
- `scripts/build-ffmpeg.sh` builds static arm64 `ffmpeg`/`ffprobe` (~22 MB each) in about 3 minutes on this Mac. They link only macOS frameworks, libSystem and system zlib; no `--enable-gpl`. All feature checks pass.
- The full test suite, including live VideoToolbox encodes, passes against this build.
- macOS's `/usr/bin/env bash` is 3.2: `source <(…)` silently reads nothing there, so the script parses its version file with grep/cut.
