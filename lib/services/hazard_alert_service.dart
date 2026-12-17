import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

import '../models/report.dart';
import 'driving_monitor.dart';
import 'hazard_alert_engine.dart';
import 'hazard_feed.dart';
import 'settings_store.dart';
import 'triage_engine.dart';
import 'voice_service.dart';

/// Watches the vehicle's position and announces crowd-reported hazards
/// ahead ("Caution. Dead deer reported 800 feet ahead, blocking a lane.").
/// After the driver passes one, asks "Is it still there?" so the crowd can
/// confirm or clear it.
class HazardAlertService extends ChangeNotifier {
  HazardAlertService({
    required this.feed,
    required this.driving,
    required this.voice,
    required this.settings,
    this.engine = const HazardAlertEngine(),
  });

  final HazardFeed feed;
  final DrivingMonitor driving;
  final VoiceService voice;
  final SettingsStore settings;
  final HazardAlertEngine engine;

  StreamSubscription<Position>? _gpsSub;
  final Map<String, DateTime> _alertedAt = {};
  HazardAhead? _current;
  DateTime? _currentSince;
  Report? _question;
  Timer? _questionTimer;
  VehicleFix? _lastFix;

  Timer? _demoTimer;
  DrivingOverride? _overrideBeforeDemo;

  /// The hazard being announced right now (for the banner).
  HazardAhead? get current => _current;

  /// A passed hazard we're asking about ("Still there?").
  Report? get question => _question;
  bool get demoDriving => _demoTimer != null;
  VehicleFix? get lastFix => _lastFix;

  void start() {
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
        _setCurrent(null);
        if (settings.askStillThere) unawaited(_askStillThere(r));
      } else {
        // Keep the banner's countdown live as we approach.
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
      HapticFeedback.heavyImpact();
      if (settings.voicePrompts && !voice.inConversation) {
        unawaited(voice.init().then((_) => voice.speak(next.spoken)));
      }
    }
  }

  void _setCurrent(HazardAhead? a, {DateTime? at}) {
    _current = a;
    _currentSince = at;
    notifyListeners();
  }

  void dismissCurrent() => _setCurrent(null);

  Future<void> _askStillThere(Report r) async {
    _question = r;
    notifyListeners();
    _questionTimer?.cancel();
    _questionTimer = Timer(const Duration(seconds: 15), () => answer(null));

    if (!settings.voicePrompts || voice.inConversation) return;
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
    _demoTimer?.cancel();
    _questionTimer?.cancel();
    super.dispose();
  }
}
