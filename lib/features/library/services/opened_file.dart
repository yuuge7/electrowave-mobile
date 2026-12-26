import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/database_provider.dart';
import '../../../core/services/local_log.dart';
import '../../player/providers/player_providers.dart';
import '../providers/library_providers.dart';
import 'permission_service.dart';

final openedFileProvider = Provider<OpenedFile>(OpenedFile.new);

/// Plays the audio file another app asked Electrowave to open
/// (OpenAudio.kt). Playback works on library tracks, so a file the library
/// does not have yet is added to it first.
class OpenedFile {
  OpenedFile(this._ref);

  final Ref _ref;
  static const _channel = MethodChannel('electrowave/platform');

  /// Does nothing unless a file is waiting to be opened.
  Future<void> handle() async {
    try {
      if (await _channel.invokeMethod<bool>('hasOpened') != true) return;
      final access = await _ref
          .read(permissionServiceProvider)
          .requestAudioAccess();
      // Taken even when denied, so it does not start playing later on.
      final path = await _channel.invokeMethod<String>('takeOpened');
      if (access != AudioPermissionResult.granted) {
        _notify('Allow access to your music to open audio files');
      } else if (path == null) {
        _notify('Save this file to your phone first, then open it');
      } else {
        await play(path);
      }
    } catch (e, s) {
      LocalLog.record(e, s);
      _notify('Can’t open this file');
    }
  }

  Future<void> play(String path) async {
    final db = _ref.read(databaseProvider);
    var track = await db.trackByPath(path);
    if (track == null || track.isDeleted) {
      // Throws when unreadable, which importing mistakes for "no tags".
      await (await File(path).open()).close();
      final id = await _ref.read(libraryScannerProvider).importTrack(path);
      track = id == null ? null : await db.trackById(id);
    }
    if (track == null) {
      _notify('This audio format isn’t supported');
      return;
    }
    await _ref.read(playerControllerProvider.notifier).playFromList(track, [
      track,
    ], 'Opened file');
  }

  void _notify(String message) =>
      _ref.read(playerMessageProvider.notifier).state = message;
}
