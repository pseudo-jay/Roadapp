import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

/// Thin wrapper around on-device speech recognition + text-to-speech that
/// exposes a simple "say something, then listen for an answer" API.
class VoiceService extends ChangeNotifier {
  final SpeechToText _stt = SpeechToText();
  final FlutterTts _tts = FlutterTts();

  bool _sttReady = false;
  bool _ttsReady = false;
  bool _listening = false;
  bool _speaking = false;
  double _level = 0;
  String _partial = '';
  Completer<String?>? _pending;

  int _conversations = 0;

  bool get available => _sttReady;

  /// True while a report conversation owns the mic, so hazard alerts stay
  /// silent instead of talking over it.
  bool get inConversation => _conversations > 0;
  void beginConversation() => _conversations++;
  void endConversation() {
    if (_conversations > 0) _conversations--;
  }

  bool get isListening => _listening;
  bool get isSpeaking => _speaking;
  String get partial => _partial;

  /// Normalised 0..1 microphone level for the animated orb.
  double get level => _level;

  /// Sets up both speech output and recognition. Recognition may show a
  /// permission prompt, so call this from the foreground.
  Future<bool> init() async {
    await _initTts();
    if (!_sttReady) {
      try {
        _sttReady = await _stt.initialize(
          onStatus: _onStatus,
          onError: (_) => _finish(_partial.isEmpty ? null : _partial),
        );
      } catch (_) {
        _sttReady = false;
      }
    }
    notifyListeners();
    return _sttReady;
  }

  /// Speech output only: no microphone or permission prompt, so it is safe
  /// from the background (hazard alerts with the phone locked).
  Future<void> _initTts() async {
    if (!_ttsReady) {
      try {
        // The synthesizer uses the app's audio session, which speak()
        // activates for each prompt and releases afterwards.
        await _tts.awaitSpeakCompletion(true);
        await _tts.setVolume(1.0);
        await _tts.setSpeechRate(0.5);
        await _tts.setLanguage('en-US');
        _tts.setStartHandler(() => _setSpeaking(true));
        _tts.setCompletionHandler(() => _setSpeaking(false));
        _tts.setCancelHandler(() => _setSpeaking(false));
        _tts.setErrorHandler((_) => _setSpeaking(false));
        _ttsReady = true;
      } catch (_) {
        _ttsReady = false;
      }
    }
  }

  // Speak at full media volume. The `playback` category matters: with
  // `playAndRecord`, iOS sends speech over the Bluetooth hands-free (phone
  // call) channel in a car, and through the quiet "measurement" mode the
  // speech recogniser leaves behind on the phone, so prompts come out very
  // low. Playback goes over A2DP / CarPlay / the loudspeaker like music,
  // and `voicePrompt` makes CarPlay treat it as a navigation prompt. The
  // recogniser switches to `playAndRecord` itself only while listening.
  //
  // The session is activated natively before every prompt
  // (VoicePromptSession in ios/Runner/ClearRoadsNative.swift). Relying on
  // the TTS engine to activate it fails in the background, which is where
  // hazard alerts are spoken.
  static const _audio = MethodChannel('clear_roads/audio');

  Future<void> _configureAudio() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      if (await _audio.invokeMethod<bool>('beginPrompt') == true) return;
    } on MissingPluginException {
      // Fall through to the plugin's own session handling.
    } on PlatformException {
      // Same.
    }
    await _tts.setIosAudioCategory(
      IosTextToSpeechAudioCategory.playback,
      const [
        IosTextToSpeechAudioCategoryOptions.duckOthers,
        IosTextToSpeechAudioCategoryOptions
            .interruptSpokenAudioAndMixWithOthers,
      ],
      IosTextToSpeechAudioMode.voicePrompt,
    );
  }

  void _setSpeaking(bool v) {
    _speaking = v;
    notifyListeners();
  }

  Future<void> speak(String text) async {
    await _initTts();
    if (!_ttsReady) return;
    await stopListening();
    try {
      // The recogniser may have switched the audio session; restore ours.
      await _configureAudio();
      _setSpeaking(true);
      await _tts.speak(text);
    } catch (_) {
      // Speech is a convenience; never block the flow on it.
    } finally {
      _setSpeaking(false);
      if (!_listening) unawaited(_endPrompt());
    }
  }

  Future<void> _endPrompt() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      await _audio.invokeMethod<void>('endPrompt');
    } on MissingPluginException {
      // Not on iOS.
    } on PlatformException {
      // Ignore.
    }
  }

  /// Listen for one utterance. Resolves with the final transcript, or null
  /// on silence / error / cancel.
  Future<String?> listen({
    Duration listenFor = const Duration(seconds: 12),
    Duration pauseFor = const Duration(seconds: 2, milliseconds: 500),
  }) async {
    if (!_sttReady) return null;
    await stopListening();
    _partial = '';
    _level = 0;
    final completer = _pending = Completer<String?>();
    try {
      await _stt.listen(
        onResult: _onResult,
        onSoundLevelChange: (db) {
          // iOS reports roughly -50..10 dB.
          _level = ((db + 50) / 60).clamp(0.0, 1.0);
          notifyListeners();
        },
        listenOptions: SpeechListenOptions(
          listenFor: listenFor,
          pauseFor: pauseFor,
          partialResults: true,
          cancelOnError: true,
          listenMode: ListenMode.confirmation,
          onDevice: false,
          autoPunctuation: true,
        ),
      );
      _listening = true;
      notifyListeners();
    } catch (_) {
      _finish(null);
    }
    return completer.future.timeout(
      listenFor + const Duration(seconds: 3),
      onTimeout: () {
        final text = _partial.isEmpty ? null : _partial;
        _finish(text);
        return text;
      },
    );
  }

  void _onResult(SpeechRecognitionResult r) {
    _partial = r.recognizedWords;
    notifyListeners();
    if (r.finalResult) _finish(_partial.isEmpty ? null : _partial);
  }

  void _onStatus(String status) {
    if (status == SpeechToText.doneStatus ||
        status == SpeechToText.notListeningStatus) {
      // Give the final result callback a moment to arrive first.
      Future.delayed(const Duration(milliseconds: 400), () {
        _finish(_partial.isEmpty ? null : _partial);
      });
    }
  }

  void _finish(String? text) {
    _listening = false;
    _level = 0;
    final p = _pending;
    _pending = null;
    if (p != null && !p.isCompleted) p.complete(text);
    notifyListeners();
  }

  /// Stop listening; any pending [listen] resolves with null.
  Future<void> stopListening() async {
    if (_pending != null) _finish(null);
    if (_stt.isListening) {
      try {
        await _stt.cancel();
      } catch (_) {}
    }
  }

  Future<void> stopAll() async {
    await stopListening();
    try {
      await _tts.stop();
    } catch (_) {}
    _setSpeaking(false);
  }

  @override
  void dispose() {
    stopAll();
    super.dispose();
  }
}
