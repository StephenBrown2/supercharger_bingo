import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:flutter_map_location_marker/flutter_map_location_marker.dart';
import 'dart:async';
import 'package:drift/drift.dart' show TableUpdateQuery, Value;
import 'package:flutter/foundation.dart' show PlatformDispatcher, kIsWeb;
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';

import '../database/database.dart';
import '../services/supercharge_region.dart';
import '../services/api_service.dart';
import '../services/checkin_log.dart';
import '../services/checkin_outbox.dart';
import '../services/database_service.dart';
import '../services/session.dart';
import '../services/first_state.dart';
import '../services/life_time.dart' show formatCalendarDate;
import '../services/location_service.dart';
import '../services/site_navigation.dart';
import '../services/site_confirmation.dart';
import '../services/sync_service.dart';
import '../services/write_result.dart';
import 'base_map_layer.dart';
import 'app_tour.dart';
import 'checkin_dialog.dart';
import 'login_screen.dart';
import 'map_marker_style.dart';
import 'map_site_type.dart';

/// Full-screen map with filter controls and accessible markers
/// Can show a bottom drawer with nearby sites for check-in
class MapScreen extends StatefulWidget {
  final double? initialLat;
  final double? initialLng;
  final bool showCheckinDrawer;
  final VoidCallback? onDrawerClosed;

  const MapScreen({
    super.key,
    this.initialLat,
    this.initialLng,
    this.showCheckinDrawer = false,
    this.onDrawerClosed,
  });

  @override
  State<MapScreen> createState() => MapScreenState();
}

class MapScreenState extends State<MapScreen> with TickerProviderStateMixin {
  final MapController _mapController = MapController();
  MapFilter _currentFilter = MapFilter.openUnvisited;
  MapSiteType _currentType = MapSiteType.all;
  List<Site> _sites = [];
  // First state of the Operational sites on screen.
  Map<int, FirstState> _firstStates = {};
  // Markers per First state. A new list makes the cluster layer recluster
  // every site, so rebuild them only when the sites change.
  final Map<FirstState?, List<Marker>> _markerCache = {};
  bool _isLoading = true;
  bool _clusterMarkers = true;
  bool _isLocating = false;
  bool _receivedLiveFix = false;

  /// Whether the user has panned or zoomed. A fix that comes after the map
  /// opened centers it only until then.
  bool _userMovedMap = false;
  bool _mapReady = false;
  late AnimationController _locationAnimController;
  final _sheetController = DraggableScrollableController();
  Stream<LocationMarkerPosition?>? _locationMarkerStream;
  Stream<LocationMarkerHeading?>? _headingStream;

  // Checkin drawer state
  bool _showCheckinDrawer = false;

  /// Resting height of the check-in drawer at the bottom of the map, above
  /// any floating toolbar. Fixed, so it does not jump as the list loads.
  /// Dragging it up adds up to half again.
  double get _drawerHeight => MediaQuery.sizeOf(context).height * 0.4;

  /// The drawer's snap sizes as fractions of the map. Set on each build.
  double _sheetRest = 0.4;
  bool _sheetOpening = false;
  bool _sheetClosing = false;
  static const _sheetMotion = Duration(milliseconds: 300);

  /// Slides the drawer up from closed to its resting height.
  void _openDrawer() {
    _sheetOpening = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (_sheetController.isAttached) {
        await _sheetController.animateTo(
          _sheetRest,
          duration: _sheetMotion,
          curve: Curves.easeInOut,
        );
      }
      _sheetOpening = false;
    });
  }

  /// Slides the drawer down and removes it. [notify] tells the shell, unless
  /// the shell asked for the close itself.
  Future<void> _hideDrawer({bool notify = true}) async {
    if (_sheetClosing || !_showCheckinDrawer) return;
    _sheetClosing = true;
    if (_sheetController.isAttached && _sheetController.size > 0) {
      await _sheetController.animateTo(
        0,
        duration: _sheetMotion,
        curve: Curves.easeInOut,
      );
    }
    _sheetClosing = false;
    if (!mounted) return;
    setState(() => _showCheckinDrawer = false);
    if (notify) widget.onDrawerClosed?.call();
  }

  /// Dragged or flung all the way down: close.
  void _onSheetSize() {
    if (!_sheetOpening && _sheetController.size <= 0.001) _hideDrawer();
  }

  Position? _userPosition;
  List<SiteWithDistance> _nearbySites = [];
  Map<int, DateTime> _lastVisits = {};
  // First state of the nearby rows. Absent for sites that are not Operational.
  Map<int, FirstState> _nearbyFirstStates = {};
  // 'unvisited superchargers within 50 mi', for the empty-list message.
  String? _emptyNearbyLabel;
  bool _isLoadingLocation = false;
  // Units for the drawer rows, set with _nearbySites.
  UserSettingsTableData? _drawerSettings;
  bool _isLoadingSites = false;
  String? _locationError;
  bool _searchAll = false;
  bool _needsSignIn = false;
  int? _selectedSiteId;
  String _siteQuery = '';
  List<Site> _allSites = [];
  int _searchGeneration = 0;
  final TextEditingController _siteSearchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadClusteringSetting();
    // Build unified location marker stream for plugin
    final unified = LocationService.instance.unifiedPositionStream();
    _locationMarkerStream = unified.map(
      (pos) => LocationMarkerPosition(
        latitude: pos.latitude,
        longitude: pos.longitude,
        accuracy: pos.accuracy,
      ),
    );

    // Build heading stream conditionally: only forward heading when available and accurate
    final headingController =
        StreamController<LocationMarkerHeading?>.broadcast();
    _headingStream = headingController.stream;
    unified.listen((pos) {
      // If heading is non-zero and accuracy is reasonable (< 1000m), emit it; else emit null
      if (pos.heading != 0 && pos.accuracy < 1000) {
        headingController.add(
          LocationMarkerHeading(
            heading: pos.heading,
            accuracy: pos.headingAccuracy,
          ),
        );
      } else {
        headingController.add(null);
      }
      _onLiveFix(pos);
    });
    _locationAnimController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 1),
    );
    _sheetController.addListener(_onSheetSize);
    _loadSites();
    _showCheckinDrawer = widget.showCheckinDrawer;
    if (_showCheckinDrawer) _openDrawer();

    // Recompute pin colours once community check-in data finishes syncing.
    SyncService.instance.communityDataVersion.addListener(_onCommunityData);
    SyncService.instance.sitesVersion.addListener(_onSitesSynced);
    CheckinOutbox.instance.changes.addListener(_refreshSignInBanner);
    _refreshSignInBanner();
    // Site pages and Visit writes refresh the map as they arrive. Coalesce
    // bursts such as an import into one reload.
    final db = DatabaseService.db;
    _visitWrites = db
        .tableUpdates(TableUpdateQuery.onAllTables([db.visits, db.sites]))
        .listen((_) {
          _visitReload?.cancel();
          _visitReload = Timer(
            const Duration(milliseconds: 300),
            _onSitesSynced,
          );
        });

    _fetchLocationForCheckin();
  }

  StreamSubscription<void>? _visitWrites;
  Timer? _visitReload;
  Timer? _cameraSave;

  /// A cold start has no location yet, so open where the map was last left
  /// instead of on the whole US.
  Future<void> _restoreCamera() async {
    if (widget.initialLat != null ||
        LocationService.instance.cachedPosition != null) {
      return;
    }
    final settings = await DatabaseService.db.getUserSettings();
    final lat = settings.mapLatitude;
    final lng = settings.mapLongitude;
    final zoom = settings.mapZoom;
    // A location fix that arrived meanwhile wins.
    if (!mounted || _userPosition != null) return;
    if (lat == null || lng == null || zoom == null) return;
    _mapController.move(LatLng(lat, lng), zoom);
  }

  void _saveCamera(MapCamera camera) {
    _cameraSave?.cancel();
    _cameraSave = Timer(const Duration(seconds: 1), () {
      DatabaseService.db.updateUserSettings(
        UserSettingsTableCompanion(
          mapLatitude: Value(camera.center.latitude),
          mapLongitude: Value(camera.center.longitude),
          mapZoom: Value(camera.zoom),
        ),
      );
    });
  }

  Future<void> _refreshSignInBanner() async {
    final pending = await CheckinOutbox.instance.pending();
    final needs = pending.values.any(
      (p) => p.state == OutboxState.waitingForSignIn,
    );
    if (mounted && needs != _needsSignIn) setState(() => _needsSignIn = needs);
  }

  Future<void> _openSignIn() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => LoginScreen(onLoginSuccess: () {})),
    );
    if (!mounted) return;
    // Signing in hides it at once; the outbox then sends what was waiting.
    if (await Session.instance.isSignedIn() && mounted) {
      setState(() => _needsSignIn = false);
    } else {
      await _refreshSignInBanner();
    }
  }

  void _onCommunityData() {
    if (mounted) _loadSites();
  }

  void _onSitesSynced() {
    if (mounted) _loadSites();
  }

  @override
  void dispose() {
    SyncService.instance.communityDataVersion.removeListener(_onCommunityData);
    SyncService.instance.sitesVersion.removeListener(_onSitesSynced);
    CheckinOutbox.instance.changes.removeListener(_refreshSignInBanner);
    _visitWrites?.cancel();
    _visitReload?.cancel();
    _cameraSave?.cancel();
    _siteSearchController.dispose();
    _locationAnimController.dispose();
    _sheetController.dispose();
    super.dispose();
  }

  /// Reloads keep the current markers until the new list is ready, so sync
  /// and import updates don't blink them away. [_isLoading] is only the first
  /// load.
  Future<void> _loadSites() async {
    try {
      List<Site> sites;
      switch (_currentFilter) {
        case MapFilter.openUnvisited:
          // Open and unvisited
          sites = await DatabaseService.db.getSites(
            status: SiteStatus.open,
            visited: false,
          );
          break;
        case MapFilter.openUnvisitedConstruction:
          // Open + construction, unvisited
          final openSites = await DatabaseService.db.getSites(
            status: SiteStatus.open,
            visited: false,
          );
          final constructionSites = await DatabaseService.db.getSites(
            status: SiteStatus.construction,
            visited: false,
          );
          sites = [...openSites, ...constructionSites];
          break;
        case MapFilter.visited:
          // Any site the current user has checked into, regardless of status.
          sites = await DatabaseService.db.getSites(visited: true);
          break;
        case MapFilter.unvisitedNacs:
          // OPEN, unvisited, open to non-Tesla vehicles.
          sites = await DatabaseService.db.getUnvisitedNacsSites();
          break;
        case MapFilter.all:
          // All sites
          sites = await DatabaseService.db.getSites();
          break;
      }
      sites = sites.where(_currentType.matches).toList();
      final states = await firstStates(sites, DateTime.now());
      setState(() {
        _sites = sites;
        _firstStates = states;
        _markerCache.clear();
        _isLoading = false;
      });
    } catch (e) {
      debugPrint('Failed to load sites: $e');
      setState(() => _isLoading = false);
    }
  }

  @override
  void didUpdateWidget(MapScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _loadClusteringSetting();
    // Handle drawer animation when toggled from parent
    if (widget.showCheckinDrawer != oldWidget.showCheckinDrawer) {
      if (widget.showCheckinDrawer) {
        setState(() => _showCheckinDrawer = true);
        _openDrawer();
      } else {
        _hideDrawer(notify: false);
      }
    }
    // Center map on new coordinates if provided
    if (widget.initialLat != null && widget.initialLng != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _mapController.move(LatLng(widget.initialLat!, widget.initialLng!), 14);
      });
    }
    // Reload the list on every open. The map stays alive behind the tabs, so
    // radius and visited-site settings, and the user's position, change
    // between opens.
    if (widget.showCheckinDrawer != oldWidget.showCheckinDrawer) {
      if (widget.showCheckinDrawer) {
        _siteFocused = false;
        _fetchLocationForCheckin();
      }
    }
  }

  /// Reload on tab changes because the map stays mounted behind settings.
  Future<void> _loadClusteringSetting() async {
    final settings = await DatabaseService.db.getUserSettings();
    if (mounted && _clusterMarkers != settings.clusterMarkers) {
      setState(() => _clusterMarkers = settings.clusterMarkers);
    }
  }

  /// The device locale's region, before any location or saved camera.
  (double, double, double) get _localeView =>
      regionViews[regionForCountry(
        PlatformDispatcher.instance.locale.countryCode,
      )] ??
      regionViews[SuperchargeRegion.northAmerica]!;

  /// Get initial center for map - uses widget params, cached location, or US center
  LatLng _getInitialCenter() {
    if (widget.initialLat != null && widget.initialLng != null) {
      return LatLng(widget.initialLat!, widget.initialLng!);
    }
    final cachedPosition = LocationService.instance.cachedPosition;
    if (cachedPosition != null) {
      return LatLng(cachedPosition.latitude, cachedPosition.longitude);
    }
    final view = _localeView;
    return LatLng(view.$1, view.$2);
  }

  /// Get initial zoom for map
  double _getInitialZoom() {
    if (widget.initialLat != null && widget.initialLng != null) {
      return 14;
    }
    final cachedPosition = LocationService.instance.cachedPosition;
    if (cachedPosition != null) {
      return cachedPosition.accuracy > 1000 ? 8 : 10;
    }
    return _localeView.$3;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final compact = MediaQuery.sizeOf(context).width < _chipRowMinWidth;

    // No app bar: the tab already says Map.
    return Scaffold(
      // The map runs under a floating toolbar. Its controls stay above it.
      body: SafeArea(
        bottom: false,
        child: Stack(
          children: [
            // Map
            LayoutBuilder(
              builder: (context, constraints) {
                final size = constraints.biggest;
                // Keep the fitted pins in the middle, above the bottom controls.
                final clusterPadding = EdgeInsets.fromLTRB(
                  size.width * 0.25,
                  size.height * 0.20,
                  size.width * 0.25,
                  size.height * 0.40,
                );
                final map = FlutterMap(
                  mapController: _mapController,
                  options: MapOptions(
                    initialCenter: _getInitialCenter(),
                    initialZoom: _getInitialZoom(),
                    onMapReady: () {
                      _mapReady = true;
                      _restoreCamera();
                    },
                    onPositionChanged: (camera, gesture) {
                      if (gesture) _userMovedMap = true;
                      _saveCamera(camera);
                    },
                    onTap: (_, _) {
                      if (_showCheckinDrawer) _closeDrawer();
                    },
                    // North stays up: no two-finger rotate.
                    interactionOptions: const InteractionOptions(
                      flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                    ),
                  ),
                  children: [
                    BaseMapLayer(
                      children: [
                        if (!_isLoading)
                          _siteLayer(_buildMarkers(null), clusterPadding),
                        // Live user location marker with custom unified stream
                        CurrentLocationLayer(
                          style: const LocationMarkerStyle(
                            markerSize: Size.square(12),
                          ),
                          positionStream: _locationMarkerStream,
                          headingStream: _headingStream,
                        ),
                        // Draw in reverse legend order so higher priorities stay on top.
                        if (!_isLoading)
                          _siteLayer(
                            _buildMarkers(FirstState.passed),
                            clusterPadding,
                          ),
                        if (!_isLoading)
                          MarkerLayer(
                            markers: _buildMarkers(FirstState.upForGrabs),
                          ),
                        if (!_isLoading)
                          MarkerLayer(markers: _buildMarkers(FirstState.today)),
                      ],
                    ),
                  ],
                );
                if (!kIsWeb) return map;
                // Mapigrade 1.0.5 draws nothing at a fractional size, such as
                // the 411.43 px width of many phones, so round up.
                final width = size.width.ceilToDouble();
                final height = size.height.ceilToDouble();
                return OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: width,
                  maxWidth: width,
                  minHeight: height,
                  maxHeight: height,
                  child: map,
                );
              },
            ),
            Positioned.fill(
              child: SafeArea(
                top: false,
                child: Stack(
                  children: [
                    // Removed full-screen loading overlay; map renders while sites load.

                    // Site count badge below the chips. Compact puts it between the
                    // dropdowns instead.
                    if (!_isLoading && !compact)
                      Positioned(top: 56, right: 8, child: _siteCount()),

                    // Filters at top
                    Positioned(
                      top: 8,
                      left: 8,
                      right: 8,
                      child: tourTarget(
                        context,
                        TourStep.filters,
                        _buildFilters(compact),
                      ),
                    ),

                    // OpenStreetMap's vector tile policy requires a visible credit.
                    // It stays in the corner, like the legend.
                    Positioned(
                      bottom: 0,
                      right: 0,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surface.withValues(
                            alpha: 0.8,
                          ),
                          borderRadius: const BorderRadius.only(
                            topLeft: Radius.circular(4),
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            '© OpenStreetMap contributors',
                            style: theme.textTheme.labelSmall,
                          ),
                        ),
                      ),
                    ),

                    if (_needsSignIn)
                      Positioned(
                        top: 60,
                        left: 8,
                        right: 8,
                        child: Material(
                          elevation: 2,
                          borderRadius: BorderRadius.circular(8),
                          color: theme.colorScheme.errorContainer,
                          child: ListTile(
                            dense: true,
                            title: const Text(signInAgainMessage),
                            trailing: TextButton(
                              onPressed: _openSignIn,
                              child: const Text('Sign in'),
                            ),
                          ),
                        ),
                      ),

                    // Legend at bottom
                    Positioned(
                      bottom: 16,
                      left: 16,
                      child: tourTarget(
                        context,
                        TourStep.legend,
                        _buildLegend(theme),
                      ),
                    ),

                    // Zoom and recenter, bottom edge level with the legend
                    // The check-in drawer covers them while it is open.
                    Positioned(
                      bottom: 16,
                      right: 16,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          FloatingActionButton.small(
                            heroTag: 'zoom_in',
                            onPressed: () {
                              final currentZoom = _mapController.camera.zoom;
                              _mapController.move(
                                _mapController.camera.center,
                                currentZoom + 1,
                              );
                            },
                            child: const Icon(Icons.add),
                          ),
                          const SizedBox(height: 4),
                          FloatingActionButton.small(
                            heroTag: 'zoom_out',
                            onPressed: () {
                              final currentZoom = _mapController.camera.zoom;
                              _mapController.move(
                                _mapController.camera.center,
                                currentZoom - 1,
                              );
                            },
                            child: const Icon(Icons.remove),
                          ),
                          const SizedBox(height: 12),
                          tourTarget(
                            context,
                            TourStep.locate,
                            shape: const CircleBorder(),
                            FloatingActionButton.small(
                              heroTag: 'recenter',
                              onPressed: _isLocating ? null : centerOnUser,
                              tooltip: 'Center on my location',
                              child: _isLocating
                                  ? RotationTransition(
                                      turns: _locationAnimController,
                                      child: const Icon(Icons.my_location),
                                    )
                                  : const Icon(Icons.my_location),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // Checkin drawer at bottom, under a floating toolbar, which
            // its list scrolls clear of. The map stays usable above it.
            if (_showCheckinDrawer)
              Positioned.fill(child: _buildCheckinDrawer(theme)),
          ],
        ),
      ),
    );
  }

  static const _filters = [
    ('Tesla EV (Open)', MapFilter.openUnvisited),
    ('Non-Tesla EV (Open)', MapFilter.unvisitedNacs),
    ('Open + Construction', MapFilter.openUnvisitedConstruction),
    ('Visited', MapFilter.visited),
    ('All', MapFilter.all),
  ];

  // ponytail: a fixed breakpoint, about the chips' and type dropdown's width
  // at default text size. Measure the chips if larger text needs it.
  static const _chipRowMinWidth = 900.0;

  /// One row with every control at the chips' height. Compact swaps the chips
  /// for a dropdown and fits the site count between the two dropdowns.
  Widget _buildFilters(bool compact) => LayoutBuilder(
    builder: (context, constraints) =>
        _filterRow(compact, constraints.maxWidth),
  );

  Widget _filterRow(bool compact, double width) {
    // Caps a compact dropdown so both fit beside the count; a longer label
    // ends in an ellipsis.
    Widget capped(Widget dropdown) => ConstrainedBox(
      constraints: BoxConstraints(maxWidth: width * 0.45),
      child: IntrinsicWidth(child: dropdown),
    );
    final typeDropdown = _filterDropdown<MapSiteType>(
      tooltip: 'Charger type',
      value: _currentType,
      items: {for (final type in MapSiteType.values) type: type.label},
      onChanged: (type) {
        setState(() => _currentType = type);
        _loadSites();
      },
      expand: compact,
    );
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: compact
            ? [
                capped(
                  _filterDropdown<MapFilter>(
                    tooltip: 'Sites to show',
                    value: _currentFilter,
                    items: {
                      for (final (label, filter) in _filters) filter: label,
                    },
                    onChanged: (filter) {
                      setState(() => _currentFilter = filter);
                      _loadSites();
                    },
                    expand: true,
                  ),
                ),
                // The count takes the space between and shrinks to fit it.
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (!_isLoading) Flexible(child: _siteCount()),
                      ],
                    ),
                  ),
                ),
                capped(typeDropdown),
              ]
            : [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final (i, (label, filter))
                            in _filters.indexed) ...[
                          if (i > 0) const SizedBox(width: 8),
                          _filterChip(label, filter),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                typeDropdown,
              ],
      ),
    );
  }

  Widget _filterDropdown<T>({
    required String tooltip,
    required T value,
    required Map<T, String> items,
    required void Function(T) onChanged,
    bool expand = false,
  }) {
    // Drawn like an unselected filter chip: its fill, outline, corners, text
    // and height (a dense 24 dp button plus 6 dp padding and the outline).
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: theme.chipTheme.backgroundColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: theme.chipTheme.side ?? BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
        child: Tooltip(
          message: tooltip,
          child: DropdownButtonHideUnderline(
            child: DropdownButton<T>(
              isDense: true,
              isExpanded: expand,
              iconSize: 18,
              style: theme.textTheme.labelLarge?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
              value: value,
              items: [
                for (final MapEntry(:key, value: label) in items.entries)
                  DropdownMenuItem(
                    value: key,
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (selected) {
                if (selected == null || selected == value) return;
                onChanged(selected);
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _siteCount() {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Center(
          widthFactor: 1,
          child: ValueListenableBuilder<bool>(
            valueListenable: SyncService.instance.sitesLoading,
            builder: (context, loading, child) => FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                loading && _sites.isEmpty
                    ? 'Loading sites...'
                    : '${_sites.length} sites',
                softWrap: false,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _filterChip(String label, MapFilter filter) {
    return FilterChip(
      // Its visible height, so the dropdowns beside it match.
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      label: Text(label),
      selected: _currentFilter == filter,
      onSelected: (selected) {
        if (!selected) return;
        setState(() => _currentFilter = filter);
        _loadSites();
      },
    );
  }

  Widget _buildLegend(ThemeData theme) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _legendItem(SiteStatus.open, FirstState.today, 'First today'),
            const SizedBox(height: 4),
            _legendItem(
              SiteStatus.open,
              FirstState.upForGrabs,
              'First up for grabs',
            ),
            const SizedBox(height: 4),
            _legendItem(SiteStatus.open, FirstState.passed, 'Open'),
            const SizedBox(height: 4),
            _legendItem(
              SiteStatus.construction,
              FirstState.passed,
              'Construction',
            ),
            const SizedBox(height: 4),
            _legendItem(SiteStatus.permit, FirstState.passed, 'Permit'),
            const SizedBox(height: 4),
            _legendItem(SiteStatus.plan, FirstState.passed, 'Plan / voting'),
            const SizedBox(height: 4),
            _legendItem(
              SiteStatus.closedTemp,
              FirstState.passed,
              'Closed for now',
            ),
            const SizedBox(height: 4),
            _legendItem(SiteStatus.closedPerm, FirstState.passed, 'Closed'),
            const SizedBox(height: 4),
            _legendItem(
              SiteStatus.open,
              FirstState.passed,
              'Visited',
              visited: true,
            ),
          ],
        ),
      ),
    );
  }

  /// A small copy of the real map pin, so the legend matches it exactly.
  Widget _legendItem(
    SiteStatus status,
    FirstState firstState,
    String label, {
    bool visited = false,
  }) {
    final style = markerStyleFor(
      status: status,
      firstState: firstState,
      visited: visited,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        PinDot(style, size: 18),
        const SizedBox(width: 6),
        Text(label, style: const TextStyle(fontSize: 12)),
      ],
    );
  }

  /// Ordinary and Open markers cluster when the setting is on. First today
  /// and up for grabs stay unclustered on top, so they always stand out.
  Widget _siteLayer(List<Marker> markers, EdgeInsets clusterPadding) {
    if (!_clusterMarkers) return MarkerLayer(markers: markers);
    return MarkerClusterLayerWidget(
      options: MarkerClusterLayerOptions(
        maxClusterRadius: 80,
        size: const Size.square(30),
        disableClusteringAtZoom: 10,
        padding: clusterPadding,
        markers: markers,
        builder: (context, markers) {
          return Container(
            decoration: BoxDecoration(
              color: Colors.blue,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 2),
            ),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  markers.length.toString(),
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  List<Marker> _buildMarkers(FirstState? firstState) =>
      _markerCache.putIfAbsent(firstState, () => _newMarkers(firstState));

  List<Marker> _newMarkers(FirstState? firstState) {
    return _sites
        .where((site) {
          final state = site.visited ? null : _firstStates[site.siteId];
          return state == firstState;
        })
        .map((site) {
          return Marker(
            key: ValueKey(site.siteId),
            point: LatLng(site.latitude, site.longitude),
            width: 24,
            height: 24,
            child: GestureDetector(
              onTap: () => _showSiteInfo(site),
              child: _MapMarker(
                site: site,
                firstState: _firstStates[site.siteId],
              ),
            ),
          );
        })
        .toList();
  }

  // Set by showSite, so the startup location fix does not pull the camera
  // away. Opening the drawer clears it.
  bool _siteFocused = false;

  /// Zoom to a site and open its sheet, for a tapped notification.
  /// Centre the map on a site and open its sheet, or with [checkIn] go
  /// straight to checking in there.
  Future<void> showSite(int siteId, {bool checkIn = false}) async {
    final site = await DatabaseService.db.getSiteBySiteId(siteId);
    if (site == null || !mounted) return;
    _siteFocused = true;
    _mapController.move(LatLng(site.latitude, site.longitude), 14);
    if (checkIn) {
      await _checkInFromSheet(site);
    } else {
      _showSiteInfo(site);
    }
  }

  ModalBottomSheetRoute<void>? _siteSheetRoute;

  void _showSiteInfo(Site site) {
    final previous = _siteSheetRoute;
    if (previous != null && previous.isActive) {
      previous.navigator!.removeRoute(previous);
    }
    final navigator = Navigator.of(context);
    final localizations = MaterialLocalizations.of(context);
    final route = ModalBottomSheetRoute<void>(
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      isScrollControlled: false,
      barrierLabel: localizations.scrimLabel,
      barrierOnTapHint: localizations.scrimOnTapHint(
        localizations.bottomSheetLabel,
      ),
      modalBarrierColor: Theme.of(context).bottomSheetTheme.modalBarrierColor,
      showDragHandle: true,
      builder: (context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(site.name, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            if (site.street?.trim() case final street? when street.isNotEmpty)
              Text(street),
            Text(
              '${site.city ?? "Unknown"}, '
              '${[site.state, site.zip].where((s) => s?.trim().isNotEmpty ?? false).join(' ')}, '
              '${site.country}',
            ),
            const SizedBox(height: 4),
            if (siteTypeLabel(site) case final type?) Text('Type: $type'),
            Text('Status: ${statusLabel(site.status)}'),
            Text('Stalls: ${site.stallCount ?? "Unknown"}'),
            Text('Non-Tesla EVs: ${site.otherEvs ? "Yes" : "No"}'),
            // supercharging.life uses supercharge.info's site ids.
            TextButton.icon(
              style: TextButton.styleFrom(padding: EdgeInsets.zero),
              onPressed: () => launchUrl(
                Uri.parse(
                  '${ApiService.superchargingLifeBaseUrl}/supercharging/supercharger.php?id=${site.siteId}',
                ),
                mode: LaunchMode.externalApplication,
              ),
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('View on supercharging.life'),
            ),
            if (site.visited)
              const Chip(label: Text('Visited'), backgroundColor: Colors.green),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (canNavigateToSite) ...[
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      if (!await navigateToSite(site)) {
                        messenger.showSnackBar(
                          const SnackBar(
                            content: Text('No navigation app is installed'),
                          ),
                        );
                      }
                    },
                    icon: const Icon(Icons.directions),
                    label: const Text('Navigate'),
                  ),
                ],
                const SizedBox(width: 8),
                // Like the site's Check-in Manually link. A real check-in is
                // the only way a site becomes visited.
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(context);
                    _checkInFromSheet(site);
                  },
                  icon: const Icon(Icons.bolt),
                  label: const Text('Check In'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    _siteSheetRoute = route;
    navigator.push(route);
    route.completed.then((_) {
      if (identical(_siteSheetRoute, route)) _siteSheetRoute = null;
    });
  }

  Future<void> centerOnUser() async {
    setState(() => _isLocating = true);
    _locationAnimController.repeat();

    try {
      // A tap may ask; it returns at once when access is already granted.
      await LocationService.instance.requestForegroundAccess();
      final position = await LocationService.instance.getCurrentPosition();

      if (position == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Could not determine location. Check location permissions.',
              ),
            ),
          );
        }
        return;
      }

      debugPrint(
        'Got position: ${position.latitude}, ${position.longitude} (accuracy: ${position.accuracy}m)',
      );
      // A first grant here may be the first fix the app has, with no sites
      // for the region yet.
      _syncLocatedSites(position);

      if (mounted) {
        _mapController.move(
          LatLng(position.latitude, position.longitude),
          position.accuracy > 1000
              ? 8
              : 10, // Zoom out more for IP-based (less accurate)
        );

        final accuracyNote = position.accuracy > 1000 ? ' (approximate)' : '';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Located: ${position.latitude.toStringAsFixed(4)}, ${position.longitude.toStringAsFixed(4)}$accuracyNote',
            ),
          ),
        );
      }
    } catch (e) {
      debugPrint('Failed to get location: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Location error: ${e.toString().split('\n').first}'),
          ),
        );
      }
    } finally {
      _locationAnimController.stop();
      _locationAnimController.reset();
      if (mounted) setState(() => _isLocating = false);
    }
  }

  // ============================================================================
  // Checkin Drawer Methods
  // ============================================================================

  /// Snaps closed, to [_drawerHeight], or to half again, measured above
  /// any floating toolbar.
  Widget _buildCheckinDrawer(ThemeData theme) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final inset = MediaQuery.paddingOf(context).bottom;
        double fraction(double height) =>
            ((height + inset) / constraints.maxHeight).clamp(0.05, 1.0);
        _sheetRest = fraction(_drawerHeight);
        final tallest = fraction(_drawerHeight * 1.5);
        return DraggableScrollableSheet(
          controller: _sheetController,
          initialChildSize: 0,
          minChildSize: 0,
          maxChildSize: tallest,
          snap: true,
          snapSizes: [if (_sheetRest < tallest) _sheetRest],
          snapAnimationDuration: _sheetMotion,
          builder: (context, scrollController) =>
              _buildDrawerBody(theme, scrollController),
        );
      },
    );
  }

  /// The header stays pinned while the list scrolls under it. Dragging
  /// either moves the sheet until it reaches a snap size.
  Widget _buildDrawerBody(ThemeData theme, ScrollController scrollController) {
    final inset = MediaQuery.paddingOf(context).bottom;
    return tourTarget(
      context,
      TourStep.nearby,
      Material(
        color: theme.colorScheme.surface,
        elevation: 8,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        clipBehavior: Clip.antiAlias,
        child: CustomScrollView(
          controller: scrollController,
          slivers: [
            PinnedHeaderSliver(
              child: ColoredBox(
                color: theme.colorScheme.surface,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Handle
                    Container(
                      margin: const EdgeInsets.only(top: 8),
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.onSurfaceVariant.withValues(
                          alpha: 0.4,
                        ),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),

                    // Header
                    Padding(
                      padding: const EdgeInsets.all(16.0),
                      child: Row(
                        children: [
                          Icon(Icons.near_me, color: theme.colorScheme.primary),
                          const SizedBox(width: 8),
                          Text(
                            _searchAll
                                ? 'All Superchargers'
                                : 'Nearby Superchargers',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const Spacer(),
                          if (_userPosition != null)
                            Text(
                              '${_nearbySites.length} found',
                              style: theme.textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),

                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          if (!_searchAll)
                            TextButton(
                              onPressed: _openFullSearch,
                              child: const Text('Search all locations'),
                            ),
                          if (_searchAll && _userPosition != null)
                            TextButton(
                              onPressed: _showClosest,
                              child: const Text('Show closest'),
                            ),
                        ],
                      ),
                    ),

                    if (_searchAll)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        child: TextField(
                          controller: _siteSearchController,
                          decoration: const InputDecoration(
                            hintText: 'Search superchargers',
                            prefixIcon: Icon(Icons.search),
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (value) {
                            setState(() => _siteQuery = value);
                            _applySiteQuery();
                          },
                        ),
                      ),

                    // Location error
                    if (_locationError != null)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(8),
                        margin: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.errorContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.error_outline,
                              color: theme.colorScheme.error,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _locationError!,
                                style: TextStyle(
                                  color: theme.colorScheme.error,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: () async {
                                await LocationService.instance
                                    .requestForegroundAccess();
                                if (!kIsWeb) {
                                  LocationService.instance.clearCache();
                                }
                                if (mounted) _fetchLocationForCheckin();
                              },
                              child: const Text('Retry'),
                            ),
                          ],
                        ),
                      ),

                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ),

            // Site list
            if (_isLoadingLocation || _isLoadingSites)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Padding(
                  padding: EdgeInsets.only(bottom: inset),
                  child: const Center(child: CircularProgressIndicator()),
                ),
              )
            else if (_nearbySites.isEmpty)
              // Scrolls when a short screen, such as the Tesla split browser,
              // leaves the drawer too little height.
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding:
                        const EdgeInsets.all(32) +
                        EdgeInsets.only(bottom: inset),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.location_off,
                          size: 48,
                          color: theme.disabledColor,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          _emptyCheckinMessage(),
                          style: theme.textTheme.bodyLarge,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              // The last site scrolls clear of a floating toolbar.
              SliverPadding(
                padding: EdgeInsets.only(bottom: inset + 8),
                sliver: SliverList.builder(
                  itemCount: _nearbySites.length,
                  itemBuilder: (context, index) => _buildCheckinListTile(
                    _nearbySites[index],
                    theme,
                    _drawerSettings!,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _zoomToSite(Site site) {
    _mapController.move(
      LatLng(site.latitude, site.longitude),
      14, // Zoom level for site view
    );
    _closeDrawer();
  }

  void _closeDrawer() => _hideDrawer();

  Widget _buildCheckinListTile(
    SiteWithDistance siteWithDist,
    ThemeData theme,
    UserSettingsTableData settings,
  ) {
    final site = siteWithDist.site;
    final distanceStr = _userPosition == null
        ? null
        : formatDistance(siteWithDist.distanceKm, settings.unitSystem);
    final lastVisit = _lastVisits[site.siteId];
    final recent = lastVisit != null
        ? 'Last: ${_formatShortDate(lastVisit)}'
        : 'No previous check-in';
    final firstEligible = isFirstEligible(_nearbyFirstStates[site.siteId]);

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: ListTile(
        selected: site.siteId == _selectedSiteId,
        leading: _buildCheckinLeadingIcon(theme, firstEligible),
        title: Text(
          checkinPickerLabel(
            name: site.name,
            status: site.status,
            distance: distanceStr,
          ),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (firstEligible) const Text('FIRST eligible'),
            Text(recent, style: theme.textTheme.bodySmall),
          ],
        ),
        trailing: FilledButton.tonal(
          onPressed: () => _handleCheckin(siteWithDist),
          child: const Text('Check In'),
        ),
        onTap: () {
          setState(() => _selectedSiteId = site.siteId);
          _zoomToSite(site);
        },
      ),
    );
  }

  String _emptyCheckinMessage() {
    if (_searchAll) {
      return _siteQuery.trim().isEmpty
          ? 'No superchargers saved yet'
          : 'No matching superchargers';
    }
    if (_userPosition == null) return 'Getting location...';
    final label = _emptyNearbyLabel;
    return label == null ? 'No superchargers nearby' : 'No $label';
  }

  String _formatShortDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Widget _buildCheckinLeadingIcon(ThemeData theme, bool firstEligible) {
    // No qualifying community check-in on or after date_opened.
    if (firstEligible) {
      return Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: Colors.amber.shade100,
          shape: BoxShape.circle,
        ),
        child: const Icon(Icons.star, color: Colors.amber),
      );
    }
    // Open but not visited
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: Colors.green.shade100,
        shape: BoxShape.circle,
      ),
      child: const Icon(Icons.ev_station, color: Colors.green),
    );
  }

  /// Moves the open nearby list to a live fix that arrives after it loaded:
  /// a start from a stale last-known position, or a real move.
  // ponytail: a 200 m move reselects the closest Site; keep the user's pick
  // if that ever interrupts a check-in.
  void _onLiveFix(Position pos) {
    if (!mounted) return;
    // The open fix timed out, as on a first launch with a cold GPS: center
    // on the first live one instead of leaving the whole country in view.
    if (_userPosition == null &&
        !_userMovedMap &&
        !_siteFocused &&
        _mapReady &&
        !_showCheckinDrawer) {
      _userMovedMap = true;
      _mapController.move(LatLng(pos.latitude, pos.longitude), 10);
    }
    if (kIsWeb && !_receivedLiveFix) {
      _receivedLiveFix = true;
      _syncLocatedSites(pos);
    }
    if (!_showCheckinDrawer || _siteFocused || _isLoadingLocation) {
      return;
    }
    final at = _userPosition;
    // A list the user switched to search stays on search.
    if (at != null && _searchAll) return;
    if (at != null &&
        distanceKm(at.latitude, at.longitude, pos.latitude, pos.longitude) <
            0.2) {
      return;
    }
    setState(() {
      _userPosition = pos;
      _locationError = null;
    });
    _loadNearbySites();
  }

  Future<void> _syncLocatedSites(Position position) async {
    try {
      await SyncService.instance.syncSites(
        latitude: position.latitude,
        longitude: position.longitude,
      );
    } catch (e) {
      debugPrint('Location site sync failed: $e');
    }
  }

  Future<void> _fetchLocationForCheckin() async {
    setState(() {
      _isLoadingLocation = true;
      _locationError = null;
    });

    try {
      // Try to use cached location first
      Position? position = LocationService.instance.cachedPosition;
      position ??= await LocationService.instance.getCurrentPosition();

      if (position == null) {
        setState(() {
          _isLoadingLocation = false;
          _locationError = 'Could not determine location';
          _searchAll = true;
        });
        await _loadSearchSites();
        return;
      }

      setState(() {
        _userPosition = position;
        _isLoadingLocation = false;
      });

      // Load nearby sites first
      await _loadNearbySites();

      // Then auto-zoom to include user and nearest site
      await _autoZoomMapToCheckin();
    } catch (e) {
      debugPrint('Failed to get location: $e');
      if (!mounted) return;
      setState(() {
        _isLoadingLocation = false;
        _locationError = 'Location error: ${e.toString().split('\n').first}';
        _searchAll = true;
      });
      await _loadSearchSites();
    }
  }

  Future<void> _openFullSearch() async {
    setState(() => _searchAll = true);
    await _loadSearchSites();
  }

  Future<void> _showClosest() async {
    _searchGeneration++;
    _siteSearchController.clear();
    _siteQuery = '';
    await _loadNearbySites();
  }

  List<Site> _matchingSites() {
    final query = _siteQuery.trim().toLowerCase();
    final matched = query.isEmpty
        ? _allSites
        : _allSites.where((site) => site.name.toLowerCase().contains(query));
    return matched.take(40).toList();
  }

  List<SiteWithDistance> _withDistance(List<Site> sites) {
    final position = _userPosition;
    return [
      for (final site in sites)
        (
          site: site,
          distanceKm: position == null
              ? 0.0
              : distanceKm(
                  position.latitude,
                  position.longitude,
                  site.latitude,
                  site.longitude,
                ),
        ),
    ];
  }

  Future<void> _loadSearchSites() async {
    setState(() => _isLoadingSites = true);
    try {
      if (_allSites.isEmpty) {
        final sites = await DatabaseService.db.getSites();
        sites.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
        _allSites = sites;
      }
      await _applySiteQuery();
    } catch (e) {
      debugPrint('Failed to load sites for search: $e');
      if (mounted) setState(() => _isLoadingSites = false);
    }
  }

  Future<void> _applySiteQuery() async {
    final generation = ++_searchGeneration;
    final visible = _matchingSites();
    final ids = visible.map((site) => site.siteId).toList();
    final lastVisits = await DatabaseService.db.getLastVisitDates(ids);
    final states = await firstStates(visible, DateTime.now());
    final settings = await DatabaseService.db.getUserSettings();
    if (!mounted || generation != _searchGeneration) return;
    setState(() {
      _drawerSettings = settings;
      _searchAll = true;
      _nearbySites = _withDistance(visible);
      _lastVisits = lastVisits;
      _nearbyFirstStates = states;
      _isLoadingSites = false;
      _selectedSiteId = null;
    });
  }

  Future<void> _loadNearbySites() async {
    if (_userPosition == null) return;

    setState(() => _isLoadingSites = true);

    try {
      // Get user settings for radius
      final settings = await DatabaseService.db.getUserSettings();

      final sites = nearbySites(
        await DatabaseService.db.getSites(
          status: SiteStatus.open,
          visited: settings.includeVisitedNearby ? null : false,
        ),
        _userPosition!.latitude,
        _userPosition!.longitude,
        radiusKm: settings.checkinRadiusKm,
        limit: 10,
      );

      final siteIds = sites.map((s) => s.site.siteId).toList();
      final lastVisits = await DatabaseService.db.getLastVisitDates(siteIds);
      final states = await firstStates([
        for (final s in sites) s.site,
      ], DateTime.now());

      final radius = settings.unitSystem == UnitSystem.imperial
          ? '${displayFromKm(settings.checkinRadiusKm, UnitSystem.imperial).round()} mi'
          : '${settings.checkinRadiusKm.round()} km';
      setState(() {
        _drawerSettings = settings;
        _emptyNearbyLabel = settings.includeVisitedNearby
            ? 'superchargers within $radius'
            : 'unvisited superchargers within $radius';
        _searchAll = false;
        _nearbySites = sites;
        _lastVisits = lastVisits;
        _nearbyFirstStates = states;
        _isLoadingSites = false;
        _selectedSiteId = sites.isEmpty ? null : sites.first.site.siteId;
      });
    } catch (e) {
      debugPrint('Failed to load nearby sites: $e');
      setState(() => _isLoadingSites = false);
    }
  }

  Future<void> _autoZoomMapToCheckin() async {
    if (!mounted || _userPosition == null || _siteFocused) return;

    final userLatLng = LatLng(
      _userPosition!.latitude,
      _userPosition!.longitude,
    );

    // Up to 3 nearest sites. With none in the check-in radius, show the
    // nearest unvisited site within 1000 mi / 1500 km instead.
    var sitesToShow = [for (final s in _nearbySites.take(3)) s.site];
    if (sitesToShow.isEmpty) {
      final settings = await DatabaseService.db.getUserSettings();
      final fallbackKm = settings.unitSystem == UnitSystem.imperial
          ? kmFromDisplay(1000, UnitSystem.imperial)
          : 1500.0;
      final unvisited = await DatabaseService.db.getSites(
        status: SiteStatus.open,
        visited: false,
      );
      sitesToShow = [
        for (final s in nearbySites(
          unvisited,
          userLatLng.latitude,
          userLatLng.longitude,
          radiusKm: fallbackKm,
          limit: 1,
        ))
          s.site,
      ];
      if (!mounted || _siteFocused) return;
    }

    if (sitesToShow.isEmpty) {
      _mapController.move(userLatLng, 10);
      return;
    }

    // Calculate bounds to include user and all sites to show
    double minLat = userLatLng.latitude;
    double maxLat = userLatLng.latitude;
    double minLng = userLatLng.longitude;
    double maxLng = userLatLng.longitude;

    for (final site in sitesToShow) {
      if (site.latitude < minLat) minLat = site.latitude;
      if (site.latitude > maxLat) maxLat = site.latitude;
      if (site.longitude < minLng) minLng = site.longitude;
      if (site.longitude > maxLng) maxLng = site.longitude;
    }

    // Add padding (10%)
    final latPadding = (maxLat - minLat) * 0.1;
    final lngPadding = (maxLng - minLng) * 0.1;

    final bounds = LatLngBounds(
      LatLng(minLat - latPadding, minLng - lngPadding),
      LatLng(maxLat + latPadding, maxLng + lngPadding),
    );

    _mapController.fitCamera(
      CameraFit.bounds(
        bounds: bounds,
        // Clear the filter chips and site count above, the zoom buttons at
        // the side and the check-in drawer below, so no pin hugs an edge or
        // hides under a control.
        padding: EdgeInsets.fromLTRB(56, 120, 72, _drawerHeight + 40),
        maxZoom: 16,
      ),
    );
  }

  Future<void> _checkInFromSheet(Site site) async {
    // _handleCheckin takes a current fix and measures the distance.
    await _handleCheckin((site: site, distanceKm: 0));
  }

  Future<void> _handleCheckin(SiteWithDistance siteWithDist) async {
    final messenger = ScaffoldMessenger.of(context);
    // The check-in records this fix, so it must be current, not the map's.
    final waiting = messenger.showSnackBar(
      const SnackBar(content: Text('Getting your location...')),
    );
    final fix = await LocationService.instance.checkinFix(
      recent: _userPosition,
    );
    waiting.close();
    if (!mounted) return;
    if (fix != null) _userPosition = fix;
    var target = (
      site: siteWithDist.site,
      distanceKm: fix == null
          ? siteWithDist.distanceKm
          : distanceKm(
              fix.latitude,
              fix.longitude,
              siteWithDist.site.latitude,
              siteWithDist.site.longitude,
            ),
    );
    final confirmation = confirmSite(
      target.site,
      DateTime.now(),
      await _operationalNearYou(),
    );
    String? confirmMessage = confirmation?.message;
    final position = fix;
    final cached = LocationService.instance.cachedPosition;
    CheckinLog.event('checkin.start', {
      'site': target.site.siteId,
      'name': target.site.name,
      'status': target.site.status.name,
      // A date-only value stored as UTC midnight; log the calendar day.
      'opened': switch (target.site.firstOpeningDay) {
        final d? => formatCalendarDate(d.toUtc()),
        null => null,
      },
      'km': target.distanceKm,
      'position': _positionForLog(position),
      if (position == null) 'cachedPosition': _positionForLog(cached),
      'confirm': confirmation?.message,
      'alternatives': [
        for (final alt in confirmation?.alternatives ?? <SiteWithDistance>[])
          {'site': alt.site.siteId, 'km': alt.distanceKm},
      ],
    });
    if (confirmation != null && confirmation.alternatives.isNotEmpty) {
      if (!mounted) return;
      final choice = await _showDidYouMean(target.site, confirmation);
      CheckinLog.event('checkin.didYouMean', {
        'site': target.site.siteId,
        'choice': choice == null
            ? 'cancel'
            : choice.site.siteId == target.site.siteId
            ? 'here'
            : choice.site.siteId,
      });
      if (choice == null) return;
      // A different Site is Operational, so it checks in without confirming.
      if (choice.site.siteId != target.site.siteId) {
        target = choice;
        confirmMessage = null;
      }
    }
    if (!mounted) return;
    final site = target.site;
    final delivery = await showCheckinDialog(
      context,
      site: site,
      distanceKm: target.distanceKm,
      position: fix,
      confirmMessage: confirmMessage,
    );
    if (delivery == null) {
      CheckinLog.event('checkin.cancel', {'site': site.siteId});
      return;
    }

    messenger.showSnackBar(
      SnackBar(
        content: Text(switch (delivery) {
          Delivery.sent => 'Checked in to ${site.name}.',
          Delivery.waitingForSignIn =>
            'Saved. Sign in to supercharging.life to send it.',
          Delivery.waiting =>
            'Checked in to ${site.name}. Pending until it sends.',
        }),
      ),
    );
    _closeDrawer();
    _loadSites();
  }

  /// A position for the check-in log: where, how sure, and how old.
  static Map<String, Object?>? _positionForLog(Position? p) => p == null
      ? null
      : {
          'lat': p.latitude,
          'lon': p.longitude,
          'accuracy': p.accuracy,
          'ageSec': DateTime.now().difference(p.timestamp).inSeconds,
          'mocked': p.isMocked,
        };

  /// Operational Sites within the check-in search radius of the user, nearest
  /// first. Empty without a location fix.
  Future<List<SiteWithDistance>> _operationalNearYou() async {
    final position = _userPosition ?? LocationService.instance.cachedPosition;
    if (position == null) return const [];
    final settings = await DatabaseService.db.getUserSettings();
    final nearby = nearbySites(
      await DatabaseService.db.getSites(),
      position.latitude,
      position.longitude,
      radiusKm: settings.checkinRadiusKm,
      limit: 20,
    );
    return nearby.where((s) => isOperational(s.site.status)).toList();
  }

  /// "Did you mean?" for a Site that needs confirming. Returns the Site to
  /// check in to ([site] itself for "No, check in here"), or null to cancel.
  Future<SiteWithDistance?> _showDidYouMean(
    Site site,
    SiteConfirmation confirmation,
  ) async {
    final settings = await DatabaseService.db.getUserSettings();
    if (!mounted) return null;
    final here = (site: site, distanceKm: 0);
    return showDialog<SiteWithDistance>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Did you mean?'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(confirmation.message),
              const SizedBox(height: 8),
              for (final alt in confirmation.alternatives)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(alt.site.name),
                  subtitle: Text(
                    formatDistance(alt.distanceKm, settings.unitSystem),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(context, alt),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, here),
            child: Text('No, check in at ${site.name}'),
          ),
        ],
      ),
    );
  }
}

/// Custom map marker with accessible design: Okabe-Ito colour paired with a
/// redundant glyph (SPEC Section 5). [firstState] comes from the First module;
/// it is ignored for sites that are not Operational.
class _MapMarker extends StatelessWidget {
  final Site site;
  final FirstState? firstState;

  const _MapMarker({required this.site, this.firstState});

  @override
  Widget build(BuildContext context) {
    return PinDot(
      markerStyleFor(
        status: site.status,
        firstState: firstState ?? FirstState.passed,
        visited: site.visited,
      ),
    );
  }
}
