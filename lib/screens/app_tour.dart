import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:showcase_tutorial/showcase_tutorial.dart';

import '../database/database.dart';
import '../services/database_service.dart';
import '../services/first_run.dart';
import '../services/location_service.dart';
import '../services/nearest_site_service.dart';
import '../services/notification_service.dart';

/// The tour's stops, in order. Each tab gets one, and each permission is
/// asked for at the control that uses it.
enum TourStep {
  map,
  locate,
  filters,
  legend,
  checkin,
  nearby,
  visits,
  settings,
  appearance,
  alerts,
  liveUpdate,
}

/// A tour over the live app: it switches tabs and opens the Check-in list
/// itself, and spotlights one control at a time.
class AppTour {
  AppTour({
    required this.prepare,
    required this.locate,
    required this.allowBackgroundLocation,
    required this.turnOnLiveUpdate,
  });

  final showcase = GlobalKey<ShowCaseWidgetState>();

  /// Brings up [TourStep]'s screen: its tab, the Check-in list, or the
  /// Settings row scrolled into view.
  final Future<void> Function(TourStep step) prepare;

  /// Asks for location and centers the map, as the recenter button does.
  final Future<void> Function() locate;
  final Future<void> Function() allowBackgroundLocation;
  final Future<void> Function() turnOnLiveUpdate;

  final Map<TourStep, GlobalKey> keys = {
    for (final step in TourStep.values)
      step: GlobalKey(debugLabel: 'tour ${step.name}'),
  };

  /// A first run lets the first location fix set the units.
  bool _firstRun = false;

  /// Only phones have the Live Update.
  final List<TourStep> steps = [
    for (final step in TourStep.values)
      if (step != TourStep.liveUpdate ||
          (!kIsWeb &&
              (defaultTargetPlatform == TargetPlatform.android ||
                  defaultTargetPlatform == TargetPlatform.iOS)))
        step,
  ];

  void start({bool firstRun = false}) {
    _firstRun = firstRun;
    showcase.currentState?.startShowCase(
      [for (final step in steps) keys[step]!],
      force: true,
      // Lets the map lay out first.
      delay: const Duration(milliseconds: 600),
    );
  }

  TourStep stepOf(GlobalKey key) =>
      keys.entries.firstWhere((entry) => entry.value == key).key;
}

class AppTourScope extends InheritedWidget {
  const AppTourScope({super.key, required this.tour, required super.child});

  final AppTour tour;

  static AppTour? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppTourScope>()?.tour;

  @override
  bool updateShouldNotify(AppTourScope oldWidget) => tour != oldWidget.tour;
}

/// Marks [child] as the tour's [step]. Outside the app shell, as in a test
/// of one screen, it is just [child].
Widget tourTarget(
  BuildContext context,
  TourStep step,
  Widget child, {
  ShapeBorder shape = const RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(16)),
  ),
}) {
  final tour = AppTourScope.maybeOf(context);
  if (tour == null) return child;
  return Showcase.withWidget(
    key: tour.keys[step]!,
    targetShapeBorder: shape,
    targetPadding: const EdgeInsets.all(4),
    container: _TourCard(tour: tour, step: step),
    child: child,
  );
}

const _copy = <TourStep, (IconData, String, String)>{
  TourStep.map: (
    Icons.map,
    'Map',
    'Pins show the Superchargers you haven\'t visited yet. Tap one for '
        'stalls, directions, and Check In.',
  ),
  TourStep.filters: (
    Icons.filter_list,
    'Filters',
    'Choose the sites to show: Tesla or other EVs, sites under '
        'construction, the ones you have visited, or all. Use the other menu '
        'to pick a charger type.',
  ),
  TourStep.legend: (
    Icons.palette_outlined,
    'Pin colors',
    'A green ring marks a First that nobody has claimed yet. A blue clock '
        'means someone checked in first today, so check in before local '
        'midnight to share the First.',
  ),
  TourStep.locate: (
    Icons.my_location,
    'Your location',
    kIsWeb
        ? 'Location centers the map on you and loads nearby Superchargers. It '
              'only works while this page is open.'
        : 'Location centers the map on you, loads nearby Superchargers, and '
              'finds the site you\'re at when you check in.',
  ),
  TourStep.checkin: (
    Icons.bolt,
    'Check-in',
    'Charging somewhere? Tap Check-in.',
  ),
  TourStep.nearby: (
    Icons.list,
    'Sites near you',
    'Nearest first, so you can log a visit in one tap. Sites where you could '
        'still claim a First are marked, and search finds any site by name.',
  ),
  TourStep.visits: (
    Icons.place,
    'Visits',
    'Your check-ins land here, newest first, synced with supercharging.life. '
        'Unsent ones show as Pending, and you can delete any made by mistake.',
  ),
  TourStep.settings: (
    Icons.settings,
    'Settings',
    'Adjust alerts, radius settings, vehicles, and layout. The next cards '
        'point out a few.',
  ),
  TourStep.appearance: (
    Icons.palette_outlined,
    'Theme and units',
    'Pick light, dark, or your wallpaper\'s colors. The units follow where '
        'you are, and tapping Distance Units changes them.',
  ),
  TourStep.alerts: (
    Icons.notifications,
    'Alerts',
    kIsWeb
        ? 'Hear about new Superchargers and Firsts near you. In a browser, '
              'alerts only show while this page is open.'
        : 'Hear about new Superchargers and Firsts near you. The app checks '
              'in the background.',
  ),
  TourStep.liveUpdate: (
    Icons.near_me,
    'Nearest unvisited site',
    'While you drive, a Live Update shows the distance and direction to the '
        'nearest unvisited site and offers Check In when you arrive. It '
        'keeps running after you close the app, until you turn it off in '
        'Settings.',
  ),
};

const _liveActivityCopy =
    'While you drive, a Live Activity shows the distance and direction to the '
    'nearest unvisited site and offers Check In when you arrive. It runs for '
    'up to 8 hours or until you swipe the app away, and starts again when you '
    'open the app. Before iOS 16.2, or with Live Activities off, you get an '
    'alert when you arrive instead, if location is allowed all the time.';

class _TourCard extends StatelessWidget {
  const _TourCard({required this.tour, required this.step});

  final AppTour tour;
  final TourStep step;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    var (icon, title, body) = _copy[step]!;
    if (step == TourStep.liveUpdate &&
        defaultTargetPlatform == TargetPlatform.iOS) {
      body = _liveActivityCopy;
    }
    final index = tour.steps.indexOf(step);
    final last = index == tour.steps.length - 1;
    final showcase = tour.showcase.currentState;
    final width = math.min(400.0, MediaQuery.sizeOf(context).width - 40);
    // The showcase wraps the card in a tap target that would fold all its
    // text into one label; keep the title, body and status separate.
    return Semantics(
      explicitChildNodes: true,
      child: Material(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
        elevation: 3,
        child: SizedBox(
          width: width,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Row(
                    children: [
                      Icon(icon, color: theme.colorScheme.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(title, style: theme.textTheme.titleLarge),
                      ),
                      Text(
                        '${index + 1} of ${tour.steps.length}',
                        style: theme.textTheme.labelMedium,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(body, style: theme.textTheme.bodyMedium),
                      ..._extras(context),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    if (!last)
                      TextButton(
                        onPressed: () => showcase?.dismiss(),
                        child: const Text('Skip'),
                      ),
                    const Spacer(),
                    if (index > 0)
                      TextButton(
                        onPressed: () => showcase?.previous(),
                        child: const Text('Back'),
                      ),
                    const SizedBox(width: 4),
                    FilledButton(
                      onPressed: () => showcase?.next(),
                      child: Text(last ? 'Done' : 'Next'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  bool get _phone =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  List<Widget> _extras(BuildContext context) => switch (step) {
    TourStep.locate => [
      _AccessRow(
        icon: Icons.my_location,
        read: (asked) async =>
            switch (await LocationService.instance.locationAccess()) {
              LocationPermission.always => ('Allowed all the time', null),
              LocationPermission.whileInUse => (
                'Allowed while the app is open',
                null,
              ),
              LocationPermission.deniedForever when kIsWeb => (
                'Blocked. Allow it in your browser settings',
                null,
              ),
              LocationPermission.deniedForever => (
                'Blocked. Allow it in Settings',
                'Open settings',
              ),
              // A browser request that timed out without an answer.
              _ when asked && kIsWeb => (
                'Location not available yet',
                'Allow location',
              ),
              _ => ('Not allowed yet', 'Allow location'),
            },
        act: () async {
          final access = await LocationService.instance.locationAccess();
          if (!kIsWeb && access == LocationPermission.deniedForever) {
            await Geolocator.openAppSettings();
            return;
          }
          await tour.locate();
          final fix = LocationService.instance.cachedPosition;
          if (tour._firstRun && fix != null) {
            await unitsFromLocation(fix.latitude, fix.longitude);
          }
        },
      ),
    ],
    TourStep.alerts when _phone || kIsWeb => [
      _AccessRow(
        icon: Icons.notifications_active,
        read: (asked) async =>
            switch (await NotificationService.instance.notificationsAllowed()) {
              true => ('Notifications allowed', null),
              false when kIsWeb => (
                defaultTargetPlatform == TargetPlatform.iOS
                    ? 'Notifications are off. On iPhone, add this page to the '
                          'Home Screen first'
                    : 'Notifications are off. Allow them for this site in '
                          'your browser settings',
                null,
              ),
              false when asked => (
                'Notifications are off. Turn them on in Settings',
                null,
              ),
              _ => ('Not allowed yet', 'Allow notifications'),
            },
        act: NotificationService.instance.requestPermissions,
      ),
      if (_phone)
        _AccessRow(
          icon: Icons.location_on,
          why: defaultTargetPlatform == TargetPlatform.android
              ? 'Alerts follow you when you allow location all the time. On the '
                    'next screen, choose "Allow all the time", then go back to the '
                    'tour.'
              : 'Alerts follow you when you allow location all the time.',
          read: (asked) async => switch (await Geolocator.checkPermission()) {
            LocationPermission.always => ('Allowed all the time', null),
            LocationPermission.whileInUse => (
              'Only while the app is open',
              'Allow all the time',
            ),
            // Background access comes after access while in use.
            _ => ('Allow location on the map first', null),
          },
          act: tour.allowBackgroundLocation,
        ),
    ],
    TourStep.liveUpdate => [
      const SizedBox(height: 12),
      const LiveUpdatePreview(),
      _AccessRow(
        icon: Icons.near_me,
        read: (asked) async =>
            (await DatabaseService.db.getUserSettings()).nearestSiteLiveUpdate
            ? ('On', null)
            : ('Off', 'Turn it on'),
        act: tour.turnOnLiveUpdate,
      ),
    ],
    _ => const [],
  };
}

/// A permission or switch: its state, and the button that changes it. Reads
/// again after the button and when the app returns from system settings.
class _AccessRow extends StatefulWidget {
  const _AccessRow({
    required this.icon,
    required this.read,
    required this.act,
    this.why,
  });

  final IconData icon;
  final String? why;

  /// The state and the button label, null for no button. [asked] is true
  /// once the button ran.
  final Future<(String, String?)> Function(bool asked) read;
  final Future<void> Function() act;

  @override
  State<_AccessRow> createState() => _AccessRowState();
}

class _AccessRowState extends State<_AccessRow> {
  (String, String?)? _state;
  bool _asked = false;
  bool _busy = false;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _read);
    _read();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _read() async {
    final state = await widget.read(_asked);
    if (mounted) setState(() => _state = state);
  }

  Future<void> _tap() async {
    setState(() => _busy = true);
    try {
      await widget.act();
    } finally {
      _asked = true;
      await _read();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = _state;
    if (state == null) return const SizedBox(height: 48);
    final (status, action) = state;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.why case final why?) ...[
            Text(why, style: theme.textTheme.bodyMedium),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              Icon(widget.icon, size: 20),
              const SizedBox(width: 12),
              Expanded(child: Text(status, style: theme.textTheme.bodyMedium)),
            ],
          ),
          if (action != null) ...[
            const SizedBox(height: 8),
            OutlinedButton(onPressed: _busy ? null : _tap, child: Text(action)),
          ],
        ],
      ),
    );
  }
}

/// The Live Update as it would look now: the nearest unvisited site to the
/// user, on the way and on arrival. Without a location or sites yet, it
/// shows screenshots taken at the middle of the lower 48 states.
class LiveUpdatePreview extends StatefulWidget {
  const LiveUpdatePreview({super.key});

  @override
  State<LiveUpdatePreview> createState() => _LiveUpdatePreviewState();
}

class _LiveUpdatePreviewState extends State<LiveUpdatePreview> {
  late final Future<(NearestSite, UnitSystem)?> _nearest = _load();

  Future<(NearestSite, UnitSystem)?> _load() async {
    final location = LocationService.instance;
    if (!await location.checkPermission()) return null;
    final position =
        location.cachedPosition ?? await location.getCurrentPosition();
    if (position == null) return null;
    final settings = await DatabaseService.db.getUserSettings();
    final sites = await DatabaseService.db.unvisitedSites(
      includeConstruction: settings.nearestSiteIncludeConstruction,
    );
    final nearest = findNearestSite(
      sites,
      position.latitude,
      position.longitude,
    );
    return nearest == null ? null : (nearest, settings.unitSystem);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget caption(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(text, style: theme.textTheme.labelMedium),
    );
    return FutureBuilder(
      future: _nearest,
      builder: (context, snapshot) {
        final data = snapshot.data;
        if (snapshot.connectionState != ConnectionState.done) {
          return const SizedBox(height: 160);
        }
        if (data == null) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              caption('On the way'),
              _screenshot('assets/tour/live_update_far.png', 'on the way'),
              const SizedBox(height: 8),
              caption('When you arrive'),
              _screenshot(
                'assets/tour/live_update_arrived.png',
                'on arrival, with Check In',
              ),
            ],
          );
        }
        final (nearest, units) = data;
        final arrived = (site: nearest.site, km: 0.0, bearing: nearest.bearing);
        final here = nearest.km < checkInFromNotificationKm;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!here) ...[
              caption('Now'),
              _LiveUpdateCard(nearest: nearest, units: units),
              const SizedBox(height: 8),
            ],
            caption('When you arrive'),
            _LiveUpdateCard(nearest: here ? nearest : arrived, units: units),
          ],
        );
      },
    );
  }

  Widget _screenshot(String asset, String when) => ClipRRect(
    borderRadius: BorderRadius.circular(16),
    child: Image.asset(
      asset,
      semanticLabel: 'A Live Update with the nearest site, $when',
    ),
  );
}

/// A drawing of the Android 17 Live Update, filled in from the same text.
class _LiveUpdateCard extends StatelessWidget {
  const _LiveUpdateCard({required this.nearest, required this.units});

  final NearestSite nearest;
  final UnitSystem units;

  /// The app icon's red, whatever the app's theme.
  static const _iconRed = Color(0xFFE82127);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = liveUpdateText(
      nearest,
      units,
      // On arrival the real one shows an arrow for the way you are driving.
      ' ${directionTo(nearest.bearing, travel: nearest.km == 0 ? nearest.bearing : null)}',
    );
    Widget button(String label) => Expanded(
      child: OutlinedButton(onPressed: () {}, child: Text(label)),
    );
    return Semantics(
      label:
          'A Live Update: ${nearest.site.name}, ${text.metric}'
          '${text.checkIn ? ', with Check In' : ''}',
      child: ExcludeSemantics(
        child: IgnorePointer(
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    const CircleAvatar(
                      radius: 18,
                      backgroundColor: _iconRed,
                      foregroundColor: Colors.white,
                      child: Icon(Icons.bolt),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            nearest.site.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium,
                          ),
                          Text(
                            text.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(text.metric, style: theme.textTheme.headlineSmall),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    button('Navigate'),
                    if (text.checkIn) ...[
                      const SizedBox(width: 8),
                      button('Check In'),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
