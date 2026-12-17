import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

import '../models/report.dart';
import 'driving_monitor.dart';
import 'hazard_alert_engine.dart';
import 'hazard_feed.dart';
import 'live_activity_bridge.dart';
import 'settings_store.dart';
import 'triage_engine.dart';
import 'voice_service.dart';

/// Watches the vehicle's position and announces crowd-reported hazards
/// ahead ("Caution. Dead deer reported 800 feet ahead, blocking a lane.").
/// After the driver passes one, asks "Is it still there?" so the crowd can
/// confirm or clear it.
///
/// Everything is shown outside the app, in one iOS Live Activity per drive
/// (Lock Screen + Dynamic Island) that moves between three phases:
///
///   watching  "Hazard watch · 2 nearby"   compact, all drive long
///   ahead     "Dead deer ahead · 800 ft"  expands the island with a sound
///   question  "Was the deer still there?" Yes / Gone buttons
///
/// iOS only lets an app *start* a Live Activity while it is in the
/// foreground, so the watching activity is started while the app is open
/// and alerts that fire later (phone locked, Maps in front) update it.
class HazardAlertService extends ChangeNotifier {
  HazardAlertService({
    required this.feed,
    required this.driving,
    required this.voice,
    required this.settings,
    LiveActivityBridge? liveActivity,
    this.engine = const HazardAlertEngine(),
  }) : liveActivity = liveActivity ?? LiveActivityBridge();

  final HazardFeed feed;
  final DrivingMonitor driving;
  final VoiceService voice;
  final SettingsStore settings;
  final HazardAlertEngine engine;
  final LiveActivityBridge liveActivity;
  StreamSubscription<(String, bool)>? _answerSub;
  HazardActivityState? _shown;
  DateTime? _shownAt;
  double _startDistance = 1;
  Timer? _heartbeat;
  bool _foreground = true;
  DateTime? _readyUntil;
  bool _notificationsAsked = false;

  /// How far around the car "Hazard watch" counts reports (5 miles).
  static const watchRadiusMeters = 8047.0;

  /// After the app goes to the background while parked, keep the watching
  /// activity this long so a drive that starts soon still gets alerts.
  static const readyGrace = Duration(minutes: 15);

  StreamSubscription<Position>? _gpsSub;
  final Map<String, DateTime> _alertedAt = {};
  HazardAhead? _current;
  DateTime? _currentSince;
  Report? _question;
  Timer? _questionTimer;
  VehicleFix? _lastFix;

  Timer? _demoTimer;
  DrivingOverride? _overrideBeforeDemo;

  /// The hazard being announced right now.
  HazardAhead? get current => _current;

  /// A passed hazard we're asking about ("Still there?").
  Report? get question => _question;
  bool get demoDriving => _demoTimer != null;
  VehicleFix? get lastFix => _lastFix;

  void start() {
    _answerSub ??= liveActivity.answers.listen((a) {
      final (reportId, stillThere) = a;
      if (_question?.id == reportId) unawaited(answer(stillThere));
    });
    unawaited(liveActivity.drainAnswers());
    driving.addListener(_sync);
    settings.addListener(_sync);
    // Refresh the activity's stale date and let the "ready" grace expire.
    _heartbeat ??= Timer.periodic(
      const Duration(minutes: 1),
      (_) => _sync(heartbeat: true),
    );
    _sync();
    _gpsSub ??= driving.positions.listen((p) {
      if (demoDriving) return; // Simulated fixes take over during a demo.
      onFix(
        VehicleFix(
          latitude: p.latitude,
          longitude: p.longitude,
          headingDeg: p.heading,
          speedMps: p.speed,
          at: DateTime.now(),
        ),
      );
    });
  }

  /// Process one position update. Public for the demo drive and tests.
  void onFix(VehicleFix fix) {
    _onFix(fix);
    _sync();
  }

  /// Called from the app's lifecycle observer.
  void setForeground(bool foreground) {
    _foreground = foreground;
    _readyUntil = foreground ? null : DateTime.now().add(readyGrace);
    if (foreground) unawaited(liveActivity.drainAnswers());
    _sync();
  }

  void _onFix(VehicleFix fix) {
    _lastFix = fix;
    if (!settings.hazardAlerts) {
      if (_current != null) _setCurrent(null);
      return;
    }

    final cur = _current;
    if (cur != null) {
      final r = cur.report;
      final stale =
          fix.at.difference(_currentSince!) > const Duration(minutes: 3);
      if (!HazardAlertEngine.isActive(r, fix.at) || stale) {
        _setCurrent(null);
      } else if (engine.hasPassed(fix, r)) {
        // Ask first so the Live Activity turns into the question instead
        // of ending.
        if (settings.askStillThere) unawaited(_askStillThere(r));
        _setCurrent(null);
      } else {
        // Keep the Live Activity's countdown live as we approach.
        _current = HazardAhead(
          report: r,
          distanceMeters: TriageEngine.distanceMeters(
            fix.latitude,
            fix.longitude,
            r.latitude!,
            r.longitude!,
          ),
        );
        notifyListeners();
        return;
      }
    }

    final next = engine.next(
      fix,
      feed.nearby(
        fix.latitude,
        fix.longitude,
        radiusMeters: engine.maxRangeMeters,
      ),
      alertedAt: _alertedAt,
    );
    if (next != null) {
      // A new hazard ahead matters more than an unanswered "still there?".
      if (_question != null) {
        _question = null;
        _questionTimer?.cancel();
        unawaited(voice.stopListening());
      }
      _alertedAt[next.report.id] = fix.at;
      _setCurrent(next, at: fix.at);
      _startDistance = next.distanceMeters.clamp(1, double.infinity);
      HapticFeedback.heavyImpact();
      if (settings.voicePrompts && !voice.inConversation) {
        // speak() needs no microphone, so this also works in the
        // background with the phone locked.
        unawaited(voice.speak(next.spoken));
      }
    }
  }

  void _setCurrent(HazardAhead? a, {DateTime? at}) {
    _current = a;
    _currentSince = at;
    _sync();
    notifyListeners();
  }

  void dismissCurrent() => _setCurrent(null);

  // ------------------------------------------------------- Live Activity

  bool get _watching {
    if (!settings.hazardAlerts) return false;
    if (driving.isDriving || demoDriving || _foreground) return true;
    final until = _readyUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// What the Live Activity should show right now; null = nothing.
  HazardActivityState? _desired(DateTime now) {
    if (!settings.hazardAlerts) return null;
    final a = _current;
    if (a != null) {
      return HazardActivityState(
        phase: 'ahead',
        reportId: a.report.id,
        hazard: a.report.hazard.id,
        title: '${a.title} ahead',
        distanceText: HazardAlertEngine.shortDistance(a.distanceMeters),
        detail: a.detailAt(now),
        progress: 1 - a.distanceMeters / _startDistance,
      );
    }
    final q = _question;
    if (q != null) {
      return HazardActivityState(
        phase: 'question',
        reportId: q.id,
        hazard: q.hazard.id,
        title: 'Was the ${q.hazard.spoken} still there?',
        distanceText: 'Just passed',
        detail: 'Tap or say yes or no',
        progress: 1,
      );
    }
    if (!_watching) return null;
    final fix = _lastFix;
    return watchingState(
      driving: driving.isDriving || demoDriving,
      fix: fix,
      nearby: fix == null
          ? const []
          : feed.nearby(
              fix.latitude,
              fix.longitude,
              radiusMeters: watchRadiusMeters,
            ),
      now: now,
    );
  }

  /// The quiet, drive-long "Hazard watch" state. Pure for tests.
  static HazardActivityState watchingState({
    required bool driving,
    required VehicleFix? fix,
    required Iterable<Report> nearby,
    required DateTime now,
  }) {
    Report? nearest;
    var best = double.infinity;
    var count = 0;
    if (fix != null) {
      for (final r in nearby) {
        if (!HazardAlertEngine.isActive(r, now)) continue;
        final d = TriageEngine.distanceMeters(
          fix.latitude,
          fix.longitude,
          r.latitude!,
          r.longitude!,
        );
        if (d > watchRadiusMeters) continue;
        count++;
        if (d < best) {
          best = d;
          nearest = r;
        }
      }
    }
    final String detail;
    if (!driving) {
      detail = 'Alerts start when you drive';
    } else if (fix == null) {
      detail = 'Waiting for GPS';
    } else if (nearest == null) {
      detail = 'No reports within 5 mi';
    } else {
      final name = HazardAhead(report: nearest, distanceMeters: best).title;
      detail = 'Nearest: $name · ${HazardAlertEngine.roughDistance(best)}';
    }
    return HazardActivityState(
      phase: 'watching',
      reportId: '',
      hazard: nearest?.hazard.id ?? 'watch',
      title: 'Hazard watch',
      distanceText: !driving
          ? 'Ready'
          : count == 0
          ? 'Clear'
          : '$count nearby',
      detail: detail,
      progress: 0,
    );
  }

  /// Bring the Live Activity in line with [_desired]. Sends nothing unless
  /// the visible text changed, and while just watching at most every 20 s,
  /// to stay inside iOS's update budget.
  void _sync({bool heartbeat = false}) {
    // Ask for notification permission once, while in front: the prompt
    // can't appear from the background, where the fallback is posted.
    if (!_notificationsAsked &&
        _foreground &&
        settings.onboarded &&
        settings.hazardAlerts) {
      _notificationsAsked = true;
      unawaited(liveActivity.requestNotifications());
    }
    final now = DateTime.now();
    final next = _desired(now);
    if (next == null) {
      if (_shown != null) {
        _shown = null;
        unawaited(liveActivity.end());
      }
      return;
    }
    final changed = next != _shown;
    final quietWatching =
        next.phase == 'watching' &&
        _shown?.phase == 'watching' &&
        now.difference(_shownAt!) < const Duration(seconds: 20);
    final due =
        heartbeat &&
        _shownAt != null &&
        now.difference(_shownAt!) >= const Duration(minutes: 4);
    if (!due && (!changed || quietWatching)) return;
    _shown = next;
    _shownAt = now;
    unawaited(liveActivity.show(next));
  }

  Future<void> _askStillThere(Report r) async {
    _question = r;
    // Same Live Activity, now asking: tap Yes / Gone on the Lock Screen.
    _sync();
    notifyListeners();
    _questionTimer?.cancel();
    // In the background the driver can only answer on the Live Activity
    // (iOS won't start the microphone there), so give it longer.
    _questionTimer = Timer(
      _foreground ? const Duration(seconds: 15) : const Duration(minutes: 2),
      () => answer(null),
    );

    if (!settings.voicePrompts || voice.inConversation) return;
    if (!_foreground) {
      await voice.speak(
        'You passed the ${r.hazard.spoken}. When you are stopped, you can '
        'tell us if it is still there.',
      );
      return;
    }
    final ready = await voice.init();
    if (!ready || _question?.id != r.id) return;
    await voice.speak('Was the ${r.hazard.spoken} still there? Say yes or no.');
    if (_question?.id != r.id) return;
    final heard = await voice.listen(listenFor: const Duration(seconds: 6));
    if (_question?.id != r.id) return;
    final yesNo = parseYesNo(heard ?? '');
    if (yesNo != null) await answer(yesNo);
  }

  /// Answer the "still there?" question (voice or tap). Null = no answer.
  Future<void> answer(bool? stillThere) async {
    final r = _question;
    if (r == null) return;
    _question = null;
    _questionTimer?.cancel();
    _sync();
    notifyListeners();
    await voice.stopListening();
    if (stillThere == null) return;
    await feed.recordPassing(r, stillThere: stillThere);
    if (settings.voicePrompts && !voice.inConversation) {
      unawaited(
        voice.speak(
          stillThere ? 'Thanks, confirmed.' : 'Thanks, noted as cleared.',
        ),
      );
    }
  }

  static bool? parseYesNo(String text) {
    final t = ' ${text.toLowerCase().replaceAll(RegExp(r"[^a-z ]"), ' ')} ';
    bool has(List<String> w) => w.any((x) => t.contains(' $x '));
    if (has([
      'no',
      'nope',
      'gone',
      'not there',
      'cleared',
      'nothing',
      'didn t see',
    ])) {
      return false;
    }
    if (has([
      'yes',
      'yeah',
      'yep',
      'still there',
      'it is',
      'correct',
      'saw it',
    ])) {
      return true;
    }
    return null;
  }

  // ------------------------------------------------------------ demo drive

  /// Drive a scripted route past sample hazards so alerts can be shown
  /// without a car. Positions advance [metersPerTick] each second.
  void startDemoDrive(
    List<(double, double)> route, {
    double speedMps = 25,
    double metersPerTick = 50,
  }) {
    stopDemoDrive();
    _overrideBeforeDemo = settings.drivingOverride;
    settings.setDrivingOverride(DrivingOverride.forceDriving);
    _alertedAt.clear();
    final path = samplePath(route, metersPerTick);
    var i = 0;
    _demoTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (i >= path.length) {
        stopDemoDrive();
        return;
      }
      final (lat, lng, heading) = path[i++];
      onFix(
        VehicleFix(
          latitude: lat,
          longitude: lng,
          headingDeg: heading,
          speedMps: speedMps,
          at: DateTime.now(),
        ),
      );
    });
    notifyListeners();
  }

  /// Points every [step] meters along [route], each with its heading.
  static List<(double, double, double)> samplePath(
    List<(double, double)> route,
    double step,
  ) {
    final out = <(double, double, double)>[];
    for (var leg = 0; leg < route.length - 1; leg++) {
      final (lat1, lng1) = route[leg];
      final (lat2, lng2) = route[leg + 1];
      final len = TriageEngine.distanceMeters(lat1, lng1, lat2, lng2);
      final heading = HazardAlertEngine.bearingDeg(lat1, lng1, lat2, lng2);
      for (var d = 0.0; d < len; d += step) {
        final t = d / len;
        out.add((lat1 + (lat2 - lat1) * t, lng1 + (lng2 - lng1) * t, heading));
      }
    }
    if (route.length >= 2) {
      final (lat, lng) = route.last;
      out.add((lat, lng, out.isEmpty ? 0 : out.last.$3));
    }
    return out;
  }

  void stopDemoDrive() {
    final wasRunning = _demoTimer != null;
    _demoTimer?.cancel();
    _demoTimer = null;
    if (wasRunning && _overrideBeforeDemo != null) {
      settings.setDrivingOverride(_overrideBeforeDemo!);
    }
    _overrideBeforeDemo = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _gpsSub?.cancel();
    _answerSub?.cancel();
    _heartbeat?.cancel();
    driving.removeListener(_sync);
    settings.removeListener(_sync);
    unawaited(liveActivity.end());
    liveActivity.dispose();
    _demoTimer?.cancel();
    _questionTimer?.cancel();
    super.dispose();
  }
}
