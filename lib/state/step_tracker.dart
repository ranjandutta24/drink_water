import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/steps.dart';
import '../models/water_log.dart';
import '../services/step_report.dart';

/// Whether steps can be counted, and if not, what the user can do about it.
enum StepAccess {
  /// Nothing heard from the native side yet.
  unknown,

  /// No step sensor on this phone, or not Android at all.
  unsupported,

  /// The sensor is there; ACTIVITY_RECOGNITION has not been granted yet.
  needsPermission,

  /// Refused with "don't ask again". Only system settings can change it now.
  blocked,

  granted,
}

/// What location access the walk recorder has.
enum LocationAccess { granted, approximate, denied, blocked }

/// Step counts, walks, and the walk in progress — everything the step feature
/// shows, in one place the screens listen to.
///
/// A separate notifier from [AppState] on purpose. While walking with the app
/// open the count changes about once a second, and AppState sits above
/// MaterialApp: notifying it would rebuild the entire app on every step. Only the
/// handful of widgets that show steps listen here.
///
/// The history itself lives on the native side (StepLedger.kt), which is what
/// the background service writes to with no Flutter engine running. This class
/// holds a copy that is refreshed on every resume and kept current by the live
/// stream while the app is open.
class StepTracker extends ChangeNotifier {
  StepTracker._();

  static final StepTracker instance = StepTracker._();

  static const MethodChannel _methods = MethodChannel('drink_water/steps');
  static const EventChannel _live = EventChannel('drink_water/steps/live');

  /// Only Android implements the channels. Checked this way rather than through
  /// dart:io so a widget test can construct the tracker.
  static bool get isPlatformSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool _channelMissing = false;
  bool _loaded = false;
  bool _sensor = false;
  bool _permitted = false;
  bool _blocked = false;
  bool _started = false;
  bool _background = true;
  bool _serviceRunning = false;
  int _goal = 8000;
  int _strideCm = 75;
  Map<String, int> _days = const {};
  List<WalkSummary> _walks = const [];
  LiveWalk _walk = LiveWalk.none;

  StreamSubscription<dynamic>? _liveSubscription;
  Timer? _walkTimer;
  bool _foreground = false;

  /// Routes are a few hundred kilobytes each at most; a handful is plenty to
  /// make flicking between days on the map instant.
  final Map<String, WalkRoute> _routes = {};
  static const int _routeCacheSize = 12;

  // --- Reading --------------------------------------------------------------

  bool get loaded => _loaded;
  int get goal => _goal;
  int get strideCm => _strideCm;
  bool get backgroundEnabled => _background;

  /// True once the native side has taken its first reading. Before that the
  /// count is zero because counting has not begun, not because nobody walked.
  bool get started => _started;

  /// The counter service is actually running right now.
  bool get counting => _serviceRunning;

  Map<String, int> get days => Map.unmodifiable(_days);
  List<WalkSummary> get walks => List.unmodifiable(_walks);
  LiveWalk get walk => _walk;

  StepAccess get access {
    if (_channelMissing || !isPlatformSupported) return StepAccess.unsupported;
    if (!_loaded) return StepAccess.unknown;
    if (!_sensor) return StepAccess.unsupported;
    if (_permitted) return StepAccess.granted;
    return _blocked ? StepAccess.blocked : StepAccess.needsPermission;
  }

  int get today => _days[WaterEntry.dayKeyFor(DateTime.now())] ?? 0;

  StepReport get report => StepReport(
    days: _days,
    goal: _goal,
    strideCm: _strideCm,
    walks: _walks,
  );

  // --- Lifecycle ------------------------------------------------------------

  /// The first read, at startup. Cheap — no sensor read — so it never holds up
  /// the splash screen; [resume] follows with a fresh reading.
  Future<void> load() async {
    final snapshot = await _call<Map<Object?, Object?>>('snapshot');
    if (snapshot != null) _applySnapshot(snapshot);
    await _refreshWalks(notify: false);
    await _refreshWalkStatus(notify: false);
    notifyListeners();
  }

  /// The app came to the front: take a reading, start the live stream, and
  /// follow the walk in progress if there is one.
  Future<void> resume() async {
    if (_channelMissing) return;
    _foreground = true;
    final snapshot = await _call<Map<Object?, Object?>>('sync');
    if (snapshot != null) _applySnapshot(snapshot);
    _startLive();
    await _refreshWalkStatus(notify: false);
    _syncWalkTimer();
    notifyListeners();
  }

  /// The app left the screen. The background service, if on, keeps counting;
  /// this only stops the on-screen stream and the walk polling.
  void pause() {
    _foreground = false;
    _liveSubscription?.cancel();
    _liveSubscription = null;
    _walkTimer?.cancel();
    _walkTimer = null;
  }

  void _startLive() {
    if (_liveSubscription != null || access != StepAccess.granted) return;
    _liveSubscription = _live.receiveBroadcastStream().listen(
      (event) {
        if (event is! Map) return;
        final day = event['day'];
        final steps = event['steps'];
        if (day is! String || steps is! int) return;
        if (_days[day] == steps) return;
        _days = {..._days, day: steps};
        _started = true;
        notifyListeners();
      },
      onError: (Object _) {
        // A stream error is a platform hiccup; the next resume restarts it.
        _liveSubscription = null;
      },
      cancelOnError: true,
    );
  }

  void _applySnapshot(Map<Object?, Object?> raw) {
    _loaded = true;
    _sensor = raw['sensor'] == true;
    _permitted = raw['permission'] == 'granted';
    if (_permitted) _blocked = false;
    _started = raw['started'] == true;
    _background = raw['background'] != false;
    _serviceRunning = raw['serviceRunning'] == true;
    if (raw['goal'] is int) _goal = raw['goal'] as int;
    if (raw['strideCm'] is int) _strideCm = raw['strideCm'] as int;
    final days = raw['days'];
    if (days is Map) {
      _days = {
        for (final entry in days.entries)
          if (entry.key is String && entry.value is int)
            entry.key as String: entry.value as int,
      };
    }
  }

  // --- Permission and settings ----------------------------------------------

  Future<StepAccess> requestAccess() async {
    final answer = await _call<String>('requestActivityPermission');
    _blocked = answer == 'blocked';
    if (answer == 'granted') {
      _permitted = true;
      final snapshot = await _call<Map<Object?, Object?>>('snapshot');
      if (snapshot != null) _applySnapshot(snapshot);
      if (_foreground) _startLive();
    }
    notifyListeners();
    return access;
  }

  Future<void> setGoal(int goal) async {
    _goal = goal;
    notifyListeners();
    final snapshot = await _call<Map<Object?, Object?>>('setGoal', goal);
    if (snapshot != null) _applySnapshot(snapshot);
    notifyListeners();
  }

  Future<void> setStride(int cm) async {
    _strideCm = cm;
    notifyListeners();
    final snapshot = await _call<Map<Object?, Object?>>('setStride', cm);
    if (snapshot != null) _applySnapshot(snapshot);
    notifyListeners();
  }

  Future<void> setBackground(bool enabled) async {
    _background = enabled;
    notifyListeners();
    final snapshot = await _call<Map<Object?, Object?>>('setBackground', enabled);
    if (snapshot != null) _applySnapshot(snapshot);
    // The service starts asynchronously; ask again once it has had a moment, so
    // the status line does not say "off" for a service that is starting.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final settled = await _call<Map<Object?, Object?>>('snapshot');
    if (settled != null) _applySnapshot(settled);
    notifyListeners();
  }

  Future<void> openAppSettings() => _call<void>('openAppSettings');

  Future<void> openLocationSettings() => _call<void>('openLocationSettings');

  Future<LocationAccess> requestLocation() async {
    final answer = await _call<String>('requestLocationPermission');
    return switch (answer) {
      'granted' => LocationAccess.granted,
      'approximate' => LocationAccess.approximate,
      'blocked' => LocationAccess.blocked,
      _ => LocationAccess.denied,
    };
  }

  // --- Walks ----------------------------------------------------------------

  /// Starts recording. Returns null on success, or a sentence for the user.
  Future<String?> startWalk() async {
    final reply = await _call<Map<Object?, Object?>>('startWalk');
    if (reply == null) return 'The walk recorder is not available on this device.';
    final error = reply['error'];
    if (error == 'permission') return 'Location access is needed to record the route.';
    if (error != null) return 'Android would not start the recorder. Try again.';
    _walk = LiveWalk.fromMap(reply);
    _syncWalkTimer();
    notifyListeners();
    return null;
  }

  /// Ends the walk. Returns the saved walk, or null if it was too short to keep.
  Future<WalkSummary?> finishWalk() async {
    final raw = await _call<String>('finishWalk');
    _walk = LiveWalk.none;
    _syncWalkTimer();
    WalkSummary? saved;
    if (raw != null) {
      try {
        saved = WalkSummary.tryFromJson(jsonDecode(raw));
      } catch (_) {
        saved = null;
      }
    }
    await _refreshWalks(notify: false);
    notifyListeners();
    return saved;
  }

  Future<void> discardWalk() async {
    await _call<void>('discardWalk');
    _walk = LiveWalk.none;
    _syncWalkTimer();
    notifyListeners();
  }

  List<WalkSummary> walksOn(DateTime day) => report.walksOn(day);

  Future<WalkRoute?> route(String id) async {
    final cached = _routes[id];
    if (cached != null) return cached;
    final raw = await _call<String>('getWalk', id);
    if (raw == null) return null;
    WalkRoute? route;
    try {
      route = WalkRoute.tryFromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
    if (route == null) return null;
    if (_routes.length >= _routeCacheSize) _routes.remove(_routes.keys.first);
    _routes[id] = route;
    return route;
  }

  Future<void> deleteWalk(String id) async {
    await _call<bool>('deleteWalk', id);
    _routes.remove(id);
    await _refreshWalks(notify: false);
    notifyListeners();
  }

  Future<void> _refreshWalks({required bool notify}) async {
    final raw = await _call<String>('listWalks');
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        _walks = [
          for (final item in decoded)
            if (WalkSummary.tryFromJson(item) case final walk?) walk,
        ]..sort((a, b) => b.start.compareTo(a.start));
      }
    } catch (_) {
      // Leave the previous list; the index rebuilds itself on the native side.
    }
    if (notify) notifyListeners();
  }

  Future<void> _refreshWalkStatus({required bool notify}) async {
    final raw = await _call<Map<Object?, Object?>>('walkStatus');
    _walk = LiveWalk.fromMap(raw);
    if (notify) notifyListeners();
  }

  /// Polls once a second while a walk is being recorded and the app is on
  /// screen — the duration has to tick, and the distance follows the GPS.
  void _syncWalkTimer() {
    final wanted = _foreground && _walk.active;
    if (!wanted) {
      _walkTimer?.cancel();
      _walkTimer = null;
      return;
    }
    _walkTimer ??= Timer.periodic(const Duration(seconds: 1), (_) async {
      final wasActive = _walk.active;
      await _refreshWalkStatus(notify: true);
      // Finished from the notification while the app was open.
      if (wasActive && !_walk.active) {
        _syncWalkTimer();
        await _refreshWalks(notify: true);
      }
    });
  }

  // --- Backups --------------------------------------------------------------

  Future<StepBackup> exportBackup() async {
    final raw = await _call<String>('exportWalks');
    final walks = <Map<String, dynamic>>[];
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) walks.add(Map<String, dynamic>.from(item));
          }
        }
      } catch (_) {
        // An unreadable store exports as no walks rather than failing the backup.
      }
    }
    return StepBackup(
      goal: _goal,
      strideCm: _strideCm,
      days: Map.of(_days),
      walks: walks,
    );
  }

  Future<void> importBackup(StepBackup backup, {required bool merge}) async {
    final goal = backup.goal;
    if (goal != null) await _call<Object?>('setGoal', goal);
    final stride = backup.strideCm;
    if (stride != null) await _call<Object?>('setStride', stride);
    final snapshot = await _call<Map<Object?, Object?>>('importDays', {
      'days': backup.days,
      'replace': !merge,
    });
    if (snapshot != null) _applySnapshot(snapshot);
    await _call<int>('importWalks', {
      'walks': jsonEncode(backup.walks),
      'replace': !merge,
    });
    _routes.clear();
    await _refreshWalks(notify: false);
    notifyListeners();
  }

  /// Part of "Erase everything". The baseline survives, so counting carries on
  /// from zero now rather than re-adding everything since the last reading.
  Future<void> eraseAll() async {
    final snapshot = await _call<Map<Object?, Object?>>('clearDays');
    if (snapshot != null) _applySnapshot(snapshot);
    await _call<void>('clearWalks');
    _routes.clear();
    _walks = const [];
    notifyListeners();
  }

  /// Which page a notification or the widget asked the app to open, once.
  Future<String?> takeLaunchDestination() => _call<String>('takeLaunchDestination');

  // --- Channel --------------------------------------------------------------

  /// Every call degrades to null. A missing channel (a widget test, a platform
  /// with no implementation) marks the feature unsupported instead of throwing
  /// into a screen; a platform error is logged and treated as no answer.
  Future<T?> _call<T>(String method, [Object? arguments]) async {
    if (_channelMissing || !isPlatformSupported) return null;
    try {
      return await _methods.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      _channelMissing = true;
      return null;
    } on PlatformException catch (error) {
      debugPrint('steps.$method failed: ${error.message}');
      return null;
    }
  }
}
