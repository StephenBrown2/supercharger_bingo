import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:workmanager/workmanager.dart';

import '../database/database.dart';
import '../models/supercharge_info.dart';
import '../screens/map_site_type.dart';
import 'alert_rules.dart';
import 'api_service.dart';
import 'background/background_stub.dart'
    if (dart.library.io) 'background/background_native.dart'
    if (dart.library.html) 'background/background_web.dart'
    as background;
import 'database_service.dart';
import 'first_state.dart';
import 'location_service.dart';
import 'nearest_site_service.dart' show NearestSiteService, navigateActionId;
import 'site_navigation.dart';
import 'supercharge_region.dart';
import 'checkin_outbox.dart';
import 'sync_service.dart';
import 'timezone_service.dart';

/// A site to show on the map, and whether to start a check-in there.
typedef SiteRequest = ({int siteId, bool checkIn});

/// Background work task names
const String backgroundSyncTask = 'com.superchargerbingo.backgroundSync';

/// Notification channel IDs
const String newSuperchargersChannelId = 'new_superchargers';
const String firstEligibleChannelId = 'first_eligible';

/// Notification service for handling local notifications and background work
class NotificationService {
  static NotificationService? _instance;
  static NotificationService get instance =>
      _instance ??= NotificationService._();

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// Site from a tapped notification, waiting for the map to show it, and
  /// whether to start a check-in there. AppShell takes it and sets it back
  /// to null.
  final ValueNotifier<SiteRequest?> openSiteRequest = ValueNotifier(null);

  NotificationService._();

  /// Initialize notification channels and workmanager
  Future<void> initialize() async {
    if (_initialized) return;

    background.setAfterSync(
      () => NotificationService.instance.deliverBackgroundAlerts(),
    );

    // Initialize local notifications
    const androidSettings = AndroidInitializationSettings('ic_stat_bolt');
    final iosSettings = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
      // iOS takes an alert's buttons from a category registered up front.
      notificationCategories: [
        DarwinNotificationCategory(
          firstEligibleChannelId,
          actions: [
            DarwinNotificationAction.plain(
              navigateActionId,
              'Navigate',
              options: {DarwinNotificationActionOption.foreground},
            ),
          ],
        ),
      ],
    );
    const linuxSettings = LinuxInitializationSettings(
      defaultActionName: 'Open notification',
    );

    final initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
      macOS: iosSettings,
      linux: linuxSettings,
      web: const WebInitializationSettings(),
    );

    await _notifications.initialize(
      settings: initSettings,
      onDidReceiveNotificationResponse: _onNotificationTapped,
    );
    // A tap that launched the app arrives here, not in the callback.
    // The Linux plugin throws UnimplementedError for launch details.
    final launch = defaultTargetPlatform == TargetPlatform.linux
        ? null
        : await _notifications.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp ?? false) {
      final response = launch!.notificationResponse;
      if (response != null) _onNotificationTapped(response);
    }

    // The browser shows alerts only while this page is open; the rest is
    // native setup.
    if (kIsWeb) {
      _initialized = true;
      return;
    }

    // Create notification channels (Android only)
    if (Platform.isAndroid) {
      await _createNotificationChannels();
    }

    // Initialize workmanager (only supported on Android and iOS)
    if (Platform.isAndroid || Platform.isIOS) {
      await Workmanager().initialize(backgroundSyncCallback);
    }

    _initialized = true;
  }

  /// Create Android notification channels
  Future<void> _createNotificationChannels() async {
    final androidPlugin = _notifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();

    if (androidPlugin != null) {
      // New Superchargers channel
      await androidPlugin.createNotificationChannel(
        const AndroidNotificationChannel(
          newSuperchargersChannelId,
          'New Superchargers',
          description: 'Notifications for new Superchargers opening nearby',
          importance: Importance.high,
          enableVibration: true,
          playSound: true,
        ),
      );

      // First countdown channel. The id stays first_eligible so existing
      // installs keep the user's channel settings.
      await androidPlugin.createNotificationChannel(
        const AndroidNotificationChannel(
          firstEligibleChannelId,
          'First Countdown',
          description:
              'Someone claimed the First at a nearby site, so the share window is open until local midnight there',
          importance: Importance.high,
          enableVibration: true,
          playSound: true,
        ),
      );
    }
  }

  /// Handle notification tap
  /// Alerts carry `site:<id>` as their payload. iOS arrival alerts carry
  /// `checkin:<id>` and start a check-in there.
  void _onNotificationTapped(NotificationResponse response) {
    final payload = response.payload ?? '';
    final checkIn = payload.startsWith('checkin:');
    if (!checkIn && !payload.startsWith('site:')) return;
    final siteId = int.tryParse(payload.substring(payload.indexOf(':') + 1));
    if (siteId == null) return;
    openSite(
      siteId,
      checkIn: checkIn,
      navigate: response.actionId == navigateActionId,
    );
  }

  /// Shows a tapped site on the map, or starts a check-in there, or hands it
  /// to a navigation app instead. The iOS Live Activity uses it too.
  Future<void> openSite(
    int siteId, {
    bool checkIn = false,
    bool navigate = false,
  }) async {
    if (!navigate) {
      openSiteRequest.value = (siteId: siteId, checkIn: checkIn);
      return;
    }
    final site = await DatabaseService.db.getSiteBySiteId(siteId);
    if (site == null) return;
    // A tap that launched the app gets here before its screen is up, and the
    // iOS picker needs one to open on.
    await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
    await navigateToSite(site);
  }

  WebFlutterLocalNotificationsPlugin? get _web => _notifications
      .resolvePlatformSpecificImplementation<
        WebFlutterLocalNotificationsPlugin
      >();

  /// Whether alerts can show now. Only the browser can say no here: showing
  /// without permission throws there, and the dedupe claim would eat the
  /// alert.
  bool get _canShow =>
      !kIsWeb ||
      (WebFlutterLocalNotificationsPlugin.isSupported &&
          _web?.permissionStatus == WebNotificationPermission.granted);

  /// Current browser grant, or null when it has not been requested.
  bool? get browserNotificationsAllowed {
    if (!kIsWeb) return null;
    if (!WebFlutterLocalNotificationsPlugin.isSupported) return false;
    return switch (_web?.permissionStatus) {
      WebNotificationPermission.granted => true,
      WebNotificationPermission.denied => false,
      _ => null,
    };
  }

  /// Whether alerts may show now, without asking. Null when the browser has
  /// not been asked yet.
  Future<bool?> notificationsAllowed() async {
    if (kIsWeb) return browserNotificationsAllowed;
    if (Platform.isAndroid) {
      return await _notifications
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.areNotificationsEnabled() ??
          false;
    }
    if (Platform.isIOS) {
      final options = await _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >()
          ?.checkPermissions();
      return options?.isEnabled ?? false;
    }
    if (Platform.isMacOS) {
      final options = await _notifications
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >()
          ?.checkPermissions();
      return options?.isEnabled ?? false;
    }
    return true;
  }

  /// Request notification permissions (iOS)
  Future<bool> requestPermissions() async {
    // The browser shows its prompt only from a tap. A browser without the
    // Notification API (Safari on iOS outside a Home Screen app) has none.
    if (kIsWeb) {
      if (!WebFlutterLocalNotificationsPlugin.isSupported) return false;
      return await _web?.requestNotificationsPermission() ?? false;
    }

    if (Platform.isIOS) {
      final iosPlugin = _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      return await iosPlugin?.requestPermissions(
            alert: true,
            badge: true,
            sound: true,
          ) ??
          false;
    }

    if (Platform.isAndroid) {
      final androidPlugin = _notifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      final allowed =
          await androidPlugin?.requestNotificationsPermission() ?? false;
      // A running Live Update could not post until now.
      if (allowed) NearestSiteService.dataChanged();
      return allowed;
    }

    if (Platform.isMacOS) {
      return await _notifications
              .resolvePlatformSpecificImplementation<
                MacOSFlutterLocalNotificationsPlugin
              >()
              ?.requestPermissions(alert: true, badge: true, sound: true) ??
          false;
    }

    return true;
  }

  /// Schedule background sync based on user settings
  Future<void> scheduleBackgroundSync(UserSettingsTableData settings) async {
    // Web and Desktop: Use platform-specific background service
    if (kIsWeb || Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
      await background.startBackgroundSync(settings.pollingInterval);
      return;
    }

    // Mobile (Android, iOS): Use workmanager
    if (Platform.isAndroid || Platform.isIOS) {
      // Get interval in minutes from enum
      final intervalMinutes = _pollingIntervalToMinutes(
        settings.pollingInterval,
      );

      // Called on every launch. Replacing the job, or a new one with no
      // delay, runs it at once in a second engine, repeating the sync the
      // app is already doing. Update keeps the schedule and changes only
      // the interval.
      await Workmanager().registerPeriodicTask(
        backgroundSyncTask,
        backgroundSyncTask,
        frequency: Duration(minutes: intervalMinutes),
        initialDelay: Duration(minutes: intervalMinutes),
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      );
    }
  }

  /// Convert PollingInterval enum to minutes
  int _pollingIntervalToMinutes(PollingInterval interval) {
    switch (interval) {
      case PollingInterval.minutes15:
        return 15;
      case PollingInterval.hour1:
        return 60;
      case PollingInterval.hours4:
        return 240;
      case PollingInterval.hours6:
        return 360;
      case PollingInterval.hours12:
        return 720;
      case PollingInterval.hours24:
        return 1440;
    }
  }

  /// Cancel background sync
  Future<void> cancelBackgroundSync() async {
    // Web and Desktop: Use platform-specific stop
    if (kIsWeb || Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
      background.stopBackgroundSync();
      return;
    }

    // Mobile: cancel workmanager
    if (Platform.isAndroid || Platform.isIOS) {
      await Workmanager().cancelByUniqueName(backgroundSyncTask);
    }
  }

  /// New-site and First alerts for the saved location. Does not post check-ins
  /// and does not require a supercharging.life session.
  Future<void> deliverBackgroundAlerts() async {
    if (!_canShow) return;
    final settings = await DatabaseService.db.getUserSettings();
    final lat = settings.lastLatitude;
    final lng = settings.lastLongitude;
    if (lat == null || lng == null) return;

    try {
      final window = await SyncService.instance.changesNewerThan(
        userLat: lat,
        userLng: lng,
        cursor: settings.lastNotifiedChangeId,
      );
      final plan = planOpeningAlerts(
        changes: window.changes,
        lastNotifiedChangeId: settings.lastNotifiedChangeId,
        notifyNewSites: settings.notifyNewSites,
      );
      // The first poll returns no rows on purpose. Its cursor is the newest
      // change id from the fetch, not from the empty plan.
      var nextCursor = window.nextCursor;
      if (kDebugMode && settings.lastNotifiedChangeId == null) {
        nextCursor =
            await _debugReplayCursor(lat, lng, settings.notificationRadiusKm) ??
            nextCursor;
      }
      if (nextCursor != null && nextCursor != settings.lastNotifiedChangeId) {
        await DatabaseService.db.updateUserSettings(
          UserSettingsTableCompanion(lastNotifiedChangeId: Value(nextCursor)),
        );
      }
      for (final change in plan.toAlert) {
        await _notifyOpening(
          change,
          lat,
          lng,
          settings.notificationRadiusKm,
          settings.unitSystem,
        );
      }
    } catch (_) {
      // Leave the cursor where it is so the next poll can try again.
    }

    if (!settings.notifyFirstEligible) return;
    await _notifyFirstWindow(
      lat,
      lng,
      settings.notificationRadiusKm,
      settings.unitSystem,
    );
  }

  /// Debug builds only, for testing on a device: start the cursor just
  /// below the newest opening inside the radius, so the next poll treats it
  /// as new and sends a real notification. Null when none is in the latest
  /// page of changes.
  Future<int?> _debugReplayCursor(
    double lat,
    double lng,
    double radiusKm,
  ) async {
    final page = await ApiService.instance.fetchChangesPage(
      regionId: SuperchargeRegion.forCoordinates(lat, lng),
      start: 0,
    );
    for (final change in page.results) {
      if (!isOpeningChange(change)) continue;
      final distance = distanceKm(
        lat,
        lng,
        change.site.gps.latitude,
        change.site.gps.longitude,
      );
      if (distance <= radiusKm) return change.id - 1;
    }
    return null;
  }

  Future<void> _notifyOpening(
    AllChanges change,
    double lat,
    double lng,
    double radiusKm,
    UnitSystem units,
  ) async {
    final distance = distanceKm(
      lat,
      lng,
      change.site.gps.latitude,
      change.site.gps.longitude,
    );
    if (distance > radiusKm) return;
    final claimed = await DatabaseService.db.claimNotification(
      siteId: change.siteId,
      channel: newSuperchargersChannelId,
      dedupeKey: '${change.id}',
    );
    if (!claimed) return;
    var site = await DatabaseService.db.getSiteBySiteId(change.siteId);
    if (site == null) {
      await DatabaseService.db.upsertSites([
        ApiService.companionFor(change.site),
      ]);
      site = await DatabaseService.db.getSiteBySiteId(change.siteId);
    }
    if (site == null) return;
    await showNewSuperchargerNotification(site, distance, units);
  }

  /// On app start: alert for new First windows, quietly repost open ones
  /// (Android clears notifications on an app update or a reboot, and the
  /// daily dedupe would keep them gone), and remove ones no longer open.
  Future<void> checkFirstWindowsOnStartup() async {
    if (!_canShow) return;
    final settings = await DatabaseService.db.getUserSettings();
    final lat = settings.lastLatitude;
    final lng = settings.lastLongitude;
    if (lat == null || lng == null || !settings.notifyFirstEligible) return;
    await _notifyFirstWindow(
      lat,
      lng,
      settings.notificationRadiusKm,
      settings.unitSystem,
      repost: true,
    );
  }

  Future<void> _cancelClosedFirstWindows(Set<int> open) async {
    bool isFirstId(int id, String? payload) {
      if (payload == null || !payload.startsWith('site:')) return false;
      final siteId = int.tryParse(payload.substring(5));
      return siteId != null && id == siteId + 100000;
    }

    // Include scheduled follow-ups so an invalidated First cannot alert later.
    List<PendingNotificationRequest> pending = const [];
    List<ActiveNotification> active = const [];
    try {
      pending = await _notifications.pendingNotificationRequests();
    } on UnimplementedError {
      // Linux does not support listing scheduled notifications.
    }
    try {
      active = await _notifications.getActiveNotifications();
    } on UnimplementedError {
      // Linux does not support listing active notifications.
    }
    for (final n in pending) {
      if (isFirstId(n.id, n.payload) && !open.contains(n.id)) {
        await _notifications.cancel(id: n.id);
      }
    }
    for (final n in active) {
      final id = n.id;
      if (id != null &&
          (n.channelId == firstEligibleChannelId || isFirstId(id, n.payload)) &&
          !open.contains(id)) {
        await _notifications.cancel(id: id);
      }
    }
  }

  /// Alerts for open First windows and returns their notification ids.
  /// With [repost], a window already alerted today is posted again without
  /// sound, which restores it or refreshes its text.
  Future<Set<int>> _notifyFirstWindow(
    double lat,
    double lng,
    double radiusKm,
    UnitSystem units, {
    bool repost = false,
  }) async {
    final open = <int>{};
    final openSites = await DatabaseService.db.getSites(
      status: SiteStatus.open,
    );
    final nearby = <Site>[];
    final distances = <int, double>{};
    for (final site in openSites) {
      if (site.visited) continue;
      final distance = distanceKm(lat, lng, site.latitude, site.longitude);
      if (distance > radiusKm) continue;
      nearby.add(site);
      distances[site.siteId] = distance;
    }
    final states = await firstStates(nearby, DateTime.now());
    for (final site in nearby) {
      if (states[site.siteId] != FirstState.today) continue;
      final localNow = TimezoneService.instance.getLocalTimeAtSite(site);
      open.add(_firstNotificationId(site));
      final day =
          '${localNow.year.toString().padLeft(4, '0')}-'
          '${localNow.month.toString().padLeft(2, '0')}-'
          '${localNow.day.toString().padLeft(2, '0')}';
      final claimed = await DatabaseService.db.claimNotification(
        siteId: site.siteId,
        channel: firstEligibleChannelId,
        dedupeKey: day,
      );
      final distance = distances[site.siteId]!;
      if (claimed) {
        await showFirstEligibleNotification(site, distance, units);
      } else if (repost) {
        await showFirstEligibleNotification(
          site,
          distance,
          units,
          silent: true,
        );
      }
    }
    await _cancelClosedFirstWindows(open);
    return open;
  }

  /// Show notification for new supercharger
  Future<void> showNewSuperchargerNotification(
    Site site,
    double distanceKm,
    UnitSystem units,
  ) async {
    // Such as "V4 · Laguna Niguel, CA · 495.9 mi".
    final body = withSiteType(
      site,
      '${site.name} · ${formatDistance(distanceKm, units)}',
    );
    await _notifications.show(
      id: site.siteId,
      title: 'New Supercharger Nearby!',
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          newSuperchargersChannelId,
          'New Superchargers',
          channelDescription:
              'Notifications for new Superchargers opening nearby',
          importance: Importance.high,
          priority: Priority.high,
          icon: 'ic_stat_bolt',
        ),
        iOS: const DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      ),
      payload: 'site:${site.siteId}',
    );
  }

  /// Settings button: proves the permission and channel work on a device.
  Future<void> showTestNotification() async {
    await _notifications.show(
      id: 0,
      title: 'Supercharger Bingo',
      body: 'Notifications are working',
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          newSuperchargersChannelId,
          'New Superchargers',
          importance: Importance.high,
          priority: Priority.high,
        ),
        iOS: DarwinNotificationDetails(presentAlert: true, presentSound: true),
      ),
    );
  }

  /// Offset from the site id so it never collides with a new-site alert.
  int _firstNotificationId(Site site) => site.siteId + 100000;

  /// Someone claimed the First nearby and the share window is open
  Future<void> showFirstEligibleNotification(
    Site site,
    double distanceKm,
    UnitSystem units, {
    bool silent = false,
  }) async {
    final midnight = TimezoneService.instance.getNextMidnightAtSite(site);
    final left = midnight.difference(DateTime.now());
    if (left <= Duration.zero) return;
    // Site on the first line, since collapsed Android shows only that line.
    // Android has a live countdown in the header, so only iOS needs the
    // time left in the text.
    final names = await firstDayNames(site);
    final shareWith = names.isEmpty ? '' : ' with ${joinNames(names)}';
    final body =
        '${site.name}\n'
        '${formatDistance(distanceKm, units)} away\n'
        '${!kIsWeb && Platform.isAndroid ? 'Check in' : '${formatTimeLeft(left)} left to check in'} '
        'to share the First$shareWith';
    await _notifications.show(
      id: _firstNotificationId(site),
      title: 'First Countdown Started',
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          firstEligibleChannelId,
          'First Countdown',
          channelDescription:
              'Someone claimed the First at a nearby site, so the share window is open until local midnight there',
          importance: Importance.high,
          priority: Priority.high,
          icon: 'ic_stat_bolt',
          silent: silent,
          // The standard style shows only two lines when expanded.
          styleInformation: BigTextStyleInformation(body),
          // A live countdown to the site's midnight, since the body text
          // goes stale. The alert removes itself when the window closes.
          when: midnight.millisecondsSinceEpoch,
          usesChronometer: true,
          chronometerCountDown: true,
          timeoutAfter: left.inMilliseconds,
          actions: [
            if (canNavigateToSite)
              const AndroidNotificationAction(
                navigateActionId,
                'Navigate',
                showsUserInterface: true,
                cancelNotification: false,
              ),
          ],
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: !silent,
          categoryIdentifier: firstEligibleChannelId,
        ),
      ),
      payload: 'site:${site.siteId}',
    );
  }
}

/// Background sync callback - must be top-level function
@pragma('vm:entry-point')
void backgroundSyncCallback() {
  Workmanager().executeTask((taskName, inputData) async {
    if (taskName == backgroundSyncTask) {
      try {
        // Initialize services
        await DatabaseService.initialize();
        await TimezoneService.instance.initialize();

        // Sync sites from supercharge.info. Alerts do not need a session.
        // The check-in flush still skips the post when the cookie is missing.
        // Without background location, reuse the spot saved while the app
        // was open rather than letting syncSites fall back to IP lookup.
        // With neither, syncSites looks one up itself, IP lookup included.
        final fix = await LocationService.instance.backgroundPosition();
        final saved = await DatabaseService.db.getUserSettings();
        await SyncService.instance.syncSites(
          latitude: fix?.latitude ?? saved.lastLatitude,
          longitude: fix?.longitude ?? saved.lastLongitude,
        );
        await SyncService.instance.syncCommunityData();
        await CheckinOutbox.instance.sendDue(
          reason: Platform.isIOS ? 'ios-background' : 'android-background',
        );
        await NotificationService.instance.deliverBackgroundAlerts();

        return true;
      } catch (e) {
        return false;
      }
    }
    return true;
  });
}
