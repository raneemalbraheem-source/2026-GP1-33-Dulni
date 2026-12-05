import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;

import '../services/speech_recognition_service.dart';
import '../services/voice_feedback_service.dart';

import '../services/logout_helper.dart';
import '../services/ors_service.dart';
import '../services/permission_service.dart';
import '../widgets/app_bottom_navigation.dart';
import 'profile_page.dart';
import 'login_page.dart';
import 'signup_page.dart';
import 'favorite_page.dart';
import 'guest_access_page.dart';
import '../services/favorite_service.dart';
import 'dart:math' as math;

enum _VoiceFlowStep {
  idle,
  awaitingModeChoice,
  awaitingStayOrNavigate,
  awaitingNavigationTarget,
  awaitingStartChoice,
  awaitingDestination,
  awaitingDestinationConfirmation,
  awaitingStartTripConfirmation,
}

enum _VoiceTarget { favorites, profile, login, signup, logout }

class _PlaceSearchException implements Exception {
  const _PlaceSearchException(this.message);
  final String message;

  @override
  String toString() => message;
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  // Keep the API key in your existing local configuration if you already have one.
  // Restrict client-side keys to the APIs and applications that need them.
  final String _geoapifyApiKey = 'd305829611ef40c487716573e326a0bb';
  final ORSService _orsService = ORSService();

  static const Set<String> _yesWords = {
    'نعم',
    'ايه',
    'ايوه',
    'اي',
    'صح',
    'صحيح',
    'تمام',
    'موافق',
    'ايوة',
    'اجل',
    'ابدا',
    'بدء',
    'يلا',
    'yes',
    'ok',
    'okay',
    'اوكي',
  };
  static const Set<String> _noWords = {
    'لا',
    'الغاء',
    'no',
    'غلط',
    'ليس',
    'غير',
    'لالا',
  };

  final TextEditingController _startController = TextEditingController();
  final TextEditingController _destinationController = TextEditingController();

  final FavoriteService _favoriteService = FavoriteService();
  GoogleMapController? _mapController;
  Timer? _searchDebounce;
  StreamSubscription<Position>? _positionSubscription;
  StreamSubscription<ServiceStatus>? _serviceStatusSub;

  Map<String, dynamic>? _pendingVoiceDestination;
  bool _locationPermissionGranted = false;
  bool _isSelectingPlace = false;
  bool _isCalculatingRoute = false;
  bool _isNavigating = false;
  bool _isFinishingTrip = false;
  bool _isListening = false;
  bool _searchingForStart = false;

  // ---- Voice flow state ----
  _VoiceFlowStep _voiceFlowStep = _VoiceFlowStep.idle;
  bool _hasSpokenInitialGreeting = false;
  bool _isVoiceFlowRunning = false;
  bool _voiceFlowCancelled = false;
  bool _captureBusy = false;
  bool _micPermissionChecked = false;
  bool _micPermissionGranted = false;
  int _voiceFailedAttempts = 0;
  int _speakingCount = 0;
  Completer<String>? _captureCompleter;

  int _searchRequestId = 0;
  List<Map<String, dynamic>> _predictions = [];
  String? _searchMessage;

  LatLng? _currentLocation;
  LatLng? _selectedStartLocation;
  LatLng? _selectedDestination;
  LatLng? _routeStartLocation;
  String? _selectedDestinationAddress;

  List<LatLng> _routePoints = [];
  final Set<Marker> _markers = {};
  final Set<Polyline> _polylines = {};

  double _routeDistanceMeters = 0;
  String _routeDistanceLabel = '';
  String _routeDurationLabel = '';
  String? _activeSessionId;

  final bool _voiceGuidanceEnabled = true;
  bool _followUserCamera = true;
  bool _isSpeakingGuidance = false;
  double _currentHeading = 0;
  String _currentInstructionText = '';
  List<dynamic> _turnSteps = [];
  DateTime _lastAutoCameraMove = DateTime.fromMillisecondsSinceEpoch(0);
  OrsFailureKind _lastRouteFailure = OrsFailureKind.none;

  /// True only while Home is the visible, top-most route. A pushed page
  /// (Profile, Favorites...) or a dialog owns the shared microphone and voice.
  bool get _homeIsCurrent =>
      mounted && ModalRoute.of(context)?.isCurrent == true;

  bool get _flowActive =>
      _homeIsCurrent && !_isNavigating && !_voiceFlowCancelled;

  @override
  void initState() {
    super.initState();
    if (FirebaseAuth.instance.currentUser != null) {
      unawaited(
        _favoriteService.migrateLegacyData().catchError((Object error) {
          debugPrint('Failed to migrate legacy Firestore records: $error');
        }),
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_initializeHomeVoiceAndLocation());
    });
  }

  Future<void> _initializeHomeVoiceAndLocation() async {
    await _requestPermissionsAndLoadLocation();
    if (!_homeIsCurrent || _hasSpokenInitialGreeting) return;
    _hasSpokenInitialGreeting = true;
    await _startHomeVoiceOnboarding();
  }

  Future<String> _resolveSignedInUserName(User user) async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('User')
          .doc(user.uid)
          .get();
      final fullName = doc.data()?['fullName']?.toString().trim();
      if (fullName != null && fullName.isNotEmpty) return fullName;
    } catch (error) {
      debugPrint('Failed to load user fullName: $error');
    }
    return user.displayName?.trim() ?? '';
  }

  Future<void> _startHomeVoiceOnboarding() async {
    if (_isVoiceFlowRunning || _isNavigating || !_homeIsCurrent) return;
    _isVoiceFlowRunning = true;
    _voiceFlowCancelled = false;
    _voiceFailedAttempts = 0;
    try {
      final user = FirebaseAuth.instance.currentUser;
      var greeting = 'أهلاً بك.';
      if (user != null) {
        final name = await _resolveSignedInUserName(user);
        greeting = name.isNotEmpty ? 'أهلاً بعودتك يا $name.' : 'أهلاً بعودتك.';
      }
      if (!_flowActive) return;

      // 1) Announce the current page, 2) ask voice or manual input,
      // 3) if voice: stay on this page or move to another one.
      await _promptAndListenForModeChoice(
        intro: '$greeting $_pageAnnouncement',
      );
    } finally {
      _isVoiceFlowRunning = false;
    }
  }

  // ---------------------------------------------------------------------------
  // Voice flow: every step speaks, listens once, then decides what is next.
  // ---------------------------------------------------------------------------

  static const String _pageAnnouncement =
      'أنت الآن في الصفحة الرئيسية، صفحة الخريطة.';

  Future<void> _promptAndListenForModeChoice({String intro = ''}) async {
    if (!_flowActive) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingModeChoice;
    final prefix = intro.isEmpty ? '' : '$intro ';
    await _speakGuidance(
      '${prefix}هل تفضل التفاعل الصوتي أم الإدخال اليدوي؟ قل صوتي أو يدوي.',
      force: true,
    );
    if (!_flowActive) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _promptAndListenForStayOrNavigate() async {
    if (!_flowActive) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingStayOrNavigate;
    await _speakGuidance(
      'هل تريد البقاء في هذه الصفحة أم الانتقال إلى صفحة أخرى؟ قل أبقى أو انتقل.',
      force: true,
    );
    if (!_flowActive) return;
    await _listenOnceForCurrentStep();
  }

  String get _availablePagesPhrase {
    final signedIn = FirebaseAuth.instance.currentUser != null;
    return [
      'الأماكن المفضلة',
      'الملف الشخصي',
      signedIn ? 'تسجيل الخروج' : 'تسجيل الدخول أو إنشاء حساب',
    ].join('، ');
  }

  Future<void> _promptAndListenForNavigationTarget() async {
    if (!_flowActive) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingNavigationTarget;
    await _speakGuidance(
      'إلى أي صفحة تريد الانتقال؟ يمكنك قول: $_availablePagesPhrase.',
      force: true,
    );
    if (!_flowActive) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _promptAndListenForStartPoint() async {
    if (!_flowActive) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingStartChoice;
    await _speakGuidance(
      'ما هي نقطة البداية؟ هل هي موقعك الحالي أم مكان آخر؟',
      force: true,
    );
    if (!_flowActive) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _promptAndListenForDestination() async {
    if (!_flowActive) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingDestination;
    await _speakGuidance('ما هي وجهة الوصول؟', force: true);
    if (!_flowActive) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _promptAndListenForDestinationConfirmation() async {
    if (!_flowActive) return;
    final pending = _pendingVoiceDestination;
    if (pending == null) {
      await _promptAndListenForDestination();
      return;
    }
    _voiceFlowStep = _VoiceFlowStep.awaitingDestinationConfirmation;
    await _speakGuidance(
      'أقرب نتيجة هي ${_placeName(pending)}. هل هذه الوجهة؟ قل نعم أو لا.',
      force: true,
    );
    if (!_flowActive) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _promptAndListenForTripStartConfirmation() async {
    if (!_flowActive) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingStartTripConfirmation;
    await _speakGuidance(
      'تم رسم المسار. المسافة $_routeDistanceLabel والوقت المتوقع $_routeDurationLabel. هل نبدأ الرحلة؟ قل نعم أو لا.',
      force: true,
    );
    if (!_flowActive) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _listenOnceForCurrentStep() async {
    final spokenText = await _captureSpeech();
    if (!_flowActive) return;
    await _handleFlowSpeechInput(spokenText);
  }

  Future<bool> _ensureMicPermission() async {
    if (_micPermissionChecked) return _micPermissionGranted;
    if (!mounted) return false;

    bool granted;
    try {
      granted = await PermissionService.requestMicrophonePermission(context);
    } catch (error) {
      // The helper speaks a prompt first; if that fails, stop the voice flow
      // but allow another attempt later.
      debugPrint('Microphone permission request failed: $error');
      _voiceFlowCancelled = true;
      _voiceFlowStep = _VoiceFlowStep.idle;
      _showMessage(
        'تعذر طلب إذن الميكروفون. تحقق من الاتصال وحاول مجددًا.',
        isError: true,
      );
      return false;
    }
    _micPermissionChecked = true;
    _micPermissionGranted = granted;

    if (!granted) {
      _voiceFlowCancelled = true;
      _voiceFlowStep = _VoiceFlowStep.idle;
      _showMessage(
        'إذن الميكروفون مطلوب للتحكم الصوتي. يمكنك استخدام الأزرار بدلًا منه.',
        isError: true,
      );
    }
    return granted;
  }

  /// Listens once and returns the recognised text ('' when nothing was heard).
  ///
  /// The wait ends only on a result, an error, or the timeout. A bare
  /// "notListening" status no longer ends it, because the final result can
  /// arrive up to ~1.6 s after that status.
  Future<String> _captureSpeech() async {
    if (!_flowActive || _captureBusy) return '';
    if (!await _ensureMicPermission()) return '';
    if (!_flowActive) return '';

    _captureBusy = true;
    final completer = Completer<String>();
    _captureCompleter = completer;

    void finishWith(String text) {
      if (!completer.isCompleted) completer.complete(text.trim());
    }

    try {
      // Let the end of the spoken prompt fade so the mic does not hear it.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (!_flowActive) return '';

      if (mounted) setState(() => _isListening = true);

      final started = await SpeechRecognitionService.instance.startListening(
        onResult: finishWith,
        onStatus: (status) {
          if (!mounted) return;
          setState(() => _isListening = status == 'listening');
        },
        onError: (_) => finishWith(''),
        localeId: SpeechRecognitionService.instance.arabicLocaleId,
        useLastPartialOnStop: true,
      );

      if (!started) return '';

      try {
        return await completer.future.timeout(const Duration(seconds: 10));
      } on TimeoutException {
        if (!_homeIsCurrent) return '';
        // Stopping flushes whatever was already recognised.
        await SpeechRecognitionService.instance.stopListening();
        return completer.isCompleted ? await completer.future : '';
      }
    } finally {
      _captureBusy = false;
      if (identical(_captureCompleter, completer)) _captureCompleter = null;
      // Another page may already own the shared microphone when a Home turn
      // ends, so only stop it while Home is still the current page.
      if (_homeIsCurrent) {
        await SpeechRecognitionService.instance.stopListening();
      }
      if (mounted) setState(() => _isListening = false);
    }
  }

  Future<void> _cancelVoiceFlow() async {
    _voiceFlowCancelled = true;
    _voiceFlowStep = _VoiceFlowStep.idle;

    final pendingCapture = _captureCompleter;
    if (pendingCapture != null && !pendingCapture.isCompleted) {
      pendingCapture.complete('');
    }

    await VoiceFeedbackService.instance.stop();
    await SpeechRecognitionService.instance.cancelListening();
    if (mounted) setState(() => _isListening = false);
  }

  String _normalizeArabic(String text) {
    return text
        .replaceAll(RegExp(r'[\u064B-\u0652\u0640]'), '')
        .replaceAll(RegExp(r'[أإآ]'), 'ا')
        .replaceAll('ى', 'ي')
        .replaceAll(RegExp(r'[.,،؛:!?؟"“”()\[\]{}]'), ' ')
        .trim()
        .toLowerCase();
  }

  bool _containsWord(String text, Set<String> words) {
    return _normalizeArabic(text)
        .split(RegExp(r'\s+'))
        .any((word) => words.contains(word));
  }

  bool _isNoReply(String text) => _containsWord(text, _noWords);

  bool _isYesReply(String text) => _containsWord(text, _yesWords);

  Future<void> _retryVoiceStep([_VoiceFlowStep? step]) async {
    final target = step ?? _voiceFlowStep;
    _voiceFailedAttempts++;

    if (_voiceFailedAttempts >= 3) {
      _voiceFlowStep = _VoiceFlowStep.idle;
      await _speakGuidance(
        'لم أتمكن من فهم الصوت. يمكنك استخدام الأزرار على الشاشة، أو الضغط على المايك للمحاولة مجددًا.',
        force: true,
      );
      return;
    }

    switch (target) {
      case _VoiceFlowStep.awaitingModeChoice:
        await _promptAndListenForModeChoice();
        break;
      case _VoiceFlowStep.awaitingStayOrNavigate:
        await _promptAndListenForStayOrNavigate();
        break;
      case _VoiceFlowStep.awaitingNavigationTarget:
        await _promptAndListenForNavigationTarget();
        break;
      case _VoiceFlowStep.awaitingStartChoice:
        await _promptAndListenForStartPoint();
        break;
      case _VoiceFlowStep.awaitingDestination:
        await _promptAndListenForDestination();
        break;
      case _VoiceFlowStep.awaitingDestinationConfirmation:
        await _promptAndListenForDestinationConfirmation();
        break;
      case _VoiceFlowStep.awaitingStartTripConfirmation:
        await _promptAndListenForTripStartConfirmation();
        break;
      case _VoiceFlowStep.idle:
        break;
    }
  }

  Future<void> _handleFlowSpeechInput(String spokenText) async {
    if (!_flowActive) return;
    final clean = spokenText.trim();

    if (clean.isEmpty) {
      await _retryVoiceStep();
      return;
    }

    switch (_voiceFlowStep) {
      case _VoiceFlowStep.awaitingModeChoice:
        await _onModeChoiceSpoken(clean);
        break;
      case _VoiceFlowStep.awaitingStayOrNavigate:
        await _onStayOrNavigateSpoken(clean);
        break;
      case _VoiceFlowStep.awaitingNavigationTarget:
        await _onNavigationTargetSpoken(clean);
        break;
      case _VoiceFlowStep.awaitingStartChoice:
        await _onStartChoiceSpoken(clean);
        break;
      case _VoiceFlowStep.awaitingDestination:
        await _onDestinationSpoken(clean);
        break;
      case _VoiceFlowStep.awaitingDestinationConfirmation:
        await _onDestinationConfirmationSpoken(clean);
        break;
      case _VoiceFlowStep.awaitingStartTripConfirmation:
        await _onTripConfirmationSpoken(clean);
        break;
      case _VoiceFlowStep.idle:
        break;
    }
  }

  Future<void> _onModeChoiceSpoken(String spoken) async {
    final normalized = _normalizeArabic(spoken);
    final wantsManual = normalized.contains('يدو');
    final wantsVoice = normalized.contains('صوت');

    if (wantsManual && !wantsVoice) {
      _voiceFlowStep = _VoiceFlowStep.idle;
      _voiceFailedAttempts = 0;
      await _speakGuidance(
        'تم اختيار الإدخال اليدوي. استخدم الأزرار على الشاشة، وإذا غيّرت رأيك اضغط على المايك.',
        force: true,
      );
      return;
    }

    if (wantsVoice && !wantsManual) {
      _voiceFailedAttempts = 0;
      await _promptAndListenForStayOrNavigate();
      return;
    }

    await _retryVoiceStep(_VoiceFlowStep.awaitingModeChoice);
  }

  Future<void> _onStayOrNavigateSpoken(String spoken) async {
    final normalized = _normalizeArabic(spoken);
    final wantsNavigate =
        normalized.contains('انتق') || normalized.contains('اخري');
    final wantsStay = normalized.contains('ابق') ||
        normalized.contains('بقاء') ||
        normalized.contains('اكمل') ||
        normalized.contains('ابقى') ||
        normalized.contains('ابقا') ||
        normalized.contains('استمر');

    if (wantsStay && !wantsNavigate) {
      _voiceFailedAttempts = 0;
      await _promptAndListenForStartPoint();
      return;
    }

    if (wantsNavigate && !wantsStay) {
      _voiceFailedAttempts = 0;
      await _promptAndListenForNavigationTarget();
      return;
    }

    await _retryVoiceStep(_VoiceFlowStep.awaitingStayOrNavigate);
  }

  _VoiceTarget? _parseNavigationTarget(String normalized, bool signedIn) {
    if (!signedIn &&
        (normalized.contains('انشاء') ||
            normalized.contains('انشئ') ||
            normalized.contains('جديد'))) {
      return _VoiceTarget.signup;
    }
    if (!signedIn && normalized.contains('دخول')) return _VoiceTarget.login;
    if (signedIn && normalized.contains('خروج')) return _VoiceTarget.logout;
    if (normalized.contains('مفضل')) return _VoiceTarget.favorites;
    if (normalized.contains('ملف') ||
        normalized.contains('شخصي') ||
        normalized.contains('بروفايل')) {
      return _VoiceTarget.profile;
    }
    return null;
  }

  String _targetName(_VoiceTarget target) {
    switch (target) {
      case _VoiceTarget.favorites:
        return 'الأماكن المفضلة';
      case _VoiceTarget.profile:
        return 'الملف الشخصي';
      case _VoiceTarget.login:
        return 'تسجيل الدخول';
      case _VoiceTarget.signup:
        return 'إنشاء حساب';
      case _VoiceTarget.logout:
        return 'تسجيل الخروج';
    }
  }

  Future<void> _onNavigationTargetSpoken(String spoken) async {
    final normalized = _normalizeArabic(spoken);

    if (normalized.contains('رئيس') || normalized.contains('خريط')) {
      _voiceFailedAttempts = 0;
      await _speakGuidance('أنت بالفعل في الصفحة الرئيسية.', force: true);
      await _promptAndListenForStartPoint();
      return;
    }

    final signedIn = FirebaseAuth.instance.currentUser != null;
    final target = _parseNavigationTarget(normalized, signedIn);
    if (target == null) {
      await _retryVoiceStep(_VoiceFlowStep.awaitingNavigationTarget);
      return;
    }

    _voiceFailedAttempts = 0;
    await _navigateByVoice(target);
  }

  Future<void> _navigateByVoice(_VoiceTarget target) async {
    await _speakGuidance('جاري فتح ${_targetName(target)}.', force: true);
    if (!mounted) return;

    // End this page's voice flow first: the next page starts its own session.
    _voiceFlowStep = _VoiceFlowStep.idle;
    _voiceFlowCancelled = true;
    await SpeechRecognitionService.instance.cancelListening();
    if (!mounted) return;

    // Not awaited: the flow must finish now, not when the page is closed.
    switch (target) {
      case _VoiceTarget.favorites:
        unawaited(_openFavoritesPage());
        break;
      case _VoiceTarget.profile:
        unawaited(_openProfilePage());
        break;
      case _VoiceTarget.login:
        unawaited(_openLoginPage());
        break;
      case _VoiceTarget.signup:
        unawaited(_openSignupPage());
        break;
      case _VoiceTarget.logout:
        _openLogoutDialog();
        break;
    }
  }

  Future<void> _onStartChoiceSpoken(String spoken) async {
    final normalized = _normalizeArabic(spoken);
    const currentLocationHints = [
      'موقعي',
      'الحالي',
      'الافتراضي',
      'نفس المكان',
      'هنا',
    ];
    final wantsCurrentLocation = currentLocationHints.any(normalized.contains);

    if (wantsCurrentLocation) {
      _voiceFailedAttempts = 0;
      await _useCurrentLocationAsStart();
      if (!_flowActive) return;

      if (_currentLocation == null) {
        await _speakGuidance(
          'تعذر تحديد موقعك الحالي. قل اسم مكان آخر كنقطة بداية.',
          force: true,
        );
        await _retryVoiceStep(_VoiceFlowStep.awaitingStartChoice);
        return;
      }

      await _speakGuidance(
        'سيتم استخدام موقعك الحالي كنقطة بداية.',
        force: true,
      );
      await _promptAndListenForDestination();
      return;
    }

    // A named place was spoken: search it and use the nearest result.
    List<Map<String, dynamic>> results;
    try {
      results = await _fetchPlaces(spoken);
    } catch (error) {
      debugPrint('Voice start search failed: $error');
      if (!_flowActive) return;
      await _speakGuidance(
        error is _PlaceSearchException
            ? error.message
            : 'تعذر الاتصال بخدمة البحث.',
        force: true,
      );
      await _retryVoiceStep(_VoiceFlowStep.awaitingStartChoice);
      return;
    }
    if (!_flowActive) return;

    if (results.isEmpty) {
      await _speakGuidance('لم أجد هذا المكان. حاول مرة أخرى.', force: true);
      await _retryVoiceStep(_VoiceFlowStep.awaitingStartChoice);
      return;
    }

    _voiceFailedAttempts = 0;
    final chosen = results.first;
    _searchingForStart = true;
    await _selectPrediction(chosen);
    if (!_flowActive) return;
    await _speakGuidance(
      'تم تحديد نقطة البداية: ${_placeName(chosen)}.',
      force: true,
    );
    await _promptAndListenForDestination();
  }

  Future<void> _onDestinationSpoken(String spoken) async {
    _searchingForStart = false;
    _destinationController.value = TextEditingValue(
      text: spoken,
      selection: TextSelection.collapsed(offset: spoken.length),
    );
    if (mounted) {
      setState(() {
        _selectedDestination = null;
        _predictions = [];
        _searchMessage = null;
        _clearRouteVisuals();
        _markers.removeWhere(
          (marker) => marker.markerId.value == 'destination_marker',
        );
      });
    }

    List<Map<String, dynamic>> results;
    try {
      results = await _fetchPlaces(spoken);
    } catch (error) {
      debugPrint('Voice destination search failed: $error');
      if (!_flowActive) return;
      await _speakGuidance(
        error is _PlaceSearchException
            ? error.message
            : 'تعذر الاتصال بخدمة البحث.',
        force: true,
      );
      await _retryVoiceStep(_VoiceFlowStep.awaitingDestination);
      return;
    }
    if (!_flowActive) return;

    if (results.isEmpty) {
      if (mounted) {
        setState(() {
          _searchMessage = 'لم يتم العثور على أماكن مطابقة. جرّب اسمًا آخر.';
        });
      }
      await _speakGuidance(
        'لم أجد وجهة بهذا الاسم. حاول مرة أخرى.',
        force: true,
      );
      await _retryVoiceStep(_VoiceFlowStep.awaitingDestination);
      return;
    }

    if (mounted) setState(() => _predictions = results);
    _voiceFailedAttempts = 0;
    _pendingVoiceDestination = results.first;
    await _promptAndListenForDestinationConfirmation();
  }

  Future<void> _onDestinationConfirmationSpoken(String spoken) async {
    final candidate = _pendingVoiceDestination;
    if (candidate == null) {
      await _promptAndListenForDestination();
      return;
    }

    if (_isNoReply(spoken)) {
      _pendingVoiceDestination = null;
      _voiceFailedAttempts = 0;
      if (mounted) {
        setState(() {
          _predictions = [];
          _destinationController.clear();
        });
      }
      await _promptAndListenForDestination();
      return;
    }

    if (_isYesReply(spoken)) {
      _pendingVoiceDestination = null;
      _voiceFailedAttempts = 0;
      _searchingForStart = false;
      await _selectPrediction(candidate);
      if (!_flowActive) return;

      await _speakGuidance('تم اختيار الوجهة. جاري حساب المسار.', force: true);
      if (!_flowActive) return;

      await _calculateAndDrawRoute();
      if (!_flowActive) return;

      if (_routePoints.isEmpty) {
        // The failure was already announced. Ask for another place only when
        // the problem is this route; if the service itself failed, asking
        // again would just repeat the same error.
        if (_lastRouteFailure == OrsFailureKind.noRoute) {
          await _promptAndListenForDestination();
        } else {
          _voiceFlowStep = _VoiceFlowStep.idle;
        }
        return;
      }
      await _promptAndListenForTripStartConfirmation();
      return;
    }

    await _retryVoiceStep(_VoiceFlowStep.awaitingDestinationConfirmation);
  }

  Future<void> _onTripConfirmationSpoken(String spoken) async {
    if (_isNoReply(spoken)) {
      _voiceFlowStep = _VoiceFlowStep.idle;
      await _speakGuidance('تم إلغاء بدء الرحلة.', force: true);
      return;
    }

    if (_isYesReply(spoken)) {
      _voiceFlowStep = _VoiceFlowStep.idle;
      _voiceFailedAttempts = 0;
      await _startTrip();
      return;
    }

    await _retryVoiceStep(_VoiceFlowStep.awaitingStartTripConfirmation);
  }

  // ---------------------------------------------------------------------------
  // Permissions and location
  // ---------------------------------------------------------------------------

  Future<void> _requestPermissionsAndLoadLocation() async {
    bool granted;
    try {
      granted = await PermissionService.requestLocationPermission(context);
    } catch (error) {
      debugPrint('Location permission request failed: $error');
      granted = false;
    }
    if (!mounted) return;

    setState(() => _locationPermissionGranted = granted);
    if (!granted) {
      _showMessage(
        'يمكنك تحديد نقطة بداية يدويًا، لكن استخدام موقعك الحالي يتطلب إذن الموقع.',
      );
      return;
    }

    await _loadCurrentLocation(moveCamera: true);
  }

  Future<void> _loadCurrentLocation({required bool moveCamera}) async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        if (mounted) {
          _showMessage(
            'خدمة الموقع متوقفة. فعّلها أو اختر نقطة بداية على الخريطة.',
          );
        }
        return;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (mounted) {
          _showMessage('إذن الموقع غير متاح. يمكنك تحديد نقطة البداية يدويًا.');
        }
        return;
      }

      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 12),
        ),
      );
      final current = LatLng(position.latitude, position.longitude);
      if (!mounted) return;
      setState(() => _currentLocation = current);

      if (moveCamera && _mapController != null) {
        await _mapController!.animateCamera(
          CameraUpdate.newLatLngZoom(current, 16),
        );
      }
    } catch (error) {
      debugPrint('Unable to retrieve current location: $error');
      if (mounted) {
        _showMessage(
          'تعذر تحديد موقعك الحالي. اختر نقطة البداية من الخريطة أو تحقق من إذن الموقع.',
        );
      }
    }
  }

  void _showMessage(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: isError ? Colors.red.shade700 : null,
        ),
      );
  }

  Future<void> _promptSignIn() async {
    final choice = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('تسجيل الدخول مطلوب'),
        content: const Text(
          'سجّل الدخول أو أنشئ حسابًا لحفظ الرحلات والبيانات الشخصية.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('لاحقًا'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, 'signup'),
            child: const Text('إنشاء حساب'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, 'login'),
            child: const Text('تسجيل الدخول'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    final page = choice == 'signup' ? const SignupPage() : const LoginPage();
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => page),
    );
  }

  void _clearRouteVisuals() {
    _routePoints = [];
    _polylines.clear();
    _routeDistanceMeters = 0;
    _routeDistanceLabel = '';
    _routeDurationLabel = '';
    _routeStartLocation = null;
  }

  Future<void> _speakGuidance(
    String message, {
    bool force = false,
    bool allowWhenCovered = false,
  }) async {
    if (!_voiceGuidanceEnabled && !force) return;
    final clean = message.trim();
    if (clean.isEmpty || !mounted) return;
    // Do not talk over another page, unless a trip is running (turn-by-turn
    // guidance must continue) or the caller explicitly allows it.
    if (!allowWhenCovered && !_isNavigating && !_homeIsCurrent) return;

    _speakingCount++;
    setState(() {
      _currentInstructionText = clean;
      _isSpeakingGuidance = true;
    });
    try {
      await VoiceFeedbackService.instance.speak(clean);
    } catch (error) {
      // A failed TTS request must never break the flow or navigation.
      debugPrint('Voice guidance failed: $error');
    } finally {
      _speakingCount = math.max(0, _speakingCount - 1);
      if (mounted) {
        setState(() => _isSpeakingGuidance = _speakingCount > 0);
      }
    }
  }

  double _bearingBetween(LatLng from, LatLng to) {
    final lat1 = from.latitude * math.pi / 180.0;
    final lat2 = to.latitude * math.pi / 180.0;
    final dLng = (to.longitude - from.longitude) * math.pi / 180.0;
    final y = math.sin(dLng) * math.cos(lat2);
    final x = math.cos(lat1) * math.sin(lat2) -
        math.sin(lat1) * math.cos(lat2) * math.cos(dLng);
    return (math.atan2(y, x) * 180.0 / math.pi + 360.0) % 360.0;
  }

  List<dynamic> _extractTurns(List<LatLng> points) {
    if (points.length < 3) return [];
    final steps = <dynamic>[];
    for (var i = 1; i < points.length - 1; i++) {
      final dist = Geolocator.distanceBetween(
        points[i - 1].latitude,
        points[i - 1].longitude,
        points[i].latitude,
        points[i].longitude,
      );
      if (dist < 12) continue;

      final b1 = _bearingBetween(points[i - 1], points[i]);
      final b2 = _bearingBetween(points[i], points[i + 1]);
      final angle = ((b2 - b1 + 540.0) % 360.0) - 180.0;

      String? spoken;
      if (angle >= 30 && angle <= 150) {
        spoken = 'اتجه يمينًا';
      } else if (angle <= -30 && angle >= -150) {
        spoken = 'اتجه يسارًا';
      }

      if (spoken != null) {
        steps.add({
          'point': points[i],
          'spoken': spoken,
          'warned': false,
          'done': false,
        });
      }
    }
    return steps;
  }

  // ---------------------------------------------------------------------------
  // Place search
  // ---------------------------------------------------------------------------

  void _onStartSearchChanged(String value) {
    if (_isNavigating) return;
    _searchingForStart = true;
    _onSearchInputChanged(value, isStart: true);
  }

  void _onDestinationSearchChanged(String value) {
    if (_isNavigating) return;
    _searchingForStart = false;
    _onSearchInputChanged(value, isStart: false);
  }

  void _onSearchInputChanged(String input, {required bool isStart}) {
    _searchDebounce?.cancel();
    final requestId = ++_searchRequestId;

    setState(() {
      _predictions = [];
      _searchMessage = null;
      _clearRouteVisuals();
      if (isStart) {
        _selectedStartLocation = null;
        _markers.removeWhere(
          (marker) => marker.markerId.value == 'start_marker',
        );
      } else {
        _selectedDestination = null;
        _markers.removeWhere(
          (marker) => marker.markerId.value == 'destination_marker',
        );
      }
    });

    final query = input.trim();
    if (query.isEmpty) return;

    if (_geoapifyApiKey.trim().isEmpty) {
      setState(
        () => _searchMessage = 'يلزم إعداد مفتاح خدمة البحث عن الأماكن.',
      );
      return;
    }

    _searchDebounce = Timer(
      const Duration(milliseconds: 350),
      () => _searchPlaces(query, requestId: requestId),
    );
  }

  /// Calls Geoapify and returns the cleaned, distance-sorted results.
  /// Throws [_PlaceSearchException] for API errors and other exceptions
  /// for connection problems.
  Future<List<Map<String, dynamic>>> _fetchPlaces(String query) async {
    final anchor = _selectedStartLocation ?? _currentLocation;
    final queryParams = <String, String>{
      'text': query,
      'lang': 'ar',
      'filter': 'countrycode:sa',
      'format': 'geojson',
      'limit': '8',
      'apiKey': _geoapifyApiKey.trim(),
    };
    if (anchor != null) {
      queryParams['bias'] = 'proximity:${anchor.longitude},${anchor.latitude}';
    }
    final uri = Uri.https(
      'api.geoapify.com',
      '/v1/geocode/autocomplete',
      queryParams,
    );

    final response = await http.get(uri).timeout(const Duration(seconds: 12));
    final decoded = jsonDecode(response.body);
    final data =
        decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};

    if (response.statusCode != 200) {
      throw _PlaceSearchException(
        _geoapifyErrorMessage(response.statusCode, data),
      );
    }

    final features = data['features'] as List<dynamic>? ?? [];
    final results = <Map<String, dynamic>>[];
    for (final item in features) {
      if (item is! Map) continue;
      final feature = Map<String, dynamic>.from(item);
      final propertiesRaw = feature['properties'];
      if (propertiesRaw is! Map) continue;
      final properties = Map<String, dynamic>.from(propertiesRaw);
      final geometryRaw = feature['geometry'];
      if (geometryRaw is Map && geometryRaw['coordinates'] is List) {
        final coordinates = geometryRaw['coordinates'] as List;
        if (coordinates.length >= 2) {
          properties['lon'] ??= coordinates[0];
          properties['lat'] ??= coordinates[1];
        }
      }
      if (properties['lat'] is num &&
          properties['lon'] is num &&
          properties['place_id'] != null) {
        results.add(properties);
      }
    }

    final sortFrom = _selectedStartLocation;
    if (sortFrom != null && results.isNotEmpty) {
      double distanceTo(Map<String, dynamic> place) {
        return Geolocator.distanceBetween(
          sortFrom.latitude,
          sortFrom.longitude,
          (place['lat'] as num).toDouble(),
          (place['lon'] as num).toDouble(),
        );
      }

      results.sort((a, b) => distanceTo(a).compareTo(distanceTo(b)));
    }

    return results;
  }

  Future<void> _searchPlaces(String query, {required int requestId}) async {
    try {
      final results = await _fetchPlaces(query);
      if (!mounted || requestId != _searchRequestId) return;

      setState(() {
        _predictions = results;
        _searchMessage = results.isEmpty
            ? 'لم يتم العثور على أماكن مطابقة. جرّب اسمًا آخر.'
            : null;
      });
    } catch (error) {
      if (!mounted || requestId != _searchRequestId) return;
      debugPrint('Geoapify place search failed: $error');
      setState(() {
        _predictions = [];
        _searchMessage = error is _PlaceSearchException
            ? error.message
            : 'تعذر الاتصال بخدمة البحث. تحقق من الإنترنت وحاول مجددًا.';
      });
    }
  }

  Future<void> _selectPrediction(Map<String, dynamic> prediction) async {
    _searchDebounce?.cancel();
    _searchRequestId++;
    final latitude = prediction['lat'];
    final longitude = prediction['lon'];
    if (latitude is! num || longitude is! num) {
      _showMessage(
        'إحداثيات المكان غير صالحة. اختر مكانًا آخر.',
        isError: true,
      );
      return;
    }

    final target = LatLng(latitude.toDouble(), longitude.toDouble());
    final name = _placeName(prediction);
    final formattedAddress = prediction['formatted']?.toString().trim();
    FocusScope.of(context).unfocus();

    setState(() {
      _isSelectingPlace = true;
      _predictions = [];
      _searchMessage = null;
      _clearRouteVisuals();
      if (_searchingForStart) {
        _selectedStartLocation = target;
        _startController.text = name;
        _markers.removeWhere(
          (marker) => marker.markerId.value == 'start_marker',
        );
        _markers.add(
          Marker(
            markerId: const MarkerId('start_marker'),
            position: target,
            infoWindow: InfoWindow(title: 'نقطة البداية: $name'),
            icon: BitmapDescriptor.defaultMarkerWithHue(
              BitmapDescriptor.hueGreen,
            ),
          ),
        );
      } else {
        _selectedDestination = target;
        _selectedDestinationAddress =
            formattedAddress != null && formattedAddress.isNotEmpty
                ? formattedAddress
                : name;
        _destinationController.text = name;
        _markers.removeWhere(
          (marker) => marker.markerId.value == 'destination_marker',
        );
        _markers.add(
          Marker(
            markerId: const MarkerId('destination_marker'),
            position: target,
            infoWindow: InfoWindow(title: 'الوجهة: $name'),
            icon: BitmapDescriptor.defaultMarkerWithHue(
              BitmapDescriptor.hueRed,
            ),
          ),
        );
      }
    });

    try {
      final controller = _mapController;
      if (controller != null) {
        await controller.animateCamera(CameraUpdate.newLatLngZoom(target, 16));
      }
    } finally {
      if (mounted) setState(() => _isSelectingPlace = false);
    }
  }

  void _chooseStartOnMap(LatLng target) {
    if (_isNavigating) return;
    _searchDebounce?.cancel();
    _searchRequestId++;
    setState(() {
      _searchingForStart = true;
      _selectedStartLocation = target;
      _startController.text = 'نقطة بداية محددة على الخريطة';
      _predictions = [];
      _searchMessage = null;
      _clearRouteVisuals();
      _markers.removeWhere((marker) => marker.markerId.value == 'start_marker');
      _markers.add(
        Marker(
          markerId: const MarkerId('start_marker'),
          position: target,
          infoWindow: const InfoWindow(title: 'نقطة البداية'),
          icon: BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueGreen,
          ),
        ),
      );
    });
    _showMessage('تم تحديد نقطة البداية. اختَر الوجهة ثم احسب المسار.');
  }

  Future<void> _useCurrentLocationAsStart() async {
    _searchDebounce?.cancel();
    _searchRequestId++;
    setState(() {
      _selectedStartLocation = null;
      _startController.clear();
      _markers.removeWhere((marker) => marker.markerId.value == 'start_marker');
      _predictions = [];
      _searchMessage = null;
      _clearRouteVisuals();
    });
    if (_currentLocation == null) {
      await _loadCurrentLocation(moveCamera: true);
    } else {
      await _mapController?.animateCamera(
        CameraUpdate.newLatLngZoom(_currentLocation!, 16),
      );
    }
    if (_currentLocation == null) {
      _showMessage(
        'تعذر تحديد موقعك الحالي. تحقق من إذن الموقع وخدمة الموقع.',
        isError: true,
      );
      return;
    }
    _showMessage('سيُستخدم موقعك الحالي كنقطة بداية.');
  }

  // ---------------------------------------------------------------------------
  // Route calculation
  // ---------------------------------------------------------------------------

  Future<void> _calculateAndDrawRoute() async {
    if (_isNavigating) {
      _showMessage('أنهِ الرحلة الحالية قبل التخطيط لرحلة جديدة.');
      return;
    }

    final destination = _selectedDestination;
    if (destination == null) {
      _showMessage('ابحث عن الوجهة واخترها من نتائج البحث.', isError: true);
      return;
    }

    final startText = _startController.text.trim();
    if (startText.isNotEmpty && _selectedStartLocation == null) {
      _showMessage(
        'اختر نقطة البداية من نتائج البحث أو اترك الحقل فارغًا لاستخدام موقعك الحالي.',
        isError: true,
      );
      return;
    }

    var start = _selectedStartLocation;
    if (start == null) {
      start = _currentLocation;
      if (start == null && _locationPermissionGranted) {
        await _loadCurrentLocation(moveCamera: false);
        start = _currentLocation;
      }
    }

    if (start == null) {
      _showMessage(
        'تعذر تحديد نقطة البداية. فعّل إذن الموقع أو اختر نقطة بداية على الخريطة.',
        isError: true,
      );
      unawaited(
        _speakGuidance(
          'تعذر تحديد نقطة البداية. فعّل خدمة الموقع أو اختر نقطة بداية.',
          force: true,
        ),
      );
      return;
    }
    final LatLng startLocation = start;

    setState(() {
      _isCalculatingRoute = true;
      _searchMessage = null;
    });

    try {
      final result = await _orsService.getPedestrianRouteWithDistance(
        startLocation,
        destination,
      );
      if (!mounted) return;
      _lastRouteFailure = result.failure;
      final points = result.points;
      if (points.isEmpty) {
        // The message depends on the real cause (no route, service down,
        // bad key, quota...) instead of always saying "no route".
        final failureMessage = result.userMessage.isNotEmpty
            ? result.userMessage
            : 'لا يتوفر مسار مشاة لهذا الاختيار.';
        setState(() {
          _clearRouteVisuals();
          _isCalculatingRoute = false;
          _searchMessage = failureMessage;
        });
        _showMessage(failureMessage, isError: true);
        await _speakGuidance(failureMessage, force: true);
        return;
      }

      // Prefer the distance and walking time reported by ORS; fall back to
      // the polyline length and a 1.2 m/s estimate only if they are missing.
      final distanceMeters = result.distanceMeters > 0
          ? result.distanceMeters
          : _calculatePolylineDistance(points);
      _turnSteps = _extractTurns(points);
      _currentInstructionText =
          'تم رسم المسار. اضغط بدء الرحلة للتوجيه الصوتي.';

      final durationSeconds = result.durationSeconds > 0
          ? result.durationSeconds
          : distanceMeters / 1.2;
      final estimatedMinutes = (durationSeconds / 60).ceil();

      setState(() {
        _routePoints = points;
        _routeStartLocation = startLocation;
        _routeDistanceMeters = distanceMeters;
        _routeDistanceLabel = _formatDistance(distanceMeters);
        _routeDurationLabel = _formatDuration(estimatedMinutes);
        _polylines
          ..clear()
          ..add(
            Polyline(
              polylineId: const PolylineId('pedestrian_route'),
              points: points,
              color: const Color(0xFF155EEF),
              width: 6,
            ),
          );
        _markers.removeWhere(
          (marker) =>
              marker.markerId.value == 'start_marker' ||
              marker.markerId.value == 'destination_marker',
        );
        _markers.add(
          Marker(
            markerId: const MarkerId('start_marker'),
            position: startLocation,
            infoWindow: const InfoWindow(title: 'نقطة البداية'),
            icon: BitmapDescriptor.defaultMarkerWithHue(
              BitmapDescriptor.hueGreen,
            ),
          ),
        );
        _markers.add(
          Marker(
            markerId: const MarkerId('destination_marker'),
            position: destination,
            infoWindow: const InfoWindow(title: 'الوجهة'),
            icon: BitmapDescriptor.defaultMarkerWithHue(
              BitmapDescriptor.hueRed,
            ),
          ),
        );
      });
      await _fitRouteToCamera(points);

      // Inside the voice flow the summary is spoken together with the
      // "start the trip?" question, so only announce it here otherwise.
      if (!_isVoiceFlowRunning) {
        unawaited(
          _speakGuidance(
            'تم رسم المسار. المسافة $_routeDistanceLabel والوقت المتوقع $_routeDurationLabel. اضغط بدء الرحلة.',
          ),
        );
      }
    } catch (error) {
      debugPrint('ORS route request failed: $error');
      if (mounted) {
        _showMessage(
          'تعذر حساب المسار. تحقق من اتصال الإنترنت وإعدادات ORS.',
          isError: true,
        );
        unawaited(
          _speakGuidance(
            'تعذر حساب المسار. تحقق من اتصال الإنترنت وحاول مجددًا.',
            force: true,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isCalculatingRoute = false);
    }
  }

  double _calculatePolylineDistance(List<LatLng> points) {
    var totalMeters = 0.0;
    for (var i = 1; i < points.length; i++) {
      totalMeters += Geolocator.distanceBetween(
        points[i - 1].latitude,
        points[i - 1].longitude,
        points[i].latitude,
        points[i].longitude,
      );
    }
    return totalMeters;
  }

  String _formatDistance(double meters) {
    if (meters < 1000) return '${meters.round()} م';
    return '${(meters / 1000).toStringAsFixed(2)} كم';
  }

  String _formatDuration(int minutes) {
    if (minutes < 1) return 'أقل من دقيقة';
    if (minutes < 60) return '$minutes دقيقة تقريبًا';
    final hours = minutes ~/ 60;
    final remainingMinutes = minutes % 60;
    if (remainingMinutes == 0) return '$hours ساعة تقريبًا';
    return '$hours ساعة و$remainingMinutes دقيقة تقريبًا';
  }

  Future<void> _fitRouteToCamera(List<LatLng> points) async {
    final controller = _mapController;
    if (controller == null || points.isEmpty) return;

    var minLat = points.first.latitude;
    var maxLat = points.first.latitude;
    var minLng = points.first.longitude;
    var maxLng = points.first.longitude;
    for (final point in points.skip(1)) {
      if (point.latitude < minLat) minLat = point.latitude;
      if (point.latitude > maxLat) maxLat = point.latitude;
      if (point.longitude < minLng) minLng = point.longitude;
      if (point.longitude > maxLng) maxLng = point.longitude;
    }

    if ((maxLat - minLat).abs() < 0.0001 && (maxLng - minLng).abs() < 0.0001) {
      await controller.animateCamera(
        CameraUpdate.newLatLngZoom(points.first, 16),
      );
      return;
    }

    await controller.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(
          southwest: LatLng(minLat, minLng),
          northeast: LatLng(maxLat, maxLng),
        ),
        72,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Trip lifecycle
  // ---------------------------------------------------------------------------

  Future<void> _startTrip() async {
    if (_isNavigating ||
        _routePoints.isEmpty ||
        _routeStartLocation == null ||
        _selectedDestination == null) {
      _showMessage('احسب المسار أولًا قبل بدء الرحلة.', isError: true);
      return;
    }
    if (!_locationPermissionGranted ||
        !await Geolocator.isLocationServiceEnabled()) {
      _showMessage(
        'يجب تفعيل خدمة الموقع والسماح بالوصول إلى الموقع لبدء التنقل.',
        isError: true,
      );
      unawaited(
        _speakGuidance(
          'يجب تفعيل خدمة الموقع لبدء التنقل.',
          force: true,
        ),
      );
      return;
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      unawaited(
        _speakGuidance('يلزم تسجيل الدخول لبدء الرحلة.', force: true),
      );
      await _promptSignIn();
      return;
    }

    try {
      final firestore = FirebaseFirestore.instance;
      final session = firestore.collection('navigationSessions').doc();

      await session.set({
        'userRef': firestore.collection('User').doc(user.uid),
        'startLocation': GeoPoint(
          _routeStartLocation!.latitude,
          _routeStartLocation!.longitude,
        ),
        'destination': GeoPoint(
          _selectedDestination!.latitude,
          _selectedDestination!.longitude,
        ),
        'startedAt': FieldValue.serverTimestamp(),
        'endedAt': null,
        'status': 'active',
        'distance': _routeDistanceMeters,
      });

      if (!mounted) return;

      // Rebuild the turn list for EVERY trip: the "warned"/"done" flags of a
      // previous trip on the same route must not carry over.
      _turnSteps = _extractTurns(_routePoints);

      setState(() {
        _activeSessionId = session.id;
        _isNavigating = true;
        _isFinishingTrip = false;
        _followUserCamera = true;
      });
      final firstSpoken = _turnSteps.isNotEmpty
          ? 'بدأت الرحلة. التوجيه التالي: ${_turnSteps.first['spoken']}.'
          : 'بدأت الرحلة. سر للأمام واتبع المسار.';
      unawaited(_speakGuidance(firstSpoken));
      _startLocationTracking();
      _showMessage('بدأت الرحلة. انتبه للتوجيهات واتبع المسار المعروض.');
    } catch (error) {
      debugPrint('Failed to create navigation session: $error');
      if (mounted) {
        _showMessage(
          'تعذر حفظ الرحلة. تحقق من اتصال الإنترنت وصلاحيات قاعدة البيانات.',
          isError: true,
        );
        unawaited(
          _speakGuidance('تعذر بدء الرحلة. تحقق من الاتصال بالإنترنت.',
              force: true),
        );
      }
    }
  }

  void _startLocationTracking() {
    _positionSubscription?.cancel();
    _positionSubscription = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 5,
      ),
    ).listen(
      _handlePositionUpdate,
      onError: (Object error) {
        debugPrint('Navigation location stream failed: $error');
        if (mounted && _isNavigating) {
          const message =
              'توقف تحديث الموقع؛ قد تتأثر متابعة الرحلة. تحقق من إذن الموقع.';
          _showMessage(message, isError: true);
          unawaited(_speakGuidance(message, force: true));
        }
      },
    );

    // Turning the device location off mid-trip does not always raise a stream
    // error, so listen to the service status as well.
    _serviceStatusSub?.cancel();
    _serviceStatusSub = Geolocator.getServiceStatusStream().listen(
      (status) {
        if (!mounted || !_isNavigating) return;
        if (status == ServiceStatus.disabled) {
          const message = 'تم إيقاف خدمة الموقع. قد تتأثر الملاحة مؤقتًا.';
          _showMessage(message, isError: true);
          unawaited(_speakGuidance(message, force: true));
        } else {
          const message = 'عادت خدمة الموقع. تستمر الملاحة.';
          _showMessage(message);
          unawaited(_speakGuidance(message, force: true));
        }
      },
      onError: (Object error) {
        debugPrint('Location service status stream failed: $error');
      },
    );
  }

  Future<void> _stopLocationTracking() async {
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    await _serviceStatusSub?.cancel();
    _serviceStatusSub = null;
  }

  void _handlePositionUpdate(Position position) {
    if (!mounted) return;
    final current = LatLng(position.latitude, position.longitude);
    setState(() => _currentLocation = current);
    if (position.heading >= 0 && position.heading <= 360) {
      _currentHeading = position.heading;
    }
    if (_isNavigating && _followUserCamera && _mapController != null) {
      _lastAutoCameraMove = DateTime.now();
      unawaited(
        _mapController!.animateCamera(
          CameraUpdate.newCameraPosition(
            CameraPosition(
              target: current,
              zoom: 18,
              bearing: _currentHeading,
              tilt: 40,
            ),
          ),
        ),
      );
    }
    if (_isNavigating && !_isFinishingTrip) {
      for (final step in _turnSteps) {
        final pt = step['point'] as LatLng;
        final d = Geolocator.distanceBetween(
          current.latitude,
          current.longitude,
          pt.latitude,
          pt.longitude,
        );
        // "Now" is urgent: it interrupts any message still playing.
        if (step['done'] == false && d <= 15) {
          step['done'] = true;
          step['warned'] = true;
          unawaited(_speakGuidance('الآن ${step['spoken']}'));
          break;
        }
        if (step['warned'] == false &&
            d > 15 &&
            d <= 40 &&
            !_isSpeakingGuidance) {
          step['warned'] = true;
          unawaited(_speakGuidance('بعد ${d.round()} متر ${step['spoken']}'));
          break;
        }
      }
    }

    if (_isNavigating && !_isFinishingTrip && _selectedDestination != null) {
      final distanceToDestination = Geolocator.distanceBetween(
        current.latitude,
        current.longitude,
        _selectedDestination!.latitude,
        _selectedDestination!.longitude,
      );
      if (distanceToDestination <= 25) {
        unawaited(_finishTrip(reachedDestination: true));
      }
    }
  }

  Future<void> _finishTrip({
    bool reachedDestination = false,
    bool cancelled = false,
  }) async {
    if (!_isNavigating || _isFinishingTrip) return;
    setState(() => _isFinishingTrip = true);

    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      final sessionId = _activeSessionId;
      if (uid == null || sessionId == null) {
        throw StateError('Active navigation session was not found.');
      }

      await FirebaseFirestore.instance
          .collection('navigationSessions')
          .doc(sessionId)
          .update({
        'endedAt': FieldValue.serverTimestamp(),
        'status': cancelled ? 'cancelled' : 'completed',
      });

      await _stopLocationTracking();
      if (!mounted) return;
      setState(() {
        _isNavigating = false;
        _isFinishingTrip = false;
        _activeSessionId = null;
      });

      final endMessage = reachedDestination
          ? 'وصلت إلى وجهتك. اكتملت الرحلة.'
          : cancelled
              ? 'تم إلغاء الرحلة.'
              : 'تم إنهاء الرحلة وحفظ وقت الانتهاء.';
      _showMessage(endMessage);
      unawaited(
        _speakGuidance(endMessage, force: true, allowWhenCovered: true),
      );
    } catch (error) {
      debugPrint('Failed to finish navigation session: $error');
      if (mounted) {
        setState(() => _isFinishingTrip = false);
        _showMessage('تعذر حفظ انتهاء الرحلة. حاول مجددًا.', isError: true);
        unawaited(
          _speakGuidance('تعذر حفظ انتهاء الرحلة. حاول مجددًا.', force: true),
        );
      }
    }
  }

  /// Mic button: starts the guided voice flow at the destination step.
  Future<void> _startVoiceDestinationSearch() async {
    if (!_homeIsCurrent ||
        _isNavigating ||
        _isCalculatingRoute ||
        _isListening ||
        _isVoiceFlowRunning) {
      return;
    }

    _isVoiceFlowRunning = true;
    _voiceFlowCancelled = false;
    _voiceFailedAttempts = 0;
    try {
      await _promptAndListenForDestination();
    } catch (error) {
      debugPrint('Unable to run voice destination search: $error');
      if (mounted) {
        setState(() => _isListening = false);
        _showMessage('تعذر تشغيل البحث الصوتي. حاول مرة أخرى.', isError: true);
      }
    } finally {
      _isVoiceFlowRunning = false;
    }
  }

  String _geoapifyErrorMessage(int statusCode, Map<String, dynamic> data) {
    if (statusCode == 401 || statusCode == 403) {
      return 'مفتاح خدمة البحث غير صالح أو لا يسمح بهذا الطلب.';
    }
    if (statusCode == 429) {
      return 'وصلت خدمة البحث إلى حد الاستخدام. حاول لاحقًا.';
    }
    final message = data['message']?.toString();
    return message != null && message.isNotEmpty
        ? message
        : 'تعذر البحث الآن (رمز الخطأ $statusCode).';
  }

  String _placeName(Map<String, dynamic> place) {
    final name = place['name']?.toString().trim();
    if (name != null && name.isNotEmpty) return name;
    final address = place['address_line1']?.toString().trim();
    if (address != null && address.isNotEmpty) return address;
    final formatted = place['formatted']?.toString().trim();
    if (formatted != null && formatted.isNotEmpty) return formatted;
    return 'المكان المحدد';
  }

  Future<void> _cancelTripWithConfirmation() async {
    final shouldCancel = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('إلغاء الرحلة؟'),
        content: const Text('سيتم تسجيل هذه الرحلة كملغاة.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('متابعة الرحلة'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('إلغاء الرحلة'),
          ),
        ],
      ),
    );
    if (shouldCancel == true) await _finishTrip(cancelled: true);
  }

  Future<void> _saveFavoriteLocation() async {
    if (_selectedDestination == null) {
      _showMessage('اختر وجهة أولاً', isError: true);
      return;
    }

    if (FirebaseAuth.instance.currentUser == null) {
      await _promptSignIn();
      return;
    }

    try {
      await _favoriteService.addFavorite(
        placeName: _destinationController.text.trim(),
        address:
            _selectedDestinationAddress ?? _destinationController.text.trim(),
        latitude: _selectedDestination!.latitude,
        longitude: _selectedDestination!.longitude,
      );

      _showMessage('تمت إضافة الموقع إلى المفضلة');
    } catch (e) {

   
      _showMessage('فشل حفظ الموقع في المفضلة', isError: true);
    }
  }

  Future<void> _applyFavoriteResult(Map<dynamic, dynamic> result) async {
    final latitude = result['latitude'];
    final longitude = result['longitude'];
    if (latitude is! num || longitude is! num) return;

    final destination = LatLng(latitude.toDouble(), longitude.toDouble());
    final name = result['name']?.toString() ?? 'الوجهة';

    setState(() {
      _searchingForStart = false;
      _destinationController.text = name;
      _selectedDestinationAddress = result['address']?.toString();
      _selectedDestination = destination;
      _predictions = [];
      _searchMessage = null;
      _clearRouteVisuals();

      _markers.removeWhere(
        (marker) => marker.markerId.value == 'destination_marker',
      );

      _markers.add(
        Marker(
          markerId: const MarkerId('destination_marker'),
          position: destination,
          infoWindow: InfoWindow(title: name),
          icon: BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueRed,
          ),
        ),
      );
    });

    await _mapController?.animateCamera(
      CameraUpdate.newLatLngZoom(destination, 16),
    );
  }

  Future<void> _openFavoritesPage() async {
    if (!mounted) return;
    if (FirebaseAuth.instance.currentUser == null) {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => const GuestAccessPage(feature: GuestFeature.favorites),
        ),
      );
      return;
    }
    final dynamic result = await Navigator.push(
      context,
      MaterialPageRoute<dynamic>(builder: (_) => const FavoritePage()),
    );
    if (!mounted) return;
    if (result is Map) {
      await _applyFavoriteResult(result);
    }
  }

  Future<void> _openProfilePage() async {
    if (!mounted) return;
    final signedIn = FirebaseAuth.instance.currentUser != null;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => signedIn
            ? const ProfilePage()
            : const GuestAccessPage(feature: GuestFeature.profile),
      ),
    );
  }

  Future<void> _openLoginPage() async {
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => const LoginPage()),
    );
  }

  Future<void> _openSignupPage() async {
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => const SignupPage()),
    );
  }

  void _openLogoutDialog() {
    if (!mounted) return;
    showLogoutDialog(context);
  }

  @override
  void dispose() {
    _voiceFlowCancelled = true;
    final pendingCapture = _captureCompleter;
    if (pendingCapture != null && !pendingCapture.isCompleted) {
      pendingCapture.complete('');
    }
    _searchDebounce?.cancel();
    _positionSubscription?.cancel();
    _serviceStatusSub?.cancel();
    unawaited(SpeechRecognitionService.instance.cancelListening());
    unawaited(VoiceFeedbackService.instance.stop());
    _startController.dispose();
    _destinationController.dispose();
    _mapController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showSearchPanel =
        _predictions.isNotEmpty || _searchMessage != null || _isSelectingPlace;
    final voiceBusy = _isListening || _isVoiceFlowRunning;

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: const Text('دُلّني'),
        actions: [
          StreamBuilder<User?>(
            stream: FirebaseAuth.instance.authStateChanges(),
            builder: (context, snapshot) {
              final signedIn = snapshot.data != null;
              return IconButton(
                tooltip: signedIn ? 'الحساب' : 'تسجيل الدخول أو إنشاء حساب',
                icon: Icon(signedIn ? Icons.account_circle : Icons.login),
                onPressed: () async {
                  await _cancelVoiceFlow();
                  if (!context.mounted) return;
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) =>
                          signedIn ? const ProfilePage() : const LoginPage(),
                    ),
                  );
                },
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Stack(
          children: [
            GoogleMap(
              onMapCreated: (controller) {
                _mapController = controller;
                final current = _currentLocation;
                if (current != null) {
                  controller.animateCamera(
                    CameraUpdate.newLatLngZoom(current, 16),
                  );
                }
              },
              myLocationEnabled: _locationPermissionGranted,
              myLocationButtonEnabled: _locationPermissionGranted,
              initialCameraPosition: const CameraPosition(
                target: LatLng(24.7136, 46.6753),
                zoom: 14,
              ),
              markers: _markers,
              polylines: _polylines,
              onCameraMoveStarted: () {
                // Ignore camera moves we started ourselves; only a real
                // user gesture should stop the follow mode.
                final movedByApp = DateTime.now()
                        .difference(_lastAutoCameraMove) <
                    const Duration(seconds: 2);
                if (_isNavigating && _followUserCamera && !movedByApp) {
                  setState(() => _followUserCamera = false);
                }
              },
              onLongPress: _chooseStartOnMap,
              compassEnabled: true,
              mapToolbarEnabled: false,
            ),
            if (_isNavigating && _currentInstructionText.isNotEmpty)
              Positioned(
                top: 135,
                left: 12,
                right: 12,
                child: Material(
                  elevation: 4,
                  borderRadius: BorderRadius.circular(10),
                  color: const Color(0xFF155EEF),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Text(
                      _currentInstructionText,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            Positioned(
              top: 12,
              left: 12,
              right: 12,
              child: Column(
                children: [
                  Material(
                    elevation: 4,
                    borderRadius: BorderRadius.circular(12),
                    color: Theme.of(context).colorScheme.surface,
                    child: TextField(
                      controller: _startController,
                      enabled: !_isNavigating,
                      onTap: () {
                        if (!_searchingForStart) {
                          _searchDebounce?.cancel();
                          setState(() {
                            _searchingForStart = true;
                            _predictions = [];
                            _searchMessage = null;
                          });
                        }
                      },
                      onChanged: _onStartSearchChanged,
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                        hintText: 'نقطة البداية (اتركها فارغة لموقعك الحالي)',
                        prefixIcon: const Icon(
                          Icons.trip_origin,
                          color: Colors.green,
                        ),
                        suffixIcon: IconButton(
                          tooltip: 'استخدام موقعي الحالي',
                          onPressed: _isNavigating
                              ? null
                              : _useCurrentLocationAsStart,
                          icon: const Icon(Icons.my_location),
                        ),
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Material(
                    elevation: 4,
                    borderRadius: BorderRadius.circular(12),
                    color: Theme.of(context).colorScheme.surface,
                    child: TextField(
                      controller: _destinationController,
                      enabled: !_isNavigating,
                      onTap: () {
                        if (_searchingForStart) {
                          _searchDebounce?.cancel();
                          setState(() {
                            _searchingForStart = false;
                            _predictions = [];
                            _searchMessage = null;
                          });
                        }
                      },
                      onChanged: _onDestinationSearchChanged,
                      onSubmitted: (_) => _calculateAndDrawRoute(),
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                        hintText: 'ابحث عن الوجهة أو استخدم الصوت',
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: IconButton(
                          tooltip: voiceBusy
                              ? 'إيقاف الاستماع'
                              : 'البحث الصوتي عن الوجهة',
                          onPressed: voiceBusy
                              ? _cancelVoiceFlow
                              : _startVoiceDestinationSearch,
                          icon: Icon(_isListening ? Icons.mic : Icons.mic_none),
                          color: _isListening ? Colors.red : null,
                        ),
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (showSearchPanel)
              Positioned(
                top: 140,
                left: 12,
                right: 12,
                child: Material(
                  elevation: 6,
                  borderRadius: BorderRadius.circular(12),
                  color: Theme.of(context).colorScheme.surface,
                  child: _isSelectingPlace
                      ? const Padding(
                          padding: EdgeInsets.all(16),
                          child: Center(child: CircularProgressIndicator()),
                        )
                      : _searchMessage != null
                          ? Padding(
                              padding: const EdgeInsets.all(16),
                              child: Text(
                                _searchMessage!,
                                textAlign: TextAlign.center,
                              ),
                            )
                          : ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 240),
                              child: ListView.separated(
                                padding: EdgeInsets.zero,
                                shrinkWrap: true,
                                itemCount: _predictions.length,
                                separatorBuilder: (context, index) =>
                                    const Divider(height: 1),
                                itemBuilder: (context, index) {
                                  final place = _predictions[index];
                                  final formatted =
                                      place['formatted']?.toString();
                                  return ListTile(
                                    leading: Icon(
                                      _searchingForStart
                                          ? Icons.trip_origin
                                          : Icons.place,
                                      color: _searchingForStart
                                          ? Colors.green
                                          : Colors.red,
                                    ),
                                    title: Text(
                                      _placeName(place),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    subtitle:
                                        formatted == null || formatted.isEmpty
                                            ? null
                                            : Text(
                                                formatted,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                    onTap: () => _selectPrediction(place),
                                  );
                                },
                              ),
                            ),
                ),
              ),
            if (!_isNavigating &&
                _selectedDestination != null &&
                _routePoints.isEmpty)
              Positioned(
                left: 12,
                right: 12,
                bottom: 20,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                      onPressed: _saveFavoriteLocation,

                      style: Theme.of(context).brightness == Brightness.dark
                       ? OutlinedButton.styleFrom(
                        backgroundColor: const Color(0xFF002850),
                      side: const BorderSide(
                      color: Color(0xFF002850),
                      width: 1.5,
                      ),
                      )
                        : null,

                         icon: const Icon(Icons.favorite),

                          label: Text(
                          'حفظ في المفضلة',
                           style: TextStyle(
                           color: Theme.of(context).brightness == Brightness.dark
                          ? const Color(0xFF4CAF50)
                          : null,
                           fontWeight: FontWeight.bold,
                          ),
                          ),
                         ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed:
                            _isCalculatingRoute ? null : _calculateAndDrawRoute,
                        icon: _isCalculatingRoute
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.alt_route),
                        label: Text(
                          _isCalculatingRoute
                              ? 'جارٍ حساب المسار...'
                              : 'احسب مسار المشاة',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (_routePoints.isNotEmpty)
              Positioned(
                left: 12,
                right: 12,
                bottom: 12,
                child: Card(
                  elevation: 6,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            const Icon(
                              Icons.straighten,
                              color: Color(0xFF155EEF),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'المسافة: $_routeDistanceLabel',
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const Icon(Icons.schedule, color: Colors.orange),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                'الوقت: $_routeDurationLabel',
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                                textAlign: TextAlign.end,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        if (!_isNavigating)
                          SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(
                              onPressed: _startTrip,
                              icon: const Icon(Icons.navigation),
                              label: const Text('بدء الرحلة'),
                            ),
                          )
                        else
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: _isFinishingTrip
                                      ? null
                                      : _cancelTripWithConfirmation,
                                  icon: const Icon(Icons.close),
                                  label: const Text('إلغاء الرحلة'),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: FilledButton.icon(
                                  onPressed: _isFinishingTrip
                                      ? null
                                      : () => _finishTrip(),
                                  icon: const Icon(Icons.flag),
                                  label: Text(
                                    _isFinishingTrip
                                        ? 'جارٍ الحفظ...'
                                        : 'إنهاء الرحلة',
                                  ),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      bottomNavigationBar: AppBottomNavigation(
        currentIndex: 1,
        isSignedIn: FirebaseAuth.instance.currentUser != null,
        onTap: (index) async {
          // Leaving Home: stop its voice flow so it does not keep speaking
          // and listening behind the next page (login/profile start their
          // own VoiceNavigationService session).
          if (index != 1) {
            await _cancelVoiceFlow();
            if (!mounted) return;
          }

          if (index == 3) {
            await _openProfilePage();
          } else if (index == 0) {
            if (FirebaseAuth.instance.currentUser == null) {
              await _promptSignIn();
            } else {
              _openLogoutDialog();
            }
          } else if (index == 2) {
            await _openFavoritesPage();
          }
        },
      ),
    );
  }
}
