# Supercharger Bingo

A fast, cross-platform check-in app for tracking Tesla Supercharger visits. Built with Flutter for mobile, desktop (Linux/macOS/Windows), and web.

## Features

- **Interactive Map**: Browse thousands of Tesla Supercharger locations worldwide with filtering by status (open, construction, planned) and visit history
- **Quick Check-in**: Find and check in to nearby Superchargers with a single tap
- **First Visit Tracking**: See which locations are eligible for first check-ins (no previous community visits)
- **Nearest Unvisited Site**: While you drive, an Android Live Update or iOS Live Activity (iOS 16.2+) shows the distance and direction, with Navigate and Check In
- **Offline Support**: Local SQLite database syncs with supercharging.life API when connected
- **Smart Location**: Automatic fallback from GPS to IP-based geolocation on desktop platforms
- **Real-time Updates**: Live location marker with heading and accuracy indicators
- **Cross-platform**: Runs on Android, iOS, Linux, macOS, Windows, and web browsers

## Download

- **Web**: [supercharger.bingo](https://supercharger.bingo), including the Tesla browser.
- **Android**: get release updates through [Obtainium](https://obtainium.imranr.dev).
  Tap the badge on your phone, or scan the code from another screen. Obtainium
  shows the app's settings before adding it.

  [<img src="docs/images/badge_obtainium.png" alt="Get it on Obtainium" height="48">](https://apps.obtainium.imranr.dev/redirect?r=obtainium://app/%7B%22id%22%3A%22bingo.supercharger.checkin%22%2C%22url%22%3A%22https%3A%2F%2Fgithub.com%2FStephenBrown2%2Fsupercharger_bingo%22%2C%22author%22%3A%22StephenBrown2%22%2C%22name%22%3A%22Supercharger%20Bingo%22%7D)

  <img src="docs/images/obtainium-qr.png" alt="QR code for adding Supercharger Bingo to Obtainium" width="160">
- **All platforms**: APKs, iOS and macOS builds (unsigned), Windows, and Linux
  packages are on the [Releases](https://github.com/StephenBrown2/supercharger_bingo/releases) page.
  The `edge` pre-release follows every green build of `main`.

## Getting Started

### Prerequisites
- Flutter SDK 3.10.1 or later
- For Android: USB debugging enabled on device
- For Linux: Ensure GeoClue2 is installed for location services

### Installation

```bash
flutter pub get
flutter run
```

### Running on Devices

**Android/iOS via USB:**
```bash
flutter devices              # List connected devices
flutter run -d <device-id>   # Run on specific device
```

**Linux Desktop:**
```bash
flutter run -d linux
```

**Web:**
```bash
flutter run -d chrome
```

For release hosting, browser checks and the live authentication release gate, see
[Web deployment](docs/web-deployment.md).

The spec, the supercharging.life API request, reports and research notes are all
under [docs/](docs/README.md).

## Architecture

- **Frontend**: Flutter with Material Design 3
- **Database**: Drift (SQLite) with automatic migrations
- **Mapping**: flutter_map with OpenStreetMap tiles and location marker plugin
- **Location**: Geolocator with IP-based fallback (ip-api.com) for desktop platforms
- **API**: supercharge.info for site data, supercharging.life for check-ins
- **State**: Provider pattern for authentication and settings

## Development

**Hot reload during development:**
- Press `r` for hot reload
- Press `R` for hot restart
- Press `q` to quit

**Run tests:**
```bash
flutter test
```

**Generate database code:**
```bash
flutter pub run build_runner build
```

## License

See LICENSE file for details.
