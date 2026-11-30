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
  awaitingStartChoice,
  awaitingDestination,
  awaitingDestinationConfirmation,
  awaitingStartTripConfirmation,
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

  final TextEditingController _startController = TextEditingController();
  final TextEditingController _destinationController = TextEditingController();

  final FavoriteService _favoriteService = FavoriteService();
  GoogleMapController? _mapController;
  Timer? _searchDebounce;
  StreamSubscription<Position>? _positionSubscription;
bool _fromVoiceSearch = false;
bool _awaitingDestinationConfirmation = false;
Map<String, dynamic>? _pendingVoiceDestination;
  bool _locationPermissionGranted = false;
  bool _isSelectingPlace = false;
  bool _isCalculatingRoute = false;
  bool _isNavigating = false;
  bool _isFinishingTrip = false;
  bool _isListening = false;
  bool _searchingForStart = false;
_VoiceFlowStep _voiceFlowStep = _VoiceFlowStep.idle;
bool _hasSpokenInitialGreeting = false;
bool _isVoiceFlowRunning = false;
bool _searchingVoiceStartPlace = false;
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

bool _voiceGuidanceEnabled = true;
bool _followUserCamera = true;
bool _isSpeakingGuidance = false;
double _currentHeading = 0;
String _currentInstructionText = '';
List<dynamic> _turnSteps = [];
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
  bool get _homeIsCurrent => mounted && ModalRoute.of(context)?.isCurrent == true;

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
    if (_isVoiceFlowRunning || _isNavigating || !mounted) return;
    _isVoiceFlowRunning = true;
    try {
      final user = FirebaseAuth.instance.currentUser;
      if (user != null) {
        final name = await _resolveSignedInUserName(user);
        await _speakGuidance(
          name.isNotEmpty ? 'أهلاً بعودتك يا $name.' : 'أهلاً بعودتك.',
          force: true,
        );
      } else {
        await _speakGuidance('أهلاً بك.', force: true);
      }
      if (!mounted || _isNavigating) return;
      await _promptAndListenForStartPoint();
    } finally {
      _isVoiceFlowRunning = false;
    }
  }
  Future<void> _promptAndListenForStartPoint() async {
    if (!mounted || _isNavigating) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingStartChoice;
    await _speakGuidance(
      'ما هي نقطة البداية؟ هل هي موقعك الحالي أم مكان آخر؟',
      force: true,
    );
    if (!mounted || _isNavigating) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _promptAndListenForDestination() async {
    if (!mounted || _isNavigating) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingDestination;
    await _speakGuidance('ما هي وجهة الوصول؟', force: true);
    if (!mounted || _isNavigating) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _promptAndListenForTripStartConfirmation() async {
    if (!mounted || _isNavigating) return;
    _voiceFlowStep = _VoiceFlowStep.awaitingStartTripConfirmation;
    await _speakGuidance(
      'تم رسم المسار. المسافة $_routeDistanceLabel والوقت المتوقع $_routeDurationLabel. هل نبدأ الرحلة؟ قل نعم أو لا.',
      force: true,
    );
    if (!mounted || _isNavigating) return;
    await _listenOnceForCurrentStep();
  }

  Future<void> _listenOnceForCurrentStep() async {
    if (!_homeIsCurrent || _isListening) return;
    final completer = Completer<String>();
    var completed = false;

    void finishWith(String text) {
      if (!completed) {
        completed = true;
        completer.complete(text.trim());
      }
    }

    setState(() => _isListening = true);

    final started = await SpeechRecognitionService.instance.startListening(
      onResult: (recognizedText) {
        final trimmed = recognizedText.trim();
        if (trimmed.isNotEmpty) {
          finishWith(trimmed);
        }
      },
      onStatus: (status) {
        if (!mounted) return;
        final listeningNow = status == 'listening';
        setState(() => _isListening = listeningNow);
        if (!listeningNow && !completed) {
          finishWith('');
        }
      },
      onError: (_) {
        if (!mounted) {
          finishWith('');
          return;
        }
        setState(() => _isListening = false);
        finishWith('');
      },
    );

    if (!started) {
      if (mounted) setState(() => _isListening = false);
      return;
    }

    final spokenText = await completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () => '',
    );

    if (mounted) {
      setState(() => _isListening = false);
    }
    // Profile may already own the shared microphone when a Home turn ends.
    if (!_homeIsCurrent) return;
    await SpeechRecognitionService.instance.stopListening();

    if (!_homeIsCurrent || _isNavigating) return;
    await _handleFlowSpeechInput(spokenText);
  }

  Future<void> _handleFlowSpeechInput(String spokenText) async {
    final clean = spokenText.trim();
    if (clean.isEmpty) {
      if (_voiceFlowStep == _VoiceFlowStep.awaitingStartChoice) {
        await _promptAndListenForStartPoint();
      } else if (_voiceFlowStep == _VoiceFlowStep.awaitingDestination) {
        await _promptAndListenForDestination();
      } else if (_voiceFlowStep == _VoiceFlowStep.awaitingStartTripConfirmation) {
        await _promptAndListenForTripStartConfirmation();
      }
      return;
    }

    if (_voiceFlowStep == _VoiceFlowStep.awaitingStartChoice) {
      final lower = clean.toLowerCase();
      final wantsCurrentLocation = lower.contains('موقعي') ||
          lower.contains('الحالي') ||
          lower.contains('موقعي الحالي') ||
          lower.contains('من موقعي') ||
          lower.contains('الافتراضي') ||
          lower.contains('الموقع الحالي') ||
          lower.contains('نفس المكان');

      if (wantsCurrentLocation) {
        _voiceFlowStep = _VoiceFlowStep.idle;
        await _useCurrentLocationAsStart();
        if (!mounted || _isNavigating) return;
        await _promptAndListenForDestination();
      } else {
        _searchingForStart = true;
        _searchingVoiceStartPlace = true;
        _startController.value = TextEditingValue(
          text: clean,
          selection: TextSelection.collapsed(offset: clean.length),
        );
        _onStartSearchChanged(clean);
        await _speakGuidance(
          'تم التعرف على نقطة البداية $clean. جاري البحث.',
          force: true,
        );
        await _listenOnceForCurrentStep();
      }
      return;
    }

    if (_voiceFlowStep == _VoiceFlowStep.awaitingDestination) {
      _voiceFlowStep = _VoiceFlowStep.idle;
      _searchingForStart = false;
      _fromVoiceSearch = true;
      _destinationController.value = TextEditingValue(
        text: clean,
        selection: TextSelection.collapsed(offset: clean.length),
      );
      _onDestinationSearchChanged(clean);
      await _speakGuidance(
        'تم التعرف على الوجهة $clean. جاري البحث.',
        force: true,
      );
      return;
    }

    if (_voiceFlowStep == _VoiceFlowStep.awaitingStartTripConfirmation) {
      final lower = clean.toLowerCase();
      final isYes = lower.contains('نعم') ||
          lower.contains('ايه') ||
          lower.contains('ايوه') ||
          lower.contains('أيوه') ||
          lower.contains('ابدأ') ||
          lower.contains('ابدا') ||
          lower.contains('بدء') ||
          lower.contains('تمام') ||
          lower.contains('موافق') ||
          lower.contains('yes');

      final isNo = lower.contains('لا') ||
          lower.contains('لأ') ||
          lower.contains('الغاء') ||
          lower.contains('إلغاء') ||
          lower.contains('no');

      if (isYes) {
        _voiceFlowStep = _VoiceFlowStep.idle;
        await _startTrip();
      } else if (isNo) {
        _voiceFlowStep = _VoiceFlowStep.idle;
        await _speakGuidance('تم إلغاء بدء الرحلة.', force: true);
      } else {
        await _promptAndListenForTripStartConfirmation();
      }
    }
  }
  Future<void> _requestPermissionsAndLoadLocation() async {
    final granted = await PermissionService.requestLocationPermission(context);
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
        if (mounted)
          _showMessage(
            'خدمة الموقع متوقفة. فعّلها أو اختر نقطة بداية على الخريطة.',
          );
        return;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (mounted)
          _showMessage('إذن الموقع غير متاح. يمكنك تحديد نقطة البداية يدويًا.');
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
      if (mounted)
        _showMessage(
          'تعذر تحديد موقعك الحالي. اختر نقطة البداية من الخريطة أو تحقق من إذن الموقع.',
        );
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
        content: const Text('سجّل الدخول أو أنشئ حسابًا لحفظ الرحلات والبيانات الشخصية.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('لاحقًا')),
          TextButton(onPressed: () => Navigator.pop(dialogContext, 'signup'), child: const Text('إنشاء حساب')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, 'login'), child: const Text('تسجيل الدخول')),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    final page = choice == 'signup' ? const SignupPage() : const LoginPage();
    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));
  }

  void _clearRouteVisuals() {
    _routePoints = [];
    _polylines.clear();
    _routeDistanceMeters = 0;
    _routeDistanceLabel = '';
    _routeDurationLabel = '';
    _routeStartLocation = null;
  }
Future<void> _speakGuidance(String message, {bool force = false}) async {
  if (!_isNavigating && !_homeIsCurrent) return;
  if (!_voiceGuidanceEnabled && !force) return;
  final clean = message.trim();
  if (clean.isEmpty || !mounted) return;

  setState(() {
    _currentInstructionText = clean;
    _isSpeakingGuidance = true;
  });
  try {
    await VoiceFeedbackService.instance.speak(clean);
  } finally {
    if (mounted) setState(() => _isSpeakingGuidance = false);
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
      () => _searchPlaces(query, isStart: isStart, requestId: requestId),
    );
  }

  Future<void> _searchPlaces(
    String query, {
    required bool isStart,
    required int requestId,
  }) async {
    try {
   final anchor = _selectedStartLocation ?? _currentLocation;
print('Anchor: $anchor');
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

      final response = await http.get(uri);
      final decoded = jsonDecode(response.body);
      final data = decoded is Map<String, dynamic>
          ? decoded
          : <String, dynamic>{};
      if (!mounted || requestId != _searchRequestId) return;

      if (response.statusCode != 200) {
        setState(() {
          _predictions = [];
          _searchMessage = _geoapifyErrorMessage(response.statusCode, data);
        });
        return;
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
if (_selectedStartLocation != null && results.isNotEmpty) {
      results.sort((a, b) {
        final distA = Geolocator.distanceBetween(
          _selectedStartLocation!.latitude,
          _selectedStartLocation!.longitude,
          (a['lat'] as num).toDouble(),
          (a['lon'] as num).toDouble(),
        );
        final distB = Geolocator.distanceBetween(
          _selectedStartLocation!.latitude,
          _selectedStartLocation!.longitude,
          (b['lat'] as num).toDouble(),
          (b['lon'] as num).toDouble(),
        );
        return distA.compareTo(distB);
      });
    }
    if (_fromVoiceSearch && !isStart && results.isNotEmpty) {
      _fromVoiceSearch = false;
      final nearest = results.first;
      final chosenName = _placeName(nearest);
      _pendingVoiceDestination = nearest;
      _awaitingDestinationConfirmation = true;

      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!_homeIsCurrent) return;
        await VoiceFeedbackService.instance.speak(
          'أقرب نتيجة هي $chosenName. هل هذه الوجهة؟ قل نعم أو لا.',
        );
        if (!_homeIsCurrent || !_awaitingDestinationConfirmation) return;
        setState(() => _isListening = true);
        await SpeechRecognitionService.instance.startListening(
          onResult: (replyText) {
            _handleVoiceConfirmationReply(replyText);
          },
          onStatus: (status) {
            if (!mounted) return;
            setState(() => _isListening = status == 'listening');
          },
          onError: (_) {
            if (!mounted) return;
            setState(() => _isListening = false);
          },
        );
      });
    }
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
        _searchMessage =
            'تعذر الاتصال بخدمة البحث. تحقق من الإنترنت وحاول مجددًا.';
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
      return;
    }
    final LatLng startLocation = start;

    setState(() {
      _isCalculatingRoute = true;
      _searchMessage = null;
    });

    try {
      final points = await _orsService.getPedestrianRoute(
        startLocation,
        destination,
      );
      if (!mounted) return;
      if (points.isEmpty) {
        setState(() {
          _clearRouteVisuals();
          _searchMessage = 'لا يتوفر مسار مشاة بين هاتين النقطتين. جرّب نقطة بداية أو وجهة أخرى.';
        });
        _showMessage('لا يتوفر مسار مشاة لهذا الاختيار.', isError: true);
        return;
      }

      final distanceMeters = _calculatePolylineDistance(points);
      _turnSteps = _extractTurns(points);
_currentInstructionText = 'تم رسم المسار. اضغط بدء الرحلة للتوجيه الصوتي.';

      // ORSService currently exposes route coordinates only. Estimate walking time
      // from the returned route length at 1.2 m/s until the service returns metadata.
      final estimatedMinutes = (distanceMeters / 1.2 / 60).ceil();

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
    } catch (error) {
      debugPrint('ORS route request failed: $error');
      if (mounted) {
        _showMessage(
          'تعذر حساب المسار. تحقق من اتصال الإنترنت وإعدادات ORS.',
          isError: true,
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
      return;
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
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
      }
    }
  }

  void _startLocationTracking() {
    _positionSubscription?.cancel();
    _positionSubscription =
        Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 5,
          ),
        ).listen(
          _handlePositionUpdate,
          onError: (Object error) {
            debugPrint('Navigation location stream failed: $error');
            if (mounted && _isNavigating) {
              _showMessage(
                'توقف تحديث الموقع؛ قد تتأثر متابعة الرحلة. تحقق من إذن الموقع.',
                isError: true,
              );
            }
          },
        );
  }

  void _handlePositionUpdate(Position position) {
    if (!mounted) return;
    final current = LatLng(position.latitude, position.longitude);
    setState(() => _currentLocation = current);
    if (position.heading >= 0 && position.heading <= 360) {
  _currentHeading = position.heading;
}
if (_isNavigating && _followUserCamera && _mapController != null) {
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
if (_isNavigating && !_isFinishingTrip && !_isSpeakingGuidance) {
  for (final step in _turnSteps) {
    final pt = step['point'] as LatLng;
    final d = Geolocator.distanceBetween(
      current.latitude,
      current.longitude,
      pt.latitude,
      pt.longitude,
    );
    if (step['warned'] == false && d > 15 && d <= 40) {
      step['warned'] = true;
      unawaited(_speakGuidance('بعد ${d.round()} متر ${step['spoken']}'));
      break;
    }
    if (step['done'] == false && d <= 15) {
      step['done'] = true;
      step['warned'] = true;
      unawaited(_speakGuidance('الآن ${step['spoken']}'));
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

      await _positionSubscription?.cancel();
      _positionSubscription = null;
      if (!mounted) return;
      setState(() {
        _isNavigating = false;
        _isFinishingTrip = false;
        _activeSessionId = null;
      });

      if (reachedDestination) {
        _showMessage('وصلت إلى الوجهة المحددة. اكتملت الرحلة.');
      } else if (cancelled) {
        _showMessage('تم إلغاء الرحلة.');
      } else {
        _showMessage('تم إنهاء الرحلة وحفظ وقت الانتهاء.');
      }
    } catch (error) {
      debugPrint('Failed to finish navigation session: $error');
      if (mounted) {
        setState(() => _isFinishingTrip = false);
        _showMessage('تعذر حفظ انتهاء الرحلة. حاول مجددًا.', isError: true);
      }
    }
  }

  Future<void> _startVoiceDestinationSearch() async {
    if (!_homeIsCurrent || _isNavigating || _isCalculatingRoute || _isListening) return;

    try {
      // Give the user a spoken prompt before opening the microphone.
      await VoiceFeedbackService.instance.speak('تفضل، اذكر اسم الوجهة.');

      if (!_homeIsCurrent) return;

      setState(() {
        _isListening = true;
        _searchingForStart = false;
      });

      final started = await SpeechRecognitionService.instance.startListening(
        onResult: (recognizedText) {
          if (!_homeIsCurrent) return;

          final text = recognizedText.trim();
          if (text.isEmpty) return;

          _destinationController.value = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          );
_fromVoiceSearch = true;
          // Reuse the existing Geoapify search.
          _onDestinationSearchChanged(text);

          unawaited(
            VoiceFeedbackService.instance.speak(
              'تم التعرف على $text. جاري البحث عن الوجهة.',
            ),
          );
        },
        onStatus: (status) {
          if (!mounted) return;

          setState(() {
            _isListening = status == 'listening';
          });
        },
        onError: (message) {
          debugPrint('Speech recognition error: $message');

          if (!mounted) return;

          setState(() => _isListening = false);

          _showMessage(
            'تعذر التعرف على الكلام. حاول مرة أخرى أو اكتب الوجهة.',
            isError: true,
          );

          unawaited(
            VoiceFeedbackService.instance.speak(
              'تعذر التعرف على الكلام. حاول مرة أخرى.',
            ),
          );
        },
      );

      if (!started && mounted) {
        setState(() => _isListening = false);

        _showMessage(
          'خدمة التعرف على الكلام غير متاحة. يمكنك كتابة الوجهة.',
          isError: true,
        );
      }
    } catch (error) {
      debugPrint('Unable to start voice destination search: $error');

      if (!mounted) return;

      setState(() => _isListening = false);

      _showMessage('تعذر تشغيل البحث الصوتي. حاول مرة أخرى.', isError: true);
    }
  }
void _handleVoiceConfirmationReply(String rawReply) {
    if (!_homeIsCurrent || !_awaitingDestinationConfirmation || _pendingVoiceDestination == null) {
      return;
    }

    final reply = rawReply.trim().toLowerCase();
    final isYes = reply.contains('نعم') ||
        reply.contains('ايه') ||
        reply.contains('ايوه') ||
        reply.contains('أيوه') ||
        reply.contains('صح') ||
        reply.contains('تمام') ||
        reply.contains('موافق') ||
        reply.contains('yes');

    final isNo = reply.contains('لا') ||
        reply.contains('لأ') ||
        reply.contains('مو') ||
        reply.contains('غلط') ||
        reply.contains('no');

    final candidate = _pendingVoiceDestination!;
    _awaitingDestinationConfirmation = false;
    _pendingVoiceDestination = null;

    if (isYes) {
      _selectPrediction(candidate);
      unawaited(
        VoiceFeedbackService.instance.speak('تم اختيار الوجهة.'),
      );
    } else if (isNo) {
      setState(() {
        _selectedDestination = null;
        _destinationController.clear();
        _predictions = [];
      });
      unawaited(
        VoiceFeedbackService.instance.speak('اذكر الوجهة مجدداً.'),
      );
      Future.delayed(const Duration(milliseconds: 1100), () {
        if (mounted) {
          unawaited(_startVoiceDestinationSearch());
        }
      });
    } else {
      _pendingVoiceDestination = candidate;
      _awaitingDestinationConfirmation = true;
      unawaited(
        VoiceFeedbackService.instance.speak(
          'لم أفهم بوضوح. هل هذه الوجهة؟ قل نعم أو لا.',
        ),
      );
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
    _showMessage(
      'اختر وجهة أولاً',
      isError: true,
    );
    return;
  }

  if (FirebaseAuth.instance.currentUser == null) {
    await _promptSignIn();
    return;
  }

  try {
    await _favoriteService.addFavorite(
      placeName: _destinationController.text.trim(),
      address: _selectedDestinationAddress ?? _destinationController.text.trim(),
      latitude: _selectedDestination!.latitude,
      longitude: _selectedDestination!.longitude,
    );

    _showMessage(
      'تمت إضافة الموقع إلى المفضلة',
    );
  } catch (e) {
    _showMessage(
      'فشل حفظ الموقع في المفضلة',
      isError: true,
    );
  }
}
  @override
  void dispose() {
    _searchDebounce?.cancel();
    _positionSubscription?.cancel();
    unawaited(SpeechRecognitionService.instance.stopListening());
    _startController.dispose();
    _destinationController.dispose();
    _mapController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showSearchPanel =
        _predictions.isNotEmpty || _searchMessage != null || _isSelectingPlace;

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
                onPressed: () => Navigator.push(context, MaterialPageRoute<void>(
                  builder: (_) => signedIn ? const ProfilePage() : const LoginPage(),
                )),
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
  if (_isNavigating && _followUserCamera) {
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
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Text(
          _currentInstructionText,
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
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
                          tooltip: _isListening
                              ? 'إيقاف الاستماع'
                              : 'البحث الصوتي عن الوجهة',
                          onPressed: _isListening
                              ? () async {
                                  await SpeechRecognitionService.instance
                                      .stopListening();
                                  if (mounted) {
                                    setState(() => _isListening = false);
                                  }
                                }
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
                              final formatted = place['formatted']?.toString();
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
                                subtitle: formatted == null || formatted.isEmpty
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
                bottom: _routePoints.isEmpty ? 20 : 108,
                child: Column(
  mainAxisSize: MainAxisSize.min,
  children: [

    SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        onPressed: _saveFavoriteLocation,
        icon: const Icon(Icons.favorite),
        label: const Text(
          'حفظ في المفضلة',
        ),
      ),
    ),

    const SizedBox(height: 8),

    SizedBox(
      width: double.infinity,
      child: FilledButton.icon(
        onPressed: _isCalculatingRoute
            ? null
            : _calculateAndDrawRoute,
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
        onTap: (index) async{
          if (index == 3) {
            if (FirebaseAuth.instance.currentUser == null) {
              Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const GuestAccessPage(
                    feature: GuestFeature.profile,
                  ),
                ),
              );
            } else {
              Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const ProfilePage()));
            }
          } else if (index == 0) {
            if (FirebaseAuth.instance.currentUser == null) {
              _promptSignIn();
            } else {
              showLogoutDialog(context);
            }
          } else if (index == 2) {
            if (FirebaseAuth.instance.currentUser == null) {
              Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const GuestAccessPage(
                    feature: GuestFeature.favorites,
                  ),
                ),
              );
          } else {
                  final result = await Navigator.push(
                 context,
                 MaterialPageRoute(
                 builder: (_) => const FavoritePage(),
      ),
    );

    if (result != null) {
  final destination = LatLng(
    result['latitude'],
    result['longitude'],
  );

  setState(() {
    _destinationController.text = result['name'];
    _selectedDestinationAddress = result['address']?.toString();

    _selectedDestination = destination;

    _markers.removeWhere(
      (marker) =>
          marker.markerId.value == 'destination_marker',
    );

    _markers.add(
      Marker(
        markerId: const MarkerId('destination_marker'),
        position: destination,
        infoWindow: InfoWindow(
          title: result['name'],
        ),
        icon: BitmapDescriptor.defaultMarkerWithHue(
          BitmapDescriptor.hueRed,
        ),
      ),
    );
  });

  await _mapController?.animateCamera(
    CameraUpdate.newLatLngZoom(
      destination,
      16,
    ),
  );
}
  }
  Future<void> _saveFavoriteLocation() async {
  if (_selectedDestination == null) {
    _showMessage(
      'اختر وجهة أولاً',
      isError: true,
    );
    return;
  }

  if (FirebaseAuth.instance.currentUser == null) {
    await _promptSignIn();
    return;
  }

  try {
    await _favoriteService.addFavorite(
      placeName: _destinationController.text.trim(),
      address: _selectedDestinationAddress ?? _destinationController.text.trim(),
      latitude: _selectedDestination!.latitude,
      longitude: _selectedDestination!.longitude,
    );

    _showMessage(
      'تمت إضافة الموقع إلى المفضلة',
    );
  } catch (e) {
    _showMessage(
      'فشلت إضافة الموقع إلى المفضلة',
      isError: true,
    );
  }
}
}
        },
      ),
    );
  }
}
