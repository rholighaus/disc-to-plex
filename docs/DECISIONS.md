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

## 2026-12-12: Phase 3 subtitles
- **Own decoders, no new dependencies.** ffmpeg can't turn image subtitles into text, so image tracks are extracted to single-track Matroska (`-c:s copy -f matroska`; ffmpeg 9.1 doesn't map `.mks` to a muxer without `-f`), then decoded in Swift: a minimal EBML reader, an HDMV PGS decoder (palette, RLE, forced flag 0x40, cropping) and a VobSub SPU decoder (palette from CodecPrivate, interlaced fields, forced start command). OCR uses macOS Vision (`VNRecognizeTextRequest`, accurate, en-US) on luma×alpha inverted to dark-on-white and scaled up 2–3× for DVD-sized bitmaps.
- **Verified end to end:** text rendered into PGS by a test-side writer, muxed by ffmpeg, extracted with the pipeline's command, decoded and OCR'd comes back exactly (including "Où est la gare?" and "I'm"). The same holds after ffmpeg's own `dvdsub` encoder converts it to DVD subtitles, so the VobSub path is checked against ffmpeg's output, not only against our own test writer.
- **OCR cleanup:** ♪ look-alikes become ♪ only when both ends of a line look like notes, with a space before and after; "|" and lowercase "l" become "I" only in pronoun positions; curly quotes become straight. Text Vision reads correctly is left alone (tested).
- **Forced subtitles without a forced track:** Blu-rays often flag forced captions inside the full track. With no dedicated forced track, the planner OCRs the forced-flagged captions of the full English image track into `.forced.srt`. Text tracks have no such flag, so this applies only to image tracks.
- **OpenSubtitles (REST v1):** each user supplies their own API key and login (Keychain). Search is read-only and runs in dry-run; download uses daily quota, so it happens only in live runs and stops after 2 candidates. Ranking: machine/AI translations dropped; then movie-hash match, matching frame rate, trusted uploader, download count. A downloaded file is used only if its last cue ends no more than 30 s after the film and covers at least 60 % of it (rejects other cuts and PAL/NTSC speed differences). The moviehash matches an independent Python implementation of the published algorithm.
- **Matroska timestamps** are converted with integer nanoseconds, then divided once (700 × 1 ms gives exactly 0.7 s).

## Still to verify (Phase 3)
- OpenSubtitles request and response shapes come from the public v1 docs; check against the live API once there is an API key (parameter casing, `base_url` on login, the 406 quota reply).
- OCR quality on real disc subtitles (italics, coloured text, DVD fonts at 720×480), and the MakeMKV attribute ids, in Phase 7.
