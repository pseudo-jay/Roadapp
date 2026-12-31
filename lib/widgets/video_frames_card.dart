import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/report.dart';
import '../models/video_frames.dart';
import '../services/road_video_service.dart';
import '../theme.dart';

/// "Best frames from your video": the frames the on-device model picked out
/// of a Siri road recording. The driver taps the ones to send with the
/// report. Choosing is locked while driving, like every other edit.
class VideoFramesCard extends StatelessWidget {
  const VideoFramesCard({
    super.key,
    required this.report,
    required this.locked,
  });

  final Report report;
  final bool locked;

  @override
  Widget build(BuildContext context) {
    final videos = context.watch<RoadVideoService>();
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final analyzing =
        videos.isAnalyzing(report) ||
        report.videoAnalysis == VideoAnalysis.pending;
    final editable = report.isDraft;
    final frames = editable ? report.frames : report.selectedFrames;
    final selected = report.selectedFrames.length;

    Widget body;
    if (analyzing) {
      body = const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 22,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            SizedBox(width: 14),
            Expanded(child: Text('Scanning your video for the hazard…')),
          ],
        ),
      );
    } else if (report.videoAnalysis == VideoAnalysis.failed) {
      body = Row(
        children: [
          const Expanded(child: Text('The video could not be scanned.')),
          TextButton(
            onPressed: () => videos.analyze(report),
            child: const Text('Try again'),
          ),
        ],
      );
    } else if (frames.isEmpty) {
      body = Text(
        editable
            ? 'No clear frames were found in this video.'
            : 'No frames were sent with this report.',
        style: TextStyle(color: muted),
      );
    } else {
      body = GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        padding: EdgeInsets.zero,
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 4 / 3,
        ),
        itemCount: frames.length,
        itemBuilder: (context, i) => _FrameTile(
          frame: frames[i],
          rank: i,
          showCheck: editable,
          onTap: !editable
              ? () => _preview(context, frames[i])
              : locked
              ? () => ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Pull over to choose which frames to send.'),
                  ),
                )
              : () => videos.toggle(report, frames[i]),
          onLongPress: () => _preview(context, frames[i]),
        ),
      );
    }

    final lowConfidence =
        frames.isNotEmpty && frames.every((f) => f.lowConfidence);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.auto_awesome_rounded, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    editable ? 'Best frames from your video' : 'Frames sent',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (editable && frames.isNotEmpty)
                  Text(
                    '$selected selected',
                    style: theme.textTheme.labelLarge?.copyWith(color: muted),
                  ),
              ],
            ),
            if (editable && !analyzing && frames.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                lowConfidence
                    ? 'The model was not sure it saw a hazard. These are the sharpest frames.'
                    : locked
                    ? 'Found on your phone. You can choose once you have stopped.'
                    : 'Tap the frames to send with your report. Hold to enlarge.',
                style: theme.textTheme.bodySmall?.copyWith(color: muted),
              ),
            ],
            const SizedBox(height: 12),
            body,
          ],
        ),
      ),
    );
  }

  void _preview(BuildContext context, FrameCandidate f) {
    showDialog<void>(
      context: context,
      builder: (c) => Dialog(
        clipBehavior: Clip.antiAlias,
        insetPadding: const EdgeInsets.all(12),
        child: Stack(
          children: [
            InteractiveViewer(child: Image.file(File(f.path))),
            Positioned(
              right: 4,
              top: 4,
              child: IconButton.filledTonal(
                onPressed: () => Navigator.pop(c),
                icon: const Icon(Icons.close_rounded),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FrameTile extends StatelessWidget {
  const _FrameTile({
    required this.frame,
    required this.rank,
    required this.showCheck,
    required this.onTap,
    required this.onLongPress,
  });

  final FrameCandidate frame;
  final int rank;
  final bool showCheck;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final type = frame.hazardType;
    final scheme = Theme.of(context).colorScheme;
    final exists = File(frame.path).existsSync();
    final label = frame.lowConfidence || type == null
        ? frame.timeLabel
        : '${type.label} · ${(frame.confidence * 100).round()}%';
    return Semantics(
      button: true,
      selected: frame.selected,
      label: 'Frame at ${frame.timeLabel}, $label',
      child: GestureDetector(
        onTap: onTap,
        onLongPress: onLongPress,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: frame.selected ? scheme.primary : Colors.transparent,
              width: 3,
            ),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(11),
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (exists)
                  Image.file(
                    File(frame.path),
                    fit: BoxFit.cover,
                    cacheWidth: 480,
                  )
                else
                  ColoredBox(color: scheme.surfaceContainerHighest),
                if (frame.selected)
                  ColoredBox(color: scheme.primary.withValues(alpha: 0.12)),
                Positioned(
                  left: 6,
                  bottom: 6,
                  right: 40,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                if (rank == 0 && !frame.lowConfidence)
                  Positioned(
                    left: 6,
                    top: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.amberSoft,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Text(
                        'Best',
                        style: TextStyle(
                          color: AppColors.amberText,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                if (showCheck)
                  Positioned(
                    right: 6,
                    bottom: 6,
                    child: Icon(
                      frame.selected
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      color: frame.selected ? scheme.primary : Colors.white,
                      size: 28,
                      shadows: const [Shadow(blurRadius: 6)],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
