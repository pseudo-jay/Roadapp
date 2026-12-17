import 'dart:math' as math;

import '../models/hazard.dart';
import '../models/report.dart';
import 'triage_engine.dart';

/// Where the vehicle is and which way it's going.
class VehicleFix {
  const VehicleFix({
    required this.latitude,
    required this.longitude,
    required this.at,
    this.headingDeg,
    this.speedMps,
  });

  final double latitude;
  final double longitude;
  final DateTime at;

  /// Course over ground, 0–360° clockwise from north. Null/negative when
  /// unknown (CoreLocation reports -1 when stationary).
  final double? headingDeg;
  final double? speedMps;

  bool get hasHeading => headingDeg != null && headingDeg! >= 0;
}

/// A hazard the driver is approaching.
class HazardAhead {
  const HazardAhead({required this.report, required this.distanceMeters});

  final Report report;
  final double distanceMeters;

  /// Short name for the Live Activity and speech, e.g. "Dead deer".
  String get title {
    final r = report;
    return switch (r.hazard) {
      HazardType.snowIce => 'Snow or ice',
      HazardType.deadAnimal =>
        r.description.toLowerCase().contains('deer')
            ? 'Dead deer'
            : 'Dead animal',
      HazardType.fallenTree => 'Fallen tree',
      HazardType.pothole => 'Pothole',
      HazardType.debris => 'Debris',
      HazardType.other => 'Road hazard',
    };
  }

  /// e.g. "Caution. Dead animal reported 800 feet ahead, blocking a lane."
  String get spoken {
    final r = report;
    final lane = switch (r.blockage) {
      Blockage.unknown => '',
      Blockage.shoulder => ', on the shoulder',
      _ => ', ${r.blockage.spoken}',
    };
    return 'Caution. $title reported ${HazardAlertEngine.describeDistance(distanceMeters)} ahead$lane.';
  }

  /// Secondary line for the Live Activity, e.g. "Partly in a lane · 2h ago".
  String detailAt(DateTime now) {
    final r = report;
    final seen = r.lastConfirmedAt ?? r.createdAt;
    final ago = HazardAlertEngine.describeAgo(now.difference(seen));
    final where = r.blockage == Blockage.unknown ? null : r.blockage.label;
    final confirmed = r.confirmations > 0
        ? '${r.confirmations} confirmed'
        : null;
    return [?where, 'reported $ago', ?confirmed].join(' · ');
  }
}

/// Decides which crowd-reported hazards are *ahead* of the driver and worth
/// announcing. Pure and deterministic so it can be unit-tested.
class HazardAlertEngine {
  const HazardAlertEngine({
    this.minRangeMeters = 400,
    this.maxRangeMeters = 2000,
    this.lookAheadSeconds = 45,
    this.headingToleranceDeg = 35,
    this.minSpeedForHeading = 3,
    this.realertAfter = const Duration(minutes: 30),
  });

  final double minRangeMeters;
  final double maxRangeMeters;

  /// Warn this many seconds before reaching the hazard (at current speed).
  final double lookAheadSeconds;
  final double headingToleranceDeg;

  /// Below this speed GPS heading is noise; don't alert.
  final double minSpeedForHeading;
  final Duration realertAfter;

  /// How long a report stays "live" without confirmations, by hazard type.
  static Duration ttl(HazardType h) => switch (h) {
    HazardType.deadAnimal => const Duration(hours: 24),
    HazardType.fallenTree => const Duration(hours: 48),
    HazardType.snowIce => const Duration(hours: 12),
    HazardType.pothole => const Duration(days: 30),
    HazardType.debris => const Duration(hours: 12),
    HazardType.other => const Duration(hours: 24),
  };

  /// Submitted, not resolved, and not stale.
  static bool isActive(Report r, DateTime now) {
    if (r.isDraft || r.status == ReportStatus.resolved || !r.hasLocation) {
      return false;
    }
    final seen = r.lastConfirmedAt ?? r.submittedAt ?? r.createdAt;
    return now.difference(seen) <= ttl(r.hazard);
  }

  /// Alert radius grows with speed: ~45 s of warning, within [min, max].
  double rangeFor(VehicleFix fix) {
    final v = fix.speedMps ?? 0;
    return (v * lookAheadSeconds).clamp(minRangeMeters, maxRangeMeters);
  }

  /// The nearest active hazard ahead that hasn't been announced recently.
  HazardAhead? next(
    VehicleFix fix,
    Iterable<Report> hazards, {
    Map<String, DateTime> alertedAt = const {},
  }) {
    if (!fix.hasHeading || (fix.speedMps ?? 0) < minSpeedForHeading) {
      return null;
    }
    final range = rangeFor(fix);
    HazardAhead? best;
    for (final r in hazards) {
      if (!isActive(r, fix.at)) continue;
      final last = alertedAt[r.id];
      if (last != null && fix.at.difference(last) < realertAfter) continue;
      final d = TriageEngine.distanceMeters(
        fix.latitude,
        fix.longitude,
        r.latitude!,
        r.longitude!,
      );
      if (d > range) continue;
      if (!isAhead(fix, r.latitude!, r.longitude!)) continue;
      if (best == null || d < best.distanceMeters) {
        best = HazardAhead(report: r, distanceMeters: d);
      }
    }
    return best;
  }

  bool isAhead(VehicleFix fix, double lat, double lng) {
    final b = bearingDeg(fix.latitude, fix.longitude, lat, lng);
    return angleDiff(b, fix.headingDeg!) <= headingToleranceDeg;
  }

  /// True once an announced hazard is next to or behind the vehicle —
  /// the moment to ask "is it still there?".
  bool hasPassed(VehicleFix fix, Report r) {
    final d = TriageEngine.distanceMeters(
      fix.latitude,
      fix.longitude,
      r.latitude!,
      r.longitude!,
    );
    if (d <= 40) return true;
    if (!fix.hasHeading || d > 300) return false;
    final b = bearingDeg(
      fix.latitude,
      fix.longitude,
      r.latitude!,
      r.longitude!,
    );
    return angleDiff(b, fix.headingDeg!) >= 100;
  }

  static double bearingDeg(double lat1, double lon1, double lat2, double lon2) {
    double rad(double d) => d * math.pi / 180;
    final y = math.sin(rad(lon2 - lon1)) * math.cos(rad(lat2));
    final x =
        math.cos(rad(lat1)) * math.sin(rad(lat2)) -
        math.sin(rad(lat1)) * math.cos(rad(lat2)) * math.cos(rad(lon2 - lon1));
    return (math.atan2(y, x) * 180 / math.pi + 360) % 360;
  }

  /// Smallest absolute difference between two bearings, 0–180°.
  static double angleDiff(double a, double b) {
    final d = (a - b).abs() % 360;
    return d > 180 ? 360 - d : d;
  }

  /// Compact distance for the Lock Screen: "800 ft", "0.5 mi", "1.2 mi".
  static String shortDistance(double meters) {
    final feet = meters * 3.28084;
    if (feet < 1000) {
      final rounded = (feet / 50).round() * 50;
      return '${rounded < 50 ? 50 : rounded} ft';
    }
    return '${(meters / 1609.34).toStringAsFixed(1)} mi';
  }

  /// Coarse distance for the watching state, so it changes rarely:
  /// "< 0.5 mi", "1.5 mi", "4 mi".
  static String roughDistance(double meters) {
    final miles = meters / 1609.34;
    if (miles < 0.5) return '< 0.5 mi';
    final half = (miles * 2).round() / 2;
    return half == half.roundToDouble()
        ? '${half.toInt()} mi'
        : '${half.toStringAsFixed(1)} mi';
  }

  static String describeAgo(Duration d) {
    if (d.inMinutes < 1) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes}m ago';
    if (d.inHours < 48) return '${d.inHours}h ago';
    return '${d.inDays}d ago';
  }

  /// US-style distance for speech: "800 feet", "half a mile", "1.2 miles".
  static String describeDistance(double meters) {
    final feet = meters * 3.28084;
    if (feet < 1000) {
      final rounded = (feet / 100).round() * 100;
      return '${rounded < 100 ? 100 : rounded} feet';
    }
    final miles = meters / 1609.34;
    if ((miles - 0.5).abs() < 0.08) return 'half a mile';
    final s = miles.toStringAsFixed(1);
    return s == '1.0' ? '1 mile' : '$s miles';
  }
}
