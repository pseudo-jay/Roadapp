import ActivityKit
import Foundation

/// Live Activity for a hazard ahead. Shared by the app (which starts and
/// updates it) and the HazardAlertWidget extension (which draws it on the
/// Lock Screen and in the Dynamic Island).
@available(iOS 16.1, *)
struct HazardActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable {
    /// "ahead" while approaching, "question" after passing ("still there?").
    var phase: String
    /// e.g. "Dead deer ahead"
    var title: String
    /// e.g. "800 ft"
    var distanceText: String
    /// e.g. "Blocking a lane · reported 40 min ago"
    var detail: String
    /// 0…1 — how far along the approach the driver is.
    var progress: Double

    var isQuestion: Bool { phase == "question" }
  }

  var reportId: String
  /// HazardType.id from Dart: deadAnimal, fallenTree, snowIce, pothole, debris, other.
  var hazard: String

  var symbolName: String {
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
