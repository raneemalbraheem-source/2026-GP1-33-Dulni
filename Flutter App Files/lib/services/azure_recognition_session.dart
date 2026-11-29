import 'package:azure_speech_services/azure_speech_services.dart';
// Version 1.0.7 exposes the frame writer only through its STT implementation.
// ignore: implementation_imports
import 'package:azure_speech_services/src/services/microphone_service.dart';
// ignore: implementation_imports
import 'package:azure_speech_services/src/stt/azure_stt_service.dart';
import 'package:flutter/foundation.dart';

class AzureRecognitionSession extends AzureSttService {
  final String _locale;
  final TranscriptionCubit transcription;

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
