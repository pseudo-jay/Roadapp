import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/hazard.dart';
import '../models/report.dart';
import '../services/driving_monitor.dart';
import '../services/location_service.dart';
import '../services/report_store.dart';
import '../services/road_video_service.dart';
import '../services/voice_service.dart';

/// "Hey Siri, record the road in RoadResolve": records one minute of video
/// through the windshield with no taps needed, then saves it as a draft.
/// The on-device model picks the best hazard frames afterwards; the driver
/// chooses which to send once parked.
class RoadVideoScreen extends StatefulWidget {
  const RoadVideoScreen({super.key, this.hazard});

  final HazardType? hazard;

  static const clipLength = Duration(minutes: 1);

  static Future<void> open(BuildContext context, {HazardType? hazard}) {
    return Navigator.of(context).push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => RoadVideoScreen(hazard: hazard),
      ),
    );
  }

  @override
  State<RoadVideoScreen> createState() => _RoadVideoScreenState();
}

enum _Phase { starting, recording, saving, failed }

class _RoadVideoScreenState extends State<RoadVideoScreen> {
  CameraController? _camera;
  _Phase _phase = _Phase.starting;
  String? _error;
  DateTime? _startedAt;
  Timer? _ticker;
  StreamSubscription<Position>? _gps;
  final _track = <Map<String, num>>[];
  bool _startedWhileDriving = false;

  @override
  void initState() {
    super.initState();
    WakelockPlus.enable();
    _start();
  }

  Future<void> _start() async {
    final voice = context.read<VoiceService>();
    final driving = context.read<DrivingMonitor>();
    _startedWhileDriving = driving.isDriving;
    try {
      final cams = await availableCameras();
      final back = cams.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cams.first,
      );
      final cam = CameraController(
        back,
        ResolutionPreset.high, // 1080p: sharp frames, modest file size.
        enableAudio: false, // No cabin audio is ever recorded.
      );
      await cam.initialize();
      if (!mounted) {
        await cam.dispose();
        return;
      }
      _camera = cam;
      await cam.startVideoRecording();
      _startedAt = DateTime.now();
      _gps = driving.positions.listen(_addFix);
      final fix = driving.lastPosition;
      if (fix != null) _addFix(fix);
      setState(() => _phase = _Phase.recording);
      _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (!mounted) return;
        if (_elapsed >= RoadVideoScreen.clipLength) {
          _finish();
        } else {
          setState(() {});
        }
      });
      unawaited(voice.speak('Recording the road for one minute.'));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.failed;
        _error = e is CameraException && e.code.contains('Access')
            ? 'Camera access is off. Turn it on in Settings › RoadResolve.'
            : 'Could not start the camera.';
      });
      unawaited(voice.speak('Sorry, I could not start the camera.'));
    }
  }

  void _addFix(Position p) {
    final start = _startedAt;
    if (start == null) return;
    _track.add({
      't': DateTime.now().difference(start).inMilliseconds / 1000,
      'lat': p.latitude,
      'lng': p.longitude,
    });
  }

  Duration get _elapsed => _startedAt == null
      ? Duration.zero
      : DateTime.now().difference(_startedAt!);

  Future<void> _finish() async {
    if (_phase != _Phase.recording) return;
    // Claim the finish before any await so the timer and the Stop button
    // can't both save the clip.
    setState(() => _phase = _Phase.saving);
    _ticker?.cancel();
    final store = context.read<ReportStore>();
    final videos = context.read<RoadVideoService>();
    final voice = context.read<VoiceService>();
    final driving = context.read<DrivingMonitor>();
    await _gps?.cancel();
    try {
      final file = await _camera!.stopVideoRecording();
      final dir = await RoadVideoService.mediaDir();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final dest = '${dir.path}/clip_$stamp.mp4';
      await File(file.path)
          .rename(dest)
          .catchError((_) => File(file.path).copy(dest));
      await File('${dir.path}/clip_$stamp.track.json')
          .writeAsString(jsonEncode(_track));

      final pos = await LocationService.currentPosition(
        recent: driving.lastPosition,
      );
      final first = _track.isNotEmpty ? _track.first : null;
      final report = await store.createDraft(
        hazard: widget.hazard ?? HazardType.other,
        description: 'Road video, ${_elapsed.inSeconds} s',
        latitude: first?['lat']?.toDouble() ?? pos?.latitude,
        longitude: first?['lng']?.toDouble() ?? pos?.longitude,
        source: ReportSource.video,
        whileDriving: _startedWhileDriving || driving.isDriving,
      );
      report.videoPath = dest;
      await store.update(report);
      if (report.hasLocation) {
        unawaited(
          LocationService.describe(report.latitude!, report.longitude!).then((
            p,
          ) {
            report.road ??= p.road;
            report.locality ??= p.locality;
            store.update(report);
          }),
        );
      }
      unawaited(videos.analyze(report));
      await voice.speak(
        'Saved. I will pick the best frames. Choose which ones to send once you have stopped.',
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.failed;
        _error = 'The video could not be saved.';
      });
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _gps?.cancel();
    final cam = _camera;
    if (cam != null && cam.value.isRecordingVideo) {
      // Closed early (back gesture): keep what was recorded.
      cam.stopVideoRecording().then((_) => cam.dispose()).catchError((_) {
        cam.dispose();
      });
    } else {
      cam?.dispose();
    }
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cam = _camera;
    final left = RoadVideoScreen.clipLength - _elapsed;
    final secs = left.inSeconds.clamp(0, 60);
    final progress =
        (_elapsed.inMilliseconds / RoadVideoScreen.clipLength.inMilliseconds)
            .clamp(0.0, 1.0);
    return PopScope(
      canPop: _phase != _Phase.recording,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _phase == _Phase.recording) _finish();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (cam != null && cam.value.isInitialized)
              Center(
                child: AspectRatio(
                  aspectRatio: 1 / cam.value.aspectRatio,
                  child: CameraPreview(cam),
                ),
              ),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    _StatusChip(phase: _phase, seconds: secs),
                    const Spacer(),
                    if (_phase == _Phase.failed) ...[
                      Text(
                        _error ?? 'Something went wrong.',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 20),
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(),
                        style: FilledButton.styleFrom(
                          minimumSize: const Size.fromHeight(64),
                        ),
                        child: const Text('Close'),
                      ),
                    ] else ...[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: LinearProgressIndicator(
                          value: _phase == _Phase.recording ? progress : null,
                          minHeight: 10,
                          backgroundColor: Colors.white24,
                          color: Colors.redAccent,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _phase == _Phase.saving
                            ? 'Saving…'
                            : 'Keep your eyes on the road. It stops by itself.',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                        ),
                      ),
                      const SizedBox(height: 16),
                      // One huge target: tapping anywhere near it stops early.
                      FilledButton.icon(
                        onPressed: _phase == _Phase.recording ? _finish : null,
                        icon: const Icon(Icons.stop_rounded, size: 34),
                        label: const Text('Stop now'),
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.black,
                          minimumSize: const Size.fromHeight(76),
                          textStyle: const TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.phase, required this.seconds});
  final _Phase phase;
  final int seconds;

  @override
  Widget build(BuildContext context) {
    final recording = phase == _Phase.recording;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: recording ? Colors.red : Colors.black54,
        borderRadius: BorderRadius.circular(40),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            recording ? Icons.fiber_manual_record : Icons.videocam_rounded,
            color: Colors.white,
            size: 20,
          ),
          const SizedBox(width: 8),
          Text(
            switch (phase) {
              _Phase.starting => 'Starting camera',
              _Phase.recording =>
                'REC  0:${seconds.toString().padLeft(2, '0')}',
              _Phase.saving => 'Saved',
              _Phase.failed => 'Camera unavailable',
            },
            style: const TextStyle(
              color: Colors.white,
              fontSize: 22,
              fontWeight: FontWeight.w700,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}
