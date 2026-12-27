import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:electrowave_mobile/core/database/database.dart';
import 'package:electrowave_mobile/features/library/services/tag_writer.dart';
import 'package:electrowave_mobile/features/library/views/library_tools_screen.dart';
import 'package:electrowave_mobile/features/player/services/audio_handler.dart';
import 'package:electrowave_mobile/features/playlists/models/smart_playlist.dart';
import 'package:electrowave_mobile/features/playlists/services/smart_playlist_query.dart';
import 'package:electrowave_mobile/features/settings/services/settings_persistence.dart';
import 'package:electrowave_mobile/features/stats/views/listening_extras_screen.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late AppDatabase db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('electrowave_bugs_');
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
  Future<Track> add(TracksCompanion row) async =>
      (await db.trackById(await db.into(db.tracks).insert(row)))!;

  group('search', () {
    test('finds a word typed with a decomposed accent', () async {
      await add(entry('/a.mp3', title: 'Café del Mar'));

      final found = await db.watchLibrary(search: 'cafe\u0301').first;

      expect(found, hasLength(1));
    });

    test('ignores an underscore standing alone', () async {
      await add(entry('/a.mp3', title: 'Anthem'));

      expect(await db.watchLibrary(search: 'anthem _').first, hasLength(1));
    });

    test('an album found by a guest keeps its full track count', () async {
      await add(entry('/1.mp3', title: 'One'));
      await add(entry('/2.mp3', title: 'Two', artist: 'Guest'));

      final albums = await db.watchAlbums(search: 'guest').first;

      expect(albums.single.trackCount, 2);
    });
  });

  test('a removed track whose file moved is back when scanned', () async {
    final track = await add(entry(p.join(dir.path, 'old', 'a.mp3')));
    await db.softDeleteTrack(track.id);

    final id = await db.upsertScannedTrack(
      entry(p.join(dir.path, 'new', 'a.mp3')),
    );

    expect(id, track.id);
    expect((await db.trackById(id))!.isDeleted, isFalse);
  });

  group('writing tags', () {
    test('puts the original back when replacing it fails halfway', () async {
      final path = p.join(dir.path, 'song.wav');
      final before = _wav();
      await File(path).writeAsBytes(before);
      final track = await add(entry(path));
      final failing = _FailingFile(File(path));

      final error = await IOOverrides.runZoned(
        () => TagWriter(db).apply(track, const TagEdit(title: 'New')),
        createFile: (name) =>
            name == path ? failing : Zone.root.run(() => File(name)),
      );

      expect(error, contains('could not be written'));
      expect(failing.writes, 2);
      expect(await File(path).readAsBytes(), before);
      expect(dir.listSync().map((f) => p.basename(f.path)), [
        'song.wav',
      ], reason: 'no copies left behind');
    });
  });

  group('the copy a track needs', () {
    late Track mp3, wav;
    setUp(() async {
      mp3 = await add(entry('/a.mp3'));
      wav = await add(entry('/a.wav'));
    });

    test('is none for plain playback', () {
      const settings = AppSettings();
      expect(ElectrowaveAudioHandler.copyNeeded(mp3, settings), isNull);
      expect(ElectrowaveAudioHandler.copyNeeded(wav, settings), isNull);
    });

    test('is trimmed for skip silence', () {
      expect(
        ElectrowaveAudioHandler.copyNeeded(
          mp3,
          const AppSettings(skipSilence: true),
        ),
        (mix: false, trim: true),
      );
    });

    test('is mixed for crossfeed, unless mono undoes it', () {
      expect(
        ElectrowaveAudioHandler.copyNeeded(
          mp3,
          const AppSettings(crossfeed: true, skipSilence: true),
        ),
        (mix: true, trim: true),
      );
      expect(
        ElectrowaveAudioHandler.copyNeeded(
          mp3,
          const AppSettings(crossfeed: true, mono: true),
        ),
        isNull,
      );
    });

    test('is a plain one for the equalizer on WAV only', () {
      const settings = AppSettings(eqEnabled: true);
      expect(ElectrowaveAudioHandler.copyNeeded(mp3, settings), isNull);
      expect(ElectrowaveAudioHandler.copyNeeded(wav, settings), (
        mix: false,
        trim: false,
      ));
    });
  });

  test('duplicates match across a two-second boundary', () async {
    final all = [
      await add(entry('/1.mp3', durationMs: 239900)),
      await add(entry('/2.mp3', title: 'ANTHEM', durationMs: 240100)),
      await add(entry('/3.mp3', durationMs: 300000)),
      await add(entry('/4.mp3', artist: 'Other', durationMs: 240000)),
    ];

    final groups = groupByTags(all);

    expect(groups.single.map((t) => t.id), [all[0].id, all[1].id]);
  });

  group('a smart rule asking for a length', () {
    Future<List<int>> matching(String value, SmartField field) async => [
      for (final track in await watchSmartPlaylistTracks(
        db,
        SmartPlaylistDefinition(
          rules: [
            SmartRule(
              field: field,
              operator: SmartOperator.equals,
              value: value,
            ),
          ],
        ),
      ).first)
        track.id,
    ];

    test('matches the whole minute', () async {
      await add(entry('/1.mp3', title: 'a', durationMs: 239999));
      final low = await add(entry('/2.mp3', title: 'b', durationMs: 240000));
      final high = await add(entry('/3.mp3', title: 'c', durationMs: 299999));
      await add(entry('/4.mp3', title: 'd', durationMs: 300000));

      expect(
        await matching('4', SmartField.durationMinutes),
        unorderedEquals([low.id, high.id]),
      );
    });

    test('matches the second for a fraction', () async {
      final half = await add(entry('/1.mp3', title: 'a', durationMs: 210400));
      await add(entry('/2.mp3', title: 'b', durationMs: 211000));

      expect(await matching('3.5', SmartField.durationMinutes), [half.id]);
    });

    test('matches time listened too', () async {
      final track = await add(entry('/1.mp3'));
      final session = await db.startListeningSession(track.id);
      await db.saveListenedMs(session!, 125000);

      expect(await matching('2', SmartField.listenedMinutes), [track.id]);
      expect(await matching('3', SmartField.listenedMinutes), isEmpty);
    });
  });

  group('listening by hour', () {
    test('splits a session at every full hour', () {
      final hours = List<int>.filled(24, 0);

      addToHours(
        hours,
        DateTime(2026, 6, 1, 22, 59, 30, 500),
        const Duration(hours: 1, minutes: 1).inMilliseconds,
      );

      expect(hours[22], 29500);
      expect(hours[23], Duration.millisecondsPerHour);
      expect(hours[0], 30500);
    });

    test('ends and loses nothing on any day of the year', () {
      // Whatever zone this runs in, its clock changes are among these.
      for (var day = 1; day <= 366; day++) {
        final hours = List<int>.filled(24, 0);
        final listened = const Duration(hours: 26).inMilliseconds;
        addToHours(hours, DateTime(2026, 1, day, 0, 20), listened);
        expect(hours.reduce((a, b) => a + b), listened);
      }
    });
  });
}

/// A file whose first write dies halfway, on a disk that filled up.
class _FailingFile extends Fake implements File {
  _FailingFile(this._file);

  final File _file;
  int writes = 0;

  @override
  Future<File> copy(String newPath) => _file.copy(newPath);

  @override
  Future<FileStat> stat() => _file.stat();

  @override
  IOSink openWrite({FileMode mode = FileMode.write, Encoding? encoding}) =>
      ++writes == 1 ? _FailingSink(_file) : _file.openWrite();
}

class _FailingSink extends Fake implements IOSink {
  _FailingSink(this._file);

  final File _file;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await stream.drain<void>();
    await _file.writeAsBytes(const [1, 2, 3]);
    throw const FileSystemException('No space left on device');
  }
}

/// One second of silence at 8 kHz, 8-bit mono.
List<int> _wav() {
  const samples = 8000;
  final header = ByteData(44)
    ..setUint32(0, 0x52494646) // RIFF
    ..setUint32(4, 36 + samples, Endian.little)
    ..setUint32(8, 0x57415645) // WAVE
    ..setUint32(12, 0x666d7420) // fmt
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, 8000, Endian.little)
    ..setUint32(28, 8000, Endian.little)
    ..setUint16(32, 1, Endian.little)
    ..setUint16(34, 8, Endian.little)
    ..setUint32(36, 0x64617461) // data
    ..setUint32(40, samples, Endian.little);
  return [...header.buffer.asUint8List(), ...List.filled(samples, 128)];
}
