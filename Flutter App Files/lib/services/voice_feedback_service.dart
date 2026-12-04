
import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import 'voice_backend_service.dart';
import 'voice_preferences_service.dart';

class VoiceFeedbackService {
  VoiceFeedbackService._();

  static final VoiceFeedbackService instance =
      VoiceFeedbackService._();

  final AudioPlayer _player = AudioPlayer();

  StreamSubscription<void>? _completionSubscription;

  bool _initialized = false;
  Future<void>? _initializing;
  bool _isSpeaking = false;
  bool _disposed = false;
  String? _preferencesOwner;
  Future<void>? _pendingPreferences;
  int _preferencesRevision = 0;

  String _voicePersona = 'sara';
  double _speechRate = 1.0;

  int _generationId = 0;

  Completer<void>? _playbackCompleter;

  String get voicePersona => _voicePersona;
  bool get isSpeaking => _isSpeaking;

  Future<void> initialize({
    double speechRate = 1.0,
  }) {
    if (_initialized) return Future<void>.value();
    return _initializing ??= _initialize().whenComplete(() {
      _initializing = null;
    });
  }

  Future<void> _initialize() async {
    _disposed = false;

    await _player.setReleaseMode(ReleaseMode.stop);

    _completionSubscription =
        _player.onPlayerComplete.listen((_) {
      _isSpeaking = false;

      final completer = _playbackCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.complete();
      }

      _playbackCompleter = null;
    });

    _initialized = true;
  }

  Future<void> _useCurrentAccount() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (_preferencesOwner != uid) {
      _preferencesOwner = uid;
      final revision = ++_preferencesRevision;
      _voicePersona = 'sara';
      _speechRate = 1.0;
      _pendingPreferences = uid == null ? null : _loadAccountPreferences(revision);
    }
    await _pendingPreferences;
  }

  Future<void> _loadAccountPreferences(int revision) async {
    try {
      final saved = await VoicePreferencesService().load();
      if (revision != _preferencesRevision) return;
      // A stored value outside the supported range must not silence all
      // guidance (speak() throws on it), so correct it here.
      final persona = saved.voicePersona;
      _voicePersona =
          (persona == 'sara' || persona == 'abdulaziz') ? persona : 'sara';
      final rate = saved.speechRate;
      _speechRate = rate.isNaN ? 1.0 : rate.clamp(0.3, 1.0).toDouble();
    } catch (error) {
      debugPrint('Voice preferences unavailable: $error');
    }
  }

  void setVoicePersona(String persona) {
    if (persona != 'sara' && persona != 'abdulaziz') {
      throw ArgumentError('Unsupported voice persona.');
    }

    _voicePersona = persona;
  }

  Future<void> applyPreferences({
    required String voicePersona,
    required double speechRate,
  }) async {
    if (!speechRate.isFinite || speechRate < 0.3 || speechRate > 1.0) {
      throw ArgumentError.value(speechRate, 'speechRate');
    }
    setVoicePersona(voicePersona);
    _speechRate = speechRate;
    _preferencesOwner = FirebaseAuth.instance.currentUser?.uid;
    _preferencesRevision++;
    _pendingPreferences = null;
  }

  Future<void> speak(
    String message, {
    String? voicePersona,
    double? speechRate,
  }) async {
    if (message.trim().isEmpty || _disposed) return;

    final requestId = ++_generationId;
    if (!_initialized) await initialize();
    await _useCurrentAccount();
    if (_disposed || requestId != _generationId) return;

    final selectedPersona = voicePersona ?? _voicePersona;
    final selectedRate = speechRate ?? _speechRate;
    if (selectedPersona != 'sara' && selectedPersona != 'abdulaziz') {
      throw ArgumentError.value(selectedPersona, 'voicePersona');
    }
    if (selectedRate < 0.3 || selectedRate > 1.0) {
      throw ArgumentError.value(selectedRate, 'speechRate');
    }

    await _stopPlaybackOnly();
    if (_disposed || requestId != _generationId) return;

    try {
      final audioBytes =
          await VoiceBackendService.instance.generateSpeech(
        text: message.trim(),
        voicePersona: selectedPersona,
      );

      // Ignore a response belonging to an old or cancelled request.
      if (_disposed || requestId != _generationId) return;

      if (audioBytes.isEmpty) {
        throw Exception('Empty audio response.');
      }

      final completer = Completer<void>();
      _playbackCompleter = completer;

      _isSpeaking = true;

      await _player.setPlaybackRate(selectedRate);
      if (_disposed || requestId != _generationId) return;

      await _player.play(
        BytesSource(audioBytes),
      );

      // The player may have completed or been stopped already.
      if (requestId != _generationId || _disposed) {
        if (!completer.isCompleted) {
          completer.complete();
        }
      }

      // Safety net: never freeze the voice flow if the player does not
      // report completion.
      await completer.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          debugPrint('TTS playback wait timed out.');
        },
      );
    } catch (error, stackTrace) {
      if (requestId == _generationId && !_disposed) {
        _isSpeaking = false;

        debugPrint('HUMAIN TTS error: $error');
        debugPrintStack(stackTrace: stackTrace);

        rethrow;
      }
    } finally {
      if (requestId == _generationId) {
        _isSpeaking = false;
        _playbackCompleter = null;
      }
    }
  }

  Future<void> _stopPlaybackOnly() async {
    final completer = _playbackCompleter;

    _playbackCompleter = null;
    _isSpeaking = false;

    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }

    if (_initialized) {
      await _player.stop();
    }
  }

  Future<void> stop() async {
    // Invalidate pending HTTP responses as well as current playback.
    _generationId++;

    await _stopPlaybackOnly();
  }

  Future<void> dispose() async {
    if (_disposed) return;

    _disposed = true;
    _generationId++;

    await _stopPlaybackOnly();

    await _completionSubscription?.cancel();
    _completionSubscription = null;

    await _player.dispose();

    _initialized = false;
  }
}
