import 'package:dulni_project/pages/profile_page.dart';
import 'package:dulni_project/pages/voice_preferences_page.dart';
import 'package:dulni_project/services/arabic_voice_command.dart';
import 'package:dulni_project/services/auth_service.dart';
import 'package:dulni_project/services/profile_name.dart';
import 'package:dulni_project/services/speech_recognition_service.dart';
import 'package:dulni_project/services/voice_feedback_service.dart';
import 'package:dulni_project/services/voice_navigation_service.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:dulni_project/services/voice_preferences_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Preferences extends Fake implements VoicePreferencesService {
  VoicePreferences? saved;

  @override
  Future<VoicePreferences> load() async => saved ?? const VoicePreferences();

  @override
  Future<void> save(VoicePreferences preferences) async => saved = preferences;
}

class _Feedback extends Fake implements VoiceFeedbackService {
  @override
  Future<void> initialize({double speechRate = 1.0}) async {}

  String lastPrompt = '';
  String? previewPersona;
  double? previewRate;
  VoicePreferences? applied;

  @override
  Future<void> speak(
    String message, {
    String? voicePersona,
    double? speechRate,
  }) async {
    lastPrompt = message;
    previewPersona = voicePersona;
    previewRate = speechRate;
  }

  @override
  Future<void> applyPreferences({
    required String voicePersona,
    required double speechRate,
  }) async {
    applied = VoicePreferences(
      voicePersona: voicePersona,
      speechRate: speechRate,
    );
  }

  @override
  Future<void> stop() async {}
}

class _Speech extends Fake implements SpeechRecognitionService {
  SpeechTextCallback? receive;

  @override
  bool get isListening => receive != null;

  @override
  Future<bool> initialize({
    SpeechStatusCallback? onStatus,
    SpeechErrorCallback? onError,
  }) async => true;

  @override
  Future<void> stopListening() => cancelListening();

  @override
  String get arabicLocaleId => 'ar-SA';

  @override
  Future<bool> startListening({
    required SpeechTextCallback onResult,
    SpeechStatusCallback? onStatus,
    SpeechErrorCallback? onError,
    String? localeId,
    bool useLastPartialOnStop = false,
  }) async {
    receive = onResult;
    return true;
  }

  @override
  Future<void> cancelListening() async => receive = null;
}

class _Account extends Fake implements AuthService {
  String name = 'سارة';
  int deletionEmails = 0;
  int signOutRequests = 0;

  @override
  User? get currentUser => null;
  @override
  Future<String> getFullName() async => name;
  @override
  Future<void> updateFullName(String fullName) async => name = fullName;
  @override
  Future<void> sendAccountDeletionLink() async => deletionEmails++;
  @override
  Future<void> signOut() async {
    signOutRequests++;
    throw StateError('Simulated offline sign-out');
  }
}

void main() {
  testWidgets(
    'Profile validates dictated names and requires confirmation for account actions',
    (tester) async {
      final account = _Account();
      final feedback = _Feedback();
      final speech = _Speech();
      final navigation = VoiceNavigationService.withServices(
        speech,
        feedback,
        (_) async => true,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ProfilePage(
            auth: account,
            recognition: speech,
            feedback: feedback,
            navigation: navigation,
            requestMicrophone: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> say(String phrase) async {
        expect(speech.receive, isNotNull, reason: 'Waiting for $phrase');
        speech.receive!(phrase);
        await tester.pumpAndSettle();
      }

      expect(feedback.lastPrompt, contains('صفحة الملف الشخصي'));
      await say('نعم');
      expect(feedback.lastPrompt, contains('الانتقال إلى صفحة أخرى'));
      await say('لا');
      await tester.pump();
      await say('تعديل الاسم');
      await say('جنى123');
      expect(feedback.lastPrompt, contains('الحروف والمسافات فقط'));
      await say('جنى الشهري.');
      expect(account.name, 'سارة');
      await say('نعم.');
      expect(account.name, 'جنى الشهري');
      await say('حذف الحساب');
      await say('لا');
      expect(account.deletionEmails, 0);
      await say('حذف الحساب');
      await say('نعم');
      expect(account.deletionEmails, 1);
      expect(feedback.lastPrompt, contains('افتح الرابط على هذا الجهاز'));
      await say('تسجيل الخروج');
      await say('لا');
      expect(account.signOutRequests, 0);
      await say('تسجيل الخروج');
      await say('نعم');
      expect(account.signOutRequests, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test('spoken replies, profile name rules and older rates', () {
    expect(isVoiceYes(normalizeVoiceCommand('نَعَم،')), isTrue);
    expect(isVoiceYes(normalizeVoiceCommand('لا، نعم')), isFalse);
    expect(isVoiceNo(normalizeVoiceCommand('إلغاء.')), isTrue);
    expect(fullNamePattern.hasMatch('جنى الشهري'), isTrue);
    expect(fullNamePattern.hasMatch('جنى123'), isFalse);
    expect(VoicePreferences.fromMap({'speechRate': 0.1}).speechRate, 0.3);
  });

  test('only links with the deletion purpose enter the deletion flow', () {
    final signIn = Uri.https('dulni-d2dd1.firebaseapp.com', '/__/auth/action', {
      'mode': 'signIn',
      'continueUrl': 'https://dulni-d2dd1.web.app',
    });
    final deletion = signIn.replace(
      queryParameters: {
        ...signIn.queryParameters,
        'continueUrl': AuthService.deletionContinueUrl,
      },
    );
    Uri wrap(Uri action) => Uri.https(
      'dulni-d2dd1.firebaseapp.com',
      '/__/auth/links',
      {'link': action.toString()},
    );
    expect(AuthService.isDeletionLink(signIn), isFalse);
    expect(AuthService.isDeletionLink(wrap(signIn)), isFalse);
    expect(AuthService.isDeletionLink(deletion), isTrue);
    expect(AuthService.isDeletionLink(wrap(deletion)), isTrue);
  });

  testWidgets(
    'spoken choices update the controls and preview, then save and return',
    (tester) async {
      final preferences = _Preferences();
      final feedback = _Feedback();
      final speech = _Speech();
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => VoicePreferencesPage(
                      preferencesService: preferences,
                      recognition: speech,
                      feedback: feedback,
                      requestMicrophone: (_) async => true,
                    ),
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      Future<void> open() async {
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
      }

      Future<void> say(String phrase) async {
        expect(speech.receive, isNotNull, reason: 'Waiting for $phrase');
        speech.receive!(phrase);
        await tester.pumpAndSettle();
      }

      await open();
      expect(feedback.lastPrompt, contains('صفحة تفضيلات الصوت'));
      await say('نعم');
      expect(feedback.lastPrompt, contains('الرجوع إلى الملف الشخصي'));
      await say('لا');
      await say('عبد العزيز');
      expect(feedback.previewPersona, 'abdulaziz');
      expect(
        tester
            .widget<DropdownButton<String>>(find.byType(DropdownButton<String>))
            .value,
        'abdulaziz',
      );
      await say('سرعة بطيئة');
      expect(feedback.previewRate, 0.4);
      expect(tester.widget<Slider>(find.byType(Slider)).value, 0.4);
      await say('أسرع');
      expect(feedback.previewRate, 0.5);
      expect(preferences.saved, isNull);
      await say('حفظ التغييرات');
      expect(preferences.saved!.speechRate, 0.5);
      expect(feedback.applied!.voicePersona, 'abdulaziz');
      await say('سارة');
      await say('رجوع');
      expect(find.text('Open'), findsOneWidget);
      await open();
      expect(feedback.previewPersona, 'abdulaziz');
      expect(feedback.previewRate, 0.5);
      await say('لا');
      expect(speech.receive, isNull);
    },
  );
}
