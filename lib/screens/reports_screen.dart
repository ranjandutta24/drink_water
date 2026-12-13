import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../models/water_log.dart';
import '../models/water_settings.dart';
import '../services/file_share_service.dart';
import '../services/pdf_report_service.dart';
import '../services/report_service.dart';
import '../services/step_report.dart';
import '../services/timeline_service.dart';
import '../state/app_state.dart';
import '../state/step_tracker.dart';
import '../theme.dart';
import '../utils/format.dart';
import '../widgets/common.dart';
import '../widgets/shell_nav.dart';
import 'walk_map_screen.dart';

enum _Range { week, month }

class ReportsScreen extends StatefulWidget {
  const ReportsScreen({super.key});

  @override
  State<ReportsScreen> createState() => _ReportsScreenState();
}

class _ReportsScreenState extends State<ReportsScreen> {
  _Range _range = _Range.week;

  /// 0 = current period, 1 = previous, and so on.
  int _offset = 0;

  bool _exporting = false;

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final settings = state.settings;
    final service = ReportService(
      entries: state.waterLog,
      goalMl: settings.dailyGoalMl,
    );
    final report = _range == _Range.week
        ? service.weekReport(weeksAgo: _offset)
        : service.monthReport(monthsAgo: _offset);

    return Scaffold(
      appBar: AppBar(
        leading: const NavMenuButton(),
        title: const Text('Reports'),
        actions: [
          if (_exporting)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 18),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            IconButton(
              tooltip: 'Export as PDF',
              icon: const Icon(Icons.picture_as_pdf_outlined),
              // Exports whatever period is on screen, so the arrows above double
              // as the period picker for the PDF too.
              onPressed: () => _offerExport(report),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 36),
        children: [
          SegmentedButton<_Range>(
            segments: const [
              ButtonSegment(value: _Range.week, label: Text('Weekly')),
              ButtonSegment(value: _Range.month, label: Text('Monthly')),
            ],
            selected: {_range},
            showSelectedIcon: false,
            style: SegmentedButton.styleFrom(
              backgroundColor: AppColors.of(context).panel,
              selectedBackgroundColor: AppColors.of(context).aquaWash,
              selectedForegroundColor: AppColors.of(context).aquaDeep,
              side: BorderSide(color: AppColors.of(context).hairline),
            ),
            onSelectionChanged: (selection) => setState(() {
              _range = selection.first;
              _offset = 0;
            }),
          ),
          const SizedBox(height: 16),
          _PeriodNav(
            label: report.label,
            subtitle: _rangeSubtitle(report),
            canGoForward: _offset > 0,
            onBack: () => setState(() => _offset++),
            onForward: () => setState(() => _offset--),
          ),
          const SizedBox(height: 16),
          _SummaryPanel(report: report, settings: settings),
          const SizedBox(height: 16),
          Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _range == _Range.week
                      ? 'Each day this week'
                      : 'Each day of the month',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 6),
                Text(
                  'The dashed line is your ${formatVolume(settings.dailyGoalMl, settings)} goal.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 18),
                SizedBox(
                  height: 190,
                  child: _range == _Range.week
                      ? _WeekBars(report: report, settings: settings)
                      : _MonthBars(report: report, settings: settings),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _StreakPanel(service: service),
          const SizedBox(height: 16),
          _ExtremesPanel(report: report, settings: settings),
          // Listens on its own so a live step count does not rebuild the water
          // charts above it every second.
          ListenableBuilder(
            listenable: StepTracker.instance,
            builder: (context, _) => _StepsPanel(
              period: StepTracker.instance.report.period(report.start, report.end),
              goal: StepTracker.instance.goal,
              monthly: _range == _Range.month,
            ),
          ),
          if (state.medicineLog.isNotEmpty) ...[
            const SizedBox(height: 16),
            _MedicinePanel(state: state, report: report),
          ],
        ],
      ),
    );
  }

  String _rangeSubtitle(PeriodReport report) {
    if (_range == _Range.week) {
      return '${report.start.day} ${monthShort(report.start)} – '
          '${report.end.day} ${monthShort(report.end)}';
    }
    return '${report.days.length} days';
  }

  // --- PDF export -----------------------------------------------------------

  Future<void> _offerExport(PeriodReport report) async {
    final palette = AppColors.of(context);
    final choice = await showModalBottomSheet<_ExportChoice>(
      context: context,
      backgroundColor: palette.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            SectionHeader(title: '${report.label} as a PDF'),
            ListTile(
              leading: const Icon(Icons.share_outlined),
              title: const Text('Share'),
              subtitle: const Text('Send it to another app'),
              onTap: () =>
                  Navigator.of(sheetContext).pop(_ExportChoice.share),
            ),
            ListTile(
              leading: const Icon(Icons.save_alt),
              title: const Text('Save to a folder'),
              subtitle: const Text('Pick where the file goes'),
              onTap: () => Navigator.of(sheetContext).pop(_ExportChoice.save),
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );

    if (choice == null || !mounted) return;
    await _exportPdf(report, choice);
  }

  Future<void> _exportPdf(PeriodReport report, _ExportChoice choice) async {
    final state = AppScope.read(context);
    setState(() => _exporting = true);
    try {
      // The same TimelineService the dashboard uses, so the adherence figures in
      // the PDF match what the day view showed.
      final adherence = TimelineService(
        entries: state.waterLog,
        intakes: state.medicineLog,
        medicines: state.medicines,
        goalMl: state.settings.dailyGoalMl,
      ).adherenceBetween(report.start, report.end);

      final bytes = await PdfReportService.build(
        report: report,
        settings: state.settings,
        adherence: adherence,
        currentStreak: ReportService(
          entries: state.waterLog,
          goalMl: state.settings.dailyGoalMl,
        ).currentStreak,
        // The same dates as the report, so the PDF's step column lines up with
        // its water rows.
        steps: StepTracker.instance.report.period(report.start, report.end),
        stepGoal: StepTracker.instance.goal,
        use24h: state.settings.use24hClock,
      );
      final fileName = PdfReportService.suggestedFileName(report);

      if (choice == _ExportChoice.share) {
        await FileShareService.share(
          bytes,
          fileName,
          subject: 'Hydration report — ${report.label}',
        );
        return;
      }

      final outcome = await FileShareService.save(
        bytes,
        fileName,
        dialogTitle: 'Save your report',
      );
      if (!mounted) return;
      switch (outcome.status) {
        case SaveStatus.saved:
          _snack('Report saved as $fileName');
        case SaveStatus.savedToAppFolder:
          _snack('Saved inside the app folder: ${outcome.path}');
        case SaveStatus.cancelled:
          break;
        case SaveStatus.failed:
          _snack('Could not save the report. (${outcome.error})');
      }
    } catch (error) {
      if (mounted) _snack('Could not build the report. ($error)');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  void _snack(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }
}

enum _ExportChoice { share, save }

class _PeriodNav extends StatelessWidget {
  const _PeriodNav({
    required this.label,
    required this.subtitle,
    required this.canGoForward,
    required this.onBack,
    required this.onForward,
  });

  final String label;
  final String subtitle;
  final bool canGoForward;
  final VoidCallback onBack;
  final VoidCallback onForward;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        IconButton(
          tooltip: 'Earlier',
          onPressed: onBack,
          icon: const Icon(Icons.chevron_left),
        ),
        Expanded(
          child: Column(
            children: [
              Text(label, style: Theme.of(context).textTheme.titleLarge),
              Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
        IconButton(
          tooltip: 'Later',
          onPressed: canGoForward ? onForward : null,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }
}

class _SummaryPanel extends StatelessWidget {
  const _SummaryPanel({required this.report, required this.settings});

  final PeriodReport report;
  final WaterSettings settings;

  @override
  Widget build(BuildContext context) {
    final rate = (report.goalHitRate * 100).round();

    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: StatTile(
                  value: formatVolume(report.totalMl, settings),
                  label: 'total',
                ),
              ),
              Expanded(
                child: StatTile(
                  value: formatVolume(report.averageMl, settings),
                  label: 'daily average',
                ),
              ),
              Expanded(
                child: StatTile(
                  value: '${report.goalsMet}/${report.daysElapsed}',
                  label: 'days on goal',
                  color: report.goalsMet > 0
                      ? AppColors.of(context).kelp
                      : AppColors.of(context).ink,
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: report.goalHitRate.clamp(0.0, 1.0),
              minHeight: 8,
              backgroundColor: AppColors.of(context).aquaWash,
              valueColor: AlwaysStoppedAnimation(AppColors.of(context).kelp),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            report.daysElapsed == 0
                ? 'This period has not started yet.'
                : 'You hit your goal on $rate% of the days so far.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

class _WeekBars extends StatelessWidget {
  const _WeekBars({required this.report, required this.settings});

  final PeriodReport report;
  final WaterSettings settings;

  @override
  Widget build(BuildContext context) {
    final maxValue = _chartMax(report, settings);

    return BarChart(
      BarChartData(
        maxY: maxValue,
        alignment: BarChartAlignment.spaceAround,
        barTouchData: BarTouchData(
          touchTooltipData: BarTouchTooltipData(
            getTooltipColor: (_) => AppColors.of(context).ink,
            getTooltipItem: (group, groupIndex, rod, rodIndex) {
              final day = report.days[group.x];
              return BarTooltipItem(
                '${formatDayLabel(day.date)}\n'
                '${formatVolume(day.totalMl, settings)}',
                TextStyle(color: AppColors.of(context).panel, fontSize: 12),
              );
            },
          ),
        ),
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: maxValue / 3,
          getDrawingHorizontalLine: (_) =>
              FlLine(color: AppColors.of(context).hairline, strokeWidth: 1),
        ),
        borderData: FlBorderData(show: false),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(),
          rightTitles: const AxisTitles(),
          leftTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 30,
              getTitlesWidget: (value, meta) {
                final index = value.toInt();
                if (index < 0 || index >= report.days.length) {
                  return const SizedBox.shrink();
                }
                final day = report.days[index].date;
                final isToday = _isToday(day);
                return Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    weekdayShort(day),
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: isToday ? FontWeight.w700 : FontWeight.w500,
                      color: isToday
                          ? AppColors.of(context).aquaDeep
                          : AppColors.of(context).inkSoft,
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        extraLinesData: ExtraLinesData(
          horizontalLines: [
            HorizontalLine(
              y: settings.dailyGoalMl.toDouble(),
              color: AppColors.of(context).kelp.withValues(alpha: 0.7),
              strokeWidth: 1.4,
              dashArray: const [5, 4],
            ),
          ],
        ),
        barGroups: [
          for (var i = 0; i < report.days.length; i++)
            BarChartGroupData(
              x: i,
              barRods: [
                BarChartRodData(
                  toY: report.days[i].totalMl.toDouble(),
                  width: 20,
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(6),
                  ),
                  color: report.days[i].goalMet
                      ? AppColors.of(context).kelp
                      : AppColors.of(context).aqua,
                  backDrawRodData: BackgroundBarChartRodData(
                    show: true,
                    toY: maxValue,
                    color: AppColors.of(context).canvas,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _MonthBars extends StatelessWidget {
  const _MonthBars({required this.report, required this.settings});

  final PeriodReport report;
  final WaterSettings settings;

  @override
  Widget build(BuildContext context) {
    final maxValue = _chartMax(report, settings);

    return BarChart(
      BarChartData(
        maxY: maxValue,
        alignment: BarChartAlignment.spaceBetween,
        barTouchData: BarTouchData(
          touchTooltipData: BarTouchTooltipData(
            getTooltipColor: (_) => AppColors.of(context).ink,
            getTooltipItem: (group, groupIndex, rod, rodIndex) {
              final day = report.days[group.x];
              return BarTooltipItem(
                '${day.date.day} ${monthShort(day.date)}\n'
                '${formatVolume(day.totalMl, settings)}',
                TextStyle(color: AppColors.of(context).panel, fontSize: 12),
              );
            },
          ),
        ),
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: maxValue / 3,
          getDrawingHorizontalLine: (_) =>
              FlLine(color: AppColors.of(context).hairline, strokeWidth: 1),
        ),
        borderData: FlBorderData(show: false),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(),
          rightTitles: const AxisTitles(),
          leftTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 28,
              getTitlesWidget: (value, meta) {
                final index = value.toInt();
                final dayNumber = index + 1;
                // Only label every 5th day, otherwise the axis is unreadable.
                if (dayNumber != 1 && dayNumber % 5 != 0) {
                  return const SizedBox.shrink();
                }
                return Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '$dayNumber',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppColors.of(context).inkSoft,
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        extraLinesData: ExtraLinesData(
          horizontalLines: [
            HorizontalLine(
              y: settings.dailyGoalMl.toDouble(),
              color: AppColors.of(context).kelp.withValues(alpha: 0.7),
              strokeWidth: 1.4,
              dashArray: const [5, 4],
            ),
          ],
        ),
        barGroups: [
          for (var i = 0; i < report.days.length; i++)
            BarChartGroupData(
              x: i,
              barRods: [
                BarChartRodData(
                  toY: report.days[i].totalMl.toDouble(),
                  width: 6,
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(3),
                  ),
                  color: report.days[i].goalMet
                      ? AppColors.of(context).kelp
                      : AppColors.of(context).aqua,
                ),
              ],
            ),
        ],
      ),
    );
  }
}

double _chartMax(PeriodReport report, WaterSettings settings) {
  final peak = report.peakMl;
  final goal = settings.dailyGoalMl;
  final base = (peak > goal ? peak : goal).toDouble();
  // Head-room above the tallest bar so the goal line never sits on the ceiling.
  return base * 1.18;
}

bool _isToday(DateTime date) {
  final now = DateTime.now();
  return date.year == now.year &&
      date.month == now.month &&
      date.day == now.day;
}

class _StreakPanel extends StatelessWidget {
  const _StreakPanel({required this.service});

  final ReportService service;

  @override
  Widget build(BuildContext context) {
    return Panel(
      child: Row(
        children: [
          Expanded(
            child: StatTile(
              value: '${service.currentStreak}',
              label: 'day streak now',
              color: AppColors.of(context).aquaDeep,
            ),
          ),
          Expanded(
            child: StatTile(
              value: '${service.bestStreak}',
              label: 'best streak',
            ),
          ),
        ],
      ),
    );
  }
}

class _ExtremesPanel extends StatelessWidget {
  const _ExtremesPanel({required this.report, required this.settings});

  final PeriodReport report;
  final WaterSettings settings;

  @override
  Widget build(BuildContext context) {
    final best = report.bestDay;
    final worst = report.worstDay;
    if (best == null || best.totalMl == 0) {
      return const EmptyState(
        icon: Icons.insights_outlined,
        title: 'Nothing to chart yet',
        message: 'Log a few drinks and your weekly pattern will show up here.',
      );
    }

    return Panel(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          ListTile(
            leading: Icon(Icons.trending_up, color: AppColors.of(context).kelp),
            title: Text('Best day: ${formatDayLabel(best.date)}'),
            trailing: Text(
              formatVolume(best.totalMl, settings),
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          if (worst != null && worst.date != best.date) ...[
            const Divider(height: 1),
            ListTile(
              leading: Icon(
                Icons.trending_down,
                color: AppColors.of(context).clay,
              ),
              title: Text('Lightest day: ${formatDayLabel(worst.date)}'),
              trailing: Text(
                formatVolume(worst.totalMl, settings),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _MedicinePanel extends StatelessWidget {
  const _MedicinePanel({required this.state, required this.report});

  final AppState state;
  final PeriodReport report;

  @override
  Widget build(BuildContext context) {
    final start = DateTime(
      report.start.year,
      report.start.month,
      report.start.day,
    );
    final end = DateTime(
      report.end.year,
      report.end.month,
      report.end.day,
    ).add(const Duration(days: 1));

    // Joined against the surviving medicines so a record whose medicine is gone
    // is not counted here while the day view, which walks the medicine list, has
    // no row for it — the same period could otherwise show two different totals
    // on two screens. Deleting a medicine now takes its doses with it, so this
    // only matters for installs that already had orphans.
    final known = {for (final medicine in state.medicines) medicine.id};
    final inPeriod = state.medicineLog.where(
      (intake) =>
          known.contains(intake.medicineId) &&
          // Not isAfter: a dose logged exactly at midnight belongs to the day
          // that is starting, and isAfter dropped it from both periods.
          !intake.timestamp.isBefore(start) &&
          intake.timestamp.isBefore(end),
    );
    final taken = inPeriod.where((intake) => !intake.skipped).length;
    final skipped = inPeriod.where((intake) => intake.skipped).length;

    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Medicines this period',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: StatTile(
                  value: '$taken',
                  label: 'doses taken',
                  color: AppColors.of(context).kelp,
                ),
              ),
              Expanded(
                child: StatTile(
                  value: '$skipped',
                  label: 'doses skipped',
                  color: skipped > 0
                      ? AppColors.of(context).clay
                      : AppColors.of(context).ink,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The period's steps, with the day's route a tap away.
class _StepsPanel extends StatelessWidget {
  const _StepsPanel({
    required this.period,
    required this.goal,
    required this.monthly,
  });

  final StepPeriod period;
  final int goal;
  final bool monthly;

  @override
  Widget build(BuildContext context) {
    final tracker = StepTracker.instance;
    final hasData = period.total > 0 || period.walks.isNotEmpty;
    // A phone that has never counted gets no empty chart in its reports.
    if (!hasData && tracker.access != StepAccess.granted) {
      return const SizedBox.shrink();
    }

    final palette = AppColors.of(context);
    final best = period.best;
    final elapsed = period.daysElapsed;
    final routedDays = {
      for (final walk in period.walks)
        if (walk.hasRoute) walk.dayKey,
    };

    void openDay(StepDay day) {
      final walks = tracker.walksOn(day.date).where((walk) => walk.hasRoute);
      if (walks.isEmpty) return;
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => WalkMapScreen(day: day.date, initialWalkId: walks.first.id),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Steps', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              routedDays.isEmpty
                  ? 'The dashed line is your ${formatSteps(goal)}-step goal.'
                  : 'The dashed line is your ${formatSteps(goal)}-step goal. '
                        'Days marked with a dot have a recorded route — tap one '
                        'to see it.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: StatTile(value: formatSteps(period.total), label: 'total'),
                ),
                Expanded(
                  child: StatTile(
                    value: formatSteps(period.average),
                    label: 'daily average',
                  ),
                ),
                Expanded(
                  child: StatTile(
                    value: elapsed == 0 ? '—' : '${period.goalDays}/$elapsed',
                    label: 'goal days',
                    color: palette.kelp,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            SizedBox(
              height: 170,
              child: _StepBars(
                period: period,
                goal: goal,
                monthly: monthly,
                routedDays: routedDays,
                onTap: openDay,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              [
                if (best != null)
                  'Best day ${formatDayLabel(best.date)}, ${formatSteps(best.steps)} steps',
                '≈ ${formatDistance(period.estimatedMetres)} on foot',
                if (period.walks.isNotEmpty)
                  '${period.walks.length} recorded '
                      '${period.walks.length == 1 ? 'walk' : 'walks'}, '
                      '${formatDistance(period.walkedMetres)}',
              ].join(' · '),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _StepBars extends StatelessWidget {
  const _StepBars({
    required this.period,
    required this.goal,
    required this.monthly,
    required this.routedDays,
    required this.onTap,
  });

  final StepPeriod period;
  final int goal;
  final bool monthly;
  final Set<String> routedDays;
  final ValueChanged<StepDay> onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final days = period.days;
    final top = (period.peak > goal ? period.peak : goal).toDouble();
    final maxValue = (top <= 0 ? 1.0 : top) * 1.18;

    return BarChart(
      BarChartData(
        maxY: maxValue,
        alignment: monthly
            ? BarChartAlignment.spaceBetween
            : BarChartAlignment.spaceAround,
        barTouchData: BarTouchData(
          touchCallback: (event, response) {
            if (event is! FlTapUpEvent) return;
            final index = response?.spot?.touchedBarGroupIndex;
            if (index == null || index < 0 || index >= days.length) return;
            onTap(days[index]);
          },
          touchTooltipData: BarTouchTooltipData(
            getTooltipColor: (_) => palette.ink,
            getTooltipItem: (group, groupIndex, rod, rodIndex) {
              final day = days[group.x];
              return BarTooltipItem(
                '${formatDayLabel(day.date)}\n${formatSteps(day.steps)} steps',
                TextStyle(color: palette.panel, fontSize: 12),
              );
            },
          ),
        ),
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: maxValue / 3,
          getDrawingHorizontalLine: (_) =>
              FlLine(color: palette.hairline, strokeWidth: 1),
        ),
        borderData: FlBorderData(show: false),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(),
          rightTitles: const AxisTitles(),
          leftTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 34,
              getTitlesWidget: (value, meta) {
                final index = value.toInt();
                if (index < 0 || index >= days.length) {
                  return const SizedBox.shrink();
                }
                final day = days[index];
                final routed = routedDays.contains(WaterEntry.dayKeyFor(day.date));
                final dayNumber = index + 1;
                final labelled = !monthly || dayNumber == 1 || dayNumber % 5 == 0;
                return Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        labelled
                            ? (monthly ? '${day.date.day}' : weekdayShort(day.date))
                            : '',
                        style: TextStyle(
                          fontSize: monthly ? 11 : 11.5,
                          fontWeight: _isToday(day.date)
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: _isToday(day.date)
                              ? palette.aquaDeep
                              : palette.inkSoft,
                        ),
                      ),
                      const SizedBox(height: 3),
                      // The route marker: small enough to sit under a month of
                      // bars, there so the tap has somewhere to point.
                      Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: routed ? palette.kelp : Colors.transparent,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
        extraLinesData: ExtraLinesData(
          horizontalLines: [
            if (goal > 0)
              HorizontalLine(
                y: goal.toDouble(),
                color: palette.kelp.withValues(alpha: 0.7),
                strokeWidth: 1.4,
                dashArray: const [5, 4],
              ),
          ],
        ),
        barGroups: [
          for (var i = 0; i < days.length; i++)
            BarChartGroupData(
              x: i,
              barRods: [
                BarChartRodData(
                  toY: days[i].steps.toDouble(),
                  width: monthly ? 6 : 20,
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(monthly ? 3 : 6),
                  ),
                  color: days[i].goalMet ? palette.kelp : palette.aqua,
                ),
              ],
            ),
        ],
      ),
    );
  }
}
