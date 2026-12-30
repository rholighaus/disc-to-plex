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
- Default VideoToolbox quality (`-q:v`) for HD and 4K: 60, calibrated on two real Blu-rays (2026-12-28 and 2026-12-30 below; 4K not yet). SD is calibrated too (2026-12-15 below).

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
- **No Xcode project.** The app is an executable target in the Swift package; `scripts/make-app.sh` writes the Info.plist (`LSUIElement`, menu bar only), copies the bundled ffmpeg into `Contents/Resources/bin`, and signs from the inside out (the local self-signed identity when present, else ad hoc; Developer ID with hardened runtime when `CODESIGN_IDENTITY` names one). One build system, readable diffs, same commands locally and in CI.
- **Xcode is needed to build the app**, not only for convenience: in this SDK SwiftUI's `@State`/`@Entry`/`#Preview` are macros whose plugin ships only with Xcode. `@Observable` (Observation) works with the Command Line Tools.
- **Bundle identifier** `io.github.rholighaus.DiscToPlex` (a placeholder, `io.github.disctoplex.DiscToPlex`, until 2026-12-27). Keychain access, disc access, notification permission and the update feed are tied to it: don't change it again.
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
- `diskutil eject` on a real optical drive.

## 2026-12-14: Phase 5 against a real setup

Tested with the owner's own Plex server and SMB share (details kept out of this public repo).
- **Verified:** the app mounted the share through NetFS with macOS's password dialog; PIN sign-in, the server list and picking the film library worked end to end; `/library/sections` returns `Directory[].{key,title,type,Location[].path}` as expected; `GET /library/sections/{id}/refresh?path=…` returns 200, and 401 with a bad token.
- **Verified:** `/library/sections/{id}/all?includeGuids=1` returns `Metadata[]` with `title`, `year` (missing for some), `Guid[].id` (`imdb://`, `tmdb://`, `tvdb://`) and `Media[].Part[].file` (server paths). Several `Media` entries mean Plex holds several files for one film; several `Part`s mean a film split into parts.
- **Verified:** Plex's preferences `autoEmptyTrash`, `FSEventLibraryUpdatesEnabled` and `FSEventLibraryPartialScanEnabled` are readable from `/:/prefs`.
- **Folder per film stays** (decided 2026-12-14). Plex accepts film files loose in the library folder too, but recommends a folder each; the owner chose folders and to migrate the existing flat library. (Plex's naming guide blocks automated reading, so that part is from Plex's documented conventions rather than re-read today.)
- **An empty Movies folder means the top of the share.** Before, an empty field silently fell back to a `Movies` subfolder, though Settings said films went to the top. The folder looked for among Plex's library folders (for a partial scan) is then the share's own folder name, e.g. share `Films` ↔ Plex folder `/Films`. Before, that case always scanned the whole library.
- **Library migration tool** (`disc-to-plex-library`): `plan` writes a TSV of every loose file with its new `Title (Year) {tmdb-ID}/Title (Year) {tmdb-ID}.ext` path from Plex's own match; `apply` moves the rows marked `move` (dry run unless `--live`, `--limit N` for a pilot), keeps an undo log, then asks Plex to scan the library; `undo` puts files back. Moves are renames on the share: nothing is copied, deleted or overwritten. Only clean rows are `move`: one file for the film, a TMDB match with a year, and a Plex title that agrees with the file name (edit-distance similarity ≥ 0.8 after dropping track numbers, years, punctuation, edition words, "the"/"and"/"a"). Wrong matches must never be moved, because the `{tmdb-ID}` in the new name would make Plex keep them. File names with "Extended", "Director's Cut", "Final Cut", "Special Edition", "Unrated" or "Theatrical" get Plex's `{edition-…}` tag. On the real library (about 1,100 films) the plan marked about 90% `move`; the rest were wrong or doubtful matches, several files merged into one film, a split film and a file name the Mac and the server see differently.
- **Before a live migration:** turn off Plex's "Empty trash automatically after every scan", so films whose files moved aren't dropped (with their watch history) before Plex sees them in the new place; pilot a few films first.
- **Verified during the migration:** a moved file gets a new Plex `ratingKey` (the old one returns 404), but watch state (`viewCount`, `viewOffset`), `addedAt` and collection membership carry over, once the scan sees the file in its new place. Plex plays the first version of a film that has several. Without Plex Pass the `{edition-…}` tag isn't shown; files of two cuts in one folder become two versions of one film.
- **Plex's matches by title alone aren't enough.** After the migration, a check of each file's length against TMDB's running time found 23 of about 1,000 moved files matched to another film of the same title: a remake (*Insomnia* 1997 for 2002), a short (*Red* 2017 for *RED* 2010), a namesake (*Family* 2018 for *The Family* 2013), or a different film altogether under a file name Plex trusted (*Malcolm X* was *Naked Lunch*). The title check can't see these, because the titles agree, and the `{tmdb-ID}` in the folder name then locks the wrong match in.
- **So the planner checks lengths** (`LengthCheck`). For each loose file Plex has matched, the tool reads the film's TMDB running time; where the file's length (Plex's `Media.duration`) doesn't fit within 94–106% (PAL copies run 4% fast), it searches TMDB for films with the same title as the file or Plex's match. The row goes to review when a namesake's running time fits, when the file is under 90% of the running time (wrong film or incomplete file), or when it is over 150% (wrong film, e.g. a short, or a broken file). A longer file with no fitting namesake is taken as a long cut (*Apocalypse Now* Redux, extended editions). Replayed over the real library's original matches it flagged 21 of the 22 known wrong matches whose files still exist (the 22nd, *Godzilla*, was missed only because the replay read the length of the other Godzilla file; with its own 139 minutes the 1998 film fits and the row is flagged, as a unit test checks) and six others: three were the right film in another cut, one a broken file, one 10% short, and one (*Tarzan*) a wrong match nobody had spotted. Without a TMDB key the check is skipped, and the tool says so.

## 2026-12-15: first real DVD, encode quality

- **SD quality calibrated: `-q:v 53`** (`hevcQualitySD`, used for sources up to 576 lines; HD and 4K keep `hevcQuality`). Measured on a 5-minute clip of a PAL DVD (720×576, MPEG-2 at 5.9 Mbit/s), bundled ffmpeg 9.1, `hevc_videotoolbox` Main 10, the app's own arguments:

  | `-q:v` | video Mbit/s | SSIM vs source |
  |---|---|---|
  | 40 | 0.85 | 0.941 |
  | 45 | 1.24 | 0.955 |
  | 50 | 1.56 | 0.962 |
  | 52 | 1.78 | 0.965 |
  | 53 | 2.30 | 0.971 |
  | 55 | 2.64 | 0.974 |
  | 60 | 3.42 | 0.978 |
  | 65 | 5.10 | 0.984 |

  At 65 the encode used almost the source's own bitrate (the 140-minute film came to 4.9 GB). At 50 and below faces smear and fine lettering goes soft in a side-by-side crop; 53 is the lowest step before that, and VideoToolbox's steps are uneven (52→53 jumps from 1.8 to 2.3 Mbit/s). One film and one scene: recheck on a grainier DVD.
- **Encodes are marked progressive** with `setfield=prog` before `format=p010le`. Without it the DVD's interlaced field order (`tt`/`tb`) is carried into the output even when the picture is progressive (idet: 1,501 of 1,501 frames progressive), and Plex shows "480i". `-field_order progressive` as an output option does not change the flag with `hevc_videotoolbox` + Matroska; `setfield=prog` does (both checked with ffprobe).
- **DVD video is CSS-encrypted on the volume:** reading `VIDEO_TS/*.VOB` directly gives undecodable MPEG-2. Any read of a protected DVD goes through MakeMKV.
- **A mounted share can disappear during a job.** The first live DVD job resolved the SMB destination when processing started; the share was gone by the time of the copy (about 10 minutes later), and the copy failed with a misleading "no permission" error (`/Volumes` is root's). The library root must be checked, and remounted, right before the copy.
- **Ad hoc signing re-prompts for Keychain access on every build**: the designated requirement is the build's cdhash, so "Always Allow" covers one build only. A stable signing identity fixes it (planned with the Developer ID in Phase 6).
- **Local builds now sign with a self-signed certificate** (`scripts/make-signing-identity.sh`, "Disc to Plex Local Signing", login keychain, not trusted system-wide, no admin password). Verified: the designated requirement becomes `identifier "io.github.disctoplex.DiscToPlex" and certificate leaf = H"…"`, the same for every build, and `codesign --verify --strict --deep` passes. `make-app.sh` uses it when present; only a "Developer ID" identity gets a timestamp and the hardened runtime (Apple's timestamp service is for Apple-issued certificates). Works on this Mac only; other people still need the Developer ID.

- **Recovery behaviour (from the first live DVD run):**
  - Processing is prepare (encode, subtitles) then deliver (copy). Before delivering, the library root is looked up again, silently. If the share can't be reached, the job waits in `waitingForLibrary` with the encode kept; "Retry Copy" reconnects (sign-in window allowed) and delivers without re-encoding. A file already at the destination with the same size counts as an earlier finished copy; anything else still refuses to overwrite.
  - Mounting tries NetFS without UI first (Keychain password). The sign-in window is a second try only after a user action: Settings → Connect, Confirm (the library check before the rip) and Retry Copy. Background reconnects never show it.
  - A disc that vanishes while ripping fails the job with "the drive disconnected", not "Cancelled". When the same disc comes back (same label, same titles with the same lengths and sizes; the BSD name changes), its row offers "Rip Again" with the film and title confirmed before.
  - Labels with no run of two letters among digits ("57032D1D2D3D4"), long digit strings and authoring defaults ("DVD_VIDEO", "DVD_VOLUME") give no automatic search; the title window opens with an empty, focused search box.
  - Failed ejects, failed TMDB lookups and missing subtitles show as warnings in the job row; before, they were only in the notes, which the menu never showed.

## 2026-12-21: disk space and sleep

- **Free space is checked before each rip**, on the disk with the working folder. Needed: twice the title's size as MakeMKV reports it (rip plus encode; the encode counts as large as the rip, true for a remux and an upper bound for HEVC), plus the encodes still to come for films already ripped, plus 2 GB. If other films will still free space the disc waits; otherwise the job fails before ripping and the same disc put back in offers "Rip Again". A dry run only warns. An unknown title size or free space doesn't block.
- **Keep awake** (Settings → General, on by default) holds a `PreventUserIdleSystemSleep` assertion through `ProcessInfo.beginActivity(.idleSystemSleepDisabled)` while a disc is read, ripped, encoded or copied (checked with `pmset -g assertions`). It is released while the app only waits for the user or the library. The display may turn off, and closing a laptop's lid still sleeps the Mac.

## 2026-12-27: in-app updates

- **Sparkle 2.11.1**, pinned, as planned in the brief. `make-app.sh` embeds the framework without its XPC services (only for sandboxed apps). Installed apps read `releases/latest/download/appcast.xml` once a day; each release carries a feed with just its own version, and no delta updates.
- **Signatures:** updates are signed with an EdDSA key in the release Mac's login Keychain (item for Sparkle, account `disc-to-plex`); only the public half is in the repo. `SUVerifyUpdateBeforeExtraction`, `SURequireSignedFeed` and `SURequireFeedBundleIdentifier` are on, so the list, the notes and the download must all be signed for this app. `SUSignedFeedFailureExpirationInterval` is 0; by default Sparkle would accept an unsigned list after 20 days of failed checks. **Losing the key** means installed apps can't be updated until reinstalled by hand (Sparkle's key rotation needs a Developer ID). Never change the certificate and the key in the same release.
- **No surprise restarts:** automatic installs are off, and `shouldPostponeRelaunchForUpdate` holds an install back while any job is unfinished or still stopping, including ones waiting for the user, since the queue isn't saved. A failed job that "Rip Again" can pick up also holds it, until it is cleared.
- **Dry run doesn't cover updates:** they replace the app after a click, not media.
- **Verified** with `make test-update` (macOS 27.3, self-signed certificate, no Developer ID), from a temporary folder and from `/Applications`: 0.0.1 downloads 0.0.2, waits while a film is "in progress", then replaces itself and restarts, with no click needed. A feed and app signed with another key, and a genuine feed with a swapped download, are both refused (checked after the hold is over, together with the error Sparkle reports). Not covered: Sparkle's own windows, and a first copy that arrived by AirDrop or download (quarantined).
- **Releases** (`make release`) are a dry run unless `PUBLISH=1`. The script checks the finished app (identifier, feed, key, signer, licences, no test hook) and that its build number is higher than the published one. Every latest release must include `appcast.xml`, or installed apps find no updates. The ffmpeg source tarball goes with each release (LGPL).
- **Found by the pre-release review:**
  - Cancel and a lost drive now stop the running tool (SIGTERM, SIGKILL after 5 seconds). The job counts as busy until the tool has ended and its files are gone. A copy in progress runs to its end but never gets its final name; if the film was already in place, the job says so, since the app never deletes from the library.
  - Each try encodes in its own folder (`job-<tmdb id>-<random>`): ffmpeg runs with `-n`, so a leftover in a shared folder blocked every later try.
  - Rips and encodes of failed and cancelled jobs are deleted unless "Keep temporary files" is on. An encode waiting for "Retry Copy" is kept: after a failed retry it waits again, and after giving up or cancelling a retry it stays in the working folder. Leftovers of a crash or a quit are not cleaned up.
  - An unreachable library when the encode starts no longer fails the job: it is needed only for the copy, which then waits for "Retry Copy".
- **Building needs Xcode:** the Command Line Tools have no `SwiftUIMacros` plugin.

## 2026-12-27: 0.2.1

- **Nothing slow on the main thread:** Keychain calls run on one serial queue (they block while macOS asks for permission, and order matters for sign-in and sign-out); library checks run on their own queue, because a share whose server has gone can block for a long time. The menu shows the last answers and checks again when it opens. While a check runs, only the newest request waits (`LatestCheck`), so a hung share doesn't pile up threads. The key check is not repeated on window focus: answering a Keychain question gives focus back, which would ask again.
- **A job gets its keys while it is being read** (`JobServices.complete`), not when the disc is detected.
- **Settings saves only changed secrets** (`SecretDrafts`, for Accounts and the webhook), so one that isn't loaded yet or that the Keychain refused to show isn't wiped by a Save.
- **Plex sign-in, cancel and sign-out raise a counter** (`PlexAccount.generation`); whatever was still running drops its result, and deletes a token it saved after the cancel. URLSession reports a cancel as `URLError.cancelled`, not `CancellationError`.
- **A new library address clears the last answer** at once, so an old server that hangs can't leave its result on show.
- **Several drives:** each disc is its own job; reading runs side by side, ripping one at a time. The title window keeps its disc (`JobQueue.confirming`) until that one is dealt with; "Confirm…" switches it on purpose. Not tried with two real drives.
- **A different subtitle file already in the library** is kept and reported as a warning; the film itself still never overwrites anything.

## 2026-12-28: TV series (0.3.0, in progress)

Checked in the services' own documentation, not yet against the live APIs:

- **Plex names:** `Series (Year) {tmdb-ID}/Season 01/Series (Year) - s01e03 - Name.mkv`. The ID in braces is only shown on the series folder. Specials are season 0. The default episode order is TMDB's aired order; TheTVDB's DVD order can be chosen per series in Plex.
- **TMDB:** `search/tv` (`first_air_date_year`), `tv/{id}` (`seasons[]`), `tv/{id}/season/{n}` (`episodes[]` with `name`, `runtime`, which may be null). Episode groups have a `type`; 3 is DVD order.
- **OpenSubtitles:** for episodes, `parent_tmdb_id` (the series) with `season_number` and `episode_number`; parameters sorted and lower-case.

Decisions:

- **TV series have their own address** (`Settings.tvDestination`), because a film share can hold films at its top level. Without an address TV is not set up.
- **A bare "S1" on a label doesn't make a disc a TV disc:** on film discs it means side 1. "SEASON 1", "SERIES 1" and "S1D2" do.
- **Episodes are found by `EpisodeFinder`** from two real discs (below): "play all" first (its clips or its length are the others'), then the titles of similar length that fill most of the disc. Longer ones are marked for the user to check. The user confirms the list.

- **Each episode is its own job** (`LibraryItem.episode`), created when the user confirms the disc; jobs from one disc share a `DiscRun`. They rip one after another, one failure doesn't stop the rest, and the disc comes out after the last. An episode already in the library is skipped, not failed. When the drive drops off, "Rip Again" takes the missing episodes only.
- **Film or series:** the window starts with what the disc looks like (`EpisodeFinder.looksLikeSeries`); the user can switch. The first episode on disc 2 and later is a guess from this disc's number of episodes.
- **Home Assistant** gets `episode_done` / `episode_failed` with `season`, `episode` and `episode_title`; `title`, `year` and `tmdb_id` are the series'.

Real discs scanned (`makemkvcon info`, fixtures in the Core tests; the drive's serial number is removed):

- **DVD, "Automan_1"** (MakeMKV 2.1.0, read in 42 s with `--minlength=0`): a 3:39:59 title whose length is exactly the sum of the four others (1:12:40, 49:35, 48:47, 48:57), plus three fragments of up to 11 s. So "play all" shows by its sum, and a first episode can be half as long again as the rest: similar length alone would lose it. The label's number is the disc's, with no word saying so.
- **Blu-ray, "OBJECT Z"** (read in 46 s): six episodes of 24:10 to 25:01, one clip each, no "play all", extras of 12:00, 7:19 and 4:50. **MakeMKV listed the playlists backwards** (`00008.mpls` is title 0, `00000.mpls` title 8), so the order comes from the playlist number, not the title number. Loose `.m2ts` titles next to playlists are extras.

## 2026-12-28: first real TV disc, Blu-ray quality

- **First real episode, disc to Plex:** "OBJECT Z" s01e01, with subtitles, landed in `Object Z (1965) {tmdb-302008}/Season 01/`.
- **HD quality calibrated: `-q:v 56`** (`hevcQuality`; was a guess of 65). Three 20-second clips of that episode (1080p25 black and white, strong grain, H.264 at 38 Mbit/s), bundled ffmpeg 9.1, the app's own arguments:

  | `-q:v` | video Mbit/s | SSIM vs source |
  |---|---|---|
  | 40 | 0.56 | 0.891 |
  | 45 | 1.06 | 0.897 |
  | 50 | 2.02 | 0.903 |
  | 53 | 6.46 | 0.922 |
  | 56 | 8.77 | 0.930 |
  | 60 | 13.74 | 0.943 |
  | 65 | 25.81 | 0.968 |

  Grain keeps SSIM low, so stills at double size decided: at 56 faces, hair and edges match the source and some grain goes; at 53 flat walls turn patchy; at 50 they are smooth and skin looks waxy. One grainy disc: recheck on a modern colour film. 4K uses the same setting and is not calibrated.
- **MakeMKV numbers titles by what `--minlength` leaves in.** The same index names another title when the option differs, so scan and rip must use the same value (the app does).
- **Quitting ends the tools.** A child process outlives the app: after quitting during a scan, `makemkvcon` went on, and the next start added another one on the same drive (three at once, seen live). `RunningTools` ends them on `willTerminate`: SIGTERM, then SIGKILL after 2 seconds. A crash or Force Quit can still leave one behind.
- **What the library already has** is looked up while the confirm window is open, and again right before each rip. Before, only the app's exact `.mkv` path counted, and most films in a real library are `.mp4`: they would have been ripped a second time. Now a folder counts by its `{tmdb-ID}` (or exact "Title (Year)" without one), and any video in it; an episode counts by its number in the file name.
- **Skip is the default; Replace and Keep Both are choices.** The window shows resolution, codec, bitrate, sound and size of the existing file (ffprobe, read-only) next to what the disc offers. The verdict compares resolution; the disc's bitrate is before encoding and the file's after, so only a file with less than a tenth of the disc's (HEVC and AV1 counted 1.6-fold) is called strongly compressed. That limit is a rule of thumb. A film already there is now "skipped", not "failed", and sends no `film_failed`.
- **`Action.replace` is the only thing that removes a library file**, and only the one the user chose. The new file is copied in full under another name first (sizes compared), then swapped in by renames; the old one comes back if that fails. A file with several episodes, or one of several versions, is never offered for replacing. Subtitles of the same kind are replaced too; other old ones stay, with a warning.
- **A rip that fails is tried once more** after 5 seconds, into a fresh folder. Seen live: `makemkvcon` ended with 11 on the first of six episodes and ripped the next ones from the same disc; cause unknown, because its messages (stdout, not stderr) weren't kept. The error now carries the last three, and a crash (signal) is told from an exit code.
- **Encoding and subtitle settings count from the moment the encode starts**, not from when the disc went in: a quality changed in between was silently ignored. Destination, Plex and dry run still come from the disc's start.
- **Return doesn't confirm in a window that opened by itself**, and nothing can be confirmed until the library check is through. The window takes the keyboard when a disc is ready, so a Return meant for another app could start a rip at once; the user reported a rip that began without a window having been noticed (cause not proven). A library folder that can't be read now stops the rip instead of counting as empty.
- **Library tool for series** (`plan --tv`): the series is Plex's match, names come from TMDB (as in the app), and the episode number must agree between Plex and the file name. Subtitles with the same name move along. A plan's header says it is for series and an undo log shows it by its paths, so neither can run against the films. Plex passes over files without an episode number ("Part 1"): those get a suggested name, always as `review`. Verified on the real server: series IDs are only on `type=2` items, episodes (`type=4`) carry their own.
- **Episodes of exactly the same size are held back** (`review`): on the real share, three files numbered as different episodes were one and the same. A second encode of it had another size, so this check does not find every copy.
- **No eject while the screen is locked.** macOS refuses it: loginwindow answers the unmount with "not permitted" (seen in the system log: `CopySLUnmountApprovalCallback … Allow = NO`, screen locked since half an hour before). Not forced; `UnlockWatcher` waits for `com.apple.screenIsUnlocked` and the queue tries again, three times 2 seconds apart. That notification is undocumented but shows in the log at each unlock (macOS 27.3); it needs `.deliverImmediately`, because AppKit holds distributed notifications back from an app that isn't in front. A disc taken out meanwhile is forgotten, since the next one gets the same device name.
- **A tool's output is complete only at the end of its pipes.** The runner used to stop reading as soon as the tool ended, while a handler could still hold the last piece: under load `ffprobe` "succeeded" with empty output (in 0.2.1 too). It now waits for the end of both pipes, at most 2 seconds. `ToolOutputTests` starts 960 short tools and failed before.
- **From the review of 0.3.0:** *Replace* is offered for an episode only if the file name says it holds just that one (a doubt counts as no), and the window names the file it deletes. Return counts for one job, not for the window, which goes on to the next disc by itself. An eject belongs to a disc's stay in the drive (`DiscStay`), not to its device name. Left as it is: if the Mac goes down between the two renames of a same-name swap, the old file stays as `….mkv.replaced` until the same film is replaced again.

## 2026-12-30: HD quality 60

- **HD default raised from `-q:v 56` to 60** (`hevcQuality`). The 56 came from one old black-and-white series; this is the recheck on a modern colour film: *The Butler* (2013), 1080p23.976 H.264 at about 29 Mbit/s, eight 20-second scenes, bundled ffmpeg, the app's own arguments, averages:

  | `-q:v` | video Mbit/s | SSIM-Y | XPSNR-Y |
  |---|---|---|---|
  | 53 | 2.00 | 0.9624 | 33.90 |
  | 56 | 2.57 | 0.9640 | 34.21 |
  | 60 | 4.26 | 0.9676 | 34.96 |
  | 65 | 9.50 | 0.9747 | 36.55 |

  In stills at double size, 56 loses the grain, smooths skin a little too much and turns very dark areas slightly blotchy; 60 keeps more skin texture and smoother shadows; 65 is closest but over twice the size of 60. The whole film at 60 is 7.9 GB with E-AC-3 and DTS-HD MA 5.1. The user watched it in Plex and found 60 fine. A saved setting stays as it is. 4K uses the same value, still untested.

## 2026-12-30: subtitle reading that hangs

- **Vision can hang for good.** Seen live: first `e5rtError … e5rt_execution_stream_prewire_in_use_allocations call failed`, then calls that never returned. The system log showed `ANEServicesDeviceOpen IOServiceOpen failed` for Apple's `mediaanalysisd` too, so the Neural Engine's driver was stuck. Setting the CPU as compute device hung as well; only a restart of the Mac helped.
- **What it did to the app** (from the code): films are processed one at a time, so every film behind it waited, and Cancel marked the job but didn't free the queue.
- **Two minutes without a finished caption counts as a hang** (`SubtitleOCR.read`). Normal is about 0.1 s: 1,753 captions of a real Blu-ray took 184 s. The limit is per caption, so long tracks aren't cut off; `SuspendingClock` stands still while the Mac sleeps. The film goes on without that track, other sources are still tried.
- **After a hang the app reads no image subtitles until it is reopened** (`OCRHealth.shared`), so later films don't wait and no more threads get stuck. A track without captions to read (no forced lines) still counts as "none".
- **The stuck thread can't be ended**, only left behind; it has its own queue so Swift's small thread pool doesn't lose one. Whether the app quits cleanly in that state is untested, because the real fault can't be triggered.
- **From the review of 0.3.1:** a hang is reported even when OpenSubtitles supplies the file; before, every later film would have skipped its disc's subtitles without a word. The limit counts only while Vision has a caption, not while the track loads. The stuck thread keeps one caption, not the whole track. An error from Vision (the first sign seen live) also says to restart if it happens again, but doesn't set the flag. A cancel doesn't either, so the next film waits its own two minutes.
- Not done: keeping the track to add subtitles after a restart. A film that hits this needs a new rip for subtitles from the disc.

## 2026-12-30: a drive that makes no progress

- **Seen live:** a DVD rip stood still at 302 MB while `makemkvcon` stayed alive, mostly in uninterruptible wait; the kernel logged `disk6: I/O error` minutes apart. The app showed the same progress bar throughout; the user noticed by the sound of the drive.
- **Five minutes without any movement is a stall** (`JobQueue.watchingForStall`, looked at every 15 seconds): neither the file's size nor MakeMKV's total or current progress changes (a new step counts once it reports progress). Quiet phases are normal (about two minutes passed before that rip's file appeared), so not shorter. `SuspendingClock` stands still while the Mac sleeps. Reading the disc is watched too.
- **It only warns** (row, and a notification at most every half hour, as a creeping drive stalls again and again) and never cancels: a drive may get past a bad spot, and stopping loses the whole rip. The warning goes away when something moves.
- **MakeMKV's own messages** during a rip used to be shown only after a failure. The last one that sounds like trouble (error, fail, corrupt, unable) now appears with the warning. Which messages it sends during such a stall is **not verified**; if it runs in another language, the filter finds nothing and the warning stands alone.
- **From the review of 0.3.2:** the advice for episodes no longer points to **Cancel All**, which also drops episodes already ripped. A cancelled `makemkvcon` in uninterruptible wait ends only when that wait does, even after SIGKILL, and keeps the rip slot; the waiting row now says so, but only while the tool itself runs (`stoppingRip`), not while a share or an eject hangs. A notification held back by the half hour is sent later if the stall lasts. A drive that moves a little at least every five minutes never warns; accepted.
