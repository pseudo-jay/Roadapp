import 'dart:async';

import 'package:flutter/services.dart';

/// What the hazard Live Activity shows. Mirrors
/// `HazardActivityAttributes.ContentState` in ios/Shared.
class HazardActivityState {
  const HazardActivityState({
    required this.phase,
    required this.title,
    required this.distanceText,
    required this.detail,
    required this.progress,
  });

  /// "ahead" or "question".
  final String phase;
  final String title;
  final String distanceText;
  final String detail;
  final double progress;

  Map<String, Object> toMap() => {
    'phase': phase,
    'title': title,
    'distanceText': distanceText,
    'detail': detail,
    'progress': progress.clamp(0.0, 1.0),
  };

  @override
  bool operator ==(Object other) =>
      other is HazardActivityState &&
      other.phase == phase &&
      other.title == title &&
      other.distanceText == distanceText &&
      other.detail == detail &&
      (other.progress - progress).abs() < 0.05;

  @override
  int get hashCode => Object.hash(phase, title, distanceText, detail);
}

/// Hazard alerts as an iOS Live Activity (Lock Screen + Dynamic Island),
/// via ios/Runner/ClearRoadsNative.swift. Falls back to a time-sensitive
/// notification on the native side when Live Activities are turned off.
class LiveActivityBridge {
  LiveActivityBridge() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'answerAvailable') await drainAnswers();
    });
  }

  static const _channel = MethodChannel('clear_roads/live_activity');
  final _answers = StreamController<(String, bool)>.broadcast();

  /// (reportId, stillThere) from the Live Activity's buttons.
  Stream<(String, bool)> get answers => _answers.stream;

  Future<void> start({
    required String reportId,
    required String hazard,
    required HazardActivityState state,
  }) => _call('start', {
    'reportId': reportId,
    'hazard': hazard,
    ...state.toMap(),
  });

  Future<void> update(HazardActivityState state) =>
      _call('update', state.toMap());

  Future<void> end() => _call('end');

  Future<void> drainAnswers() async {
    try {
      final list =
          await _channel.invokeListMethod<dynamic>('takeAnswers') ?? const [];
      for (final item in list) {
        final m = item as Map;
        _answers.add((m['reportId'] as String, m['stillThere'] == true));
      }
    } on MissingPluginException {
      // Not on iOS.
    } on PlatformException {
      // Nothing to drain.
    }
  }

  Future<void> _call(String method, [Map<String, Object>? args]) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } on MissingPluginException {
      // Not on iOS (tests, web preview): alerts are spoken only.
    } on PlatformException {
      // Live Activity refused (e.g. too many updates); speech still works.
    }
  }

  void dispose() => _answers.close();
}
