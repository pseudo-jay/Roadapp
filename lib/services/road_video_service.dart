import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/hazard.dart';
import '../models/report.dart';
import '../models/video_frames.dart';
import 'report_store.dart';

/// Native side: ios/Runner/RoadVideoAnalyzer.swift (channel
/// `clear_roads/frames`).
///  - `score {path, fps}` -> [{t, probs[6], sharpness, embedding[512]}]
///  - `extract {path, times[], prefix}` -> [jpegPath]
///  - `isModelAvailable` -> bool
abstract class FrameScorer {
  Future<List<ScoredFrame>> score(String videoPath);
  Future<List<String>> extract(
    String videoPath,
    List<double> times,
    String prefix,
  );
}

class NativeFrameScorer implements FrameScorer {
  static const _channel = MethodChannel('clear_roads/frames');

  @override
  Future<List<ScoredFrame>> score(String videoPath) async {
    final list = await _channel.invokeListMethod<dynamic>('score', {
      'path': videoPath,
      'fps': 2.0,
    });
    return [for (final m in list ?? const []) ScoredFrame.fromMap(m as Map)];
  }

  @override
  Future<List<String>> extract(
    String videoPath,
    List<double> times,
    String prefix,
  ) async {
    final list = await _channel.invokeListMethod<dynamic>('extract', {
      'path': videoPath,
      'times': times,
      'prefix': prefix,
    });
    return [for (final p in list ?? const []) p as String];
  }
}

/// Turns a recorded road video into a short list of candidate frames on the
/// report. Runs on the phone; nothing is uploaded until the user submits.
class RoadVideoService extends ChangeNotifier {
  RoadVideoService(this.store, {FrameScorer? scorer})
    : _scorer = scorer ?? NativeFrameScorer();

  final ReportStore store;
  final FrameScorer _scorer;
  final _running = <String>{};

  bool isAnalyzing(Report r) => _running.contains(r.id);

  /// Where clips and frames live (app documents, excluded from nothing).
  static Future<Directory> mediaDir() async {
    final docs = await getApplicationDocumentsDirectory();
    final d = Directory('${docs.path}/road_videos');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  /// Re-run analyses interrupted by the app being closed.
  Future<void> resumePending() async {
    for (final r in store.all) {
      if (r.hasVideo && r.videoAnalysis == VideoAnalysis.pending) {
        unawaited(analyze(r));
      }
    }
  }

  Future<void> analyze(Report r) async {
    final path = r.videoPath;
    if (path == null || !r.isDraft || _running.contains(r.id)) return;
    _running.add(r.id);
    r.videoAnalysis = VideoAnalysis.pending;
    notifyListeners();
    await store.update(r);
    try {
      final scored = await _scorer.score(path);
      final picks = pickBestFrames(scored);
      final files = await _scorer.extract(path, [
        for (final p in picks) scored[p.index].t,
      ], '${path.replaceAll(RegExp(r'\.\w+$'), '')}_frame');
      r.frames
        ..clear()
        ..addAll([
          for (var k = 0; k < picks.length && k < files.length; k++)
            FrameCandidate(
              path: files[k],
              t: scored[picks[k].index].t,
              hazard: scored[picks[k].index].hazard,
              label: scored[picks[k].index].label,
              confidence: scored[picks[k].index].confidence,
              lowConfidence: picks[k].lowConfidence,
            ),
        ]);
      final suggestion = suggestedHazard(scored, picks);
      if (suggestion != null && r.hazard == HazardType.other) {
        r.hazard = suggestion;
      }
      // Pin the report where the best frame was shot, not where recording
      // started (up to a mile apart at highway speed).
      if (picks.isNotEmpty && !picks.first.lowConfidence) {
        final at = trackPointAt(
          await _readTrack(path),
          scored[picks.first.index].t,
        );
        if (at != null) {
          r.latitude = at.$1;
          r.longitude = at.$2;
        }
      }
      r.videoAnalysis = VideoAnalysis.done;
      r.timeline.add(
        TimelineEvent(
          title: 'Best frames found',
          detail: picks.isEmpty
              ? 'No usable frames in the video'
              : '${picks.length} frame${picks.length == 1 ? '' : 's'} '
                    'from ${scored.length} scanned'
                    '${suggestion == null ? '' : ' · looks like ${suggestion.label.toLowerCase()}'}',
          at: DateTime.now(),
          actor: 'On-device AI',
        ),
      );
    } catch (e) {
      debugPrint('Frame analysis failed: $e');
      r.videoAnalysis = VideoAnalysis.failed;
    } finally {
      _running.remove(r.id);
      notifyListeners();
      await store.update(r);
    }
  }

  Future<List<Map<String, dynamic>>> _readTrack(String videoPath) async {
    final f = File(videoPath.replaceAll(RegExp(r'\.\w+$'), '.track.json'));
    if (!f.existsSync()) return const [];
    try {
      return (jsonDecode(await f.readAsString()) as List)
          .cast<Map<String, dynamic>>();
    } catch (_) {
      return const [];
    }
  }

  /// Position at [t] seconds into the clip, interpolated between GPS fixes.
  static (double, double)? trackPointAt(
    List<Map<String, dynamic>> track,
    double t,
  ) {
    if (track.isEmpty) return null;
    double v(Map<String, dynamic> m, String k) => (m[k] as num).toDouble();
    if (t <= v(track.first, 't')) {
      return (v(track.first, 'lat'), v(track.first, 'lng'));
    }
    for (var i = 1; i < track.length; i++) {
      final a = track[i - 1], b = track[i];
      if (t <= v(b, 't')) {
        final span = v(b, 't') - v(a, 't');
        final k = span <= 0 ? 1.0 : (t - v(a, 't')) / span;
        return (
          v(a, 'lat') + (v(b, 'lat') - v(a, 'lat')) * k,
          v(a, 'lng') + (v(b, 'lng') - v(a, 'lng')) * k,
        );
      }
    }
    return (v(track.last, 'lat'), v(track.last, 'lng'));
  }

  /// Toggle a frame. The first selected frame becomes the report's cover
  /// photo unless the user attached their own.
  Future<void> toggle(Report r, FrameCandidate f) async {
    f.selected = !f.selected;
    final framePaths = r.frames.map((x) => x.path).toSet();
    final ownPhoto = r.photoPath != null && !framePaths.contains(r.photoPath);
    if (!ownPhoto) {
      final sel = r.selectedFrames;
      r.photoPath = sel.isEmpty ? null : sel.first.path;
    }
    notifyListeners();
    await store.update(r);
  }
}
