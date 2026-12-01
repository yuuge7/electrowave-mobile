# Electrowave Mobile

A local music player for Android, built with Flutter. Your files, on your phone — no streaming, no accounts, no telemetry.

## Features

- **Library** — pick a folder and it scans recursively for audio (mp3, flac, m4a, ogg, wav), reading tags, track/disc numbers and album art. Art comes from the embedded tag, falling back to a `cover.jpg` / `folder.jpg` sitting next to the files. Browse by **tracks, albums, artists or folders**; search by title, artist, or album; sort by title, artist, date added, or play count.
- **Smart lists** — Favorites, Recently added, Recently played and Most played, generated from listening data.
- **Favorites** — heart any track from the now-playing screen or its context menu.
- **Tag editor** — fix title, artist, album, genre, track/disc number and year in-app. Writes the file's tags and the library row, so a rescan won't undo your edit. Only the fields you change are written, and clearing a field removes its tag.
- **Removed tracks** — removing a track is a soft delete, so play history survives; Settings → Removed tracks restores it or deletes it for good. Audio files on disk are never touched.
- **Equalizer** — 10-band EQ (±12 dB) with presets, plus ReplayGain volume normalization per track or per album.
- **Playback speed** — 0.5× to 2×, persisted and re-applied to every track. Pitch-preserving: the chain runs mpv's `scaletempo2` time-stretcher with a music-tuned window instead of mpv's speech-oriented automatic correction.
- **Appearance** — light / dark / follow-system, and optional Material You colors from your wallpaper.
- **Home screen widget** — a compact 3×1 bar: album art, current track and previous / play-pause / next without unlocking. The card fills the cell the launcher hands out and its contents stretch with it, so it looks the same whatever row height your launcher uses.
- **Playback** — powered by `media_kit`. Play/pause, seek, next/previous, shuffle, repeat (off / all / one). Mini player above the navigation bar expands to a full now-playing screen.
- **Background playback** — keeps playing with the screen off, with a media notification, lock screen controls, audio focus handling, and headset/bluetooth button support.
- **Queue system** — playing a track from any list sets that list as the playback context; a manual queue (*Play next* / *Add to queue*) always takes priority. Reorder or remove from the queue screen.
- **Sleep timer** — 15/30/45/60 min presets, custom duration, or "end of current track". Countdown chip on the now-playing screen; cancel or extend (+15 min) anytime. Fades out, then **closes the app outright** — playback service, notification and player all go, with position and queue saved for the next launch.
- **Skip silence** — cuts silent stretches out as the audio plays (mpv `silenceremove`), so tracks finish before their tagged length.
- **Fade on pause** — short volume ramp on pause and resume instead of cutting the waveform mid-cycle. On by default; both live in Settings → Playback.
- **Stop when unattended** — playback stops after a chosen stretch with no interaction at all (Settings → Playback: off / 30 min / 1 / 2 / 4 / 8 h, default 2 h). Any touch in the app, notification, widget or headset button resets it; automatic track advances do not.
- **Playlists** — create, rename, reorder; add tracks from any track's context menu.
- **Smart playlists** — saved rules instead of a fixed track list, re-evaluated every time you open them: play count, measured time listened, last played / date added windows, favourite, genre / artist / album / title text, year, duration. Match all or any rule, sort (including random), optional cap, and a live match count while you edit.
- **Play tracking** — a listen is logged once a quarter of the track (at most 4 minutes) has *actually been heard*, feeding play counts and last-played dates. Scrubbing past the mark doesn't count, and a track looping under the same load books one play per further track-length of audio.
- **Stats ("Wrapped")** — total listening time, top tracks, and top artists, filterable by month, year, or all time.
- **Time listened** — a separate stats category ranking tracks by the time you *actually* spent listening, measured from playback rather than inferred from play counts: a skipped track only counts for the part you heard, and playback speed counts as real time (a 1:00 track is 0:40 at 1.5× and 1:20 at 0.75×). Play counts use the recording's own timeline instead, so a track counts as played whatever speed it ran at.
- **Year in review** — a contributions-style calendar heatmap of the year's listening, plus hours, active days, longest streak, busiest day and the year's top track/artist. The summary card renders to a PNG you can share.
- **Backup & restore** — a single `.ewbackup` file includes the database, settings, EQ profiles, queue, library folders and cached artwork. Imports validate integrity, schema and references before staging; replacement is journaled and a safety copy can undo a restore. Legacy Electrowave `.db` exports remain supported. Optional weekly backups use a persisted Android folder grant and retain the latest five.
- **Large libraries** — persisted folder lists, incremental size/date scanning, cancellation and progress, FTS5 indexed search, remembered sort direction and A–Z rails on tracks, albums and artists.
- **Library tools** — long-press for bulk queue, playlist, tag and hide actions; album artist grouping; genre/year/decade browsing; library size/format summary; duplicate review. Music files are only changed by explicit tag edits.
- **Portable files** — import/export M3U/M3U8 playlists and export stats as CSV or JSON. Unresolved playlist paths are reported.
- **Ratings** - 0-5 stars, written to MP3/FLAC/WAV tags through the tag editor. Other formats keep ratings in the library.
- **Private sessions** — temporarily stop recording plays, starts, skips and measured time.
- **Audio** — named 10-band presets and speaker/headphones/Bluetooth profiles, mono audio, local headphone crossfeed, real decoded waveforms and ReplayGain 2.0 analysis for missing gains. Calculated gains stay in the library; sources stay unchanged. PCM WAV EQ and crossfeed use temporary 24-bit lossless playback copies because the bundled libmpv lacks the necessary converter/filter. EQ itself still runs inside mpv.
- **Android controls** — Shuffle all / Resume / Favourites launcher shortcuts, a play/pause Quick Settings tile, 3×1 / 2×2 / 4×2 widgets, and an Android 13 monochrome icon.
- **Optional gapless** — mpv receives only the current track and its staged successor. Dart retains manual-queue, shuffle, repeat and sleep-timer decisions. Disabled by default.
- **Diagnostics** — bounded local error logs, manual log export, startup database checks and backup recovery. No upload or reporting service.

## Permissions

- **Music & audio access** (`READ_MEDIA_AUDIO`, Android 13+; `READ_EXTERNAL_STORAGE` on older versions) — required to scan your music. Nothing leaves the device.
- **Notifications** — for the playback controls notification.
- **Ignore battery optimizations** — optional, requested from Settings → Playback. Aggressive OEM power managers (Xiaomi, Samsung, Huawei…) kill background playback without it.

## Building from source

Requirements: Flutter (stable channel) with the Android toolchain (`flutter doctor` should be green).

```bash
flutter pub get
dart run build_runner build   # drift codegen
flutter build apk --release
```

APK lands in `build/app/outputs/flutter-apk/app-release.apk`.

Debug builds install as **Electrowave Dev** (`com.example.electrowave_mobile.debug`) with their own library. Release builds keep the original application ID.

## Tech stack

Flutter · Riverpod · go_router · media_kit · drift/SQLite · audio_metadata_reader · audio_service

## Project structure

```
lib/
├── core/database/      # drift schema: tracks, playback history, playlists
├── features/
│   ├── library/        # scanning, track list, search/sort
│   ├── player/         # playback, queue, sleep timer, scrobbling
│   ├── playlists/
│   ├── settings/       # backup/restore
│   └── stats/
└── shared/widgets/     # nav shell, mini player
```

## Development notes

Non-obvious constraints — breaking these produces bugs that only show up after long real-world use:

- **`androidStopForegroundOnPause` must stay `false`** (`main.dart`). media_kit emits a brief `playing=false` at every track transition; leaving the foreground state there releases audio_service's wake lock exactly when Dart needs CPU to open the next file, so playback dies mid-queue once the device is dozing. The handler compensates with a 15-minute idle-stop timer. `androidNotificationOngoing` must be `false` while this is.
- **Never broadcast playback state on position ticks** (`audio_handler.dart`). Android extrapolates notification progress from `updatePosition`/`updateTime`/`speed`, so `_broadcast` is event-driven only (play/pause, buffering, seek).
- **Album art decodes must pass a bounded `cacheWidth`** (`ArtThumb`). A full-resolution decode of oversized embedded art fails where a downscaled decode of the same file succeeds — that's what makes large art fall back to the gray placeholder.
- **`android/gradle.properties` must keep `android.builtInKotlin=false`**, and file_picker stays pinned to 10.x: 11.x requires built-in Kotlin while audio_service and others still apply the external Kotlin plugin, and mixing them fails the Gradle build.
- **Import collisions**: media_kit exports its own `Track` — import it with `hide Track` where the drift `Track` is in scope. Flutter's material library exports `RepeatMode`, so `now_playing_screen.dart` imports material with `hide RepeatMode`.
- **Bootstrap order** in `main.dart`: MediaKit init → staged backup import (must precede opening the DB) → `AppDatabase` → `AudioService.init` → `ProviderScope` overrides.
- **Release signing**: keystore at `android/app/electrowave-release.jks` (PKCS12, alias `electrowave`) plus `android/key.properties`, both gitignored. Builds fall back to the debug key when `key.properties` is absent — so a local `flutter build apk --release` succeeding does **not** prove the release key works.

  CI restores both from the `KEYSTORE_BASE64` and `KEYSTORE_PASSWORD` secrets. To regenerate `KEYSTORE_BASE64` (single line, no wrapping, straight to the clipboard so it never lands in a file or shell history):

  ```powershell
  [Convert]::ToBase64String([IO.File]::ReadAllBytes("android\app\electrowave-release.jks")) | Set-Clipboard
  ```

  Paste that as the secret value. Do **not** use `certutil -encode`: it wraps the output in `-----BEGIN CERTIFICATE-----` lines, which `base64 -d` rejects. The workflow verifies the restored keystore with `keytool` and prints its size and SHA-256, so a mismatch fails at the restore step with a readable message instead of surfacing as a DER/ASN.1 parse error (`Tag number over 30 is not supported`) inside `:app:packageRelease`.
- Run `dart run build_runner build` after editing the drift schema in `lib/core/database/database.dart`. The schema is at **v7**; `MigrationStrategy` adds `isFavorite`, `trackNumber`, `discNumber` and `year` (v2) and creates `listening_sessions` (v3), so existing installs upgrade in place. v7 changes no tables: it marks rows from older importers by making `fileModifiedMs` negative, and `repairLegacyTracks` corrects their artist and cover in the background. That is **not** a re-import, and must not become one: edits to files that can't be written exist only in the library, so a value is replaced only when it is exactly what the old importer would have stored. `kBackupSchemaVersion` has to move with the schema.
- **Open the live database with `BackupService.prepareLiveDatabase`, never `validateDatabase`.** A process killed mid-write leaves a journal that SQLite can only roll back over a *writable* connection; a read-only one fails with code 776 and would lock people out of a healthy library. The read-only check is for backups and imports, which must not be modified.
- **Row ids can disappear while a track plays** (deleted for good, or merged by a scan or tag edit). Foreign keys are on, `recordPlay` and `startListeningSession` ignore ids that are gone, and anything that holds an id has to follow `AppDatabase.trackIdChanges`.
- **Title + artist never decides alone that two rows are one song.** Their lengths must match too, plus either the album or a missing file (which is what a rename looks like). Otherwise live and studio versions hide each other.
- **Don't take an MP3's or WAV's artist from `readMetadata()`.** It prefers the album artist (TPE2) over the track artist (TPE1) and reports no album artist. `parseTags` reads both frames. A blank frame counts as missing, so never write one.
- **Link to albums with `albumKey(album, albumArtist)`.** The name alone only finds tracks without an album artist.
- **Futures that later work waits on must not stay failed.** `_listenWrites`, `_transition` and `restore()` each gate playback, so an error kept in one is thrown again at every track change until a restart. Catch and log inside the chain. Use `_record` for statistics: `catchError` on a `Future<void>` that is really a `Future<int>` throws an error of its own.
- **The player must not be read from `sleepTimerProvider`**; it already listens to that provider. Riverpod only rejects the cycle in debug builds, so it looks fine in release. Use `onExpired`.
- **A file mpv can't open reports neither completion nor failure**; media_kit just stays "buffering". `_watchForLoadFailure` looks for mpv going back to idle. Don't skip on the error stream alone, which also carries errors that don't stop playback.
- **Use the handler's `playing` and `position`, not mpv's.** mpv still says "playing" while a pause fades out, and has the previous file's position while the next one loads.
- **audio_service destroys the Flutter engine but not the process**, which strands the mpv core with a callback into a dead isolate. `MpvOrphan.cleanUp` must run before `MediaKit.ensureInitialized`, and `ElectrowaveApplication` must delete the `mpv-handle` file first. Don't keep the engine alive by binding the service: its wake lock is only released when the service is destroyed.
- **Headset Play and Pause keys both toggle.** That is audio_service's choice, because some headsets send the same key whatever the state. `click` never sees the key code, so telling them apart would take a native change, and testing on real Bluetooth devices.
- **`PlaybackHistory` and `ListeningSessions` measure different things and must not be merged.** Every stat built on `PlaybackHistory` multiplies its rows by the track's full `durationMs`, so a track skipped after ten seconds counts as a full listen — that is what "Top tracks" and the headline total have always meant. `ListeningSessions` sums position deltas the player actually emitted. The two disagree by design, and the gap is largest for anyone who skips a lot.
- **EQ and ReplayGain run inside libmpv, not Android.** media_kit doesn't expose the Android audio session id, so the platform `AudioEffect` API (Equalizer/BassBoost) is unreachable. `applyAudioSettings` builds an mpv `af` chain of `equalizer` filters and sets mpv's own `replaygain` property instead — no Android audio session id is needed.
- Playback speed must be re-applied after every `Player.open()`; mpv resets it per file. The handler keeps `_desiredRate` for exactly that.
- **The handler owns mpv's `af` chain outright.** media_kit's `setRate` only sets `speed` and leaves stretching to `audio-pitch-correction`, which inserts plain `scaletempo` at a 60 ms stride — audibly warbly on music. `_applyFilterChain` inserts a tuned `scaletempo2` itself (only when the rate is off 1.0×) and sets `audio-pitch-correction=no`, so exactly one stretcher is in the chain. `NativePlayer.setProperty` discards libmpv's return code, so `_probeStretchFilter` reads `af` back to find out whether a filter actually exists in this build — mpv rejects the entire list if one name is unknown.
- **POST_NOTIFICATIONS is not optional on Android 13+, and granting it is not sufficient.** Without the permission the foreground service still starts and audio still plays, but the media notification and lock screen controls are dropped silently. Worse, the `com.example.electrowave.playback` *channel* can be switched off on its own — permission checks still answer "granted" while nothing is ever shown. `permission_handler` cannot see channel state, so `MainActivity` exposes an `electrowave/notifications` MethodChannel reporting `appEnabled` / `channelExists` / `channelBlocked`, and deep-links to `ACTION_CHANNEL_NOTIFICATION_SETTINGS`. Settings → Playback → *Playback notification* reports which of the three it is.
- audio_service posts the notification **only on a `playing` false→true transition** (`enterPlayingState` → `internalStartForeground`); there is no other path that sets `notificationCreated`. So anything that publishes a stale `playing` value, or that calls `stop()` (which cancels the notification and stops the service), leaves the user with no controls until the next real play transition.
- Albums are grouped by **album plus album-artist tag** when that tag exists. Untagged albums retain album-name grouping so compilations stay together; the display artist falls back to Various artists when appropriate.

### Validation

Run `flutter analyze` and `flutter test` before a release; CI now enforces both, on the Flutter version pinned in `release.yml`. Keep that the same as your local one. Migration tests rebuild historical schemas 1–6, backup tests exercise restore/undo/rejection/interrupted recovery, and the search test uses 10,500 tracks.

Tests generate their audio and database fixtures in temporary directories; no sample music, emulator harnesses or QA output is required in the repository. Check playback, widgets, backups and recovery on an Android emulator before a release. Headphone, Bluetooth and manufacturer-specific sleep behaviour also need real-device checks.

## License

See [LICENSE](LICENSE).
