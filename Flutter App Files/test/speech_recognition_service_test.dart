import 'dart:async';

import 'package:azure_speech_services/azure_speech_services.dart';
import 'package:dulni_project/services/azure_recognition_session.dart';
import 'package:dulni_project/services/speech_recognition_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _Session extends Fake implements AzureRecognitionSession {
  @override
  final transcription = TranscriptionCubit();
  final disposing = Completer<void>();
  Completer<void>? release;
  String? lastPhrase;

  @override
  Future<void> startListening({
    Stream<List<int>>? externalAudioStream,
    SpeechToTextConfig? sttConfig,
  }) async => transcription.setListening(true);

  @override
  bool isListening() => transcription.isListening;

  @override
  Future<void> finishInput() async {
    if (isListening() && lastPhrase != null) {
      transcription.addFinalizedText(lastPhrase!);
      await Future<void>.delayed(Duration.zero);
    }
  }

  @override
  Future<void> dispose() async {
    disposing.complete();
    await release?.future;
    await transcription.close();
  }
}

void main() {
  final credentials = {'region': 'test', 'token': 'test'};
  late List<_Session> sessions;
  late SpeechRecognitionService service;
  late Future<Map<String, dynamic>> Function() fetchToken;

  setUp(() {
    sessions = [];
    fetchToken = () async => credentials;
    service = SpeechRecognitionService.withServices(() => fetchToken(), ({
      required config,
      required locale,
    }) {
      final session = _Session();
      sessions.add(session);
      return session;
    });
  });
  tearDown(() => service.cancelListening());

  test('a remote close releases the first recorder before a retry', () async {
    await service.startListening(onResult: (_) {});
    final first = sessions.single;
    first.release = Completer<void>();
    first.transcription.setListening(false);
    await first.disposing.future;
    final retry = service.startListening(onResult: (_) {});
    await Future<void>.delayed(Duration.zero);
    expect(sessions, hasLength(1));
    first.release!.complete();
    expect(await retry, isTrue);
    expect(sessions, hasLength(2));
  });

  test(
    'switching to keyboard while fetching a token never opens the mic',
    () async {
      final requested = Completer<void>();
      final token = Completer<Map<String, dynamic>>();
      fetchToken = () {
        requested.complete();
        return token.future;
      };
      final start = service.startListening(onResult: (_) {});
      await requested.future;
      final cancel = service.cancelListening();
      token.complete(credentials);
      expect(await start, isFalse);
      await cancel;
      expect(sessions, isEmpty);
    },
  );

  test('a phrase returned after microphone stop is delivered once', () async {
    final heard = <String>[];
    await service.startListening(onResult: heard.add);
    sessions.single.lastPhrase = 'نعم';
    await service.stopListening();
    expect(heard, ['نعم']);
  });
}
