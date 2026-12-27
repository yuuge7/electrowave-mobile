import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../../../core/database/database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/services/local_log.dart';
import '../services/audio_handler.dart';
import '../services/listening_meter.dart';
import '../services/playback_persistence.dart';
import '../services/widget_service.dart';
import 'sleep_timer_provider.dart';
import '../../settings/providers/settings_providers.dart';

/// Overridden in main() with the handler returned by AudioService.init().
final audioHandlerProvider = Provider<ElectrowaveAudioHandler>(
  (ref) => throw UnimplementedError('audioHandlerProvider must be overridden'),
);

/// Transient user-facing playback messages (missing files, etc.).
final playerMessageProvider = StateProvider<String?>((ref) => null);

final privateSessionProvider = StateProvider<bool>((ref) => false);

enum RepeatMode { off, all, one }

class PlayerQueueState {
  const PlayerQueueState({
    this.current,
    this.fromManualQueue = false,
    this.context = const [],
    this.contextName = '',
    this.contextIndex = -1,
    this.manualQueue = const [],
    this.shuffle = false,
    this.shuffleOrder = const [],
    this.repeat = RepeatMode.off,
  });

  /// Rebuilds a saved queue. When the saved track itself is gone ([current]
  /// is null or deleted) the queue carries on from the one that would have
  /// come next, so one removed track does not cost the whole queue.
  factory PlayerQueueState.restored(
    PersistedPlayback saved, {
    required Track? current,
    required List<Track> contextTracks,
    required List<Track> manualTracks,
  }) {
    final byId = {
      for (final t in contextTracks)
        if (!t.isDeleted) t.id: t,
    };
    final context = <Track>[];
    final newIndex = <int, int>{};
    for (var i = 0; i < saved.contextTrackIds.length; i++) {
      final track = byId[saved.contextTrackIds[i]];
      if (track != null) {
        newIndex[i] = context.length;
        context.add(track);
      }
    }
    // Deleted rows and folded duplicates can disappear between snapshots.
    // Remap the anchor and permutation instead of clamping their old indices.
    var anchor = -1;
    for (final entry in newIndex.entries) {
      if (entry.key <= saved.contextIndex) anchor = entry.value;
    }
    final playable = current != null && !current.isDeleted ? current : null;
    if (playable != null &&
        !saved.fromManualQueue &&
        (anchor < 0 || context[anchor].id != playable.id)) {
      final actual = context.indexWhere((t) => t.id == playable.id);
      if (actual >= 0) anchor = actual;
    }
    final validOrder =
        saved.shuffleOrder.length == saved.contextTrackIds.length &&
        saved.shuffleOrder.toSet().length == saved.contextTrackIds.length &&
        saved.shuffleOrder.every(
          (i) => i >= 0 && i < saved.contextTrackIds.length,
        );
    final manualQueue = manualTracks.where((t) => !t.isDeleted).toList();
    final repeat = RepeatMode
        .values[saved.repeatIndex.clamp(0, RepeatMode.values.length - 1)];

    var resumed = playable;
    var fromManualQueue = saved.fromManualQueue;
    if (resumed == null && manualQueue.isNotEmpty) {
      resumed = manualQueue.removeAt(0);
      fromManualQueue = true;
    } else if (resumed == null && context.isNotEmpty) {
      final next = _resumeIndex(
        order: saved.shuffle && validOrder
            ? saved.shuffleOrder
            : List.generate(saved.contextTrackIds.length, (i) => i),
        from: saved.contextIndex,
        available: newIndex.containsKey,
        wrap: repeat == RepeatMode.all,
      );
      anchor = newIndex[next.index]!;
      resumed = context[anchor];
      fromManualQueue = false;
    }

    return PlayerQueueState(
      current: resumed,
      context: context,
      contextIndex: anchor,
      contextName: saved.contextName,
      manualQueue: manualQueue,
      fromManualQueue: fromManualQueue,
      shuffle: saved.shuffle,
      shuffleOrder: !saved.shuffle
          ? const []
          : validOrder
          ? [
              for (final i in saved.shuffleOrder)
                if (newIndex[i] != null) newIndex[i]!,
            ]
          : [
              if (anchor >= 0) anchor,
              for (var i = 0; i < context.length; i++)
                if (i != anchor) i,
            ],
      repeat: repeat,
    );
  }

  /// Where to carry on when the track at [from] is no longer an option: the
  /// next available entry in play [order], the first one when wrapping, or
  /// failing both the nearest one before it ([ahead] is then false). At least
  /// one entry has to be available.
  static ({int index, bool ahead}) _resumeIndex({
    required List<int> order,
    required int from,
    required bool Function(int index) available,
    required bool wrap,
  }) {
    final at = order.indexOf(from);
    for (final index in order.skip(at + 1)) {
      if (available(index)) return (index: index, ahead: true);
    }
    final before = order.take(at < 0 ? 0 : at);
    if (wrap) {
      for (final index in before) {
        if (available(index)) return (index: index, ahead: true);
      }
    }
    for (final index in before.toList().reversed) {
      if (available(index)) return (index: index, ahead: false);
    }
    return (index: order.firstWhere(available), ahead: false);
  }

  bool holdsAny(Set<int> ids) =>
      ids.contains(current?.id) ||
      manualQueue.any((t) => ids.contains(t.id)) ||
      context.any((t) => ids.contains(t.id));

  List<int> get _playOrder => shuffle && shuffleOrder.length == context.length
      ? shuffleOrder
      : List<int>.generate(context.length, (i) => i);

  /// This queue without the tracks in [ids]. When the current track is one of
  /// them, [resumeWith] is the track to load in its place — null when nothing
  /// is left — and [ahead] tells whether that is moving forward, as opposed to
  /// falling back to an earlier track because the queue ended here.
  ({PlayerQueueState state, Track? resumeWith, bool ahead}) without(
    Set<int> ids,
  ) {
    final losesCurrent = current != null && ids.contains(current!.id);
    final manual = manualQueue.where((t) => !ids.contains(t.id)).toList();
    bool stays(int index) => !ids.contains(context[index].id);
    final anyLeft = context.any((t) => !ids.contains(t.id));

    // Everything below is in terms of the old positions until the remap.
    var position = contextIndex;
    var ahead = true;
    Track? resumeWith;
    var manualNext = false;
    if (losesCurrent && manual.isNotEmpty) {
      resumeWith = manual.removeAt(0);
      manualNext = true;
    } else if (losesCurrent && anyLeft) {
      final next = _resumeIndex(
        order: _playOrder,
        from: contextIndex,
        available: stays,
        wrap: repeat == RepeatMode.all,
      );
      position = next.index;
      ahead = next.ahead;
      resumeWith = context[position];
    }
    if (position >= 0 && position < context.length && !stays(position)) {
      // The place to carry on from later: the entry played just before it.
      final order = _playOrder;
      position = order
          .take(order.indexOf(position))
          .toList()
          .reversed
          .firstWhere(stays, orElse: () => -1);
    }

    final newIndex = <int, int>{};
    final newContext = <Track>[];
    for (var i = 0; i < context.length; i++) {
      if (!stays(i)) continue;
      newIndex[i] = newContext.length;
      newContext.add(context[i]);
    }
    return (
      state: copyWith(
        clearCurrent: losesCurrent && resumeWith == null,
        manualQueue: manual,
        context: newContext,
        contextIndex: newIndex[position] ?? -1,
        shuffleOrder: [for (final i in shuffleOrder) ?newIndex[i]],
        fromManualQueue: losesCurrent ? manualNext : fromManualQueue,
      ),
      resumeWith: resumeWith,
      ahead: ahead,
    );
  }

  /// This queue after the row with id [from] was merged into [into]. A list
  /// that held both keeps a single entry, at the place that is playing if it
  /// is one of the two.
  PlayerQueueState withMerged(int from, Track into) {
    Track follow(Track t) => t.id == from || t.id == into.id ? into : t;
    final merged = [
      for (var i = 0; i < context.length; i++)
        if (context[i].id == from || context[i].id == into.id) i,
    ];
    final kept = merged.contains(contextIndex)
        ? contextIndex
        : merged.firstOrNull;

    final newIndex = <int, int>{};
    final newContext = <Track>[];
    for (var i = 0; i < context.length; i++) {
      if (merged.contains(i) && i != kept) continue;
      newIndex[i] = newContext.length;
      newContext.add(follow(context[i]));
    }
    return copyWith(
      current: current == null ? null : follow(current!),
      manualQueue: manualQueue.map(follow).toList(),
      context: newContext,
      contextIndex: newIndex[contextIndex] ?? contextIndex,
      shuffleOrder: [for (final i in shuffleOrder) ?newIndex[i]],
    );
  }

  final Track? current;

  /// True when [current] was pulled from the manual queue; [contextIndex]
  /// still points at the context position to resume from.
  final bool fromManualQueue;

  final List<Track> context;
  final String contextName;
  final int contextIndex;
  final List<Track> manualQueue;
  final bool shuffle;

  /// Permutation of context indices, used when [shuffle] is on.
  final List<int> shuffleOrder;
  final RepeatMode repeat;

  PlayerQueueState copyWith({
    Track? current,
    bool clearCurrent = false,
    bool? fromManualQueue,
    List<Track>? context,
    String? contextName,
    int? contextIndex,
    List<Track>? manualQueue,
    bool? shuffle,
    List<int>? shuffleOrder,
    RepeatMode? repeat,
  }) {
    return PlayerQueueState(
      current: clearCurrent ? null : (current ?? this.current),
      fromManualQueue: fromManualQueue ?? this.fromManualQueue,
      context: context ?? this.context,
      contextName: contextName ?? this.contextName,
      contextIndex: contextIndex ?? this.contextIndex,
      manualQueue: manualQueue ?? this.manualQueue,
      shuffle: shuffle ?? this.shuffle,
      shuffleOrder: shuffleOrder ?? this.shuffleOrder,
      repeat: repeat ?? this.repeat,
    );
  }

  /// Context tracks still to come after the current one, in play order.
  List<Track> get upcomingContext {
    if (context.isEmpty) return const [];
    final order = shuffle && shuffleOrder.length == context.length
        ? shuffleOrder
        : List<int>.generate(context.length, (i) => i);
    final pos = contextIndex < 0 ? -1 : order.indexOf(contextIndex);
    return [for (var i = pos + 1; i < order.length; i++) context[order[i]]];
  }
}

final playerControllerProvider =
    NotifierProvider<PlayerController, PlayerQueueState>(PlayerController.new);

class PlayerController extends Notifier<PlayerQueueState> {
  ElectrowaveAudioHandler get _handler => ref.read(audioHandlerProvider);
  AppDatabase get _db => ref.read(databaseProvider);
  final PlaybackPersistence _persistence = PlaybackPersistence();
  final WidgetService _widgets = WidgetService();
  final Random _random = Random();

  /// Plays already booked for the current load of the current track.
  int _playsBooked = 0;
  DateTime _lastWidget = DateTime.fromMillisecondsSinceEpoch(0);
  bool _startBooked = false;
  bool _loading = false;
  int _loadGeneration = 0;
  Future<void> _transition = Future.value();
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Track?>? _liveTrackSub;

  /// Files in a row that could not be played. Cleared by one that does.
  int _failedInARow = 0;

  /// Give up after this many, instead of racing through a library whose
  /// storage has gone away.
  static const _maxFailedInARow = 10;

  /// Missing files skipped in a row. Skipping costs nothing, so the only limit
  /// is not to go round a repeating list more than once.
  int _missingInARow = 0;

  // Measured listening time. Derived from how far the position actually
  // advanced rather than from wall-clock time, so pauses cost nothing and the
  // figure means "this much audio was heard" at any playback speed.
  int? _listenSessionId;
  Future<void> _listenWrites = Future.value();
  final ListeningMeter _meter = ListeningMeter();
  int _savedListenedMs = 0;

  /// Writes are throttled: losing the tail of a session to a kill costs a few
  /// seconds of precision, and the row is topped up on every track change.
  static const _listenFlushInterval = Duration(seconds: 15);
  DateTime _lastListenFlush = DateTime.now();

  @override
  PlayerQueueState build() {
    final handler = _handler;
    handler.onSkipToNext = () => next();
    _handler.onSkipToPrevious = () => previous();
    _handler.onCompleted = _handleCompletion;
    _handler.onGaplessAdvanced = _acceptGapless;
    _handler.onLoadFailed = _handleLoadFailure;
    _handler.onNotice = _notify;
    final sleepTimer = ref.read(sleepTimerProvider.notifier);
    sleepTimer.onExpired = stopFromSleepTimer;
    final idChanges = _db.trackIdChanges.listen((change) {
      _idChanges = _idChanges
          .then((_) => _followIdChange(change))
          .catchError(LocalLog.record);
    });
    ref.onDispose(idChanges.cancel);
    listenSelf((_, _) {
      if (!_loading) unawaited(_prepareNext());
    });
    ref.listen(settingsControllerProvider, (_, _) => unawaited(_prepareNext()));
    // Only the mode matters here; the timer itself changes every second.
    ref.listen(
      sleepTimerProvider.select((timer) => timer?.endOfTrack ?? false),
      (_, _) => unawaited(_prepareNext()),
    );

    _positionSub = _handler.player.stream.position.listen(_onPosition);
    ref.onDispose(() => _positionSub?.cancel());
    ref.onDispose(() => _liveTrackSub?.cancel());
    ref.onDispose(() {
      handler.onSkipToNext = null;
      handler.onSkipToPrevious = null;
      handler.onCompleted = null;
      handler.onGaplessAdvanced = null;
      handler.onLoadFailed = null;
      handler.onNotice = null;
      sleepTimer.onExpired = null;
    });

    // Keep the home screen widget in step with play/pause. Track changes push
    // their own update from _loadAndPlay.
    final playingSub = _handler.player.stream.playing.listen((_) {
      final playing = _handler.playing;
      unawaited(
        _widgets.update(
          track: state.current,
          playing: playing,
          positionMs: _handler.position.inMilliseconds,
        ),
      );
      // Pausing is the natural point to bank the running total: the app is
      // most likely to be killed while nothing is playing, and the throttled
      // flush would otherwise lose the last stretch.
      if (!playing) unawaited(_flushListening());
    });
    ref.onDispose(playingSub.cancel);

    // Backfill missing durations once the player knows the real length.
    final durationSub = _handler.player.stream.duration.listen((duration) {
      final current = state.current;
      if (current != null &&
          current.durationMs == 0 &&
          !handler.playsTrimmed &&
          duration > Duration.zero) {
        final ms = duration.inMilliseconds;
        unawaited(_db.updateTrackDurationIfMissing(current.id, ms));
        state = state.copyWith(current: current.copyWith(durationMs: ms));
      }
    });
    ref.onDispose(durationSub.cancel);

    Future.microtask(restore);
    return const PlayerQueueState();
  }

  // ---------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------

  /// Play [track], making [contextTracks] the playback context.
  Future<void> playFromList(
    Track track,
    List<Track> contextTracks,
    String contextName,
  ) async {
    await restore();
    _failedInARow = 0;
    final index = contextTracks.indexWhere((t) => t.id == track.id);
    var next = state.copyWith(
      context: List.of(contextTracks),
      contextName: contextName,
      contextIndex: index < 0 ? 0 : index,
      fromManualQueue: false,
    );
    if (next.shuffle) {
      next = next.copyWith(
        shuffleOrder: _makeShuffleOrder(next.context.length, next.contextIndex),
      );
    }
    state = next;
    await _loadAndPlay(track);
  }

  /// Turn shuffle on and start [contextTracks] from a random track.
  Future<void> shufflePlayList(
    List<Track> contextTracks,
    String contextName,
  ) async {
    await restore();
    if (contextTracks.isEmpty) return;
    _failedInARow = 0;
    final start = _random.nextInt(contextTracks.length);
    state = state.copyWith(
      context: List.of(contextTracks),
      contextName: contextName,
      contextIndex: start,
      fromManualQueue: false,
      shuffle: true,
      shuffleOrder: _makeShuffleOrder(contextTracks.length, start),
    );
    await _loadAndPlay(contextTracks[start]);
  }

  Future<void> togglePlayPause() async {
    await restore();
    if (state.current == null) return;
    if (_handler.playing) {
      await _handler.pause();
    } else if (!_handler.hasTrack) {
      // Its file was missing at launch, so nothing was loaded. It may be back
      // by now (an SD card, say); if not, this says so.
      await _loadAndPlay(state.current!);
    } else {
      await _handler.play();
    }
    unawaited(_saveState());
  }

  Future<void> seek(Duration position) => _handler.seek(position);

  /// Advance. [auto] is true when triggered by track completion; [play]
  /// false loads the next track paused (the sleep timer moving the queue on
  /// before closing the app).
  Future<void> next({bool auto = false, bool play = true}) async {
    await restore();
    if (!auto) _bookSkip();
    await _advance(auto: auto, play: play);
  }

  /// Counts the current track as skipped, if it was playing and there is
  /// something to skip to.
  void _bookSkip() {
    final s = state;
    final track = s.current;
    if (track == null ||
        _meter.listenedMs < 1000 ||
        ref.read(privateSessionProvider)) {
      return;
    }
    if (s.manualQueue.isEmpty &&
        _nextContextIndex(s, wrap: s.repeat == RepeatMode.all) == null) {
      return;
    }
    // With silences cut out, what plays is shorter than the track.
    final playing = _handler.playsTrimmed
        ? _handler.player.state.duration.inMilliseconds
        : 0;
    final length = playing > 0 ? playing : track.durationMs;
    if (_handler.position.inMilliseconds >= length - 2000) return;
    // Never let a statistic get between the listener and the next track.
    unawaited(_record(() => _db.recordSkip(track.id)));
  }

  /// [next] without the bookkeeping, also for getting past a file that turned
  /// out not to be there: that is not another skip of the current track.
  Future<void> _advance({bool auto = false, bool play = true}) async {
    final s = state;
    if (auto && s.repeat == RepeatMode.one) {
      if (s.current != null) await _loadAndPlay(s.current!, play: play);
      return;
    }

    // Manual queue always has priority over the context.
    if (s.manualQueue.isNotEmpty) {
      final track = s.manualQueue.first;
      state = s.copyWith(
        manualQueue: s.manualQueue.sublist(1),
        fromManualQueue: true,
      );
      await _loadAndPlay(track, play: play);
      return;
    }

    final nextIndex = _nextContextIndex(s, wrap: s.repeat == RepeatMode.all);
    if (nextIndex == null) {
      // End of context, repeat off: stop at the end, keep track loaded.
      if (auto) {
        await _handler.pause();
        await _handler.seek(Duration.zero);
      }
      unawaited(_saveState());
      return;
    }
    state = state.copyWith(contextIndex: nextIndex, fromManualQueue: false);
    await _loadAndPlay(state.context[nextIndex], play: play);
  }

  Future<void> previous() async {
    await restore();
    final s = state;
    if (s.current == null) return;

    // Past 3 seconds: restart the current track.
    if (_handler.position > const Duration(seconds: 3)) {
      await _handler.seek(Duration.zero);
      return;
    }

    if (s.fromManualQueue) {
      // Return to where the context left off.
      if (s.contextIndex >= 0 && s.contextIndex < s.context.length) {
        state = s.copyWith(fromManualQueue: false);
        await _loadAndPlay(s.context[s.contextIndex]);
        return;
      }
      await _handler.seek(Duration.zero);
      return;
    }

    final prevIndex = _previousContextIndex(
      s,
      wrap: s.repeat == RepeatMode.all,
    );
    if (prevIndex == null) {
      await _handler.seek(Duration.zero);
      return;
    }
    state = s.copyWith(contextIndex: prevIndex);
    await _loadAndPlay(state.context[prevIndex]);
  }

  void toggleShuffle() {
    final s = state;
    if (s.shuffle) {
      state = s.copyWith(shuffle: false, shuffleOrder: const []);
    } else {
      state = s.copyWith(
        shuffle: true,
        shuffleOrder: _makeShuffleOrder(
          s.context.length,
          s.contextIndex.clamp(0, max(0, s.context.length - 1)),
        ),
      );
    }
    unawaited(_saveState());
  }

  void cycleRepeat() {
    final next =
        RepeatMode.values[(state.repeat.index + 1) % RepeatMode.values.length];
    state = state.copyWith(repeat: next);
    unawaited(_saveState());
  }

  void playNextInQueue(Track track) {
    state = state.copyWith(manualQueue: [track, ...state.manualQueue]);
    unawaited(_saveState());
  }

  void addManyToQueue(List<Track> tracks) {
    state = state.copyWith(manualQueue: [...state.manualQueue, ...tracks]);
    unawaited(_saveState());
  }

  void clearQueue() {
    state = state.copyWith(
      fromManualQueue: false,
      manualQueue: [],
      context: state.current == null ? [] : [state.current!],
      contextIndex: state.current == null ? -1 : 0,
      shuffleOrder: state.current == null ? [] : [0],
    );
    unawaited(_saveState());
  }

  Future<void> flushState() async {
    await _flushListening();
    await _saveState();
  }

  Future<void> clearPlayHistory() async {
    // Close the live session before deleting it; otherwise future flushes keep
    // updating a deleted row until the next track is loaded.
    await _resetListening();
    await _db.clearPlayHistory();
    _playsBooked = 0;
    _startBooked = false;
  }

  void addToQueue(Track track) {
    state = state.copyWith(manualQueue: [...state.manualQueue, track]);
    unawaited(_saveState());
  }

  void removeFromManualQueue(int index) {
    if (index < 0 || index >= state.manualQueue.length) return;
    final queue = List.of(state.manualQueue)..removeAt(index);
    state = state.copyWith(manualQueue: queue);
    unawaited(_saveState());
  }

  /// [newIndex] is already adjusted for the removed item (onReorderItem).
  void reorderManualQueue(int oldIndex, int newIndex) {
    final queue = List.of(state.manualQueue);
    if (oldIndex < 0 || oldIndex >= queue.length) return;
    final item = queue.removeAt(oldIndex);
    queue.insert(newIndex.clamp(0, queue.length), item);
    state = state.copyWith(manualQueue: queue);
    unawaited(_saveState());
  }

  /// Tap on a manual queue entry: play it now and drop it from the queue.
  Future<void> playManualQueueItem(int index) async {
    await restore();
    if (index < 0 || index >= state.manualQueue.length) return;
    final track = state.manualQueue[index];
    final queue = List.of(state.manualQueue)..removeAt(index);
    state = state.copyWith(manualQueue: queue, fromManualQueue: true);
    await _loadAndPlay(track);
  }

  /// Tap on an upcoming context entry: jump the context to it.
  Future<void> playContextTrack(Track track) async {
    await restore();
    final index = state.context.indexWhere((t) => t.id == track.id);
    if (index < 0) return;
    state = state.copyWith(contextIndex: index, fromManualQueue: false);
    await _loadAndPlay(track);
  }

  /// Called by the sleep timer when it fires. The app is killed straight
  /// after, so everything is awaited rather than left running: a fire-and-
  /// forget write would not survive the exit.
  Future<void> stopFromSleepTimer() async {
    await _handler.pause();
    await _flushListening();
    await _saveState();
    await _widgets.update(
      track: state.current,
      playing: false,
      positionMs: _handler.position.inMilliseconds,
    );
  }

  /// Drop a track everywhere it appears (after a library soft delete).
  Future<void> removeTrackFromQueues(int trackId) =>
      removeTracksFromQueues({trackId});

  /// Drop several at once. If the current track is one of them, playback moves
  /// on to the next one that stays — once, rather than through each track
  /// about to go — and keeps playing only if it already was.
  Future<void> removeTracksFromQueues(Set<int> trackIds) async {
    await restore();
    if (!state.holdsAny(trackIds)) return;
    final wasPlaying = _handler.playing;
    final result = state.without(trackIds);
    final next = result.resumeWith;
    if (next != null) {
      state = result.state;
      await _loadAndPlay(next, play: wasPlaying && result.ahead);
    } else if (result.state.current == null && state.current != null) {
      _loadGeneration++;
      _loading = false;
      // Books the time heard against the track before it is let go.
      await _resetListening();
      await _liveTrackSub?.cancel();
      _liveTrackSub = null;
      // Over again: something may have been queued while that was written.
      state = state.without(trackIds).state;
      await _handler.unload();
      await _widgets.update(playing: false);
    } else {
      state = result.state;
    }
    await _saveState();
  }

  Future<void> _idChanges = Future.value();

  /// Keeps up with rows that were merged or deleted. Left alone, the player
  /// would go on booking plays against an id that no longer exists.
  Future<void> _followIdChange(TrackIdChange change) async {
    if (!ref.mounted) return;
    final into = change.to == null ? null : await _db.trackById(change.to!);
    if (!ref.mounted) return;
    if (into == null) return removeTrackFromQueues(change.from);
    if (!state.holdsAny({change.from})) return;

    final wasCurrent = state.current?.id == change.from;
    state = state.withMerged(change.from, into);
    _handler.replaceTrack(change.from, into);
    // The listening session moved along with the row, so it just carries on.
    if (wasCurrent) _watchCurrent(into);
    await _saveState();
  }

  // ---------------------------------------------------------------------
  // Restore
  // ---------------------------------------------------------------------

  Future<void>? _restoring;

  /// Everything that plays waits for this, so it must never fail: a kept
  /// failure would be thrown again at every attempt until the next launch.
  Future<void> restore() =>
      _restoring ??= _restore().catchError(LocalLog.record);
  Future<void> _restore() async {
    final saved = await _persistence.load();
    if (saved == null || saved.currentTrackId == null) {
      await _widgets.update(playing: false);
      return;
    }

    final contextTracks = await _db.tracksByIds(saved.contextTrackIds);
    final manualTracks = await _db.tracksByIds(saved.manualQueueIds);
    final savedTrack = await _db.trackById(saved.currentTrackId!);
    if (!ref.mounted) return;

    state = PlayerQueueState.restored(
      saved,
      current: savedTrack,
      contextTracks: contextTracks,
      manualTracks: manualTracks,
    );
    final current = state.current;
    if (current == null) {
      await _widgets.update(playing: false);
      return;
    }

    _watchCurrent(current);
    unawaited(_widgets.update(track: current, playing: false));

    if (!await trackFileExists(current)) return;

    _playsBooked = 0;
    await _handler.loadTrack(
      current,
      autoPlay: false,
      // The saved position belongs to the saved track, not its stand-in.
      startAt: current.id == saved.currentTrackId
          ? Duration(milliseconds: saved.positionMs)
          : Duration.zero,
    );
    if (!ref.mounted) return;
    await _prepareNext();
    await _widgets.update(
      track: state.current,
      playing: _handler.playing,
      positionMs: _handler.position.inMilliseconds,
    );
  }

  // ---------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------

  /// Writes a statistic. Losing one is never worth more than a log entry.
  Future<void> _record(Future<void> Function() write) async {
    try {
      await write();
    } catch (e, s) {
      LocalLog.record(e, s);
    }
  }

  void _notify(String message) {
    if (ref.mounted) ref.read(playerMessageProvider.notifier).state = message;
  }

  void _watchCurrent(Track track) {
    _liveTrackSub?.cancel();
    _liveTrackSub = _db.watchTrackById(track.id).listen((live) {
      if (!ref.mounted || live == null || state.current?.id != live.id) return;
      if (state.current != live) state = state.copyWith(current: live);
      unawaited(
        _widgets.update(
          track: live,
          playing: _handler.playing,
          positionMs: _handler.position.inMilliseconds,
        ),
      );
    });
  }

  Future<void> setPrivateSession(bool value) async {
    await _resetListening();
    ref.read(privateSessionProvider.notifier).state = value;
    _playsBooked = 0;
    _startBooked = false;
  }

  Track? _successor() {
    final s = state;
    if (!ref.read(settingsControllerProvider).gapless ||
        ref.read(sleepTimerProvider)?.endOfTrack == true ||
        s.current == null) {
      return null;
    }
    if (s.repeat == RepeatMode.one) return s.current;
    if (s.manualQueue.isNotEmpty) return s.manualQueue.first;
    final index = _nextContextIndex(s, wrap: s.repeat == RepeatMode.all);
    return index == null ? null : s.context[index];
  }

  Future<void> _prepareNext() async {
    if (!ref.mounted) return;
    final handler = _handler;
    final next = _successor();
    await handler.prepareNext(
      next != null && await trackFileExists(next) ? next : null,
    );
  }

  Future<void> _acceptGapless(Track track) async {
    // One failure must not stop every later transition from being handled.
    _transition = _transition.catchError(LocalLog.record).then((_) async {
      if (!ref.mounted) return;
      _loading = true;
      final generation = _loadGeneration;
      await _resetListening();
      if (!ref.mounted) return;
      // A track picked by hand in the meantime wins, and owns [_loading].
      if (generation != _loadGeneration) return;
      _playsBooked = 0;
      _startBooked = false;
      final s = state;
      if (s.repeat == RepeatMode.one) {
        state = s.copyWith(current: track);
      } else if (s.manualQueue.isNotEmpty &&
          s.manualQueue.first.id == track.id) {
        state = s.copyWith(
          current: track,
          manualQueue: s.manualQueue.skip(1).toList(),
          fromManualQueue: true,
        );
      } else {
        final index = _nextContextIndex(s, wrap: s.repeat == RepeatMode.all);
        if (index != null && s.context[index].id == track.id) {
          state = s.copyWith(
            current: track,
            contextIndex: index,
            fromManualQueue: false,
          );
        } else {
          // The queue changed just as mpv moved on. What it moved on to is
          // what is heard now, so show that and carry on from the new queue.
          state = s.copyWith(current: track, fromManualQueue: true);
        }
      }
      _loading = false;
      _watchCurrent(track);
      await _handler.applyCalculatedGain(track);
      unawaited(_saveState());
      unawaited(_widgets.update(track: track, playing: true));
      await _prepareNext();
    });
    return _transition;
  }

  Future<void> _loadAndPlay(Track track, {bool play = true}) async {
    final generation = ++_loadGeneration;
    if (!await trackFileExists(track)) {
      if (!ref.mounted || generation != _loadGeneration) return;
      _notify('File missing: ${track.title} — skipped');
      // Avoid infinite loops when everything is missing.
      final wrap =
          state.repeat == RepeatMode.all &&
          ++_missingInARow < state.context.length;
      final anyLeft =
          state.manualQueue.isNotEmpty ||
          _nextContextIndex(state, wrap: wrap) != null;
      if (anyLeft) {
        await _advance(play: play);
      } else {
        _loading = false;
      }
      return;
    }
    if (!ref.mounted || generation != _loadGeneration) return;
    _missingInARow = 0;
    _playsBooked = 0;
    _startBooked = false;
    _loading = true;
    try {
      // Closes the outgoing track's session while it is still `state.current`,
      // so its time is booked against the right track.
      await _resetListening();
      if (!ref.mounted || generation != _loadGeneration) return;
      state = state.copyWith(current: track);
      _watchCurrent(track);
      await _handler.loadTrack(track, autoPlay: play);
    } finally {
      // Whoever overtook this load is still using the flag.
      if (generation == _loadGeneration) _loading = false;
    }
    if (!ref.mounted || generation != _loadGeneration) return;
    await _prepareNext();
    unawaited(_saveState());
    if (ref.mounted) {
      unawaited(_widgets.update(track: track, playing: _handler.playing));
    }
  }

  /// A file that cannot be played must not stop the queue: say so and move on.
  Future<void> _handleLoadFailure(Track track, bool wantedToPlay) async {
    if (!ref.mounted || state.current?.id != track.id) return;
    unawaited(_widgets.update(track: track, playing: false));
    // Only being put back at launch. Pressing play tries again and reports it.
    if (!wantedToPlay) return;

    _failedInARow++;
    final s = state;
    final nextIndex = _nextContextIndex(s, wrap: s.repeat == RepeatMode.all);
    final anyLeft =
        s.manualQueue.isNotEmpty ||
        (nextIndex != null && s.context[nextIndex].id != track.id);
    if (!anyLeft) {
      _notify('Can’t play ${track.title}');
    } else if (_failedInARow >= _maxFailedInARow) {
      _notify('Stopped: $_failedInARow files in a row can’t be played');
    } else {
      _notify('Can’t play ${track.title} — skipped');
      await next();
    }
  }

  Future<void> _handleCompletion() async {
    // Sleep timer "end of current track" mode: stop here. The track is
    // over, so the queue still moves on — loaded paused — and the next launch
    // resumes at the following track instead of parked at the end of this
    // one.
    final sleepTimer = ref.read(sleepTimerProvider);
    if (sleepTimer != null && sleepTimer.endOfTrack) {
      await next(auto: true, play: false);
      await ref.read(sleepTimerProvider.notifier).fireNow();
      return;
    }
    await next(auto: true);
  }

  int? _nextContextIndex(PlayerQueueState s, {required bool wrap}) {
    if (s.context.isEmpty) return null;
    if (s.shuffle && s.shuffleOrder.length == s.context.length) {
      final pos = s.shuffleOrder.indexOf(s.contextIndex);
      if (pos < 0) return s.shuffleOrder.isEmpty ? null : s.shuffleOrder[0];
      if (pos + 1 < s.shuffleOrder.length) return s.shuffleOrder[pos + 1];
      return wrap ? s.shuffleOrder[0] : null;
    }
    if (s.contextIndex + 1 < s.context.length) return s.contextIndex + 1;
    return wrap ? 0 : null;
  }

  int? _previousContextIndex(PlayerQueueState s, {required bool wrap}) {
    if (s.context.isEmpty) return null;
    if (s.shuffle && s.shuffleOrder.length == s.context.length) {
      final pos = s.shuffleOrder.indexOf(s.contextIndex);
      if (pos > 0) return s.shuffleOrder[pos - 1];
      return wrap ? s.shuffleOrder.last : null;
    }
    if (s.contextIndex > 0) return s.contextIndex - 1;
    return wrap ? s.context.length - 1 : null;
  }

  List<int> _makeShuffleOrder(int length, int firstIndex) {
    if (length <= 0) return const [];
    final rest = [
      for (var i = 0; i < length; i++)
        if (i != firstIndex) i,
    ]..shuffle(_random);
    return [firstIndex, ...rest];
  }

  // Both stats come off the same measurement: what the [ListeningMeter] saw
  // actually play. Sessions store the time spent listening, so a track at
  // 0.75× is worth more of it than the same track at 1.5×; the play threshold
  // uses the recording's own timeline, so a track counts as played whatever
  // speed it ran at. A play is booked once a quarter of the track (capped at
  // [scrobbleCap]) has gone past — deliberately *not* when the position marker
  // crosses that mark, which a scrub or an mpv position re-emit after a
  // filter-chain rebuild would also do.
  void _onPosition(Duration position) {
    final track = state.current;
    if (track == null || _loading) return;
    if (position > Duration.zero && _handler.playing) _failedInARow = 0;

    // A private session only leaves the statistics alone. The place to resume
    // from and the widget still have to keep up.
    final duration = track.durationMs > 0
        ? Duration(milliseconds: track.durationMs)
        : _handler.player.state.duration;
    if (duration > Duration.zero && !ref.read(privateSessionProvider)) {
      _measure(track, position, duration);
    }

    if (DateTime.now().difference(_lastWidget) >= const Duration(seconds: 10)) {
      _lastWidget = DateTime.now();
      unawaited(
        _db
            .trackById(track.id)
            .then(
              (live) => _widgets.update(
                track: live ?? track,
                playing: _handler.playing,
                positionMs: position.inMilliseconds,
              ),
            ),
      );
    }
    unawaited(_persistence.saveThrottled(_snapshot()));
  }

  void _measure(Track track, Duration position, Duration duration) {
    final added = _meter.add(
      position: position,
      at: DateTime.now(),
      playing: _handler.playing,
      rate: _handler.rate,
    );
    if (added > 0 &&
        DateTime.now().difference(_lastListenFlush) >= _listenFlushInterval) {
      unawaited(_flushListening());
    }

    // A track looping under the same load (seek back to the start, or a long
    // mix played through twice) books another play every further track-length
    // that goes past, so a replay still counts while a scrub cannot fake one.
    final nextPlayAtMs =
        scrobbleThresholdMs(duration) + _playsBooked * duration.inMilliseconds;
    if (!_startBooked && _meter.listenedMs >= 1000) {
      _startBooked = true;
      unawaited(_record(() => _db.recordStart(track.id)));
    }
    if (_meter.heardMs >= nextPlayAtMs) {
      _playsBooked++;
      unawaited(_record(() => _db.recordPlay(track.id)));
    }
  }

  // ---------------------------------------------------------------------
  // Measured listening time (Stats → "Time listened")
  // ---------------------------------------------------------------------

  /// Persists the running total. Idempotent — it writes an absolute value, so
  /// calling it more often than needed only costs a write.
  ///
  /// Never fails. Loading a track waits for this, and each write waits for the
  /// one before it, so a single error let through here would be thrown at
  /// every later track change and nothing could be played until a restart.
  Future<void> _flushListening() {
    _listenWrites = _listenWrites
        .then((_) => _flushListeningNow())
        .catchError(LocalLog.record);
    return _listenWrites;
  }

  Future<void> _flushListeningNow() async {
    if (!ref.mounted) return;
    _lastListenFlush = DateTime.now();
    if (ref.read(privateSessionProvider)) return;
    final track = state.current;
    final listenedMs = _meter.listenedMs;
    if (track == null || listenedMs == _savedListenedMs) return;
    // Ignore stretches too short to be listening (a tap through a queue).
    if (listenedMs < 1000) return;

    final session = _listenSessionId ??= await _db.startListeningSession(
      track.id,
    );
    if (session == null) return;
    await _db.saveListenedMs(session, listenedMs);
    // Only once it is stored, so a failed write is made up by the next one.
    _savedListenedMs = listenedMs;
  }

  /// Closes the current session and starts counting again for the next track.
  Future<void> _resetListening() async {
    await _flushListening();
    _listenSessionId = null;
    _savedListenedMs = 0;
    _meter.reset();
  }

  PersistedPlayback _snapshot() {
    final s = state;
    return PersistedPlayback(
      currentTrackId: s.current?.id,
      positionMs: _handler.position.inMilliseconds,
      contextTrackIds: [for (final t in s.context) t.id],
      contextName: s.contextName,
      manualQueueIds: [for (final t in s.manualQueue) t.id],
      contextIndex: s.contextIndex,
      shuffle: s.shuffle,
      shuffleOrder: s.shuffleOrder,
      repeatIndex: s.repeat.index,
      fromManualQueue: s.fromManualQueue,
    );
  }

  Future<void> _saveState() =>
      ref.mounted ? _persistence.save(_snapshot()) : Future.value();
}

// ---------------------------------------------------------------------------
// Playback status streams (kept out of PlayerQueueState to avoid rebuilding
// the whole UI every 100 ms).
// ---------------------------------------------------------------------------

/// What the notification shows too. Not mpv's own flag, which still says
/// "playing" while a pause fades out, and "paused" while a file is loading.
final playingProvider = StreamProvider<bool>((ref) {
  final handler = ref.watch(audioHandlerProvider);
  return handler.playbackState.map((state) => state.playing).distinct();
});

/// Progress of a processed copy that playback is waiting for (0 to 1), or
/// null. See [ElectrowaveAudioHandler.preparing].
final preparingProvider = StreamProvider<double?>((ref) {
  return ref.watch(audioHandlerProvider).preparing;
});

final positionProvider = StreamProvider<Duration>((ref) {
  final handler = ref.watch(audioHandlerProvider);
  return handler.player.stream.position;
});

final durationProvider = StreamProvider<Duration>((ref) {
  final handler = ref.watch(audioHandlerProvider);
  return handler.player.stream.duration;
});
