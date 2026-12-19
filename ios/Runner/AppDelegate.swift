import CoreLocation
import Flutter
import UIKit
import UserNotifications
import workmanager_apple

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    // Lets flutter_local_notifications show alerts in the foreground and
    // pass taps to Dart.
    UNUserNotificationCenter.current().delegate = self as? UNUserNotificationCenterDelegate
    // The background task runs in a second engine that needs its own plugins.
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    // Created on every launch, including the background launch iOS makes
    // for a region event, so the event has a delegate to land on.
    let geofences = SiteGeofences.shared
    if let controller = window?.rootViewController as? FlutterViewController {
      FlutterMethodChannel(
        name: "supercharger_bingo/geofences", binaryMessenger: controller.binaryMessenger
      ).setMethodCallHandler { call, result in
        guard call.method == "set", let args = call.arguments as? [String: Any] else {
          result(FlutterMethodNotImplemented)
          return
        }
        geofences.set(
          sites: (args["sites"] as? [[String: Any]] ?? []).compactMap(SiteGeofences.Site.init),
          lat: args["lat"] as? Double, lng: args["lng"] as? Double)
        result(nil)
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

/// Arrival alerts: iOS watches circles around the nearest unvisited sites and
/// wakes the app when one is entered, even after it was closed. iOS allows 20
/// circles per app, so 19 surround sites and one surrounds the user. Leaving
/// that one picks the nearest sites again from the list Dart last sent.
final class SiteGeofences: NSObject, CLLocationManagerDelegate {
  static let shared = SiteGeofences()

  struct Site: Codable {
    let id: Int
    let name: String
    let lat: Double
    let lng: Double

    init?(_ map: [String: Any]) {
      guard let id = map["id"] as? Int, let name = map["name"] as? String,
        let lat = map["lat"] as? Double, let lng = map["lng"] as? Double
      else { return nil }
      self.id = id
      self.name = name
      self.lat = lat
      self.lng = lng
    }

    var location: CLLocation { CLLocation(latitude: lat, longitude: lng) }
  }

  private let manager = CLLocationManager()
  private let boundaryId = "boundary"
  private let storeKey = "arrivalGeofenceSites"
  /// Matches the Android Live Update, which offers Check In within 0.1 mi.
  /// iOS rounds smaller circles up to about this size anyway.
  private let siteRadius: CLLocationDistance = 160

  override init() {
    super.init()
    manager.delegate = self
  }

  private var sites: [Site] {
    get {
      guard let data = UserDefaults.standard.data(forKey: storeKey) else { return [] }
      return (try? JSONDecoder().decode([Site].self, from: data)) ?? []
    }
    set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: storeKey) }
  }

  /// Replaces the candidate sites. An empty list turns arrival alerts off.
  func set(sites: [Site], lat: Double?, lng: Double?) {
    self.sites = sites
    let fallback = lat.flatMap { lat in lng.map { CLLocation(latitude: lat, longitude: $0) } }
    watch(around: manager.location ?? fallback)
  }

  private func stopAll() {
    for region in manager.monitoredRegions { manager.stopMonitoring(for: region) }
  }

  /// Without a fix the circles already watched stay as they are.
  private func watch(around here: CLLocation?) {
    guard !sites.isEmpty, manager.authorizationStatus == .authorizedAlways,
      CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self)
    else { return stopAll() }
    guard let here else { return }
    stopAll()
    let nearest = sites.sorted {
      $0.location.distance(from: here) < $1.location.distance(from: here)
    }.prefix(19)
    for site in nearest {
      let region = CLCircularRegion(
        center: site.location.coordinate, radius: siteRadius, identifier: String(site.id))
      region.notifyOnExit = false
      manager.startMonitoring(for: region)
    }
    // Halfway to the farthest watched site, so closer ones are picked up
    // before the user could reach them.
    let edge = nearest.last.map { $0.location.distance(from: here) / 2 } ?? 5_000
    let boundary = CLCircularRegion(
      center: here.coordinate,
      radius: min(max(edge, 1_000), manager.maximumRegionMonitoringDistance),
      identifier: boundaryId)
    boundary.notifyOnEntry = false
    manager.startMonitoring(for: boundary)
  }

  func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
    if region.identifier == boundaryId { watch(around: manager.location) }
  }

  func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
    guard let id = Int(region.identifier), let site = sites.first(where: { $0.id == id })
    else { return }
    let content = UNMutableNotificationContent()
    content.title = site.name
    content.body = "You're here. Tap to check in."
    content.sound = .default
    // shortcut: these are flutter_local_notifications' private userInfo keys,
    // which make it pass the tap to Dart. Recheck them when upgrading it.
    content.userInfo = [
      "NotificationId": 7303, "presentAlert": true, "presentSound": true,
      "presentBadge": false, "presentBanner": true, "presentList": true,
      "payload": "checkin:\(id)",
    ]
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: "7303", content: content, trigger: nil))
  }

  // Only clears: re-watching here could drop the circle whose entry woke
  // the app before iOS delivers it. Dart sends the sites again on launch.
  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    if manager.authorizationStatus != .authorizedAlways { stopAll() }
  }
}
