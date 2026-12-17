import AppIntents
import Foundation

/// "Still there" / "Gone" buttons on the Live Activity. A LiveActivityIntent
/// runs in the app's process, so the answer is queued here and picked up by
/// ClearRoadsNativePlugin, which forwards it to Flutter.
@available(iOS 17.0, *)
struct AnswerStillThereIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Answer hazard check"
  static var isDiscoverable: Bool = false

  @Parameter(title: "Report") var reportId: String
  @Parameter(title: "Still there") var stillThere: Bool

  init() {}

  init(reportId: String, stillThere: Bool) {
    self.reportId = reportId
    self.stillThere = stillThere
  }

  func perform() async throws -> some IntentResult {
    HazardAnswerInbox.enqueue(reportId: reportId, stillThere: stillThere)
    return .result()
  }
}

enum HazardAnswerInbox {
  static let didEnqueue = Notification.Name("ClearRoadsHazardAnswerEnqueued")
  private static let key = "clear_roads.pending_hazard_answers"

  static func enqueue(reportId: String, stillThere: Bool) {
    let defaults = UserDefaults.standard
    var pending = defaults.array(forKey: key) as? [[String: Any]] ?? []
    pending.append(["reportId": reportId, "stillThere": stillThere])
    defaults.set(pending, forKey: key)
    NotificationCenter.default.post(name: didEnqueue, object: nil)
  }

  static func drain() -> [[String: Any]] {
    let defaults = UserDefaults.standard
    let pending = defaults.array(forKey: key) as? [[String: Any]] ?? []
    defaults.removeObject(forKey: key)
    return pending
  }
}
