import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:electrowave_mobile/core/database/database.dart';
import 'package:electrowave_mobile/core/database/database_provider.dart';
import 'package:electrowave_mobile/core/theme/theme.dart';
import 'package:electrowave_mobile/features/library/providers/library_providers.dart';
import 'package:electrowave_mobile/features/library/services/library_scanner.dart';
import 'package:electrowave_mobile/features/playlists/models/smart_playlist.dart';
import 'package:electrowave_mobile/features/playlists/services/playlist_file_service.dart';
import 'package:electrowave_mobile/features/playlists/services/smart_playlist_query.dart';
import 'package:electrowave_mobile/features/playlists/views/smart_playlist_editor_screen.dart';
import 'package:electrowave_mobile/features/stats/providers/year_review_providers.dart';
import 'package:electrowave_mobile/shared/widgets/art_thumb.dart';
import 'package:electrowave_mobile/shared/widgets/deck_nav_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late AppDatabase db;
  late Directory dir;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    dir = await Directory.systemTemp.createTemp('audit');
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  String at(String name) => p.join(dir.path, name);

  TracksCompanion entry(
    String path, {
    String title = 'Song',
    String artist = 'Artist',
    String album = 'Album',
    String? albumArtist,
  }) => TracksCompanion.insert(
    filePath: path,
    title: title,
    artist: artist,
    album: album,
    durationMs: 20000,
    albumArtist: Value(albumArtist),
  );

  Future<int> add(
    String path, {
    String title = 'Song',
    String artist = 'Artist',
    String album = 'Album',
    String? albumArtist,
  }) => db
      .into(db.tracks)
      .insert(
        entry(
          path,
          title: title,
          artist: artist,
          album: album,
          albumArtist: albumArtist,
        ),
      );

  group('scanning', () {
    test('a file name that merely ends the same is another song', () async {
      await db.upsertScannedTrack(entry(at('my song.mp3'), title: 'Mine'));
      final file = await File(at('song.mp3')).create();
      await db.upsertScannedTrack(entry(file.path, title: 'Other'));

      expect(await db.watchLibrary().first, hasLength(2));
    });

    test('a second copy does not bring a removed song back', () async {
      final first = await File(at('a.mp3')).create();
      final second = await File(at('b.mp3')).create();
      final id = await db.upsertScannedTrack(entry(first.path));
      await db.softDeleteTrack(id);

      expect(await db.upsertScannedTrack(entry(second.path)), id);
      expect(await db.watchLibrary().first, isEmpty);
    });

    test(
      'folding a visible copy into a removed one keeps it visible',
      () async {
        final removed = await add((await File(at('a.mp3')).create()).path);
        await add((await File(at('b.mp3')).create()).path);
        await db.softDeleteTrack(removed);

        await db.upsertScannedTrack(
          entry((await File(at('c.mp3')).create()).path),
        );

        expect(await db.watchLibrary().first, hasLength(1));
      },
    );

    test('an unreadable folder does not hide the ones after it', () async {
      var unreadable = false;
      final found = await IOOverrides.runZoned(
        () => LibraryScanner(
          db,
        ).collectAudioFiles('/music', onUnreadable: () => unreadable = true),
        createDirectory: (_) => _PartlyUnreadable(),
      );

      expect(found, ['/music/a.mp3', '/music/z.mp3']);
      expect(unreadable, isFalse);
    });

    test('a folder that cannot be listed is reported, not empty', () async {
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final scan = container.read(scanControllerProvider.notifier);
      String? message() => container.read(scanControllerProvider).message;

      await IOOverrides.runZoned(
        () => scan.scanFolder('/music'),
        createDirectory: (_) => _Unreadable(),
      );
      expect(message(), 'Can’t read the folder “music”');

      await scan.scanFolders([dir.path, at('gone')]);
      expect(
        message(),
        'Scanned 0 files (0 unchanged). Can’t read the folder “gone”',
      );

      await scan.scanFolder(dir.path);
      expect(message(), 'Scanned 0 files (0 unchanged)');
    });
  });

  group('albums and playlists', () {
    test('albums of an artist carry the key their links need', () async {
      await add('/a', album: 'Hits', albumArtist: 'Label');
      await add('/b', title: 'B', album: 'Hits');

      final albums = await db.watchArtistAlbums('Artist').first;

      expect(
        albums.map((a) => a.key),
        unorderedEquals([albumKey('Hits', 'Label'), 'Hits']),
      );
    });

    test('a playlist counts the tracks it shows', () async {
      final kept = await add('/a');
      final removed = await add('/b', title: 'B');
      await db.createPlaylistWithTracks('List', [kept, removed]);
      await db.createPlaylist('Empty');
      await db.softDeleteTrack(removed);

      final lists = await db.watchPlaylists().first;

      expect(
        {for (final l in lists) l.playlist.name: l.trackCount},
        {'List': 1, 'Empty': 0},
      );
    });

    test('a track deleted meanwhile does not fail the selection', () async {
      final kept = await add('/a');

      final id = await db.createPlaylistWithTracks('List', [kept, 999]);

      expect(await db.watchPlaylistTracks(id).first, hasLength(1));
    });

    test('% and _ are searched for literally', () async {
      await add('/a', artist: '100%', album: 'a_b');
      await add('/b', title: 'B', artist: '1000', album: 'axb');

      final artists = await db.watchArtists(search: '100%').first;
      final albums = await db.watchAlbums(search: 'a_b').first;

      expect(artists.map((a) => a.artist), ['100%']);
      expect(albums.map((a) => a.album), ['a_b']);
    });
  });

  group('smart rules', () {
    Future<List<String>> match(
      SmartField field,
      SmartOperator operator,
      String value,
    ) async {
      final tracks = await watchSmartPlaylistTracks(
        db,
        SmartPlaylistDefinition(
          rules: [SmartRule(field: field, operator: operator, value: value)],
        ),
      ).first;
      return [for (final track in tracks) track.artist];
    }

    setUp(() async {
      await add('/a', artist: 'Die Ärzte');
      await add('/b', title: 'B', artist: 'Other');
    });

    test('match names outside ASCII', () async {
      expect(
        await match(SmartField.artist, SmartOperator.equals, 'die Ärzte'),
        ['Die Ärzte'],
      );
    });

    test('take wildcards literally', () async {
      expect(
        await match(SmartField.artist, SmartOperator.contains, '%'),
        isEmpty,
      );
    });

    test('survive numbers nothing can hold', () async {
      for (final value in ['Infinity', '1e999', 'NaN']) {
        expect(
          await match(SmartField.playCount, SmartOperator.lessThan, value),
          hasLength(2),
        );
      }
      expect(
        await match(
          SmartField.dateAdded,
          SmartOperator.within,
          '999999999999999',
        ),
        hasLength(2),
      );
    });
  });

  group('playlist files', () {
    test('tell equal file names apart by their folders', () async {
      await add('/music/Album A/01.mp3', title: 'A');
      await add('/music/Album B/01.mp3', title: 'B');
      final tracks = await db.watchLibrary().first;

      Track? closest(String path) => PlaylistFileService.closest(path, tracks);

      expect(closest(r'D:\Music\Album B\01.mp3')?.title, 'B');
      expect(closest('Album A/01.mp3')?.title, 'A');
      expect(closest('01.mp3'), isNull);
    });

    test('are read as Latin-1 when they are not UTF-8', () {
      expect(PlaylistFileService.decode(latin1.encode('Ä.mp3')), 'Ä.mp3');
      expect(PlaylistFileService.decode(utf8.encode('Ä.mp3')), 'Ä.mp3');
    });

    test('keep a name written in another alphabet', () {
      expect(PlaylistFileService.fileNameFor('Музыка: 1/2'), 'Музыка_ 1_2');
      expect(PlaylistFileService.fileNameFor(' '), 'playlist');
    });
  });

  // Only bites in a time zone that changes its clocks, at most twice a year:
  // this covers a whole one.
  test('a streak survives the clocks changing', () {
    final shape = ListeningYearShape.from([
      for (var i = 0; i < 365; i++)
        DailyListening(day: DateTime(2026, 1, 1 + i), listenedMs: 1000),
    ]);

    expect(shape.longestStreak, 365);
  });

  testWidgets('removing a rule keeps the text of the others', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [databaseProvider.overrideWithValue(db)],
        child: MaterialApp(
          theme: ElectrowaveTheme.build(ElectrowaveTheme.darkScheme),
          home: const SmartPlaylistEditorScreen(),
        ),
      ),
    );
    await tester.pump();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('Add rule'));
      await tester.pump();
    }
    final values = find.byType(TextFormField);
    await tester.enterText(values.at(1), 'House');
    await tester.enterText(values.at(2), 'Techno');

    await tester.tap(find.byTooltip('Remove rule').at(1));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Techno'), findsOneWidget);
    expect(find.text('House'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a screen reader can change tabs', (tester) async {
    final semantics = tester.ensureSemantics();
    var selected = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ElectrowaveTheme.build(ElectrowaveTheme.darkScheme),
        home: Scaffold(
          bottomNavigationBar: DeckNavBar(
            selectedIndex: 0,
            onSelected: (index) => selected = index,
            destinations: const [
              DeckDestination(
                icon: Icons.home,
                selectedIcon: Icons.home,
                label: 'One',
              ),
              DeckDestination(
                icon: Icons.home,
                selectedIcon: Icons.home,
                label: 'Two',
              ),
            ],
          ),
        ),
      ),
    );

    tester.semantics.performAction(
      find.semantics.byLabel('Two'),
      SemanticsAction.tap,
    );

    expect(selected, 1);
    semantics.dispose();
  });

  testWidgets('an emoji name keeps its whole emoji', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: GeneratedTile(seed: '🎧 🎸')),
    );

    expect(find.text('🎧🎸'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

/// Lists two files with an unreadable folder between them, as Android does
/// for folders that belong to another app.
class _PartlyUnreadable extends Fake implements Directory {
  @override
  Future<bool> exists() async => true;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) {
    final entries = StreamController<FileSystemEntity>();
    entries
      ..add(File('/music/a.mp3'))
      ..addError(const FileSystemException('Permission denied', '/music/m'))
      ..add(File('/music/z.mp3'))
      ..close();
    return entries.stream;
  }
}

/// What Android 10 scoped storage looks like: there, but not listable.
class _Unreadable extends Fake implements Directory {
  @override
  Future<bool> exists() async => true;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => Stream.error(const FileSystemException('Permission denied', '/music/'));
}
