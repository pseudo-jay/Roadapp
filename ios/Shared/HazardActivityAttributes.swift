import ActivityKit
import Foundation

/// One Live Activity per drive: "Hazard watch" in the Dynamic Island the
/// whole time, escalating to "Dead deer ahead · 800 ft" and then to "Was it
/// still there?". Shared by the app (which starts and updates it) and the
/// HazardAlertWidget extension (which draws it).
@available(iOS 16.1, *)
struct HazardActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable {
    /// "watching", "ahead" (approaching a hazard) or "question" (just
    /// passed it: still there?).
    var phase: String
    /// Report being alerted / asked about; empty while watching.
    var reportId: String
    /// HazardType.id from Dart (deadAnimal, fallenTree, snowIce, pothole,
    /// debris, other), or "watch" while watching with nothing nearby.
    var hazard: String
    /// e.g. "Dead deer ahead", "Hazard watch"
    var title: String
    /// e.g. "800 ft", "2 nearby", "Clear"
    var distanceText: String
    /// e.g. "Partly in a lane · reported 40m ago"
    var detail: String
    /// 0…1 — how far along the approach the driver is.
    var progress: Double

    var isWatching: Bool { phase == "watching" }
    var isQuestion: Bool { phase == "question" }
    var isAlert: Bool { phase == "ahead" }
    /// Watching with at least one report within 5 miles.
    var hasNearby: Bool { isWatching && hazard != "watch" }

    var symbolName: String {
      if isWatching { return "road.lanes" }
      switch hazard {
      case "deadAnimal": return "pawprint.fill"
      case "fallenTree": return "tree.fill"
      case "snowIce": return "snowflake"
      case "pothole": return "circle.circle.fill"
      case "debris": return "shippingbox.fill"
      default: return "exclamationmark.triangle.fill"
      }
    }
  }

  /// Identifies the drive; everything that changes lives in ContentState.
  var driveId: String
}
