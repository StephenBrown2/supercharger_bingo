import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supercharger_bingo/database/database.dart';
import 'package:supercharger_bingo/screens/app_shell.dart';
import 'package:supercharger_bingo/screens/setup_screen.dart';
import 'package:supercharger_bingo/services/database_service.dart';
import 'package:supercharger_bingo/services/timezone_service.dart';
import 'package:supercharger_bingo/theme/app_theme.dart';

import 'support/test_sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  var exits = 0;

  setUpAll(() async {
    registerTestSqlite3();
    await TimezoneService.instance.initialize();
    db = AppDatabase(NativeDatabase.memory());
    await DatabaseService.initialize(database: db);
  });
  tearDownAll(() => db.close());

  setUp(() async {
    await db.clearAll();
    exits = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') exits++;
      return null;
    });
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator_updates'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => '/tmp/supercharger_bingo_back_test',
    );
  });

  Future<void> back(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('Back steps through setup, then closes the app', (tester) async {
    final appearance = AppearanceController(AppAppearance.system);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      AppearanceScope(
        controller: appearance,
        child: MaterialApp(home: SetupScreen(onDone: () {})),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton).last);
    await tester.pumpAndSettle();
    expect(find.text('Back'), findsOneWidget);

    await back(tester);
    expect(find.text('Back'), findsNothing);
    expect(exits, 0);
    await back(tester);
    expect(exits, 1);
  });

  testWidgets('Back closes the drawer and pages, returns to Map, then exits', (
    tester,
  ) async {
    final appearance = AppearanceController(AppAppearance.system);
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      AppearanceScope(
        controller: appearance,
        child: const MaterialApp(home: AppShell()),
      ),
    );
    Future<void> settle() async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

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
    await settle();
    NavigationBar bar() => tester.widget(find.byType(NavigationBar));

    // Settings, then a page pushed from it.
    await tester.tap(find.text('Settings'));
    await settle();
    await tester.scrollUntilVisible(find.text('Vehicles'), 300);
    await tester.tap(find.text('Vehicles'));
    await settle();
    expect(find.widgetWithText(AppBar, 'Vehicles'), findsOneWidget);

    await back(tester);
    expect(find.widgetWithText(AppBar, 'Vehicles'), findsNothing);
    expect(bar().selectedIndex, 3);
    await back(tester);
    expect(bar().selectedIndex, 1);

    await tester.tap(find.text('Check-in'));
    await settle();
    expect(bar().selectedIndex, 0);
    await back(tester);
    expect(bar().selectedIndex, 1);
    expect(exits, 0);

    // No Live Update off Android, so no prompt.
    await back(tester);
    expect(exits, 1);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
