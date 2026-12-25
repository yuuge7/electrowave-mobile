import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/database.dart';
import '../../../core/database/database_provider.dart';

DateTime _yearStart(int year) => DateTime(year);
DateTime _yearEnd(int year) => DateTime(year + 1);

final yearDailyListeningProvider =
    StreamProvider.family<List<DailyListening>, int>((ref, year) {
      return ref
          .watch(databaseProvider)
          .watchDailyListening(from: _yearStart(year), to: _yearEnd(year));
    });

final yearListenedMsProvider = StreamProvider.family<int, int>((ref, year) {
  return ref
      .watch(databaseProvider)
      .watchTotalListenedMs(from: _yearStart(year), to: _yearEnd(year));
});

final yearDistinctTracksProvider = StreamProvider.family<int, int>((ref, year) {
  return ref
      .watch(databaseProvider)
      .watchDistinctTracksPlayed(from: _yearStart(year), to: _yearEnd(year));
});

final yearTopTracksProvider =
    StreamProvider.family<List<TrackListeningStat>, int>((ref, year) {
      return ref
          .watch(databaseProvider)
          .watchTracksByListeningTime(
            from: _yearStart(year),
            to: _yearEnd(year),
            limit: 5,
          );
    });

final yearTopArtistsProvider = StreamProvider.family<List<TopArtistStat>, int>((
  ref,
  year,
) {
  return ref
      .watch(databaseProvider)
      .watchTopArtists(from: _yearStart(year), to: _yearEnd(year), limit: 5);
});

/// Everything the heatmap and the share card need that has to be derived from
/// the daily rows rather than queried.
class ListeningYearShape {
  const ListeningYearShape({
    required this.byDay,
    required this.busiestDay,
    required this.busiestDayMs,
    required this.activeDays,
    required this.longestStreak,
  });

  factory ListeningYearShape.from(List<DailyListening> days) {
    final byDay = <DateTime, int>{
      for (final entry in days)
        DateTime(entry.day.year, entry.day.month, entry.day.day):
            entry.listenedMs,
    };

    DateTime? busiest;
    var busiestMs = 0;
    for (final entry in byDay.entries) {
      if (entry.value > busiestMs) {
        busiestMs = entry.value;
        busiest = entry.key;
      }
    }

    // Longest run of consecutive days with any listening on them. Counted in
    // UTC: two local midnights are 23 hours apart when the clocks go forward.
    final sorted = byDay.keys.toList()..sort();
    var longest = 0;
    var run = 0;
    DateTime? previous;
    for (final day in sorted) {
      final date = DateTime.utc(day.year, day.month, day.day);
      run = previous != null && date.difference(previous).inDays == 1
          ? run + 1
          : 1;
      if (run > longest) longest = run;
      previous = date;
    }

    return ListeningYearShape(
      byDay: byDay,
      busiestDay: busiest,
      busiestDayMs: busiestMs,
      activeDays: byDay.length,
      longestStreak: longest,
    );
  }

  /// Local midnight → listened milliseconds. Days with no listening are absent.
  final Map<DateTime, int> byDay;
  final DateTime? busiestDay;
  final int busiestDayMs;
  final int activeDays;
  final int longestStreak;

  bool get isEmpty => byDay.isEmpty;
}

final yearShapeProvider = Provider.family<ListeningYearShape, int>((ref, year) {
  final days = ref.watch(yearDailyListeningProvider(year)).value ?? const [];
  return ListeningYearShape.from(days);
});

/// Years that actually have listening data, newest first, always including the
/// current one so the screen is never empty.
final listenedYearsProvider = Provider<List<int>>((ref) {
  final now = DateTime.now().year;
  return [for (var year = now; year >= now - 9; year--) year];
});

// ---------------------------------------------------------------------------
// One day out of the calendar
// ---------------------------------------------------------------------------

/// The day after [day], built from the calendar rather than by adding 24
/// hours — the two disagree on the days the clocks change, and a heatmap cell
/// is a calendar day.
DateTime _dayEnd(DateTime day) => DateTime(day.year, day.month, day.day + 1);

final dayListenedMsProvider = StreamProvider.family<int, DateTime>((ref, day) {
  return ref
      .watch(databaseProvider)
      .watchTotalListenedMs(from: day, to: _dayEnd(day));
});

final dayPlayCountProvider = StreamProvider.family<int, DateTime>((ref, day) {
  return ref
      .watch(databaseProvider)
      .watchPlayCount(from: day, to: _dayEnd(day));
});

final dayDistinctTracksProvider = StreamProvider.family<int, DateTime>((
  ref,
  day,
) {
  return ref
      .watch(databaseProvider)
      .watchDistinctTracksPlayed(from: day, to: _dayEnd(day));
});

final dayTopTracksProvider =
    StreamProvider.family<List<TrackListeningStat>, DateTime>((ref, day) {
      return ref
          .watch(databaseProvider)
          .watchTracksByListeningTime(
            from: day,
            to: _dayEnd(day),
            limit: 8,
          );
    });
