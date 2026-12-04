import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

class VoicePreferences {
  const VoicePreferences({
    this.voicePersona = 'sara',
    this.speechRate = 1.0,
  });

  final String voicePersona;
  final double speechRate;

  factory VoicePreferences.fromMap(Map<String, dynamic> data) {
    final persona = data['voicePersona'];
    final rate = data['speechRate'];

    final selectedPersona = persona == 'abdulaziz' || persona == 'male'
        ? 'abdulaziz'
        : 'sara';

    return VoicePreferences(
      voicePersona: selectedPersona,
      speechRate: rate is num && rate.isFinite && rate > 0
          ? rate.clamp(0.3, 1.0).toDouble()
          : 1.0,
    );
  }
}

class VoicePreferencesService {
  VoicePreferencesService({
    FirebaseAuth? auth,
    FirebaseFirestore? firestore,
  }) : _auth = auth ?? FirebaseAuth.instance,
       _firestore = firestore ?? FirebaseFirestore.instance;

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;

  CollectionReference<Map<String, dynamic>> get _users =>
      _firestore.collection('User');

  Future<VoicePreferences> load() async {
    final user = _auth.currentUser;
    if (user == null) {
      throw StateError('يجب تسجيل الدخول لعرض تفضيلات الصوت.');
    }

    final snapshot = await _users.doc(user.uid).get();
    return VoicePreferences.fromMap(snapshot.data() ?? const {});
  }

  Future<void> save(VoicePreferences preferences) async {
    final user = _auth.currentUser;
    if (user == null) {
      throw StateError('يجب تسجيل الدخول لحفظ تفضيلات الصوت.');
    }

    const supportedPersonas = {'sara', 'abdulaziz'};
    if (!supportedPersonas.contains(preferences.voicePersona)) {
      throw ArgumentError.value(
        preferences.voicePersona,
        'voicePersona',
        'اختيار الصوت غير صالح.',
      );
    }
    if (!preferences.speechRate.isFinite || preferences.speechRate < 0.3 || preferences.speechRate > 1) {
      throw ArgumentError.value(
        preferences.speechRate,
        'speechRate',
        'سرعة التحدث يجب أن تكون بين 0.3 و1.0.',
      );
    }

    await _users.doc(user.uid).update({
      'voicePersona': preferences.voicePersona,
      'speechRate': preferences.speechRate,
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }
}
