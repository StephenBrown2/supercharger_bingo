import ActivityKit
import Foundation

/// Compiled into both the app, which fills it in, and the widget extension,
/// which draws it.
@available(iOS 16.2, *)
struct NearestSiteAttributes: ActivityAttributes {
  /// The update Dart sends with "show". Android gets the same one.
  struct ContentState: Codable, Hashable {
    var title: String
    var body: String
    var chip: String?
    var metric: String?
    var metricLabel: String?
    var siteId: Int?
    var checkIn: Bool?

    /// Opens the app on the site. [action] is "site", "navigate" or
    /// "checkin"; AppDelegate takes the link apart. The scheme is not
    /// registered, so only this app's own Live Activity can use it.
    func link(_ action: String) -> URL? {
      siteId.flatMap { URL(string: "\(Self.scheme)://\(action)/\($0)") }
    }

    static let scheme = "supercharger-bingo"
  }
}
