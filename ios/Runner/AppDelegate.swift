import ActivityKit
import CoreLocation
import Flutter
import MapKit
import UIKit
import UserNotifications
import workmanager_apple

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var nearestSite: FlutterMethodChannel?
  /// A Live Activity tap waiting for Dart, which reads it once it runs.
  private var launchSite: [String: Any]?
  private var dartReady = false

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
      // Below iOS 16.2 there is no Live Activity, and start and stop do nothing.
      if #available(iOS 16.2, *) {
        NearestSiteLiveActivity.shared.attach(to: controller.binaryMessenger)
      }
      let nearestSite = FlutterMethodChannel(
        name: "supercharger_bingo/nearest_site", binaryMessenger: controller.binaryMessenger)
      nearestSite.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "start":
          if #available(iOS 16.2, *) { NearestSiteLiveActivity.shared.start() }
        case "liveActivitiesEnabled":
          if #available(iOS 16.2, *) {
            return result(ActivityAuthorizationInfo().areActivitiesEnabled)
          }
          return result(false)
        case "stop":
          if #available(iOS 16.2, *) { NearestSiteLiveActivity.shared.stop() }
        case "watchArrivals":
          let args = call.arguments as? [String: Any] ?? [:]
          geofences.set(
            sites: (args["sites"] as? [[String: Any]] ?? []).compactMap(SiteGeofences.Site.init),
            lat: args["lat"] as? Double, lng: args["lng"] as? Double)
        case "takeLaunchSite":
          self?.dartReady = true
          result(self?.launchSite)
          self?.launchSite = nil
          return
        default:
          return result(FlutterMethodNotImplemented)
        }
        result(nil)
      }
      self.nearestSite = nearestSite
      FlutterMethodChannel(
        name: "supercharger_bingo/location", binaryMessenger: controller.binaryMessenger
      ).setMethodCallHandler { call, result in
        guard call.method == "requestBackgroundLocation" else {
          return result(FlutterMethodNotImplemented)
        }
        geofences.requestAlways()
        result(nil)
      }
      FlutterMethodChannel(
        name: "supercharger_bingo/navigate", binaryMessenger: controller.binaryMessenger
      ).setMethodCallHandler { [weak controller] call, result in
        guard call.method == "navigate", let controller,
          let args = call.arguments as? [String: Any],
          let lat = args["latitude"] as? Double, let lng = args["longitude"] as? Double
        else {
          result(FlutterMethodNotImplemented)
          return
        }
        navigate(
          to: CLLocationCoordinate2D(latitude: lat, longitude: lng),
          label: args["label"] as? String, from: controller, result: result)
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    super.applicationDidBecomeActive(application)
    if #available(iOS 16.2, *) { NearestSiteLiveActivity.shared.resume() }
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    if #available(iOS 16.2, *) { NearestSiteLiveActivity.shared.terminate() }
    super.applicationWillTerminate(application)
  }

  /// A tap on the Live Activity or its buttons. Not passed on to Flutter,
  /// which would open the link as a page. Moving the app to UIScene moves
  /// this and the two methods above to the scene delegate.
  override func application(
    _ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    guard #available(iOS 16.2, *), url.scheme == NearestSiteAttributes.ContentState.scheme,
      let siteId = Int(url.lastPathComponent)
    else { return super.application(app, open: url, options: options) }
    let site: [String: Any] = [
      "siteId": siteId, "checkIn": url.host == "checkin", "navigate": url.host == "navigate",
    ]
    if dartReady {
      nearestSite?.invokeMethod("openSite", arguments: site)
    } else {
      launchSite = site
    }
    return true
  }
}

/// iOS has no app picker for a place like Android's geo: link, so this offers
/// Apple Maps and whichever of Google Maps, Waze and Tesla is installed. Other
/// apps need their scheme here and in LSApplicationQueriesSchemes in Info.plist.
@MainActor private func navigate(
  to place: CLLocationCoordinate2D, label: String?, from controller: UIViewController,
  result: @escaping FlutterResult
) {
  let openAppleMaps = {
    let item = MKMapItem(placemark: MKPlacemark(coordinate: place))
    item.name = label
    result(
      item.openInMaps(launchOptions: [
        MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving
      ]))
  }
  let at = "\(place.latitude),\(place.longitude)"
  let others = [
    ("Google Maps", "comgooglemaps://?daddr=\(at)&directionsmode=driving"),
    ("Waze", "waze://?ll=\(at)&navigate=yes"),
  ].compactMap { name, link in URL(string: link).map { (name, $0) } }
    .filter { UIApplication.shared.canOpenURL($0.1) }
  let hasTesla = URL(string: "tesla://").map(UIApplication.shared.canOpenURL) ?? false
  if others.isEmpty && !hasTesla { return openAppleMaps() }

  var front = controller
  while let next = front.presentedViewController { front = next }
  let top = front
  // An alert, not an action sheet: a sheet needs an anchor on iPad.
  let picker = UIAlertController(title: "Navigate with", message: label, preferredStyle: .alert)
  picker.addAction(UIAlertAction(title: "Apple Maps", style: .default) { _ in openAppleMaps() })
  for (name, url) in others {
    picker.addAction(
      UIAlertAction(title: name, style: .default) { _ in
        UIApplication.shared.open(url) { result($0) }
      })
  }
  if hasTesla {
    // Tesla has no link that takes a destination, only its share extension,
    // so the user picks Tesla in the share sheet.
    // shortcut: neither the scheme nor this text (the one
    // capacitor-launch-navigator sends) has been tried with a real Tesla.
    picker.addAction(
      UIAlertAction(title: "Send to Tesla…", style: .default) { _ in
        let text = "\(label ?? "Supercharger")\n\nhttps://maps.google.com/?q=\(at)"
        let share = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = top.view
        share.popoverPresentationController?.sourceRect = CGRect(
          x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
        share.popoverPresentationController?.permittedArrowDirections = []
        share.completionWithItemsHandler = { _, _, _, _ in result(true) }
        top.present(share, animated: true)
      })
  }
  // Cancelling is not a failure, so Dart shows no message.
  picker.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in result(true) })
  top.present(picker, animated: true)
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

  /// iOS asks for location all the time once. After that only the app's
  /// page in Settings can change it.
  @MainActor func requestAlways() {
    let asked = "askedForAlwaysLocation"
    if UserDefaults.standard.bool(forKey: asked) {
      if let settings = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(settings)
      }
    } else {
      UserDefaults.standard.set(true, forKey: asked)
      manager.requestAlwaysAuthorization()
    }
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

  // Also runs at launch. Circles already watched stay: replacing them could
  // drop the one whose entry woke the app before iOS delivers it.
  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    if manager.authorizationStatus != .authorizedAlways || manager.monitoredRegions.isEmpty {
      watch(around: manager.location)
    }
  }
}
