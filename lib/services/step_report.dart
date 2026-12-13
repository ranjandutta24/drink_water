import '../models/steps.dart';
import '../models/water_log.dart';

/// One day's steps against the goal.
class StepDay {
  const StepDay({required this.date, required this.steps, required this.goal});

  final DateTime date;
  final int steps;
  final int goal;

  bool get goalMet => goal > 0 && steps >= goal;

  double get progress => goal <= 0 ? 0 : steps / goal;
}

/// A run of days — a week or a month on the reports screen.
class StepPeriod {
  StepPeriod({required this.days, required this.walks, required this.strideCm});

  final List<StepDay> days;

  /// The walks that started inside the period, newest first.
  final List<WalkSummary> walks;
  final int strideCm;

  int get total => days.fold(0, (sum, day) => sum + day.steps);

  /// Days that have already begun. A future day has no steps yet and must not
  /// drag the average down — the same rule [PeriodReport.averageMl] follows.
  int get daysElapsed {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return days.where((day) => !day.date.isAfter(today)).length;
  }

  int get average {
    final elapsed = daysElapsed;
    if (elapsed == 0) return 0;
    final counted = days.take(elapsed).fold(0, (sum, day) => sum + day.steps);
    return (counted / elapsed).round();
  }

  StepDay? get best {
    StepDay? top;
    for (final day in days) {
      if (day.steps > 0 && (top == null || day.steps > top.steps)) top = day;
    }
    return top;
  }

  int get goalDays => days.where((day) => day.goalMet).length;

  int get peak => days.fold(0, (max, day) => day.steps > max ? day.steps : max);

  /// From the step count and the user's stride: an estimate, labelled as one.
  double get estimatedMetres => total * strideCm / 100;

  /// Measured by GPS, so only the walks that were recorded.
  double get walkedMetres =>
      walks.fold(0.0, (sum, walk) => sum + walk.distanceM);
}

/// Turns the native day buckets into the shapes the screens draw.
///
/// Pure, so the arithmetic is testable without a phone: everything comes in
/// through the constructor and nothing reaches for a channel.
class StepReport {
  const StepReport({
    required this.days,
    required this.goal,
    required this.strideCm,
    this.walks = const [],
  });

  /// `yyyy-MM-dd` → steps, as the native ledger keeps them.
  final Map<String, int> days;
  final int goal;
  final int strideCm;
  final List<WalkSummary> walks;

  int stepsOn(DateTime day) => days[WaterEntry.dayKeyFor(day)] ?? 0;

  StepDay dayOf(DateTime day) {
    final date = DateTime(day.year, day.month, day.day);
    return StepDay(date: date, steps: stepsOn(date), goal: goal);
  }

  double metresFor(int steps) => steps * strideCm / 100;

  List<WalkSummary> walksOn(DateTime day) {
    final key = WaterEntry.dayKeyFor(day);
    return [
      for (final walk in walks)
        if (walk.dayKey == key) walk,
    ];
  }

  /// Every day from [start] to [end], both included.
  ///
  /// Stepped with calendar arithmetic, not by adding 24 hours, so a DST change
  /// inside the range cannot skip or repeat a day.
  StepPeriod period(DateTime start, DateTime end) {
    final first = DateTime(start.year, start.month, start.day);
    final last = DateTime(end.year, end.month, end.day);
    final result = <StepDay>[];
    for (
      var cursor = first;
      !cursor.isAfter(last);
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1)
    ) {
      result.add(dayOf(cursor));
    }
    final keys = {for (final day in result) WaterEntry.dayKeyFor(day.date)};
    return StepPeriod(
      days: result,
      walks: [
        for (final walk in walks)
          if (keys.contains(walk.dayKey)) walk,
      ],
      strideCm: strideCm,
    );
  }

  /// The last seven days ending today, oldest first — the strip on the Steps page.
  StepPeriod lastSevenDays({DateTime? now}) {
    final today = now ?? DateTime.now();
    return period(
      DateTime(today.year, today.month, today.day - 6),
      today,
    );
  }

  /// Consecutive days at or over the goal, ending today. Today only counts once
  /// it is met; until then the streak is the one that ended yesterday, so an
  /// unfinished morning does not read as a broken streak.
  int currentStreak({DateTime? now}) {
    if (goal <= 0) return 0;
    final today = now ?? DateTime.now();
    var cursor = DateTime(today.year, today.month, today.day);
    if (stepsOn(cursor) < goal) {
      cursor = DateTime(cursor.year, cursor.month, cursor.day - 1);
    }
    var streak = 0;
    // Bounded by the ledger's own three-year history.
    while (streak < 1200 && stepsOn(cursor) >= goal) {
      streak++;
      cursor = DateTime(cursor.year, cursor.month, cursor.day - 1);
    }
    return streak;
  }

  /// The oldest day with any steps, so a day picker knows where to stop.
  DateTime? get firstDay {
    String? oldest;
    for (final entry in days.entries) {
      if (entry.value <= 0) continue;
      if (oldest == null || entry.key.compareTo(oldest) < 0) oldest = entry.key;
    }
    for (final walk in walks) {
      if (oldest == null || walk.dayKey.compareTo(oldest) < 0) {
        oldest = walk.dayKey;
      }
    }
    if (oldest == null) return null;
    final parts = oldest.split('-').map(int.parse).toList();
    return DateTime(parts[0], parts[1], parts[2]);
  }
}
