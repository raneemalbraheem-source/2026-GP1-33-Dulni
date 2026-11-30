import 'dart:async';

import 'package:azure_speech_services/azure_speech_services.dart';
import 'package:flutter/foundation.dart';

import 'azure_recognition_session.dart';
import 'voice_backend_service.dart';

typedef SpeechTextCallback = void Function(String text);
typedef SpeechStatusCallback = void Function(String status);
typedef SpeechErrorCallback = void Function(String message);

class SpeechRecognitionService {
  SpeechRecognitionService._();

  static final SpeechRecognitionService instance =
      SpeechRecognitionService._();

  AzureRecognitionSession? _azure;
  StreamSubscription<TranscriptionState>? _subscription;

  bool _isStarting = false;

  Future<void>? _disposeFuture;

  final String _arabicLocaleId = 'ar-SA';
  final String _englishLocaleId = 'en-US';

  String? get arabicLocaleId => _arabicLocaleId;
  String? get englishLocaleId => _englishLocaleId;

  bool get isListening => _azure?.isListening() ?? false;

  SpeechStatusCallback? _onStatus;
  SpeechErrorCallback? _onError;
  SpeechTextCallback? _activeResultCallback;

  int _lastFinalizedCount = 0;
  String? _lastError;
  String? _latestPartialText;
  bool _useLastPartialOnStop = false;

  // Used to stop the same sentence from being delivered twice
  // (once as a partial fallback, then again as the final result).
  String? _lastDeliveredKey;
  DateTime? _lastDeliveredAt;
  static const Duration _duplicateWindow = Duration(seconds: 5);

  // Stream-driven "notListening" is reported once per session.
  bool _streamStatusReportedStop = false;

  String? _cachedToken;
  String? _cachedRegion;
  DateTime? _tokenExpiry;

  final List<String> _pendingFinalResults = [];
  Timer? _finalResultTimer;
  Timer? _partialResultTimer;

  static const Duration _finalResultDelay =
      Duration(milliseconds: 1600);
  static const Duration _partialResultDelay =
      Duration(milliseconds: 1200);

  Future<bool> initialize({
    SpeechStatusCallback? onStatus,
    SpeechErrorCallback? onError,
  }) async {
    _onStatus = onStatus ?? _onStatus;
    _onError = onError ?? _onError;

    return true;
  }

  Future<Map<String, String>> _getAzureCredentials() async {
    final now = DateTime.now();

    if (_cachedToken != null &&
        _cachedRegion != null &&
        _tokenExpiry != null &&
        now.isBefore(_tokenExpiry!)) {
      return {
        'token': _cachedToken!,
        'region': _cachedRegion!,
      };
    }

    final credentials =
        await VoiceBackendService.instance.getSttToken();

    _cachedToken = credentials['token'] as String;
    _cachedRegion = credentials['region'] as String;

    // Azure tokens are valid for 10 minutes.
    // Refresh slightly early to avoid expiration during recognition.
    _tokenExpiry = now.add(const Duration(minutes: 8));

    return {
      'token': _cachedToken!,
      'region': _cachedRegion!,
    };
  }

  String _normalizeLocale(String? localeId) {
    final locale = (localeId ?? 'ar-SA')
        .replaceAll('_', '-')
        .toLowerCase();

    if (locale.startsWith('en')) {
      return 'en-US';
    }

    return 'ar-SA';
  }

  Future<bool> startListening({
    required SpeechTextCallback onResult,
    SpeechStatusCallback? onStatus,
    SpeechErrorCallback? onError,
    String? localeId,
    bool useLastPartialOnStop = false,
  }) async {
    // A start request is already in progress.
    if (_isStarting) {
      return false;
    }

    _isStarting = true;

    try {
      // A previous session (still running, or ended by the server but not
      // cleaned up) must be released first. Before, a second request while
      // listening silently returned false and the old callback kept
      // receiving the new answers.
      if (_azure != null) {
        await _disposeAzure();
      }

      await initialize(onStatus: onStatus, onError: onError);

      _activeResultCallback = onResult;
      _lastFinalizedCount = 0;
      _lastError = null;
      _latestPartialText = null;
      _useLastPartialOnStop = useLastPartialOnStop;
      _lastDeliveredKey = null;
      _lastDeliveredAt = null;
      _streamStatusReportedStop = false;
      _clearPendingResults();

      final credentials = await _getAzureCredentials();

      final language = _normalizeLocale(localeId);

      final config = AzureSpeechConfig.authorizationToken(
        region: credentials['region']!,
        token: credentials['token']!,
      );

      final azure = AzureRecognitionSession(
        config: config,
        locale: language,
      );

      _azure = azure;

      _subscription = azure.transcription.stream.listen(
        _handleTranscriptionState,
        onError: (error, stackTrace) {
          debugPrint('Azure STT stream error: $error');
          debugPrintStack(stackTrace: stackTrace);

          _lastError = error.toString();

          _onError?.call(
            'Speech recognition connection failed.',
          );
        },
        onDone: () {
          debugPrint('Azure STT stream closed.');
        },
      );

      await azure.startListening();

      if (!azure.isListening()) {
        await _disposeAzure();
        return false;
      }

      _onStatus?.call('listening');
      return true;
    } catch (error, stackTrace) {
      debugPrint('Azure STT start error: $error');
      debugPrintStack(stackTrace: stackTrace);

      _onError?.call(
        'Unable to start speech recognition.',
      );

      await _disposeAzure();
      return false;
    } finally {
      _isStarting = false;
    }
  }

  void _handleTranscriptionState(TranscriptionState state) {
    if (state.error != null && state.error != _lastError) {
      _lastError = state.error;
      debugPrint('Azure STT error: ${state.error}');
      _onError?.call(state.error!);
    }

    final finalized = state.finalizedText;
    final partial = state.intermediateText.trim();

    if (partial.isNotEmpty && partial != _latestPartialText) {
      _latestPartialText = partial;
      debugPrint('Azure STT PARTIAL: "$partial"');
      _partialResultTimer?.cancel();
      _partialResultTimer = Timer(_partialResultDelay, () {
        if (_latestPartialText == partial && _pendingFinalResults.isEmpty) {
          _deliverPartialResult(partial);
        }
      });
    }

    if (finalized.isNotEmpty) {
      _partialResultTimer?.cancel();
      _partialResultTimer = null;
      _latestPartialText = null;
    }

    // Azure may clear finalizedText when a new hypothesis arrives.
    if (finalized.length < _lastFinalizedCount) {
      _lastFinalizedCount = 0;
    }

    if (finalized.length > _lastFinalizedCount) {
      final newResults =
          finalized.skip(_lastFinalizedCount).toList();

      _lastFinalizedCount = finalized.length;

      for (final result in newResults) {
        final text = result.trim();

        if (text.isEmpty) continue;

        debugPrint('Azure STT FINAL: "$text"');
        _queueFinalResult(text);
      }
    }

    if (state.isListening) {
      _streamStatusReportedStop = false;
    } else if (!_isStarting && !_streamStatusReportedStop) {
      // Report the stop once instead of on every transcription update.
      _streamStatusReportedStop = true;
      _onStatus?.call('notListening');
    }
  }

  void _queueFinalResult(String text) {
    _pendingFinalResults.add(text);

    _finalResultTimer?.cancel();
    _finalResultTimer = Timer(
      _finalResultDelay,
      _deliverPendingResults,
    );
  }

  String _duplicateKey(String text) {
    return text.replaceAll(RegExp(r'[\s.,،؛:!?؟]'), '').toLowerCase();
  }

  void _dispatchResult(String text) {
    final key = _duplicateKey(text);
    final now = DateTime.now();

    if (key.isNotEmpty &&
        key == _lastDeliveredKey &&
        _lastDeliveredAt != null &&
        now.difference(_lastDeliveredAt!) < _duplicateWindow) {
      debugPrint('Azure STT duplicate result suppressed: "$text"');
      return;
    }

    _lastDeliveredKey = key;
    _lastDeliveredAt = now;
    _activeResultCallback?.call(text);
  }

  void _deliverPendingResults() {
    _finalResultTimer?.cancel();
    _finalResultTimer = null;

    if (_pendingFinalResults.isEmpty) return;

    final combinedText = _pendingFinalResults.join(' ').trim();

    _pendingFinalResults.clear();

    if (combinedText.isEmpty) return;

    debugPrint('Azure STT COMBINED FINAL: "$combinedText"');

    _dispatchResult(combinedText);
  }

  void _deliverPartialResult(String text) {
    final partial = text.trim();
    if (partial.isEmpty) return;

    _partialResultTimer?.cancel();
    _partialResultTimer = null;
    _latestPartialText = null;
    _clearPendingResults();

    debugPrint('Azure STT PARTIAL FALLBACK: "$partial"');
    _dispatchResult(partial);
  }

  void _clearPendingResults() {
    _finalResultTimer?.cancel();
    _finalResultTimer = null;
    _pendingFinalResults.clear();
  }

  Future<void> stopListening() async {
    final partial = _latestPartialText;
    if (_useLastPartialOnStop &&
        _pendingFinalResults.isEmpty &&
        partial != null &&
        partial.trim().isNotEmpty) {
      _deliverPartialResult(partial);
    }
    await _disposeAzure(flushPendingResults: true);
    _onStatus?.call('notListening');
  }

  Future<void> cancelListening() async {
    await _disposeAzure();
    _onStatus?.call('notListening');
  }

  Future<void> _disposeAzure({
    bool flushPendingResults = false,
  }) {
    // If a cleanup is already running, wait for the same operation.
    if (_disposeFuture != null) {
      return _disposeFuture!;
    }

    final future = _performDispose(
      flushPendingResults: flushPendingResults,
    );

    _disposeFuture = future;

    return future.whenComplete(() {
      _disposeFuture = null;
    });
  }

  Future<void> _performDispose({
    required bool flushPendingResults,
  }) async {
    final subscription = _subscription;
    final azure = _azure;

    if (flushPendingResults) {
      _deliverPendingResults();
    } else {
      _clearPendingResults();
    }

    _subscription = null;
    _azure = null;
    _activeResultCallback = null;
    _lastFinalizedCount = 0;
    _partialResultTimer?.cancel();
    _partialResultTimer = null;
    _latestPartialText = null;
    _useLastPartialOnStop = false;

    try {
      await subscription?.cancel();
    } catch (error, stackTrace) {
      debugPrint('Azure STT subscription cancel error: $error');
      debugPrintStack(stackTrace: stackTrace);
    }

    if (azure != null) {
      try {
        await azure.dispose();
      } catch (error, stackTrace) {
        debugPrint('Azure STT dispose error: $error');
        debugPrintStack(stackTrace: stackTrace);
      }
    }
  }
}