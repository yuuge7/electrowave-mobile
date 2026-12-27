import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

part 'database.g.dart';

// ---------------------------------------------------------------------------
// Tables
// ---------------------------------------------------------------------------

class Tracks extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get filePath => text().unique()();
  TextColumn get title => text()();
  TextColumn get artist => text()();
  TextColumn get album => text()();
  IntColumn get durationMs => integer()();
  TextColumn get albumArtist => text().nullable()();
  IntColumn get fileSize => integer().withDefault(const Constant(0))();

  /// The file's modification time when it was last imported. Negative marks a
  /// row imported before schema 7 whose artist and cover still need checking
  /// (see [AppDatabase.tracksNeedingRepair]); the magnitude is the real time.
  IntColumn get fileModifiedMs => integer().withDefault(const Constant(0))();
  IntColumn get rating => integer().withDefault(const Constant(0))();
  RealColumn get replayGainDb => real().nullable()();
  IntColumn get skipCount => integer().withDefault(const Constant(0))();
  IntColumn get startCount => integer().withDefault(const Constant(0))();
  TextColumn get genre => text().nullable()();
  TextColumn get albumArtPath => text().nullable()();
  IntColumn get trackNumber => integer().nullable()();
  IntColumn get discNumber => integer().nullable()();
  IntColumn get year => integer().nullable()();
  DateTimeColumn get dateAdded => dateTime().withDefault(currentDateAndTime)();
  IntColumn get totalPlayCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get lastPlayed => dateTime().nullable()();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
  BoolColumn get isFavorite => boolean().withDefault(const Constant(false))();
}

@DataClassName('PlaybackHistoryEntry')
class PlaybackHistory extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get trackId => integer().references(Tracks, #id)();
  DateTimeColumn get playedAt => dateTime().withDefault(currentDateAndTime)();
}

/// Measured listening time, one row per stretch of a track actually played.
///
/// Deliberately separate from [PlaybackHistory]: that table records *that* a
/// play happened, and every stat built on it multiplies those rows by the
/// track's full duration — a track skipped after ten seconds counts the same
/// as one heard to the end. This table counts the audio that really came out,
/// so the two never have to agree and the existing stats keep their meaning.
@DataClassName('ListeningSessionEntry')
class ListeningSessions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get trackId => integer().references(Tracks, #id)();
  DateTimeColumn get startedAt => dateTime().withDefault(currentDateAndTime)();
  IntColumn get listenedMs => integer().withDefault(const Constant(0))();
}

class Playlists extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  /// When the playlist was pinned, or null when it isn't. A timestamp rather
  /// than a flag so pinned lists keep the order they were pinned in.
  DateTimeColumn get pinnedAt => dateTime().nullable()();
}

/// A saved query rather than a track list — see
/// features/playlists/models/smart_playlist.dart for what [rulesJson] holds.
/// Stored as JSON so adding a rule type doesn't need a schema migration.
class SmartPlaylists extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get rulesJson => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  /// Same meaning as [Playlists.pinnedAt]; both kinds share one pinned run.
  DateTimeColumn get pinnedAt => dateTime().nullable()();
}

class PlaylistTracks extends Table {
  IntColumn get playlistId => integer().references(Playlists, #id)();
  IntColumn get trackId => integer().references(Tracks, #id)();
  IntColumn get position => integer()();

  @override
  Set<Column> get primaryKey => {playlistId, trackId};
}

// ---------------------------------------------------------------------------
// Value/query helper types
// ---------------------------------------------------------------------------

enum LibrarySort { title, artist, dateAdded, playCount }

/// What identifies an album everywhere one is linked to: its name, plus the
/// album artist when the files carry that tag. Every link has to use this —
/// the name alone only finds the tracks *without* an album artist.
String albumKey(String album, String? albumArtist) =>
    albumArtist == null ? album : '$album\u001f$albumArtist';

/// Whether [path] ends in the whole path components of [suffix]. A plain
/// `endsWith` also takes "my song.mp3" for "song.mp3".
bool pathEndsWith(String path, String suffix) {
  final whole = p.split(path), tail = p.split(suffix);
  if (tail.isEmpty || tail.length > whole.length) return false;
  final offset = whole.length - tail.length;
  for (var i = 0; i < tail.length; i++) {
    if (whole[offset + i] != tail[i]) return false;
  }
  return true;
}

/// Case-insensitive "contains" that takes [needle] literally: in a bare LIKE
/// pattern `%` and `_` are wildcards, so "100%" would also find "1000".
Expression<bool> containsText(Expression<String> column, String needle) {
  final escaped = needle.replaceAllMapped(
    RegExp(r'[\\%_]'),
    (m) => '\\${m[0]}',
  );
  return column.like('%$escaped%', escapeChar: r'\');
}

/// A track row that stopped existing: merged into [to], or deleted for good
/// when [to] is null. Anything holding on to the old id has to follow it.
class TrackIdChange {
  const TrackIdChange(this.from, this.to);

  final int from;
  final int? to;
}

/// Corrections for one row an older importer got wrong. Absent fields were
/// right, or were changed by the user since, and stay as they are.
class TrackRepair {
  const TrackRepair({
    required this.trackId,
    required this.fileModifiedMs,
    this.artist = const Value.absent(),
    this.albumArtist = const Value.absent(),
    this.albumArtPath = const Value.absent(),
  });

  final int trackId;
  final int fileModifiedMs;
  final Value<String> artist;
  final Value<String?> albumArtist;
  final Value<String?> albumArtPath;
}

/// Album/artist grouping row, aggregated straight from the tracks table —
/// there are no separate album/artist tables, so identity is the name text.
class AlbumSummary {
  const AlbumSummary({
    required this.album,
    required this.artist,
    required this.trackCount,
    required this.totalMs,
    this.albumArtPath,
    this.albumArtist,
  });

  final String? albumArtist;
  String get key => albumKey(album, albumArtist);
  final String album;

  /// Album artist, taken as the most common artist on the album.
  final String artist;
  final int trackCount;
  final int totalMs;
  final String? albumArtPath;
}

class ArtistSummary {
  const ArtistSummary({
    required this.artist,
    required this.trackCount,
    required this.albumCount,
    required this.totalMs,
    this.albumArtPath,
  });

  final String artist;
  final int trackCount;
  final int albumCount;
  final int totalMs;
  final String? albumArtPath;
}

/// One directory containing audio files, derived from track file paths.
class FolderSummary {
  const FolderSummary({
    required this.path,
    required this.name,
    required this.trackCount,
  });

  final String path;
  final String name;
  final int trackCount;
}

class TopTrackStat {
  const TopTrackStat({required this.track, required this.playCount});

  final Track track;
  final int playCount;
}

/// Measured listening time for one track, from [ListeningSessions].
class TrackListeningStat {
  const TrackListeningStat({required this.track, required this.listenedMs});

  final Track track;
  final int listenedMs;
}

/// One day's measured listening, for the year-in-review heatmap.
class DailyListening {
  const DailyListening({required this.day, required this.listenedMs});

  /// Local midnight of the day.
  final DateTime day;
  final int listenedMs;
}

class TopArtistStat {
  const TopArtistStat({
    required this.artist,
    required this.playCount,
    required this.totalMs,
  });

  final String artist;
  final int playCount;
  final int totalMs;
}

/// One library track with its all-time figures, for the "every track" list.
/// Plays come from [Track.totalPlayCount], which [AppDatabase.recordPlay]
/// keeps in step with the history rows.
class TrackTotals {
  const TrackTotals({required this.track, required this.listenedMs});

  final Track track;
  final int listenedMs;

  int get plays => track.totalPlayCount;
  bool get untouched => plays == 0 && listenedMs == 0;
}

/// Everything the history tables hold about one track, all time.
class TrackStats {
  const TrackStats({
    required this.plays,
    required this.starts,
    required this.listenedMs,
    this.firstPlayed,
    this.lastPlayed,
    this.firstHeard,
    this.lastHeard,
    this.playRank,
  });

  static const empty = TrackStats(plays: 0, starts: 0, listenedMs: 0);

  /// Rows in [PlaybackHistory]: times it crossed the play threshold.
  final int plays;

  /// Rows in [ListeningSessions]: times it was loaded and actually heard,
  /// whether or not that went on to book a play.
  final int starts;
  final int listenedMs;
  final DateTime? firstPlayed;
  final DateTime? lastPlayed;
  final DateTime? firstHeard;
  final DateTime? lastHeard;

  /// Position among library tracks by plays, ties sharing a place. Null when
  /// the track has never been played.
  final int? playRank;

  bool get untouched => plays == 0 && starts == 0;

  /// The earliest either table has seen the track. Listening sessions began
  /// at schema 3, so older plays can predate the first session.
  DateTime? get firstSeen => _pick(firstPlayed, firstHeard, earliest: true);
  DateTime? get lastSeen => _pick(lastPlayed, lastHeard, earliest: false);

  static DateTime? _pick(DateTime? a, DateTime? b, {required bool earliest}) {
    if (a == null) return b;
    if (b == null) return a;
    return (a.isBefore(b) == earliest) ? a : b;
  }
}

/// One calendar month's measured listening for a track.
class MonthlyListening {
  const MonthlyListening({required this.month, required this.listenedMs});

  /// Local midnight on the first of the month.
  final DateTime month;
  final int listenedMs;
}

class PlaylistWithCount {
  const PlaylistWithCount({required this.playlist, required this.trackCount});

  final Playlist playlist;
  final int trackCount;
}

// ---------------------------------------------------------------------------
// Database
// ---------------------------------------------------------------------------

const String kDatabaseFileName = 'electrowave.db';

/// What the scanner and the tag editor store for a track with no artist.
const String kUnknownArtist = 'Unknown artist';

/// The same for a track with no album.
const String kUnknownAlbum = 'Unknown album';

Future<File> databaseFile() async {
  final dir = await getApplicationDocumentsDirectory();
  return File(p.join(dir.path, kDatabaseFileName));
}

@DriftDatabase(
  tables: [
    Tracks,
    PlaybackHistory,
    ListeningSessions,
    Playlists,
    PlaylistTracks,
    SmartPlaylists,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(_openConnection());

  AppDatabase.forTesting(super.e);

  final _trackIdChanges = StreamController<TrackIdChange>.broadcast();

  /// Rows that were merged or deleted, announced once the change is committed.
  Stream<TrackIdChange> get trackIdChanges => _trackIdChanges.stream;

  void _announce(Iterable<TrackIdChange> changes) {
    if (_trackIdChanges.isClosed) return;
    changes.forEach(_trackIdChanges.add);
  }

  @override
  Future<void> close() async {
    await _trackIdChanges.close();
    await super.close();
  }

  @override
  int get schemaVersion => 7;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) => m.createAll(),
    beforeOpen: (_) async {
      await _ensureIndexes();
      // Off by default in SQLite, and per connection. Without it a play booked
      // against a row that has just gone leaves a dangling reference, which
      // the startup check then refuses to open.
      await customStatement('PRAGMA foreign_keys = ON');
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await m.addColumn(tracks, tracks.isFavorite);
        await m.addColumn(tracks, tracks.trackNumber);
        await m.addColumn(tracks, tracks.discNumber);
        await m.addColumn(tracks, tracks.year);
      }
      if (from < 3) {
        // Measured listening time starts accumulating from the upgrade;
        // there is nothing in the old data to backfill it from.
        await m.createTable(listeningSessions);
      }
      if (from < 4) {
        await m.createTable(smartPlaylists);
      }
      if (from < 5) {
        await m.addColumn(playlists, playlists.pinnedAt);
        // Coming from before 4, createTable above already built the smart
        // playlists table from the current definition, pin column included.
        if (from >= 4) {
          await m.addColumn(smartPlaylists, smartPlaylists.pinnedAt);
        }
      }
      if (from < 6) {
        for (final column in [
          tracks.albumArtist,
          tracks.fileSize,
          tracks.fileModifiedMs,
          tracks.rating,
          tracks.replayGainDb,
          tracks.skipCount,
          tracks.startCount,
        ]) {
          await m.addColumn(tracks, column);
        }
      }
      if (from < 7) {
        // Same tables, different contents. Earlier imports stored an MP3's
        // album artist as its artist, shared cover files between unrelated
        // albums, and read a missing year as 0. The year is fixed right here;
        // the rest needs the files, so those rows are only marked.
        await customStatement(
          'UPDATE tracks SET file_modified_ms = -file_modified_ms '
          'WHERE file_modified_ms > 0',
        );
        await customStatement('UPDATE tracks SET year = NULL WHERE year <= 0');
      }
    },
  );

  Future<void> _ensureIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS tracks_identity ON tracks(title COLLATE NOCASE, artist COLLATE NOCASE)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS tracks_library_title ON tracks(is_deleted,title COLLATE NOCASE)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS sessions_track ON listening_sessions(track_id,started_at)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS history_track ON playback_history(track_id,played_at)',
    );
    final exists = await customSelect(
      "SELECT name FROM sqlite_master WHERE name IN ('track_search', 'track_search_insert', 'track_search_delete', 'track_search_update')",
    ).get();
    if (exists.length == 4) return;
    // Repair a partially created index after an interrupted startup/restore.
    // Keeping the table without all its triggers silently drops search results.
    await transaction(() async {
      await customStatement(
        "CREATE VIRTUAL TABLE IF NOT EXISTS track_search USING fts5(title,artist,album,genre,content='tracks',content_rowid='id',tokenize='unicode61 remove_diacritics 2')",
      );
      await customStatement(
        "CREATE TRIGGER IF NOT EXISTS track_search_insert AFTER INSERT ON tracks BEGIN INSERT INTO track_search(rowid,title,artist,album,genre) VALUES(new.id,new.title,new.artist,new.album,new.genre); END",
      );
      await customStatement(
        "CREATE TRIGGER IF NOT EXISTS track_search_delete AFTER DELETE ON tracks BEGIN INSERT INTO track_search(track_search,rowid,title,artist,album,genre) VALUES('delete',old.id,old.title,old.artist,old.album,old.genre); END",
      );
      await customStatement(
        "CREATE TRIGGER IF NOT EXISTS track_search_update AFTER UPDATE OF title,artist,album,genre ON tracks BEGIN INSERT INTO track_search(track_search,rowid,title,artist,album,genre) VALUES('delete',old.id,old.title,old.artist,old.album,old.genre); INSERT INTO track_search(rowid,title,artist,album,genre) VALUES(new.id,new.title,new.artist,new.album,new.genre); END",
      );
      await customStatement(
        "INSERT INTO track_search(track_search) VALUES('rebuild')",
      );
    });
  }

  static QueryExecutor _openConnection() {
    return LazyDatabase(() async {
      final file = await databaseFile();
      return NativeDatabase.createInBackground(
        file,
        setup: _configureConnection,
      );
    });
  }

  /// The weekly backup reads the database over its own connection. Wait for it
  /// instead of failing the write that happens to overlap with it.
  static void _configureConnection(sqlite.Database raw) =>
      raw.execute('PRAGMA busy_timeout = 5000');

  // -------------------------------------------------------------------------
  // Library
  // -------------------------------------------------------------------------

  Stream<List<Track>> watchLibrary({
    String search = '',
    LibrarySort sort = LibrarySort.title,
    bool descending = false,
  }) {
    final query = select(tracks)..where((t) => t.isDeleted.equals(false));

    if (search.trim().isNotEmpty) {
      final terms = RegExp(
        // Marks belong to the letter before them (a decomposed é), and an
        // underscore on its own is nothing the index could match.
        r'[\p{L}\p{N}][\p{L}\p{N}\p{M}_]*',
        unicode: true,
      ).allMatches(search).map((m) => '"${m[0]}"*').join(' AND ');
      if (terms.isEmpty) return Stream.value(const []);
      final literal = terms.replaceAll("'", "''");
      query.where(
        (t) => CustomExpression<bool>(
          "tracks.id IN (SELECT rowid FROM track_search WHERE track_search MATCH '$literal')",
        ),
      );
    }
    final asc = descending ? OrderingMode.desc : OrderingMode.asc;
    final desc = descending ? OrderingMode.asc : OrderingMode.desc;

    switch (sort) {
      case LibrarySort.title:
        query.orderBy([
          (t) => OrderingTerm(
            expression: t.title.collate(Collate.noCase),
            mode: asc,
          ),
        ]);
      case LibrarySort.artist:
        query.orderBy([
          (t) => OrderingTerm(
            expression: t.artist.collate(Collate.noCase),
            mode: asc,
          ),
          (t) => OrderingTerm(
            expression: t.album.collate(Collate.noCase),
            mode: asc,
          ),
          (t) => OrderingTerm(
            expression: t.title.collate(Collate.noCase),
            mode: asc,
          ),
        ]);
      case LibrarySort.dateAdded:
        query.orderBy([
          (t) => OrderingTerm(expression: t.dateAdded, mode: desc),
        ]);
      case LibrarySort.playCount:
        query.orderBy([
          (t) => OrderingTerm(expression: t.totalPlayCount, mode: desc),
          (t) => OrderingTerm(
            expression: t.title.collate(Collate.noCase),
            mode: asc,
          ),
        ]);
    }

    return query.watch();
  }

  Future<Track?> trackById(int id) =>
      (select(tracks)..where((t) => t.id.equals(id))).getSingleOrNull();

  /// Live row for one track, so screens holding a Track snapshot (the player
  /// state, for instance) still reflect edits to favorites and tags.
  Stream<Track?> watchTrackById(int id) =>
      (select(tracks)..where((t) => t.id.equals(id))).watchSingleOrNull();

  Future<List<Track>> tracksByIds(List<int> ids) async {
    if (ids.isEmpty) return const [];
    // A full-library queue can exceed SQLite's variable limit. Fetch unique
    // IDs in bounded batches, then reconstruct order (including repeats).
    final unique = ids.toSet().toList();
    final byId = <int, Track>{};
    for (var start = 0; start < unique.length; start += 500) {
      final rows = await (select(
        tracks,
      )..where((t) => t.id.isIn(unique.skip(start).take(500)))).get();
      byId.addAll({for (final row in rows) row.id: row});
    }
    return [
      for (final id in ids)
        if (byId[id] != null) byId[id]!,
    ];
  }

  Future<Track?> trackByPath(String path) =>
      (select(tracks)..where((t) => t.filePath.equals(path))).getSingleOrNull();

  /// Insert a scanned track, or revive/update the row it already has
  /// (including soft-deleted rows, so play history is preserved).
  ///
  /// The row is looked up by path first and by song second — see [_sameSong].
  /// A renamed file arrives under a path the library has never seen, and
  /// matching it to its old row is what keeps its plays and playlists.
  Future<int> upsertScannedTrack(TracksCompanion entry) async {
    final merges = <TrackIdChange>[];
    final id = await transaction(() async {
      final byPath = await trackByPath(entry.filePath.value);
      if (byPath == null) {
        final filename = p.basename(entry.filePath.value);
        final candidates = await (select(
          tracks,
        )..where((t) => containsText(t.filePath, filename))).get();
        for (final depth in [3, 2, 1]) {
          final parts = p.split(entry.filePath.value);
          final suffix = p.joinAll(
            parts.skip(parts.length > depth ? parts.length - depth : 0),
          );
          final matches = candidates
              .where(
                (t) =>
                    pathEndsWith(t.filePath, suffix) &&
                    (t.durationMs == 0 ||
                        entry.durationMs.value == 0 ||
                        (t.durationMs - entry.durationMs.value).abs() < 2000),
              )
              .toList();
          if (matches.length == 1 &&
              !await File(matches.single.filePath).exists()) {
            await (update(tracks)..where((t) => t.id.equals(matches.single.id)))
                .write(
                  entry.copyWith(
                    dateAdded: const Value.absent(),
                    isDeleted: const Value(false),
                  ),
                );
            return matches.single.id;
          }
        }
      }
      final twins = await _sameSong(
        title: entry.title.value,
        artist: entry.artist.value,
        album: entry.album.value,
        durationMs: entry.durationMs.value,
        filePath: entry.filePath.value,
        exceptId: byPath?.id,
      );
      if (byPath == null && twins.isEmpty) {
        return into(tracks).insert(entry);
      }

      final keeper = byPath ?? twins.first;
      // A second copy sitting next to a file the row can still play changes
      // nothing, not even for a removed track: every rescan meets that copy
      // again and would keep bringing the song back. The scanned path only
      // takes over once the old one is gone.
      final adopt = byPath != null || !await File(keeper.filePath).exists();
      if (adopt) {
        await (update(tracks)..where((t) => t.id.equals(keeper.id))).write(
          TracksCompanion(
            filePath: entry.filePath,
            title: entry.title,
            artist: entry.artist,
            album: entry.album,
            durationMs: entry.durationMs,
            genre: entry.genre,
            albumArtist: entry.albumArtist,
            rating: entry.rating,
            trackNumber: entry.trackNumber,
            discNumber: entry.discNumber,
            year: entry.year,
            fileSize: entry.fileSize,
            fileModifiedMs: entry.fileModifiedMs,
            albumArtPath: entry.albumArtPath,
            isDeleted: const Value(false),
          ),
        );
      }

      for (final twin in byPath == null ? twins.skip(1) : twins) {
        await _foldTrack(twin, into: keeper.id);
        merges.add(TrackIdChange(twin.id, keeper.id));
      }
      return keeper.id;
    });
    _announce(merges);
    return id;
  }

  /// Backfill duration for formats where tag reading couldn't provide one
  /// (e.g. some wav/ogg files) once the player knows the real length.
  Future<void> updateTrackDurationIfMissing(int trackId, int durationMs) =>
      (update(tracks)
            ..where((t) => t.id.equals(trackId) & t.durationMs.equals(0)))
          .write(TracksCompanion(durationMs: Value(durationMs)));

  Future<void> softDeleteTrack(int trackId) =>
      (update(tracks)..where((t) => t.id.equals(trackId))).write(
        const TracksCompanion(isDeleted: Value(true)),
      );

  /// Edit tags in the library. Only non-absent fields are written, so callers
  /// can update a single field without clobbering the rest.
  Future<void> updateTrackTags(
    int trackId, {
    Value<String?> albumArtist = const Value.absent(),
    Value<String> title = const Value.absent(),
    Value<String> artist = const Value.absent(),
    Value<String> album = const Value.absent(),
    Value<String?> genre = const Value.absent(),
    Value<int?> trackNumber = const Value.absent(),
    Value<int?> discNumber = const Value.absent(),
    Value<int?> year = const Value.absent(),
  }) async {
    final merges = <TrackIdChange>[];
    await transaction(() async {
      await (update(tracks)..where((t) => t.id.equals(trackId))).write(
        TracksCompanion(
          albumArtist: albumArtist,
          title: title,
          artist: artist,
          album: album,
          genre: genre,
          trackNumber: trackNumber,
          discNumber: discNumber,
          year: year,
        ),
      );

      // Retagging can turn a row into a song the library already holds — how
      // a renamed file with no tags of its own meets its old entry.
      merges.addAll(await _foldTwinsInto(trackId));
    });
    _announce(merges);
  }

  Future<List<TrackIdChange>> _foldTwinsInto(int trackId) async {
    final track = await trackById(trackId);
    if (track == null) return const [];
    final twins = await _sameSong(
      title: track.title,
      artist: track.artist,
      album: track.album,
      durationMs: track.durationMs,
      filePath: track.filePath,
      exceptId: trackId,
    );
    for (final twin in twins) {
      await _foldTrack(twin, into: trackId);
    }
    return [for (final twin in twins) TrackIdChange(twin.id, trackId)];
  }

  /// Remember what [path] looks like on disk after this app wrote to it, so
  /// the next scan does not take that write for someone else's edit.
  Future<void> updateTrackFingerprint(
    int trackId,
    String path, {
    required int fileSize,
    required int fileModifiedMs,
  }) =>
      (update(
        tracks,
      )..where((t) => t.id.equals(trackId) & t.filePath.equals(path))).write(
        TracksCompanion(
          fileSize: Value(fileSize),
          fileModifiedMs: Value(fileModifiedMs),
        ),
      );

  // -------------------------------------------------------------------------
  // Repairing rows from older importers
  // -------------------------------------------------------------------------

  /// Rows imported before schema 7, not checked against their file since.
  Future<List<Track>> tracksNeedingRepair() => (select(
    tracks,
  )..where((t) => t.fileModifiedMs.isSmallerThanValue(0))).get();

  /// Apply [repairs] together, so a whole batch refreshes the library once.
  Future<void> applyTrackRepairs(List<TrackRepair> repairs) async {
    final merges = <TrackIdChange>[];
    await transaction(() async {
      for (final repair in repairs) {
        final changed =
            await (update(
              tracks,
            )..where((t) => t.id.equals(repair.trackId))).write(
              TracksCompanion(
                artist: repair.artist,
                albumArtist: repair.albumArtist,
                albumArtPath: repair.albumArtPath,
                fileModifiedMs: Value(repair.fileModifiedMs),
              ),
            );
        // The right artist can reveal that this row was a song all along.
        if (changed > 0 && repair.artist.present) {
          merges.addAll(await _foldTwinsInto(repair.trackId));
        }
      }
    });
    _announce(merges);
  }

  // -------------------------------------------------------------------------
  // Song identity
  // -------------------------------------------------------------------------
  //
  // A path identifies a file, not a song: rename the file and the same song
  // turns up under a path nobody has seen. Title + artist is what survives
  // that, so it decides which rows are *candidates* for being one song.
  //
  // It cannot decide alone. A studio take and a live one share both, and
  // folding those hides music the user owns. Two rows are one song when their
  // length agrees too, and either the album does or one of the files is gone
  // (which is what a rename looks like).

  /// Two encodes of one recording differ by padding, not by seconds.
  static const _sameLengthMs = 2000;

  /// Rows holding the song described, same-album matches first, then oldest.
  ///
  /// A missing artist tag is not an artist: two untagged files both called
  /// "Intro" share a filename and nothing else, so the placeholder never
  /// matches.
  Future<List<Track>> _sameSong({
    required String title,
    required String artist,
    required String album,
    required int durationMs,
    required String filePath,
    int? exceptId,
  }) async {
    if (artist == kUnknownArtist) return const [];
    final query = select(tracks)
      ..where(
        (t) =>
            t.title.collate(Collate.noCase).equals(title) &
            t.artist.collate(Collate.noCase).equals(artist),
      )
      ..orderBy([(t) => OrderingTerm.asc(t.id)]);
    if (exceptId != null) {
      query.where((t) => t.id.equals(exceptId).not());
    }
    final candidates = await query.get();
    if (candidates.isEmpty) return const [];

    final onDisk = await File(filePath).exists();
    final sameAlbum = <Track>[], moved = <Track>[];
    for (final row in candidates) {
      // 0 means the length was never read, which says nothing either way.
      final sameLength =
          row.durationMs == 0 ||
          durationMs == 0 ||
          (row.durationMs - durationMs).abs() < _sameLengthMs;
      if (!sameLength) continue;
      if (row.album.toLowerCase() == album.toLowerCase()) {
        sameAlbum.add(row);
      } else if (!onDisk || !await File(row.filePath).exists()) {
        moved.add(row);
      }
    }
    return [...sameAlbum, ...moved];
  }

  /// Fold [from] into the row [into]: its plays, listening time, playlist
  /// slots and favorite carry over, then the row is dropped. Does not touch
  /// the audio file on disk.
  Future<void> _foldTrack(Track from, {required int into}) {
    return transaction(() async {
      // A playlist holding both keeps the slot it already has; OR IGNORE
      // leaves the other one behind for the delete below.
      await customUpdate(
        'UPDATE OR IGNORE playlist_tracks SET track_id = ? WHERE track_id = ?',
        variables: [Variable.withInt(into), Variable.withInt(from.id)],
        updates: {playlistTracks},
        updateKind: UpdateKind.update,
      );
      await (delete(
        playlistTracks,
      )..where((pt) => pt.trackId.equals(from.id))).go();
      await (update(playbackHistory)..where((h) => h.trackId.equals(from.id)))
          .write(PlaybackHistoryCompanion(trackId: Value(into)));
      await (update(listeningSessions)..where((s) => s.trackId.equals(from.id)))
          .write(ListeningSessionsCompanion(trackId: Value(into)));
      // Gone before the write below, which may hand its path on — paths are
      // unique.
      await (delete(tracks)..where((t) => t.id.equals(from.id))).go();

      final kept = await trackById(into);
      if (kept == null) return;
      // Whichever of the two still has a file on disk supplies the path.
      final takeFile =
          !await File(kept.filePath).exists() &&
          await File(from.filePath).exists();
      final lastPlayed =
          kept.lastPlayed == null ||
              (from.lastPlayed?.isAfter(kept.lastPlayed!) ?? false)
          ? from.lastPlayed
          : kept.lastPlayed;

      await (update(tracks)..where((t) => t.id.equals(into))).write(
        TracksCompanion(
          filePath: takeFile ? Value(from.filePath) : const Value.absent(),
          durationMs: takeFile ? Value(from.durationMs) : const Value.absent(),
          fileSize: takeFile ? Value(from.fileSize) : const Value.absent(),
          fileModifiedMs: takeFile
              ? Value(from.fileModifiedMs)
              : const Value.absent(),
          albumArtist: Value(kept.albumArtist ?? from.albumArtist),
          rating: Value(kept.rating > from.rating ? kept.rating : from.rating),
          startCount: Value(kept.startCount + from.startCount),
          skipCount: Value(kept.skipCount + from.skipCount),
          replayGainDb: Value(
            takeFile
                ? from.replayGainDb
                : kept.replayGainDb ?? from.replayGainDb,
          ),
          genre: Value(kept.genre ?? from.genre),
          albumArtPath: Value(kept.albumArtPath ?? from.albumArtPath),
          trackNumber: Value(kept.trackNumber ?? from.trackNumber),
          discNumber: Value(kept.discNumber ?? from.discNumber),
          year: Value(kept.year ?? from.year),
          dateAdded: Value(
            from.dateAdded.isBefore(kept.dateAdded)
                ? from.dateAdded
                : kept.dateAdded,
          ),
          totalPlayCount: Value(kept.totalPlayCount + from.totalPlayCount),
          lastPlayed: Value(lastPlayed),
          isFavorite: Value(kept.isFavorite || from.isFavorite),
          // A visible song folded into a removed row has to stay visible.
          isDeleted: Value(kept.isDeleted && from.isDeleted),
        ),
      );
    });
  }

  // -------------------------------------------------------------------------
  // Favorites
  // -------------------------------------------------------------------------

  Future<void> setFavorite(int trackId, bool favorite) =>
      (update(tracks)..where((t) => t.id.equals(trackId))).write(
        TracksCompanion(isFavorite: Value(favorite)),
      );

  Stream<List<Track>> watchFavorites() {
    final query = select(tracks)
      ..where((t) => t.isDeleted.equals(false) & t.isFavorite.equals(true))
      ..orderBy([
        (t) => OrderingTerm.asc(t.artist.collate(Collate.noCase)),
        (t) => OrderingTerm.asc(t.album.collate(Collate.noCase)),
        (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
      ]);
    return query.watch();
  }

  // -------------------------------------------------------------------------
  // Smart lists
  // -------------------------------------------------------------------------

  Stream<List<Track>> watchRecentlyAdded({int limit = 100}) {
    final query = select(tracks)
      ..where((t) => t.isDeleted.equals(false))
      ..orderBy([(t) => OrderingTerm.desc(t.dateAdded)])
      ..limit(limit);
    return query.watch();
  }

  Stream<List<Track>> watchRecentlyPlayed({int limit = 100}) {
    final query = select(tracks)
      ..where((t) => t.isDeleted.equals(false) & t.lastPlayed.isNotNull())
      ..orderBy([(t) => OrderingTerm.desc(t.lastPlayed)])
      ..limit(limit);
    return query.watch();
  }

  Stream<List<Track>> watchMostPlayed({int limit = 100}) {
    final query = select(tracks)
      ..where(
        (t) =>
            t.isDeleted.equals(false) & t.totalPlayCount.isBiggerThanValue(0),
      )
      ..orderBy([
        (t) => OrderingTerm.desc(t.totalPlayCount),
        (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
      ])
      ..limit(limit);
    return query.watch();
  }

  // -------------------------------------------------------------------------
  // Albums / artists
  // -------------------------------------------------------------------------

  /// Albums are grouped by album name only. Grouping by (album, artist) would
  /// split compilations and albums with featured guests into one row per
  /// artist, so the artist shown is the single artist when the album has one
  /// and 'Various artists' otherwise.
  Stream<List<AlbumSummary>> watchAlbums({String search = ''}) {
    final count = tracks.id.count();
    final totalMs = tracks.durationMs.sum();
    final art = tracks.albumArtPath.max();
    final anyArtist = tracks.artist.min();
    final artistCount = tracks.artist.count(distinct: true);

    // Asked of the album as a whole, once grouped. As a condition on the
    // tracks it would leave an album found by a guest artist with only that
    // artist's tracks to its name.
    final needle = search.trim();
    final matching = tracks.id.count(
      filter:
          containsText(tracks.album, needle) |
          containsText(tracks.artist, needle) |
          containsText(tracks.albumArtist, needle),
    );

    final query = selectOnly(tracks)
      ..addColumns([
        tracks.album,
        tracks.albumArtist,
        count,
        totalMs,
        art,
        anyArtist,
        artistCount,
      ])
      ..where(tracks.isDeleted.equals(false))
      ..groupBy([
        tracks.album,
        tracks.albumArtist,
      ], having: needle.isEmpty ? null : matching.isBiggerThanValue(0))
      ..orderBy([OrderingTerm.asc(tracks.album.collate(Collate.noCase))]);

    return query.map((row) {
      final distinctArtists = row.read(artistCount) ?? 0;
      return AlbumSummary(
        album: row.read(tracks.album) ?? '',
        albumArtist: row.read(tracks.albumArtist),
        artist:
            row.read(tracks.albumArtist) ??
            (distinctArtists > 1
                ? 'Various artists'
                : (row.read(anyArtist) ?? '')),
        trackCount: row.read(count) ?? 0,
        totalMs: row.read(totalMs) ?? 0,
        albumArtPath: row.read(art),
      );
    }).watch();
  }

  Stream<List<ArtistSummary>> watchArtists({String search = ''}) {
    final count = tracks.id.count();
    final albumCount = tracks.album.count(distinct: true);
    final totalMs = tracks.durationMs.sum();
    final art = tracks.albumArtPath.max();

    final query = selectOnly(tracks)
      ..addColumns([tracks.artist, count, albumCount, totalMs, art])
      ..where(tracks.isDeleted.equals(false))
      ..groupBy([tracks.artist])
      ..orderBy([OrderingTerm.asc(tracks.artist.collate(Collate.noCase))]);

    if (search.trim().isNotEmpty) {
      query.where(containsText(tracks.artist, search.trim()));
    }

    return query
        .map(
          (row) => ArtistSummary(
            artist: row.read(tracks.artist) ?? '',
            trackCount: row.read(count) ?? 0,
            albumCount: row.read(albumCount) ?? 0,
            totalMs: row.read(totalMs) ?? 0,
            albumArtPath: row.read(art),
          ),
        )
        .watch();
  }

  /// Album running order: disc, then track number, falling back to title for
  /// files whose tags carry no numbering.
  Stream<List<Track>> watchAlbumTracks(String album) {
    final parts = album.split('\u001f');
    final albumName = parts.first;
    final albumArtist = parts.length > 1 ? parts[1] : null;
    final query = select(tracks)
      ..where(
        (t) =>
            t.isDeleted.equals(false) &
            t.album.equals(albumName) &
            (albumArtist == null
                ? t.albumArtist.isNull()
                : t.albumArtist.equals(albumArtist)),
      )
      ..orderBy([
        (t) => OrderingTerm.asc(t.discNumber),
        (t) => OrderingTerm.asc(t.trackNumber),
        (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
      ]);
    return query.watch();
  }

  Stream<List<Track>> watchArtistTracks(String artist) {
    final query = select(tracks)
      ..where((t) => t.isDeleted.equals(false) & t.artist.equals(artist))
      ..orderBy([
        (t) => OrderingTerm.asc(t.album.collate(Collate.noCase)),
        (t) => OrderingTerm.asc(t.discNumber),
        (t) => OrderingTerm.asc(t.trackNumber),
        (t) => OrderingTerm.asc(t.title.collate(Collate.noCase)),
      ]);
    return query.watch();
  }

  Stream<List<AlbumSummary>> watchArtistAlbums(String artist) {
    final count = tracks.id.count();
    final totalMs = tracks.durationMs.sum();
    final art = tracks.albumArtPath.max();

    final query = selectOnly(tracks)
      ..addColumns([tracks.album, tracks.albumArtist, count, totalMs, art])
      ..where(tracks.isDeleted.equals(false) & tracks.artist.equals(artist))
      ..groupBy([tracks.album, tracks.albumArtist])
      ..orderBy([OrderingTerm.asc(tracks.album.collate(Collate.noCase))]);

    return query
        .map(
          (row) => AlbumSummary(
            album: row.read(tracks.album) ?? '',
            albumArtist: row.read(tracks.albumArtist),
            artist: artist,
            trackCount: row.read(count) ?? 0,
            totalMs: row.read(totalMs) ?? 0,
            albumArtPath: row.read(art),
          ),
        )
        .watch();
  }

  // -------------------------------------------------------------------------
  // Folders
  // -------------------------------------------------------------------------

  /// Grouped in Dart rather than SQL: SQLite has no dirname, and doing it here
  /// handles both path separators consistently.
  Stream<List<FolderSummary>> watchFolders() {
    final query = select(tracks)..where((t) => t.isDeleted.equals(false));
    return query.watch().map((rows) {
      final counts = <String, int>{};
      for (final row in rows) {
        final dir = p.dirname(row.filePath);
        counts[dir] = (counts[dir] ?? 0) + 1;
      }
      final folders = [
        for (final entry in counts.entries)
          FolderSummary(
            path: entry.key,
            name: p.basename(entry.key),
            trackCount: entry.value,
          ),
      ];
      folders.sort(
        (a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()),
      );
      return folders;
    });
  }

  Stream<List<Track>> watchFolderTracks(String folderPath) {
    final query = select(tracks)..where((t) => t.isDeleted.equals(false));
    return query.watch().map((rows) {
      final inFolder = [
        for (final row in rows)
          if (p.dirname(row.filePath) == folderPath) row,
      ];
      inFolder.sort((a, b) {
        final disc = (a.discNumber ?? 0).compareTo(b.discNumber ?? 0);
        if (disc != 0) return disc;
        final track = (a.trackNumber ?? 0).compareTo(b.trackNumber ?? 0);
        if (track != 0) return track;
        return a.title.toLowerCase().compareTo(b.title.toLowerCase());
      });
      return inFolder;
    });
  }

  // -------------------------------------------------------------------------
  // Trash (soft-deleted tracks)
  // -------------------------------------------------------------------------

  Stream<List<Track>> watchDeletedTracks() {
    final query = select(tracks)
      ..where((t) => t.isDeleted.equals(true))
      ..orderBy([(t) => OrderingTerm.asc(t.title.collate(Collate.noCase))]);
    return query.watch();
  }

  Future<void> restoreTrack(int trackId) =>
      (update(tracks)..where((t) => t.id.equals(trackId))).write(
        const TracksCompanion(isDeleted: Value(false)),
      );

  /// Permanently drop a library row and everything referencing it. Does not
  /// touch the audio file on disk.
  Future<void> purgeTrack(int trackId) async {
    await transaction(() async {
      await (delete(
        playlistTracks,
      )..where((pt) => pt.trackId.equals(trackId))).go();
      await (delete(
        playbackHistory,
      )..where((h) => h.trackId.equals(trackId))).go();
      await (delete(
        listeningSessions,
      )..where((s) => s.trackId.equals(trackId))).go();
      await (delete(tracks)..where((t) => t.id.equals(trackId))).go();
    });
    _announce([TrackIdChange(trackId, null)]);
  }

  Future<int> emptyTrash() async {
    final deleted = await (select(
      tracks,
    )..where((t) => t.isDeleted.equals(true))).get();
    for (final track in deleted) {
      await purgeTrack(track.id);
    }
    return deleted.length;
  }

  // -------------------------------------------------------------------------
  // Play tracking
  // -------------------------------------------------------------------------

  /// Does nothing when the track is gone: the player can be a moment behind a
  /// delete or a merge.
  Future<void> recordPlay(int trackId) async {
    await transaction(() async {
      final countExpr = tracks.totalPlayCount + const Constant(1);
      final found = await (update(tracks)..where((t) => t.id.equals(trackId)))
          .write(
            TracksCompanion.custom(
              totalPlayCount: countExpr,
              lastPlayed: currentDateAndTime,
            ),
          );
      if (found == 0) return;
      await into(
        playbackHistory,
      ).insert(PlaybackHistoryCompanion(trackId: Value(trackId)));
    });
  }

  Future<void> clearPlayHistory() async {
    await transaction(() async {
      await delete(playbackHistory).go();
      await delete(listeningSessions).go();
      await update(tracks).write(
        const TracksCompanion(
          totalPlayCount: Value(0),
          startCount: Value(0),
          skipCount: Value(0),
          lastPlayed: Value(null),
        ),
      );
    });
  }

  /// Opens a row for the stretch of [trackId] about to be played and returns
  /// its id; the caller tops up [saveListenedMs] as audio actually comes out.
  /// Null when the track no longer exists.
  Future<int?> startListeningSession(int trackId) => transaction(() async {
    if (await trackById(trackId) == null) return null;
    return into(
      listeningSessions,
    ).insert(ListeningSessionsCompanion(trackId: Value(trackId)));
  });

  /// Absolute value, not a delta — the caller owns the running total, so a
  /// dropped write costs precision rather than corrupting the count.
  Future<void> saveListenedMs(int sessionId, int listenedMs) =>
      (update(listeningSessions)..where((s) => s.id.equals(sessionId))).write(
        ListeningSessionsCompanion(listenedMs: Value(listenedMs)),
      );

  // -------------------------------------------------------------------------
  // Stats
  // -------------------------------------------------------------------------

  Expression<bool> _playedInRange(DateTime? from, DateTime? to) {
    Expression<bool> expr = const Constant(true);
    if (from != null) {
      expr = expr & playbackHistory.playedAt.isBiggerOrEqualValue(from);
    }
    if (to != null) {
      expr = expr & playbackHistory.playedAt.isSmallerThanValue(to);
    }
    return expr;
  }

  Stream<int> watchTotalListeningMs({DateTime? from, DateTime? to}) {
    final total = tracks.durationMs.sum();
    final query = selectOnly(playbackHistory)
      ..addColumns([total])
      ..join([innerJoin(tracks, tracks.id.equalsExp(playbackHistory.trackId))])
      ..where(_playedInRange(from, to));
    return query.map((row) => row.read(total) ?? 0).watchSingle();
  }

  Stream<List<TopTrackStat>> watchTopTracks({
    DateTime? from,
    DateTime? to,
    int limit = 20,
  }) {
    final plays = playbackHistory.id.count();
    final query =
        select(tracks).join([
            innerJoin(
              playbackHistory,
              playbackHistory.trackId.equalsExp(tracks.id),
              useColumns: false,
            ),
          ])
          ..addColumns([plays])
          ..where(_playedInRange(from, to))
          ..groupBy([tracks.id])
          ..orderBy([OrderingTerm.desc(plays)])
          ..limit(limit);
    return query
        .map(
          (row) => TopTrackStat(
            track: row.readTable(tracks),
            playCount: row.read(plays) ?? 0,
          ),
        )
        .watch();
  }

  Expression<bool> _listenedInRange(DateTime? from, DateTime? to) {
    Expression<bool> expr = const Constant(true);
    if (from != null) {
      expr = expr & listeningSessions.startedAt.isBiggerOrEqualValue(from);
    }
    if (to != null) {
      expr = expr & listeningSessions.startedAt.isSmallerThanValue(to);
    }
    return expr;
  }

  /// Tracks by measured listening time. Unlike [watchTopTracks] this counts
  /// the audio that actually played, so a track left on repeat outranks one
  /// that was started and skipped many times.
  Stream<List<TrackListeningStat>> watchTracksByListeningTime({
    DateTime? from,
    DateTime? to,
    int limit = 20,
  }) {
    final listened = listeningSessions.listenedMs.sum();
    final query =
        select(tracks).join([
            innerJoin(
              listeningSessions,
              listeningSessions.trackId.equalsExp(tracks.id),
              useColumns: false,
            ),
          ])
          ..addColumns([listened])
          ..where(_listenedInRange(from, to))
          ..groupBy([tracks.id])
          ..orderBy([OrderingTerm.desc(listened)])
          ..limit(limit);
    return query
        .map(
          (row) => TrackListeningStat(
            track: row.readTable(tracks),
            listenedMs: row.read(listened) ?? 0,
          ),
        )
        .watch();
  }

  /// Measured counterpart to [watchTotalListeningMs], which estimates from
  /// play counts instead.
  Stream<int> watchTotalListenedMs({DateTime? from, DateTime? to}) {
    final total = listeningSessions.listenedMs.sum();
    final query = selectOnly(listeningSessions)
      ..addColumns([total])
      ..where(_listenedInRange(from, to));
    return query.map((row) => row.read(total) ?? 0).watchSingle();
  }

  /// Listening per calendar day, in the device's local time.
  ///
  /// Grouped in SQL rather than in Dart: a year of sessions is thousands of
  /// rows and only ~365 of them survive the grouping. Drift stores DateTime as
  /// a unix timestamp, hence the `unixepoch` modifier; `localtime` is what
  /// makes a late-night listen land on the day the listener would call it.
  Stream<List<DailyListening>> watchDailyListening({
    required DateTime from,
    required DateTime to,
  }) {
    return customSelect(
      "SELECT date(started_at, 'unixepoch', 'localtime') AS day, "
      'SUM(listened_ms) AS ms FROM listening_sessions '
      'WHERE started_at >= ? AND started_at < ? GROUP BY day',
      variables: [
        Variable.withInt(from.millisecondsSinceEpoch ~/ 1000),
        Variable.withInt(to.millisecondsSinceEpoch ~/ 1000),
      ],
      readsFrom: {listeningSessions},
    ).watch().map(
      (rows) => [
        for (final row in rows)
          if (DateTime.tryParse(row.read<String>('day')) case final day?)
            DailyListening(day: day, listenedMs: row.read<int?>('ms') ?? 0),
      ],
    );
  }

  /// How many plays were logged in the window.
  Stream<int> watchPlayCount({DateTime? from, DateTime? to}) {
    final plays = playbackHistory.id.count();
    final query = selectOnly(playbackHistory)
      ..addColumns([plays])
      ..where(_playedInRange(from, to));
    return query.map((row) => row.read(plays) ?? 0).watchSingle();
  }

  /// How many distinct tracks were played in the window.
  Stream<int> watchDistinctTracksPlayed({DateTime? from, DateTime? to}) {
    final distinct = playbackHistory.trackId.count(distinct: true);
    final query = selectOnly(playbackHistory)
      ..addColumns([distinct])
      ..where(_playedInRange(from, to));
    return query.map((row) => row.read(distinct) ?? 0).watchSingle();
  }

  Stream<List<TopArtistStat>> watchTopArtists({
    DateTime? from,
    DateTime? to,
    int limit = 20,
  }) {
    final plays = playbackHistory.id.count();
    final totalMs = tracks.durationMs.sum();
    final query = selectOnly(playbackHistory)
      ..addColumns([tracks.artist, plays, totalMs])
      ..join([innerJoin(tracks, tracks.id.equalsExp(playbackHistory.trackId))])
      ..where(_playedInRange(from, to))
      ..groupBy([tracks.artist])
      ..orderBy([OrderingTerm.desc(plays)])
      ..limit(limit);
    return query
        .map(
          (row) => TopArtistStat(
            artist: row.read(tracks.artist) ?? '',
            playCount: row.read(plays) ?? 0,
            totalMs: row.read(totalMs) ?? 0,
          ),
        )
        .watch();
  }

  // -------------------------------------------------------------------------
  // Per-track stats
  // -------------------------------------------------------------------------

  /// Every library track with its measured listening, unplayed ones included.
  /// The list screen sorts and filters in Dart, so one stream serves every
  /// sort order and keystroke.
  Stream<List<TrackTotals>> watchTrackTotals() {
    final listened = listeningSessions.listenedMs.sum();
    final query =
        select(tracks).join([
            leftOuterJoin(
              listeningSessions,
              listeningSessions.trackId.equalsExp(tracks.id),
              useColumns: false,
            ),
          ])
          ..addColumns([listened])
          ..where(tracks.isDeleted.equals(false))
          ..groupBy([tracks.id]);
    return query
        .map(
          (row) => TrackTotals(
            track: row.readTable(tracks),
            listenedMs: row.read(listened) ?? 0,
          ),
        )
        .watch();
  }

  /// One track's whole record, in a single statement so the figures on the
  /// page always come from the same moment.
  ///
  /// The rank counts library tracks with strictly more plays, so tied tracks
  /// share a place. Soft-deleted rows are left out of it: they are not in the
  /// library the rank is a position in.
  Stream<TrackStats> watchTrackStats(int trackId) {
    return customSelect(
      'SELECT '
      '(SELECT COUNT(*) FROM playback_history WHERE track_id = ?1) AS plays, '
      '(SELECT MIN(played_at) FROM playback_history WHERE track_id = ?1) '
      'AS first_played, '
      '(SELECT MAX(played_at) FROM playback_history WHERE track_id = ?1) '
      'AS last_played, '
      '(SELECT COUNT(*) FROM listening_sessions WHERE track_id = ?1) '
      'AS starts, '
      '(SELECT COALESCE(SUM(listened_ms), 0) FROM listening_sessions '
      'WHERE track_id = ?1) AS listened, '
      '(SELECT MIN(started_at) FROM listening_sessions WHERE track_id = ?1) '
      'AS first_heard, '
      '(SELECT MAX(started_at) FROM listening_sessions WHERE track_id = ?1) '
      'AS last_heard, '
      '(SELECT COUNT(*) FROM ('
      'SELECT h.track_id FROM playback_history h '
      'JOIN tracks t ON t.id = h.track_id WHERE t.is_deleted = 0 '
      'GROUP BY h.track_id HAVING COUNT(*) > '
      '(SELECT COUNT(*) FROM playback_history WHERE track_id = ?1)'
      ')) AS ahead',
      variables: [Variable.withInt(trackId)],
      readsFrom: {playbackHistory, listeningSessions, tracks},
    ).watchSingle().map((row) {
      final plays = row.read<int>('plays');
      return TrackStats(
        plays: plays,
        starts: row.read<int>('starts'),
        listenedMs: row.read<int>('listened'),
        firstPlayed: row.readNullable<DateTime>('first_played'),
        lastPlayed: row.readNullable<DateTime>('last_played'),
        firstHeard: row.readNullable<DateTime>('first_heard'),
        lastHeard: row.readNullable<DateTime>('last_heard'),
        playRank: plays > 0 ? row.read<int>('ahead') + 1 : null,
      );
    });
  }

  /// One track's listening per calendar month from [from], local time. Months
  /// with nothing in them are absent.
  Stream<List<MonthlyListening>> watchTrackMonthlyListening(
    int trackId, {
    required DateTime from,
  }) {
    return customSelect(
      "SELECT strftime('%Y-%m', started_at, 'unixepoch', 'localtime') "
      'AS month, SUM(listened_ms) AS ms FROM listening_sessions '
      'WHERE track_id = ? AND started_at >= ? GROUP BY month',
      variables: [
        Variable.withInt(trackId),
        Variable.withInt(from.millisecondsSinceEpoch ~/ 1000),
      ],
      readsFrom: {listeningSessions},
    ).watch().map(
      (rows) => [
        for (final row in rows)
          if (_parseMonth(row.read<String>('month')) case final month?)
            MonthlyListening(
              month: month,
              listenedMs: row.read<int?>('ms') ?? 0,
            ),
      ],
    );
  }

  static DateTime? _parseMonth(String value) {
    final parts = value.split('-');
    if (parts.length != 2) return null;
    final year = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]);
    if (year == null || month == null) return null;
    return DateTime(year, month);
  }

  /// The latest stretches of one track that were actually heard, newest first.
  Stream<List<ListeningSessionEntry>> watchTrackSessions(
    int trackId, {
    int limit = 30,
  }) {
    final query = select(listeningSessions)
      ..where((s) => s.trackId.equals(trackId))
      ..orderBy([
        (s) => OrderingTerm.desc(s.startedAt),
        (s) => OrderingTerm.desc(s.id),
      ])
      ..limit(limit);
    return query.watch();
  }

  // -------------------------------------------------------------------------
  // Playlists
  // -------------------------------------------------------------------------

  Stream<List<PlaylistWithCount>> watchPlaylists() {
    // Counts what the playlist shows: tracks removed from the library keep
    // their slot, but are hidden until they are restored.
    final count = tracks.id.count();
    final query =
        select(playlists).join([
            leftOuterJoin(
              playlistTracks,
              playlistTracks.playlistId.equalsExp(playlists.id),
              useColumns: false,
            ),
            leftOuterJoin(
              tracks,
              tracks.id.equalsExp(playlistTracks.trackId) &
                  tracks.isDeleted.equals(false),
              useColumns: false,
            ),
          ])
          ..addColumns([count])
          ..groupBy([playlists.id])
          ..orderBy([OrderingTerm.asc(playlists.createdAt)]);
    return query
        .map(
          (row) => PlaylistWithCount(
            playlist: row.readTable(playlists),
            trackCount: row.read(count) ?? 0,
          ),
        )
        .watch();
  }

  Stream<Playlist?> watchPlaylist(int id) =>
      (select(playlists)..where((pl) => pl.id.equals(id))).watchSingleOrNull();

  Future<int> createPlaylist(String name) =>
      into(playlists).insert(PlaylistsCompanion(name: Value(name)));

  Future<void> renamePlaylist(int id, String name) =>
      (update(playlists)..where((pl) => pl.id.equals(id))).write(
        PlaylistsCompanion(name: Value(name)),
      );

  /// Pinning stamps the time, so a list pinned later sits after the ones
  /// already pinned instead of reshuffling them.
  Future<void> setPlaylistPinned(int id, {required bool pinned}) =>
      (update(playlists)..where((pl) => pl.id.equals(id))).write(
        PlaylistsCompanion(pinnedAt: Value(pinned ? DateTime.now() : null)),
      );

  Future<void> deletePlaylist(int id) async {
    await transaction(() async {
      await (delete(
        playlistTracks,
      )..where((pt) => pt.playlistId.equals(id))).go();
      await (delete(playlists)..where((pl) => pl.id.equals(id))).go();
    });
  }

  Stream<List<Track>> watchPlaylistTracks(int playlistId) {
    final query =
        select(playlistTracks).join([
            innerJoin(tracks, tracks.id.equalsExp(playlistTracks.trackId)),
          ])
          ..where(
            playlistTracks.playlistId.equals(playlistId) &
                tracks.isDeleted.equals(false),
          )
          ..orderBy([OrderingTerm.asc(playlistTracks.position)]);
    return query.map((row) => row.readTable(tracks)).watch();
  }

  Future<void> addTrackToPlaylist(int playlistId, int trackId) =>
      addTracksToPlaylist(playlistId, [trackId]);

  /// Append a whole selection in one pass, keeping [trackIds] in the order
  /// they were picked. Ids already on the playlist are skipped, and the
  /// returned count is how many rows were actually new.
  ///
  /// Ids whose row is gone — merged or deleted while a picker was open — are
  /// skipped too: OR IGNORE does not cover the foreign key, so one of them
  /// would fail the whole selection.
  ///
  /// The picker hands over fifty tracks at a time, so the position is walked
  /// forward once here instead of being looked up per track.
  Future<int> addTracksToPlaylist(int playlistId, List<int> trackIds) async {
    if (trackIds.isEmpty) return 0;
    return transaction(() async {
      final existing = await (select(
        playlistTracks,
      )..where((pt) => pt.playlistId.equals(playlistId))).get();
      final present = {for (final row in existing) row.trackId};
      final known = {for (final t in await tracksByIds(trackIds)) t.id};
      var position = -1;
      for (final row in existing) {
        if (row.position > position) position = row.position;
      }

      final rows = <PlaylistTracksCompanion>[];
      for (final trackId in trackIds) {
        if (!known.contains(trackId) || !present.add(trackId)) continue;
        rows.add(
          PlaylistTracksCompanion(
            playlistId: Value(playlistId),
            trackId: Value(trackId),
            position: Value(++position),
          ),
        );
      }
      if (rows.isEmpty) return 0;
      await batch(
        (b) =>
            b.insertAll(playlistTracks, rows, mode: InsertMode.insertOrIgnore),
      );
      return rows.length;
    });
  }

  /// Create a playlist and fill it in one step, for the "new playlist" picker.
  /// All or nothing, so a failure leaves no empty playlist behind.
  Future<int> createPlaylistWithTracks(String name, List<int> trackIds) =>
      transaction(() async {
        final id = await createPlaylist(name);
        await addTracksToPlaylist(id, trackIds);
        return id;
      });

  Future<void> removeTrackFromPlaylist(int playlistId, int trackId) async {
    await (delete(playlistTracks)..where(
          (pt) => pt.playlistId.equals(playlistId) & pt.trackId.equals(trackId),
        ))
        .go();
    await _normalizePositions(playlistId);
  }

  /// Persist a full reorder: [orderedTrackIds] is the new order.
  Future<void> reorderPlaylist(int playlistId, List<int> orderedTrackIds) {
    return transaction(() async {
      for (var i = 0; i < orderedTrackIds.length; i++) {
        await (update(playlistTracks)..where(
              (pt) =>
                  pt.playlistId.equals(playlistId) &
                  pt.trackId.equals(orderedTrackIds[i]),
            ))
            .write(PlaylistTracksCompanion(position: Value(i)));
      }
    });
  }

  Future<void> _normalizePositions(int playlistId) async {
    final rows =
        await (select(playlistTracks)
              ..where((pt) => pt.playlistId.equals(playlistId))
              ..orderBy([(pt) => OrderingTerm.asc(pt.position)]))
            .get();
    await transaction(() async {
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].position != i) {
          await (update(playlistTracks)..where(
                (pt) =>
                    pt.playlistId.equals(playlistId) &
                    pt.trackId.equals(rows[i].trackId),
              ))
              .write(PlaylistTracksCompanion(position: Value(i)));
        }
      }
    });
  }

  // -------------------------------------------------------------------------
  // Smart playlists
  // -------------------------------------------------------------------------
  //
  // Only storage lives here. Turning the stored rules into a query needs the
  // rule model, so that part sits with the feature:
  // features/playlists/services/smart_playlist_query.dart.

  Stream<List<SmartPlaylist>> watchSmartPlaylists() {
    final query = select(smartPlaylists)
      ..orderBy([(sp) => OrderingTerm.asc(sp.createdAt)]);
    return query.watch();
  }

  Stream<SmartPlaylist?> watchSmartPlaylist(int id) => (select(
    smartPlaylists,
  )..where((sp) => sp.id.equals(id))).watchSingleOrNull();

  Future<int> createSmartPlaylist(String name, String rulesJson) =>
      into(smartPlaylists).insert(
        SmartPlaylistsCompanion(name: Value(name), rulesJson: Value(rulesJson)),
      );

  Future<void> updateSmartPlaylist(int id, String name, String rulesJson) =>
      (update(smartPlaylists)..where((sp) => sp.id.equals(id))).write(
        SmartPlaylistsCompanion(name: Value(name), rulesJson: Value(rulesJson)),
      );

  Future<void> setSmartPlaylistPinned(int id, {required bool pinned}) =>
      (update(smartPlaylists)..where((sp) => sp.id.equals(id))).write(
        SmartPlaylistsCompanion(
          pinnedAt: Value(pinned ? DateTime.now() : null),
        ),
      );

  Future<void> deleteSmartPlaylist(int id) =>
      (delete(smartPlaylists)..where((sp) => sp.id.equals(id))).go();

  // -------------------------------------------------------------------------
  // Backup
  // -------------------------------------------------------------------------

  Future<void> recordStart(int id) => customUpdate(
    'UPDATE tracks SET start_count=start_count+1 WHERE id=?',
    variables: [Variable.withInt(id)],
    updates: {tracks},
  );
  Future<void> recordSkip(int id) => customUpdate(
    'UPDATE tracks SET skip_count=skip_count+1 WHERE id=?',
    variables: [Variable.withInt(id)],
    updates: {tracks},
  );
  Future<void> setRating(int id, int rating) =>
      (update(tracks)..where((t) => t.id.equals(id))).write(
        TracksCompanion(rating: Value(rating.clamp(0, 5))),
      );
  Future<void> setCalculatedGain(int id, double gain) =>
      (update(tracks)..where((t) => t.id.equals(id))).write(
        TracksCompanion(replayGainDb: Value(gain)),
      );

  /// Write a consistent snapshot of the database to [targetPath] while the
  /// database stays open (VACUUM INTO gives a clean, compacted copy).
  Future<void> exportTo(String targetPath) async {
    final target = File(targetPath);
    if (await target.exists()) {
      await target.delete();
    }
    await customStatement('VACUUM INTO ?', [targetPath]);
  }
}
