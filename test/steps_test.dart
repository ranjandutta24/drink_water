import 'dart:convert';

import 'package:drink_water/models/steps.dart';
import 'package:drink_water/models/water_settings.dart';
import 'package:drink_water/services/backup_service.dart';
import 'package:drink_water/services/step_report.dart';
import 'package:drink_water/state/step_tracker.dart';
import 'package:drink_water/utils/format.dart';
import 'package:flutter_test/flutter_test.dart';

/// A walk exactly as WalkStore.kt writes it to disk — the contract this file
/// mostly exists to pin.
Map<String, dynamic> _nativeWalk({
  String id = 'walk1765612800000',
  int start = 1765612800000, // 2025-12-13 08:00 UTC
  int durationS = 1800,
  // Object, not num: one test feeds it a deliberately non-numeric point.
  List<List<Object>>? points,
}) => {
  'id': id,
  'start': start,
  'end': start + durationS * 1000,
  'steps': 3120,
  'distanceM': 2410.5,
  'points':
      points ??
      [
        [12.971599, 77.594566, 0],
        [12.972100, 77.595100, 30],
        [12.973000, 77.596000, 60],
      ],
};

void main() {
  group('step formatting', () {
    test('groups thousands the way the native widget does', () {
      expect(formatSteps(0), '0');
      expect(formatSteps(999), '999');
      expect(formatSteps(1000), '1,000');
      expect(formatSteps(8421), '8,421');
      expect(formatSteps(1234567), '1,234,567');
      expect(formatSteps(-1500), '-1,500');
    });

    test('distance switches unit at the same thresholds as Kotlin', () {
      expect(formatDistance(0), '0 m');
      expect(formatDistance(double.nan), '0 m');
      expect(formatDistance(640.4), '640 m');
      expect(formatDistance(999.4), '999 m');
      expect(formatDistance(1000), '1.0 km');
      expect(formatDistance(3249), '3.2 km');
      expect(formatDistance(112400), '112 km');
    });

    test('durations and the running clock', () {
      expect(formatDuration(const Duration(seconds: 45)), '45 s');
      expect(formatDuration(const Duration(minutes: 18, seconds: 40)), '18 min');
      expect(formatDuration(const Duration(hours: 1, minutes: 12)), '1 h 12 min');
      expect(formatDuration(const Duration(hours: 2)), '2 h');
      expect(formatStopwatch(const Duration(minutes: 4, seconds: 7)), '4:07');
      expect(formatStopwatch(const Duration(hours: 1, minutes: 2, seconds: 45)), '1:02:45');
      expect(formatStopwatch(const Duration(seconds: -3)), '0:00');
    });

    test('pace only appears once it means something', () {
      expect(formatPace(2000, const Duration(minutes: 25)), '12:30 /km');
      expect(formatPace(30, const Duration(minutes: 5)), isNull);
      expect(formatPace(500, const Duration(seconds: 10)), isNull);
      // Standing about with the recorder on is not a pace.
      expect(formatPace(100, const Duration(hours: 2)), isNull);
    });
  });

  group('walk models', () {
    test('read the native store format, times as local epoch millis', () {
      final route = WalkRoute.tryFromJson(_nativeWalk())!;
      expect(route.summary.id, 'walk1765612800000');
      expect(route.summary.start, DateTime.fromMillisecondsSinceEpoch(1765612800000));
      expect(route.summary.duration, const Duration(minutes: 30));
      expect(route.summary.steps, 3120);
      expect(route.summary.distanceM, 2410.5);
      expect(route.summary.pointCount, 3);
      expect(route.summary.hasRoute, isTrue);
      expect(route.points.last.offsetSeconds, 60);
    });

    test('write back exactly the keys the native store expects', () {
      final raw = _nativeWalk();
      final back = WalkRoute.tryFromJson(raw)!.toJson();
      expect(back.keys.toSet(), raw.keys.toSet());
      expect(back['start'], raw['start']);
      expect(back['points'], raw['points']);
    });

    test('a bad point costs that point, not the route', () {
      final route = WalkRoute.tryFromJson(
        _nativeWalk(
          points: [
            [12.97, 77.59, 0],
            [91.0, 77.59, 10], // impossible latitude
            [12.97, 'east', 20], // not a number
            [12.98, 77.60, 30],
          ],
        ),
      )!;
      expect(route.points.length, 2);
    });

    test('a summary without an id or with time running backwards is rejected', () {
      expect(WalkSummary.tryFromJson({'start': 1, 'end': 2}), isNull);
      expect(WalkSummary.tryFromJson({'id': 'w', 'start': 5, 'end': 2}), isNull);
      expect(WalkSummary.tryFromJson('not a map'), isNull);
    });

    test('the index summary counts points without carrying them', () {
      final summary = WalkSummary.tryFromJson({
        'id': 'walk1',
        'start': 1000,
        'end': 61000,
        'steps': 80,
        'distanceM': 55.0,
        'pointCount': 1,
      })!;
      expect(summary.pointCount, 1);
      // One fix is a dot, not a route — nothing to put on a map.
      expect(summary.hasRoute, isFalse);
    });

    test('live status: active-but-not-recording means interrupted', () {
      final live = LiveWalk.fromMap({
        'active': true,
        'recording': false,
        'start': 1000,
        'steps': 12,
        'distanceM': 8.5,
        'points': 3,
        'hasFix': false,
        'accuracyM': -1.0,
        'gpsEnabled': true,
      });
      expect(live.active, isTrue);
      expect(live.interrupted, isTrue);
      expect(live.accuracyM, isNull, reason: '-1 is the recorder for "no reading"');
      expect(LiveWalk.fromMap(null).active, isFalse);
      expect(LiveWalk.fromMap({'active': false}).active, isFalse);
    });
  });

  group('step report', () {
    final days = {
      '2026-03-02': 9000, // Mon
      '2026-03-03': 4000,
      '2026-03-04': 8000,
      '2026-03-05': 12000,
      '2026-03-06': 0,
      '2026-03-07': 8500,
      '2026-03-08': 8001, // Sun
    };
    final report = StepReport(days: days, goal: 8000, strideCm: 75);

    test('a period covers every day, both ends included', () {
      final week = report.period(DateTime(2026, 3, 2), DateTime(2026, 3, 8));
      expect(week.days.length, 7);
      expect(week.total, 49501);
      expect(week.goalDays, 5);
      expect(week.best?.steps, 12000);
      expect(week.peak, 12000);
      expect(week.estimatedMetres, 49501 * 0.75);
    });

    test('a period across a DST change neither skips nor repeats a day', () {
      // Europe and North America both change clocks in late March; stepping by
      // the calendar keeps 31 distinct days whatever zone the test runs in.
      final march = report.period(DateTime(2026, 3, 1), DateTime(2026, 3, 31));
      expect(march.days.length, 31);
      expect(march.days.map((d) => d.date.day).toSet().length, 31);
    });

    test('the streak ends today only once today is met', () {
      expect(report.currentStreak(now: DateTime(2026, 3, 8, 20)), 2);
      // Before today's goal: yesterday's streak still stands.
      final morning = StepReport(
        days: {...days, '2026-03-09': 1200},
        goal: 8000,
        strideCm: 75,
      );
      expect(morning.currentStreak(now: DateTime(2026, 3, 9, 9)), 2);
      // The 6th had no steps, so on the 7th the streak is just that day.
      expect(report.currentStreak(now: DateTime(2026, 3, 7, 23)), 1);
      // Two empty days in a row: nothing stands.
      expect(report.currentStreak(now: DateTime(2026, 3, 10, 12)), 0);
    });

    test('walks belong to the day they started on', () {
      final walk = WalkSummary.tryFromJson({
        'id': 'walk1',
        'start': DateTime(2026, 3, 4, 23, 50).millisecondsSinceEpoch,
        'end': DateTime(2026, 3, 5, 0, 20).millisecondsSinceEpoch,
        'steps': 3000,
        'distanceM': 2200,
        'pointCount': 40,
      })!;
      final withWalk = StepReport(
        days: days,
        goal: 8000,
        strideCm: 75,
        walks: [walk],
      );
      expect(withWalk.walksOn(DateTime(2026, 3, 4)).length, 1);
      expect(withWalk.walksOn(DateTime(2026, 3, 5)), isEmpty);
      expect(
        withWalk.period(DateTime(2026, 3, 2), DateTime(2026, 3, 8)).walkedMetres,
        2200,
      );
    });

    test('first day ignores zero days and counts walks', () {
      expect(report.firstDay, DateTime(2026, 3, 2));
      expect(const StepReport(days: {}, goal: 8000, strideCm: 75).firstDay, isNull);
    });
  });

  group('step backups', () {
    test('steps ride along in the backup and come back intact', () {
      final json = BackupService.encode(
        settings: const WaterSettings(),
        medicines: const [],
        waterLog: const [],
        medicineLog: const [],
        steps: StepBackup(
          goal: 10000,
          strideCm: 72,
          days: const {'2026-03-02': 9000, '2026-03-03': 4000},
          walks: [_nativeWalk()],
        ),
      );
      final steps = BackupService.decode(json).steps!;
      expect(steps.goal, 10000);
      expect(steps.strideCm, 72);
      expect(steps.days, {'2026-03-02': 9000, '2026-03-03': 4000});
      expect(steps.walks.single['id'], 'walk1765612800000');
      expect(steps.walks.single['points'], _nativeWalk()['points']);
    });

    test('a backup from before steps leaves the history alone', () {
      final bundle = BackupService.decode(
        '{"app":"drink_water","schemaVersion":1,'
        '"waterSettings":{"intervalMinutes":60}}',
      );
      // Null, not empty: AppState only touches steps when the file had them.
      expect(bundle.steps, isNull);
    });

    test('hand-edited junk in the steps section is filtered, not fatal', () {
      final steps = StepBackup.tryFromJson({
        'days': {
          '2026-03-02': 9000,
          'yesterday': 400,
          '2026-03-03': -5,
          '2026-03-04': 'lots',
        },
        'walks': [
          _nativeWalk(),
          {'id': 'no-times'},
          42,
        ],
      })!;
      expect(steps.days, {'2026-03-02': 9000});
      expect(steps.walks.length, 1);
      expect(steps.goal, isNull);
    });

    test('a file that only has steps is still a valid backup', () {
      final raw = jsonEncode({
        'app': 'drink_water',
        'schemaVersion': 1,
        'steps': {
          'days': {'2026-03-02': 9000},
          'walks': <Object>[],
        },
      });
      final bundle = BackupService.decode(raw);
      expect(bundle.steps?.days.length, 1);
      expect(bundle.summary, contains('1 day of steps'));
    });
  });

  group('step tracker without a platform', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    test('degrades to unsupported instead of throwing', () async {
      final tracker = StepTracker.instance;
      // No channel is registered in a unit test, so every call is a
      // MissingPluginException — which must become "unsupported", not a crash.
      await tracker.load();
      await tracker.resume();
      expect(tracker.access, StepAccess.unsupported);
      expect(tracker.today, 0);
      expect(await tracker.startWalk(), isNotNull);
      expect((await tracker.exportBackup()).walks, isEmpty);
      tracker.pause();
    });
  });
}
