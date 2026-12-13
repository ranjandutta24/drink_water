import 'package:flutter/material.dart';

import '../models/water_log.dart';
import '../models/water_settings.dart';
import '../services/report_service.dart';
import '../services/timeline_service.dart';
import '../state/app_state.dart';
import '../state/step_tracker.dart';
import '../theme.dart';
import '../utils/format.dart';
import '../widgets/common.dart';
import '../widgets/day_timeline_view.dart';
import '../widgets/hydration_calendar.dart';
import '../widgets/shell_nav.dart';
import 'share_card_screen.dart';
import 'walk_map_screen.dart';

/// The home screen: pick a day, see what happened on it.
///
/// The calendar and the timeline are two views of the same selection — tapping a
/// day in the strip is what "any specific date" means here, so there is no
/// separate date picker screen to keep in sync.
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  DateTime _selected = _today();

  static DateTime _today() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  bool get _isToday => _selected == _today();

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final settings = state.settings;
    final reports = ReportService(
      entries: state.waterLog,
      goalMl: settings.dailyGoalMl,
    );
    final timeline = TimelineService(
      entries: state.waterLog,
      intakes: state.medicineLog,
      medicines: state.medicines,
      goalMl: settings.dailyGoalMl,
    ).forDay(_selected);

    return Scaffold(
      appBar: AppBar(
        leading: const NavMenuButton(),
        title: const Text('Dashboard'),
        actions: [
          IconButton(
            tooltip: 'Share this day',
            icon: const Icon(Icons.ios_share),
            onPressed: timeline.isEmpty
                ? null
                : () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ShareCardScreen(
                        timeline: timeline,
                        settings: settings,
                        // Only today's card can honestly claim a live streak.
                        streak: _isToday ? reports.currentStreak : 0,
                      ),
                    ),
                  ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 36),
        children: [
          HydrationCalendar(
            selected: _selected,
            onSelect: (day) => setState(() => _selected = day),
            totalsByDay: reports.totalsByDay,
            goalMl: settings.dailyGoalMl,
            firstLoggedDay: _firstLoggedDay(state.waterLog),
          ),
          const SizedBox(height: 18),
          _DaySummary(timeline: timeline, settings: settings),
          // Its own listener: the count moves with every step while the app is
          // open, and that must not rebuild the whole dashboard each time.
          ListenableBuilder(
            listenable: StepTracker.instance,
            builder: (context, _) => _StepsSummary(
              day: _selected,
              isToday: _isToday,
            ),
          ),
          const SizedBox(height: 22),
          SectionHeader(
            title: _isToday ? 'Today' : formatDayLabel(_selected),
            trailing: timeline.dosesScheduled > 0
                ? Text(
                    '${timeline.dosesTaken} of ${timeline.dosesScheduled} doses',
                    style: Theme.of(context).textTheme.bodySmall,
                  )
                : null,
          ),
          DayTimelineView(
            timeline: timeline,
            settings: settings,
            // Only today can be answered; a past day is a record, not a form.
            onMarkTaken: _isToday
                ? (dose) => _recordDose(state, dose, skipped: false)
                : null,
            onSkip: _isToday
                ? (dose) => _recordDose(state, dose, skipped: true)
                : null,
          ),
        ],
      ),
    );
  }

  Future<void> _recordDose(
    AppState state,
    DoseEvent dose, {
    required bool skipped,
  }) async {
    // `dose.at` is the slot this row stands for, which is what makes the answer
    // land on this dose alone. Without it a medicine due four times a day would
    // have every remaining row tick itself off along with the one tapped.
    await state.recordMedicineTaken(
      dose.medicine.id,
      scheduledFor: dose.isScheduled ? dose.at : null,
      skipped: skipped,
    );
    if (!mounted) return;
    final clock = formatClock(dose.at, use24h: state.settings.use24hClock);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          skipped
              ? '${dose.medicine.name} at $clock marked as skipped'
              : '${dose.medicine.name} at $clock marked as taken',
        ),
      ),
    );
  }

  /// Oldest day with a drink on it, so the calendar's back arrow stops there
  /// instead of paging into years of blank months.
  DateTime? _firstLoggedDay(List<WaterEntry> log) {
    DateTime? oldest;
    for (final entry in log) {
      if (oldest == null || entry.timestamp.isBefore(oldest)) {
        oldest = entry.timestamp;
      }
    }
    return oldest;
  }
}

class _DaySummary extends StatelessWidget {
  const _DaySummary({required this.timeline, required this.settings});

  final DayTimeline timeline;
  final WaterSettings settings;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final progress = timeline.progress.clamp(0.0, 1.0);

    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatVolume(timeline.waterTotalMl, settings),
                      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      timeline.goalMl <= 0
                          ? 'No goal set'
                          : timeline.goalMet
                          ? 'Goal reached'
                          : '${formatVolume(timeline.remainingMl, settings)} '
                                'short of goal',
                      style: TextStyle(fontSize: 12.5, color: palette.inkSoft),
                    ),
                  ],
                ),
              ),
              if (timeline.goalMet)
                Icon(Icons.check_circle, size: 22, color: palette.kelp),
            ],
          ),
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 7,
              color: palette.aquaWash,
              child: FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: progress,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: timeline.goalMet ? palette.kelp : palette.aqua,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              _Figure(
                value: '${timeline.drinkCount}',
                label: timeline.drinkCount == 1 ? 'drink' : 'drinks',
              ),
              _Figure(
                value: timeline.goalMl <= 0
                    ? '—'
                    : '${(timeline.progress * 100).round()}%',
                label: 'of goal',
              ),
              if (timeline.dosesScheduled > 0)
                _Figure(
                  value: '${timeline.dosesTaken}/${timeline.dosesScheduled}',
                  label: 'doses',
                ),
              if (timeline.dosesMissed > 0)
                _Figure(
                  value: '${timeline.dosesMissed}',
                  label: 'missed',
                  colour: palette.clay,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Figure extends StatelessWidget {
  const _Figure({required this.value, required this.label, this.colour});

  final String value;
  final String label;
  final Color? colour;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: colour ?? palette.ink,
            ),
          ),
          Text(label, style: TextStyle(fontSize: 11, color: palette.inkSoft)),
        ],
      ),
    );
  }
}

/// The selected day's steps, beside the water and doses above.
///
/// Tapping it goes where the detail is: the Steps page for today, the map for a
/// past day that has a recorded route.
class _StepsSummary extends StatelessWidget {
  const _StepsSummary({required this.day, required this.isToday});

  final DateTime day;
  final bool isToday;

  @override
  Widget build(BuildContext context) {
    final tracker = StepTracker.instance;
    final report = tracker.report;
    final steps = report.stepsOn(day);
    final walks = report.walksOn(day);
    final access = tracker.access;

    // Nothing to say on a phone that cannot count and has no history for the
    // day — a tile reading "0 steps" there would only look broken. A phone that
    // could count once access is given keeps the tile, as the way in.
    final canCount = access == StepAccess.granted ||
        access == StepAccess.needsPermission ||
        access == StepAccess.blocked;
    if (steps == 0 && walks.isEmpty && !canCount) return const SizedBox.shrink();

    final palette = AppColors.of(context);
    final goal = tracker.goal;
    final progress = goal <= 0 ? 0.0 : (steps / goal).clamp(0.0, 1.0);
    final met = goal > 0 && steps >= goal;
    final routed = walks.where((walk) => walk.hasRoute).toList();
    final walked = walks.fold(0.0, (sum, walk) => sum + walk.distanceM);

    final String detail;
    if (isToday && access != StepAccess.granted) {
      detail = 'Tap to start counting steps';
    } else if (walks.isEmpty) {
      detail = '≈ ${formatDistance(report.metresFor(steps))} · '
          '${met ? 'goal reached' : 'goal ${formatSteps(goal)}'}';
    } else {
      detail = '${walks.length} ${walks.length == 1 ? 'walk' : 'walks'} · '
          '${formatDistance(walked)} recorded';
    }

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Panel(
        padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
        onTap: () {
          if (!isToday && routed.isNotEmpty) {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => WalkMapScreen(day: day, initialWalkId: routed.first.id),
              ),
            );
          } else {
            ShellNav.maybeOf(context)?.go(ShellDestination.steps);
          }
        },
        child: Row(
          children: [
            SizedBox(
              width: 42,
              height: 42,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  SizedBox.expand(
                    child: CircularProgressIndicator(
                      value: progress,
                      strokeWidth: 4.5,
                      strokeCap: StrokeCap.round,
                      backgroundColor: palette.kelp.withValues(alpha: 0.14),
                      color: met ? palette.kelp : palette.aqua,
                    ),
                  ),
                  Icon(Icons.directions_walk, size: 19, color: palette.kelp),
                ],
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${formatSteps(steps)} steps',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: palette.ink,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    detail,
                    style: TextStyle(fontSize: 12.5, color: palette.inkSoft),
                  ),
                ],
              ),
            ),
            Icon(
              !isToday && routed.isNotEmpty ? Icons.map_outlined : Icons.chevron_right,
              color: palette.inkSoft,
            ),
          ],
        ),
      ),
    );
  }
}
