import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import '../services/auth_service.dart';
import '../services/arabic_voice_command.dart';
import '../services/profile_name.dart';
import '../services/permission_service.dart';
import '../services/speech_recognition_service.dart';
import '../services/voice_feedback_service.dart';
import '../services/voice_navigation_service.dart';
import '../widgets/app_bottom_navigation.dart';
import 'home_page.dart';
import 'favorite_page.dart';
import 'voice_preferences_page.dart';

enum _ProfileVoiceMode { manual, commands, name, review, confirmation }

enum _ProfileVoiceAction { signOut, deleteAccount }

class ProfilePage extends StatefulWidget {
  const ProfilePage({
    super.key,
    this.auth,
    this.recognition,
    this.feedback,
    this.navigation,
    this.requestMicrophone = PermissionService.requestMicrophonePermission,
  });

  final AuthService? auth;
  final SpeechRecognitionService? recognition;
  final VoiceFeedbackService? feedback;
  final VoiceNavigationService? navigation;
  final Future<bool> Function(BuildContext) requestMicrophone;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  final _nameFormKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _nameFocus = FocusNode();
  late final _authService = widget.auth ?? AuthService();
  late final _speechService = widget.recognition ?? SpeechRecognitionService.instance;
  late final _voiceService = widget.feedback ?? VoiceFeedbackService.instance;
  late final _navigation = widget.navigation ?? VoiceNavigationService.instance;

  bool _loadingProfile = true;
  bool _savingName = false;
  bool _loggingOut = false;
  bool _deletingAccount = false;
  String? _email;
  String _savedName = '';
  String _pendingName = '';
  _ProfileVoiceMode _voiceMode = _ProfileVoiceMode.manual;
  _ProfileVoiceAction? _pendingAction;
  bool _voiceEnabled = false;
  bool _voiceBusy = false;
  bool _voiceProcessing = false;
  bool _voiceRestartPending = false;
  bool _awaitingVoiceChoice = false;
  bool _screenReaderActive = false;
  bool _openingVoicePreferences = false;
  Timer? _silenceTimer;

  bool get _nameHasChanged => _nameController.text.trim() != _savedName;
  bool get _canStartGuide =>
      mounted && ModalRoute.of(context)?.isCurrent == true &&
      !_openingVoicePreferences && !_nameFocus.hasFocus;

  void _onNameFocusChanged() {
    if (_nameFocus.hasFocus) unawaited(_switchToManual());
  }

  @override
  void initState() {
    super.initState();
    _nameFocus.addListener(_onNameFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _loadProfile();
      if (mounted) await _startProfileVoiceGuide();
    });
  }

  @override
  void dispose() {
    _voiceEnabled = false;
    _silenceTimer?.cancel();
    if (_navigation.isOnPage(VoiceNavigationPage.profile)) {
      unawaited(_navigation.stop());
    } else {
      unawaited(_speechService.cancelListening());
      unawaited(_voiceService.stop());
    }
    _nameController.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  Future<void> _loadProfile() async {
    try {
      final user = _authService.currentUser;
      final name = await _authService.getFullName();
      if (!mounted) return;
      _savedName = (name ?? '').trim();
      _nameController.text = _savedName;
      setState(() {
        _email = user?.email;
        _loadingProfile = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _email = _authService.currentUser?.email;
        _loadingProfile = false;
      });
      _showMessage(
        'تعذر تحميل بيانات الملف الشخصي. تحقق من اتصالك ثم أعد المحاولة.',
      );
    }
  }

  Future<void> _startProfileVoiceGuide() async {
    if (!_canStartGuide) return;

    _screenReaderActive =
        MediaQuery.maybeOf(context)?.accessibleNavigation ?? false;
    if (_screenReaderActive) return;

    try {
      await _voiceService.initialize();
      if (!_canStartGuide) return;
      final ready = await _speechService.initialize(
        onStatus: _handleSpeechStatus,
        onError: (message) => debugPrint('Profile speech error: $message'),
      );
      if (!_canStartGuide || !ready) return;

      setState(() {
        _voiceEnabled = true;
        _voiceMode = _ProfileVoiceMode.commands;
        _awaitingVoiceChoice = true;
      });

      await _speakAndResume(
        'أنت الآن في صفحة الملف الشخصي. '
        'هل تريد استخدام التجربة الصوتية؟ قل نعم أو لا.',
      );
    } catch (error) {
      debugPrint('Profile voice initialization error: $error');
      if (!mounted) return;
      setState(() {
        _voiceEnabled = false;
        _voiceMode = _ProfileVoiceMode.manual;
      });
    }
  }

  String get _profileVoicePrompt =>
      'يمكنك قول تعديل الاسم لتغيير اسمك، '
      'أو تفضيلات الصوت لتغيير الصوت وسرعة الكلام، '
      'أو تسجيل الخروج، أو حذف الحساب. '
      'وقل الانتقال إلى صفحة أخرى إذا أردت التنقل.';

  Future<void> _startGeneralVoiceNavigation() async {
    if (!mounted || !_voiceEnabled) return;

    _silenceTimer?.cancel();
    _voiceRestartPending = false;
    _voiceEnabled = false;
    await _speechService.stopListening();
    if (!mounted || !_canStartGuide) return;

    final started = await _navigation.start(
      context: context,
      currentPage: VoiceNavigationPage.profile,
      isSignedIn: true,
      onNavigate: _handleVoiceNavigation,
      onComplete: _resumeProfileVoice,
    );

    if (!started && mounted) await _resumeProfileVoice();
  }

  Future<void> _resumeProfileVoice() async {
    if (!_canStartGuide) return;
    try {
      await _voiceService.initialize();
      if (!_canStartGuide) return;
      final ready = await _speechService.initialize(
        onStatus: _handleSpeechStatus,
        onError: (message) => debugPrint('Profile speech error: $message'),
      );
      if (!_canStartGuide || !ready) return;

      setState(() {
        _voiceEnabled = true;
        _voiceMode = _ProfileVoiceMode.commands;
        _awaitingVoiceChoice = false;
      });
      await _speakAndResume(_profileVoicePrompt);
    } catch (error) {
      debugPrint('Could not resume profile voice: $error');
      if (mounted) setState(() => _voiceEnabled = false);
    }
  }

  Future<void> _handleVoiceNavigation(VoiceNavigationAction action) async {
    if (!mounted) return;
    final navigator = Navigator.of(context);
    switch (action) {
      case VoiceNavigationAction.home:
        if (ModalRoute.of(context)?.isFirst == true) {
          navigator.pushReplacement(MaterialPageRoute<void>(builder: (_) => const HomePage()));
        } else {
          navigator.popUntil((route) => route.isFirst);
        }
        break;
      case VoiceNavigationAction.favorites:
        navigator.popUntil((route) => route.isFirst);
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => const FavoritePage()),
        );
        break;
      case VoiceNavigationAction.logout:
        await _askVoiceConfirmation(_ProfileVoiceAction.signOut);
        break;
      case VoiceNavigationAction.profile:
      case VoiceNavigationAction.login:
      case VoiceNavigationAction.signup:
        break;
    }
  }

  Future<void> _listenForVoice() async {
    if (!mounted ||
        !_voiceEnabled ||
        _voiceBusy ||
        _voiceProcessing ||
        _speechService.isListening) {
      return;
    }

    _voiceRestartPending = false;
    final hasPermission =
        await widget.requestMicrophone(context);
    if (!mounted || !_voiceEnabled || _openingVoicePreferences) return;
    if (!hasPermission) {
      await _switchToManual();
      return;
    }

    final started = await _speechService.startListening(
      onResult: (text) {
        debugPrint('PROFILE RECOGNIZED: "$text"');
        _silenceTimer?.cancel();
        unawaited(_handleVoiceResult(text));
      },
      onStatus: _handleSpeechStatus,
      onError: (message) => debugPrint('Profile speech input error: $message'),
      localeId: _speechService.arabicLocaleId,
      useLastPartialOnStop: true,
    );
    if (started && mounted && _openingVoicePreferences) {
      await _speechService.cancelListening();
    } else if (started && mounted && _voiceEnabled) {
      _startSilenceTimer();
    }
  }

  void _startSilenceTimer() {
    _silenceTimer?.cancel();
    if (!mounted || !_voiceEnabled || _voiceBusy || _voiceProcessing) return;

    _silenceTimer = Timer(const Duration(seconds: 8), () async {
      if (!mounted || !_voiceEnabled || _voiceBusy || _voiceProcessing) return;
      final reminder = _awaitingVoiceChoice
          ? 'هل تريد استخدام التجربة الصوتية؟ قل نعم أو لا.'
          : _voiceMode == _ProfileVoiceMode.name
              ? 'قل الاسم الجديد، أو قل إدخال يدوي.'
              : _voiceMode == _ProfileVoiceMode.review
                  ? 'هل أحفظ الاسم؟ قل نعم للتأكيد أو لا لإعادة المحاولة.'
                  : _voiceMode == _ProfileVoiceMode.confirmation
                      ? _voiceConfirmationPrompt
                      : _profileVoicePrompt;
      await _speakAndResume(reminder);
    });
  }

  void _handleSpeechStatus(String status) {
    debugPrint('PROFILE SPEECH STATUS: $status');
    if (!mounted || !_voiceEnabled || _voiceBusy) return;
    if (status != 'done' && status != 'notListening') return;
    if (_voiceProcessing || _voiceRestartPending) return;

    _voiceRestartPending = true;
    Future<void>.delayed(const Duration(milliseconds: 700), () {
      if (!mounted ||
          !_voiceEnabled ||
          _voiceBusy ||
          _voiceProcessing ||
          !_voiceRestartPending) {
        return;
      }
      unawaited(_listenForVoice());
    });
  }

  Future<void> _handleVoiceResult(String text) async {
    if (!mounted || !_voiceEnabled || _voiceBusy || _voiceProcessing) return;
    _silenceTimer?.cancel();
    _voiceProcessing = true;
    _voiceRestartPending = false;

    try {
      switch (_voiceMode) {
        case _ProfileVoiceMode.manual:
          break;
        case _ProfileVoiceMode.commands:
          await _handleVoiceCommand(text);
          break;
        case _ProfileVoiceMode.name:
          await _handleNameInput(text);
          break;
        case _ProfileVoiceMode.review:
          await _handleNameReview(text);
          break;
        case _ProfileVoiceMode.confirmation:
          await _handleActionConfirmation(text);
          break;
      }
    } finally {
      _voiceProcessing = false;
      if (mounted && _voiceEnabled && !_voiceBusy) {
        await _listenForVoice();
      }
    }
  }

  bool _isManualCommand(String command) =>
      command.contains('ادخال يدوي') ||
      command.contains('استخدام يدوي') ||
      command.contains('اوقف الصوت') ||
      command.contains('ايقاف الصوت') ||
      command.contains('الغاء التجربه الصوتيه');

  Future<void> _handleVoiceCommand(String text) async {
    final command = normalizeVoiceCommand(text);

    if (_isManualCommand(command)) {
      await _switchToManual();
      return;
    }

    if (_awaitingVoiceChoice) {
      if (isVoiceYes(command)) {
        _awaitingVoiceChoice = false;
        await _startGeneralVoiceNavigation();
      } else if (isVoiceNo(command)) {
        _awaitingVoiceChoice = false;
        await _switchToManual();
      } else {
        await _speakAndResume('لم أفهم. هل تريد استخدام التجربة الصوتية؟ قل نعم أو لا.');
      }
      return;
    }

    if (command.contains('حذف الحساب') || command.contains('حذف حسابي')) {
      await _askVoiceConfirmation(_ProfileVoiceAction.deleteAccount);
    } else if (command.contains('تسجيل الخروج') ||
        command.contains('سجل خروج') ||
        command.contains('خروج من الحساب')) {
      await _askVoiceConfirmation(_ProfileVoiceAction.signOut);
    } else if (command.contains('الاسم') || command.contains('اسمي')) {
      await _startNameCapture();
    } else if (command.contains('تفضيلات الصوت') ||
        command.contains('تغيير الصوت') ||
        command.contains('سرعة الكلام') || command.contains('سرعه الكلام')) {
      await _openVoicePreferences();
    } else if (command.contains('انتقال') || command.contains('صفحه ثانيه')) {
      await _startGeneralVoiceNavigation();
    } else {
      await _speakAndResume('لم أفهم الطلب. $_profileVoicePrompt');
    }
  }

  Future<void> _startNameCapture() async {
    _pendingName = '';
    if (mounted) setState(() => _voiceMode = _ProfileVoiceMode.name);
    await _speakAndResume(
      'قل الاسم الكامل الجديد. يجب أن يكون الاسم من حرفين إلى عشرين حرفًا. '
      'أو قل إدخال يدوي للكتابة بنفسك.',
    );
  }

  Future<void> _handleNameInput(String text) async {
    final command = normalizeVoiceCommand(text);
    if (_isManualCommand(command)) {
      await _switchToManual();
      return;
    }

    // Recognition can add sentence punctuation after a dictated name.
    _pendingName = text.trim().replaceFirst(RegExp(r'[.،,؟?!]+$'), '').trim();
    final error = _validateName(_pendingName);
    if (error != null) {
      await _speakAndResume('$error قل الاسم مرة أخرى، أو قل إدخال يدوي.');
      return;
    }

    setState(() => _voiceMode = _ProfileVoiceMode.review);
    await _speakAndResume(
      'سمعت الاسم: $_pendingName. هل تريد حفظه؟ قل نعم للتأكيد، '
      'أو لا لإعادة المحاولة، أو قل إدخال يدوي.',
    );
  }

  Future<void> _handleNameReview(String text) async {
    final command = normalizeVoiceCommand(text);
    if (isVoiceYes(command)) {
      final previousName = _savedName;
      if (_pendingName == previousName) {
        setState(() => _voiceMode = _ProfileVoiceMode.commands);
        await _speakAndResume('الاسم هو نفسه المحفوظ حاليًا. $_profileVoicePrompt');
        return;
      }
      _nameController.text = _pendingName;
      setState(() {});
      await _saveName();
      if (!mounted || !_voiceEnabled) return;
      final saved = _savedName == _pendingName && _savedName != previousName;
      setState(() => _voiceMode = _ProfileVoiceMode.commands);
      await _speakAndResume(
        saved
            ? 'تم تحديث الاسم بنجاح إلى $_savedName. $_profileVoicePrompt'
            : 'لم أتمكن من تحديث الاسم. يمكنك المحاولة مرة أخرى. $_profileVoicePrompt',
      );
    } else if (isVoiceNo(command)) {
      await _startNameCapture();
    } else if (_isManualCommand(command)) {
      _nameController.text = _pendingName;
      setState(() {
        _voiceMode = _ProfileVoiceMode.manual;
        _voiceEnabled = false;
      });
      await _stopProfileVoice();
      _showMessage('يمكنك تعديل الاسم يدويًا ثم الضغط على حفظ الاسم.');
    } else {
      await _speakAndResume(
        'لم أفهم. هل تريد حفظ الاسم $_pendingName؟ قل نعم أو لا.',
      );
    }
  }

  String get _voiceConfirmationPrompt {
    switch (_pendingAction) {
      case _ProfileVoiceAction.signOut:
        return 'هل تريد تسجيل الخروج؟ قل نعم للتأكيد أو لا للإلغاء.';
      case _ProfileVoiceAction.deleteAccount:
        return 'سيتم إرسال رابط إلى بريدك الإلكتروني لإكمال حذف الحساب. '
            'هل تريد المتابعة؟ قل نعم للتأكيد أو لا للإلغاء.';
      case null:
        return _profileVoicePrompt;
    }
  }

  Future<void> _askVoiceConfirmation(_ProfileVoiceAction action) async {
    if (!mounted) return;
    if (!_voiceEnabled) {
      try {
        await _voiceService.initialize();
        final ready = await _speechService.initialize(
          onStatus: _handleSpeechStatus,
          onError: (message) => debugPrint('Profile speech error: $message'),
        );
        if (!mounted || !ready) return;
        setState(() => _voiceEnabled = true);
      } catch (error) {
        debugPrint('Could not start voice confirmation: $error');
        return;
      }
    }
    _pendingAction = action;
    setState(() => _voiceMode = _ProfileVoiceMode.confirmation);
    await _speakAndResume(_voiceConfirmationPrompt);
  }

  Future<void> _handleActionConfirmation(String text) async {
    final command = normalizeVoiceCommand(text);
    if (isVoiceYes(command)) {
      final action = _pendingAction;
      _pendingAction = null;
      if (action == _ProfileVoiceAction.signOut) {
        await _performSignOut();
      } else if (action == _ProfileVoiceAction.deleteAccount) {
        await _sendAccountDeletionLink(fromVoice: true);
      }
    } else if (isVoiceNo(command)) {
      _pendingAction = null;
      setState(() => _voiceMode = _ProfileVoiceMode.commands);
      await _speakAndResume('تم الإلغاء. $_profileVoicePrompt');
    } else {
      await _speakAndResume('لم أفهم. $_voiceConfirmationPrompt');
    }
  }

  Future<void> _switchToManual() async {
    if (!mounted) return;
    _silenceTimer?.cancel();
    _voiceRestartPending = false;
    _awaitingVoiceChoice = false;
    _voiceEnabled = false;
    final navigation = _navigation;
    if (navigation.isOnPage(VoiceNavigationPage.profile)) {
      await navigation.stop();
    } else {
      await _stopProfileVoice();
    }
    if (!mounted) return;
    setState(() {
      _voiceMode = _ProfileVoiceMode.manual;
      _voiceEnabled = false;
    });
  }

  Future<void> _stopProfileVoice() async {
    _silenceTimer?.cancel();
    _voiceRestartPending = false;
    _voiceEnabled = false;
    await _speechService.cancelListening();
    await _voiceService.stop();
  }

  Future<void> _openVoicePreferences() async {
    if (_openingVoicePreferences) return;
    _openingVoicePreferences = true;
    final navigation = _navigation;
    final inNavigation = navigation.isOnPage(VoiceNavigationPage.profile);
    final resumeVoice = _voiceEnabled || inNavigation;
    final askAgain = _awaitingVoiceChoice;
    try {
      if (inNavigation) await navigation.stop();
      await _stopProfileVoice();
      if (!mounted) return;
      final route = MaterialPageRoute<void>(
        builder: (_) => const VoicePreferencesPage(),
      );
      await Navigator.of(context).push(route);
      // The preferences page releases the speaker when its exit transition ends.
      await route.completed;
    } finally {
      _openingVoicePreferences = false;
    }
    if (!mounted || !resumeVoice || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    if (askAgain) {
      await _startProfileVoiceGuide();
    } else {
      await _resumeProfileVoice();
    }
  }

  Future<void> _speakAndResume(String message) async {
    if (!mounted || !_voiceEnabled) return;
    _voiceBusy = true;
    _silenceTimer?.cancel();
    try {
      await _speechService.stopListening();
      if (!mounted || !_voiceEnabled || _openingVoicePreferences) return;
      final screenReaderActive =
          MediaQuery.maybeOf(context)?.accessibleNavigation ??
              _screenReaderActive;
      if (screenReaderActive) {
        SemanticsService.sendAnnouncement(
          View.of(context),
          message,
          Directionality.of(context),
        );
        await Future<void>.delayed(
          Duration(
            milliseconds:
                (message.length * 75).clamp(1200, 9000).toInt(),
          ),
        );
      } else {
        await _voiceService.speak(message);
      }
    } catch (error) {
      debugPrint('Profile voice feedback error: $error');
    } finally {
      _voiceBusy = false;
    }
    if (mounted && _voiceEnabled && !_voiceProcessing) {
      await _listenForVoice();
    }
  }

  Future<void> _saveName() async {
    if (!_nameFormKey.currentState!.validate()) return;
    final updatedName = _nameController.text.trim();
    setState(() => _savingName = true);
    try {
      await _authService.updateFullName(updatedName);
      if (!mounted) return;
      _savedName = updatedName;
      _nameController.text = updatedName;
      _showMessage('تم حفظ الاسم بنجاح.');
    } on FirebaseException catch (error) {
      if (!mounted) return;
      _showMessage(_firebaseMessage(error));
    } catch (_) {
      if (!mounted) return;
      _showMessage('تعذر حفظ الاسم. يرجى المحاولة مرة أخرى.');
    } finally {
      if (mounted) setState(() => _savingName = false);
    }
  }

  Future<void> _confirmSignOut() async {
    final resumeVoice = _voiceEnabled || _navigation.isOnPage(VoiceNavigationPage.profile);
    await _switchToManual();
    if (!mounted) return;
    final shouldSignOut = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('تسجيل الخروج؟'),
        content: const Text('هل تريد تسجيل الخروج من حسابك؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('تسجيل الخروج'),
          ),
        ],
      ),
    );
    if (shouldSignOut != true || !mounted) {
      if (resumeVoice && mounted) await _resumeProfileVoice();
      return;
    }

    await _performSignOut(resumeVoiceOnFailure: resumeVoice);
  }

  Future<void> _confirmDeleteAccount() async {
    final resumeVoice = _voiceEnabled || _navigation.isOnPage(VoiceNavigationPage.profile);
    await _switchToManual();
    if (!mounted) return;
    final shouldDelete = await _showDeleteConfirmation();
    if (shouldDelete != true || !mounted) {
      if (resumeVoice && mounted) await _resumeProfileVoice();
      return;
    }

    await _sendAccountDeletionLink();
    if (resumeVoice && mounted) await _resumeProfileVoice();
  }

  Future<void> _performSignOut({bool resumeVoiceOnFailure = true}) async {
    if (!mounted) return;
    await _stopProfileVoice();
    if (!mounted) return;

    setState(() => _loggingOut = true);
    try {
      await _authService.signOut();
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil<void>(
        MaterialPageRoute<void>(builder: (_) => const HomePage()),
        (_) => false,
      );
    } catch (error) {
      debugPrint('Profile voice sign-out failed: $error');
      if (!mounted) return;
      setState(() => _loggingOut = false);
      _showMessage('تعذر تسجيل الخروج. حاول مرة أخرى.');
      if (resumeVoiceOnFailure) await _resumeProfileVoice();
    }
  }

  Future<void> _sendAccountDeletionLink({bool fromVoice = false}) async {
    if (!mounted) return;
    setState(() => _deletingAccount = true);
    String message;
    try {
      await _authService.sendAccountDeletionLink();
      message = 'أرسلنا رابط حذف الحساب إلى بريدك الإلكتروني. افتح الرابط على هذا الجهاز لإكمال الحذف.';
    } on FirebaseException catch (error) {
      message = _firebaseMessage(error);
    } catch (error) {
      message = 'تعذر إرسال رابط حذف الحساب. حاول مرة أخرى.';
    }
    if (!mounted) return;
    setState(() {
      _deletingAccount = false;
      _voiceMode = _ProfileVoiceMode.commands;
    });
    _showMessage(message);
    if (fromVoice) await _speakAndResume('$message $_profileVoicePrompt');
  }

  Future<bool?> _showDeleteConfirmation() {
    return showDialog<bool>(
      context: context,
      builder: (_) => const _DeleteAccountDialog(),
    );
  }

  String? _validateName(String? value) {
    final name = value?.trim() ?? '';
    if (name.isEmpty) return 'يرجى إدخال الاسم الكامل.';
    if (!fullNamePattern.hasMatch(name)) return 'الاسم يقبل الحروف والمسافات فقط.';
    if (name.length < 2 || name.length > 20) {
      return 'يجب أن يتراوح الاسم بين حرفين و20 حرفًا.';
    }
    return null;
  }

  String _firebaseMessage(FirebaseException error) {
    switch (error.code) {
      case 'permission-denied':
        return 'تعذّر حفظ الاسم لأن صلاحيات قاعدة البيانات تمنع ذلك. '
            'تحقق من قواعد Firestore.';
      case 'unauthenticated':
        return 'انتهت جلسة الدخول. سجّل الدخول مرة أخرى ثم حاول حفظ الاسم.';
      case 'unavailable':
        return 'قاعدة البيانات غير متاحة حاليًا. تحقق من اتصالك ثم أعد المحاولة.';
      case 'wrong-password':
      case 'invalid-credential':
        return 'تعذر التحقق من الحساب. اطلب رابطًا جديدًا وحاول مرة أخرى.';
      case 'requires-recent-login':
        return 'انتهت صلاحية التحقق. سجّل الدخول مرة أخرى ثم أعد المحاولة.';
      case 'weak-password':
        return 'كلمة المرور لا تستوفي متطلبات الأمان.';
      case 'network-request-failed':
        return 'تعذر الاتصال بالإنترنت. تحقق من الاتصال ثم أعد المحاولة.';
      case 'no-current-user':
        return 'انتهت جلسة الدخول. سجّل الدخول مرة أخرى.';
      default:
        return 'حدث خطأ أثناء تنفيذ الطلب. يرجى المحاولة مرة أخرى.';
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy = _savingName || _loggingOut || _deletingAccount;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        //appBar: AppBar(title: const Text('الملف الشخصي')),
        appBar: AppBar(
          automaticallyImplyLeading: false,
          title: const Text('الملف الشخصي'),
        ),

        body: SafeArea(
          child: _loadingProfile
              ? const Center(child: CircularProgressIndicator())
              : AbsorbPointer(
                  absorbing: busy,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(24),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 560),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              'معلومات الحساب',
                              style: theme.textTheme.headlineSmall,
                            ),
                            const SizedBox(height: 20),
                            Form(
                              key: _nameFormKey,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  TextFormField(
                                    controller: _nameController,
                                    focusNode: _nameFocus,
                                    textCapitalization:
                                        TextCapitalization.words,
                                    onChanged: (_) => setState(() {}),
                                    decoration: const InputDecoration(
                                      labelText: 'الاسم الكامل',
                                      prefixIcon: Icon(Icons.person_outline),
                                    ),
                                    validator: _validateName,
                                  ),
                                  const SizedBox(height: 16),
                                  TextFormField(
                                    initialValue: _email ?? '',
                                    readOnly: true,
                                    keyboardType: TextInputType.emailAddress,
                                    textDirection: TextDirection.ltr,
                                    decoration: const InputDecoration(
                                      labelText: 'البريد الإلكتروني',
                                      prefixIcon: Icon(Icons.email_outlined),
                                      helperText:
                                          'لا يمكن تغيير البريد الإلكتروني.',
                                    ),
                                  ),
                                  const SizedBox(height: 16),
                                  if (_nameHasChanged)
                                    FilledButton(
                                      onPressed: _savingName ? null : _saveName,
                                      child: _savingName
                                          ? const CircularProgressIndicator()
                                          : const Text('حفظ الاسم'),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 24),
                            Card(
                              child: ListTile(
                                leading: const Icon(Icons.record_voice_over),
                                title: const Text('تفضيلات الصوت'),
                                subtitle: const Text(
                                  'اختيار الصوت وضبط سرعة التحدث',
                                ),
                                trailing: const Icon(Icons.chevron_left),
                                onTap: _openVoicePreferences,
                              ),
                            ),
                            const SizedBox(height: 32),
                            const Divider(),
                            const SizedBox(height: 16),
                            OutlinedButton.icon(
                              onPressed: _loggingOut ? null : _confirmSignOut,
                              icon: const Icon(Icons.logout),
                              label: _loggingOut
                                  ? const CircularProgressIndicator()
                                  : const Text('تسجيل الخروج'),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: theme.colorScheme.error,
                                side: BorderSide(
                                  color: theme.colorScheme.error,
                                ),
                              ),
                              onPressed: _deletingAccount
                                  ? null
                                  : _confirmDeleteAccount,
                              icon: const Icon(Icons.delete_outline),
                              label: _deletingAccount
                                  ? const CircularProgressIndicator()
                                  : const Text('حذف الحساب'),
                            ),
                            if (busy) ...[
                              const SizedBox(height: 12),
                              const Center(child: CircularProgressIndicator()),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
        ),
        bottomNavigationBar: AppBottomNavigation(
          currentIndex: 3,
          onTap: (index) {
          if (index == 1) {
         Navigator.pushReplacement(
         context,
         MaterialPageRoute(
        builder: (_) => const HomePage(),
        ),
       );
       }

      else if (index == 2) {
       Navigator.pushReplacement(
       context,
       MaterialPageRoute(
        builder: (_) => const FavoritePage(),
      ),
      );
      }

    else if (index == 0) {
     unawaited(_confirmSignOut());
    }
  },

        ),
      ),
    );
  }
}

class _DeleteAccountDialog extends StatelessWidget {
  const _DeleteAccountDialog();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('حذف الحساب؟'),
      content: const Text(
        'سيتم حذف حسابك وبيانات ملفك الشخصي نهائيًا. سنرسل رابط تأكيد إلى بريدك الإلكتروني. افتحي الرابط على هذا الجهاز لإكمال الحذف.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('إلغاء'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colors.error,
            foregroundColor: colors.onError,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('إرسال رابط الحذف'),
        ),
      ],
    );
  }
}
