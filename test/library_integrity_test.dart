import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:electrowave_mobile/core/database/database.dart';
import 'package:electrowave_mobile/features/library/services/library_scanner.dart';
import 'package:electrowave_mobile/features/library/services/tag_writer.dart';
import 'package:electrowave_mobile/features/player/services/mpv_orphan.dart';
import 'package:electrowave_mobile/features/player/views/sleep_timer_sheet.dart';
import 'package:electrowave_mobile/features/settings/services/backup_service.dart';
import 'package:electrowave_mobile/shared/utils/format.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' hide Row;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late AppDatabase db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('electrowave_integrity_');
    db = AppDatabase.forTesting(NativeDatabase.memory());
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  String at(String name) => p.join(dir.path, name);
  Future<File> write(String name, List<int> bytes) async {
    final file = File(at(name));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(bytes);
  }

  TracksCompanion entry(
    String path, {
    String title = 'Anthem',
    String artist = 'Band',
    String album = 'Album',
    int durationMs = 30000,
  }) => TracksCompanion.insert(
    filePath: path,
    title: title,
    artist: artist,
    album: album,
    durationMs: durationMs,
  );

  group('opening the library', () {
    /// A library on disk with one track, one play of it and one playlist slot.
    Future<String> library() async {
      final path = at('library.db');
      final file = AppDatabase.forTesting(NativeDatabase(File(path)));
      final id = await file.into(file.tracks).insert(entry('/music/a.mp3'));
      await file.recordPlay(id);
      await file.addTrackToPlaylist(await file.createPlaylist('List'), id);
      await file.close();
      return path;
    }

    test('leftover references are repaired, everything else is kept', () async {
      final path = await library();
      final raw = sqlite3.open(path);
      raw.execute('INSERT INTO playback_history(track_id) VALUES(999)');
      raw.execute('INSERT INTO listening_sessions(track_id) VALUES(999)');
      raw.execute(
        'INSERT INTO playlist_tracks(playlist_id,track_id,position) '
        'VALUES(1,999,1),(999,1,0)',
      );
      raw.close();
      expect(
        () => BackupService.validateDatabase(path),
        throwsFormatException,
        reason: 'imports stay strict',
      );

      BackupService.prepareLiveDatabase(path);

      BackupService.validateDatabase(path);
      final check = sqlite3.open(path);
      int count(String table) =>
          check.select('SELECT COUNT(*) FROM $table').first.values.first as int;
      expect(count('tracks'), 1);
      expect(count('playback_history'), 1);
      expect(count('listening_sessions'), 0);
      expect(count('playlist_tracks'), 1);
      check.close();
    });

    test('a write cut short by a kill is rolled back', () async {
      final path = await library();
      // Spill a transaction to disk, then copy the files as they are: exactly
      // what is left when the process dies before it can commit.
      final raw = sqlite3.open(path);
      raw.execute('PRAGMA cache_size = 2');
      raw.execute('PRAGMA cache_spill = 1');
      raw.execute('BEGIN IMMEDIATE');
      for (var i = 0; i < 300; i++) {
        raw.execute('INSERT INTO playlists(name) VALUES(?)', ['x' * 400]);
      }
      final killed = at('killed.db');
      await File(path).copy(killed);
      await File('$path-journal').copy('$killed-journal');
      raw.execute('ROLLBACK');
      raw.close();

      expect(
        () => BackupService.validateDatabase(killed),
        throwsA(isA<SqliteException>()),
        reason: 'a read-only connection is not allowed to roll back',
      );

      BackupService.prepareLiveDatabase(killed);

      BackupService.validateDatabase(killed);
      final check = sqlite3.open(killed);
      expect(check.select('SELECT name FROM playlists').single['name'], 'List');
      check.close();
    });

    test('an interrupted first launch is not damage', () async {
      final empty = await write('empty.db', const []);
      BackupService.prepareLiveDatabase(empty.path);

      final partial = at('partial.db');
      sqlite3.open(partial)
        ..execute('CREATE TABLE tracks(id INTEGER)')
        ..close();
      BackupService.prepareLiveDatabase(partial);
    });

    test('real damage is still refused, and left as it was', () async {
      final bytes = List<int>.filled(4096, 7);
      final file = await write('damaged.db', bytes);
      expect(
        () => BackupService.prepareLiveDatabase(file.path),
        throwsA(isA<SqliteException>()),
      );
      expect(await file.readAsBytes(), bytes);
    });
  });

  group('rows that disappear', () {
    test('plays and sessions for a missing track are ignored', () async {
      final id = await db.into(db.tracks).insert(entry('/a.mp3'));
      await db.purgeTrack(id);

      await db.recordPlay(id);
      expect(await db.startListeningSession(id), isNull);

      expect(await db.select(db.playbackHistory).get(), isEmpty);
      expect(await db.select(db.listeningSessions).get(), isEmpty);
    });

    test('foreign keys are enforced', () async {
      await expectLater(
        db
            .into(db.playbackHistory)
            .insert(PlaybackHistoryCompanion.insert(trackId: 999)),
        throwsA(isA<SqliteException>()),
      );
    });

    test('merges and deletions are announced', () async {
      final changes = <(int, int?)>[];
      db.trackIdChanges.listen((c) => changes.add((c.from, c.to)));
      final kept = await db.into(db.tracks).insert(entry('/a.mp3'));
      final typo = await db
          .into(db.tracks)
          .insert(entry('/b.mp3', title: 'Anthme'));

      await db.updateTrackTags(kept, title: const Value('Anthme'));
      await db.purgeTrack(kept);
      await pumpEventQueue();

      expect(changes, [(typo, kept), (kept, null)]);
    });
  });

  group('which rows are one song', () {
    Future<int> scan(
      String name, {
      String album = 'Album',
      int durationMs = 30000,
      bool onDisk = true,
    }) async {
      if (onDisk) await write(name, const [1]);
      return db.upsertScannedTrack(
        entry(at(name), album: album, durationMs: durationMs),
      );
    }

    Future<int> songs() async => (await db.watchLibrary().first).length;

    test('studio and live versions both stay', () async {
      await scan('studio.mp3', album: 'Studio');
      await scan('live.mp3', album: 'Live', durationMs: 55000);
      expect(await songs(), 2);
    });

    test('so do different lengths on one album', () async {
      await scan('a.mp3');
      await scan('b.mp3', durationMs: 240000);
      expect(await songs(), 2);
    });

    test('and one recording on two albums, while both files exist', () async {
      await scan('a.mp3', album: 'Album');
      await scan('b.mp3', album: 'Best of');
      expect(await songs(), 2);
    });

    test('a renamed and retagged file keeps its row', () async {
      final id = await scan('gone.mp3', album: 'Old', onDisk: false);
      expect(await scan('new.mp3', album: 'New'), id);
      expect(await songs(), 1);
    });

    test('a missing file of another length is another song', () async {
      await scan('gone.mp3', onDisk: false);
      await scan('new.mp3', durationMs: 90000);
      expect(await songs(), 2);
    });
  });

  test('an album link finds tracks with an album artist', () async {
    final id = await db.into(db.tracks).insert(entry('/a.mp3'));
    await db.updateTrackTags(id, albumArtist: const Value('Label'));
    final track = (await db.trackById(id))!;

    expect(
      await db.watchAlbumTracks(albumKey(track.album, track.albumArtist)).first,
      hasLength(1),
    );
    expect(
      (await db.watchAlbums(search: 'label').first).single.key,
      albumKey(track.album, track.albumArtist),
    );
  });

  group('reading tags', () {
    test('the track artist and the album artist are kept apart', () async {
      final file = await write(
        'a.mp3',
        _mp3({'TIT2': 'Song', 'TPE1': 'Guest', 'TPE2': 'Label'}),
      );
      final tags = parseTags(file.path);
      expect(tags.artist, 'Guest');
      expect(tags.albumArtist, 'Label');
      expect(tags.legacyArtist, 'Label');
    });

    test('a blank album artist is none, not the artist', () async {
      final file = await write(
        'a.mp3',
        _mp3({'TIT2': 'Song', 'TPE1': 'Guest', 'TPE2': ''}),
      );
      final tags = parseTags(file.path);
      expect(tags.artist, 'Guest');
      expect(tags.albumArtist, isNull);
    });

    test('the album artist stands in for a missing track artist', () async {
      final file = await write('a.mp3', _mp3({'TPE2': 'Label'}));
      expect(parseTags(file.path).artist, 'Label');
    });

    test('the same goes for an ID3 tag inside a WAV', () async {
      final file = await write(
        'a.wav',
        _wav(id3: {'TIT2': 'Song', 'TPE1': 'Guest', 'TPE2': 'Label'}),
      );
      final tags = parseTags(file.path);
      expect(tags.artist, 'Guest');
      expect(tags.albumArtist, 'Label');
    });

    test('a WAV that never recorded its size is not walked forever', () async {
      final file = await write('a.wav', [
        ..._wav(dataSize: 0),
        ...List.filled(4 * 1024 * 1024, 0),
      ]);
      final watch = Stopwatch()..start();
      expect(readRiffId3(file), isNull);
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a missing year is missing, not 0', () async {
      final without = await write('a.mp3', _mp3({'TIT2': 'Song'}));
      final withYear = await write('b.mp3', _mp3({'TYER': '1999'}));
      expect(parseTags(without.path).year, isNull);
      expect(parseTags(withYear.path).year, 1999);
    });
  });

  group('what counts as audio', () {
    Future<bool> import(String name, List<int> bytes) async =>
        LibraryScanner(db).importFile((await write(name, bytes)).path);

    test('an untagged file does', () async {
      expect(await import('plain.mp3', _mp3(const {})), isTrue);
      expect((await db.watchLibrary().first).single.title, 'plain');
    });

    test('empty files and noise do not', () async {
      expect(await import('empty.mp3', const []), isFalse);
      for (var seed = 0; seed < 20; seed++) {
        final random = Random(seed);
        final noise = List.generate(5000, (_) => random.nextInt(256));
        expect(await import('noise$seed.mp3', noise), isFalse);
      }
      expect(await db.watchLibrary().first, isEmpty);
    });
  });

  group('covers', () {
    test('are named after their content', () {
      final red = Uint8List.fromList([1, 2, 3]);
      final blue = Uint8List.fromList([1, 2, 4]);
      expect(artFileName(red, 'image/png'), artFileName(red, 'image/png'));
      expect(
        artFileName(red, 'image/png'),
        isNot(artFileName(blue, 'image/png')),
      );
      expect(artFileName(red, 'image/png'), endsWith('.png'));
      expect(artFileName(red, 'image/jpeg'), endsWith('.jpg'));
    });

    test('of two albums in another alphabet do not mix', () async {
      final scanner = LibraryScanner(db);
      for (final (artist, album, cover) in [
        ('Кино', 'Ночь', [1, 1, 1]),
        ('Ария', 'Гром', [2, 2, 2]),
      ]) {
        final file = await write(
          '$album.mp3',
          _mp3({'TIT2': album, 'TPE1': artist, 'TALB': album}, cover: cover),
        );
        expect(await scanner.importFile(file.path), isTrue);
      }

      final tracks = await db.watchLibrary().first;
      expect(tracks, hasLength(2));
      for (final track in tracks) {
        final cover = await File(track.albumArtPath!).readAsBytes();
        expect(cover, track.album == 'Ночь' ? [1, 1, 1] : [2, 2, 2]);
      }
    });
  });

  group('editing tags', () {
    Future<Track> imported(Map<String, String> tags) async {
      final file = await write('a.mp3', _mp3(tags));
      expect(await LibraryScanner(db).importFile(file.path), isTrue);
      return (await db.watchLibrary().first).single;
    }

    TagEdit changes(
      Track t, {
      String? title,
      String? artist,
      String? albumArtist,
      String? genre,
      String? trackNumber,
      String? discNumber,
      String? year,
    }) => TagEdit.changes(
      t,
      title: title ?? t.title,
      artist: artist ?? t.artist,
      album: t.album,
      albumArtist: albumArtist ?? t.albumArtist ?? '',
      genre: genre ?? t.genre ?? '',
      trackNumber: trackNumber ?? '${t.trackNumber ?? ''}',
      discNumber: discNumber ?? '${t.discNumber ?? ''}',
      year: year ?? '${t.year ?? ''}',
    );

    Mp3Metadata frames(Track t) =>
        readAllMetadata(File(t.filePath)) as Mp3Metadata;

    test('a new title touches nothing else, in the file or a rescan', () async {
      final track = await imported({'TIT2': 'Old', 'TPE1': 'Tester'});
      final edit = changes(track, title: 'New');
      expect(edit.artist, isNull);
      expect(edit.albumArtist, isNull);
      expect(edit.genre, isNull);
      expect(edit.year, isNull);

      expect(await TagWriter(db).apply(track, edit), isNull);

      final written = frames(track);
      expect(written.songName, 'New');
      expect(written.leadPerformer, 'Tester');
      expect(written.bandOrOrchestra, isNull);
      expect(written.year, isNull);
      expect(written.genres, isEmpty);

      await LibraryScanner(db).importFile(track.filePath);
      final rescanned = (await db.trackById(track.id))!;
      expect(rescanned.title, 'New');
      expect(rescanned.artist, 'Tester');
    });

    test('the next scan sees the edited file as unchanged', () async {
      final track = await imported({'TIT2': 'Old', 'TPE1': 'Tester'});
      // Two writes from one snapshot, the way the editor saves a rating.
      await TagWriter(db).apply(track, changes(track, title: 'Longer title'));
      await TagWriter(db).apply(track, const TagEdit(rating: 4));

      final row = (await db.trackById(track.id))!;
      final stat = await File(track.filePath).stat();
      expect(row.fileSize, stat.size);
      expect(row.fileModifiedMs, stat.modified.millisecondsSinceEpoch);
      expect(row.rating, 4);
    });

    test('a change made outside the app is still picked up', () async {
      final track = await imported({'TIT2': 'Old', 'TPE1': 'Tester'});
      await File(
        track.filePath,
      ).writeAsBytes(_mp3({'TIT2': 'Changed elsewhere', 'TPE1': 'Tester'}));
      await TagWriter(db).apply(track, changes(track, genre: 'Rock'));

      final row = (await db.trackById(track.id))!;
      expect(row.fileSize, track.fileSize, reason: 'still out of step');
    });

    test('an album artist survives a rescan', () async {
      final track = await imported({'TIT2': 'Song', 'TPE1': 'Guest'});
      await TagWriter(db).apply(track, changes(track, albumArtist: 'Label'));

      await LibraryScanner(db).importFile(track.filePath);

      final row = (await db.trackById(track.id))!;
      expect(row.artist, 'Guest');
      expect(row.albumArtist, 'Label');
    });

    test('clearing a field removes its tag', () async {
      final track = await imported({
        'TIT2': 'Song',
        'TPE1': 'Guest',
        'TPE2': 'Label',
        'TCON': 'Rock',
        'TRCK': '3',
        'TPOS': '1',
        'TYER': '1999',
      });
      expect(track.year, 1999);

      final edit = changes(
        track,
        artist: ' ',
        albumArtist: '',
        genre: '',
        trackNumber: '',
        discNumber: '',
        year: '',
      );
      expect(await TagWriter(db).apply(track, edit), isNull);

      final written = frames(track);
      expect(written.leadPerformer, isNull);
      expect(written.bandOrOrchestra, isNull);
      expect(written.genres, isEmpty);
      expect(written.trackNumber, isNull);
      expect(written.partOfSet, isNull);
      expect(written.year, isNull);
      final row = (await db.trackById(track.id))!;
      expect(row.artist, kUnknownArtist);
      expect(row.albumArtist, isNull);
      expect(row.genre, isNull);
      expect(row.trackNumber, isNull);
      expect(row.discNumber, isNull);
      expect(row.year, isNull);
    });

    test('no changes is no edit, and bad numbers are refused', () async {
      final track = await imported({'TIT2': 'Song', 'TPE1': 'Guest'});
      expect(changes(track).isEmpty, isTrue);
      for (final year in ['abc', '0', '-5', '10000']) {
        expect(() => changes(track, year: year), throwsFormatException);
      }
    });
  });

  group('rows from older versions', () {
    /// A row the way schema 6 stored it: [artist] as given, and marked.
    Future<int> legacy(
      File file, {
      required String artist,
      String? art,
      String title = 'Song',
    }) async {
      final stat = await file.stat();
      return db
          .into(db.tracks)
          .insert(
            entry(file.path, artist: artist, title: title).copyWith(
              fileSize: Value(stat.size),
              fileModifiedMs: Value(-stat.modified.millisecondsSinceEpoch),
              albumArtPath: Value(art),
            ),
          );
    }

    Future<Track> repaired(int id) async {
      await LibraryScanner(
        db,
      ).repairLegacyTracks(await db.tracksNeedingRepair());
      return (await db.trackById(id))!;
    }

    const tags = {'TIT2': 'Song', 'TPE1': 'Guest', 'TPE2': 'Label'};

    test('upgrading from 6 marks them and clears year 0', () async {
      final path = at('v6.db');
      final old = AppDatabase.forTesting(NativeDatabase(File(path)));
      final id = await old
          .into(old.tracks)
          .insert(
            entry(
              '/a.mp3',
            ).copyWith(fileModifiedMs: const Value(1234), year: const Value(0)),
          );
      await old.close();
      sqlite3.open(path)
        ..execute('PRAGMA user_version = 6')
        ..close();

      final upgraded = AppDatabase.forTesting(NativeDatabase(File(path)));
      final track = (await upgraded.trackById(id))!;
      expect(track.fileModifiedMs, -1234);
      expect(track.year, isNull);
      expect(await upgraded.tracksNeedingRepair(), hasLength(1));
      await upgraded.close();
    });

    test('get their real artist and album artist, once', () async {
      final file = await write('a.mp3', _mp3(tags));
      final track = await repaired(await legacy(file, artist: 'Label'));

      expect(track.artist, 'Guest');
      expect(track.albumArtist, 'Label');
      expect(
        track.fileModifiedMs,
        (await file.stat()).modified.millisecondsSinceEpoch,
      );
      expect(await db.tracksNeedingRepair(), isEmpty);
    });

    test('lost to a blank album artist get theirs back', () async {
      final file = await write('a.mp3', _mp3({...tags, 'TPE2': ''}));
      final track = await repaired(await legacy(file, artist: kUnknownArtist));
      expect(track.artist, 'Guest');
    });

    test('keep anything the user changed', () async {
      final tagged = await write('a.mp3', _mp3(tags));
      final edited = await legacy(tagged, artist: 'My name for them');
      // Untagged MP3s cannot be written, so this edit exists nowhere else.
      final untagged = await write('b.mp3', _mp3(const {}));
      final libraryOnly = await legacy(
        untagged,
        artist: 'Only in the library',
        title: 'Typed by hand',
      );

      expect((await repaired(edited)).artist, 'My name for them');
      final kept = (await db.trackById(libraryOnly))!;
      expect(kept.artist, 'Only in the library');
      expect(kept.title, 'Typed by hand');
      expect(await db.tracksNeedingRepair(), isEmpty);
    });

    test('get their own cover, but keep one from their folder', () async {
      final shared = await write('albumart/_________.png', [9, 9, 9]);
      final folder = await write('music/cover.jpg', [8, 8, 8]);
      final a = await write('a.mp3', _mp3(tags, cover: [1, 2, 3]));
      final b = await write('b.mp3', _mp3(tags, cover: [4, 5, 6]));
      final own = await legacy(a, artist: 'A', art: shared.path);
      final beside = await legacy(b, artist: 'B', art: folder.path);

      final fixed = await repaired(own);
      expect(await File(fixed.albumArtPath!).readAsBytes(), [1, 2, 3]);
      expect((await db.trackById(beside))!.albumArtPath, folder.path);
    });

    test('wait while their file is missing', () async {
      final file = await write('a.mp3', _mp3(tags));
      final id = await legacy(file, artist: 'Label');
      await file.rename(at('elsewhere.mp3'));

      expect((await repaired(id)).artist, 'Label');
      expect(await db.tracksNeedingRepair(), hasLength(1));
    });
  });

  test('a saved mpv address only counts in the process that wrote it', () {
    expect(MpvOrphan.addressFrom('42:130489176422144', 42), 130489176422144);
    expect(MpvOrphan.addressFrom('41:130489176422144', 42), isNull);
    for (final broken in ['', '42', '42:', '42:0', 'x:1', '42:1:2']) {
      expect(MpvOrphan.addressFrom(broken, 42), isNull);
    }
  });

  test('sleep timer minutes', () {
    expect(parseSleepMinutes(' 20 '), 20);
    expect(parseSleepMinutes('1440'), 1440);
    for (final bad in ['', 'abc', '0', '-5', '1.5', '1441']) {
      expect(parseSleepMinutes(bad), isNull);
    }
  });

  test('progress never reads 100% early', () {
    expect(formatPercent(0), '0%');
    expect(formatPercent(0.999), '99%');
    expect(formatPercent(1.2), '100%');
  });
}

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

/// A few seconds of silent MPEG-1 Layer III, after an ID3v2.3 tag when
/// there is anything to put in one.
Uint8List _mp3(Map<String, String> tags, {List<int>? cover}) {
  final frame = [0xff, 0xfb, 0x90, 0x00, ...List<int>.filled(413, 0)];
  return Uint8List.fromList([
    if (tags.isNotEmpty || cover != null) ..._id3(tags, cover: cover),
    for (var i = 0; i < 100; i++) ...frame,
  ]);
}

List<int> _id3(Map<String, String> tags, {List<int>? cover}) {
  List<int> frame(String id, List<int> data) => [
    ...ascii.encode(id),
    ...(ByteData(4)..setUint32(0, data.length)).buffer.asUint8List(),
    0,
    0,
    ...data,
  ];
  List<int> utf16(String text) => [
    1,
    0xff,
    0xfe,
    for (final unit in text.codeUnits) ...[unit & 255, unit >> 8],
  ];
  final body = [
    for (final tag in tags.entries)
      ...frame(tag.key, tag.value.isEmpty ? [0] : utf16(tag.value)),
    if (cover != null)
      ...frame('APIC', [0, ...ascii.encode('image/png'), 0, 3, 0, ...cover]),
  ];
  return [
    ...ascii.encode('ID3'),
    3,
    0,
    0,
    (body.length >> 21) & 127,
    (body.length >> 14) & 127,
    (body.length >> 7) & 127,
    body.length & 127,
    ...body,
  ];
}

/// A short 16-bit mono WAV, with an `id3 ` chunk after the audio if asked.
List<int> _wav({Map<String, String>? id3, int? dataSize}) {
  List<int> u32(int v) =>
      (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List();
  List<int> u16(int v) =>
      (ByteData(2)..setUint16(0, v, Endian.little)).buffer.asUint8List();
  final tag = id3 == null ? null : _id3(id3);
  final body = [
    ...ascii.encode('WAVEfmt '),
    ...u32(16),
    ...u16(1),
    ...u16(1),
    ...u32(8000),
    ...u32(16000),
    ...u16(2),
    ...u16(16),
    ...ascii.encode('data'),
    ...u32(dataSize ?? 1600),
    if (dataSize == null) ...List.filled(1600, 0),
    if (tag != null) ...[
      ...ascii.encode('id3 '),
      ...u32(tag.length),
      ...tag,
      if (tag.length.isOdd) 0,
    ],
  ];
  return [...ascii.encode('RIFF'), ...u32(body.length), ...body];
}
