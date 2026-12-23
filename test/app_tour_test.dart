import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supercharger_bingo/database/database.dart';
import 'package:supercharger_bingo/screens/app_shell.dart';
import 'package:supercharger_bingo/screens/app_tour.dart';
import 'package:supercharger_bingo/services/database_service.dart';
import 'package:supercharger_bingo/services/first_run.dart';
import 'package:supercharger_bingo/services/timezone_service.dart';
import 'package:supercharger_bingo/theme/app_theme.dart';

import 'support/test_sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;

  setUpAll(() async {
    registerTestSqlite3();
    await TimezoneService.instance.initialize();
    db = AppDatabase(NativeDatabase.memory());
    await DatabaseService.initialize(database: db);
  });
  tearDownAll(() => db.close());

  setUp(() async {
    await db.clearAll();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (call) async => switch (call.method) {
        'checkPermission' => 0, // denied: not asked yet
        'isLocationServiceEnabled' => true,
        _ => null,
      },
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator_updates'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('dexterous.com/flutter/local_notifications'),
      (call) async => call.method == 'areNotificationsEnabled' ? false : null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => '/tmp/supercharger_bingo_tour_test',
    );
  });

  test('units follow the timezone, then the region', () {
    expect(
      unitsForTimezone('America/Indiana/Indianapolis'),
      UnitSystem.imperial,
    );
    expect(unitsForTimezone('America/Toronto'), UnitSystem.metric);
    expect(unitsForTimezone('Europe/London'), UnitSystem.imperial);
    expect(unitsForCountry('us'), UnitSystem.imperial);
    expect(unitsForCountry('DE'), UnitSystem.metric);
    expect(unitsForCountry(null), isNull);
  });

  test('a first fix sets the units and radiuses where they differ', () async {
    await db.updateUserSettings(
      const UserSettingsTableCompanion(unitSystem: Value(UnitSystem.imperial)),
    );
    await unitsFromLocation(52.52, 13.40); // Berlin
    final settings = await db.getUserSettings();
    expect(settings.unitSystem, UnitSystem.metric);
    expect(
      settings.checkinRadiusKm,
      checkinRadiusRange(UnitSystem.metric).initial,
    );
  });

  test('the Live Update step is only on phones', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    bool shown(TargetPlatform platform) {
      debugDefaultTargetPlatformOverride = platform;
      return AppTour(
        prepare: (_) async {},
        locate: () async {},
        allowBackgroundLocation: () async {},
        turnOnLiveUpdate: () async {},
      ).steps.contains(TourStep.liveUpdate);
    }

    expect(shown(TargetPlatform.android), isTrue);
    expect(shown(TargetPlatform.iOS), isTrue);
    expect(shown(TargetPlatform.macOS), isFalse);
  });

  Future<void> pumpShell(WidgetTester tester) async {
    // A Pixel 9 screen: the tooltips sit above or below their targets.
    tester.view.physicalSize = const Size(1080, 2424);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    final appearance = AppearanceController(AppAppearance.system);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      AppearanceScope(
        controller: appearance,
        child: const MaterialApp(home: AppShell(startTour: true)),
      ),
    );
    // A GPS update stops the Linux IP-location polling timer.
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter.baseflow.com/geolocator_updates',
      const StandardMethodCodec().encodeSuccessEnvelope({
        'latitude': 40.0,
        'longitude': -100.0,
        'timestamp': 0,
        'accuracy': 10.0,
        'altitude': 0.0,
        'heading': 0.0,
        'speed': 0.0,
        'speed_accuracy': 0.0,
      }),
      (_) {},
    );
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  testWidgets('the tour visits every tab, then returns to the map', (
    tester,
  ) async {
    await pumpShell(tester);
    await settle(tester);
    NavigationBar bar() => tester.widget(find.byType(NavigationBar));

    // Tests run as Android, which has the Live Update step.
    const titles = [
      'Map',
      'Your location',
      'Filters',
      'Pin colors',
      'Check-in',
      'Sites near you',
      'Visits',
      'Settings',
      'Theme and units',
      'Alerts',
      'Nearest unvisited site',
    ];
    for (final (i, title) in titles.indexed) {
      expect(find.text('${i + 1} of ${titles.length}'), findsOneWidget);
      expect(
        find.descendant(of: find.byType(Material), matching: find.text(title)),
        findsWidgets,
      );
      switch (title) {
        case 'Your location':
          expect(find.text('Allow location'), findsOneWidget);
        case 'Visits':
          expect(bar().selectedIndex, 2);
        case 'Alerts':
          expect(bar().selectedIndex, 3);
          // The test host is Linux, where alerts need no permission.
          expect(find.text('Notifications allowed'), findsOneWidget);
      }
      await tester.tap(find.text(i == titles.length - 1 ? 'Done' : 'Next'));
      await settle(tester);
    }
    expect(find.text('Next'), findsNothing);
    expect(bar().selectedIndex, 1);
  });

  testWidgets('Skip ends the tour on the map', (tester) async {
    await pumpShell(tester);
    await settle(tester);
    expect(find.text('1 of 11'), findsOneWidget);
    await tester.tap(find.text('Skip'));
    await settle(tester);
    expect(find.text('Next'), findsNothing);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
  });
}
