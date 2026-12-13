import 'dart:math' as math;
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme.dart';
import '../utils/format.dart';

/// The top of the Steps page: a figure that walks when you do, inside a ring
/// that fills towards the goal, around a count that rolls up as steps arrive.
///
/// Drawn by hand rather than played from a Lottie file. That keeps the app free
/// of an animation package and an asset, but the real reason is that the motion
/// has to *respond*: the figure eases into a stride when steps start arriving
/// and settles back to standing a few seconds after they stop, which a canned
/// loop cannot do.
class WalkingHero extends StatefulWidget {
  const WalkingHero({
    super.key,
    required this.steps,
    required this.goal,
    required this.walking,
    this.dimmed = false,
    this.size = 236,
  });

  final int steps;
  final int goal;

  /// Steps arrived in the last few seconds. Drives the stride, not the count.
  final bool walking;

  /// Counting is not possible yet (no permission, no sensor): drawn quieter.
  final bool dimmed;
  final double size;

  @override
  State<WalkingHero> createState() => _WalkingHeroState();
}

/// The figure's pose, advanced every frame and read by the painters.
///
/// A listenable the painters repaint from directly, so a frame costs a repaint
/// of two small canvases and never a rebuild of the widget tree.
class _Motion extends ChangeNotifier {
  /// Position in the stride cycle, in radians. One cycle is two steps.
  double phase = 0;

  /// 0 standing, 1 full stride. Eased, never switched.
  double blend = 0;

  /// How far the ground has scrolled, in logical pixels.
  double travel = 0;

  /// Seconds since start; drives breathing and the goal sparkle.
  double clock = 0;

  void advance(double dt, {required bool walking}) {
    final target = walking ? 1.0 : 0.0;
    // About a second to reach a full stride or come to rest — a person does
    // not go from standing to walking in one frame either.
    blend += (target - blend) * (1 - math.exp(-dt * 3.2));
    if ((target - blend).abs() < 0.001) blend = target;
    // A relaxed walk is close to two steps a second.
    phase = (phase + dt * 2 * math.pi / 1.05) % (2 * math.pi);
    travel += dt * 34 * blend;
    clock += dt;
    notifyListeners();
  }
}

class _WalkingHeroState extends State<WalkingHero>
    with SingleTickerProviderStateMixin {
  final _Motion _motion = _Motion();
  late final Ticker _ticker;
  Duration _last = Duration.zero;

  @override
  void initState() {
    super.initState();
    // A Ticker, not an AnimationController: there is no duration and no end, just
    // a frame clock. It still honours TickerMode, so the figure stops costing
    // anything the moment the page is hidden behind another destination.
    _ticker = createTicker(_tick)..start();
  }

  void _tick(Duration elapsed) {
    final dt = (elapsed - _last).inMicroseconds / Duration.microsecondsPerSecond;
    _last = elapsed;
    // Clamped so a long pause (the page was hidden) resumes smoothly instead of
    // jumping a whole second of stride in one frame.
    _motion.advance(dt.clamp(0.0, 1 / 20), walking: widget.walking && !widget.dimmed);
  }

  @override
  void dispose() {
    _ticker.dispose();
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final goal = widget.goal <= 0 ? 1 : widget.goal;
    final progress = widget.steps / goal;
    final size = widget.size;
    final textTheme = Theme.of(context).textTheme;
    final countStyle = (textTheme.headlineMedium ?? const TextStyle(fontSize: 28))
        .copyWith(
          fontWeight: FontWeight.w800,
          letterSpacing: -1,
          height: 1.05,
          color: widget.dimmed ? palette.inkSoft : palette.ink,
          // Fixed-width digits, so the number does not shimmy sideways as it
          // rolls up.
          fontFeatures: const [FontFeature.tabularFigures()],
        );
    final textScaler = MediaQuery.textScalerOf(context);
    final countSize = _CountPainter.measure(
      formatSteps(widget.steps),
      countStyle,
      textScaler,
    );
    final percent = (widget.steps * 100 / goal).round();

    // Everything that moves here moves in *paint*, never in layout or in the
    // widget tree: the ring, the figure, and the rolling number are all
    // CustomPainters that tell Flutter their semantics never change. An earlier
    // version rolled the number up as a Text and let the ring rebuild its
    // semantics on every repaint, and recent Flutter answered that per-frame
    // semantics churn with the `!semantics.parentDataDirty` assertion and a
    // blank page. Accessibility gets one stable sentence instead, which is also
    // what TalkBack should read.
    return Semantics(
      container: true,
      label: widget.dimmed
          ? 'Step counting is not on yet'
          : '${formatSteps(widget.steps)} '
                '${widget.steps == 1 ? 'step' : 'steps'} today, '
                '$percent percent of your goal',
      child: ExcludeSemantics(
        child: SizedBox(
          width: size + 40,
          height: size + 40,
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(end: progress),
            duration: const Duration(milliseconds: 900),
            curve: Curves.easeOutCubic,
            builder: (context, shown, child) => CustomPaint(
              painter: _RingPainter(
                progress: shown,
                motion: _motion,
                track: palette.kelp.withValues(alpha: 0.13),
                start: palette.aqua,
                end: palette.kelp,
                core: palette.panel,
                sparkle: palette.kelp,
                dimmed: widget.dimmed,
              ),
              child: child,
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: size * 0.44,
                    height: size * 0.44,
                    child: CustomPaint(
                      painter: _FigurePainter(
                        motion: _motion,
                        front: widget.dimmed ? palette.inkSoft : palette.kelp,
                        back: (widget.dimmed ? palette.inkSoft : palette.kelp)
                            .withValues(alpha: 0.38),
                        ground: palette.hairline,
                        shadow: palette.ink.withValues(alpha: 0.08),
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  // Sized from the final figure, so the box never changes size
                  // while the number rolls — no relayout, only repaint.
                  SizedBox(
                    width: countSize.width,
                    height: countSize.height,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween<double>(end: widget.steps.toDouble()),
                      duration: const Duration(milliseconds: 700),
                      curve: Curves.easeOutCubic,
                      builder: (context, value, _) => CustomPaint(
                        painter: _CountPainter(
                          text: formatSteps(value.round()),
                          style: countStyle,
                          textScaler: textScaler,
                        ),
                      ),
                    ),
                  ),
                  Text(
                    widget.steps == 1 ? 'step' : 'steps',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.4,
                      color: palette.inkSoft,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The rolling step count, drawn rather than laid out as a Text.
///
/// A Text whose string changes every frame relayouts and re-announces its
/// semantics every frame; this repaints and does nothing else.
class _CountPainter extends CustomPainter {
  _CountPainter({required this.text, required this.style, required this.textScaler});

  final String text;
  final TextStyle style;
  final TextScaler textScaler;

  static Size measure(String text, TextStyle style, TextScaler textScaler) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final size = painter.size;
    painter.dispose();
    // A digit of slack, so a count rolling *down* (the day turned over) never
    // draws past the box it was given.
    return Size(size.width + size.height * 0.6, size.height);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    painter.paint(
      canvas,
      Offset((size.width - painter.width) / 2, (size.height - painter.height) / 2),
    );
    painter.dispose();
  }

  @override
  bool shouldRepaint(_CountPainter old) =>
      old.text != text || old.style != style || old.textScaler != textScaler;

  @override
  bool shouldRebuildSemantics(_CountPainter old) => false;
}

/// The goal ring, with a glowing tip and, once the goal is met, a slow sparkle.
class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.progress,
    required this.motion,
    required this.track,
    required this.start,
    required this.end,
    required this.core,
    required this.sparkle,
    required this.dimmed,
  }) : super(repaint: motion);

  final double progress;
  final _Motion motion;
  final Color track;
  final Color start;
  final Color end;
  final Color core;
  final Color sparkle;
  final bool dimmed;

  static const double _stroke = 14;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = math.min(size.width, size.height) / 2 - 20 - _stroke / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);

    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _stroke
        ..color = track,
    );

    final shown = progress.clamp(0.0, 1.0);
    if (shown > 0.002 && !dimmed) {
      final sweep = 2 * math.pi * shown;
      // Rotated so the gradient starts at twelve o'clock with the arc, rather
      // than at three o'clock where a SweepGradient begins by default.
      final shader = SweepGradient(
        colors: [start, end, end],
        stops: const [0.0, 0.85, 1.0],
        transform: const GradientRotation(-math.pi / 2),
      ).createShader(rect);

      canvas.drawArc(
        rect,
        -math.pi / 2,
        sweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = _stroke
          ..strokeCap = StrokeCap.round
          ..shader = shader,
      );

      // The tip: a soft glow under a bright bead, so the leading edge reads as
      // the thing that moves.
      final angle = -math.pi / 2 + sweep;
      final tip = center + Offset(math.cos(angle), math.sin(angle)) * radius;
      canvas.drawCircle(
        tip,
        _stroke * 0.9,
        Paint()
          ..color = end.withValues(alpha: 0.35)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7),
      );
      canvas.drawCircle(tip, _stroke * 0.3, Paint()..color = core);
    }

    // Goal met: eight motes circling slowly just outside the ring, twinkling out
    // of step with each other.
    if (progress >= 1 && !dimmed) {
      final orbit = radius + _stroke / 2 + 11;
      for (var i = 0; i < 8; i++) {
        final angle = motion.clock * 0.35 + i * math.pi / 4;
        final twinkle = 0.5 + 0.5 * math.sin(motion.clock * 2.6 + i * 1.7);
        final at = center + Offset(math.cos(angle), math.sin(angle)) * orbit;
        canvas.drawCircle(
          at,
          1.6 + 1.6 * twinkle,
          Paint()..color = sparkle.withValues(alpha: 0.25 + 0.6 * twinkle),
        );
      }
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.progress != progress ||
      old.dimmed != dimmed ||
      old.track != track ||
      old.start != start ||
      old.end != end;

  /// Decoration only: no semantics to rebuild, ever. Left to its default this
  /// would follow [shouldRepaint] and churn the semantics tree every frame.
  @override
  bool shouldRebuildSemantics(_RingPainter old) => false;
}

/// A side-on walker, built from strokes.
///
/// Every joint is driven from one phase angle, so the limbs can never drift
/// out of step with each other: the legs swing in opposition, each arm swings
/// against its own side's leg, the knee bends only on the forward swing, and
/// the hips rise at mid-stance and dip as each foot lands. At [_Motion.blend] 0
/// every amplitude is zero and the same code draws someone standing, breathing.
class _FigurePainter extends CustomPainter {
  _FigurePainter({
    required this.motion,
    required this.front,
    required this.back,
    required this.ground,
    required this.shadow,
  }) : super(repaint: motion);

  final _Motion motion;
  final Color front;
  final Color back;
  final Color ground;
  final Color shadow;

  @override
  void paint(Canvas canvas, Size size) {
    final u = size.width / 100;
    final phase = motion.phase;
    final blend = motion.blend;
    final rest = 1 - blend;

    // Tuned against rendered frames so the planted foot meets the line at
    // every point of the stride, not hovering above it.
    final groundY = 92 * u;

    // Ground: a dashed line scrolling backwards, faded at both ends.
    final groundPaint = Paint()
      ..strokeWidth = 1.6 * u
      ..strokeCap = StrokeCap.round
      ..shader = LinearGradient(
        colors: [
          ground.withValues(alpha: 0),
          ground,
          ground,
          ground.withValues(alpha: 0),
        ],
        stops: const [0, 0.25, 0.75, 1],
      ).createShader(Rect.fromLTWH(0, groundY, size.width, 1));
    const dash = 9.0;
    final offset = (motion.travel / u) % (dash * 2);
    for (var x = -dash * 2 + -offset; x < 100; x += dash * 2) {
      final from = math.max(4.0, x);
      final to = math.min(96.0, x + dash);
      if (to > from) {
        canvas.drawLine(
          Offset(from * u, groundY),
          Offset(to * u, groundY),
          groundPaint,
        );
      }
    }

    // Footprints left behind, alternating feet, fading with distance.
    if (blend > 0.02) {
      const spacing = 14.0;
      final drift = (motion.travel / u) % (spacing * 2);
      for (var i = 0; i < 4; i++) {
        final x = 40 - drift - i * spacing;
        if (x < 6) continue;
        final fade = (1 - (40 - x) / 36).clamp(0.0, 1.0) * blend;
        final left = ((motion.travel / u + i * spacing) ~/ spacing).isEven;
        canvas.drawOval(
          Rect.fromCenter(
            center: Offset(x * u, groundY + (left ? -1.2 : 1.6) * u),
            width: 4.6 * u,
            height: 2.2 * u,
          ),
          Paint()..color = back.withValues(alpha: back.a * fade),
        );
      }
    }

    // Hips: high at mid-stance, low as each foot lands — and, standing still,
    // the faintest rise and fall of breath.
    final bob = blend * 1.9 * u * math.cos(2 * phase);
    final breath = rest * 0.6 * u * math.sin(motion.clock * 2.2);
    final hip = Offset(50 * u + blend * 1.2 * u, 53.4 * u - bob + breath);

    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(50 * u, groundY),
        width: (30 + 6 * blend * math.cos(2 * phase).abs()) * u,
        height: 4.2 * u,
      ),
      Paint()..color = shadow,
    );

    final lean = blend * 0.1;
    final shoulder = hip + Offset(math.sin(lean) * 24 * u, -math.cos(lean) * 24 * u);
    final head = shoulder + Offset(math.sin(lean) * 10 * u, -10 * u);

    Paint limb(Color color, double width) => Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width * u
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // Far side first, so the near limbs cross in front of the body.
    _arm(canvas, shoulder, phase + math.pi, blend, u, limb(back, 5.6));
    _leg(canvas, hip, phase + math.pi, blend, u, limb(back, 6.2));

    canvas.drawLine(hip, shoulder, limb(front, 7.6));

    _leg(canvas, hip, phase, blend, u, limb(front, 6.4));
    _arm(canvas, shoulder, phase, blend, u, limb(front, 5.8));

    canvas.drawCircle(head, 7.2 * u, Paint()..color = front);
  }

  /// Angles are measured from straight down, positive towards the direction of
  /// travel.
  void _leg(Canvas canvas, Offset hip, double phase, double blend, double u, Paint paint) {
    final thigh = blend * 0.44 * math.sin(phase);
    // The knee folds while the leg swings forward — when the thigh angle is
    // increasing — and stays nearly straight while it carries the weight.
    final bend = blend * (0.12 + 0.8 * math.max(0.0, math.cos(phase)));
    final shin = thigh - bend;

    final knee = hip + Offset(math.sin(thigh), math.cos(thigh)) * 19 * u;
    final ankle = knee + Offset(math.sin(shin), math.cos(shin)) * 19 * u;
    final footAngle = -shin * 0.6;
    final toe = ankle + Offset(math.cos(footAngle), math.sin(footAngle)) * 6.5 * u;

    final path = Path()
      ..moveTo(hip.dx, hip.dy)
      ..lineTo(knee.dx, knee.dy)
      ..lineTo(ankle.dx, ankle.dy)
      ..lineTo(toe.dx, toe.dy);
    canvas.drawPath(path, paint);
  }

  /// Each arm swings against the leg on its own side.
  void _arm(Canvas canvas, Offset shoulder, double phase, double blend, double u, Paint paint) {
    final upper = -blend * 0.58 * math.sin(phase);
    final fore =
        upper + 0.32 + blend * (0.26 + 0.25 * math.max(0.0, -math.sin(phase)));

    final elbow = shoulder + Offset(math.sin(upper), math.cos(upper)) * 13 * u;
    final hand = elbow + Offset(math.sin(fore), math.cos(fore)) * 12 * u;

    final path = Path()
      ..moveTo(shoulder.dx, shoulder.dy)
      ..lineTo(elbow.dx, elbow.dy)
      ..lineTo(hand.dx, hand.dy);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_FigurePainter old) =>
      old.front != front || old.back != back || old.ground != ground;

  /// Decoration only: no semantics to rebuild, ever. Left to its default this
  /// would follow [shouldRepaint] and churn the semantics tree every frame.
  @override
  bool shouldRebuildSemantics(_FigurePainter old) => false;
}
