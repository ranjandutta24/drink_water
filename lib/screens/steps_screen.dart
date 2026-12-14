import 'dart:async';
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';

import '../models/steps.dart';
import '../services/step_report.dart';
import '../state/app_state.dart';
import '../state/step_tracker.dart';
import '../theme.dart';
import '../utils/format.dart';
import '../widgets/common.dart';
import '../widgets/shell_nav.dart';
import '../widgets/walking_hero.dart';
import 'walk_map_screen.dart';

/// Today's steps, the last week, the walk recorder, and the walks of any day.
class StepsScreen extends StatefulWidget {
  const StepsScreen({super.key});

  @override
  State<StepsScreen> createState() => _StepsScreenState();
}

class _StepsScreenState extends State<StepsScreen> {
  final StepTracker _tracker = StepTracker.instance;

  DateTime _selected = _today();
  bool _walking = false;
  int _lastCount = -1;
  Timer? _settle;
  bool _busy = false;

  static DateTime _today() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  void initState() {
    super.initState();
    _tracker.addListener(_onSteps);
  }

  @override
  void dispose() {
    _tracker.removeListener(_onSteps);
    _settle?.cancel();
    super.dispose();
  }

  /// The figure walks while steps are arriving and stops a few seconds after
  /// they stop. Watching the count rather than a sensor of its own means the
  /// animation can never disagree with the number underneath it.
  void _onSteps() {
    final count = _tracker.today;
    final previous = _lastCount;
    _lastCount = count;
    if (previous < 0 || count <= previous) return;
    _settle?.cancel();
    _settle = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _walking = false);
    });
    if (!_walking && mounted) setState(() => _walking = true);
  }

  @override
  Widget build(BuildContext context) {
    final use24h = AppScope.of(context).settings.use24hClock;

    return Scaffold(
      appBar: AppBar(
        leading: const NavMenuButton(),
        title: const Text('Steps'),
        actions: [
          IconButton(
            tooltip: 'Goal and counting',
            icon: const Icon(Icons.tune),
            onPressed: () => _openSettings(context),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: _tracker,
        builder: (context, _) {
          final access = _tracker.access;
          final report = _tracker.report;
          final week = report.lastSevenDays();
          final today = _tracker.today;

          return ListView(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 36),
            children: [
              if (access != StepAccess.granted && access != StepAccess.unknown) ...[
                _AccessBanner(
                  access: access,
                  onAllow: _requestAccess,
                  onOpenSettings: _tracker.openAppSettings,
                ),
                const SizedBox(height: 14),
              ],
              _TodayPanel(
                steps: today,
                goal: _tracker.goal,
                walking: _walking,
                dimmed: access != StepAccess.granted,
                metres: report.metresFor(today),
                streak: report.currentStreak(),
                status: _countingStatus(access),
                live: access == StepAccess.granted &&
                    _tracker.backgroundEnabled &&
                    _tracker.counting,
                onStatusTap: () => _openSettings(context),
              ),
              const SizedBox(height: 16),
              _WeekPanel(
                week: week,
                selected: _selected,
                onSelect: (day) => setState(() => _selected = day),
              ),
              const SizedBox(height: 22),
              const SectionHeader(title: 'Record a walk'),
              _WalkRecorderCard(
                walk: _tracker.walk,
                busy: _busy,
                onStart: _startWalk,
                onFinish: _finishWalk,
                onDiscard: _discardWalk,
                onOpenLocation: _tracker.openLocationSettings,
              ),
              const SizedBox(height: 22),
              _WalksForDay(
                day: _selected,
                firstDay: report.firstDay,
                walks: report.walksOn(_selected),
                steps: report.stepsOn(_selected),
                use24h: use24h,
                onDay: (day) => setState(() => _selected = day),
                onOpen: (walk) => _openMap(walk.start, walk.id),
              ),
            ],
          );
        },
      ),
    );
  }

  /// One line under the ring that says whether the count can be trusted with the
  /// app closed. Tapping it opens the switch that changes the answer.
  String? _countingStatus(StepAccess access) {
    if (access != StepAccess.granted) return null;
    if (!_tracker.started) return 'Counting starts now';
    if (!_tracker.backgroundEnabled) return 'Counting only while the app is open';
    return _tracker.counting ? 'Counting in the background' : 'Starting the counter…';
  }

  // --- Actions --------------------------------------------------------------

  Future<void> _requestAccess() async {
    final result = await _tracker.requestAccess();
    if (!mounted) return;
    if (result == StepAccess.blocked) {
      _snack('Allow "Physical activity" for this app in system settings.');
    }
  }

  Future<void> _startWalk() async {
    setState(() => _busy = true);
    try {
      final access = await _tracker.requestLocation();
      if (!mounted) return;
      switch (access) {
        case LocationAccess.granted:
          final error = await _tracker.startWalk();
          if (error != null) _snack(error);
        case LocationAccess.approximate:
          await _explainLocation(
            title: 'Precise location is off',
            message:
                'With approximate location every position is kilometres wide, '
                'so there would be no route to draw. Turn on "Use precise '
                'location" for this app.',
          );
        case LocationAccess.blocked:
          await _explainLocation(
            title: 'Location access is off',
            message:
                'Recording a route needs location while the app is in use. '
                'Android will not ask again, so it has to be turned on in '
                'settings.',
          );
        case LocationAccess.denied:
          _snack('The route needs location access. Steps still count without it.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _explainLocation({required String title, required String message}) async {
    final open = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: _inlineFilled,
            child: const Text('Open settings'),
          ),
        ],
      ),
    );
    if (open == true) await _tracker.openAppSettings();
  }

  Future<void> _finishWalk() async {
    setState(() => _busy = true);
    final saved = await _tracker.finishWalk();
    if (!mounted) return;
    setState(() => _busy = false);
    if (saved == null) {
      _snack('That walk was too short to keep.');
      return;
    }
    setState(() => _selected = _today());
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Walk saved · ${formatDistance(saved.distanceM)} · '
          '${formatSteps(saved.steps)} steps',
        ),
        action: saved.hasRoute
            ? SnackBarAction(
                label: 'View',
                onPressed: () => _openMap(saved.start, saved.id),
              )
            : null,
      ),
    );
  }

  Future<void> _discardWalk() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Discard this walk?'),
        content: const Text(
          'The route recorded so far is thrown away. Steps you took still count '
          'towards today.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep recording'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.of(dialogContext).clay,
            ),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _tracker.discardWalk();
  }

  void _openMap(DateTime day, String? walkId) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WalkMapScreen(day: day, initialWalkId: walkId),
      ),
    );
  }

  void _openSettings(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.of(context).panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => const _StepSettingsSheet(),
    );
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }
}

// --- Access -----------------------------------------------------------------

class _AccessBanner extends StatelessWidget {
  const _AccessBanner({
    required this.access,
    required this.onAllow,
    required this.onOpenSettings,
  });

  final StepAccess access;
  final VoidCallback onAllow;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final (title, message, action, onPressed) = switch (access) {
      StepAccess.unsupported => (
        'No step sensor',
        'This phone has no step counter, so steps cannot be counted. Walks can '
            'still be recorded with GPS below.',
        null,
        null,
      ),
      StepAccess.blocked => (
        'Physical activity is turned off',
        'Android will not ask again. Allow "Physical activity" for this app in '
            'system settings to start counting.',
        'Open settings',
        onOpenSettings,
      ),
      _ => (
        'Count your steps',
        'Steps come from your phone\'s own step sensor, which uses almost no '
            'battery. Nothing leaves this phone.',
        'Allow access',
        onAllow,
      ),
    };

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: palette.noticeWash,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.directions_walk, color: palette.noticeInk, size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 14.5,
                    color: palette.noticeInk,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  message,
                  style: TextStyle(fontSize: 12.5, color: palette.noticeInk),
                ),
                if (action != null && onPressed != null) ...[
                  const SizedBox(height: 10),
                  FilledButton(onPressed: onPressed, child: Text(action)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// --- Today ------------------------------------------------------------------

class _TodayPanel extends StatelessWidget {
  const _TodayPanel({
    required this.steps,
    required this.goal,
    required this.walking,
    required this.dimmed,
    required this.metres,
    required this.streak,
    required this.status,
    required this.live,
    required this.onStatusTap,
  });

  final int steps;
  final int goal;
  final bool walking;
  final bool dimmed;
  final double metres;
  final int streak;
  final String? status;

  /// The background counter is running, so the dot pulses.
  final bool live;
  final VoidCallback onStatusTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final percent = goal <= 0 ? 0 : (steps * 100 / goal).round();
    final remaining = goal - steps;

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: palette.hairline),
        // A wash of the two accents, the ring's own colours, so the panel and
        // the ring read as one object.
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            palette.panel,
            Color.lerp(palette.panel, palette.kelp, 0.07)!,
            Color.lerp(palette.panel, palette.aqua, 0.09)!,
          ],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
      child: Column(
        children: [
          Row(
            children: [
              Text('Today', style: Theme.of(context).textTheme.titleMedium),
              const Spacer(),
              if (status case final text?)
                InkWell(
                  onTap: onStatusTap,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _Pulse(active: live),
                        const SizedBox(width: 6),
                        Text(
                          text,
                          style: TextStyle(fontSize: 11.5, color: palette.inkSoft),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          WalkingHero(
            steps: steps,
            goal: goal,
            walking: walking,
            dimmed: dimmed,
          ),
          Text(
            dimmed
                ? 'Goal ${formatSteps(goal)} steps'
                : remaining > 0
                ? '${formatSteps(remaining)} to go · $percent% of ${formatSteps(goal)}'
                : 'Goal reached · $percent% of ${formatSteps(goal)}',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: remaining <= 0 && !dimmed ? palette.kelp : palette.inkSoft,
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              _HeroFigure(
                icon: Icons.straighten,
                value: '≈ ${formatDistance(metres)}',
                label: 'distance',
              ),
              _HeroFigure(
                icon: Icons.local_fire_department_outlined,
                value: streak == 0 ? '—' : '$streak ${streak == 1 ? 'day' : 'days'}',
                label: 'goal streak',
              ),
              _HeroFigure(
                icon: Icons.flag_outlined,
                value: formatSteps(goal),
                label: 'daily goal',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _HeroFigure extends StatelessWidget {
  const _HeroFigure({required this.icon, required this.value, required this.label});

  final IconData icon;
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    return Expanded(
      child: Column(
        children: [
          Icon(icon, size: 18, color: palette.kelp),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              color: palette.ink,
            ),
          ),
          Text(label, style: TextStyle(fontSize: 11, color: palette.inkSoft)),
        ],
      ),
    );
  }
}

/// A small dot that breathes while the counter is live.
class _Pulse extends StatefulWidget {
  const _Pulse({required this.active});

  final bool active;

  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _controller.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_Pulse old) {
    super.didUpdateWidget(old);
    if (widget.active && !_controller.isAnimating) {
      _controller.repeat(reverse: true);
    } else if (!widget.active && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final colour = widget.active ? palette.kelp : palette.inkSoft;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) => Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: colour.withValues(alpha: widget.active ? 0.55 + 0.45 * _controller.value : 0.6),
          boxShadow: widget.active
              ? [
                  BoxShadow(
                    color: colour.withValues(alpha: 0.35 * _controller.value),
                    blurRadius: 6,
                    spreadRadius: 1.5 * _controller.value,
                  ),
                ]
              : null,
        ),
      ),
    );
  }
}

// --- Week -------------------------------------------------------------------

/// Seven bars, tappable — tapping one picks the day the walks list shows.
///
/// Drawn from plain containers rather than fl_chart: seven bars need no axes,
/// and a bar that is itself the tap target is far easier to hit than a chart's
/// touch zone.
class _WeekPanel extends StatelessWidget {
  const _WeekPanel({
    required this.week,
    required this.selected,
    required this.onSelect,
  });

  final StepPeriod week;
  final DateTime selected;
  final ValueChanged<DateTime> onSelect;

  static const double _barHeight = 92;

  /// The gap plus the weekday label under every bar; the goal line sits on it.
  static const double _labelBand = 30;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final goal = week.days.isEmpty ? 0 : week.days.first.goal;
    final ceiling = [week.peak, goal, 1].reduce((a, b) => a > b ? a : b);
    final goalLine = goal <= 0 ? null : goal / ceiling * _barHeight;

    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Last 7 days',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Text(
                'avg ${formatSteps(week.average)} / day',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 16),
          SizedBox(
            height: _barHeight + _labelBand,
            child: Stack(
              children: [
                if (goalLine != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: _labelBand + goalLine,
                    child: _DashedLine(color: palette.kelp.withValues(alpha: 0.55)),
                  ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    for (final day in week.days)
                      Expanded(
                        child: _DayBar(
                          day: day,
                          fraction: day.steps / ceiling,
                          maxHeight: _barHeight,
                          selected: _sameDay(day.date, selected),
                          today: _sameDay(day.date, DateTime.now()),
                          onTap: () => onSelect(day.date),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DayBar extends StatelessWidget {
  const _DayBar({
    required this.day,
    required this.fraction,
    required this.maxHeight,
    required this.selected,
    required this.today,
    required this.onTap,
  });

  final StepDay day;

  /// Of the chart's ceiling, 0..1.
  final double fraction;
  final double maxHeight;
  final bool selected;
  final bool today;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final colour = day.goalMet ? palette.kelp : palette.aqua;

    // One static node per bar: the label says it all, and excludeSemantics keeps
    // the weekday text and the ink well from adding fragments of their own. The
    // tap is restated here because excluding the children also excludes the
    // InkWell's action.
    return Semantics(
      button: true,
      selected: selected,
      label: '${formatDayLabel(day.date)}, ${formatSteps(day.steps)} steps',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              // A fixed-size box whose fill grows in paint. Animating the
              // box's own height relaid the column out every frame, which is
              // exactly the per-frame churn the Steps page now avoids.
              SizedBox(
                height: maxHeight,
                width: double.infinity,
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(end: fraction.clamp(0.0, 1.0)),
                  duration: const Duration(milliseconds: 600),
                  curve: Curves.easeOutCubic,
                  builder: (context, value, _) => CustomPaint(
                    painter: _BarPainter(
                      fraction: value,
                      visible: day.steps > 0,
                      colour: selected ? colour : colour.withValues(alpha: 0.55),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: 30,
                // 8 above plus 22 here is _WeekPanel._labelBand.
                height: 22,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected ? palette.aquaWash : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  weekdayShort(day.date),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: today || selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? palette.aquaDeep : palette.inkSoft,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DashedLine extends StatelessWidget {
  const _DashedLine({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: const Size(double.infinity, 1.4),
      painter: _DashPainter(color),
    );
  }
}

class _DashPainter extends CustomPainter {
  _DashPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = size.height;
    for (var x = 0.0; x < size.width; x += 9) {
      // 0.0, not 0: double.clamp with an int bound is typed num, and Offset
      // takes doubles.
      canvas.drawLine(Offset(x, 0), Offset((x + 5).clamp(0.0, size.width), 0), paint);
    }
  }

  @override
  bool shouldRepaint(_DashPainter old) => old.color != color;

  @override
  bool shouldRebuildSemantics(_DashPainter old) => false;
}

/// One bar, filled from the bottom.
class _BarPainter extends CustomPainter {
  _BarPainter({required this.fraction, required this.visible, required this.colour});

  final double fraction;

  /// Any steps at all get a sliver, so a 40-step day is not drawn as nothing.
  final bool visible;
  final Color colour;

  @override
  void paint(Canvas canvas, Size size) {
    if (!visible) return;
    final height = (size.height * fraction).clamp(3.0, size.height);
    final rect = Rect.fromLTWH(0, size.height - height, size.width, height);
    canvas.drawRRect(
      RRect.fromRectAndCorners(
        rect,
        topLeft: const Radius.circular(6),
        topRight: const Radius.circular(6),
      ),
      Paint()..color = colour,
    );
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.fraction != fraction || old.visible != visible || old.colour != colour;

  @override
  bool shouldRebuildSemantics(_BarPainter old) => false;
}

// --- Walk recorder ------------------------------------------------------------

class _WalkRecorderCard extends StatelessWidget {
  const _WalkRecorderCard({
    required this.walk,
    required this.busy,
    required this.onStart,
    required this.onFinish,
    required this.onDiscard,
    required this.onOpenLocation,
  });

  final LiveWalk walk;
  final bool busy;
  final VoidCallback onStart;
  final VoidCallback onFinish;
  final VoidCallback onDiscard;
  final VoidCallback onOpenLocation;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);

    if (!walk.active) {
      return Panel(
        child: Row(
          children: [
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                color: palette.kelp.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: Icon(Icons.route, color: palette.kelp),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                'Track your route on a map. GPS runs only until you finish.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            const SizedBox(width: 10),
            FilledButton.icon(
              onPressed: busy ? null : onStart,
              style: _inlineFilled,
              icon: const Icon(Icons.play_arrow_rounded),
              label: const Text('Start'),
            ),
          ],
        ),
      );
    }

    final elapsed = walk.elapsed();
    final pace = formatPace(walk.distanceM, elapsed);

    return Panel(
      accent: palette.kelp,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _Pulse(active: walk.recording),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  walk.interrupted ? 'Recording stopped' : 'Recording your walk',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              _GpsChip(walk: walk, onOpenLocation: onOpenLocation),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            formatStopwatch(elapsed),
            style: TextStyle(
              fontSize: 38,
              fontWeight: FontWeight.w800,
              letterSpacing: -1,
              color: palette.ink,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _HeroFigure(
                icon: Icons.straighten,
                value: formatDistance(walk.distanceM),
                label: 'distance',
              ),
              _HeroFigure(
                icon: Icons.directions_walk,
                value: formatSteps(walk.steps),
                label: 'steps',
              ),
              _HeroFigure(
                icon: Icons.speed,
                value: pace ?? '—',
                label: 'pace',
              ),
            ],
          ),
          if (walk.interrupted) ...[
            const SizedBox(height: 12),
            Text(
              'Android stopped the recorder in the background. Finish to keep '
              'the route so far, or carry on recording.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 14),
          Row(
            children: [
              TextButton(
                onPressed: busy ? null : onDiscard,
                style: TextButton.styleFrom(foregroundColor: palette.clay),
                child: const Text('Discard'),
              ),
              const Spacer(),
              if (walk.interrupted) ...[
                OutlinedButton(
                  onPressed: busy ? null : onStart,
                  style: _inlineOutlined,
                  child: const Text('Carry on'),
                ),
                const SizedBox(width: 8),
              ],
              FilledButton.icon(
                onPressed: busy ? null : onFinish,
                style: _inlineFilled,
                icon: const Icon(Icons.stop_rounded),
                label: const Text('Finish walk'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _GpsChip extends StatelessWidget {
  const _GpsChip({required this.walk, required this.onOpenLocation});

  final LiveWalk walk;
  final VoidCallback onOpenLocation;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final accuracy = walk.accuracyM;

    final (label, colour, onTap) = !walk.gpsEnabled
        ? ('Location off', palette.clay, onOpenLocation)
        : walk.hasFix
        ? (
            accuracy == null ? 'GPS' : 'GPS ±${accuracy.round()} m',
            palette.kelp,
            null,
          )
        : ('Finding GPS…', palette.inkSoft, null);

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: colour.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              walk.gpsEnabled ? Icons.gps_fixed : Icons.location_disabled,
              size: 13,
              color: colour,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: colour,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// --- Walks of a day -----------------------------------------------------------

class _WalksForDay extends StatelessWidget {
  const _WalksForDay({
    required this.day,
    required this.firstDay,
    required this.walks,
    required this.steps,
    required this.use24h,
    required this.onDay,
    required this.onOpen,
  });

  final DateTime day;
  final DateTime? firstDay;
  final List<WalkSummary> walks;
  final int steps;
  final bool use24h;
  final ValueChanged<DateTime> onDay;
  final ValueChanged<WalkSummary> onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final earliest = firstDay;
    final canBack = earliest == null ? false : day.isAfter(earliest);
    final canForward = day.isBefore(today);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text('Walks', style: Theme.of(context).textTheme.titleMedium),
            ),
            IconButton(
              tooltip: 'Previous day',
              visualDensity: VisualDensity.compact,
              onPressed: canBack
                  ? () => onDay(DateTime(day.year, day.month, day.day - 1))
                  : null,
              icon: const Icon(Icons.chevron_left),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () async {
                // The floor is whichever is earlier, the first recorded day or the
                // one shown: the week strip can select a day before any data, and
                // showDatePicker asserts if its initial date is below its first.
                final floor = earliest == null || day.isBefore(earliest)
                    ? day
                    : earliest;
                final picked = await showDatePicker(
                  context: context,
                  initialDate: day,
                  firstDate: floor,
                  lastDate: today,
                );
                if (picked != null) onDay(picked);
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Text(
                  formatDayLabel(day),
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: palette.aquaDeep,
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Next day',
              visualDensity: VisualDensity.compact,
              onPressed: canForward
                  ? () => onDay(DateTime(day.year, day.month, day.day + 1))
                  : null,
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (walks.isEmpty)
          EmptyState(
            icon: Icons.map_outlined,
            title: 'No walks recorded',
            message: steps > 0
                ? '${formatSteps(steps)} steps counted on this day, but no route '
                      'was recorded. Start a walk above to see it on a map.'
                : 'Start a walk above and its route will appear here.',
          )
        else ...[
          if (walks.where((walk) => walk.hasRoute).length > 1)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: OutlinedButton.icon(
                onPressed: () => onOpen(walks.firstWhere((walk) => walk.hasRoute)),
                icon: const Icon(Icons.map_outlined),
                label: const Text("See the whole day's routes"),
              ),
            ),
          for (final walk in walks) ...[
            _WalkTile(walk: walk, use24h: use24h, onTap: () => onOpen(walk)),
            const SizedBox(height: 10),
          ],
        ],
      ],
    );
  }
}

class _WalkTile extends StatelessWidget {
  const _WalkTile({required this.walk, required this.use24h, required this.onTap});

  final WalkSummary walk;
  final bool use24h;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final from = formatClock(walk.start, use24h: use24h);
    final to = formatClock(walk.end, use24h: use24h);

    return Panel(
      onTap: walk.hasRoute ? onTap : null,
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: palette.aquaWash,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              walk.hasRoute ? Icons.route : Icons.directions_walk,
              color: palette.aquaDeep,
              size: 20,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$from – $to',
                  style: TextStyle(fontWeight: FontWeight.w700, color: palette.ink),
                ),
                const SizedBox(height: 2),
                Text(
                  '${formatDistance(walk.distanceM)} · '
                  '${formatDuration(walk.duration)} · '
                  '${formatSteps(walk.steps)} steps',
                  style: TextStyle(fontSize: 12.5, color: palette.inkSoft),
                ),
              ],
            ),
          ),
          if (walk.hasRoute)
            Icon(Icons.chevron_right, color: palette.inkSoft)
          else
            Text('no route', style: TextStyle(fontSize: 11.5, color: palette.inkSoft)),
        ],
      ),
    );
  }
}

// --- Settings sheet -----------------------------------------------------------

class _StepSettingsSheet extends StatefulWidget {
  const _StepSettingsSheet();

  @override
  State<_StepSettingsSheet> createState() => _StepSettingsSheetState();
}

class _StepSettingsSheetState extends State<_StepSettingsSheet> {
  final StepTracker _tracker = StepTracker.instance;
  late int _goal = _tracker.goal;
  // Clamped as well as the native side clamps it: a Slider asserts on a value
  // outside its own range, and this one would take the sheet down with it.
  late double _stride = _tracker.strideCm.toDouble().clamp(40.0, 120.0);

  static const List<int> _presets = [5000, 6000, 8000, 10000, 12000, 15000];

  void _setGoal(int value) {
    final clamped = value.clamp(500, 100000);
    setState(() => _goal = clamped);
    _tracker.setGoal(clamped);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          18,
          20,
          18 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: ListenableBuilder(
          listenable: _tracker,
          builder: (context, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Daily goal', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 10),
              Row(
                children: [
                  IconButton.outlined(
                    tooltip: '500 fewer',
                    onPressed: () => _setGoal(_goal - 500),
                    icon: const Icon(Icons.remove),
                  ),
                  Expanded(
                    child: Text(
                      '${formatSteps(_goal)} steps',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton.outlined(
                    tooltip: '500 more',
                    onPressed: () => _setGoal(_goal + 500),
                    icon: const Icon(Icons.add),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final preset in _presets)
                    ChoiceChip(
                      label: Text(formatSteps(preset)),
                      selected: _goal == preset,
                      showCheckmark: false,
                      selectedColor: palette.aquaWash,
                      labelStyle: TextStyle(
                        color: _goal == preset ? palette.aquaDeep : palette.ink,
                        fontWeight: FontWeight.w600,
                      ),
                      onSelected: (_) => _setGoal(preset),
                    ),
                ],
              ),
              const SizedBox(height: 22),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Step length',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  Text(
                    '${_stride.round()} cm',
                    style: TextStyle(fontWeight: FontWeight.w700, color: palette.aquaDeep),
                  ),
                ],
              ),
              Slider(
                value: _stride,
                min: 40,
                max: 120,
                divisions: 80,
                onChanged: (value) => setState(() => _stride = value),
                onChangeEnd: (value) => _tracker.setStride(value.round()),
              ),
              Text(
                'Used to estimate distance from steps. A rough guide is 0.41 × '
                'your height — about 70 cm at 170 cm tall. Recorded walks use GPS '
                'instead.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 18),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _tracker.backgroundEnabled,
                onChanged: _tracker.access == StepAccess.granted
                    ? (value) => _tracker.setBackground(value)
                    : null,
                title: const Text('Count with the app closed'),
                subtitle: const Text(
                  'Keeps a quiet notification showing today\'s steps. Without it, '
                  'Android only lets the app read the sensor while it is open, '
                  'so steps since then are added — and guessed onto days — the '
                  'next time you open it.',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

bool _sameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// The app theme gives filled and outlined buttons `Size.fromHeight(52)` as a
/// minimum, i.e. full width — right for the stacked buttons elsewhere, but a
/// button inside a Row then asks for infinite width and cannot be laid out at
/// all. That layout failure is what surfaced as the `!semantics.parentDataDirty`
/// assertion and a blank Steps page. Every button that sits in a Row on this
/// page uses one of these instead.
final ButtonStyle _inlineFilled = FilledButton.styleFrom(
  minimumSize: const Size(0, 44),
);

final ButtonStyle _inlineOutlined = OutlinedButton.styleFrom(
  minimumSize: const Size(0, 44),
);
