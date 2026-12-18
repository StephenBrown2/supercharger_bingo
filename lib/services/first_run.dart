import 'dart:ui' show PlatformDispatcher;

import 'package:drift/drift.dart';

import '../database/database.dart';
import 'database_service.dart';
import 'timezone_service.dart';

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

/// First launch: units from the device's region and radiuses to match, and
/// setup marked done so the tour runs once.
Future<void> completeFirstRun() async {
  final units =
      unitsForCountry(PlatformDispatcher.instance.locale.countryCode) ??
      UnitSystem.imperial;
  await DatabaseService.db.updateUserSettings(
    _unitsCompanion(units).copyWith(setupCompletedAt: Value(DateTime.now())),
  );
}

/// A first fix knows better than the region, such as a phone set to UK
/// English in Ohio. Switches the units and both radiuses when they differ.
Future<void> unitsFromLocation(double latitude, double longitude) async {
  final units = unitsForTimezone(
    TimezoneService.instance.getTimezoneForLocation(latitude, longitude),
  );
  final settings = await DatabaseService.db.getUserSettings();
  if (settings.unitSystem == units) return;
  await DatabaseService.db.updateUserSettings(_unitsCompanion(units));
}

/// The units with both radiuses at that unit's round defaults.
UserSettingsTableCompanion _unitsCompanion(UnitSystem units) =>
    UserSettingsTableCompanion(
      unitSystem: Value(units),
      notificationRadiusKm: Value(
        kmFromDisplay(alertRadiusRange(units).initial, units),
      ),
      checkinRadiusKm: Value(
        kmFromDisplay(checkinRadiusRange(units).initial, units),
      ),
    );
