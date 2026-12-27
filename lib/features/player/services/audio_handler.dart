import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:audio_metadata_reader/audio_metadata_reader.dart';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart' hide Track;

import '../../../core/database/database.dart';
import '../../../core/services/local_log.dart';
import '../../settings/services/settings_persistence.dart';
import 'mpv_orphan.dart';

/// A playable file for a track, and whether it is the plain original because
/// the processed copy the settings call for could not be made.
typedef _Source = ({String uri, bool fellBack});

/// What a processed copy of a track has done to it: crossfeed mixed in, long
/// silences cut out, or neither for a plain conversion mpv can filter.
typedef ProcessedCopy = ({bool mix, bool trim});

double? _readEmbeddedGain((String, bool) input) {
  try {
    final raw = readAllMetadata(File(input.$1), getImage: false);
    final album = input.$2;
    String? value;
    if (raw is VorbisMetadata) {
      value =
          (album ? raw.replayGainAlbumGain : raw.replayGainTrackGain)
              .firstOrNull ??
          raw.replayGainTrackGain.firstOrNull;
    } else if (raw is Mp3Metadata) {
      final key = album ? 'replaygain_album_gain' : 'replaygain_track_gain';
      value = raw.customMetadata.entries
          .where((e) => e.key.toLowerCase() == key)
          .firstOrNull
          ?.value;
    }
    if (value == null) return null;
    final match = RegExp(r'[+-]?\d+(?:\.\d+)?').firstMatch(value);
    return match == null ? null : double.tryParse(match[0]!);
  } catch (_) {
    return null;
  }
}

/// Bridges media_kit playback to Android via audio_service:
/// media-style notification, lock screen controls, headset/bluetooth
/// buttons, and audio focus handling (through audio_session).
class ElectrowaveAudioHandler extends BaseAudioHandler with SeekHandler {
  ElectrowaveAudioHandler() {
    _player = Player();
    unawaited(MpvOrphan.remember(_player));
    _wireStreams();
    _player.stream.error.listen((error) {
      LocalLog.record(error);
      // Usually harmless, but it may be the file giving out part-way.
      final track = _currentTrack;
      if (track != null) {
        unawaited(_watchForLoadFailure(track, _loadGeneration));
      }
    });
    unawaited(_configureSession());
  }

  late final Player _player;
  Player get player => _player;

  /// Set by the player controller; invoked from notification / media buttons.
  Future<void> Function()? onSkipToNext;
  Future<void> Function()? onSkipToPrevious;

  /// Fired when the current file finished playing.
  Future<void> Function()? onCompleted;

  /// Fired when a file turned out not to be playable. The second argument is
  /// whether it was meant to be playing, or only being loaded.
  Future<void> Function(Track track, bool wantedToPlay)? onLoadFailed;

  /// Something the listener should be told about.
  void Function(String message)? onNotice;

  // ---------------------------------------------------------------------------
  // What is loaded, and what was asked for
  // ---------------------------------------------------------------------------

  /// Bumped by every [loadTrack]. A load that finds its number stale was
  /// overtaken by a newer one and must not touch the player any more.
  int _loadGeneration = 0;

  /// Bumped by every play, pause, load and stop. A fade that finds its number
  /// stale was overtaken by a newer command, which now owns the outcome.
  int _command = 0;

  /// The last thing asked for. While a file is loading there is nothing to
  /// play or pause yet, so this is what decides once it has loaded.
  bool _wantsToPlay = false;

  /// True until a load has finished, including any seek it starts with.
  bool _opening = false;

  /// Where the file being loaded will start. mpv's own position still belongs
  /// to the previous file until then.
  Duration _startAt = Duration.zero;

  /// The current file could not be played; the next play tries it again.
  bool _loadFailed = false;

  /// Fading out towards a pause. mpv is still running, but for everyone else
  /// playback is already paused — otherwise a second press during the fade
  /// reads "playing" and pauses again instead of resuming.
  bool _fadingOut = false;

  /// After [stop], stray player events must not bring the notification back.
  bool _stopped = false;

  Track? _currentTrack;

  /// Whether a track was handed over at all, playable or not.
  bool get hasTrack => _currentTrack != null;

  // ---------------------------------------------------------------------------
  // Processed copies (crossfeed, skip silence, and EQ on WAV)
  // ---------------------------------------------------------------------------

  static const _platform = MethodChannel('electrowave/platform');

  /// Copies that could not be made this session, so the same long render is
  /// not attempted again just to fail the same way.
  final _unrenderable = <String>{};

  /// The current WAV plays unprocessed although EQ is on. The bundled libmpv
  /// cannot run the EQ filters on it: the chain would fail and end the file.
  bool _eqBypassed = false;

  final _preparing = StreamController<double?>.broadcast();
  double? _preparingNow;

  /// Progress of the copy playback is waiting for, 0 to 1; null when it is
  /// not waiting for one.
  Stream<double?> get preparing async* {
    yield _preparingNow;
    yield* _preparing.stream;
  }

  void _setPreparing(double? progress) {
    if (_preparingNow == progress || _preparing.isClosed) return;
    _preparing.add(_preparingNow = progress);
  }

  static bool _isWav(Track track) =>
      track.filePath.toLowerCase().endsWith('.wav');

  /// Which processed copy [settings] call for, or null when the file can play
  /// as it is. These are the things the bundled libmpv has no filter for.
  @visibleForTesting
  static ProcessedCopy? copyNeeded(Track track, AppSettings settings) {
    final mix = settings.crossfeed && !settings.mono;
    final trim = settings.skipSilence;
    if (mix || trim || (settings.eqEnabled && _isWav(track))) {
      return (mix: mix, trim: trim);
    }
    return null;
  }

  static ProcessedCopy? _copyFor(Track track, AppSettings? settings) =>
      Platform.isAndroid && settings != null
      ? copyNeeded(track, settings)
      : null;

  /// Whether silences are cut out of what is playing, which makes it shorter
  /// than the track itself.
  bool get playsTrimmed {
    final track = _currentTrack;
    return track != null && (_copyFor(track, _audioSettings)?.trim ?? false);
  }

  Future<void> _cancelRenders() async {
    try {
      await _platform.invokeMethod<void>('cancelRenders');
    } on MissingPluginException {
      // No activity has attached its channel yet, so nothing is rendering.
    }
  }

  /// The file to hand mpv for [track], rendering a processed copy if needed.
  /// Null when the render was cancelled because playback moved on.
  Future<_Source?> _audioSource(Track track, {bool report = false}) async {
    final copy = _copyFor(track, _audioSettings);
    if (copy == null) return (uri: track.filePath, fellBack: false);
    final key = '$copy:${track.filePath}';
    final load = _loadGeneration;
    _Source original() {
      if (report && load == _loadGeneration) {
        final wanted = [
          if (copy.mix) 'Crossfeed',
          if (copy.trim) 'Skip silence',
        ];
        onNotice?.call(
          '${wanted.isEmpty ? 'EQ' : wanted.join(' and ')} '
          '${wanted.length > 1 ? 'aren’t' : 'isn’t'} available for '
          '${track.title} — playing the original',
        );
      }
      return (uri: track.filePath, fellBack: true);
    }

    if (_unrenderable.contains(key)) return original();

    Timer? poll;
    if (report) {
      // Copies already made come back at once; only a real wait is shown.
      poll = Timer.periodic(const Duration(milliseconds: 400), (_) async {
        try {
          final progress = await _platform.invokeMethod<double>(
            'renderProgress',
          );
          if ((poll?.isActive ?? false) && load == _loadGeneration) {
            _setPreparing(progress ?? 0);
          }
        } catch (_) {
          // Only a progress display; the render reports its own failure.
        }
      });
    }
    try {
      final rendered = await _platform.invokeMethod<String>('crossfeedFile', {
        'path': track.filePath,
        'mix': copy.mix,
        'trim': copy.trim,
      });
      if (rendered != null) return (uri: rendered, fellBack: false);
    } on PlatformException catch (e, s) {
      if (e.code == 'cancelled') return null;
      LocalLog.record(e, s);
      _unrenderable.add(key);
    } on MissingPluginException catch (e, s) {
      // Started without the activity (a media button): no renderer to ask, but
      // there may be one later, so this is not remembered.
      LocalLog.record(e, s);
    } finally {
      poll?.cancel();
      if (report && load == _loadGeneration) _setPreparing(null);
    }
    return original();
  }

  // ---------------------------------------------------------------------------
  // Gapless successor
  // ---------------------------------------------------------------------------

  String? _stagedUri;
  Track? _stagedNext;

  /// The successor a copy is being rendered for, if any.
  int? _stagingId;
  Future<void> _gaplessWork = Future.value();
  bool _gaplessAdvancing = false;
  Future<void> Function(Track)? onGaplessAdvanced;
  Future<void> prepareNext(Track? next) {
    if (_stagingId != null && _stagingId != next?.id) {
      unawaited(_cancelRenders());
    }
    _gaplessWork = _gaplessWork
        .then((_) async {
          if (_opening) return;
          // Without its EQ the chain on this file is not the one the next
          // file needs, and it cannot change mid-transition.
          final wanted = _eqBypassed ? null : next;
          if (_stagedNext?.id == wanted?.id) return;
          final load = _loadGeneration;
          // Only one successor is ever given to mpv. Dart retains queue ownership.
          final medias = _player.state.playlist.medias;
          for (
            var i = medias.length - 1;
            i > _player.state.playlist.index;
            i--
          ) {
            await _player.remove(i);
          }
          _stagedNext = null;
          _stagedUri = null;
          if (wanted == null) return;

          _stagingId = wanted.id;
          final _Source? source;
          try {
            source = await _audioSource(wanted);
          } finally {
            _stagingId = null;
          }
          // An unprocessed fallback goes through an ordinary load instead,
          // which can adjust the chain and say why.
          if (source == null ||
              source.fellBack ||
              _opening ||
              load != _loadGeneration) {
            return;
          }
          _stagedNext = wanted;
          _stagedUri = source.uri;
          await _player.add(Media(source.uri));
        })
        .catchError((Object e, StackTrace s) {
          LocalLog.record(e, s);
        });
    return _gaplessWork;
  }

  void _publishTrack(Track track) {
    _currentTrack = track;
    final art = track.albumArtPath;
    mediaItem.add(
      MediaItem(
        id: track.filePath,
        title: track.title,
        artist: track.artist,
        album: track.album,
        duration: Duration(milliseconds: track.durationMs),
        artUri: art == null || art.isEmpty ? null : Uri.file(art),
      ),
    );
  }

  /// The row with id [from] was merged into [track]. The audio that is loaded
  /// is the same recording, so playback carries on untouched.
  void replaceTrack(int from, Track track) {
    if (_stagedNext?.id == from) _stagedNext = track;
    if (_currentTrack?.id == from) _publishTrack(track);
  }

  AudioSession? _session;
  bool _playingBeforeInterruption = false;

  // ---------------------------------------------------------------------------
  // Volume, and the short ramps around play/pause
  // ---------------------------------------------------------------------------

  /// The volume playback is *meant* to run at. Tracked separately from
  /// `_player.state.volume` because that reads whatever a fade or a duck left
  /// behind mid-ramp, and everything here needs the level to return to.
  double _userVolume = 100;

  /// Another app asked for quiet rather than silence (a navigation prompt).
  bool _ducked = false;

  /// What mpv should be playing at right now.
  double get _level => _ducked ? _userVolume * 0.3 : _userVolume;

  Future<void> _setDucked(bool ducked) async {
    if (_ducked == ducked) return;
    _ducked = ducked;
    // On its way to a pause: that ends in silence either way.
    if (_fadingOut) return;
    // Cancels a ramp in flight, which would otherwise overwrite this.
    _fadeToken++;
    await _player.setVolume(_level);
  }

  /// Bumped by every ramp; a ramp that finds its token stale abandons its
  /// remaining steps, so a pause landing on top of a fade-in doesn't fight it.
  int _fadeToken = 0;

  static const _fadeSteps = 12;
  static const _fadeStep = Duration(milliseconds: 25);

  /// Applied from the settings controller.
  bool _fadeOnPause = true;
  set fadeOnPause(bool enabled) => _fadeOnPause = enabled;

  Future<void> _ramp({required double from, required double to}) async {
    final token = ++_fadeToken;
    for (var step = 1; step <= _fadeSteps; step++) {
      if (token != _fadeToken) return;
      final value = from + (to - from) * (step / _fadeSteps);
      await _player.setVolume(value.clamp(0, 100));
      if (step < _fadeSteps) await Future<void>.delayed(_fadeStep);
    }
  }

  /// With androidStopForegroundOnPause: false the service keeps its wake
  /// lock while paused; stop it after a long pause so a forgotten paused
  /// player doesn't hold the CPU awake overnight. Playback state is
  /// persisted, so this is always safe.
  Timer? _idleStopTimer;
  static const _idleStopTimeout = Duration(minutes: 15);

  void _restartIdleStopTimer({required bool playing}) {
    _idleStopTimer?.cancel();
    if (playing) {
      _idleStopTimer = null;
      return;
    }
    _idleStopTimer = Timer(_idleStopTimeout, () {
      // mpv delivers its end-of-file playing=false *after* onCompleted has
      // already opened and started the next track, so a `false` event is not
      // proof the player is idle 15 minutes later. Stopping the service on a
      // stale event kills playback mid-song and tears down the notification
      // for good — re-check live state before acting on it.
      if (_player.state.playing) {
        _restartIdleStopTimer(playing: true);
        return;
      }
      unawaited(stop());
    });
  }

  /// "Stop after N without the user touching anything" (Settings → Playback).
  /// Independent of [_idleStopTimer], which only covers a player left paused:
  /// this one fires while audio is still playing, on the assumption nobody is
  /// listening any more. Null when the setting is off.
  Timer? _inactivityTimer;
  Duration? _inactivityTimeout;

  /// Applied from the settings controller; null disables the check.
  void setInactivityTimeout(Duration? timeout) {
    _inactivityTimeout = timeout;
    _restartInactivityTimer();
  }

  /// Push the auto-stop deadline back. Called for anything the user actually
  /// did: a touch anywhere in the app, a notification / widget / headset
  /// control, a media button. Deliberately *not* called for automatic track
  /// advances or interruption resumes — those aren't the user being present.
  void noteUserActivity() => _restartInactivityTimer();

  void _restartInactivityTimer() {
    _inactivityTimer?.cancel();
    final timeout = _inactivityTimeout;
    if (timeout == null) {
      _inactivityTimer = null;
      return;
    }
    _inactivityTimer = Timer(timeout, () {
      // Already stopped or paused: _idleStopTimer owns that case, and firing
      // here would only race it.
      if (!_player.state.playing) {
        _inactivityTimer = null;
        return;
      }
      unawaited(stop());
    });
  }

  Future<void> _configureSession() async {
    final session = await AudioSession.instance;
    _session = session;
    await session.configure(const AudioSessionConfiguration.music());

    session.interruptionEventStream.listen((event) async {
      if (event.begin) {
        switch (event.type) {
          case AudioInterruptionType.duck:
            await _setDucked(true);
          case AudioInterruptionType.pause:
          case AudioInterruptionType.unknown:
            final wasPlaying = playing;
            await _pauseNow();
            _playingBeforeInterruption = wasPlaying;
        }
      } else {
        switch (event.type) {
          case AudioInterruptionType.duck:
            await _setDucked(false);
          // `unknown` covers transient focus loss (a navigation prompt, a
          // notification sound). Treated like `pause`: without a resume here
          // a momentary interruption silences playback permanently.
          case AudioInterruptionType.pause:
          case AudioInterruptionType.unknown:
            final resume = _playingBeforeInterruption;
            _playingBeforeInterruption = false;
            if (resume) await _resumePlayback();
        }
      }
    });

    // Headphones unplugged: pause.
    session.becomingNoisyEventStream.listen((_) => _pauseNow());
  }

  /// Pause without a fade, for when the sound has to stop this instant.
  Future<void> _pauseNow() async {
    _command++;
    _fadeToken++;
    _wantsToPlay = false;
    _fadingOut = false;
    _playingBeforeInterruption = false;
    // Whatever ended playback may never report the end of a duck before it.
    _ducked = false;
    await _player.pause();
    await _player.setVolume(_level);
    _broadcast();
  }

  void _wireStreams() {
    // No broadcast on position ticks: the MediaSession extrapolates position
    // from (updatePosition, updateTime, speed), so per-tick updates would
    // only churn the platform channel and notification several times a
    // second for the whole play session.
    // The event value is deliberately ignored: mpv's end-of-file
    // playing=false can arrive after the next track is already playing, and
    // acting on that stale value leaves the notification stuck on a Play
    // button. `_player.state` is current by the time the event is delivered.
    _player.stream.playing.listen((_) {
      _broadcast();
      _restartIdleStopTimer(playing: playing);
    });
    _player.stream.buffering.listen((_) => _broadcast());
    _player.stream.duration.listen((duration) {
      final item = mediaItem.value;
      if (item != null && duration > Duration.zero) {
        mediaItem.add(item.copyWith(duration: duration));
      }
    });
    _player.stream.playlist.listen((playlist) async {
      final next = _stagedNext;
      if (_opening ||
          next == null ||
          playlist.index != 1 ||
          playlist.medias.length < 2 ||
          playlist.medias[1].uri != _stagedUri) {
        return;
      }
      _stagedNext = null;
      _gaplessAdvancing = true;
      try {
        _publishTrack(next);
        unawaited(_watchForLoadFailure(next, _loadGeneration));
        await _player.remove(0);
        await onGaplessAdvanced?.call(next);
        if (_desiredRate != 1) await _player.setRate(_desiredRate);
        _broadcast();
      } finally {
        _gaplessAdvancing = false;
      }
    });
    _player.stream.completed.listen((completed) async {
      // eof-reached can briefly fire during a native playlist transition.
      // The staged successor owns that boundary; Dart must never advance it twice.
      if (!completed || _opening || _gaplessAdvancing || _stagedNext != null) {
        return;
      }
      final native = _native;
      if (native != null && await native.getProperty('eof-reached') != 'yes') {
        return;
      }
      if (_opening || _gaplessAdvancing || _stagedNext != null) return;
      await onCompleted?.call();
    });
  }

  /// audio_service's MediaControl.stop draws a filled square; the media
  /// notification convention is a close (X) affordance.
  static const _closeControl = MediaControl(
    androidIcon: 'drawable/ic_notification_close',
    label: 'Close',
    action: MediaAction.stop,
  );

  void _broadcast() {
    final isPlaying = playing;
    if (_stopped && !isPlaying) return;
    playbackState.add(
      playbackState.value.copyWith(
        controls: [
          MediaControl.skipToPrevious,
          if (isPlaying) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
          _closeControl,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        // "Loading" also stops Android counting the position forward while
        // there is nothing to hear yet.
        processingState: _opening
            ? AudioProcessingState.loading
            : _player.state.buffering
            ? AudioProcessingState.buffering
            : AudioProcessingState.ready,
        playing: isPlaying,
        updatePosition: position,
        speed: _player.state.rate,
      ),
    );
  }

  /// Load [track] into the player and publish it to the media notification.
  ///
  /// Never throws, and returns whether this is still the load that counts:
  /// false when another overtook it or it failed ([onLoadFailed] has the
  /// details). Play and pause while it runs take effect once it is done.
  Future<bool> loadTrack(
    Track track, {
    bool autoPlay = true,
    Duration startAt = Duration.zero,
  }) async {
    final load = ++_loadGeneration;
    _command++;
    _fadeToken++;
    _wantsToPlay = autoPlay;
    _opening = true;
    _startAt = startAt;
    _loadFailed = false;
    _fadingOut = false;
    _stopped = false;
    _setPreparing(null);
    _publishTrack(track);
    _broadcast();
    // Whatever is being rendered is no longer needed — unless it is the
    // successor, for this very track.
    if (_stagingId != track.id) unawaited(_cancelRenders());

    try {
      await _player.pause();
      await _gaplessWork;
      if (load != _loadGeneration) return false;
      _stagedNext = null;
      _stagedUri = null;

      // A copy can take minutes. Drop the previous file first, or it would
      // still be what plays, under this track's name.
      if (_copyFor(track, _audioSettings) != null) await _player.stop();
      final source = await _audioSource(track, report: true);
      if (source == null || load != _loadGeneration) return false;

      final bypassEq =
          source.fellBack && _isWav(track);
      if (bypassEq != _eqBypassed) {
        _eqBypassed = bypassEq;
        await _applyFilterChain();
      }
      await _native?.setProperty('ad-lavc-o', 'request_sample_fmt=s32p');
      if (load != _loadGeneration) return false;
      await _player.open(Media(source.uri), play: false);
      if (load != _loadGeneration) return false;
      unawaited(_watchForLoadFailure(track, load));

      await _seekToStart(load);
      if (load != _loadGeneration) return false;
      if (_desiredRate != 1.0) await _player.setRate(_desiredRate);
      await applyCalculatedGain(track);
    } catch (e, s) {
      LocalLog.record(e, s);
      if (load == _loadGeneration) {
        _opening = false;
        await _reportLoadFailure(track);
      }
      return false;
    } finally {
      if (load == _loadGeneration) _opening = false;
    }
    if (load != _loadGeneration || _loadFailed) return false;

    if (_wantsToPlay) {
      await _resumePlayback();
    } else {
      _broadcast();
    }
    return load == _loadGeneration;
  }

  /// Applies [_startAt], which seeking can still change while the file loads.
  ///
  /// mpv refuses to seek before it knows the length, and that arrives some
  /// time after `open` returns. A start at the very end (the app closed as the
  /// track finished) would park mpv there, where play does nothing, so that
  /// one starts over instead.
  Future<void> _seekToStart(int load) async {
    if (_startAt <= Duration.zero) return;
    var duration = _player.state.duration;
    if (duration <= Duration.zero) {
      duration = await _player.stream.duration
          .firstWhere((d) => d > Duration.zero)
          .timeout(const Duration(seconds: 3), onTimeout: () => Duration.zero);
    }
    if (load != _loadGeneration || duration <= Duration.zero) return;
    if (_startAt < duration - const Duration(seconds: 1)) {
      await _player.seek(_startAt);
    }
  }

  /// Notices when mpv gave up on the file it was handed.
  ///
  /// media_kit reports neither completion nor failure for a file that cannot
  /// be opened: the player just stays "buffering", and the queue with it. Its
  /// error stream is no help on its own, since it also carries errors that do
  /// not stop playback. What is certain is mpv going back to idle — with
  /// keep-open it never does that after a file that did play. Idle has to
  /// persist, because it is also the state just before a file starts opening.
  Future<void> _watchForLoadFailure(Track track, int load) async {
    final native = _native;
    if (native == null) return;
    var idle = 0;
    for (var i = 0; i < 40 && idle < 4; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (load != _loadGeneration || _currentTrack?.id != track.id) return;
      // mpv is meant to be idle while a processed copy is being made.
      if (_opening) {
        idle = 0;
        continue;
      }
      try {
        if (await native.getProperty('idle-active') == 'yes') {
          idle++;
        } else {
          idle = 0;
          // A length means the file really opened.
          if ((await native.getProperty('duration')).isNotEmpty) return;
        }
      } catch (_) {
        return;
      }
    }
    if (idle < 4 || load != _loadGeneration) return;
    if (_currentTrack?.id != track.id || _stopped) return;
    await _reportLoadFailure(track);
  }

  Future<void> _reportLoadFailure(Track track) async {
    if (_loadFailed) return;
    final load = _loadGeneration;
    final wanted = _wantsToPlay;
    _loadFailed = true;
    _wantsToPlay = false;
    _command++;
    LocalLog.record('Could not play ${track.filePath}');
    try {
      // Also clears the "buffering" mpv left behind.
      await _player.stop();
    } catch (e, s) {
      LocalLog.record(e, s);
    }
    if (load != _loadGeneration) return;
    _broadcast();
    await onLoadFailed?.call(track, wanted);
  }

  /// Let go of the current track: the one that was playing was removed and
  /// nothing is left to play.
  Future<void> unload() async {
    _loadGeneration++;
    _opening = false;
    _loadFailed = false;
    _currentTrack = null;
    _stagedNext = null;
    _stagedUri = null;
    _setPreparing(null);
    unawaited(_cancelRenders());
    await stop();
    await _player.stop();
    mediaItem.add(null);
  }

  Future<void> applyCalculatedGain(Track track) async {
    final native = _native;
    if (native == null) return;
    // mpv applies embedded ReplayGain itself; calculated fallback is for files without tags.
    double? value;
    if (_audioSettings?.replayGain != ReplayGainMode.off) {
      value = track.replayGainDb;
      // Derived lossless files have no source tags; retain their normalization.
      if (_copyFor(track, _audioSettings) != null) {
        final input = (
          track.filePath,
          _audioSettings?.replayGain == ReplayGainMode.album,
        );
        value = await Isolate.run(() => _readEmbeddedGain(input)) ?? value;
      }
    }
    await native.setProperty('replaygain-fallback', (value ?? 0).toString());
  }

  Future<bool> activateSession() async {
    return await _session?.setActive(true) ?? true;
  }

  /// Start audio without treating it as user activity — auto-advance to the
  /// next track and resume-after-interruption both land here.
  ///
  /// Playback starts silent and ramps up: mpv resumes mid-waveform, which
  /// clicks on anything with low-frequency content. Resuming out of a fade
  /// picks the volume up where that fade left it.
  Future<void> _resumePlayback() async {
    _wantsToPlay = true;
    _stopped = false;
    if (_opening) {
      _broadcast();
      return;
    }
    final failed = _currentTrack;
    if (_loadFailed && failed != null) {
      await loadTrack(failed);
      return;
    }

    // It ran out while paused, and an interruption ending is no user activity
    // to start it again.
    if (_inactivityTimer == null) _restartInactivityTimer();

    final command = ++_command;
    final wasFadingOut = _fadingOut;
    _fadingOut = false;
    if (wasFadingOut) _broadcast();
    await activateSession();
    if (command != _command) return;
    // mpv runs with keep-open: a file left at its very end stays parked
    // there, and unpausing it plays nothing. Start the track over instead.
    if (await _parkedAtEnd()) await _player.seek(Duration.zero);
    if (command != _command) return;

    // Already sounding, whether fading out or just told to play twice: carry
    // on from there rather than dropping to silence first.
    final from = _player.state.playing ? _player.state.volume : 0.0;
    if (_fadeOnPause) {
      _fadeToken++;
      await _player.setVolume(from);
      await _player.play();
      if (command != _command) return;
      await _ramp(from: from, to: _level);
    } else {
      await _player.play();
      if (wasFadingOut && command == _command) {
        _fadeToken++;
        await _player.setVolume(_level);
      }
    }
  }

  /// True when mpv sits at end-of-file without media_kit having reported
  /// completion — e.g. a seek to the end while paused. (A reported completion
  /// is already handled by `Player.play`.)
  Future<bool> _parkedAtEnd() async {
    if (_player.state.completed) return false;
    final native = _native;
    if (native == null) return false;
    try {
      return await native.getProperty('eof-reached') == 'yes';
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> play() async {
    noteUserActivity();
    _playingBeforeInterruption = false;
    // Asking for music takes the audio focus back from whoever ducked it.
    await _setDucked(false);
    await _resumePlayback();
  }

  @override
  Future<void> pause() async {
    noteUserActivity();
    // Pausing during a call must not end in music when the call does.
    _playingBeforeInterruption = false;
    _wantsToPlay = false;
    final command = ++_command;
    if (_opening) {
      _broadcast();
      return;
    }
    if (_fadeOnPause && _player.state.playing) {
      _fadingOut = true;
      _broadcast();
      await _ramp(from: _player.state.volume, to: 0);
      // Anything pressed during the fade decides instead.
      if (command != _command) return;
    } else {
      _fadeToken++;
    }
    await _player.pause();
    if (command != _command) return;
    _fadingOut = false;
    // Back to the real level while silent, so anything reading the volume
    // (or a resume that skips the ramp) sees the level the user chose.
    await _player.setVolume(_level);
    _broadcast();
    _restartIdleStopTimer(playing: false);
  }

  @override
  Future<void> seek(Duration position) async {
    noteUserActivity();
    if (_opening) {
      // Nothing to seek in yet; start there instead.
      _startAt = position;
      return;
    }
    await _player.seek(position);
    // Position broadcasts are event-driven, so push the new anchor point.
    _broadcast();
  }

  @override
  Future<void> stop() async {
    _idleStopTimer?.cancel();
    _idleStopTimer = null;
    _inactivityTimer?.cancel();
    _inactivityTimer = null;
    _command++;
    _fadeToken++;
    _wantsToPlay = false;
    _fadingOut = false;
    _playingBeforeInterruption = false;
    _ducked = false;
    _stopped = true;
    await _player.pause();
    await _player.setVolume(_level);
    playbackState.add(
      playbackState.value.copyWith(
        processingState: AudioProcessingState.idle,
        playing: false,
      ),
    );
    await super.stop();
  }

  @override
  Future<void> skipToNext() async {
    noteUserActivity();
    await onSkipToNext?.call();
  }

  @override
  Future<void> skipToPrevious() async {
    noteUserActivity();
    await onSkipToPrevious?.call();
  }

  Future<void> setVolume(double volume) {
    _userVolume = volume;
    // Cancels a ramp in flight, which would otherwise overwrite this.
    _fadeToken++;
    return _player.setVolume(_level);
  }

  /// The level playback returns to, not necessarily what mpv is playing at
  /// this instant — see [_userVolume].
  double get volume => _userVolume;

  /// Playback speed. The filter chain is rebuilt *before* the speed changes
  /// so the time-stretcher is already in place — otherwise the first frames
  /// come out pitch-shifted. Broadcast so the notification's position
  /// extrapolation stays in step with the audio.
  Future<void> setRate(double rate) async {
    _desiredRate = rate;
    await _applyFilterChain();
    await _player.setRate(rate);
    _broadcast();
  }

  double get rate => _player.state.rate;

  /// Remembered so it can be re-applied after every [loadTrack] — mpv resets
  /// speed when a new file is opened.
  double _desiredRate = 1.0;

  // -------------------------------------------------------------------------
  // mpv-level audio processing
  // -------------------------------------------------------------------------
  //
  // media_kit doesn't expose the Android audio session id, so the platform
  // AudioEffect API (Equalizer/BassBoost) isn't reachable. Instead these drive
  // libmpv's own filter chain and ReplayGain support, which also keeps the
  // behaviour identical across platforms.

  NativePlayer? get _native {
    final platform = _player.platform;
    return platform is NativePlayer ? platform : null;
  }

  /// Last settings seen, so the chain can be rebuilt on a speed change
  /// without the settings controller being involved.
  AppSettings? _audioSettings;

  /// Time-stretch filter, tuned for music rather than mpv's speech-oriented
  /// defaults, most preferred first.
  ///
  /// mpv's automatic pitch correction inserts plain `scaletempo` with a 60 ms
  /// stride, which chorus/warbles audibly on music at any speed off 1.0.
  /// `scaletempo2` is the WSOLA implementation Chromium uses for the same job
  /// and is transparent by comparison; a longer analysis window than its
  /// 12 ms default suits sustained musical tones. The legacy filter is kept
  /// as a fallback with a much shorter stride and heavy overlap, which is the
  /// usual fix for its warbling.
  static const _stretchFilters = <String>[
    'scaletempo2=search-interval=30:window-size=20',
    'scaletempo=stride=28:overlap=0.9:search=20',
  ];

  String? _stretchFilter;
  bool _stretchProbed = false;

  /// Finds a stretch filter this libmpv build actually has. [NativePlayer]'s
  /// `setProperty` discards libmpv's return code, so the only way to know an
  /// `af` string was accepted is to read the chain back — mpv rejects the
  /// whole list if one filter is unknown and leaves the previous one in place.
  Future<void> _probeStretchFilter(NativePlayer native) async {
    if (_stretchProbed) return;
    _stretchProbed = true;

    for (final filter in _stretchFilters) {
      final name = filter.split('=').first;
      try {
        await native.setProperty('af', filter);
        if ((await native.getProperty('af')).contains(name)) {
          _stretchFilter = filter;
          // Exactly one stretcher in the chain: mpv would otherwise insert
          // its own on top of ours and the two would fight over the speed.
          await native.setProperty('audio-pitch-correction', 'no');
          debugPrint('[electrowave] time-stretch filter: $filter');
          return;
        }
      } catch (_) {
        // Try the next candidate.
      }
    }

    // Nothing usable — leave mpv to do its own (worse) correction.
    debugPrint('[electrowave] no time-stretch filter available in this libmpv');
    try {
      await native.setProperty('audio-pitch-correction', 'yes');
    } catch (_) {}
  }

  /// Rebuild the `af` chain: the EQ bands, then the time-stretcher (only off
  /// 1.0×, so normal-speed playback is bit-for-bit untouched). An empty chain
  /// clears all filters, so a disabled/flat EQ costs nothing.
  ///
  /// The order is load-bearing. `equalizer` is a libavfilter filter, reached
  /// through mpv's lavfi bridge; `scaletempo2` is native. Feeding the bridge
  /// from scaletempo2 makes it reject every frame —
  ///
  ///   ffmpeg: mpv_src_default_in: Layout indicates a different number of
  ///           channels than actually present
  ///   lavfi: could not pass frame to filter
  ///
  /// — which kills the audio chain: the file reports end-of-file immediately,
  /// so the queue advances track after track in silence. Decoder frames carry
  /// a layout the bridge accepts, so the EQ has to come first.
  Future<void> _applyFilterChain() async {
    final native = _native;
    if (native == null) return;
    await _probeStretchFilter(native);

    final settings = _audioSettings;
    final filters = <String>[];
    // Preserve decoder channel layouts: EQ must precede mpv format conversion.

    if (settings != null && settings.eqEnabled && !_eqBypassed) {
      for (var i = 0; i < kEqBandFrequencies.length; i++) {
        final gain = i < settings.eqGainsDb.length
            ? settings.eqGainsDb[i]
            : 0.0;
        // Skip inaudible bands to keep the chain short.
        if (gain.abs() < 0.1) continue;
        filters.add(
          'equalizer=f=${kEqBandFrequencies[i]}:t=o:w=1'
          ':g=${gain.toStringAsFixed(1)}',
        );
      }
    }

    // No filter for skipping silence here: this libmpv is built without
    // `silenceremove`, and one unknown filter makes mpv refuse the whole
    // chain, EQ and speed included. See [copyNeeded].

    if (settings?.mono == true) {
      filters.add('format=channels=mono');
    }
    if (_desiredRate != 1.0 && _stretchFilter != null) {
      filters.add(_stretchFilter!);
    }

    try {
      await native.setProperty('af', filters.join(','));
    } catch (_) {
      // An unsupported filter must not take playback down.
    }
  }

  /// Apply EQ, skip-silence, fades and ReplayGain from [settings].
  Future<void> applyAudioSettings(AppSettings settings) async {
    final previous = _audioSettings;
    bool needsOtherSource(Track? track) =>
        track != null &&
        _copyFor(track, previous) != _copyFor(track, settings);

    final track = _currentTrack;
    // Only when this file needs a different copy. Everything else, EQ on an
    // MP3 included, is a change to the filter chain of the running file.
    final reload = !_loadFailed && needsOtherSource(track);
    final restage = !reload && needsOtherSource(_stagedNext);
    final load = _loadGeneration;
    final resumeAt = position;
    final resume = playing;

    _audioSettings = settings;
    _fadeOnPause = settings.fadeOnPause;
    final native = _native;
    if (native == null) return;

    if (reload) {
      // Hold off end-of-file handling first: the new chain may not be able to
      // run on the old source, which ends the file on the spot.
      _wantsToPlay = resume;
      _startAt = resumeAt;
      _opening = true;
      await _player.pause();
    }
    await _applyFilterChain();
    final current = _currentTrack;
    if (reload) {
      // Read back rather than reused: a press or a seek may have come in
      // since. A newer load has already picked up the new settings.
      if (load == _loadGeneration && current != null) {
        await loadTrack(current, autoPlay: _wantsToPlay, startAt: _startAt);
      }
    } else if (restage) {
      final next = _stagedNext;
      await prepareNext(null);
      await prepareNext(next);
    }
    if (_currentTrack != null) await applyCalculatedGain(_currentTrack!);
    await native.setProperty(
      'gapless-audio',
      settings.gapless ? 'yes' : 'weak',
    );
    try {
      await native.setProperty('replaygain', switch (settings.replayGain) {
        ReplayGainMode.off => 'no',
        ReplayGainMode.track => 'track',
        ReplayGainMode.album => 'album',
      });
    } catch (_) {
      // An unsupported property must not take playback down.
    }
  }

  /// The position in the current track. While that is still loading, where it
  /// is going to start.
  Duration get position => _opening ? _startAt : _player.state.position;

  /// Whether playback is on, as far as anyone else is concerned. See
  /// [_wantsToPlay] for loading and [_fadingOut] for pausing.
  bool get playing =>
      _opening ? _wantsToPlay : _player.state.playing && !_fadingOut;

  Future<void> dispose() async {
    _fadeToken++;
    _opening = true;
    _stagedNext = null;
    onCompleted = null;
    onGaplessAdvanced = null;
    onLoadFailed = null;
    onNotice = null;
    _loadGeneration++;
    _command++;
    _idleStopTimer?.cancel();
    _inactivityTimer?.cancel();
    await _cancelRenders();
    await _gaplessWork;
    await _preparing.close();
    await MpvOrphan.forget();
    await _player.dispose();
  }
}

/// Missing-file guard: returns true when the track's file still exists.
Future<bool> trackFileExists(Track track) => File(track.filePath).exists();
