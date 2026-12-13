import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../models/steps.dart';
import '../models/water_log.dart';
import '../state/app_state.dart';
import '../state/step_tracker.dart';
import '../theme.dart';
import '../utils/format.dart';
import '../widgets/common.dart';

/// Every route walked on one day, on an OpenStreetMap map.
///
/// The route itself never leaves the phone: it is drawn on top of the map by
/// this app. What does go over the network is the map tiles, and a tile request
/// names the area being looked at — which is why the note under the map says so
/// rather than leaving "everything stays on this phone" to quietly stop being
/// true here.
class WalkMapScreen extends StatefulWidget {
  const WalkMapScreen({super.key, required this.day, this.initialWalkId});

  final DateTime day;
  final String? initialWalkId;

  @override
  State<WalkMapScreen> createState() => _WalkMapScreenState();
}

class _WalkMapScreenState extends State<WalkMapScreen> {
  final StepTracker _tracker = StepTracker.instance;
  MapController _map = MapController();

  late DateTime _day = DateTime(widget.day.year, widget.day.month, widget.day.day);
  late String? _selectedId = widget.initialWalkId;
  List<WalkRoute> _routes = const [];
  bool _loading = true;
  bool _mapReady = false;

  @override
  void initState() {
    super.initState();
    _load(showSpinner: false);
  }

  @override
  void dispose() {
    _map.dispose();
    super.dispose();
  }

  /// [showSpinner] is false for the first load, where [_loading] already starts
  /// true, and for a reload of the same day after a delete, where the map should
  /// stay put rather than blink out and back.
  Future<void> _load({bool showSpinner = true}) async {
    if (showSpinner) setState(() => _loading = true);
    final walks = _tracker.walksOn(_day).where((walk) => walk.hasRoute).toList()
      // Oldest first, so the chips read in the order the day happened.
      ..sort((a, b) => a.start.compareTo(b.start));
    final routes = <WalkRoute>[];
    for (final walk in walks) {
      final route = await _tracker.route(walk.id);
      if (route != null && route.points.length >= 2) routes.add(route);
    }
    if (!mounted) return;
    setState(() {
      _routes = routes;
      _loading = false;
      if (_selectedId != null && !routes.any((r) => r.summary.id == _selectedId)) {
        _selectedId = null;
      }
      // One walk on the day: there is nothing to choose between.
      if (routes.length == 1) _selectedId = routes.first.summary.id;
    });
  }

  WalkRoute? get _selected {
    for (final route in _routes) {
      if (route.summary.id == _selectedId) return route;
    }
    return null;
  }

  List<LatLng> _framePoints() {
    final focus = _selected;
    final routes = focus == null ? _routes : [focus];
    return [
      for (final route in routes)
        for (final point in route.points) LatLng(point.lat, point.lng),
    ];
  }

  CameraFit _fitFor(List<LatLng> points) => CameraFit.coordinates(
    coordinates: points,
    padding: const EdgeInsets.fromLTRB(40, 40, 40, 40),
    // A single short walk would otherwise zoom in until one street fills the
    // screen and there is no context left to recognise it by.
    maxZoom: 17,
  );

  void _select(String? id) {
    setState(() => _selectedId = id);
    final points = _framePoints();
    if (_mapReady && points.isNotEmpty) _map.fitCamera(_fitFor(points));
  }

  /// The days that have a route, so the arrows skip the days that do not.
  List<DateTime> get _daysWithRoutes {
    final keys = <String>{};
    final days = <DateTime>[];
    for (final walk in _tracker.walks) {
      if (!walk.hasRoute || !keys.add(walk.dayKey)) continue;
      days.add(DateTime(walk.start.year, walk.start.month, walk.start.day));
    }
    days.sort();
    return days;
  }

  /// A new day is a new FlutterMap (it is keyed on the day), so it gets a new
  /// controller too — one controller is never shared between two map
  /// instances — and readiness starts over until that map reports in.
  void _goToDay(DateTime day) {
    final previous = _map;
    setState(() {
      _day = day;
      _selectedId = null;
      _map = MapController();
      _mapReady = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final days = _daysWithRoutes;
    final key = WaterEntry.dayKeyFor(_day);
    final earlier = days.where((d) => WaterEntry.dayKeyFor(d).compareTo(key) < 0);
    final later = days.where((d) => WaterEntry.dayKeyFor(d).compareTo(key) > 0);
    final selected = _selected;

    return Scaffold(
      appBar: AppBar(
        title: Text(formatDayLabel(_day)),
        actions: [
          IconButton(
            tooltip: 'Earlier day with a walk',
            onPressed: earlier.isEmpty ? null : () => _goToDay(earlier.last),
            icon: const Icon(Icons.chevron_left),
          ),
          IconButton(
            tooltip: 'Later day with a walk',
            onPressed: later.isEmpty ? null : () => _goToDay(later.first),
            icon: const Icon(Icons.chevron_right),
          ),
          IconButton(
            tooltip: 'Delete this walk',
            onPressed: selected == null ? null : () => _confirmDelete(selected),
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: _loading
          ? Center(child: CircularProgressIndicator(color: palette.aqua))
          : _routes.isEmpty
          ? Padding(
              padding: const EdgeInsets.all(18),
              child: EmptyState(
                icon: Icons.map_outlined,
                title: 'No routes on this day',
                message: 'Walks recorded with the Start button on the Steps page '
                    'show up here.',
              ),
            )
          : Column(
              children: [
                Expanded(child: _buildMap(context)),
                _DetailsPanel(
                  routes: _routes,
                  selected: selected,
                  daySteps: _tracker.report.stepsOn(_day),
                  use24h: AppScope.of(context).settings.use24hClock,
                  onSelect: _select,
                ),
              ],
            ),
    );
  }

  Widget _buildMap(BuildContext context) {
    final palette = AppColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final focus = _selected;

    // The others first, faded, so the chosen walk is drawn on top of them.
    final polylines = <Polyline>[
      for (final route in _routes)
        if (route.summary.id != focus?.summary.id)
          Polyline(
            points: [for (final p in route.points) LatLng(p.lat, p.lng)],
            strokeWidth: focus == null ? 5 : 4,
            color: (focus == null ? palette.kelp : palette.aqua)
                .withValues(alpha: focus == null ? 0.9 : 0.5),
            borderStrokeWidth: focus == null ? 2 : 0,
            borderColor: Colors.white.withValues(alpha: 0.85),
          ),
      if (focus != null)
        Polyline(
          points: [for (final p in focus.points) LatLng(p.lat, p.lng)],
          strokeWidth: 6,
          color: palette.kelp,
          borderStrokeWidth: 2.5,
          borderColor: Colors.white.withValues(alpha: 0.9),
        ),
    ];

    final markerRoutes = focus == null ? _routes : [focus];
    final markers = <Marker>[
      for (final route in markerRoutes) ...[
        Marker(
          point: LatLng(route.points.first.lat, route.points.first.lng),
          width: 22,
          height: 22,
          child: _Pin(colour: palette.kelp, icon: Icons.play_arrow_rounded),
        ),
        Marker(
          point: LatLng(route.points.last.lat, route.points.last.lng),
          width: 22,
          height: 22,
          child: _Pin(colour: palette.ink, icon: Icons.flag_rounded),
        ),
      ],
    ];

    final tiles = TileLayer(
      urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      // OpenStreetMap's tile policy requires an identifying user agent; this is
      // how flutter_map sends one.
      userAgentPackageName: 'com.example.drink_water',
      maxNativeZoom: 19,
    );

    return FlutterMap(
      // Rebuilt from scratch per day, so the initial fit is always this day's.
      key: ValueKey(WaterEntry.dayKeyFor(_day)),
      mapController: _map,
      options: MapOptions(
        initialCameraFit: _fitFor(_framePoints()),
        backgroundColor: palette.canvas,
        minZoom: 3,
        maxZoom: 19,
        // North stays up. A rotated map of your own neighbourhood is mostly
        // disorienting, and two-finger zoom rotates it by accident.
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
        ),
        onMapReady: () => _mapReady = true,
      ),
      children: [
        if (dark)
          // flutter_map's own dark-mode matrix: greyscale, inverted. The route in
          // the app's accents then reads clearly against it.
          ColorFiltered(
            colorFilter: const ColorFilter.matrix(<double>[
              -0.2126, -0.7152, -0.0722, 0, 255, //
              -0.2126, -0.7152, -0.0722, 0, 255, //
              -0.2126, -0.7152, -0.0722, 0, 255, //
              0, 0, 0, 1, 0, //
            ]),
            child: tiles,
          )
        else
          tiles,
        PolylineLayer(polylines: polylines),
        MarkerLayer(markers: markers),
        // Required by the OpenStreetMap tile policy, and fair besides.
        RichAttributionWidget(
          attributions: [TextSourceAttribution('OpenStreetMap contributors')],
        ),
      ],
    );
  }

  Future<void> _confirmDelete(WalkRoute route) async {
    final use24h = AppScope.read(context).settings.use24hClock;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete this walk?'),
        content: Text(
          'The ${formatClock(route.summary.start, use24h: use24h)} walk and its '
          'route will be deleted. Steps you took still count towards the day.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.of(dialogContext).clay,
            ),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _tracker.deleteWalk(route.summary.id);
    if (!mounted) return;
    setState(() => _selectedId = null);
    await _load(showSpinner: false);
  }
}

class _Pin extends StatelessWidget {
  const _Pin({required this.colour, required this.icon});

  final Color colour;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: colour,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2),
        boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 4)],
      ),
      child: Icon(icon, size: 12, color: Colors.white),
    );
  }
}

class _DetailsPanel extends StatelessWidget {
  const _DetailsPanel({
    required this.routes,
    required this.selected,
    required this.daySteps,
    required this.use24h,
    required this.onSelect,
  });

  final List<WalkRoute> routes;
  final WalkRoute? selected;
  final int daySteps;
  final bool use24h;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    final focus = selected;
    final shown = focus == null ? routes : [focus];
    final distance = shown.fold(0.0, (sum, r) => sum + r.summary.distanceM);
    final duration = shown.fold(Duration.zero, (sum, r) => sum + r.summary.duration);
    final steps = shown.fold(0, (sum, r) => sum + r.summary.steps);
    final pace = formatPace(distance, duration);

    return Container(
      decoration: BoxDecoration(
        color: palette.panel,
        border: Border(top: BorderSide(color: palette.hairline)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (routes.length > 1) ...[
                SizedBox(
                  height: 36,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      _chip(context, label: 'All walks', id: null),
                      for (final route in routes)
                        _chip(
                          context,
                          label: '${formatClock(route.summary.start, use24h: use24h)}'
                              ' · ${formatDistance(route.summary.distanceM)}',
                          id: route.summary.id,
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              Row(
                children: [
                  _Stat(value: formatDistance(distance), label: 'distance'),
                  _Stat(value: formatDuration(duration), label: 'time'),
                  _Stat(value: formatSteps(steps), label: 'walk steps'),
                  _Stat(value: pace ?? '—', label: 'pace'),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '${formatSteps(daySteps)} steps counted on this day in total. '
                'Map © OpenStreetMap contributors — the map needs internet and '
                'shows the area to its servers; your route is stored only on '
                'this phone.',
                style: TextStyle(fontSize: 11, color: palette.inkSoft),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(BuildContext context, {required String label, required String? id}) {
    final palette = AppColors.of(context);
    final active = selected?.summary.id == id;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: active,
        showCheckmark: false,
        selectedColor: palette.aquaWash,
        labelStyle: TextStyle(
          color: active ? palette.aquaDeep : palette.ink,
          fontWeight: FontWeight.w600,
          fontSize: 12.5,
        ),
        onSelected: (_) => onSelect(id),
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = AppColors.of(context);
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15,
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
