import AVFoundation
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
  private var frameScorer: RoadVideoAnalyzer?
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
    instance.frameScorer = RoadVideoAnalyzer(messenger: messenger)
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
  private let audioChannel: FlutterMethodChannel
  private var observer: NSObjectProtocol?
  private var notifiedReportId: String?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "clear_roads/live_activity", binaryMessenger: messenger)
    audioChannel = FlutterMethodChannel(name: "clear_roads/audio", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    audioChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "beginPrompt": result(VoicePromptSession.begin())
      case "endPrompt":
        VoicePromptSession.end()
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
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
    case "show":
      show(args)
      result(nil)
    case "end":
      end()
      result(nil)
    case "takeAnswers":
      result(HazardAnswerInbox.drain())
    case "requestNotifications":
      // Must be asked while the app is in front: the prompt cannot appear
      // from the background, where the fallback notification is posted.
      var options: UNAuthorizationOptions = [.alert, .sound]
      if #available(iOS 15.0, *) { options.insert(.timeSensitive) }
      UNUserNotificationCenter.current().requestAuthorization(options: options) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @available(iOS 16.2, *)
  private func state(_ a: [String: Any]) -> HazardActivityAttributes.ContentState {
    HazardActivityAttributes.ContentState(
      phase: a["phase"] as? String ?? "watching",
      reportId: a["reportId"] as? String ?? "",
      hazard: a["hazard"] as? String ?? "watch",
      title: a["title"] as? String ?? "Hazard watch",
      distanceText: a["distanceText"] as? String ?? "",
      detail: a["detail"] as? String ?? "",
      progress: (a["progress"] as? NSNumber)?.doubleValue ?? 0
    )
  }

  /// Start the drive's Live Activity, or update the running one. A new
  /// hazard ahead, or the "still there?" question, comes with an alert:
  /// sound, and the Dynamic Island expands for a moment (on the Lock Screen
  /// the activity lights up the screen).
  private func show(_ a: [String: Any]) {
    let phase = a["phase"] as? String ?? "watching"
    guard #available(iOS 16.2, *), ActivityAuthorizationInfo().areActivitiesEnabled else {
      notifyIfNew(phase: phase, a)
      return
    }
    let s = state(a)
    let content = ActivityContent(
      state: s,
      // Shows "Paused" if the app stops updating (e.g. it was closed).
      staleDate: Date().addingTimeInterval(10 * 60),
      relevanceScore: s.isWatching ? 50 : 100
    )
    let running = Activity<HazardActivityAttributes>.activities
      .first { $0.activityState == .active }
    if let activity = running {
      let before = activity.content.state
      let escalates = !s.isWatching && (s.phase != before.phase || s.reportId != before.reportId)
      let alert: AlertConfiguration? = escalates
        ? AlertConfiguration(
          title: "\(s.title)",
          body: s.isQuestion ? "Tap Still there or Gone" : "\(s.distanceText) · \(s.detail)",
          sound: .default)
        : nil
      Task { await activity.update(content, alertConfiguration: alert) }
    } else {
      Task {
        await Self.endAll()
        do {
          _ = try Activity.request(
            attributes: HazardActivityAttributes(driveId: UUID().uuidString),
            content: content,
            pushType: nil)
        } catch {
          // iOS only allows starting an activity from the foreground. If
          // a hazard fires while backgrounded with no activity running,
          // fall back to a time-sensitive notification.
          await MainActor.run { self.notifyIfNew(phase: phase, a) }
        }
      }
    }
  }

  private var lastNotified: String?

  /// Notification fallback for alerts and questions only, once each.
  private func notifyIfNew(phase: String, _ a: [String: Any]) {
    guard phase != "watching" else { return }
    let id = a["reportId"] as? String ?? UUID().uuidString
    let key = "\(id)|\(phase)"
    guard key != lastNotified else { return }
    lastNotified = key
    notify(id: id, a)
  }

  private func end() {
    if #available(iOS 16.2, *) {
      Task { await Self.endAll() }
    }
    if let id = notifiedReportId {
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
      notifiedReportId = nil
    }
    lastNotified = nil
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


/// The audio session for spoken hazard prompts. Activated explicitly before
/// every prompt so speech also plays while the app is in the background
/// (phone locked, Maps in front), the way navigation apps speak: `playback`
/// + `voicePrompt`, ducking music and pausing podcasts, at media volume.
/// Requires the `audio` background mode (Info.plist).
enum VoicePromptSession {
  static func begin() -> Bool {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(
        .playback,
        mode: .voicePrompt,
        options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
      try session.setActive(true)
      return true
    } catch {
      return false
    }
  }

  /// Let music come back to full volume.
  static func end() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
