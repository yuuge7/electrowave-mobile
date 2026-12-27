import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../../../core/database/database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/services/local_log.dart';
import '../services/library_scanner.dart';
import '../services/library_preferences.dart';
import 'package:path/path.dart' as p;
import 'dart:io';
import '../services/permission_service.dart';
import '../services/tag_writer.dart';

final permissionServiceProvider = Provider<PermissionService>(
  (ref) => PermissionService(),
);

final libraryScannerProvider = Provider<LibraryScanner>(
  (ref) => LibraryScanner(ref.watch(databaseProvider)),
);

final tagWriterProvider = Provider<TagWriter>(
  (ref) => TagWriter(ref.watch(databaseProvider)),
);

/// Raw text in the search field, written on every keystroke. The field itself
/// watches this, so it is the only place the query string lives — there is no
/// separate `TextEditingController` state to keep in sync.
final librarySearchInputProvider = StateProvider<String>((ref) => '');

/// Debounced view of [librarySearchInputProvider]: the string actually handed
/// to the database.
///
/// The library query is `title LIKE '%x%' OR artist LIKE '%x%' OR album LIKE
/// '%x%'`. A leading wildcard cannot use an index, so every one of those is a
/// full table scan — running one per keystroke means typing an eight-letter
/// artist name scans the whole library eight times.
final librarySearchProvider = NotifierProvider<LibrarySearchQuery, String>(
  LibrarySearchQuery.new,
);

class LibrarySearchQuery extends Notifier<String> {
  static const _debounce = Duration(milliseconds: 250);

  Timer? _timer;

  @override
  String build() {
    ref.listen(librarySearchInputProvider, (_, input) {
      _timer?.cancel();
      // Clearing the field restores the full list and costs nothing, so it
      // should feel instant; only typing waits for the pause.
      if (input.isEmpty) {
        state = '';
        return;
      }
      _timer = Timer(_debounce, () => state = input);
    });
    ref.onDispose(() => _timer?.cancel());
    return ref.read(librarySearchInputProvider);
  }
}

final librarySortProvider = StateProvider<LibrarySort>(
  (ref) => LibrarySort.title,
);

final libraryTracksProvider = StreamProvider<List<Track>>((ref) {
  final db = ref.watch(databaseProvider);
  final search = ref.watch(librarySearchProvider);
  final sort = ref.watch(librarySortProvider);
  return db.watchLibrary(
    search: search,
    sort: sort,
    descending: ref.watch(libraryDescendingProvider),
  );
});

final librarySelectionProvider = StateProvider<Set<int>>((ref) => {});
final libraryDescendingProvider = StateProvider<bool>((ref) => false);
final libraryFoldersProvider = StateProvider<List<String>>((ref) => []);
final libraryPreferencesProvider = FutureProvider<void>((ref) async {
  final saved = await LibraryPreferences.load();
  ref.read(librarySortProvider.notifier).state = saved.sort;
  ref.read(libraryDescendingProvider.notifier).state = saved.descending;
  ref.read(libraryFoldersProvider.notifier).state = saved.folders;
  void persist() => unawaited(
    LibraryPreferences(
      folders: ref.read(libraryFoldersProvider),
      sort: ref.read(librarySortProvider),
      descending: ref.read(libraryDescendingProvider),
    ).save(),
  );
  ref.listen(librarySortProvider, (_, _) => persist());
  ref.listen(libraryDescendingProvider, (_, _) => persist());
  ref.listen(libraryFoldersProvider, (_, _) => persist());
});

/// Corrects rows older versions imported wrongly, in the background and once
/// per row — see [LibraryScanner.repairLegacyTracks]. Nothing waits for it.
final libraryRepairProvider = FutureProvider<void>((ref) async {
  try {
    final pending = await ref.read(databaseProvider).tracksNeedingRepair();
    if (pending.isEmpty) return;
    // Every file would fail one by one; try again on a launch that has it.
    if (!await ref.read(permissionServiceProvider).hasAudioAccess()) return;
    final scanner = ref.read(libraryScannerProvider);
    for (var start = 0; start < pending.length; start += 25) {
      if (!ref.mounted) return;
      await scanner.repairLegacyTracks(pending.skip(start).take(25).toList());
    }
  } catch (e, s) {
    LocalLog.record(e, s);
  }
});

/// Remembers the last scanned folder so Settings can offer "re-scan".
final lastScannedFolderProvider = StateProvider<String?>((ref) => null);

// ---------------------------------------------------------------------------
// Scanning
// ---------------------------------------------------------------------------

class ScanState {
  const ScanState({
    this.running = false,
    this.total = 0,
    this.processed = 0,
    this.failed = 0,
    this.message,
    this.folder,
    this.cancelled = false,
    this.skipped = 0,
  });

  final bool running;
  final String? folder;
  final bool cancelled;
  final int skipped;
  final int total;
  final int processed;
  final int failed;

  /// One-shot result message shown after a scan completes.
  final String? message;

  ScanState copyWith({
    bool? running,
    int? total,
    int? processed,
    int? failed,
    String? message,
    bool clearMessage = false,
    String? folder,
    bool? cancelled,
    int? skipped,
  }) {
    return ScanState(
      folder: folder ?? this.folder,
      cancelled: cancelled ?? this.cancelled,
      skipped: skipped ?? this.skipped,
      running: running ?? this.running,
      total: total ?? this.total,
      processed: processed ?? this.processed,
      failed: failed ?? this.failed,
      message: clearMessage ? null : (message ?? this.message),
    );
  }
}

final scanControllerProvider = NotifierProvider<ScanController, ScanState>(
  ScanController.new,
);

class ScanController extends Notifier<ScanState> {
  @override
  ScanState build() => const ScanState();

  bool _cancelled = false;
  void cancel() {
    _cancelled = true;
    state = state.copyWith(cancelled: true);
  }

  void forgetFolder(String folder) {
    ref.read(libraryFoldersProvider.notifier).state = [
      ...ref.read(libraryFoldersProvider),
    ]..remove(folder);
  }

  /// Returns false when permission was denied (UI should show the explainer).
  Future<bool> rescanAll() async {
    final permission = await _permissions.requestAudioAccess();
    if (permission != AudioPermissionResult.granted) return false;
    await scanFolders(ref.read(libraryFoldersProvider));
    return true;
  }

  PermissionService get _permissions => ref.read(permissionServiceProvider);
  LibraryScanner get _scanner => ref.read(libraryScannerProvider);

  void clearMessage() => state = state.copyWith(clearMessage: true);

  /// Returns false when permission was denied (UI should show the explainer).
  Future<bool> pickAndScanFolder() async {
    if (_busy()) return true;
    final permission = await _permissions.requestAudioAccess();
    if (permission != AudioPermissionResult.granted) return false;

    final folder = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Choose your music folder',
    );
    if (folder == null) return true; // user cancelled
    if (folder == '/') {
      // What the picker makes of a place that is not a folder on this phone,
      // such as a cloud drive.
      state = state.copyWith(message: 'Choose a folder stored on this phone');
      return true;
    }
    ref.read(lastScannedFolderProvider.notifier).state = folder;
    ref.read(libraryFoldersProvider.notifier).state = {
      ...ref.read(libraryFoldersProvider),
      folder,
    }.toList();
    await scanFolder(folder);
    return true;
  }

  Future<bool> pickAndScanFiles() async {
    if (_busy()) return true;
    final permission = await _permissions.requestAudioAccess();
    if (permission != AudioPermissionResult.granted) return false;

    final result = await FilePicker.platform.pickFiles(
      dialogTitle: 'Choose audio files',
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: [
        for (final e in kAudioExtensions) e.replaceFirst('.', ''),
      ],
    );
    if (result == null) return true; // user cancelled
    try {
      final picked = await _originalPaths(result.files);
      if (_busy()) return true;
      if (picked.paths.isEmpty) {
        state = const ScanState(
          message: 'Only files stored on this phone can be added',
        );
        return true;
      }
      await _runScan(picked.paths, elsewhere: picked.elsewhere);
    } catch (e) {
      // Left running, the scan would block every later one.
      state = ScanState(message: 'Scan failed: $e');
    }
    return true;
  }

  /// Tells the user when a scan cannot start because another one is running.
  bool _busy() {
    if (state.running) {
      state = state.copyWith(message: 'A scan is already running');
    }
    return state.running;
  }

  static const _platform = MethodChannel('electrowave/platform');

  /// Where the picked files really are. On Android the picker hands out copies
  /// it made in the cache, which the system deletes when space runs low, so a
  /// library built on those would lose its songs. [elsewhere] counts files
  /// that have no place on this phone, such as those on a cloud drive.
  Future<({List<String> paths, int elsewhere})> _originalPaths(
    List<PlatformFile> files,
  ) async {
    if (!Platform.isAndroid) {
      return (paths: [for (final f in files) ?f.path], elsewhere: 0);
    }
    final found = await _platform.invokeListMethod<String?>('pathsOf', {
      'uris': [for (final f in files) f.identifier ?? ''],
    });
    for (final file in files) {
      final copy = file.path;
      if (copy == null || !p.split(copy).contains('file_picker')) continue;
      try {
        await File(copy).parent.delete(recursive: true);
      } on FileSystemException {
        // Only a leftover in the cache.
      }
    }
    final paths = [...?found?.nonNulls];
    return (paths: paths, elsewhere: files.length - paths.length);
  }

  Future<void> scanFolder(String folder) => scanFolders([folder]);

  Future<void> scanFolders(List<String> folders) async {
    if (state.running) return;
    _cancelled = false;
    state = const ScanState(running: true);
    try {
      final files = <String>{};
      final unreadable = <String>{};
      for (final folder in folders) {
        if (_cancelled) break;
        state = state.copyWith(folder: folder);
        files.addAll(
          await _scanner.collectAudioFiles(
            folder,
            cancelled: () => _cancelled,
            onUnreadable: () => unreadable.add(folder),
          ),
        );
      }
      if (unreadable.isNotEmpty && unreadable.length == folders.length) {
        state = ScanState(message: _unreadableMessage(unreadable));
        return;
      }
      await _runScan(
        files.toList(),
        preCollected: true,
        unreadable: unreadable,
      );
    } catch (e) {
      state = ScanState(message: 'Scan failed: $e');
    }
  }

  static String _unreadableMessage(Set<String> folders) => folders.length == 1
      ? 'Can’t read the folder “${p.basename(folders.single)}”'
      : 'Can’t read ${folders.length} folders';

  Future<void> _runScan(
    List<String> files, {
    bool preCollected = false,
    Set<String> unreadable = const {},
    int elsewhere = 0,
  }) async {
    if (!preCollected && state.running) return;
    if (!preCollected) _cancelled = false;
    state = ScanState(running: true, total: files.length);
    var processed = 0, failed = 0, skipped = 0;
    // Cache the fingerprint index once, rather than one query per unchanged file.
    final tracks = await ref
        .read(databaseProvider)
        .select(ref.read(databaseProvider).tracks)
        .get();
    final fingerprints = {for (final t in tracks) t.filePath: t};
    _scanner.clearCaches();
    for (final file in files) {
      if (_cancelled) break;
      try {
        final stat = await File(file).stat();
        final old = fingerprints[file];
        if (old != null &&
            old.fileSize == stat.size &&
            // Negative: imported by an older version, not checked since.
            old.fileModifiedMs.abs() == stat.modified.millisecondsSinceEpoch) {
          if (old.fileModifiedMs < 0) await _scanner.repairLegacyTracks([old]);
          skipped++;
        } else if (!await _scanner.importFile(file)) {
          failed++;
        }
      } catch (_) {
        failed++;
      }
      processed++;
      if (processed % 5 == 0 || processed == files.length) {
        state = state.copyWith(
          processed: processed,
          failed: failed,
          skipped: skipped,
          folder: p.dirname(file),
        );
        await Future<void>.delayed(Duration.zero);
      }
    }
    state = ScanState(
      total: files.length,
      processed: processed,
      failed: failed,
      skipped: skipped,
      cancelled: _cancelled,
      message:
          '${_cancelled ? 'Cancelled after' : 'Scanned'} $processed files ($skipped unchanged${failed > 0 ? ', $failed failed' : ''})'
          '${unreadable.isEmpty ? '' : '. ${_unreadableMessage(unreadable)}'}'
          '${elsewhere == 0 ? '' : '. $elsewhere not stored on this phone'}',
    );
  }
}
