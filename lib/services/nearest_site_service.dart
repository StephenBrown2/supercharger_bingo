import 'dart:async';
import 'dart:io' show Platform;
import 'dart:isolate';
import 'dart:ui' show DartPluginRegistrant, IsolateNameServer;

import 'package:flutter/foundation.dart' show kIsWeb, debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:geolocator/geolocator.dart';

import '../database/database.dart';
import '../screens/map_site_type.dart';
import 'database_service.dart';
import 'location_service.dart';
import 'notification_service.dart';

const String nearestSiteChannelId = 'nearest_unvisited';

/// Notification action that opens the site in a navigation app.
const String navigateActionId = 'navigate';
const int _notificationId = 7302;
const _refreshPortName = 'supercharger_bingo/live_update/refresh';

typedef NearestSite = ({Site site, double km, double bearing});

/// Closest site by straight-line distance, or null when [sites] is empty.
/// ponytail: linear scan, fine for a few thousand sites per GPS fix.
NearestSite? findNearestSite(List<Site> sites, double lat, double lon) {
  NearestSite? best;
  for (final site in sites) {
    final km = distanceKm(lat, lon, site.latitude, site.longitude);
    if (best == null || km < best.km) {
      best = (site: site, km: km, bearing: 0);
    }
  }
  if (best == null) return null;
  final bearing = Geolocator.bearingBetween(
    lat,
    lon,
    best.site.latitude,
    best.site.longitude,
  );
  return (site: best.site, km: best.km, bearing: bearing);
}

/// Under this distance (0.1 mi) the Live Update offers Check In.
const double checkInFromNotificationKm = 0.1 * 1.609344;

/// Eight-point compass direction for a bearing in degrees (-180 to 180).
String compassPoint(double bearing) {
  const points = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
  return points[((bearing % 360) / 45).round() % 8];
}

/// Arrow toward a site [relative] degrees clockwise from straight ahead.
String directionArrow(double relative) => const [
  '↑',
  '↗',
  '→',
  '↘',
  '↓',
  '↙',
  '←',
  '↖',
][((relative % 360) / 45).round() % 8];

/// Below this speed (2 m/s, about 4.5 mph) the GPS course is too noisy.
const double movingMetersPerSecond = 2;

/// Way to a site at [bearing]: an arrow relative to the direction of
/// [travel] while moving, else relative to the [compass] heading while the
/// phone lies flat, else compass letters. Headings are degrees from true
/// north.
String directionTo(double bearing, {double? travel, double? compass}) {
  final facing = travel ?? compass;
  return facing == null
      ? compassPoint(bearing)
      : directionArrow(bearing - facing);
}

/// Where a site lies from the user, such as "Northwest of here", for a
/// [compassPoint]. Stands in for a missing street.
String directionPhrase(String point) =>
    '${const {'N': 'North', 'NE': 'Northeast', 'E': 'East', 'SE': 'Southeast', 'S': 'South', 'SW': 'Southwest', 'W': 'West', 'NW': 'Northwest'}[point]} of here';

/// Status bar chip text. Android shows about seven characters.
String chipDistance(double km, UnitSystem units) {
  final value = displayFromKm(km, units);
  final unit = units == UnitSystem.imperial ? 'mi' : 'km';
  final number = value < 10
      ? value.toStringAsFixed(1)
      : value.round().toString();
  return '$number $unit';
}

/// What the Live Update shows for [nearest]: the large distance with
/// [direction] (empty when directions are off), the line under the site
/// name, and whether it offers Check In. The tour's preview uses it too.
({String metric, String label, String construction, bool checkIn})
liveUpdateText(NearestSite nearest, UnitSystem units, String direction) {
  final site = nearest.site;
  final construction = site.status == SiteStatus.construction
      ? ' · Under construction'
      : '';
  final street = site.street?.trim();
  final place = street != null && street.isNotEmpty
      ? street
      : direction.isEmpty
      ? 'Distance'
      : directionPhrase(compassPoint(nearest.bearing));
  return (
    // At 0.0 the compass point is GPS noise. Arrows from the driving
    // direction or the phone compass still help, so they stay.
    metric:
        displayFromKm(nearest.km, units) < 0.05 &&
            direction.trim() == compassPoint(nearest.bearing)
        ? chipDistance(nearest.km, units)
        : '${chipDistance(nearest.km, units)}$direction',
    label: withSiteType(site, '$place$construction'),
    construction: construction,
    checkIn: nearest.km < checkInFromNotificationKm,
  );
}

/// Starts and stops the Live Update showing the nearest unvisited site: an
/// Android notification, or an iOS Live Activity. [_LiveUpdate] fills in both.
///
/// Android runs it in NearestSiteEngineService, a location foreground service
/// with its own Flutter engine running [nearestSiteMain], so it keeps
/// updating after Back or a swipe in Recents closes the app. iOS keeps this
/// engine running in the background (NearestSiteLiveActivity) until the app is
/// swiped away.
class NearestSiteService {
  static final NearestSiteService instance = NearestSiteService._();
  NearestSiteService._();

  static const _service = MethodChannel('supercharger_bingo/nearest_site');
  final _plugin = FlutterLocalNotificationsPlugin();

  /// The iOS update, which lives in this engine once it was turned on.
  _LiveUpdate? _update;

  bool get _supported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  /// Signal the running update after the outbox commits a confirmation or new
  /// sites arrive. The foreground app and background worker both send
  /// through this port.
  static void dataChanged() {
    if (kIsWeb) return;
    IsolateNameServer.lookupPortByName(_refreshPortName)?.send(null);
  }

  /// Whether the Live Update outlives Back closing the app. iOS has no Back.
  Future<bool> isRunning() async =>
      !kIsWeb &&
      Platform.isAndroid &&
      await _service.invokeMethod<bool>('isRunning') == true;

  /// Whether iOS can show the Live Activity: from 16.2, unless the user
  /// turned Live Activities off. Null elsewhere.
  Future<bool?> liveActivitiesEnabled() async => !kIsWeb && Platform.isIOS
      ? await _service.invokeMethod<bool>('liveActivitiesEnabled')
      : null;

  /// Route Live Update taps to the map, and on iOS data changes to this
  /// engine. Call once at startup.
  Future<void> listen() async {
    if (!_supported) return;
    if (Platform.isIOS) {
      _onDataChanged(_resync);
    }
    void open(Object? request) {
      if (request is! Map) return;
      NotificationService.instance.openSite(
        request['siteId'] as int,
        checkIn: request['checkIn'] == true,
        navigate: request['navigate'] == true,
      );
    }

    _service.setMethodCallHandler((call) async {
      if (call.method == 'openSite') open(call.arguments);
    });
    open(await _service.invokeMethod<Object?>('takeLaunchSite'));
  }

  /// Start, restart, or stop to match [settings]. Safe to call after any
  /// settings save. Call from the foreground: Android only lets a location
  /// service start while the app is visible, and iOS a Live Activity.
  Future<void> sync(UserSettingsTableData settings) =>
      // One failure must not stop later calls.
      _queue = _queue.catchError((_) {}).then((_) => _sync(settings));
  Future<void> _queue = Future.value();

  Future<void> _resync() async =>
      sync(await DatabaseService.db.getUserSettings());

  Future<void> _sync(UserSettingsTableData settings) async {
    if (!_supported) return;
    if (Platform.isIOS) await _syncArrivalAlerts(settings);
    // iOS starts it itself once location is allowed.
    if (!settings.nearestSiteLiveUpdate ||
        Platform.isAndroid &&
            !await LocationService.instance.checkPermission()) {
      await _service.invokeMethod<void>('stop');
      return;
    }
    if (Platform.isIOS) {
      // Listens before the first fix arrives.
      final update = _update ??= _LiveUpdate(settings);
      await _service.invokeMethod<void>('start');
      return update.apply(settings);
    }
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(
          const AndroidNotificationChannel(
            nearestSiteChannelId,
            'Nearest Unvisited Site',
            description: 'Distance to the closest unvisited Supercharger',
            // Low keeps it silent. Live Updates only rule out minimum
            // importance.
            importance: Importance.low,
          ),
        );
    // The service only restarts its engine when this changes, so opening the
    // app again leaves a running update alone.
    await _service.invokeMethod<void>('start', {
      'id': _notificationId,
      'key':
          '${settings.nearestSiteIncludeConstruction}|'
          '${settings.nearestSiteShowDirection}|'
          '${settings.unitSystem.name}',
    });
  }

  /// iOS only: alerts on reaching an unvisited site, which also work with the
  /// app closed. iOS watches the sites itself (SiteGeofences in AppDelegate)
  /// while location is allowed all the time. An empty list turns them off.
  Future<void> _syncArrivalAlerts(UserSettingsTableData settings) async {
    var fix = LocationService.instance.cachedPosition ?? _update?._position;
    if (settings.nearestSiteLiveUpdate && settings.lastLatitude == null) {
      fix ??= await LocationService.instance.getCurrentPosition();
    }
    final lat = fix?.latitude ?? settings.lastLatitude;
    final lng = fix?.longitude ?? settings.lastLongitude;
    final sites = settings.nearestSiteLiveUpdate && lat != null && lng != null
        ? geofenceCandidates(
            await DatabaseService.db.unvisitedSites(
              includeConstruction: settings.nearestSiteIncludeConstruction,
            ),
            lat,
            lng,
          )
        : const <Site>[];
    await _service.invokeMethod<void>('watchArrivals', {
      'lat': lat,
      'lng': lng,
      'sites': [
        for (final site in sites)
          {
            'id': site.siteId,
            'name': site.name,
            'lat': site.latitude,
            'lng': site.longitude,
          },
      ],
    });
  }
}

/// Runs [refresh] in this engine when [NearestSiteService.dataChanged]
/// is called in any engine.
void _onDataChanged(void Function() refresh) {
  final port = RawReceivePort((_) => refresh());
  // A restarted service replaces the previous engine's port.
  IsolateNameServer.removePortNameMapping(_refreshPortName);
  IsolateNameServer.registerPortWithName(port.sendPort, _refreshPortName);
}

/// The [count] sites nearest the user, nearest first. iOS watches 19 at a
/// time and picks again from these as the user moves.
/// shortcut: a fixed list, refreshed when the app opens or a check-in
/// lands; on a long trip with the app closed, sites beyond it are missed.
List<Site> geofenceCandidates(
  List<Site> sites,
  double lat,
  double lng, {
  int count = 100,
}) {
  final byDistance = [
    for (final site in sites)
      (site, distanceKm(lat, lng, site.latitude, site.longitude)),
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final (site, _) in byDistance.take(count)) site];
}

/// Entry point for NearestSiteEngineService's engine. It reads the settings
/// once; a change restarts the engine.
@pragma('vm:entry-point')
Future<void> nearestSiteMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  await DatabaseService.initialize();
  final settings = await DatabaseService.db.getUserSettings();
  _LiveUpdate(settings).start();
}

class _LiveUpdate {
  _LiveUpdate(this._settings) {
    _native.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'heading':
          _compass = (call.arguments as num?)?.toDouble();
          await _render();
        // iOS sends its own fixes: geolocator has one stream per engine, and
        // the map's stops in the background.
        case 'position':
          final first = _position == null;
          await _update(Position.fromMap(call.arguments));
          // The arrival alerts may have had no location to start from.
          if (first && Platform.isIOS) {
            await NearestSiteService.instance._resync();
          }
        // A new activity on iOS starts empty, not with where the last ended.
        case 'started':
          _refreshRequest++;
          _position = null;
          _nearest = null;
          _compass = null;
          _lastShown = null;
      }
    });
  }
  UserSettingsTableData _settings;
  static const _native = MethodChannel('supercharger_bingo/live_update');
  String? _lastShown;
  Position? _position;
  NearestSite? _nearest;
  int _refreshRequest = 0;

  /// True-north heading of the phone's top edge while it lies flat, from the
  /// native side's sensors; null when tilted or without a sensor.
  double? _compass;

  /// Android, in the service's own engine.
  void start() {
    _onDataChanged(_refresh);
    LocationService.instance.getPositionStream().listen(
      _update,
      onError: (Object e) => debugPrint('NearestSiteService: $e'),
    );
  }

  /// iOS, where changed settings do not restart the engine.
  Future<void> apply(UserSettingsTableData settings) async {
    _settings = settings;
    _compass = null;
    final position = _position;
    if (position != null) await _update(position);
  }

  Future<void> _update(Position position) async {
    _position = position;
    await _refresh();
    if (_settings.nearestSiteShowDirection) {
      // Starts the compass once; later fixes keep its declination current.
      await _native.invokeMethod<void>('watchHeading', {
        'latitude': position.latitude,
        'longitude': position.longitude,
      });
    }
  }

  Future<void> _refresh() async {
    final position = _position;
    if (position == null) return;
    final request = ++_refreshRequest;
    // This engine has its own database connection. Re-read after a
    // confirmation as well as on each GPS fix.
    final sites = await DatabaseService.db.unvisitedSites(
      includeConstruction: _settings.nearestSiteIncludeConstruction,
    );
    if (request != _refreshRequest) return;
    _nearest = findNearestSite(sites, position.latitude, position.longitude);
    if (_nearest == null) {
      await _show({
        'title': 'No unvisited sites',
        'body': 'Every site in the filter is visited',
      });
      return;
    }
    await _render();
  }

  /// Course over ground while moving. Fixes come every 50 m, so a fix older
  /// than 30 s means the car stopped and the compass may take over.
  /// ponytail: a stop without a later compass event keeps the last arrow;
  /// add a timer if that shows up in use.
  double? _travel(Position p) =>
      p.speed >= movingMetersPerSecond &&
          DateTime.now().difference(p.timestamp) < const Duration(seconds: 30)
      ? p.heading
      : null;

  Future<void> _render() async {
    final nearest = _nearest;
    final position = _position;
    if (nearest == null || position == null) return;
    final site = nearest.site;
    final units = _settings.unitSystem;
    final direction = _settings.nearestSiteShowDirection
        ? ' ${directionTo(nearest.bearing, travel: _travel(position), compass: _compass)}'
        : '';
    final text = liveUpdateText(nearest, units, direction);
    await _show({
      'title': site.name,
      'body':
          '${formatDistance(nearest.km, units)}$direction${text.construction}',
      'chip': chipDistance(nearest.km, units),
      // Android 17 shows the distance large on the right, with this line
      // under the name, such as "1.2 mi NE".
      'metric': text.metric,
      'metricLabel': text.label,
      'siteId': site.siteId,
      'checkIn': text.checkIn,
      'latitude': site.latitude,
      'longitude': site.longitude,
    });
  }

  Future<void> _show(Map<String, Object?> update) async {
    // Repost only when something in it changes.
    final key = update.toString();
    if (key == _lastShown) return;
    _lastShown = key;
    // False when Android notifications are off: post it again once allowed.
    if (await _native.invokeMethod<bool>('show', update) == false) {
      _lastShown = null;
    }
  }
}
