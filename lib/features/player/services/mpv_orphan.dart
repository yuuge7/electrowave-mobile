import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/services/local_log.dart';

/// Cleans up the mpv core of a Flutter engine that is gone.
///
/// audio_service destroys the engine once the activity is closed and nothing
/// is playing, but Android usually keeps the process. Dart gets no chance to
/// dispose of the player, so its mpv core lives on — one more for every time
/// the app is reopened — and still holds a callback into the dead isolate.
/// The next event it raises jumps to freed memory. In debug builds media_kit
/// raises one itself on the next start, and the app crashes.
///
/// Keeping the engine alive instead is not an option: audio_service only lets
/// go of its wake lock when its service is destroyed, and that is also what
/// destroys the engine.
///
/// So each engine leaves its core's address in a file, and the next one in the
/// same process cleans up. An address means nothing in another process, which
/// is why ElectrowaveApplication deletes the file before anything else runs;
/// the process id in it is a second check.
class MpvOrphan {
  static Future<File> _marker() async =>
      File('${(await getApplicationSupportDirectory()).path}/mpv-handle');

  static Future<void> remember(Player player) async {
    if (!Platform.isAndroid) return;
    try {
      final address = await player.handle;
      await (await _marker()).writeAsString('$pid:$address', flush: true);
    } catch (e, s) {
      LocalLog.record(e, s);
    }
  }

  static Future<void> forget() async {
    if (!Platform.isAndroid) return;
    try {
      await (await _marker()).delete();
    } on FileSystemException {
      // Never written.
    }
  }

  /// Must run before MediaKit.ensureInitialized, which is what sets off the
  /// stale callback in debug builds.
  static Future<void> cleanUp() async {
    if (!Platform.isAndroid) return;
    try {
      final marker = await _marker();
      if (!await marker.exists()) return;
      final address = addressFrom(await marker.readAsString(), pid);
      // Before touching the core, so it can never be destroyed twice.
      await marker.delete();
      if (address == null) return;

      DynamicLibrary.open('libmpv.so').lookupFunction<
        Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
        void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
      >('mpv_set_wakeup_callback')(
        Pointer.fromAddress(address),
        nullptr,
        nullptr,
      );
      // In debug builds media_kit keeps its own list and tells the core to
      // quit, so it has to stay valid. Now that is harmless.
      if (!kDebugMode) unawaited(_destroy(address));
    } catch (e, s) {
      LocalLog.record(e, s);
    }
  }

  /// Waits for the core to shut down, so not on the UI isolate.
  static Future<void> _destroy(int address) => Isolate.run(
    () =>
        DynamicLibrary.open('libmpv.so').lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('mpv_terminate_destroy')(Pointer.fromAddress(address)),
  );

  /// The address in [contents], unless another process wrote it.
  @visibleForTesting
  static int? addressFrom(String contents, int currentPid) {
    final parts = contents.trim().split(':');
    if (parts.length != 2 || int.tryParse(parts[0]) != currentPid) return null;
    final address = int.tryParse(parts[1]);
    return address == null || address == 0 ? null : address;
  }
}
