import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/database/database.dart';
import '../../../core/database/database_provider.dart';
import '../../library/views/track_list_screen.dart';

/// Adds a session to the hours of the day it was heard in, splitting it at each
/// full hour instead of attributing a long mix to its start.
@visibleForTesting
void addToHours(List<int> hours, DateTime startedAt, int listenedMs) {
  var start = startedAt;
  var remaining = listenedMs;
  while (remaining > 0) {
    // Counted from the clock face rather than to `DateTime(…, hour + 1)`: in
    // the hour that repeats when clocks go back, that can name a moment which
    // has already passed, and the loop would never end.
    final intoHour =
        start.minute * Duration.millisecondsPerMinute +
        start.second * Duration.millisecondsPerSecond +
        start.millisecond;
    final part = min(remaining, Duration.millisecondsPerHour - intoHour);
    hours[start.hour] += part;
    remaining -= part;
    start = start.add(Duration(milliseconds: part));
  }
}

/// Live, so a track removed from the forgotten list leaves it.
final listeningExtrasProvider = StreamProvider.autoDispose<Map<String, Object>>(
  (ref) {
    final db = ref.watch(databaseProvider);
    return db.watchLibrary().asyncMap((tracks) => _extras(db, tracks));
  },
);

Future<Map<String, Object>> _extras(AppDatabase db, List<Track> tracks) async {
  final sessions = await db.select(db.listeningSessions).get();
  // Removed tracks too: their listening time still counts, so it needs a genre.
  final genreOf = {
    for (final t in await db.select(db.tracks).get()) t.id: t.genre,
  };
  final hours = List<int>.filled(24, 0);
  final genres = <String, int>{};
  for (final session in sessions) {
    addToHours(hours, session.startedAt, session.listenedMs);
    final tagged = genreOf[session.trackId] ?? '';
    final genre = tagged.trim().isEmpty ? 'Unknown genre' : tagged;
    genres.update(
      genre,
      (v) => v + session.listenedMs,
      ifAbsent: () => session.listenedMs,
    );
  }
  final cutoff = DateTime.now().subtract(const Duration(days: 183));
  final forgotten = tracks
      .where(
        (t) =>
            (t.isFavorite || t.totalPlayCount >= 10) &&
            (t.lastPlayed ?? t.dateAdded).isBefore(cutoff),
      )
      .toList();
  return {
    'hours': hours,
    'genres': genres,
    'forgotten': forgotten,
    'tracks': tracks.where((t) => t.startCount > 0).toList()
      ..sort(
        (a, b) =>
            (b.skipCount / b.startCount).compareTo(a.skipCount / a.startCount),
      ),
  };
}

class ListeningExtrasScreen extends ConsumerWidget {
  const ListeningExtrasScreen({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final result = ref.watch(listeningExtrasProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Listening patterns')),
      body: result.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('$e')),
        data: (data) {
          final hours = data['hours'] as List<int>;
          final genres = (data['genres'] as Map<String, int>).entries.toList()
            ..sort((a, b) => b.value.compareTo(a.value));
          final tracks = data['tracks'] as List<Track>;
          final forgotten = data['forgotten'] as List<Track>;
          final peak = hours.fold<int>(0, (a, b) => a > b ? a : b);
          return ListView.builder(
            itemCount: 28 + genres.length + tracks.length,
            itemBuilder: (context, index) {
              if (index == 0) {
                return const ListTile(
                  title: Text('Listening by hour'),
                  subtitle: Text('Measured time, in local time'),
                );
              }
              if (index <= 24) {
                final i = index - 1;
                return ListTile(
                  dense: true,
                  title: Text('${i.toString().padLeft(2, '0')}:00'),
                  subtitle: LinearProgressIndicator(
                    value: peak == 0 ? 0 : hours[i] / peak,
                  ),
                  trailing: Text('${(hours[i] / 60000).round()} min'),
                );
              }
              if (index == 25) return const ListTile(title: Text('Genres'));
              if (index < 26 + genres.length) {
                final g = genres[index - 26];
                return ListTile(
                  title: Text(g.key),
                  trailing: Text('${(g.value / 60000).round()} min'),
                );
              }
              if (index == 26 + genres.length) {
                return ListTile(
                  title: const Text('Forgotten favourites'),
                  subtitle: Text(
                    '${forgotten.length} loved or often played tracks unheard for six months',
                  ),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => Consumer(
                        builder: (context, ref, _) => TrackListScreen(
                          title: 'Forgotten favourites',
                          tracks: ref
                              .watch(listeningExtrasProvider)
                              .whenData((d) => d['forgotten'] as List<Track>),
                        ),
                      ),
                    ),
                  ),
                );
              }
              if (index == 27 + genres.length) {
                return const ListTile(
                  title: Text('Skip rate'),
                  subtitle: Text(
                    'Manual skips / starts recorded since this update',
                  ),
                );
              }
              final t = tracks[index - 28 - genres.length];
              return ListTile(
                title: Text(t.title),
                subtitle: Text(t.artist),
                trailing: Text(
                  '${(100 * t.skipCount / t.startCount).clamp(0, 100).round()}% · ${t.skipCount}/${t.startCount}',
                ),
              );
            },
          );
        },
      ),
    );
  }
}
