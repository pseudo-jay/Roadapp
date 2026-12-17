import 'package:clear_roads/data/sample_reports.dart';
import 'package:clear_roads/models/hazard.dart';
import 'package:clear_roads/models/report.dart';
import 'package:clear_roads/services/hazard_alert_engine.dart';
import 'package:clear_roads/services/hazard_alert_service.dart';
import 'package:clear_roads/services/live_activity_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

final now = DateTime(2026, 12, 1, 8);

Report hazard(
  String id,
  double lat,
  double lng, {
  HazardType type = HazardType.deadAnimal,
  ReportStatus status = ReportStatus.submitted,
  Duration age = const Duration(minutes: 10),
  Blockage blockage = Blockage.fullLane,
}) => Report(
  id: id,
  hazard: type,
  blockage: blockage,
  latitude: lat,
  longitude: lng,
  status: status,
  createdAt: now.subtract(age),
  submittedAt: now.subtract(age),
);

/// Heading north at 25 m/s from (43.0, -73.0).
VehicleFix north({double lat = 43.0, double speed = 25, double heading = 0}) =>
    VehicleFix(
      latitude: lat,
      longitude: -73.0,
      headingDeg: heading,
      speedMps: speed,
      at: now,
    );

void main() {
  const engine = HazardAlertEngine();
  // ~0.009° latitude ≈ 1 km.

  test('alerts on a hazard ahead within range', () {
    final a = engine.next(north(), [hazard('d', 43.008, -73.0)]);
    expect(a?.report.id, 'd');
    expect(a!.distanceMeters, closeTo(890, 10));
    expect(a.spoken, contains('reported'));
    expect(a.spoken, contains('blocking a lane'));
  });

  test('ignores hazards behind, off to the side, or out of range', () {
    expect(engine.next(north(), [hazard('behind', 42.995, -73.0)]), isNull);
    expect(engine.next(north(), [hazard('east', 43.0, -72.99)]), isNull);
    expect(engine.next(north(), [hazard('far', 43.03, -73.0)]), isNull);
  });

  test('range grows with speed but has a floor', () {
    final h = [hazard('d', 43.008, -73.0)]; // ~890 m
    expect(engine.next(north(speed: 10), h), isNull); // 450 m range
    expect(engine.next(north(speed: 25), h), isNotNull); // 1125 m range
  });

  test('no alerts when slow or heading unknown', () {
    final h = [hazard('d', 43.003, -73.0)];
    expect(engine.next(north(speed: 1), h), isNull);
    expect(engine.next(north(heading: -1), h), isNull);
  });

  test('skips drafts, resolved and expired reports', () {
    expect(
      engine.next(north(), [
        hazard('draft', 43.004, -73.0, status: ReportStatus.draft),
        hazard('done', 43.004, -73.0, status: ReportStatus.resolved),
        hazard('old', 43.004, -73.0, age: const Duration(hours: 30)),
      ]),
      isNull,
    );
    // Snow expires sooner than a tree.
    final snow = hazard(
      's',
      43.004,
      -73.0,
      type: HazardType.snowIce,
      age: const Duration(hours: 20),
    );
    final tree = hazard(
      't',
      43.004,
      -73.0,
      type: HazardType.fallenTree,
      age: const Duration(hours: 20),
    );
    expect(engine.next(north(), [snow])?.report.id, isNull);
    expect(engine.next(north(), [tree])?.report.id, 't');
  });

  test('a confirmation keeps a report alive', () {
    final r = hazard('d', 43.004, -73.0, age: const Duration(hours: 30))
      ..lastConfirmedAt = now.subtract(const Duration(hours: 1));
    expect(engine.next(north(), [r])?.report.id, 'd');
  });

  test('picks the nearest and does not repeat within the cooldown', () {
    final hs = [hazard('far', 43.008, -73.0), hazard('near', 43.004, -73.0)];
    expect(engine.next(north(), hs)?.report.id, 'near');
    expect(
      engine.next(north(), hs, alertedAt: {'near': now})?.report.id,
      'far',
    );
  });

  test('detects when a hazard has been passed', () {
    final r = hazard('d', 43.004, -73.0);
    expect(engine.hasPassed(north(lat: 43.0), r), isFalse);
    expect(engine.hasPassed(north(lat: 43.0039), r), isTrue); // alongside
    expect(engine.hasPassed(north(lat: 43.006), r), isTrue); // behind
  });

  test('speaks US distances', () {
    expect(HazardAlertEngine.describeDistance(244), '800 feet');
    expect(HazardAlertEngine.describeDistance(805), 'half a mile');
    expect(HazardAlertEngine.describeDistance(1930), '1.2 miles');
  });

  test('parses yes / no answers', () {
    expect(HazardAlertService.parseYesNo('yes it is'), isTrue);
    expect(HazardAlertService.parseYesNo("No, it's gone"), isFalse);
    expect(HazardAlertService.parseYesNo('what'), isNull);
  });

  test('demo route passes the sample tree then the sample deer', () {
    final samples = buildSampleReports(now);
    final path = HazardAlertService.samplePath(demoDriveRoute, 50);
    final alerted = <String>[];
    final seen = <String, DateTime>{};
    for (final (lat, lng, heading) in path) {
      final fix = VehicleFix(
        latitude: lat,
        longitude: lng,
        headingDeg: heading,
        speedMps: 25,
        at: now,
      );
      final a = engine.next(fix, samples, alertedAt: seen);
      if (a != null) {
        seen[a.report.id] = now;
        alerted.add(a.report.id);
      }
    }
    expect(alerted, ['seed-2', 'seed-1']);
  });

  test('Live Activity text is short enough for the Lock Screen', () {
    expect(HazardAlertEngine.shortDistance(240), '800 ft');
    expect(HazardAlertEngine.shortDistance(805), '0.5 mi');
    expect(HazardAlertEngine.shortDistance(1931), '1.2 mi');
    final a = HazardAhead(
      report: hazard('d', 43.008, -73.0, age: const Duration(hours: 2)),
      distanceMeters: 800,
    );
    expect(a.detailAt(now), '${Blockage.fullLane.label} · reported 2h ago');
  });

  test('Live Activity updates only when the visible text changes', () {
    const a = HazardActivityState(
      phase: 'ahead',
      reportId: 'd',
      hazard: 'deadAnimal',
      title: 'Dead deer ahead',
      distanceText: '800 ft',
      detail: '',
      progress: 0.50,
    );
    const nudged = HazardActivityState(
      phase: 'ahead',
      reportId: 'd',
      hazard: 'deadAnimal',
      title: 'Dead deer ahead',
      distanceText: '800 ft',
      detail: '',
      progress: 0.52,
    );
    const closer = HazardActivityState(
      phase: 'ahead',
      reportId: 'd',
      hazard: 'deadAnimal',
      title: 'Dead deer ahead',
      distanceText: '750 ft',
      detail: '',
      progress: 0.55,
    );
    expect(a == nudged, isTrue);
    expect(a == closer, isFalse);
  });

  test('Hazard watch summarises reports around the car', () {
    final fix = north();
    final near = hazard(
      'tree',
      43.008,
      -73.0,
      type: HazardType.fallenTree,
      age: const Duration(minutes: 5),
    );
    final far = hazard('far', 43.03, -73.0);
    final old = hazard('old', 43.004, -73.0, age: const Duration(days: 3));
    final behind = hazard('behind', 42.98, -73.0);

    final w = HazardAlertService.watchingState(
      driving: true,
      fix: fix,
      nearby: [near, far, old, behind],
      now: now,
    );
    expect(w.phase, 'watching');
    expect(w.distanceText, '3 nearby'); // the 3-day-old deer has expired
    expect(w.detail, 'Nearest: Fallen tree · 0.5 mi');
    expect(w.hazard, 'fallenTree');

    final clear = HazardAlertService.watchingState(
      driving: true,
      fix: fix,
      nearby: const [],
      now: now,
    );
    expect(clear.distanceText, 'Clear');
    expect(clear.hazard, 'watch');

    final parked = HazardAlertService.watchingState(
      driving: false,
      fix: fix,
      nearby: [near],
      now: now,
    );
    expect(parked.distanceText, 'Ready');
  });

  test('rough distances change rarely', () {
    expect(HazardAlertEngine.roughDistance(300), '< 0.5 mi');
    expect(HazardAlertEngine.roughDistance(2400), '1.5 mi');
    expect(HazardAlertEngine.roughDistance(6500), '4 mi');
  });
}
