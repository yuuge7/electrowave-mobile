import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:drift/drift.dart' show Value;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../core/database/database.dart';
import 'rating_tags.dart';

const Set<String> kAudioExtensions = {'.mp3', '.flac', '.m4a', '.ogg', '.wav'};

class ScanResult {
  const ScanResult({required this.added, required this.failed});

  final int added;
  final int failed;
}

/// Plain tag data extracted in a worker isolate (tag parsing is synchronous
/// and would jank the UI otherwise).
class ParsedTags {
  const ParsedTags({
    this.readable = true,
    this.legacyArtist,
    this.rating,
    this.title,
    this.albumArtist,
    this.artist,
    this.album,
    this.genre,
    this.durationMs = 0,
    this.artBytes,
    this.artName,
    this.trackNumber,
    this.discNumber,
    this.year,
  });

  /// False when nothing in the file looks like audio. An *untagged* file is
  /// readable; it just has no tags.
  final bool readable;

  /// What importers before schema 7 stored as the artist: the album artist
  /// whenever an MP3 or WAV had one. Only used to recognise their rows.
  final String? legacyArtist;

  final int? rating;
  final String? albumArtist;
  final String? title;
  final String? artist;
  final String? album;
  final String? genre;
  final int durationMs;
  final Uint8List? artBytes;

  /// File name for [artBytes] in the cover cache, see [artFileName].
  final String? artName;
  final int? trackNumber;
  final int? discNumber;
  final int? year;
}

String? _text(String? value) {
  final trimmed = value?.trim() ?? '';
  return trimmed.isEmpty ? null : trimmed;
}

ParsedTags parseTags(String filePath) {
  final file = File(filePath);
  try {
    final meta = readMetadata(file, getImage: true);
    final picture = meta.pictures.isNotEmpty ? meta.pictures.first : null;
    final artBytes = picture == null || picture.bytes.isEmpty
        ? null
        : picture.bytes;
    int? rating;
    var artist = _text(meta.artist);
    var albumArtist = _text(meta.albumArtist);
    try {
      final raw = readAllMetadata(file, getImage: false);
      if (raw is Mp3Metadata && raw.popularimeter != null) {
        final value = raw.popularimeter!.rating;
        rating = value == 0
            ? 0
            : value < 32
            ? 1
            : value < 96
            ? 2
            : value < 160
            ? 3
            : value < 224
            ? 4
            : 5;
      }
      if (raw is Mp3Metadata) {
        rating = readMp3FileRating(file) ?? rating;
      }
      if (raw is VorbisMetadata) {
        final value = raw.unknowns.entries
            .where((e) => e.key.toUpperCase() == 'RATING')
            .firstOrNull
            ?.value;
        final number = int.tryParse(value ?? '');
        // Usually out of 100, as this app writes it, but some taggers store
        // the stars themselves.
        if (number != null) {
          rating = number <= 5
              ? number.clamp(0, 5)
              : (number / 20).round().clamp(0, 5);
        }
      }
      if (raw is RiffMetadata) {
        rating = int.tryParse(raw.unknowns['IRAT'] ?? '');
      }

      // readMetadata() prefers the album artist (TPE2) over the track artist
      // (TPE1), and then reports no album artist at all. Read both frames
      // directly. A blank frame counts as missing.
      final id3 = switch (raw) {
        Mp3Metadata() => raw,
        RiffMetadata() => readRiffId3(file),
        _ => null,
      };
      if (id3 != null) {
        albumArtist = _text(id3.bandOrOrchestra);
        artist =
            _text(id3.leadPerformer) ??
            albumArtist ??
            _text(id3.originalArtist) ??
            // A WAV can keep its artist in INFO, beside an ID3 tag without one.
            (raw is RiffMetadata ? artist : null);
      }
    } catch (_) {}

    final durationMs = meta.duration?.inMilliseconds ?? 0;
    final year = meta.year?.year;
    return ParsedTags(
      // A length means frames were found; without one, look for audio.
      readable: durationMs > 0 || looksLikeAudio(file),
      legacyArtist: meta.artist,
      rating: rating,
      title: meta.title,
      albumArtist: albumArtist,
      artist: artist,
      album: meta.album,
      genre: meta.genres.isNotEmpty ? meta.genres.first : null,
      durationMs: durationMs,
      artBytes: artBytes,
      artName: artBytes == null
          ? null
          : artFileName(artBytes, picture!.mimetype),
      trackNumber: meta.trackNumber,
      discNumber: meta.discNumber,
      // The parser reports a missing MP3 year as year 0.
      year: year != null && year > 0 ? year : null,
    );
  } catch (_) {
    // Unreadable tags: fall back to the filename, as long as it is audio.
    return ParsedTags(readable: looksLikeAudio(file));
  }
}

/// The ID3 tag a WAV can carry beside its INFO fields. Walks the chunk headers
/// and reads only the tag, so a large file costs no more than a small one.
Mp3Metadata? readRiffId3(File file) {
  final input = file.openSync();
  try {
    final length = input.lengthSync();
    var at = 12;
    // Bounded: a recorder that never filled in its data size makes the audio
    // itself look like an endless run of tiny chunks.
    for (var chunk = 0; chunk < 256 && at + 8 <= length; chunk++) {
      input.setPositionSync(at);
      final header = input.readSync(8);
      if (header.length < 8) return null;
      final id = String.fromCharCodes(header, 0, 4).toLowerCase();
      final size = ByteData.sublistView(header).getUint32(4, Endian.little);
      if (id == 'id3 ') {
        if (size < 10 || at + 8 + size > length) return null;
        final marker = input.readSync(3);
        if (String.fromCharCodes(marker) != 'ID3') return null;
        input.setPositionSync(at + 8);
        return ID3v2Parser(fetchImage: false).parse(input);
      }
      at += 8 + size + (size.isOdd ? 1 : 0);
    }
    return null;
  } finally {
    input.closeSync();
  }
}

/// Whether [file] starts like one of the formats in [kAudioExtensions]. Only
/// asked when the tag parser found no length, to tell audio it cannot read
/// from a file that is not audio: empty, cut short, or renamed.
bool looksLikeAudio(File file) {
  try {
    final input = file.openSync();
    try {
      final head = input.readSync(64 * 1024);
      bool has(String magic, [int at = 0]) =>
          head.length >= at + magic.length &&
          String.fromCharCodes(head, at, at + magic.length) == magic;
      return has('ID3') ||
          has('fLaC') ||
          has('OggS') ||
          has('ftyp', 4) ||
          has('APETAGEX') ||
          ((has('RIFF') || has('RF64')) && has('WAVE', 8)) ||
          _hasMpegFrames(head);
    } finally {
      input.closeSync();
    }
  } on FileSystemException {
    return false;
  }
}

/// Two MPEG audio frames back to back. One sync word turns up by chance in
/// any few kilobytes of noise; a second exactly where the first one's header
/// says it must be does not.
bool _hasMpegFrames(Uint8List bytes) {
  for (var at = 0; at + 4 <= bytes.length; at++) {
    final length = _mpegFrameLength(bytes, at);
    if (length == null || at + length + 4 > bytes.length) continue;
    final sameStream =
        bytes[at + 1] == bytes[at + length + 1] &&
        bytes[at + 2] & 0x0c == bytes[at + length + 2] & 0x0c;
    if (sameStream && _mpegFrameLength(bytes, at + length) != null) return true;
  }
  return false;
}

int? _mpegFrameLength(Uint8List bytes, int at) {
  if (bytes[at] != 0xff || bytes[at + 1] & 0xe0 != 0xe0) return null;
  final version = (bytes[at + 1] >> 3) & 3; // 3: MPEG 1, 2: MPEG 2, 0: 2.5
  final layer = (bytes[at + 1] >> 1) & 3; // 3: I, 2: II, 1: III
  final bitrateIndex = bytes[at + 2] >> 4;
  final rateIndex = (bytes[at + 2] >> 2) & 3;
  if (version == 1 || layer == 0 || rateIndex == 3) return null;
  if (bitrateIndex == 0 || bitrateIndex == 15) return null;

  const tables = {
    'v1l1': [32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
    'v1l2': [32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
    'v1l3': [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
    'v2l1': [32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
    'v2l2': [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
  };
  final mpeg1 = version == 3;
  final table = mpeg1
      ? 'v1l${4 - layer}'
      : layer == 3
      ? 'v2l1'
      : 'v2l2';
  final bitrate = tables[table]![bitrateIndex - 1] * 1000;
  final rate =
      const [44100, 48000, 32000][rateIndex] ~/
      (mpeg1
          ? 1
          : version == 2
          ? 2
          : 4);
  final padding = (bytes[at + 2] >> 1) & 1;
  if (layer == 3) return (12 * bitrate ~/ rate + padding) * 4;
  final samples = !mpeg1 && layer == 1 ? 72 : 144;
  return samples * bitrate ~/ rate + padding;
}

const _artPrefix = 'art-';

/// Cover files are named after their own bytes (64-bit FNV-1a plus the size).
/// Tracks sharing a cover still share one file, and two different covers can
/// never meet under one name — which names built from the tags did, for any
/// artist and album written outside the Latin alphabet.
String artFileName(Uint8List bytes, String? mimeType) {
  var hash = 0xcbf29ce484222325;
  for (final byte in bytes) {
    hash = (hash ^ byte) * 0x100000001b3;
  }
  final name = BigInt.from(
    hash,
  ).toUnsigned(64).toRadixString(16).padLeft(16, '0');
  final ext = (mimeType ?? '').contains('png') ? '.png' : '.jpg';
  return '$_artPrefix$name-${bytes.length.toRadixString(16)}$ext';
}

/// Cover images to look for next to the audio file when a track carries no
/// embedded art — the common layout for CD rips and Bandcamp downloads.
const List<String> kFolderArtNames = [
  'cover',
  'folder',
  'front',
  'album',
  'albumart',
  'artwork',
  'thumb',
];

const List<String> kFolderArtExtensions = ['.jpg', '.jpeg', '.png', '.webp'];

class LibraryScanner {
  LibraryScanner(this.db);

  final AppDatabase db;

  Directory? _artDir;
  int _artWrites = 0;

  Future<Directory> _albumArtDir() async {
    if (_artDir != null) return _artDir!;
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'albumart'));
    await dir.create(recursive: true);
    _artDir = dir;
    return dir;
  }

  /// Recursively collect audio files under [folderPath]. [onUnreadable] is
  /// called when the folder itself is missing or cannot be listed, which an
  /// empty result alone does not tell apart from a folder without music.
  Future<List<String>> collectAudioFiles(
    String folderPath, {
    bool Function()? cancelled,
    void Function()? onUnreadable,
  }) async {
    final result = <String>[];
    final dir = Directory(folderPath);
    if (!await dir.exists()) {
      onUnreadable?.call();
      return result;
    }
    try {
      // Without handleError the first unreadable subfolder ends the listing,
      // and every folder after it silently goes missing from the library.
      final entries = dir.list(recursive: true, followLinks: false).handleError(
        (Object e) {
          final path = (e as FileSystemException).path;
          if (path != null && p.equals(path, folderPath)) {
            onUnreadable?.call();
          }
        },
        test: (e) => e is FileSystemException,
      );
      await for (final entity in entries) {
        if (cancelled?.call() ?? false) break;
        if (entity is File &&
            kAudioExtensions.contains(p.extension(entity.path).toLowerCase())) {
          result.add(entity.path);
        }
      }
    } on FileSystemException {
      // The folder itself is unreadable; keep what we could list.
      onUnreadable?.call();
    }
    result.sort();
    return result;
  }

  void clearCaches() => _folderArtCache.clear();

  static Future<ParsedTags> _parse(String path) =>
      Isolate.run(() => parseTags(path));

  /// Import one audio file: read tags + embedded art, upsert into the DB.
  /// Returns true on success, false for anything that is not audio.
  Future<bool> importFile(String filePath) async =>
      await importTrack(filePath) != null;

  /// [importFile], answering with the id of the library row. That row can
  /// belong to another path when the library already has a copy of the song.
  Future<int?> importTrack(String filePath) async {
    try {
      final stat = await File(filePath).stat();
      final meta = await _parse(filePath);
      if (!meta.readable) return null;

      final fallbackTitle = p.basenameWithoutExtension(filePath);
      String? artPath;
      if (meta.artBytes != null) {
        artPath = await _storeArt(meta.artBytes!, meta.artName!);
      } else {
        // No embedded art: fall back to a cover image sitting in the same
        // folder. Referenced in place — no need to copy it into app storage.
        artPath = await _findFolderArt(p.dirname(filePath));
      }

      return await db.upsertScannedTrack(
        TracksCompanion.insert(
          rating: meta.rating == null
              ? const Value.absent()
              : Value(meta.rating!.clamp(0, 5)),
          filePath: filePath,
          fileSize: Value(stat.size),
          fileModifiedMs: Value(stat.modified.millisecondsSinceEpoch),
          albumArtist: Value(meta.albumArtist),
          title: (meta.title?.trim().isNotEmpty ?? false)
              ? meta.title!.trim()
              : fallbackTitle,
          artist: meta.artist ?? kUnknownArtist,
          album: (meta.album?.trim().isNotEmpty ?? false)
              ? meta.album!.trim()
              : kUnknownAlbum,
          durationMs: meta.durationMs,
          genre: Value(
            meta.genre?.trim().isNotEmpty ?? false ? meta.genre!.trim() : null,
          ),
          albumArtPath: Value(artPath),
          trackNumber: Value(meta.trackNumber),
          discNumber: Value(meta.discNumber),
          year: Value(meta.year),
        ),
      );
    } catch (_) {
      return null;
    }
  }

  /// Folders are looked up once and cached: a scan walks an album directory
  /// track by track, so this would otherwise stat the same files repeatedly.
  final Map<String, String?> _folderArtCache = {};

  Future<String?> _findFolderArt(String folderPath) async {
    if (_folderArtCache.containsKey(folderPath)) {
      return _folderArtCache[folderPath];
    }

    String? found;
    try {
      final dir = Directory(folderPath);
      if (await dir.exists()) {
        // Index the folder's image files once, then pick by preference order
        // so 'cover.jpg' wins over 'thumb.png' regardless of listing order.
        final images = <String, String>{};
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final ext = p.extension(entity.path).toLowerCase();
          if (!kFolderArtExtensions.contains(ext)) continue;
          final stem = p.basenameWithoutExtension(entity.path).toLowerCase();
          images.putIfAbsent(stem, () => entity.path);
        }

        for (final name in kFolderArtNames) {
          if (images.containsKey(name)) {
            found = images[name];
            break;
          }
        }
        // Nothing conventionally named: accept a lone image in the folder.
        if (found == null && images.length == 1) {
          found = images.values.first;
        }
      }
    } on FileSystemException {
      // Unreadable directory: treat as "no art".
    }

    _folderArtCache[folderPath] = found;
    return found;
  }

  /// Written beside its final name first: a cover cut short by a kill would
  /// otherwise be taken for the finished file from then on.
  Future<String> _storeArt(Uint8List bytes, String name) async {
    final dir = await _albumArtDir();
    final file = File(p.join(dir.path, name));
    if (!await file.exists()) {
      // A name of its own: a scan and the background repair can both be
      // storing this cover.
      final temporary = File('${file.path}.${_artWrites++}.tmp');
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(file.path);
    }
    return file.path;
  }

  // -------------------------------------------------------------------------
  // Rows from older importers
  // -------------------------------------------------------------------------

  /// Corrects what importers before schema 7 got wrong in [tracks]: album
  /// artists stored as artists, and covers shared between unrelated albums.
  ///
  /// Deliberately not a re-import. Edits to files that cannot be written —
  /// untagged MP3s, or a declined permission — live only in the library, and
  /// re-reading those files would wipe them. A value is replaced only when it
  /// is exactly what the old importer would have stored.
  ///
  /// Rows whose file cannot be read right now are left for another time.
  Future<void> repairLegacyTracks(List<Track> tracks) async {
    final repairs = <TrackRepair>[];
    for (final track in tracks) {
      try {
        final repair = await _planRepair(track);
        if (repair != null) repairs.add(repair);
      } on FileSystemException {
        // Missing, or no permission yet.
      }
    }
    if (repairs.isNotEmpty) await db.applyTrackRepairs(repairs);
  }

  Future<TrackRepair?> _planRepair(Track track) async {
    if (track.fileModifiedMs >= 0) return null;
    final importedMs = -track.fileModifiedMs;
    final file = File(track.filePath);
    final stat = await file.stat();
    if (stat.type == FileSystemEntityType.notFound) return null;
    // Throws without permission, which parsing would mistake for "no tags".
    await (await file.open()).close();

    final settled = TrackRepair(trackId: track.id, fileModifiedMs: importedMs);
    // Changed since it was imported: the next scan reads it from scratch.
    if (stat.size != track.fileSize ||
        stat.modified.millisecondsSinceEpoch != importedMs) {
      return settled;
    }

    final meta = await _parse(track.filePath);
    if (!meta.readable) return settled;

    var artist = const Value<String>.absent();
    var albumArtist = const Value<String?>.absent();
    final extension = p.extension(track.filePath).toLowerCase();
    if (extension == '.mp3' || extension == '.wav') {
      final imported = _text(meta.legacyArtist) ?? kUnknownArtist;
      final actual = meta.artist ?? kUnknownArtist;
      if (track.artist == imported && actual != imported) {
        artist = Value(actual);
      }
      if (track.albumArtist == null && meta.albumArtist != null) {
        albumArtist = Value(meta.albumArtist);
      }
    }

    var artPath = const Value<String?>.absent();
    final cached = track.albumArtPath;
    if (cached != null &&
        meta.artBytes != null &&
        p.equals(p.dirname(cached), (await _albumArtDir()).path) &&
        !p.basename(cached).startsWith(_artPrefix)) {
      artPath = Value(await _storeArt(meta.artBytes!, meta.artName!));
    }

    return TrackRepair(
      trackId: track.id,
      fileModifiedMs: importedMs,
      artist: artist,
      albumArtist: albumArtist,
      albumArtPath: artPath,
    );
  }
}
