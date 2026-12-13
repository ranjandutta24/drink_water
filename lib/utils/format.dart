import '../models/volume_unit.dart';
import '../models/water_settings.dart';

/// Formats millilitres in whichever unit the user chose. Storage always stays
/// in ml so switching units never rewrites history.
String formatVolume(
  int ml,
  WaterSettings settings, {
  bool withUnit = true,
  bool compact = false,
}) {
  switch (settings.displayUnit) {
    case VolumeUnit.ml:
      return withUnit ? '$ml ml' : '$ml';
    case VolumeUnit.liter:
      final litres = ml / 1000;
      final text = _trim(litres, litres < 10 ? 2 : 1);
      return withUnit ? '$text L' : text;
    case VolumeUnit.glass:
      final size = settings.glassSizeMl <= 0 ? 250 : settings.glassSizeMl;
      final count = ml / size;
      final text = _trim(count, 1);
      if (!withUnit) return text;
      if (compact) return '$text gl';
      return '$text ${count == 1 ? 'glass' : 'glasses'}';
    case VolumeUnit.bottle:
      final size = settings.bottleSizeMl <= 0 ? 750 : settings.bottleSizeMl;
      final count = ml / size;
      final text = _trim(count, 1);
      if (!withUnit) return text;
      if (compact) return '$text btl';
      return '$text ${count == 1 ? 'bottle' : 'bottles'}';
  }
}

/// The unit suffix on its own, for pairing with a big numeral.
String unitSuffix(WaterSettings settings) {
  switch (settings.displayUnit) {
    case VolumeUnit.ml:
      return 'ml';
    case VolumeUnit.liter:
      return 'L';
    case VolumeUnit.glass:
      return 'glasses';
    case VolumeUnit.bottle:
      return 'bottles';
  }
}

/// Short label used on quick-add buttons and chart axes.
String formatVolumeCompact(int ml, WaterSettings settings) =>
    formatVolume(ml, settings, compact: true);

String _trim(double value, int decimals) {
  var text = value.toStringAsFixed(decimals);
  if (text.contains('.')) {
    text = text.replaceFirst(RegExp(r'0+$'), '');
    text = text.replaceFirst(RegExp(r'\.$'), '');
  }
  return text;
}

/// "1 h 30 m" style duration, used for the reminder interval.
String formatInterval(int minutes) {
  if (minutes < 60) return '$minutes min';
  final hours = minutes ~/ 60;
  final rest = minutes % 60;
  if (rest == 0) return '$hours ${hours == 1 ? 'hour' : 'hours'}';
  return '${hours}h ${rest}m';
}

const _weekdayShort = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _monthShort = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

String weekdayShort(DateTime date) => _weekdayShort[date.weekday - 1];

String monthShort(DateTime date) => _monthShort[date.month - 1];

String formatDayLabel(DateTime date) {
  final now = DateTime.now();
  final isToday =
      date.year == now.year && date.month == now.month && date.day == now.day;
  if (isToday) return 'Today';
  final yesterday = now.subtract(const Duration(days: 1));
  if (date.year == yesterday.year &&
      date.month == yesterday.month &&
      date.day == yesterday.day) {
    return 'Yesterday';
  }
  return '${weekdayShort(date)} ${date.day} ${monthShort(date)}';
}

String formatClock(DateTime time, {bool use24h = false}) {
  if (use24h) {
    return '${time.hour.toString().padLeft(2, '0')}:'
        '${time.minute.toString().padLeft(2, '0')}';
  }
  final period = time.hour < 12 ? 'am' : 'pm';
  var hour = time.hour % 12;
  if (hour == 0) hour = 12;
  return '$hour:${time.minute.toString().padLeft(2, '0')} $period';
}

// --- Steps -------------------------------------------------------------------

/// `8,421`. Grouped by hand rather than through intl's NumberFormat, which is not
/// a dependency of this app, and with a comma to match the native widget and
/// notification, which format with Locale.US for their own reasons.
String formatSteps(int steps) {
  final digits = steps.abs().toString();
  final buffer = StringBuffer(steps < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
    buffer.write(digits[i]);
  }
  return buffer.toString();
}

/// `640 m`, `3.2 km`, `112 km` — the same thresholds as the native side.
String formatDistance(double metres) {
  if (!metres.isFinite || metres <= 0) return '0 m';
  if (metres < 1000) return '${metres.round()} m';
  if (metres < 100000) return '${(metres / 1000).toStringAsFixed(1)} km';
  return '${(metres / 1000).round()} km';
}

/// `45 s`, `18 min`, `1 h 12 min` — for walk durations.
String formatDuration(Duration duration) {
  final seconds = duration.inSeconds;
  if (seconds < 60) return '${seconds < 0 ? 0 : seconds} s';
  final minutes = duration.inMinutes;
  if (minutes < 60) return '$minutes min';
  final hours = minutes ~/ 60;
  final rest = minutes % 60;
  return rest == 0 ? '$hours h' : '$hours h $rest min';
}

/// `12:30 /km`, or null when the walk is too short for a pace to mean anything.
String? formatPace(double metres, Duration duration) {
  if (metres < 50 || duration.inSeconds < 30) return null;
  final secondsPerKm = (duration.inSeconds / (metres / 1000)).round();
  // Slower than an hour a kilometre is standing about with the recorder on.
  if (secondsPerKm > 3600) return null;
  final minutes = secondsPerKm ~/ 60;
  final seconds = (secondsPerKm % 60).toString().padLeft(2, '0');
  return '$minutes:$seconds /km';
}

/// A running clock for a walk in progress: `4:07`, `1:02:45`.
String formatStopwatch(Duration duration) {
  final total = duration.inSeconds < 0 ? 0 : duration.inSeconds;
  final hours = total ~/ 3600;
  final minutes = (total % 3600) ~/ 60;
  final seconds = (total % 60).toString().padLeft(2, '0');
  if (hours == 0) return '$minutes:$seconds';
  return '$hours:${minutes.toString().padLeft(2, '0')}:$seconds';
}
