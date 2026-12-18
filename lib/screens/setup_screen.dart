import 'dart:io' show Platform;
import 'dart:ui' show PlatformDispatcher;

import 'package:drift/drift.dart' hide Column;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:geolocator/geolocator.dart';

import '../database/database.dart';
import '../services/database_service.dart';
import '../services/location_service.dart';
import '../services/notification_service.dart';
import '../services/sync_service.dart';
import '../services/timezone_service.dart';
import '../theme/app_theme.dart';

/// Places that sign road distances in miles.
const _imperialCountries = {'US', 'GB', 'LR', 'MM'};
const _imperialZones = {
  'America/New_York',
  'America/Detroit',
  'America/Chicago',
  'America/Menominee',
  'America/Denver',
  'America/Boise',
  'America/Phoenix',
  'America/Los_Angeles',
  'America/Anchorage',
  'America/Juneau',
  'America/Sitka',
  'America/Metlakatla',
  'America/Yakutat',
  'America/Nome',
  'America/Adak',
  'America/Puerto_Rico',
  'Pacific/Honolulu',
  'Europe/London',
  'Africa/Monrovia',
};
const _imperialZonePrefixes = [
  'America/Indiana/',
  'America/Kentucky/',
  'America/North_Dakota/',
  'US/',
];

UnitSystem unitsForTimezone(String timezone) =>
    _imperialZones.contains(timezone) ||
        _imperialZonePrefixes.any(timezone.startsWith)
    ? UnitSystem.imperial
    : UnitSystem.metric;

UnitSystem? unitsForCountry(String? countryCode) {
  if (countryCode == null || countryCode.isEmpty) return null;
  return _imperialCountries.contains(countryCode.toUpperCase())
      ? UnitSystem.imperial
      : UnitSystem.metric;
}

/// The tour's pages, in order. Each tab of the bottom bar gets a page, and a
/// permission is asked for on the page that explains what it is for.
enum _Page { map, units, checkin, visits, alerts, liveUpdate, settings }

/// First-run tour: what each tab does, with the permissions and choices that
/// go with it. Location comes first so it can preselect the units.
class SetupScreen extends StatefulWidget {
  final VoidCallback onDone;

  const SetupScreen({super.key, required this.onDone});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> with WidgetsBindingObserver {
  int _step = 0;
  bool _loaded = false;
  bool _saving = false;
  bool _unitsGuessed = false;

  LocationPermission? _location;
  UnitSystem _units = UnitSystem.imperial;
  double _notificationRadiusKm = 0;
  double _checkinRadiusKm = 0;
  bool _notifyNewSites = true;
  bool _notifyFirstEligible = true;
  PollingInterval _polling = PollingInterval.hours24;
  bool? _notificationsAllowed;
  bool _liveUpdate = false;

  bool get _isPhone => !kIsWeb && (Platform.isAndroid || Platform.isIOS);
  bool get _imperial => _units == UnitSystem.imperial;
  bool get _locationAllowed =>
      _location == LocationPermission.whileInUse ||
      _location == LocationPermission.always;

  /// The Live Update page shows only where Settings offers it: Android.
  late final List<_Page> _pages = [
    for (final page in _Page.values)
      if (page != _Page.liveUpdate ||
          (!kIsWeb && defaultTargetPlatform == TargetPlatform.android))
        page,
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshPermissions();
  }

  Future<void> _refreshPermissions() async {
    final location = _isPhone || kIsWeb
        ? await LocationService.instance.locationAccess()
        : null;
    if (!mounted) return;
    setState(() {
      _location = location;
      if (kIsWeb) {
        _notificationsAllowed =
            NotificationService.instance.browserNotificationsAllowed;
      }
    });
    if (kIsWeb && _locationAllowed) _startSiteSync();
  }

  Future<void> _load() async {
    final settings = await DatabaseService.db.getUserSettings();
    final location = _isPhone || kIsWeb
        ? await LocationService.instance.locationAccess()
        : null;
    if (!mounted) return;
    setState(() {
      _location = location;
      _notificationsAllowed =
          NotificationService.instance.browserNotificationsAllowed;
      _applyUnits(settings.unitSystem);
      _notifyNewSites = settings.notifyNewSites;
      _notifyFirstEligible = settings.notifyFirstEligible;
      _polling = settings.pollingInterval;
      _liveUpdate = settings.nearestSiteLiveUpdate;
      _loaded = true;
    });
    if (kIsWeb && _locationAllowed) _startSiteSync();
  }

  Future<void> _startSiteSync() async {
    try {
      await SyncService.instance.syncSites();
    } catch (e) {
      debugPrint('Setup site sync failed: $e');
    }
  }

  /// While in use, on the Map page. Background access waits for Alerts,
  /// where it is explained; Android 11+ only grants it as a second ask.
  Future<void> _askForegroundLocation() async {
    final location = await LocationService.instance.requestForegroundAccess();
    if (mounted) setState(() => _location = location);
    if (kIsWeb) _startSiteSync();
  }

  Future<void> _askBackgroundLocation() async {
    final location = await LocationService.instance.requestBackgroundAccess();
    if (mounted) setState(() => _location = location);
  }

  /// Location if allowed, then the phone's region.
  Future<void> _guessUnits() async {
    UnitSystem? guess;
    if (_locationAllowed) {
      final position = await LocationService.instance.getCurrentPosition();
      if (position != null) {
        guess = unitsForTimezone(
          TimezoneService.instance.getTimezoneForLocation(
            position.latitude,
            position.longitude,
          ),
        );
      }
    }
    guess ??= unitsForCountry(PlatformDispatcher.instance.locale.countryCode);
    if (guess != null && mounted) _setUnits(guess);
  }

  void _setUnits(UnitSystem units) => setState(() => _applyUnits(units));

  /// New units reset both radiuses to that unit's round defaults.
  void _applyUnits(UnitSystem units) {
    _units = units;
    _notificationRadiusKm = kmFromDisplay(
      alertRadiusRange(units).initial,
      units,
    );
    _checkinRadiusKm = kmFromDisplay(checkinRadiusRange(units).initial, units);
  }

  Future<void> _askNotifications() async {
    final allowed = await NotificationService.instance.requestPermissions();
    if (mounted) setState(() => _notificationsAllowed = allowed);
  }

  /// Like Settings: the Live Update needs notifications and location.
  Future<void> _setLiveUpdate(bool value) async {
    if (value) {
      final notifications = await NotificationService.instance
          .requestPermissions();
      final location = await LocationService.instance.checkPermission();
      if (!mounted) return;
      setState(() => _notificationsAllowed = notifications);
      if (!notifications || !location) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Allow notifications and location to show the nearest site',
            ),
          ),
        );
        return;
      }
    }
    setState(() => _liveUpdate = value);
  }

  Future<void> _next() async {
    setState(() => _saving = true);
    if (_pages[_step] == _Page.map && !_unitsGuessed) {
      _unitsGuessed = true;
      await _guessUnits();
    }
    if (_step < _pages.length - 1) {
      if (mounted) {
        setState(() {
          _step++;
          _saving = false;
        });
      }
      return;
    }
    await DatabaseService.db.updateUserSettings(
      UserSettingsTableCompanion(
        unitSystem: Value(_units),
        notificationRadiusKm: Value(_notificationRadiusKm),
        checkinRadiusKm: Value(_checkinRadiusKm),
        notifyNewSites: Value(_notifyNewSites),
        notifyFirstEligible: Value(_notifyFirstEligible),
        pollingInterval: Value(_polling),
        nearestSiteLiveUpdate: Value(_liveUpdate),
        setupCompletedAt: Value(DateTime.now()),
      ),
    );
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final last = _step == _pages.length - 1;
    // System Back steps back like the Back button, then closes the app.
    return PopScope(
      canPop: _step == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _step--);
      },
      child: Scaffold(
        body: SafeArea(
          child: !_loaded
              ? const Center(child: CircularProgressIndicator())
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    LinearProgressIndicator(value: (_step + 1) / _pages.length),
                    ValueListenableBuilder<bool>(
                      valueListenable: SyncService.instance.userImporting,
                      builder: (context, importing, child) => importing
                          ? const Padding(
                              padding: EdgeInsets.all(8),
                              child: Text('Importing visits in the background'),
                            )
                          : const SizedBox.shrink(),
                    ),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.all(24),
                        children: switch (_pages[_step]) {
                          _Page.map => _mapPage(theme),
                          _Page.units => _unitsPage(theme),
                          _Page.checkin => _checkinPage(theme),
                          _Page.visits => _visitsPage(theme),
                          _Page.alerts => _alertsPage(theme),
                          _Page.liveUpdate => _liveUpdatePage(theme),
                          _Page.settings => _settingsPage(theme),
                        },
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Row(
                        children: [
                          if (_step > 0)
                            TextButton(
                              onPressed: () => setState(() => _step--),
                              child: const Text('Back'),
                            ),
                          const Spacer(),
                          FilledButton(
                            onPressed: _saving ? null : _next,
                            child: Text(last ? 'Done' : 'Next'),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  /// A page title with the icon of the tab it describes.
  List<Widget> _header(
    ThemeData theme,
    IconData icon,
    String title,
    String body,
  ) => [
    Row(
      children: [
        CircleAvatar(
          radius: 24,
          backgroundColor: theme.colorScheme.secondaryContainer,
          foregroundColor: theme.colorScheme.onSecondaryContainer,
          child: Icon(icon),
        ),
        const SizedBox(width: 16),
        Expanded(child: Text(title, style: theme.textTheme.headlineSmall)),
      ],
    ),
    const SizedBox(height: 16),
    Text(body, style: theme.textTheme.bodyLarge),
    const SizedBox(height: 24),
  ];

  /// Why a permission is needed, its state and the button that asks for it.
  List<Widget> _permission(
    ThemeData theme, {
    required IconData icon,
    required String why,
    required String status,
    (String, Future<void> Function())? action,
  }) => [
    Text(why, style: theme.textTheme.bodyMedium),
    ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(status),
    ),
    if (action != null)
      FilledButton.tonal(
        onPressed: () async {
          await action.$2();
        },
        child: Text(action.$1),
      ),
    const SizedBox(height: 24),
  ];

  List<Widget> _mapPage(ThemeData theme) {
    final status = switch (_location) {
      LocationPermission.always => 'Allowed all the time',
      LocationPermission.whileInUse => 'Allowed while the app is open',
      LocationPermission.deniedForever when kIsWeb =>
        'Blocked. Change it in your browser settings',
      LocationPermission.deniedForever => 'Blocked. Change it in Settings',
      LocationPermission.unableToDetermine => 'Location not available yet',
      _ => 'Not allowed yet',
    };
    final action = switch (_location) {
      LocationPermission.denied || LocationPermission.unableToDetermine => (
        'Allow location',
        _askForegroundLocation,
      ),
      LocationPermission.deniedForever when !kIsWeb => (
        'Open settings',
        Geolocator.openAppSettings,
      ),
      _ => null,
    };
    return [
      ..._header(
        theme,
        Icons.map,
        'Map',
        'Every Supercharger is a pin. Filter by charger type and status, '
            'search by name, and tap a pin for stalls, directions and Check In. '
            'Special pins mark sites where a First is still up for grabs.',
      ),
      if (_location != null)
        ..._permission(
          theme,
          icon: Icons.my_location,
          why: kIsWeb
              ? 'Location centers the map on you and finds the sites near you, '
                    'only while this page is open.'
              : 'Location centers the map on you and finds the site you are at '
                    'when you check in.',
          status: status,
          action: action,
        ),
    ];
  }

  List<Widget> _unitsPage(ThemeData theme) => [
    ..._header(
      theme,
      Icons.straighten,
      'Units',
      'Distances and radiuses use these units.',
    ),
    RadioGroup<UnitSystem>(
      groupValue: _units,
      onChanged: (units) {
        if (units != null) _setUnits(units);
      },
      child: const Column(
        children: [
          RadioListTile(
            value: UnitSystem.imperial,
            title: Text('Imperial (miles)'),
          ),
          RadioListTile(
            value: UnitSystem.metric,
            title: Text('Metric (kilometers)'),
          ),
        ],
      ),
    ),
  ];

  List<Widget> _checkinPage(ThemeData theme) => [
    ..._header(
      theme,
      Icons.bolt,
      'Check-in',
      'Charging somewhere? Tap Check-in. It lists the sites near you, '
          'nearest first, so logging a visit takes one tap. Sites where you '
          'could still claim a First are marked.',
    ),
    _radius(
      theme,
      title: 'Check-in search radius',
      detail: 'Sites this close show in the check-in list.',
      km: _checkinRadiusKm,
      range: checkinRadiusRange(_units),
      onChanged: (km) => setState(() => _checkinRadiusKm = km),
    ),
  ];

  List<Widget> _visitsPage(ThemeData theme) => [
    ..._header(
      theme,
      Icons.place,
      'Visits',
      'Every check-in lands here, newest first, along with the visits you '
          'import from supercharging.life. A check-in that has not been sent '
          'yet shows as Pending. Delete one you made by mistake.',
    ),
  ];

  List<Widget> _alertsPage(ThemeData theme) => [
    ..._header(
      theme,
      Icons.notifications,
      'Alerts',
      kIsWeb
          ? 'Hear about new Superchargers and Firsts near you. In a browser, '
                'alerts show only while this page is open.'
          : _isPhone
          ? 'Hear about new Superchargers and Firsts near you. The app checks '
                'in the background.'
          : 'Hear about new Superchargers and Firsts near you while the app is '
                'open.',
    ),
    if (_isPhone || kIsWeb)
      ..._permission(
        theme,
        icon: Icons.notifications_active,
        why: 'Notifications let the app tell you about them.',
        status: switch (_notificationsAllowed) {
          true => 'Notifications allowed',
          false when kIsWeb =>
            'Notifications are off. On iPhone, add this page to the Home Screen first',
          false => 'Notifications are off. Change it in Settings',
          null => 'Not allowed yet',
        },
        action: _notificationsAllowed == null
            ? ('Allow notifications', _askNotifications)
            : null,
      ),
    if (_isPhone && _locationAllowed)
      ..._permission(
        theme,
        icon: Icons.location_on,
        why: Platform.isAndroid
            ? 'Alerts follow you when location is allowed all the time. '
                  'Choose "Allow all the time" on the next screen.'
            : 'Alerts follow you when location is allowed all the time.',
        status: _location == LocationPermission.always
            ? 'Allowed all the time'
            : 'Only while the app is open',
        action: _location == LocationPermission.always
            ? null
            : ('Allow all the time', _askBackgroundLocation),
      ),
    _radius(
      theme,
      title: 'Alert radius',
      detail: 'Alerts cover sites this close to you.',
      km: _notificationRadiusKm,
      range: alertRadiusRange(_units),
      onChanged: (km) => setState(() => _notificationRadiusKm = km),
    ),
    SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('New Superchargers'),
      subtitle: const Text('A site opening inside the alert radius'),
      value: _notifyNewSites,
      onChanged: (value) => setState(() => _notifyNewSites = value),
    ),
    SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('First Countdown Started'),
      subtitle: const Text(
        'Someone claimed a nearby First. Check in there before local midnight to share it',
      ),
      value: _notifyFirstEligible,
      onChanged: (value) => setState(() => _notifyFirstEligible = value),
    ),
    ListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Check every'),
      trailing: DropdownButton<PollingInterval>(
        value: _polling,
        onChanged: (value) {
          if (value != null) setState(() => _polling = value);
        },
        items: [
          for (final interval in PollingInterval.values)
            DropdownMenuItem(
              value: interval,
              child: Text(pollingIntervalLabel(interval)),
            ),
        ],
      ),
    ),
  ];

  List<Widget> _liveUpdatePage(ThemeData theme) => [
    ..._header(
      theme,
      Icons.near_me,
      'Nearest site',
      'While you drive, a Live Update shows how far away the nearest site '
          'you have not visited is, and which way. Tap it to open the site; '
          'when you arrive, it offers Check In. It runs until you swipe the '
          'app away in Recents.',
    ),
    ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: Image.asset(
        'assets/tour/android_live_update.png',
        semanticLabel:
            'A Live Update notification with the distance to the nearest site',
      ),
    ),
    const SizedBox(height: 16),
    SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Nearest Unvisited Site'),
      subtitle: const Text('Needs notifications and location'),
      value: _liveUpdate,
      onChanged: _setLiveUpdate,
    ),
  ];

  List<Widget> _settingsPage(ThemeData theme) {
    final appearance = AppearanceScope.of(context);
    return [
      ..._header(
        theme,
        Icons.settings,
        'Settings and theme',
        'Change any of this later in Settings, along with your vehicles and '
            'the layout. Pick how the app looks:',
      ),
      RadioGroup<AppAppearance>(
        groupValue: appearance.appearance,
        onChanged: (value) {
          if (value != null) appearance.update(value);
        },
        child: Column(
          children: [
            for (final option in AppAppearance.values)
              RadioListTile<AppAppearance>(
                value: option,
                title: Text(appearanceLabel(option)),
                subtitle: switch (appearanceDetail(option)) {
                  final detail? => Text(detail),
                  null => null,
                },
              ),
          ],
        ),
      ),
    ];
  }

  Widget _radius(
    ThemeData theme, {
    required String title,
    required String detail,
    required double km,
    required RadiusRange range,
    required ValueChanged<double> onChanged,
  }) {
    final shown = displayFromKm(km, _units).clamp(range.min, range.max);
    final unit = _imperial ? 'mi' : 'km';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$title: ${shown.toStringAsFixed(0)} $unit',
          style: theme.textTheme.titleMedium,
        ),
        Text(detail, style: theme.textTheme.bodyMedium),
        Slider(
          value: shown,
          min: range.min,
          max: range.max,
          onChanged: (value) => onChanged(kmFromDisplay(value, _units)),
        ),
      ],
    );
  }
}
