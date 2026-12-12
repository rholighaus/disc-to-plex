# Disc to Plex: project brief

Recorded from the original planning session (December 2026). Decisions made since are in [DECISIONS.md](DECISIONS.md); where they differ, DECISIONS.md wins.

## Working rules

- **Plan first.** Present a plan and wait for approval before making changes. Report findings before modifying anything.
- **Dry-run by default.** Every operation that writes, moves, uploads or deletes files must support a dry-run mode, and the app's first run defaults to it.
- **Verify, don't assume.** Check tool versions, file formats and API behaviour before relying on them.

## Goal

A native macOS menu-bar app. The user inserts a DVD or Blu-ray and confirms the film title; the app does the rest: rip, transcode, subtitles, file naming, copy to Plex, library scan, eject. Title confirmation is the only manual step.

It installs from a .dmg on any Apple Silicon Mac, so it can be shared with other people in the household.

## Playback environment

The output targets a typical home setup. Aim: Plex Media Server never transcodes at playback.

- **Plex Media Server** on a low-power home server (e.g. in Docker), reachable over SMB.
- **Apple TV 4K** with the Plex app: the main client, connected to a 4K TV, audio over eARC to a Dolby soundbar.
- **A smart TV's built-in Plex app** (e.g. older Tizen models): secondary client.
  - Cannot play TrueHD or any DTS, and cannot pass them through to the soundbar, so Plex would transcode the audio.
  - Subtitles on while audio is being transcoded makes Plex transcode the video too, losing HDR. This drives the audio rule.
  - No Dolby Vision.
- **Uploads** go to the Plex server over an SMB share.

## Output requirements

### Video
- Default: HEVC 10-bit with VideoToolbox hardware encoding; quality configurable.
- Option: remux (main feature video untouched).
- DVD: native resolution, no upscaling; correct anamorphic aspect; deinterlace or inverse-telecine only when the source needs it.
- Blu-ray: 1080p.
- UHD Blu-ray: keep HDR10, drop Dolby Vision. Needs a MakeMKV-supported UHD drive (not chosen yet).

### Audio
- Default track: Dolby Digital Plus (EAC3) 5.1; both clients play it directly.
- Second track: the original lossless track (TrueHD or DTS-HD), after the EAC3 track. Configurable.
- Source already AC3 or EAC3 (typical DVD): keep as-is, no extra track.
- TrueHD Atmos is lost on both clients; accepted.

### Subtitles
- Never burned in, never embedded image-based (PGS/VobSub). Separate SRT sidecars only.
- Foreign-language film (primary audio not English): English subtitles.
- English-language film: English SDH/CC.
- Any film: English forced subtitles if present.
- Source: OCR of the disc's image subtitles with the macOS Vision framework. Fallback: OpenSubtitles API (hearing-impaired flag for SDH; match on runtime/hash).
- Plex naming: `.en.srt`, `.en.sdh.srt`, `.en.forced.srt`.

### Title and naming
- Suggest a title from the cleaned volume label, looked up on TMDB and checked against the disc runtime. Window shows title, year, poster; Enter confirms, user can type a correction.
- Plex path: `Movies/Title (Year) {tmdb-ID}/Title (Year) {tmdb-ID}.mkv`; Movies folder name configurable.
- Main title: longest by default. Obfuscated discs: compare candidates with TMDB runtime; if still ambiguous, a short picker in the title window.

### Workflow
- Detect disc insertion with DiskArbitration.
- Queue: rip the next disc while the previous one encodes.
- Menu-bar progress; macOS notification when a film is done.
- After copying: Plex library scan, then eject.
- Optional Home Assistant webhook notification.

### Settings (all configurable)
- Destination: SMB share URL (auto-mounted) or local folder; Movies folder name.
- Plex: server URL; sign-in via Plex PIN/OAuth (no token pasting); used for library scans.
- Encoding: HEVC with quality slider, or remux; keep-original-audio toggle.
- Subtitles: the rules above, with toggles.
- Accounts: TMDB API key, OpenSubtitles login.
- Behaviour: eject when done, keep temp files, dry-run mode.
- Import/export settings, to set up another Mac. Secrets live in the Keychain and are never exported.

## Dependencies and packaging
- **MakeMKV** cannot be bundled. On first launch check `/Applications/MakeMKV.app` (contains `makemkvcon`); if missing, guide the user to download it and enter a licence or beta key.
- **ffmpeg**: bundle an arm64 build with VideoToolbox HEVC and an EAC3 encoder.
- **HandBrakeCLI**: only if used (decision: not used).
- Target macOS 14+ on Apple Silicon.
- Public GitHub repo; GitHub Actions on macOS builds the .dmg per release; Sparkle update check via GitHub Releases.
- Code signing: support both Developer ID signed/notarised and unsigned builds (unsigned needs a one-time approval in System Settings → Privacy & Security).

## Testing
- Unit tests: label cleanup, TMDB matching, main-title selection, audio and subtitle rules, Plex naming.
- Integration: dry-run of the whole pipeline against a sample MKV (no disc).
- Before each release: an independent review in a fresh session.

## Legal note
In the UK, ripping copy-protected discs is technically not permitted, even for personal use. MakeMKV does the decryption; this app only orchestrates it.
