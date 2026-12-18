/// supercharge.info region ids from the reference data (100-103).
/// Boxes overlap, so this is the classifier that matched the live site list.
class SuperchargeRegion {
  static const int northAmerica = 100;
  static const int europe = 101;
  static const int asiaPacific = 102;
  static const int southAmerica = 103;

  /// Region for a coordinate. Levant sites that sit inside Europe's box are
  /// Asia Pacific, matching the live region ids.
  static int forCoordinates(double latitude, double longitude) {
    if (latitude <= 34 && longitude >= 34 && longitude < 40) {
      return asiaPacific;
    }
    if (latitude <= 13.5 && longitude >= -85 && longitude <= -34) {
      return southAmerica;
    }
    if (longitude <= -50 || (latitude >= 14 && longitude <= -30)) {
      return northAmerica;
    }
    if (longitude >= -30 && longitude < 40 && latitude >= 25) {
      return europe;
    }
    return asiaPacific;
  }
}

const _northAmericaCountries = {
  'US', 'CA', 'MX', 'PR', 'GU', 'VI', 'BS', 'BZ', 'CR', 'CU', 'DO', 'GT', //
  'HN', 'HT', 'JM', 'NI', 'PA', 'SV', 'TT', 'BB',
};
const _southAmericaCountries = {
  'AR',
  'BO',
  'BR',
  'CL',
  'CO',
  'EC',
  'GY',
  'PE',
  'PY',
  'SR',
  'UY',
  'VE',
};
const _europeCountries = {
  'AD', 'AL', 'AT', 'BA', 'BE', 'BG', 'BY', 'CH', 'CY', 'CZ', 'DE', 'DK', //
  'EE', 'ES', 'FI', 'FO', 'FR', 'GB', 'GI', 'GR', 'HR', 'HU', 'IE', 'IS',
  'IT', 'LI', 'LT', 'LU', 'LV', 'MC', 'MD', 'ME', 'MK', 'MT', 'NL', 'NO',
  'PL', 'PT', 'RO', 'RS', 'RU', 'SE', 'SI', 'SK', 'SM', 'TR', 'UA', 'XK',
  'MA',
};

/// The region for a device locale's country, for a first launch with no
/// location fix yet. Null without a country.
int? regionForCountry(String? countryCode) {
  final code = countryCode?.toUpperCase();
  if (code == null || code.isEmpty) return null;
  return _northAmericaCountries.contains(code)
      ? SuperchargeRegion.northAmerica
      : _southAmericaCountries.contains(code)
      ? SuperchargeRegion.southAmerica
      : _europeCountries.contains(code)
      ? SuperchargeRegion.europe
      : SuperchargeRegion.asiaPacific;
}

/// A wide starting view of each region: (latitude, longitude, zoom).
const regionViews = {
  SuperchargeRegion.northAmerica: (39.8283, -98.5795, 4.0),
  SuperchargeRegion.europe: (50.0, 10.0, 4.0),
  SuperchargeRegion.southAmerica: (-15.0, -60.0, 3.0),
  SuperchargeRegion.asiaPacific: (15.0, 115.0, 3.0),
};
