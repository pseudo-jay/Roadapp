import 'dart:io';

import 'package:clear_roads/models/hazard.dart';
import 'package:clear_roads/models/report.dart';
import 'package:clear_roads/models/video_frames.dart';
import 'package:clear_roads/services/report_store.dart';
import 'package:clear_roads/services/road_video_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// probs in scorerClasses order:
/// clear_road, snow_ice, animal, fallen_tree, pothole, debris
ScoredFrame frame(
  double t, {
  double clear = 0.9,
  int hazardClass = 2,
  double sharp = 100,
  List<double>? emb,
}) {
  final probs = List.filled(6, 0.0);
  probs[0] = clear;
  probs[hazardClass] = 1 - clear;
  return ScoredFrame(
    t: t,
    probs: probs,
    sharpness: sharp,
    embedding: emb ?? l2normalize([t, 1, 0]),
  );
}

class FakeScorer implements FrameScorer {
  FakeScorer(this.frames);
  final List<ScoredFrame> frames;
  List<double>? extractedTimes;

  @override
  Future<List<ScoredFrame>> score(String videoPath) async => frames;

  @override
  Future<List<String>> extract(
    String videoPath,
    List<double> times,
    String prefix,
  ) async {
    extractedTimes = times;
    return [for (final t in times) '${prefix}_$t.jpg'];
  }
}

void main() {
  group('pickBestFrames', () {
    test('picks hazard frames, best first, and skips clear road', () {
      final frames = [
        frame(0, clear: 0.95),
        frame(5, clear: 0.2, emb: l2normalize([1, 0, 0])), // dead animal
        frame(10, clear: 0.9),
        // Fallen tree, more certain.
        frame(20, clear: 0.1, hazardClass: 3, emb: l2normalize([0, 1, 0])),
      ];
      final picks = pickBestFrames(frames);
      expect(picks.map((p) => p.index), [3, 1]);
      expect(picks.every((p) => !p.lowConfidence), isTrue);
      expect(frames[3].label, 'fallen_tree');
      expect(frames[3].hazard, closeTo(0.9, 1e-9));
    });

    test('drops frames within 2 s of a better one', () {
      final frames = [
        frame(10, clear: 0.1, emb: l2normalize([0, 1, 0])),
        frame(10.5, clear: 0.15, emb: l2normalize([0, 0, 1])),
        frame(13, clear: 0.2, emb: l2normalize([1, 0, 0])),
      ];
      expect(pickBestFrames(frames).map((p) => p.index), [0, 2]);
    });

    test('drops near-duplicate frames even when far apart in time', () {
      final same = l2normalize([1, 2, 3]);
      final frames = [
        frame(1, clear: 0.1, emb: same),
        frame(30, clear: 0.2, emb: same), // parked next to it: same view
        frame(50, clear: 0.15, emb: l2normalize([3, -2, 0])),
      ];
      expect(pickBestFrames(frames).map((p) => p.index), [0, 2]);
    });

    test('sharper frames win when the model is equally sure', () {
      final frames = [
        frame(0, clear: 0.2, sharp: 5, emb: l2normalize([1, 0, 0])),
        frame(10, clear: 0.2, sharp: 500, emb: l2normalize([0, 1, 0])),
      ];
      expect(pickBestFrames(frames).first.index, 1);
    });

    test('caps at 8 picks', () {
      final frames = [
        for (var i = 0; i < 30; i++)
          frame(
            i * 3.0,
            clear: 0.1,
            emb: l2normalize([for (var k = 0; k < 30; k++) k == i ? 1.0 : 0.0]),
          ),
      ];
      expect(pickBestFrames(frames), hasLength(FramePickerRules.maxPicks));
    });

    test('nothing found: returns the 3 sharpest, marked low-confidence', () {
      final frames = [
        for (var i = 0; i < 10; i++)
          frame(
            i * 5.0,
            clear: 0.97,
            sharp: i.toDouble(),
            emb: l2normalize([for (var k = 0; k < 10; k++) k == i ? 1.0 : 0.0]),
          ),
      ];
      final picks = pickBestFrames(frames);
      expect(picks, hasLength(3));
      expect(picks.every((p) => p.lowConfidence), isTrue);
      expect(picks.first.index, 9);
      expect(suggestedHazard(frames, picks), isNull);
    });

    test('empty video gives no picks', () {
      expect(pickBestFrames(const []), isEmpty);
    });

    test('suggests the hazard most picks agree on', () {
      final frames = [
        frame(0, clear: 0.1, hazardClass: 2, emb: l2normalize([1, 0, 0])),
        frame(10, clear: 0.2, hazardClass: 2, emb: l2normalize([0, 1, 0])),
        frame(20, clear: 0.05, hazardClass: 5, emb: l2normalize([0, 0, 1])),
      ];
      expect(
        suggestedHazard(frames, pickBestFrames(frames)),
        HazardType.deadAnimal,
      );
    });
  });

  test('trackPointAt interpolates between GPS fixes', () {
    final track = [
      {'t': 0, 'lat': 35.0, 'lng': -79.0},
      {'t': 10, 'lat': 35.1, 'lng': -79.2},
    ];
    final mid = RoadVideoService.trackPointAt(track, 5)!;
    expect(mid.$1, closeTo(35.05, 1e-9));
    expect(mid.$2, closeTo(-79.1, 1e-9));
    expect(RoadVideoService.trackPointAt(track, 99)!.$1, 35.1);
    expect(RoadVideoService.trackPointAt(const [], 3), isNull);
  });

  group('RoadVideoService', () {
    late ReportStore store;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      store = ReportStore();
      await store.load();
    });

    Future<Report> clip() async {
      final r = await store.createDraft(
        hazard: HazardType.other,
        source: ReportSource.video,
      );
      r.videoPath = '/tmp/does-not-exist/clip_1.mp4';
      return r;
    }

    test('analysis adds picked frames and suggests the hazard type', () async {
      final scorer = FakeScorer([
        frame(0, clear: 0.95),
        frame(12, clear: 0.1, hazardClass: 2),
        frame(30, clear: 0.15, hazardClass: 2, emb: l2normalize([0, 0, 1])),
      ]);
      final r = await clip();
      await RoadVideoService(store, scorer: scorer).analyze(r);

      expect(r.videoAnalysis, VideoAnalysis.done);
      expect(scorer.extractedTimes, [12, 30]);
      expect(r.frames.map((f) => f.path), [
        '/tmp/does-not-exist/clip_1_frame_12.0.jpg',
        '/tmp/does-not-exist/clip_1_frame_30.0.jpg',
      ]);
      expect(
        r.frames.every((f) => !f.selected),
        isTrue,
        reason: 'the driver chooses; nothing is pre-selected',
      );
      expect(r.hazard, HazardType.deadAnimal);
      expect(r.timeline.last.title, 'Best frames found');
    });

    test('a type the driver gave by voice is not overwritten', () async {
      final r = await clip();
      r.hazard = HazardType.fallenTree;
      await RoadVideoService(
        store,
        scorer: FakeScorer([frame(3, clear: 0.1, hazardClass: 2)]),
      ).analyze(r);
      expect(r.hazard, HazardType.fallenTree);
    });

    test('selecting frames sets and clears the cover photo', () async {
      final r = await clip();
      final videos = RoadVideoService(
        store,
        scorer: FakeScorer([
          frame(3, clear: 0.1),
          frame(20, clear: 0.2, emb: l2normalize([0, 0, 1])),
        ]),
      );
      await videos.analyze(r);
      await videos.toggle(r, r.frames[1]);
      expect(r.photoPath, r.frames[1].path);
      expect(r.selectedFrames, hasLength(1));
      await videos.toggle(r, r.frames[1]);
      expect(r.photoPath, isNull);

      // A photo the driver took themselves is kept as the cover.
      r.photoPath = '/my/own.jpg';
      await videos.toggle(r, r.frames[0]);
      expect(r.photoPath, '/my/own.jpg');
    });

    test('frames survive a save and reload', () async {
      final r = await clip();
      final videos = RoadVideoService(
        store,
        scorer: FakeScorer([frame(3, clear: 0.1, hazardClass: 4)]),
      );
      await videos.analyze(r);
      await videos.toggle(r, r.frames.first);

      final back = Report.fromJson(r.toJson());
      expect(back.videoPath, r.videoPath);
      expect(back.videoAnalysis, VideoAnalysis.done);
      expect(back.frames.single.selected, isTrue);
      expect(back.frames.single.label, 'pothole');
      expect(back.frames.single.hazardType, HazardType.pothole);
      expect(back.source, ReportSource.video);
    });

    test('submitting deletes the clip and unchosen frames', () async {
      final dir = Directory.systemTemp.createTempSync('clip');
      final video = File('${dir.path}/clip_9.mp4')..writeAsStringSync('v');
      final r = await store.createDraft(
        hazard: HazardType.other,
        source: ReportSource.video,
      );
      r.videoPath = video.path;
      final videos = RoadVideoService(
        store,
        scorer: _FileScorer([
          frame(3, clear: 0.1),
          frame(20, clear: 0.15, emb: l2normalize([0, 0, 1])),
        ]),
      );
      await videos.analyze(r);
      await videos.toggle(r, r.frames[0]);
      final kept = r.frames[0].path, dropped = r.frames[1].path;

      await store.submit(r, canSubmit: true);
      expect(video.existsSync(), isFalse);
      expect(File(kept).existsSync(), isTrue);
      expect(File(dropped).existsSync(), isFalse);
      expect(r.frames.map((f) => f.path), [kept]);
      expect(
        r.timeline.firstWhere((e) => e.title == 'Submitted').detail,
        'With 1 frame from your road video',
      );
      dir.deleteSync(recursive: true);
    });

    test('scorer failure marks the analysis failed', () async {
      final r = await clip();
      await RoadVideoService(store, scorer: _Throwing()).analyze(r);
      expect(r.videoAnalysis, VideoAnalysis.failed);
      expect(r.frames, isEmpty);
    });
  });
}

/// Writes real files so cleanup can be checked.
class _FileScorer extends FakeScorer {
  _FileScorer(super.frames);

  @override
  Future<List<String>> extract(String v, List<double> t, String p) async {
    final paths = await super.extract(v, t, p);
    for (final x in paths) {
      File(x).writeAsStringSync('jpg');
    }
    return paths;
  }
}

class _Throwing implements FrameScorer {
  @override
  Future<List<ScoredFrame>> score(String videoPath) =>
      Future.error(Exception('decoder'));

  @override
  Future<List<String>> extract(String v, List<double> t, String p) async =>
      const [];
}
