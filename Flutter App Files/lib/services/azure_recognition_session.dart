import 'dart:async';

import 'package:azure_speech_services/azure_speech_services.dart';
// Version 1.0.7 exposes the frame writer only through its STT implementation.
// ignore: implementation_imports
import 'package:azure_speech_services/src/common/azure_speech_service_base.dart'
    show ParsedFrame;
// ignore: implementation_imports
import 'package:azure_speech_services/src/services/microphone_service.dart';
// ignore: implementation_imports
import 'package:azure_speech_services/src/stt/azure_stt_service.dart';
import 'package:flutter/foundation.dart';

class AzureRecognitionSession extends AzureSttService {
  final String _locale;
  final TranscriptionCubit transcription;
  final _turnEnded = Completer<void>();
  int _samplesMeasured = 0;
  int _peak = 0;

  AzureRecognitionSession({
    required AzureSpeechConfig config,
    required String locale,
  }) : this._(config, locale, TranscriptionCubit());

  AzureRecognitionSession._(
    AzureSpeechConfig config,
    this._locale,
    this.transcription,
  ) : super(
        config: config,
        sttConfig: SpeechToTextConfig(
          languages: [_locale],
          textClearTimeout: const Duration(seconds: 15),
        ),
        cubit: transcription,
        micService: MicrophoneService(),
        debug: true,
      );

  @override
  ParsedFrame parseTextFrame(String raw) {
    final frame = super.parseTextFrame(raw);
    if (frame.headers['Path'] == 'turn.end' && !_turnEnded.isCompleted) {
      _turnEnded.complete();
      transcription.setListening(false);
    }
    return frame;
  }

  Future<void> finishInput() async {
    if (!isListening() || !isSessionActive) return;
    // Stopping the PCM stream sends end-of-stream. Azure may return the last
    // phrase only after this, so keep the socket open for its reply.
    await micService.stop();
    await _turnEnded.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
  }

  @override
  void sendBinaryAudio(String requestId, Uint8List bytes) {
    super.sendBinaryAudio(requestId, bytes);
    if (!kDebugMode || bytes.isEmpty) return;

    // Measure the mono PCM16 samples that actually went into the Azure frame.
    final samples = ByteData.sublistView(bytes);
    for (var offset = 0; offset + 1 < bytes.length; offset += 2) {
      final magnitude = samples.getInt16(offset, Endian.little).abs();
      if (magnitude > _peak) _peak = magnitude;
    }
    _samplesMeasured += bytes.length ~/ 2;
    if (_samplesMeasured >= 16000) {
      debugPrint('Dulni mic ($_locale): peak $_peak / 32768');
      _samplesMeasured = 0;
      _peak = 0;
    }
  }

  @override
  void sendTextFrame(
    String path,
    String requestId,
    Map<String, Object?> payload,
  ) {
    // The v2 endpoint also reads the fixed recognition language from speech.context.
    final detection = payload['phraseDetection'];
    if (path == 'speech.context' && detection is Map<String, Object?>) {
      payload['phraseDetection'] = {...detection, 'language': _locale};
      if (kDebugMode) debugPrint('Speech recognition language: $_locale');
    }
    super.sendTextFrame(path, requestId, payload);
  }

  Future<void> dispose() async {
    try {
      await stopListening();
    } finally {
      try {
        await micService.dispose();
      } finally {
        await transcription.close();
      }
    }
  }
}
