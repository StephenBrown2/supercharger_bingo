import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supercharger_bingo/database/database.dart';
import 'package:supercharger_bingo/screens/setup_screen.dart';
import 'package:supercharger_bingo/services/database_service.dart';
import 'package:supercharger_bingo/theme/app_theme.dart';

import 'support/test_sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;

  setUpAll(() async {
    registerTestSqlite3();
    db = AppDatabase(NativeDatabase.memory());
    await DatabaseService.initialize(database: db);
  });

  setUp(() async {
    await db.clearAll();
  });

  tearDownAll(() => db.close());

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

  testWidgets('setup saves the choices and marks itself done', (tester) async {
    final appearance = AppearanceController(AppAppearance.system);
    addTearDown(appearance.dispose);
    var done = false;
    await tester.pumpWidget(
      AppearanceScope(
        controller: appearance,
        child: MaterialApp(home: SetupScreen(onDone: () => done = true)),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> next() async {
      await tester.tap(find.byType(FilledButton).last);
      await tester.pumpAndSettle();
    }

    await next(); // Map
    await tester.tap(find.text('Metric (kilometers)'));
    await tester.pumpAndSettle();
    await next(); // Units
    expect(find.text('Check-in search radius: 40 km'), findsOneWidget);
    await next(); // Check-in
    expect(find.text('Visits'), findsOneWidget);
    await next(); // Visits
    expect(find.text('Alert radius: 2400 km'), findsOneWidget);
    await tester.tap(find.text('First Countdown Started'));
    await tester.pumpAndSettle();
    await next(); // Alerts
    // Tests run as Android, the one platform with the Live Update page.
    expect(find.text('Nearest site'), findsOneWidget);
    await next(); // Nearest site
    expect(find.text('Settings and theme'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    final settings = await db.getUserSettings();
    expect(done, isTrue);
    expect(settings.setupCompletedAt, isNotNull);
    expect(settings.unitSystem, UnitSystem.metric);
    expect(settings.checkinRadiusKm, 40);
    expect(settings.notificationRadiusKm, 2400);
    expect(settings.notifyFirstEligible, isFalse);
    expect(settings.nearestSiteLiveUpdate, isFalse);
  });

  testWidgets('the Live Update page shows only on Android', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final appearance = AppearanceController(AppAppearance.system);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      AppearanceScope(
        controller: appearance,
        child: MaterialApp(home: SetupScreen(onDone: () {})),
      ),
    );
    await tester.pumpAndSettle();
    // Map, Units, Check-in, Visits, Alerts, then Settings.
    for (var page = 0; page < 5; page++) {
      await tester.tap(find.byType(FilledButton).last);
      await tester.pumpAndSettle();
    }
    expect(find.text('Settings and theme'), findsOneWidget);
    expect(find.text('Done'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });
}
