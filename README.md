# Disc to Plex

A macOS menu-bar app for Apple Silicon. Insert a DVD or Blu-ray and confirm the film or the episodes; the app does the rest:

1. rips the main feature, or each episode, with MakeMKV,
2. encodes it to HEVC 10-bit with the Mac's hardware encoder (or keeps it untouched, if you prefer),
3. writes English subtitles as `.srt` files next to the film (read from the disc with OCR, or downloaded from OpenSubtitles),
4. names it the way Plex expects: `Title (Year) {tmdb-ID}/Title (Year) {tmdb-ID}.mkv`, or `Series (Year) {tmdb-ID}/Season 01/Series (Year) - s01e01 - Episode.mkv`,
5. copies it to your Plex library over SMB or to a local folder,
6. asks Plex to scan the new folder, and ejects the disc.

The output is chosen so that an Apple TV and typical smart-TV Plex apps play it directly, without Plex transcoding. See [docs/BRIEF.md](docs/BRIEF.md) for the full specification and [docs/DECISIONS.md](docs/DECISIONS.md) for what was verified along the way.

**Status:** early, but in daily use. The quality settings were tuned on a few DVDs and two Blu-rays; 4K is not calibrated yet. [Download the latest version](https://github.com/rholighaus/disc-to-plex/releases/latest), or build it yourself.

Ripping copy-protected discs may not be legal where you live. This app only drives MakeMKV and ffmpeg.

## What you need

- A Mac with Apple Silicon (M1 or later) and macOS 14 Sonoma or later.
- An optical drive that MakeMKV supports. USB drives work; give them a good cable and port, since a drive that drops out mid-rip fails the rip.
- [MakeMKV](https://www.makemkv.com), installed in `/Applications`. It needs a registration key, or the free beta key while MakeMKV is in beta; see its website. Open it once and read a disc with it, to be sure it works on its own.
- A Plex Media Server with a films library (and a TV library, if you want to rip series), and a way to write into that library's folder: an SMB share (for example on a NAS) or a folder on this Mac.
- A [TMDB](https://www.themoviedb.org/settings/api) API key or read access token (free), for title suggestions.
- Optional: an [OpenSubtitles](https://www.opensubtitles.com/consumers) API key and account, for films whose disc has no English subtitles.

## Install

1. Download `Disc-to-Plex-….zip` from the [latest release](https://github.com/rholighaus/disc-to-plex/releases/latest) and unpack it.
2. Move **Disc to Plex** to the **Applications** folder.
3. Open it. macOS blocks it the first time, because the app is self-signed and not notarised by Apple. Close the message, open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.

If it still won't open, or macOS says it is not responding, restart the Mac and open it again.

Only the first installation needs this; later versions install from [inside the app](#updating). ffmpeg is included, MakeMKV is not (see above). Continue with [First start](#first-start).

## Build it yourself

You don't need this if you downloaded the app. It takes about 10 minutes, mostly waiting, plus the time to install Xcode.

### 1. Install Xcode

Install [Xcode](https://apps.apple.com/app/xcode/id497799835) from the App Store (free, several GB) and open it once, so it can finish installing. The smaller Command Line Tools are not enough: they lack a part of SwiftUI the app needs. Then check in Terminal that Swift is version 6 or later:

```bash
swift --version
```

If that fails or mentions the Command Line Tools, point it at Xcode:

```bash
sudo xcode-select -s /Applications/Xcode.app
```

### 2. Get the source

```bash
git clone https://github.com/rholighaus/disc-to-plex.git
```

```bash
cd disc-to-plex
```

### 3. Build ffmpeg (once)

```bash
scripts/build-ffmpeg.sh
```

This downloads the pinned ffmpeg source, checks its checksum, and builds an LGPL-only `ffmpeg` and `ffprobe` with the hardware encoders the app uses. It takes a few minutes and checks that every needed feature is there.

### 4. Create a signing certificate (recommended, once)

```bash
scripts/make-signing-identity.sh
```

This puts a self-signed certificate called "Disc to Plex Local Signing" in your login keychain. It is only trusted on your Mac and needs no admin password. Without it the app is signed ad hoc, and macOS asks again for Keychain and disc access after every rebuild.

### 5. Build the app

```bash
make app
```

The app appears as `build/Disc to Plex.app`. Copy it to `/Applications`, or run it from where it is:

```bash
make run
```

To check everything first, `make test` runs the test suite.

## First start

Disc to Plex lives in the menu bar (an optical-drive icon); it has no Dock icon. Click the icon, then the gear button at the bottom of its menu to open Settings.

1. **Accounts:** paste your TMDB key, and the OpenSubtitles key, username and password if you have them. They are stored in the macOS Keychain, never in a file.
2. **General → Library:** choose **SMB share** and enter the share, such as `smb://nas.local/media`, then click **Connect**; or choose **Local folder**. Set **Movies folder** to the folder Plex reads films from, or leave it empty if that is the top of the share. For TV discs, fill in **TV series** below it the same way.
3. **Plex:** click **Sign in with Plex…** and approve the app in your browser. Then pick your server and your films library, and your TV library if you have one, so the app can ask Plex to scan what is new.
4. **Encoding** and **Subtitles:** the defaults suit most people. DVDs are encoded at quality 53, which gives files of roughly 1–3 GB per film; HD at 60, roughly 8 GB for a two-hour Blu-ray film.

The app starts in **dry-run** mode: it reads discs, suggests titles and shows what it would do, but writes, copies and deletes nothing. Try a disc that way first; when the plan looks right, switch **Dry run** off under **General**.

macOS will ask a few things the first time:

- **Keychain access:** choose **Always Allow**.
- **Access to files on a removable volume** (for the disc): choose **Allow**.
- **Notifications:** allow them if you want to hear when a film is done.

These answers survive updates, and also rebuilds if you built the app with the signing certificate from step 4.

## Using it

Insert a disc. A **Confirm Title** window opens with the suggested film, its poster and year. Click **Confirm** to accept, double-click another match, or type a different title to search. If the film is already in your library, the window compares your file with the disc, and you choose whether to skip, replace or keep both. That is the only step that needs you; the menu shows progress, and a notification says when the film is in Plex.

For a TV disc, switch the window to **TV Series** (it does so by itself when the disc looks like one). Check the series, the season and which episode each title is, then confirm; the episodes are ripped one after another.

While one disc encodes you can insert the next. Before each rip the app checks that the disk has room for it; if earlier films still need the space, the disc waits its turn. With more than one drive you can load several discs at once: confirm each film, and they are ripped one after another. The Mac stays awake while the app is working (you can turn that off under **General**), but closing a laptop's lid still puts it to sleep. If the library share is unreachable when a film is ready, the encoded film is kept and the menu offers **Retry Copy**. If the drive disconnects during a rip, put the same disc back and choose **Rip Again**. The disc is ejected once it is ripped; if the Mac is locked at that moment, macOS doesn't allow it, and the disc comes out when you unlock.

## Updating

The app looks for a new version once a day and shows it in its menu; click **Update…** to see what's new and install it. You can also check yourself, or turn the daily check off, under **Settings → Updates**. It never restarts while a film is in progress.

If you build the app yourself, note that installing an update replaces your build with the released one. To update from source:

```bash
git pull
```

```bash
make app
```

Quit Disc to Plex (the power button at the bottom of its menu) and open the new build.

## Library tool

`disc-to-plex-library` moves an existing flat film folder into Plex's one-folder-per-film layout, using the matches Plex has already made. It plans first and moves nothing unless you pass `--live`, and every move can be undone. `plan --tv` does the same for a TV library, giving the episodes the names Disc to Plex uses, with their titles from TMDB:

```bash
swift run disc-to-plex-library --help
```

## For developers

- `Sources/DiscToPlexCore`: pure logic, fully unit-tested.
- `Sources/DiscToPlexMedia`: runs the tools and touches files; every write is an `Action` that the dry-run performer only records.
- `Sources/DiscToPlexApp`: the SwiftUI menu-bar app.
- `build/Disc to Plex.app/Contents/MacOS/DiscToPlex --snapshot <folder>` renders the windows with sample data to PNG files, without touching settings, the Keychain or any disc.
- `make release` builds and checks a release in `dist/` without uploading anything; `make release PUBLISH=1` puts it on GitHub. It needs the update signing key, which only the maintainer has. `make test-update` runs a whole update with a throwaway app.
- `CODESIGN_IDENTITY="Developer ID Application: …" make app` signs for distribution, with the hardened runtime and a timestamp.

## Credits

Disc to Plex uses [MakeMKV](https://www.makemkv.com) (installed separately) and bundles [FFmpeg](https://ffmpeg.org) under the LGPL. Film data comes from [TMDB](https://www.themoviedb.org); this product uses the TMDB API but is not endorsed or certified by TMDB. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Licence

Disc to Plex is released under the [MIT License](LICENSE). The bundled FFmpeg keeps its own LGPL licence, and MakeMKV is not part of this project.
