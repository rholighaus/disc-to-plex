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

## 2026-12-12: Phase 4 app
- **No Xcode project.** The app is an executable target in the Swift package; `scripts/make-app.sh` writes the Info.plist (`LSUIElement`, menu bar only), copies the bundled ffmpeg into `Contents/Resources/bin`, and signs from the inside out (ad hoc by default, Developer ID with hardened runtime when `CODESIGN_IDENTITY` is set). One build system, readable diffs, same commands locally and in CI.
- **Xcode is needed to build the app**, not only for convenience: in this SDK SwiftUI's `@State`/`@Entry`/`#Preview` are macros whose plugin ships only with Xcode. `@Observable` (Observation) works with the Command Line Tools.
- **Bundle identifier** `io.github.disctoplex.DiscToPlex` is a placeholder until the repository's owner is settled; Keychain items and notification permission are tied to it, so change it before the first release, not after.
- **Flow:** disc mounted (DiskArbitration, `IODVDMedia`/`IOBDMedia`) → `makemkvcon info` → TMDB suggestions → title window (Enter confirms) → main title chosen with TMDB's runtime; a picker when several playlists fit → rip → encode/subtitles/copy. One rip and one encode at a time, so the next disc rips while the previous encodes (tested with fakes). Removing a disc cancels its job unless it has already been ripped.
- **Dry-run and the rip:** a dry-run rip writes no file, so there is nothing to probe; a dry-run job stops after the rip step and says so. Planning from MakeMKV's stream info instead is possible later.
- **The app's own settings file** (`~/Library/Application Support/Disc to Plex/settings.json`) and a user-requested settings export are written in dry-run too: they are configuration, not media. Secrets go to the Keychain (`KeychainSecretStore`, generic passwords, service "Disc to Plex").
- **SMB destination**: mounted by the app from Phase 5 (see below).
- **Disc folders and ISOs** can be opened from the menu (VIDEO_TS/BDMV folders, `.iso`); there is no optical drive on the development Mac, and this also serves backups.
- **Checking the UI:** computer use could not see the menu-bar-only app, so `--snapshot <dir>` renders the views offscreen with sample data (in-memory secrets, throwaway settings, dry-run). All views were checked this way.

### Verified (MakeMKV 2.1.0, this Mac, no drive)
- Robot mode prints `PRGT:code,id,"name"` (whole operation), `PRGC:…` (current step) and `PRGV:current,total,max` (max 65536); `MSG:code,flags,count,"text",…`; `DRV:` lines for 16 drive slots; `TCOUNT:n`.
- `makemkvcon info` **exits 0 even when it cannot open the disc** ("Failed to open disc", `TCOUNT:0`). Success is judged by the titles found and, for a rip, by a new non-empty `.mkv` in the output folder.
- Sources: `dev:/dev/rdiskN`, `file:<folder>`, `iso:<file>`; `--noscan` skips the drive scan for folders.

### Still to verify (Phase 7, needs a drive and discs)
- DiskArbitration media kinds for UHD discs (expected `IOBDMedia`) and whether the volume is mounted before MakeMKV can read it; UHD detection from `BDMV/index.bdmv` ("INDX0300").
- MakeMKV's file naming and progress during a real rip, and how it reports an expired evaluation or key.

## 2026-12-13: Phase 5 library steps

- **SMB mounting** uses NetFS (`NetFSMountURLAsync`, the framework Finder uses) with macOS's own sign-in dialog and Keychain, so the app never handles the share password. An already-mounted share is found through each volume's `volumeURLForRemounting` (host compared without case or `.local`/Bonjour suffix), so `/Volumes/media-1` works too. Verified: an unreachable server fails at once with status 65 (`EHOSTUNREACH`); user cancel is -128.
- **Mounting happens in dry-run too** (decided 2026-12-13): it writes no files, and without it a dry run can't check whether the film is already there.
- **The library is checked before the rip**, not only before the copy: the share is mounted and an existing `Title (Year) {tmdb-ID}.mkv` fails the job at once instead of after an hour of ripping. A library that can't be reached also fails the job then.
- **Plex sign-in (PIN)**, verified against plex.tv on 2026-12-13: `POST https://plex.tv/api/v2/pins?strong=true` with `X-Plex-Product` and `X-Plex-Client-Identifier` returns `id`, `code`, `expiresIn: 1800` and `authToken: null`; `GET /api/v2/pins/{id}` needs the same client identifier (400 without it); a bad token gets 401 from `/api/v2/user` and `/api/v2/resources`. The user approves at `https://app.plex.tv/auth#?clientID=…&code=…&context%5Bdevice%5D%5Bproduct%5D=Disc%20to%20Plex`; the app polls once a second until then. The client identifier is a random UUID created once and kept in the Keychain with the tokens.
- **Servers** come from `plex.tv/api/v2/resources?includeHttps=1&includeRelay=1` (entries whose `provides` includes `server`). Addresses are tried best first: a local connection's plain `http://address:port`, local plex.direct HTTPS, remote, relay last; the first that answers `GET /identity` with the server's `accessToken` is used. The address stays editable.
- **Scan:** `GET <server>/library/sections/{id}/refresh?path=<folder>` with `X-Plex-Token` in a header (never in the URL, so logs can't leak it). The path has to be the folder as the server sees it (e.g. `/data/movies/…` in Docker). It is only built when exactly one of the library's folders is named like the Movies folder; a library with one differently named folder could be the Movies folder or its parent, so then the whole library is scanned. The scan goes through the action performer (dry-run records it); a failed scan is a note, not a failed job. Endpoint and `path` parameter from python-plexapi's `LibrarySection.update`; not yet run against a real server.
- **Home Assistant:** `POST <HA>/api/webhook/<id>`, JSON `{event, title, year, tmdb_id, path, reason, dry_run}` with `event` `film_done`, `film_failed` or `test`. HA's documentation says it answers 200 to almost every webhook request, even unknown ids, so success only means HA was reached. The URL (its id works like a password) is in the Keychain; logs show `/api/webhook/…`. Jobs send it through the performer (not in dry-run); "Send Test" in Settings always sends.
- **Eject** happens once the rip is done (the next disc can go in while this one encodes), only for real discs, only when "Eject when done" is on, through the performer (`diskutil eject`). The live performer refuses any device DiskArbitration doesn't describe as DVD, Blu-ray or CD media. Added after the first test run of this phase: the queue tests' fake discs were called `disk4`/`disk5`, which on this Mac are an external drive, and the live performer was asked to eject them. That eject didn't take effect (the drive stayed mounted), but tests now turn eject off, use names that can't match a device, and test the refusal.

### Still to verify (Phase 5, needs the real server, share and HA)
- A partial scan actually picking up a new film folder (the request itself is verified, below).
- What `volumeURLForRemounting` looks like for a share the user mounted in Finder rather than through the app.
- The webhook reaching an HA automation.

## 2026-12-14: Phase 5 against a real setup

Tested with the owner's own Plex server and SMB share (details kept out of this public repo).
- **Verified:** the app mounted the share through NetFS with macOS's password dialog; PIN sign-in, the server list and picking the film library worked end to end; `/library/sections` returns `Directory[].{key,title,type,Location[].path}` as expected; `GET /library/sections/{id}/refresh?path=…` returns 200, and 401 with a bad token.
- **Verified:** `/library/sections/{id}/all?includeGuids=1` returns `Metadata[]` with `title`, `year` (missing for some), `Guid[].id` (`imdb://`, `tmdb://`, `tvdb://`) and `Media[].Part[].file` (server paths). Several `Media` entries mean Plex holds several files for one film; several `Part`s mean a film split into parts.
- **Verified:** Plex's preferences `autoEmptyTrash`, `FSEventLibraryUpdatesEnabled` and `FSEventLibraryPartialScanEnabled` are readable from `/:/prefs`.
- **Folder per film stays** (decided 2026-12-14). Plex accepts film files loose in the library folder too, but recommends a folder each; the owner chose folders and to migrate the existing flat library. (Plex's naming guide blocks automated reading, so that part is from Plex's documented conventions rather than re-read today.)
- **An empty Movies folder means the top of the share.** Before, an empty field silently fell back to a `Movies` subfolder, though Settings said films went to the top. The folder looked for among Plex's library folders (for a partial scan) is then the share's own folder name, e.g. share `Films` ↔ Plex folder `/Films`. Before, that case always scanned the whole library.
- **Library migration tool** (`disc-to-plex-library`): `plan` writes a TSV of every loose file with its new `Title (Year) {tmdb-ID}/Title (Year) {tmdb-ID}.ext` path from Plex's own match; `apply` moves the rows marked `move` (dry run unless `--live`, `--limit N` for a pilot), keeps an undo log, then asks Plex to scan the library; `undo` puts files back. Moves are renames on the share: nothing is copied, deleted or overwritten. Only clean rows are `move`: one file for the film, a TMDB match with a year, and a Plex title that agrees with the file name (edit-distance similarity ≥ 0.8 after dropping track numbers, years, punctuation, edition words, "the"/"and"/"a"). Wrong matches must never be moved, because the `{tmdb-ID}` in the new name would make Plex keep them. File names with "Extended", "Director's Cut", "Final Cut", "Special Edition", "Unrated" or "Theatrical" get Plex's `{edition-…}` tag. On the real library (about 1,100 films) the plan marked about 90% `move`; the rest were wrong or doubtful matches, several files merged into one film, a split film and a file name the Mac and the server see differently.
- **Before a live migration:** turn off Plex's "Empty trash automatically after every scan", so films whose files moved aren't dropped (with their watch history) before Plex sees them in the new place; pilot a few films first.
- `diskutil eject` on a real optical drive.
