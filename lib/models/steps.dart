import 'water_log.dart';

/// One GPS fix on a recorded walk.
///
/// [offsetSeconds] counts from the walk's start, mirroring the compact
/// `[lat, lng, seconds]` triples `WalkStore.kt` writes.
class WalkPoint {
  const WalkPoint({
    required this.lat,
    required this.lng,
    required this.offsetSeconds,
  });

  final double lat;
  final double lng;
  final int offsetSeconds;

  /// Tolerant like every other parser here: anything that is not three numbers
  /// with a real coordinate in them is skipped rather than allowed to throw, so a
  /// hand-edited backup costs one point, not the whole route.
  static WalkPoint? tryFrom(Object? raw) {
    if (raw is! List || raw.length < 3) return null;
    final lat = raw[0];
    final lng = raw[1];
    final offset = raw[2];
    if (lat is! num || lng is! num || offset is! num) return null;
    if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return null;
    return WalkPoint(
      lat: lat.toDouble(),
      lng: lng.toDouble(),
      offsetSeconds: offset.round(),
    );
  }

  List<num> toJson() => [lat, lng, offsetSeconds];
}

/// A finished walk without its route — what the lists and reports need.
class WalkSummary {
  const WalkSummary({
    required this.id,
    required this.start,
    required this.end,
    required this.steps,
    required this.distanceM,
    required this.pointCount,
  });

  final String id;
  final DateTime start;
  final DateTime end;
  final int steps;
  final double distanceM;
  final int pointCount;

  Duration get duration => end.difference(start);

  /// A walk belongs to the day it started on, the way a dose belongs to its slot.
  String get dayKey => WaterEntry.dayKeyFor(start);

  /// Whether there is anything to put on a map.
  bool get hasRoute => pointCount >= 2;

  /// Times are epoch milliseconds on both sides of the channel, so there is no
  /// time-zone question: `fromMillisecondsSinceEpoch` gives local time.
  static WalkSummary? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final start = raw['start'];
    final end = raw['end'];
    if (id is! String || id.isEmpty || start is! num || end is! num) {
      return null;
    }
    if (end < start) return null;
    final steps = raw['steps'];
    final distance = raw['distanceM'];
    final points = raw['pointCount'] ?? (raw['points'] is List
        ? (raw['points'] as List).length
        : 0);
    return WalkSummary(
      id: id,
      start: DateTime.fromMillisecondsSinceEpoch(start.round()),
      end: DateTime.fromMillisecondsSinceEpoch(end.round()),
      steps: steps is num ? steps.round().clamp(0, 1 << 31) : 0,
      distanceM: distance is num && distance.isFinite && distance >= 0
          ? distance.toDouble()
          : 0,
      pointCount: points is num ? points.round() : 0,
    );
  }
}

/// A walk with every point, for the map.
class WalkRoute {
  const WalkRoute({required this.summary, required this.points});

  final WalkSummary summary;
  final List<WalkPoint> points;

  static WalkRoute? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final summary = WalkSummary.tryFromJson(raw);
    if (summary == null) return null;
    final rawPoints = raw['points'];
    final points = <WalkPoint>[
      if (rawPoints is List)
        for (final item in rawPoints)
          if (WalkPoint.tryFrom(item) case final point?) point,
    ];
    return WalkRoute(summary: summary, points: points);
  }

  /// Exactly the shape `WalkStore.kt` keeps on disk, so a backup can hand it
  /// straight back to the native side.
  Map<String, dynamic> toJson() => {
    'id': summary.id,
    'start': summary.start.millisecondsSinceEpoch,
    'end': summary.end.millisecondsSinceEpoch,
    'steps': summary.steps,
    'distanceM': summary.distanceM,
    'points': [for (final point in points) point.toJson()],
  };
}

/// The walk being recorded right now, as the native recorder reports it.
class LiveWalk {
  const LiveWalk({
    required this.active,
    this.recording = false,
    this.start,
    this.steps = 0,
    this.distanceM = 0,
    this.points = 0,
    this.hasFix = false,
    this.accuracyM,
    this.gpsEnabled = true,
  });

  static const LiveWalk none = LiveWalk(active: false);

  /// A walk is on record.
  final bool active;

  /// Something is actually listening. Active but not recording means the
  /// process was killed mid-walk, and the user should be offered a way out.
  final bool recording;

  final DateTime? start;
  final int steps;
  final double distanceM;
  final int points;
  final bool hasFix;
  final double? accuracyM;
  final bool gpsEnabled;

  bool get interrupted => active && !recording;

  Duration elapsed([DateTime? now]) {
    final started = start;
    if (started == null) return Duration.zero;
    final span = (now ?? DateTime.now()).difference(started);
    return span.isNegative ? Duration.zero : span;
  }

  static LiveWalk fromMap(Object? raw) {
    if (raw is! Map || raw['active'] != true) return none;
    final start = raw['start'];
    final accuracy = raw['accuracyM'];
    return LiveWalk(
      active: true,
      recording: raw['recording'] == true,
      start: start is num
          ? DateTime.fromMillisecondsSinceEpoch(start.round())
          : null,
      steps: raw['steps'] is num ? (raw['steps'] as num).round() : 0,
      distanceM: raw['distanceM'] is num
          ? (raw['distanceM'] as num).toDouble()
          : 0,
      points: raw['points'] is num ? (raw['points'] as num).round() : 0,
      hasFix: raw['hasFix'] == true,
      // The recorder reports -1 for "no reading yet".
      accuracyM: accuracy is num && accuracy >= 0 ? accuracy.toDouble() : null,
      gpsEnabled: raw['gpsEnabled'] != false,
    );
  }
}

/// The step part of a backup file.
///
/// The walks are kept as the raw maps the native store wrote: they go back
/// through `WalkStore.import`, which validates them itself, so decoding them into
/// [WalkRoute]s and re-encoding would only be a chance to lose a field.
class StepBackup {
  const StepBackup({
    required this.goal,
    required this.strideCm,
    required this.days,
    required this.walks,
  });

  final int? goal;
  final int? strideCm;
  final Map<String, int> days;
  final List<Map<String, dynamic>> walks;

  bool get isEmpty => days.isEmpty && walks.isEmpty;

  Map<String, dynamic> toJson() => {
    if (goal != null) 'goal': goal,
    if (strideCm != null) 'strideCm': strideCm,
    'days': days,
    'walks': walks,
  };

  static final RegExp _dayKey = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  /// Null when the backup predates steps, which leaves the current history
  /// alone instead of wiping it.
  static StepBackup? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final days = <String, int>{};
    final rawDays = raw['days'];
    if (rawDays is Map) {
      rawDays.forEach((key, value) {
        if (key is String && _dayKey.hasMatch(key) && value is num && value >= 0) {
          days[key] = value.round();
        }
      });
    }
    final walks = <Map<String, dynamic>>[];
    final rawWalks = raw['walks'];
    if (rawWalks is List) {
      for (final item in rawWalks) {
        // Only a quick shape check here; the native store does the full one.
        if (item is Map && WalkSummary.tryFromJson(item) != null) {
          walks.add(Map<String, dynamic>.from(item));
        }
      }
    }
    final goal = raw['goal'];
    final stride = raw['strideCm'];
    return StepBackup(
      goal: goal is num ? goal.round() : null,
      strideCm: stride is num ? stride.round() : null,
      days: days,
      walks: walks,
    );
  }
}
