import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:electrowave_mobile/core/database/database.dart';
import 'package:electrowave_mobile/core/database/database_provider.dart';
import 'package:electrowave_mobile/features/library/services/opened_file.dart';
import 'package:electrowave_mobile/features/player/providers/player_providers.dart';
import 'package:electrowave_mobile/features/player/providers/sleep_timer_provider.dart';
import 'package:electrowave_mobile/features/player/services/audio_handler.dart';
import 'package:electrowave_mobile/features/settings/providers/settings_providers.dart';
import 'package:electrowave_mobile/features/settings/services/settings_persistence.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' hide Track;

/// The real controller and database, with only mpv replaced.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _Database db;
  late _Handler handler;
  late ProviderContainer container;
  var closed = 0;

  ProviderContainer launch() {
    handler = _Handler();
    final launched = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        audioHandlerProvider.overrideWithValue(handler),
        settingsControllerProvider.overrideWith(_Settings.new),
        closeAppProvider.overrideWithValue(() async => closed++),
      ],
    );
    launched.listen(playerControllerProvider, (_, _) {});
    return container = launched;
  }

  PlayerController controller() =>
      container.read(playerControllerProvider.notifier);
  PlayerQueueState queue() => container.read(playerControllerProvider);

  setUp(() async {
    closed = 0;
    dir = await Directory.systemTemp.createTemp('electrowave_player_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
    db = _Database(NativeDatabase.memory());
    launch();
  });

  tearDown(() async {
    await controller().flushState();
    container.dispose();
    await pumpEventQueue();
    await db.close();
    await dir.delete(recursive: true);
  });

  /// Tracks "0", "1", ... with files that exist.
  Future<List<Track>> tracks(int count) async {
    for (var i = 0; i < count; i++) {
      final file = await File('${dir.path}/$i.mp3').writeAsBytes(const [1]);
      await db
          .into(db.tracks)
          .insert(
            TracksCompanion.insert(
              filePath: file.path,
              title: '$i',
              artist: 'Artist $i',
              album: 'Album',
              durationMs: 60000,
            ),
          );
    }
    return db.select(db.tracks).get();
  }

  List<String> titles(Iterable<Track> tracks) => [
    for (final track in tracks) track.title,
  ];

  group('removing tracks', () {
    test('the current one moves on to the next and keeps playing', () async {
      final all = await tracks(4);
      await controller().playFromList(all[1], all, 'Library');

      await controller().removeTrackFromQueues(all[1].id);

      expect(queue().current!.title, '2');
      expect(titles(queue().context), ['0', '2', '3']);
      expect(titles(queue().upcomingContext), ['3']);
      expect(handler.playing, isTrue);
    });

    test('stays paused when it was paused', () async {
      final all = await tracks(3);
      await controller().playFromList(all[0], all, 'Library');
      await handler.pause();

      await controller().removeTrackFromQueues(all[0].id);

      expect(queue().current!.title, '1');
      expect(handler.playing, isFalse);
    });

    test('several at once only loads the one it lands on', () async {
      final all = await tracks(5);
      await controller().playFromList(all[0], all, 'Library');
      handler.loaded.clear();

      await controller().removeTracksFromQueues({
        all[0].id,
        all[1].id,
        all[2].id,
      });

      expect(handler.loaded, ['3']);
      expect(titles(queue().upcomingContext), ['4']);
    });

    test('the manual queue goes first, then the list carries on', () async {
      final all = await tracks(4);
      await controller().playFromList(all[1], all.take(3).toList(), 'Library');
      controller().addToQueue(all[3]);

      await controller().removeTrackFromQueues(all[1].id);

      expect(queue().current!.title, '3');
      expect(queue().fromManualQueue, isTrue);
      expect(queue().manualQueue, isEmpty);
      await controller().next();
      expect(queue().current!.title, '2');
    });

    test('at the end of the list falls back, without playing', () async {
      final all = await tracks(3);
      await controller().playFromList(all[2], all, 'Library');

      await controller().removeTrackFromQueues(all[2].id);

      expect(queue().current!.title, '1');
      expect(handler.playing, isFalse);
    });

    test('at the end of the list wraps around on repeat all', () async {
      final all = await tracks(3);
      await controller().playFromList(all[2], all, 'Library');
      controller().cycleRepeat();

      await controller().removeTrackFromQueues(all[2].id);

      expect(queue().current!.title, '0');
      expect(handler.playing, isTrue);
    });

    test('the only one lets go of the player', () async {
      final all = await tracks(1);
      await controller().playFromList(all[0], all, 'Library');

      await controller().removeTrackFromQueues(all[0].id);

      expect(queue().current, isNull);
      expect(queue().context, isEmpty);
      expect(handler.unloaded, isTrue);
    });

    test('while shuffled keeps the shuffled order', () async {
      final all = await tracks(8);
      await controller().shufflePlayList(all, 'Library');
      final order = titles(queue().upcomingContext);
      final removed = queue().upcomingContext[2];

      await controller().removeTrackFromQueues(removed.id);
      expect(
        titles(queue().upcomingContext),
        order.where((title) => title != removed.title),
      );

      final next = queue().upcomingContext.first;
      await controller().removeTrackFromQueues(queue().current!.id);
      expect(queue().current!.id, next.id);
      expect(titles(queue().upcomingContext), [
        for (final title in order)
          if (title != removed.title && title != next.title) title,
      ]);
    });

    test('deleting the current one for good never books a play', () async {
      final all = await tracks(2);
      await controller().playFromList(all[0], all, 'Library');

      await db.purgeTrack(all[0].id);
      await handler.settled(() => queue().current!.title == '1');
      await db.recordPlay(all[0].id);

      expect(await db.select(db.playbackHistory).get(), isEmpty);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    });
  });

  group('the next launch', () {
    test('keeps the queue when the saved track was removed', () async {
      final all = await tracks(4);
      await controller().playFromList(all[1], all, 'Library');
      await controller().flushState();
      container.dispose();
      // What older versions left behind: removed from the library only.
      await db.softDeleteTrack(all[1].id);
      final file = File('${dir.path}/playback_state.json');
      final saved = jsonDecode(await file.readAsString()) as Map;
      await file.writeAsString(jsonEncode({...saved, 'positionMs': 30000}));

      launch();
      await controller().restore();

      expect(queue().current!.title, '2');
      expect(titles(queue().upcomingContext), ['3']);
      expect(handler.playing, isFalse);
      expect(handler.startedAt, Duration.zero);
    });

    test('resumes where it was', () async {
      final all = await tracks(2);
      await controller().playFromList(all[1], all, 'Library');
      handler.position = const Duration(seconds: 42);
      await controller().flushState();
      container.dispose();

      launch();
      await controller().restore();

      expect(queue().current!.title, '1');
      expect(handler.startedAt, const Duration(seconds: 42));
    });

    test('can still play when the saved queue cannot be read', () async {
      final all = await tracks(1);
      await File(
        '${dir.path}/playback_state.json',
      ).writeAsString('{"currentTrackId":${all[0].id}}');
      container.dispose();
      db.failLookups = true;

      launch();
      await controller().restore();
      db.failLookups = false;

      await controller().playFromList(all[0], all, 'Library');
      expect(handler.loaded, ['0']);
    });
  });

  test('a merge is followed without interrupting playback', () async {
    final all = await tracks(3);
    await controller().playFromList(all[0], all, 'Library');
    controller().addToQueue(all[0]);
    handler.loaded.clear();

    // Fixing a typo reveals that 1 and the playing track are one song.
    await File(all[0].filePath).rename('${dir.path}/moved.mp3');
    await db.updateTrackTags(
      all[1].id,
      title: const Value('0'),
      artist: const Value('Artist 0'),
    );
    await handler.settled(() => queue().current!.id == all[1].id);

    expect(handler.loaded, isEmpty);
    expect(handler.replaced, [(all[0].id, all[1].id)]);
    expect(queue().context.map((t) => t.id), [all[1].id, all[2].id]);
    expect(queue().contextIndex, 0);
    expect(queue().manualQueue.single.id, all[1].id);
  });

  group('a file opened from another app', () {
    final messages = <String>[];

    Future<void> open(String? path) async {
      var waiting = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('electrowave/platform'),
            (call) async {
              if (call.method == 'hasOpened') return waiting;
              if (call.method != 'takeOpened') return null;
              waiting = false;
              return path;
            },
          );
      messages.clear();
      final messageListener = container.listen(playerMessageProvider, (_, m) {
        if (m != null) messages.add(m);
      });
      await container.read(openedFileProvider).handle();
      // Nothing left to open: must not start it over.
      await container.read(openedFileProvider).handle();
      messageListener.close();
    }

    test('plays the library track it belongs to', () async {
      final all = await tracks(2);

      await open(all[1].filePath);

      expect(handler.loaded, ['1']);
      expect(await db.select(db.tracks).get(), hasLength(2));
      expect(messages, isEmpty);
    });

    test('joins the library when it is new', () async {
      final file = await File(
        '${dir.path}/new.mp3',
      ).writeAsBytes(ascii.encode('ID3'));

      await open(file.path);

      expect(handler.loaded, ['new']);
      expect((await db.watchLibrary().first).single.filePath, file.path);
    });

    test('says so when it cannot be played', () async {
      final text = await File('${dir.path}/a.mp3').writeAsString('text');

      await open(text.path);
      expect(messages, ['This audio format isn’t supported']);
      await open('${dir.path}/gone.mp3');
      expect(messages, ['Can’t open this file']);
      await open(null);
      expect(messages, ['Save this file to your phone first, then open it']);
      expect(handler.loaded, isEmpty);
    });
  });

  group('a file that cannot be played', () {
    test('is skipped with a message', () async {
      final all = await tracks(3);
      final messages = <String>[];
      container.listen(playerMessageProvider, (_, message) {
        if (message != null) messages.add(message);
      });
      handler.broken = {'1'};

      await controller().playFromList(all[1], all, 'Library');
      await handler.settled(() => queue().current!.title == '2');

      expect(handler.playing, isTrue);
      expect(messages, ['Can’t play 1 — skipped']);
    });

    test('does not repeat forever on its own', () async {
      final all = await tracks(1);
      handler.broken = {'0'};
      controller().cycleRepeat();

      await controller().playFromList(all[0], all, 'Library');
      await pumpEventQueue(times: 200);

      expect(handler.loaded, ['0']);
    });

    test('stops the queue after ten in a row', () async {
      final all = await tracks(15);
      handler.broken = {for (final track in all) track.title};

      await controller().playFromList(all[0], all, 'Library');
      await handler.settled(() => handler.loaded.length == 10);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(handler.loaded, hasLength(10));
    });

    test('is not skipped when it is only being restored', () async {
      final all = await tracks(2);
      await controller().playFromList(all[0], all, 'Library');
      await controller().flushState();
      container.dispose();

      launch();
      handler.broken = {'0'};
      await controller().restore();
      await pumpEventQueue(times: 50);

      expect(queue().current!.title, '0');
    });
  });

  test('a private session still remembers where to resume', () async {
    final all = await tracks(1);
    await controller().playFromList(all[0], all, 'Library');
    await controller().setPrivateSession(true);
    await handler.listen(const Duration(milliseconds: 1300));

    final file = File('${dir.path}/playback_state.json');
    Future<int> saved() async =>
        (jsonDecode(await file.readAsString()) as Map)['positionMs'] as int;
    // The first save may be throttled; give the next one its turn.
    for (var i = 0; i < 60 && await saved() == 0; i++) {
      await handler.listen(const Duration(milliseconds: 100));
      handler.position = const Duration(seconds: 2);
      handler.player.stream.positions.add(handler.position);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    expect(await saved(), greaterThan(0));
    expect(await db.select(db.listeningSessions).get(), isEmpty);
  });

  group('missing files', () {
    test('play works once the file is back', () async {
      final all = await tracks(1);
      await controller().playFromList(all[0], all, 'Library');
      await controller().flushState();
      container.dispose();
      final away = await File(all[0].filePath).rename('${dir.path}/away');

      launch();
      await controller().restore();
      expect(handler.loaded, isEmpty);
      await away.rename(all[0].filePath);
      await controller().togglePlayPause();

      expect(handler.loaded, ['0']);
      expect(handler.playing, isTrue);
    });

    test('at the end of a repeating list are skipped too', () async {
      final all = await tracks(3);
      await controller().playFromList(all[1], all, 'Library');
      controller().cycleRepeat();
      await File(all[2].filePath).delete();

      await controller().next();

      expect(queue().current!.title, '0');
    });

    test('never go round for good when nothing is left', () async {
      final all = await tracks(3);
      await controller().playFromList(all[1], all, 'Library');
      controller().cycleRepeat();
      for (final track in all) {
        await File(track.filePath).delete();
      }
      handler.loaded.clear();

      await controller().next().timeout(const Duration(seconds: 5));

      expect(handler.loaded, isEmpty);
    });
  });

  test('a failed statistics write does not stop the next track', () async {
    final all = await tracks(3);
    await controller().playFromList(all[0], all, 'Library');
    db.failWrites = true;
    await handler.listen(const Duration(milliseconds: 1300));

    await controller().next();
    expect(queue().current!.title, '1');

    db.failWrites = false;
    await handler.listen(const Duration(milliseconds: 1300));
    await controller().next();
    expect(queue().current!.title, '2');
    final sessions = await db.select(db.listeningSessions).get();
    expect(sessions.map((s) => s.trackId), contains(all[1].id));
  });

  group('skips', () {
    Future<int> skipsOf(Track track) async {
      await pumpEventQueue();
      return (await db.trackById(track.id))!.skipCount;
    }

    test('count once when the next file is missing', () async {
      final all = await tracks(3);
      await controller().playFromList(all[0], all, 'Library');
      await File(all[1].filePath).delete();
      await handler.listen(const Duration(milliseconds: 1300));

      await controller().next();

      expect(queue().current!.title, '2');
      expect(await skipsOf(all[0]), 1);
    });

    test('do not count when there is nothing to skip to', () async {
      final all = await tracks(1);
      await controller().playFromList(all[0], all, 'Library');
      await handler.listen(const Duration(milliseconds: 1300));

      await controller().next();

      expect(await skipsOf(all[0]), 0);
    });
  });

  test('shows what mpv moved on to when the queue just changed', () async {
    final all = await tracks(4);
    await controller().playFromList(all[0], all, 'Library');

    // Staged as the next track, then pushed back by a queue change that
    // reached mpv too late.
    await handler.onGaplessAdvanced!(all[2]);

    expect(queue().current!.title, '2');
    await controller().next();
    expect(queue().current!.title, '1');
  });

  test('the track picked last wins', () async {
    final all = await tracks(3);
    final slow = handler.holdNextLoad();
    final first = controller().playFromList(all[0], all, 'Library');
    await handler.settled(() => handler.loaded.contains('0'));
    await controller().playFromList(all[2], all, 'Library');
    slow.complete();
    await first;

    expect(queue().current!.title, '2');
    await handler.listen(const Duration(milliseconds: 1300));
    await controller().flushState();
    final sessions = await db.select(db.listeningSessions).get();
    expect(sessions.map((s) => s.trackId), [all[2].id]);
  });

  test('the sleep timer saves, stops and closes the app', () async {
    final all = await tracks(2);
    await controller().playFromList(all[0], all, 'Library');
    final timer = container.read(sleepTimerProvider.notifier);
    timer.startDuration(const Duration(minutes: 1));

    // Riverpod rejects a provider cycle here in debug builds and in tests.
    await timer.fireNow();

    expect(handler.playing, isFalse);
    expect(handler.stopped, isTrue);
    expect(closed, 1);
    expect(container.read(sleepTimerProvider), isNull);
  });

  test('the sleep timer closes the app even if saving fails', () async {
    final timer = container.read(sleepTimerProvider.notifier);
    timer.startDuration(const Duration(minutes: 1));
    timer.onExpired = () async => throw StateError('disk full');

    await timer.fireNow();

    expect(closed, 1);
  });
}

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings();
}

class _Database extends AppDatabase {
  _Database(super.e) : super.forTesting();

  bool failWrites = false;
  bool failLookups = false;

  @override
  Future<int?> startListeningSession(int trackId) => failWrites
      ? Future.error(StateError('database is locked'))
      : super.startListeningSession(trackId);

  @override
  Future<void> recordSkip(int id) => failWrites
      ? Future<int>.error(StateError('database is locked'))
      : super.recordSkip(id);

  @override
  Future<void> recordStart(int id) => failWrites
      ? Future<int>.error(StateError('database is locked'))
      : super.recordStart(id);

  @override
  Future<Track?> trackById(int id) => failLookups
      ? Future.error(StateError('database is locked'))
      : super.trackById(id);
}

class _Stream extends Fake implements PlayerStream {
  final positions = StreamController<Duration>.broadcast(sync: true);

  @override
  Stream<Duration> get position => positions.stream;
  @override
  Stream<bool> get playing => const Stream.empty();
  @override
  Stream<Duration> get duration => const Stream.empty();
}

class _Player extends Fake implements Player {
  @override
  final _Stream stream = _Stream();
  @override
  PlayerState get state => const PlayerState();
}

class _Handler extends Fake implements ElectrowaveAudioHandler {
  @override
  final _Player player = _Player();

  final loaded = <String>[];
  final replaced = <(int, int)>[];
  Set<String> broken = {};
  Duration? startedAt;
  bool unloaded = false;
  bool stopped = false;
  @override
  bool get hasTrack => loaded.isNotEmpty && !unloaded;
  Completer<void>? _held;

  /// Makes the next load wait until the returned completer is done.
  Completer<void> holdNextLoad() => _held = Completer<void>();

  /// Waits for something the controller does on its own time.
  Future<void> settled(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  /// Plays for [time], in real time: that is what the meter measures.
  Future<void> listen(Duration time) async {
    const step = Duration(milliseconds: 100);
    for (var at = Duration.zero; at <= time; at += step) {
      position = at;
      player.stream.positions.add(at);
      await Future<void>.delayed(step);
    }
    await pumpEventQueue();
  }

  @override
  Future<void> Function()? onSkipToNext;
  @override
  Future<void> Function()? onSkipToPrevious;
  @override
  Future<void> Function()? onCompleted;
  @override
  Future<void> Function(Track)? onGaplessAdvanced;
  @override
  Future<void> Function(Track, bool)? onLoadFailed;
  @override
  void Function(String)? onNotice;

  @override
  bool playing = false;
  @override
  Duration position = Duration.zero;
  @override
  double get rate => 1;
  @override
  bool playsTrimmed = false;
  @override
  double get volume => 100;

  @override
  Future<bool> loadTrack(
    Track track, {
    bool autoPlay = true,
    Duration startAt = Duration.zero,
  }) async {
    loaded.add(track.title);
    startedAt = startAt;
    position = startAt;
    final held = _held;
    _held = null;
    await held?.future;
    if (broken.contains(track.title)) {
      playing = false;
      // Reported a moment later, as mpv does.
      Timer.run(() => onLoadFailed?.call(track, autoPlay));
      return false;
    }
    playing = autoPlay;
    return true;
  }

  @override
  Future<void> prepareNext(Track? next) async {}
  @override
  Future<void> applyCalculatedGain(Track track) async {}
  @override
  void replaceTrack(int from, Track track) => replaced.add((from, track.id));
  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> pause() async => playing = false;
  @override
  Future<void> seek(Duration position) async => this.position = position;
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> stop() async {
    playing = false;
    stopped = true;
  }

  @override
  Future<void> unload() async {
    playing = false;
    unloaded = true;
  }
}
