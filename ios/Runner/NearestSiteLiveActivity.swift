import ActivityKit
import CoreLocation
import CoreMotion
import Flutter

/// The iOS counterpart of Android's NearestSiteEngineService: it keeps the
/// app running on location updates and shows what Dart makes of them. Dart
/// runs in the app's own engine, which iOS keeps in the background.
///
/// iOS only starts an activity while the app is open, and ends it after
/// eight hours. Background location runs exactly as long as the activity
/// does, so nothing tracks the user unseen.
@available(iOS 16.2, *)
final class NearestSiteLiveActivity: NSObject, CLLocationManagerDelegate {
  static let shared = NearestSiteLiveActivity()

  private let location = CLLocationManager()
  private let motion = CMMotionManager()
  private var channel: FlutterMethodChannel?
  private var activity: Activity<NearestSiteAttributes>?
  private var updates: Task<Void, Never>?
  private var heartbeat: Timer?
  private var sentHeading: Double?
  /// The setting is on, whether or not an activity shows now.
  private var wanted = false
  /// Shows until the first fix.
  private static let placeholder = NearestSiteAttributes.ContentState(
    title: "Nearest unvisited site", body: "Finding your location…")
  private var state = placeholder

  override init() {
    super.init()
    location.delegate = self
    location.desiredAccuracy = kCLLocationAccuracyBest
    location.activityType = .automotiveNavigation
    // A pause would end updates until the app is opened again.
    location.pausesLocationUpdatesAutomatically = false
    location.showsBackgroundLocationIndicator = true
  }

  /// Call once per launch.
  func attach(to messenger: FlutterBinaryMessenger) {
    // Left by a process iOS ended, so nothing updates them any more.
    for old in Activity<NearestSiteAttributes>.activities {
      Task { await old.end(nil, dismissalPolicy: .immediate) }
    }
    channel = FlutterMethodChannel(
      name: "supercharger_bingo/live_update", binaryMessenger: messenger)
    channel?.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "show": self?.show(call.arguments)
      case "watchHeading": self?.watchHeading()
      default: return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  func start() {
    wanted = true
    // Dart asks for the compass again if directions are still on.
    stopHeading()
    resume()
  }

  func stop() {
    wanted = false
    end()
  }

  /// Shows the activity if it should be and is not. Runs each time the app
  /// opens, which brings back one that was swiped away or ran out of time.
  func resume() {
    guard activity == nil else { return }
    state = Self.placeholder
    guard wanted,
      [CLAuthorizationStatus.authorizedAlways, .authorizedWhenInUse]
        .contains(location.authorizationStatus),
      // Throws in the background and when Live Activities are turned off.
      let started = try? Activity<NearestSiteAttributes>.request(
        attributes: NearestSiteAttributes(), content: content())
    else { return }
    activity = started
    // Dart forgets the last position, which may be hours old.
    channel?.invokeMethod("started", arguments: nil)
    location.distanceFilter = kCLDistanceFilterNone
    location.allowsBackgroundLocationUpdates = true
    location.startUpdatingLocation()
    // A parked car sends no fixes. This keeps the content from going stale.
    heartbeat = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
      self?.push()
    }
    Task { @MainActor [weak self] in
      for await state in started.activityStateUpdates where state == .ended || state == .dismissed {
        if self?.activity?.id == started.id { self?.end() }
        return
      }
    }
  }

  /// Swiping the app away ends the process, so nothing could update the
  /// distance any more. The process goes away on return, so this waits for the
  /// activity to be removed.
  func terminate() {
    guard activity != nil else { return }
    let ending = end()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      await ending.value
      done.signal()
    }
    _ = done.wait(timeout: .now() + 2)
  }

  @discardableResult
  private func end() -> Task<Void, Never> {
    location.stopUpdatingLocation()
    location.allowsBackgroundLocationUpdates = false
    stopHeading()
    heartbeat?.invalidate()
    let ended = activity
    activity = nil
    return Task {
      if let ended { await ended.end(nil, dismissalPolicy: .immediate) }
    }
  }

  /// Stale after ten minutes without an update, which means the app died.
  private func content() -> ActivityContent<NearestSiteAttributes.ContentState> {
    ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
  }

  private func show(_ update: Any?) {
    guard let update, let data = try? JSONSerialization.data(withJSONObject: update),
      let state = try? JSONDecoder().decode(NearestSiteAttributes.ContentState.self, from: data)
    else { return }
    self.state = state
    push()
  }

  private func push() {
    guard let activity else { return }
    let content = self.content()
    // One at a time, so an older distance never lands last.
    updates = Task { [updates] in
      await updates?.value
      await activity.update(content)
    }
  }

  /// Sends the heading of the phone's top edge while it lies within 35
  /// degrees of flat, and null when tilted, as on Android.
  private func watchHeading() {
    guard activity != nil, motion.isAccelerometerAvailable, !motion.isAccelerometerActive,
      CLLocationManager.headingAvailable()
    else { return }
    location.startUpdatingHeading()
    motion.accelerometerUpdateInterval = 0.5
    motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
      guard let self, let z = data?.acceleration.z else { return }
      // -1 g is flat and face up; 0.82 is the cosine of 35 degrees.
      let measured = z < -0.82 ? self.location.heading?.trueHeading : nil
      let heading = measured.flatMap { $0 >= 0 ? $0 : nil }
      if heading == nil && self.sentHeading == nil { return }
      // Small turns are skipped: the arrow only has eight directions.
      if let heading, let last = self.sentHeading,
        abs((heading - last + 540).truncatingRemainder(dividingBy: 360) - 180) < 5
      {
        return
      }
      self.sentHeading = heading
      self.channel?.invokeMethod("heading", arguments: heading)
    }
  }

  private func stopHeading() {
    motion.stopAccelerometerUpdates()
    location.stopUpdatingHeading()
    sentHeading = nil
  }

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    // Core Location may start with an old cached fix. The 50 m filter waits
    // for a current one, or a parked car would never send it.
    guard let fix = locations.last, fix.timestamp.timeIntervalSinceNow > -30 else { return }
    manager.distanceFilter = 50
    // The keys of geolocator's Position.fromMap.
    channel?.invokeMethod(
      "position",
      arguments: [
        "latitude": fix.coordinate.latitude,
        "longitude": fix.coordinate.longitude,
        "timestamp": fix.timestamp.timeIntervalSince1970 * 1000,
        "accuracy": fix.horizontalAccuracy,
        "heading": fix.course,
        // Dart only uses the course while moving; a negative one is invalid.
        "speed": fix.course < 0 ? 0 : fix.speed,
      ])
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    if [.denied, .restricted].contains(manager.authorizationStatus) {
      end()
    } else {
      resume()
    }
  }
}
