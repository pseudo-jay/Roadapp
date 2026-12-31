import 'dart:math' as math;

import 'hazard.dart';

/// Classes the on-device frame scorer predicts, in model output order.
/// Must match `CLASSES` in ml/fetch_data.py.
const scorerClasses = [
  'clear_road',
  'snow_ice',
  'animal',
  'fallen_tree',
  'pothole',
  'debris',
];

HazardType? hazardForScorerLabel(String label) => switch (label) {
  'animal' => HazardType.deadAnimal,
  'fallen_tree' => HazardType.fallenTree,
  'snow_ice' => HazardType.snowIce,
  'pothole' => HazardType.pothole,
  'debris' => HazardType.debris,
  _ => null,
};

/// One sampled video frame as scored on the device.
class ScoredFrame {
  ScoredFrame({
    required this.t,
    required this.probs,
    required this.sharpness,
    required this.embedding,
  });

  factory ScoredFrame.fromMap(Map<dynamic, dynamic> m) => ScoredFrame(
    t: (m['t'] as num).toDouble(),
    probs: (m['probs'] as List).map((e) => (e as num).toDouble()).toList(),
    sharpness: (m['sharpness'] as num).toDouble(),
    embedding: (m['embedding'] as List? ?? const [])
        .map((e) => (e as num).toDouble())
        .toList(),
  );

  /// Seconds from the start of the clip.
  final double t;
  final List<double> probs;
  final double sharpness;
  final List<double> embedding;

  /// Probability that something other than a clear road is in view.
  double get hazard => 1 - probs[0];

  /// Most likely hazard class (never clear_road).
  int get hazardClass {
    var best = 1;
    for (var i = 2; i < probs.length; i++) {
      if (probs[i] > probs[best]) best = i;
    }
    return best;
  }

  String get label => scorerClasses[hazardClass];
  double get confidence => probs[hazardClass];
}

/// A frame offered to the user, saved as a JPEG next to the report.
class FrameCandidate {
  FrameCandidate({
    required this.path,
    required this.t,
    required this.hazard,
    required this.label,
    required this.confidence,
    this.lowConfidence = false,
    this.selected = false,
  });

  factory FrameCandidate.fromJson(Map<String, dynamic> j) => FrameCandidate(
    path: j['path'] as String,
    t: (j['t'] as num).toDouble(),
    hazard: (j['hazard'] as num).toDouble(),
    label: j['label'] as String,
    confidence: (j['confidence'] as num).toDouble(),
    lowConfidence: j['lowConfidence'] as bool? ?? false,
    selected: j['selected'] as bool? ?? false,
  );

  final String path;
  final double t;
  final double hazard;
  final String label;
  final double confidence;
  final bool lowConfidence;
  bool selected;

  HazardType? get hazardType => hazardForScorerLabel(label);

  String get timeLabel {
    final s = t.round();
    return '0:${s.toString().padLeft(2, '0')}';
  }

  Map<String, dynamic> toJson() => {
    'path': path,
    't': t,
    'hazard': hazard,
    'label': label,
    'confidence': confidence,
    'lowConfidence': lowConfidence,
    'selected': selected,
  };
}

/// Where a recorded clip is in its analysis.
enum VideoAnalysis {
  none,
  pending,
  done,
  failed;

  static VideoAnalysis fromName(String? n) =>
      values.firstWhere((v) => v.name == n, orElse: () => none);
}

/// Picking rules. Kept identical to ml/frame_picker.py.
class FramePickerRules {
  static const minGapSeconds = 2.0;
  static const maxSimilarity = 0.92;
  static const maxPicks = 8;

  /// Calibrated on validation so at most 10% of clear-road frames pass
  /// (ml/results/metrics.json, `hazard_threshold`). Update after retraining.
  static const hazardThreshold = 0.78;
  static const fallbackPicks = 3;
}

class FramePick {
  const FramePick(this.index, this.quality, {this.lowConfidence = false});
  final int index;
  final double quality;
  final bool lowConfidence;
}

double _dot(List<double> a, List<double> b) {
  if (a.isEmpty || b.isEmpty || a.length != b.length) return 0;
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += a[i] * b[i];
  }
  return s;
}

/// Choose the best hazard frames, best first.
///
/// quality = hazard x (0.6 + 0.4 x sharpness rank). Frames closer than
/// [FramePickerRules.minGapSeconds] or nearly identical (cosine above
/// [FramePickerRules.maxSimilarity]) to an already picked frame are skipped.
/// If no frame reaches [FramePickerRules.hazardThreshold], the best few are
/// still returned, marked low-confidence, so the driver can decide.
List<FramePick> pickBestFrames(List<ScoredFrame> frames) {
  if (frames.isEmpty) return const [];
  final n = frames.length;
  // Sharpness rank in 0..1 within this video; equal values share a rank.
  final rank = List.filled(n, 1.0);
  if (n > 1) {
    for (var i = 0; i < n; i++) {
      var less = 0, equal = 0;
      for (final f in frames) {
        if (f.sharpness < frames[i].sharpness) less++;
        if (f.sharpness == frames[i].sharpness) equal++;
      }
      rank[i] = (less + (equal - 1) / 2) / (n - 1);
    }
  }
  final quality = [
    for (var i = 0; i < n; i++) frames[i].hazard * (0.6 + 0.4 * rank[i]),
  ];
  final order = List.generate(n, (i) => i)
    ..sort((a, b) => quality[b].compareTo(quality[a]));

  List<int> greedy(Iterable<int> candidates, int limit) {
    final chosen = <int>[];
    for (final i in candidates) {
      final tooClose = chosen.any(
        (j) =>
            (frames[i].t - frames[j].t).abs() < FramePickerRules.minGapSeconds,
      );
      if (tooClose) continue;
      final duplicate = chosen.any(
        (j) =>
            _dot(frames[i].embedding, frames[j].embedding) >
            FramePickerRules.maxSimilarity,
      );
      if (duplicate) continue;
      chosen.add(i);
      if (chosen.length == limit) break;
    }
    return chosen;
  }

  final confident = greedy(
    order.where((i) => frames[i].hazard >= FramePickerRules.hazardThreshold),
    FramePickerRules.maxPicks,
  );
  if (confident.isNotEmpty) {
    return [for (final i in confident) FramePick(i, quality[i])];
  }
  return [
    for (final i in greedy(order, FramePickerRules.fallbackPicks))
      FramePick(i, quality[i], lowConfidence: true),
  ];
}

/// Most common hazard among the picks, weighted by quality.
HazardType? suggestedHazard(List<ScoredFrame> frames, List<FramePick> picks) {
  final votes = <String, double>{};
  for (final p in picks) {
    if (p.lowConfidence) continue;
    final f = frames[p.index];
    votes[f.label] = (votes[f.label] ?? 0) + p.quality;
  }
  if (votes.isEmpty) return null;
  final best = votes.entries.reduce((a, b) => a.value >= b.value ? a : b);
  return hazardForScorerLabel(best.key);
}

/// Normalise a vector (used by tests and the fallback scorer).
List<double> l2normalize(List<double> v) {
  final n = math.sqrt(v.fold<double>(0, (s, x) => s + x * x));
  return n == 0 ? v : [for (final x in v) x / n];
}
