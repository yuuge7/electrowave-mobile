import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:drift/drift.dart' show Value;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/database/database.dart';
import '../../../core/services/local_log.dart';
import 'media_write_access.dart';
import 'riff_tag_writer.dart';
import 'rating_tags.dart';
import 'flac_tag_writer.dart';

/// Edited tag values.
///
/// Null leaves a tag alone. An empty string, or 0 for a number, removes it:
/// the frame is dropped from the file rather than written blank, because a
/// blank frame is not the same as none — readers take an empty album artist
/// to be the artist.
class TagEdit {
  const TagEdit({
    this.title,
    this.rating,
    this.albumArtist,
    this.artist,
    this.album,
    this.genre,
    this.trackNumber,
    this.discNumber,
    this.year,
  });

  /// Only what differs between [track] and the text in an edit form, so saving
  /// one change does not rewrite every other tag in the file.
  ///
  /// Throws [FormatException], with a message fit to show, when a number
  /// field holds something else.
  factory TagEdit.changes(
    Track track, {
    required String title,
    required String artist,
    required String album,
    required String albumArtist,
    required String genre,
    required String trackNumber,
    required String discNumber,
    required String year,
  }) {
    String? text(String edited, String? before) {
      final value = edited.trim();
      return value == (before ?? '') ? null : value;
    }

    int? number(String edited, int? before, String label, int max) {
      final value = edited.trim();
      if (value == (before?.toString() ?? '')) return null;
      if (value.isEmpty) return 0;
      final parsed = int.tryParse(value);
      if (parsed == null || parsed < 1 || parsed > max) {
        throw FormatException('$label must be a number from 1 to $max');
      }
      return parsed;
    }

    return TagEdit(
      title: text(title, track.title),
      artist: text(artist, track.artist),
      album: text(album, track.album),
      albumArtist: text(albumArtist, track.albumArtist),
      genre: text(genre, track.genre),
      trackNumber: number(trackNumber, track.trackNumber, 'Track', 9999),
      discNumber: number(discNumber, track.discNumber, 'Disc', 999),
      year: number(year, track.year, 'Year', 9999),
    );
  }

  final int? rating;
  final String? albumArtist;
  final String? title;
  final String? artist;
  final String? album;
  final String? genre;
  final int? trackNumber;
  final int? discNumber;
  final int? year;

  bool get isEmpty => rating == null && !changesTags;

  /// Anything other than the rating, which has its own writers.
  bool get changesTags =>
      title != null ||
      artist != null ||
      album != null ||
      albumArtist != null ||
      genre != null ||
      trackNumber != null ||
      discNumber != null ||
      year != null;
}

String? _textOrNone(String value) => value.isEmpty ? null : value;
int? _numberOrNone(int value) => value > 0 ? value : null;
String _numberText(int value) => value > 0 ? '$value' : '';

enum TagFileResult {
  /// The file now carries the edited tags.
  written,

  /// The edit matched what the file already had; nothing to write back.
  unchanged,

  /// No tag writer for this container — the file was not touched.
  unsupported,
}

/// Applies [edit] to the file at [path] in place.
///
/// Only ever pointed at a private copy (see [TagWriter]). Synchronous and
/// whole-file, so it runs in a worker isolate.
TagFileResult applyTagEditToFile(String path, TagEdit edit) {
  final file = File(path);
  final original = file.readAsBytesSync();
  if (edit.rating != null && (edit.rating! < 0 || edit.rating! > 5)) {
    throw RangeError.range(edit.rating!, 0, 5);
  }

  if (isRiffWave(original)) {
    final updated = rewriteRiffTags(
      original,
      RiffTagEdit(
        info: {
          ..._riffInfo(edit),
          if (edit.rating != null) 'IRAT': '${edit.rating}',
        },
        rewriteId3: (tag) => _rewriteId3Tag(tag, path, edit),
      ),
    );
    if (_sameBytes(original, updated)) return TagFileResult.unchanged;
    file.writeAsBytesSync(updated, flush: true);
    return TagFileResult.written;
  }

  if (String.fromCharCodes(original.take(4)) == 'fLaC') {
    final updated = rewriteFlacComments(original, {
      if (edit.title != null) 'TITLE': edit.title,
      if (edit.artist != null) 'ARTIST': edit.artist,
      if (edit.album != null) 'ALBUM': edit.album,
      if (edit.albumArtist != null) ...{
        'ALBUMARTIST': edit.albumArtist,
        'ALBUM_ARTIST': null,
      },
      if (edit.genre != null) 'GENRE': edit.genre,
      if (edit.trackNumber != null)
        'TRACKNUMBER': _numberText(edit.trackNumber!),
      if (edit.discNumber != null) 'DISCNUMBER': _numberText(edit.discNumber!),
      if (edit.year != null) 'DATE': _numberText(edit.year!),
      if (edit.rating != null) 'RATING': '${edit.rating! * 20}',
    });
    if (_sameBytes(original, updated)) return TagFileResult.unchanged;
    file.writeAsBytesSync(updated, flush: true);
    return TagFileResult.written;
  }
  if (edit.rating != null && p.extension(path).toLowerCase() == '.mp3') {
    file.writeAsBytesSync(writeMp3Rating(original, edit.rating!), flush: true);
    if (edit.changesTags) {
      final before = _durationOf(file);
      _updateTags(file, edit);
      file.writeAsBytesSync(
        writeMp3Rating(file.readAsBytesSync(), edit.rating!),
        flush: true,
      );
      final after = _durationOf(file);
      if (before != null &&
          (after == null ||
              (before - after).abs() > const Duration(seconds: 1))) {
        throw StateError('Tag writer changed the audio duration');
      }
    }
    return TagFileResult.written;
  }
  if (edit.rating != null && String.fromCharCodes(original.take(4)) != 'fLaC') {
    return TagFileResult.unsupported;
  }
  if (!_hasTagWriter(original)) return TagFileResult.unsupported;

  final before = _durationOf(file);
  _updateTags(file, edit);

  // A tag edit must never change the audio. A file the reader can no longer
  // parse, or whose length moved, means the writer damaged it — and the
  // caller then keeps the original.
  final after = readMetadata(file, getImage: false).duration;
  if (before != null &&
      after != null &&
      (before - after).abs() > const Duration(seconds: 1)) {
    throw StateError('Tag writer changed the audio duration');
  }

  return _sameBytes(original, file.readAsBytesSync())
      ? TagFileResult.unchanged
      : TagFileResult.written;
}

void _updateTags(File file, TagEdit edit) {
  updateMetadata(file, (metadata) {
    if (edit.rating != null && metadata is VorbisMetadata) {
      metadata.unknowns['RATING'] = '${edit.rating! * 20}';
    }
    if (edit.albumArtist case final value?) {
      final albumArtist = _textOrNone(value);
      if (metadata is Mp3Metadata) metadata.bandOrOrchestra = albumArtist;
      if (metadata is VorbisMetadata) metadata.albumArtist = [?albumArtist];
      if (metadata is ApeMetadata) metadata.albumArtist = albumArtist;
    }
    if (edit.title != null) metadata.setTitle(_textOrNone(edit.title!));
    if (edit.artist != null) metadata.setArtist(_textOrNone(edit.artist!));
    if (edit.album != null) metadata.setAlbum(_textOrNone(edit.album!));
    if (edit.genre != null) {
      metadata.setGenres([?_textOrNone(edit.genre!)]);
      // Written in place of the genre list when that is empty.
      if (metadata is Mp3Metadata) metadata.contentType = null;
    }
    if (edit.trackNumber != null) {
      metadata.setTrackNumber(_numberOrNone(edit.trackNumber!));
    }
    if (edit.discNumber case final value?) {
      final disc = _numberOrNone(value);
      metadata.setCD(disc, null);
      // setCD ignores null here, so it cannot clear the frame.
      if (metadata is Mp3Metadata && disc == null) metadata.partOfSet = null;
    }
    if (edit.year case final value?) {
      final year = _numberOrNone(value);
      metadata.setYear(year == null ? null : DateTime(year));
    }
  });
}

/// RIFF INFO has no disc number field.
Map<String, String> _riffInfo(TagEdit edit) => {
  if (edit.title != null) 'INAM': edit.title!,
  if (edit.artist != null) 'IART': edit.artist!,
  if (edit.album != null) 'IPRD': edit.album!,
  if (edit.genre != null) 'IGNR': edit.genre!,
  if (edit.trackNumber != null) 'ITRK': _numberText(edit.trackNumber!),
  if (edit.year != null) 'ICRD': _numberText(edit.year!),
};

/// A WAV's embedded ID3v2 tag, edited with the regular ID3 writer by giving
/// it a file of its own.
Uint8List _rewriteId3Tag(Uint8List tag, String path, TagEdit edit) {
  final scratch = File('$path.id3');
  try {
    scratch.writeAsBytesSync(tag);
    _updateTags(scratch, edit);
    return scratch.readAsBytesSync();
  } finally {
    if (scratch.existsSync()) scratch.deleteSync();
  }
}

/// Mirrors the container detection in audio_metadata_reader's writer, which
/// silently leaves anything else (Ogg, Opus, untagged MP3, ...) as it is.
bool _hasTagWriter(Uint8List bytes) {
  String at(int offset, int length) =>
      offset >= 0 && offset + length <= bytes.length
      ? String.fromCharCodes(bytes, offset, offset + length)
      : '';
  final end = bytes.length;
  return at(0, 3) == 'ID3' ||
      at(4, 4) == 'ftyp' ||
      at(0, 4) == 'fLaC' ||
      at(end - 128, 3) == 'TAG' ||
      at(end - 32, 8) == 'APETAGEX' ||
      at(end - 160, 8) == 'APETAGEX';
}

Duration? _durationOf(File file) {
  try {
    return readMetadata(file, getImage: false).duration;
  } catch (_) {
    return null;
  }
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Applies tag edits to the audio file and the library row.
///
/// The library is always updated, even when the file write fails (read-only
/// storage, an unsupported container, a format the writer can't round-trip) —
/// otherwise a failed write would leave the user with no way to fix bad tags.
///
/// The file itself is never edited in place: the tags go into a private copy,
/// which replaces the original only once it is complete and checks out. The
/// original is kept beside it meanwhile and put back if replacing it fails
/// halfway, and a file whose tags can't be written never triggers a
/// permission prompt.
class TagWriter {
  TagWriter(this.db, {MediaWriteAccess? access})
    : _access = access ?? MediaWriteAccess();

  final AppDatabase db;
  final MediaWriteAccess _access;

  /// Returns null on full success, or a message describing why the file itself
  /// could not be updated while the library was.
  Future<String?> apply(Track track, TagEdit edit) async {
    final path = track.filePath;
    // [track] may be a snapshot from before an earlier write.
    final row = await db.trackById(track.id) ?? track;
    final before = await _statOf(path);
    final wasInStep =
        before != null &&
        before.size == row.fileSize &&
        before.modified.millisecondsSinceEpoch == row.fileModifiedMs.abs();

    final fileError = await _writeFile(path, edit);

    if (edit.rating != null) await db.setRating(track.id, edit.rating!);
    if (edit.changesTags) {
      Value<T> changed<F, T>(F? field, T Function(F) convert) =>
          field == null ? Value<T>.absent() : Value(convert(field));
      await db.updateTrackTags(
        track.id,
        albumArtist: changed(edit.albumArtist, (v) => _textOrNone(v.trim())),
        title: changed(edit.title, (v) => v),
        artist: changed(edit.artist, (v) => v.isEmpty ? kUnknownArtist : v),
        album: changed(edit.album, (v) => v.isEmpty ? kUnknownAlbum : v),
        genre: changed(edit.genre, _textOrNone),
        trackNumber: changed(edit.trackNumber, _numberOrNone),
        discNumber: changed(edit.discNumber, _numberOrNone),
        year: changed(edit.year, _numberOrNone),
      );
    }

    // Without this the next scan takes our own write for an outside change and
    // re-imports the file, dropping whatever its format could not store. Left
    // alone when the file had already moved on before the edit: that change
    // still has to be imported.
    final after = fileError == null && wasInStep ? await _statOf(path) : null;
    if (after != null) {
      final modified = after.modified.millisecondsSinceEpoch;
      await db.updateTrackFingerprint(
        track.id,
        path,
        fileSize: after.size,
        // Still waiting to be checked? Then it still is.
        fileModifiedMs: row.fileModifiedMs < 0 ? -modified : modified,
      );
    }

    return fileError;
  }

  static Future<FileStat?> _statOf(String path) async {
    final stat = await File(path).stat();
    return stat.type == FileSystemEntityType.notFound ? null : stat;
  }

  Future<String?> _writeFile(String path, TagEdit edit) async {
    File? copy;
    try {
      final dir = await getTemporaryDirectory();
      copy = File(
        p.join(
          dir.path,
          'tag-edit-${DateTime.now().microsecondsSinceEpoch}'
          '${p.extension(path)}',
        ),
      );
      await File(path).copy(copy.path);

      final copyPath = copy.path;
      final result = await Isolate.run(
        () => applyTagEditToFile(copyPath, edit),
      );
      return switch (result) {
        TagFileResult.unsupported => _unsupported,
        TagFileResult.unchanged => null,
        TagFileResult.written => await _replaceOrRestore(path, copyPath),
      };
    } catch (e) {
      return _failed(e);
    } finally {
      if (copy != null) await _discard(copy);
    }
  }

  /// Puts the edited copy in place of [path]. A full disk or a card pulled
  /// out can end that halfway, with the song already gone from the file, so
  /// the original waits in [editedPath]'s folder until it is over.
  Future<String?> _replaceOrRestore(String path, String editedPath) async {
    final original = File('$editedPath.original');
    var keep = false;
    try {
      await File(path).copy(original.path);
      return await _replace(path, (write) async {
        try {
          await write(editedPath);
        } on PathAccessException {
          // Refused before anything was written.
          rethrow;
        } catch (_) {
          keep = true;
          await write(original.path);
          keep = false;
          rethrow;
        }
      });
    } catch (e, s) {
      if (keep) {
        LocalLog.record('$path is damaged; its original is ${original.path}');
        LocalLog.record(e, s);
        return 'Library updated, but writing the file failed and it could not '
            'be put back';
      }
      rethrow;
    } finally {
      if (!keep) await _discard(original);
    }
  }

  /// Only a leftover in the cache: failing to delete it says nothing about
  /// how the edit went, and must not be reported in its place.
  static Future<void> _discard(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (e, s) {
      LocalLog.record(e, s);
    }
  }

  Future<String?> _replace(
    String path,
    Future<void> Function(Future<void> Function(String source) write) guarded,
  ) async {
    try {
      // Works for files the app may write directly: ones it created, and
      // anything on storage without scoped-storage rules.
      await guarded((source) => _overwrite(path, source));
      return null;
    } on PathAccessException catch (e) {
      // Shared storage owned by someone else (Android 10+ scoped storage, or
      // no WRITE_EXTERNAL_STORAGE on older versions): ask the user.
      if (!Platform.isAndroid) return _failed(e);
    }

    switch (await _access.request(path)) {
      case DeniedWriteGrant():
        return _denied;
      case LegacyWriteGrant():
        if (!(await Permission.storage.request()).isGranted) return _denied;
        await guarded((source) => _overwrite(path, source));
        return null;
      case UriWriteGrant(:final uri):
        // The grant covers the content URI, not the path.
        await guarded((source) => _access.write(uri, source));
        return null;
    }
  }

  /// Opening for write fails before truncating, so a refused write leaves
  /// the original intact.
  static Future<void> _overwrite(String path, String source) =>
      File(source).openRead().pipe(File(path).openWrite());

  static const _denied =
      'Library updated, but the file was left unchanged: write access was '
      'denied';

  static const _unsupported =
      'Library updated, but the file was left unchanged: tags can’t be '
      'written to this file type';

  static String _failed(Object e) =>
      'Library updated, but the file tags could not be written '
      '(${e.runtimeType})';
}
