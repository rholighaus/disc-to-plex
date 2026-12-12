# Disc to Plex

A macOS menu-bar app for Apple Silicon: insert a DVD or Blu-ray, confirm the film title, and it rips, encodes, adds SRT subtitles, names the file the Plex way, copies it to your Plex server, triggers a library scan and ejects.

**Status:** early development. Nothing to install yet.

Requires [MakeMKV](https://www.makemkv.com) (installed separately). Ripping copy-protected discs may not be legal where you live; this app only orchestrates MakeMKV and ffmpeg.

See `docs/BRIEF.md` for the full specification.

## Building from source

Needs macOS 14+ on Apple Silicon and Xcode (Swift 6).

```bash
scripts/build-ffmpeg.sh   # once: builds the bundled LGPL ffmpeg (about 3 minutes)
make test                 # unit and integration tests
make app                  # build/Disc to Plex.app, signed ad hoc
make run                  # build and open it
```

Set `CODESIGN_IDENTITY` to a Developer ID identity for a signed build. The app starts in dry-run mode: it reads discs and plans everything, but writes nothing until you switch dry-run off in Settings.

`build/Disc to Plex.app/Contents/MacOS/DiscToPlex --snapshot <folder>` renders the main windows with sample data to PNG files, without touching settings, the Keychain or any disc.
