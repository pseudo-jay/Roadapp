import ActivityKit
import CoreMotion
import Flutter
import Foundation
import UserNotifications

/// Queue of Siri requests. App Intents run before Flutter is guaranteed to be
/// up (cold launch), so requests are persisted and Flutter drains them.
final class SiriDraftInbox {
  static let shared = SiriDraftInbox()
  static let didEnqueue = Notification.Name("ClearRoadsSiriDraftEnqueued")

  private let key = "clear_roads.pending_siri_requests"
  private let defaults = UserDefaults.standard

  func enqueue(hazard: String?, details: String?, action: String) {
    var pending = defaults.array(forKey: key) as? [[String: Any]] ?? []
    var entry: [String: Any] = [
      "action": action,
      "createdAt": Date().timeIntervalSince1970 * 1000,
    ]
    if let hazard = hazard { entry["hazard"] = hazard }
    if let details = details, !details.isEmpty { entry["details"] = details }
    pending.append(entry)
    defaults.set(pending, forKey: key)
    NotificationCenter.default.post(name: SiriDraftInbox.didEnqueue, object: nil)
  }

  func drain() -> [[String: Any]] {
    let pending = defaults.array(forKey: key) as? [[String: Any]] ?? []
    defaults.removeObject(forKey: key)
    return pending
  }
}

/// Bridges Siri requests and CoreMotion driving detection to Flutter.
///
/// Channels:
///  - `clear_roads/siri` (method): `takePending` -> [request]; native calls
///    `pendingAvailable` when a new Siri request arrives while running.
///  - `clear_roads/motion` (method): `isAvailable` -> Bool.
///  - `clear_roads/motion_events` (event): activity updates
///    `{automotive, stationary, walking, running, cycling, confidence}`.
final class ClearRoadsNativePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private let siriChannel: FlutterMethodChannel
  private var liveActivity: HazardLiveActivityController?
  private let motionManager = CMMotionActivityManager()
  private var eventSink: FlutterEventSink?
  private var observer: NSObjectProtocol?

  init(siriChannel: FlutterMethodChannel) {
    self.siriChannel = siriChannel
    super.init()
    observer = NotificationCenter.default.addObserver(
      forName: SiriDraftInbox.didEnqueue, object: nil, queue: .main
    ) { [weak self] _ in
      self?.siriChannel.invokeMethod("pendingAvailable", arguments: nil)
    }
  }

  deinit {
    if let observer = observer { NotificationCenter.default.removeObserver(observer) }
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    let siri = FlutterMethodChannel(name: "clear_roads/siri", binaryMessenger: messenger)
    let motion = FlutterMethodChannel(name: "clear_roads/motion", binaryMessenger: messenger)
    let motionEvents = FlutterEventChannel(name: "clear_roads/motion_events", binaryMessenger: messenger)

    let instance = ClearRoadsNativePlugin(siriChannel: siri)
    instance.liveActivity = HazardLiveActivityController(messenger: messenger)
    registrar.addMethodCallDelegate(instance, channel: siri)
    registrar.addMethodCallDelegate(instance, channel: motion)
    motionEvents.setStreamHandler(instance)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "takePending":
      result(SiriDraftInbox.shared.drain())
    case "isAvailable":
      result(CMMotionActivityManager.isActivityAvailable())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: FlutterStreamHandler (motion activity)

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    guard CMMotionActivityManager.isActivityAvailable() else {
      return FlutterError(code: "unavailable", message: "Motion activity is not available on this device", details: nil)
    }
    eventSink = events
    motionManager.startActivityUpdates(to: .main) { [weak self] activity in
      guard let activity = activity, let sink = self?.eventSink else { return }
      sink([
        "automotive": activity.automotive,
        "stationary": activity.stationary,
        "walking": activity.walking,
        "running": activity.running,
        "cycling": activity.cycling,
        "confidence": activity.confidence.rawValue,  // 0 low, 1 medium, 2 high
      ])
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    motionManager.stopActivityUpdates()
    eventSink = nil
    return nil
  }
}

// MARK: - Hazard Live Activity

/// Drives the hazard-ahead Live Activity (Lock Screen + Dynamic Island) for
/// Flutter over `clear_roads/live_activity`:
///   isSupported -> Bool
///   start {reportId, hazard, phase, title, distanceText, detail, progress}
///   update {phase, title, distanceText, detail, progress}
///   end
///   takeAnswers -> [{reportId, stillThere}]  (from the Live Activity buttons)
/// Native calls `answerAvailable` when a button is tapped.
/// If the user has turned Live Activities off, a time-sensitive local
/// notification is shown instead.
final class HazardLiveActivityController: NSObject {
  private let channel: FlutterMethodChannel
  private var observer: NSObjectProtocol?
  private var notifiedReportId: String?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "clear_roads/live_activity", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    observer = NotificationCenter.default.addObserver(
      forName: HazardAnswerInbox.didEnqueue, object: nil, queue: .main
    ) { [weak self] _ in
      self?.channel.invokeMethod("answerAvailable", arguments: nil)
    }
  }

  deinit {
    if let observer = observer { NotificationCenter.default.removeObserver(observer) }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "isSupported":
      if #available(iOS 16.2, *) {
        result(ActivityAuthorizationInfo().areActivitiesEnabled)
      } else {
        result(false)
      }
    case "start":
      start(args)
      result(nil)
    case "update":
      update(args)
      result(nil)
    case "end":
      end()
      result(nil)
    case "takeAnswers":
      result(HazardAnswerInbox.drain())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @available(iOS 16.2, *)
  private func state(_ a: [String: Any]) -> HazardActivityAttributes.ContentState {
    HazardActivityAttributes.ContentState(
      phase: a["phase"] as? String ?? "ahead",
      title: a["title"] as? String ?? "Hazard ahead",
      distanceText: a["distanceText"] as? String ?? "",
      detail: a["detail"] as? String ?? "",
      progress: (a["progress"] as? NSNumber)?.doubleValue ?? 0
    )
  }

  private func start(_ a: [String: Any]) {
    let reportId = a["reportId"] as? String ?? UUID().uuidString
    if #available(iOS 16.2, *), ActivityAuthorizationInfo().areActivitiesEnabled {
      let attrs = HazardActivityAttributes(reportId: reportId, hazard: a["hazard"] as? String ?? "other")
      let content = ActivityContent(
        state: state(a),
        staleDate: Date().addingTimeInterval(5 * 60),
        relevanceScore: 100
      )
      Task {
        await Self.endAll()
        _ = try? Activity.request(attributes: attrs, content: content, pushType: nil)
      }
    } else {
      notify(id: reportId, a)
    }
  }

  private func update(_ a: [String: Any]) {
    if #available(iOS 16.2, *), let activity = Activity<HazardActivityAttributes>.activities.first {
      let s = state(a)
      // Alert again (sound/haptic + expanded Dynamic Island) when the
      // activity switches to the "still there?" question.
      let alert: AlertConfiguration? = s.isQuestion && !activity.content.state.isQuestion
        ? AlertConfiguration(title: "\(s.title)", body: "Tap Still there or Gone", sound: .default)
        : nil
      Task {
        await activity.update(
          ActivityContent(state: s, staleDate: Date().addingTimeInterval(5 * 60)),
          alertConfiguration: alert
        )
      }
    } else if (a["phase"] as? String) == "question", let id = notifiedReportId {
      notify(id: id, a)
    }
  }

  private func end() {
    if #available(iOS 16.2, *) {
      Task { await Self.endAll() }
    }
    if let id = notifiedReportId {
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
      notifiedReportId = nil
    }
  }

  @available(iOS 16.2, *)
  private static func endAll() async {
    for activity in Activity<HazardActivityAttributes>.activities {
      await activity.end(nil, dismissalPolicy: .immediate)
    }
  }

  /// Fallback when Live Activities are disabled for the app.
  private func notify(id: String, _ a: [String: Any]) {
    notifiedReportId = id
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else { return }
      let content = UNMutableNotificationContent()
      let distance = a["distanceText"] as? String ?? ""
      content.title = a["title"] as? String ?? "Hazard ahead"
      content.body = [distance, a["detail"] as? String ?? ""]
        .filter { !$0.isEmpty }.joined(separator: " · ")
      content.sound = .default
      if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
      center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
  }
}
