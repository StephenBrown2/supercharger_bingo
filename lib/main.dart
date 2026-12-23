import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';

import 'database/database.dart';
import 'screens/app_shell.dart';
import 'screens/splash_screen.dart';
import 'screens/login_screen.dart';
import 'services/first_run.dart';
import 'services/checkin_log.dart';
import 'services/checkin_outbox.dart';
import 'services/database_service.dart';
import 'services/nearest_site_service.dart';
import 'services/notification_service.dart';
import 'services/session.dart';
import 'services/sync_service.dart';
import 'services/timezone_service.dart';
import 'theme/app_theme.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize services
  await DatabaseService.initialize();
  await TimezoneService.instance.initialize();
  await NotificationService.instance.initialize();
  await NearestSiteService.instance.listen();
  SyncService.instance.initialize();

  final settings = await DatabaseService.db.getUserSettings();
  CheckinLog.event('app.start', {
    'web': kIsWeb,
    'signedIn': await Session.instance.isSignedIn(),
    'pending': await CheckinOutbox.instance.pending().then(
      (p) => p.length,
      onError: (_) => -1,
    ),
  });
  runApp(
    SuperchargerBingoApp(
      initialAppearance: settings.appAppearance,
      initialNavigationStyle: settings.navigationStyle,
      initialCheckinButtonLeft: settings.checkinButtonLeft,
    ),
  );
}

class SuperchargerBingoApp extends StatefulWidget {
  const SuperchargerBingoApp({
    super.key,
    required this.initialAppearance,
    this.initialNavigationStyle = NavigationStyle.bar,
    this.initialCheckinButtonLeft = false,
  });

  final AppAppearance initialAppearance;
  final NavigationStyle initialNavigationStyle;
  final bool initialCheckinButtonLeft;

  @override
  State<SuperchargerBingoApp> createState() => _SuperchargerBingoAppState();
}

class _SuperchargerBingoAppState extends State<SuperchargerBingoApp> {
  bool _hasCompletedSetup = false;
  bool _startTour = false;
  // Login runs the auth check again; once a launch is enough.
  Future<void>? _communitySync;
  bool _isLoading = true;
  late final AppearanceController _appearance;

  @override
  void initState() {
    super.initState();
    _appearance = AppearanceController(
      widget.initialAppearance,
      navigationStyle: widget.initialNavigationStyle,
      checkinButtonLeft: widget.initialCheckinButtonLeft,
    );
    _checkAuthStatus();
  }

  @override
  void dispose() {
    _appearance.dispose();
    super.dispose();
  }

  Future<void> _checkAuthStatus() async {
    var settings = await DatabaseService.db.getUserSettings();
    // The first launch after login guesses the units and runs the tour,
    // which asks for each permission where the app uses it.
    final firstRun =
        settings.lastLoginAt != null && settings.setupCompletedAt == null;
    if (firstRun) {
      await completeFirstRun();
      settings = await DatabaseService.db.getUserSettings();
    }
    setState(() {
      // Consider setup complete if user has been through login screen
      _hasCompletedSetup = settings.lastLoginAt != null;
      _startTour = firstRun;
      _isLoading = false;
    });

    // Before the site sync, which can outlast a glance at the app: Android
    // and iOS only start the Live Update while the app is open.
    if (settings.lastLoginAt != null) {
      try {
        await NearestSiteService.instance.sync(settings);
      } catch (e) {
        debugPrint('Failed to start the Live Update: $e');
      }
    }

    // Sync sites on startup (supercharge.info has CORS enabled, works on web).
    // Before login, the login screen syncs them itself.
    if (settings.lastLoginAt != null) {
      try {
        await SyncService.instance.syncSites();
      } catch (e) {
        debugPrint('Failed to sync sites: $e');
      }
    }

    // Sync community check-in data (drives the First pin colours). Best-effort
    // and unawaited so the map renders without waiting on the fragile endpoint.
    final communitySync = _communitySync ??= SyncService.instance
        .syncCommunityData();

    // Site and First alerts come from supercharge.info, so a device-only
    // sign-in still schedules them. The check-in post itself still waits
    // for a session.
    if (settings.lastLoginAt != null) {
      // Android 13+ and iOS drop alerts until the user allows them. The
      // browser asks only from a tap, and the tour asks on its alerts step.
      if (!kIsWeb && !firstRun) {
        await NotificationService.instance.requestPermissions();
      }
      // Settings may have changed while the sites synced.
      settings = await DatabaseService.db.getUserSettings();
      await NotificationService.instance.scheduleBackgroundSync(settings);
      // Android needs location, which the map may have been granted by now.
      try {
        await NearestSiteService.instance.sync(
          await DatabaseService.db.getUserSettings(),
        );
      } catch (e) {
        debugPrint('Failed to start the Live Update: $e');
      }
      // The First check reads the history this sync writes.
      await communitySync;
      await NotificationService.instance.checkFirstWindowsOnStartup();
    }
  }

  // Re-run to open the app, with the tour on a first login, and set up
  // background tasks.
  void _onLoginSuccess() => _checkAuthStatus();

  @override
  Widget build(BuildContext context) {
    return AppThemeBuilder(
      controller: _appearance,
      builder: (light, dark, mode) => MaterialApp(
        title: 'Supercharger Bingo',
        debugShowCheckedModeBanner: false,
        theme: light,
        darkTheme: dark,
        themeMode: mode,
        // flutter_map and its plugins still use the SDK's Material library.
        // Remove once they move to material_ui.
        builder: (context, child) =>
            // ignore: deprecated_member_use
            MaterialUiCompatibilityBridge(child: child!),
        home: AnimatedSwitcher(
          duration: const Duration(milliseconds: 400),
          switchInCurve: Curves.easeOut,
          switchOutCurve: Curves.easeIn,
          transitionBuilder: (child, anim) =>
              FadeTransition(opacity: anim, child: child),
          child: _isLoading
              ? SplashScreen(
                  key: const ValueKey('splash'),
                  onReady: () => setState(() => _isLoading = false),
                )
              : !_hasCompletedSetup
              ? LoginScreen(
                  key: const ValueKey('login'),
                  onLoginSuccess: _onLoginSuccess,
                )
              : AppShell(
                  key: const ValueKey('appShell'),
                  startTour: _startTour,
                ),
        ),
      ),
    );
  }
}
