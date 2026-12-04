
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../services/favorite_service.dart';
import '../services/speech_recognition_service.dart';
import '../services/voice_feedback_service.dart';
import '../services/voice_navigation_service.dart';
import '../services/permission_service.dart';

import '../widgets/app_bottom_navigation.dart';
import 'profile_page.dart';
import '../services/logout_helper.dart';

class FavoritePage extends StatefulWidget {
  const FavoritePage({super.key});

  @override
  State<FavoritePage> createState() => _FavoritePageState();
}

class _FavoritePageState extends State<FavoritePage> {
  final FavoriteService favoriteService = FavoriteService();

  final _speechService = SpeechRecognitionService.instance;
  final _voiceService = VoiceFeedbackService.instance;

  bool _voiceEnabled = false;
  bool _awaitingVoiceChoice = false;
  Timer? _silenceTimer;
  bool _awaitingDeleteConfirmation = false;
  String? _pendingDeleteId;
  String? _pendingDeleteName;

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _startFavoriteVoiceGuide();
    });
  }

  /*@override
  void dispose() {
    super.dispose();
  }*/

  @override
void dispose() {
  _silenceTimer?.cancel();
  _speechService.stopListening();
  super.dispose();
}

  Future<void> _startFavoriteVoiceGuide() async {
  try {
    await _voiceService.initialize();

    final ready = await _speechService.initialize(
      onStatus: (_) {},
      onError: (_) {},
    );

    if (!ready || !mounted) return;

    setState(() {
      _voiceEnabled = true;
      _awaitingVoiceChoice = true;
    });

    await _speakAndListen(
      'مرحباً بك في صفحة المواقع المفضلة في تطبيق دلني. '
      'هل ترغب باستخدام التجربة الصوتية؟ '
      'قل نعم أو لا.',
    );
  } catch (e) {
    debugPrint('Favorite voice error: $e');
  }
}

Future<void> _speakAndListen(String text) async {
  await _speechService.stopListening();

  await _voiceService.speak(text);

  if (!_voiceEnabled) return;

  final hasPermission =
      await PermissionService.requestMicrophonePermission(
        context,
      );

  if (!hasPermission) return;

  await _speechService.startListening(
  localeId: _speechService.arabicLocaleId,
  onResult: (result) {
    _silenceTimer?.cancel();

    _handleVoiceCommand(result);
  },
  onStatus: (_) {},
  onError: (_) {},
);

_startSilenceTimer();
}

Future<void> _handleVoiceCommand(String text) async {
  final command = text.toLowerCase().trim();

  if (_awaitingVoiceChoice) {
    if (command.contains('نعم') ||
        command.contains('اي') ||
        command.contains('ايوه')) {

      _awaitingVoiceChoice = false;

      _voiceEnabled = false;

      await _speechService.stopListening();

      final started =
          await VoiceNavigationService.instance.start(
        context: context,
        currentPage: VoiceNavigationPage.favorites,
        isSignedIn: true,
        onNavigate: _handleVoiceNavigation,
        onComplete: _resumeFavoriteVoice,
      );

      if (!started) {
        await _resumeFavoriteVoice();
      }

      return;
    }

    if (command.contains('لا')) {
      _voiceEnabled = false;

      await _speechService.stopListening();

      await _voiceService.speak(
        'تم إيقاف التجربة الصوتية.',
      );

      return;
    }

    
  }

if (_awaitingDeleteConfirmation) {
  if (command.contains('نعم') ||
      command.contains('اي') ||
      command.contains('ايوه')) {

    await favoriteService.deleteFavorite(
      _pendingDeleteId!,
    );

    await _voiceService.speak(
      'تم حذف الموقع $_pendingDeleteName من المفضلة.',
    );

    _awaitingDeleteConfirmation = false;
    _pendingDeleteId = null;
    _pendingDeleteName = null;

    await _handleVoiceCommand('اعرض المواقع');
    return;
  }

  if (command.contains('لا')) {
    await _voiceService.speak(
      'تم إلغاء عملية الحذف.',
    );

    _awaitingDeleteConfirmation = false;
    _pendingDeleteId = null;
    _pendingDeleteName = null;

    return;
  }

  await _speakAndListen(
  'يرجى قول نعم لتأكيد الحذف أو لا للإلغاء.',
);

return;
}

if (command.contains('اعرض')) {
  final snapshot =
      await favoriteService.getFavorites().first;

  final favorites = snapshot.docs;

  if (favorites.isEmpty) {
    await _voiceService.speak(
      'لا توجد مواقع محفوظة حالياً.',
    );
    return;
  }

  String message = 'المواقع المحفوظة هي. ';

  for (int i = 0; i < favorites.length; i++) {
    final data = favorites[i].data();

    message +=
        'رقم ${i + 1} ${data['placeName'] ?? 'موقع غير معروف'}. ';
  }

  await _voiceService.speak(message);

  return;
}

if (command.contains('اختر') ||
    command.contains('افتح')) {

  final snapshot =
      await favoriteService.getFavorites().first;

  final favorites = snapshot.docs;

  if (favorites.isEmpty) {
    await _voiceService.speak(
      'لا توجد مواقع محفوظة حالياً.',
    );
    return;
  }

  int selectedIndex = 0;

  if (command.contains('واحد') ||
      command.contains('1')) {
    selectedIndex = 0;
  } else if (command.contains('اثنين') ||
             command.contains('2')) {
    selectedIndex = 1;
  } else if (command.contains('ثلاثة') ||
             command.contains('3')) {
    selectedIndex = 2;
  } else {
    await _voiceService.speak(
      'لم أفهم رقم الموقع.',
    );
    return;
  }

  if (selectedIndex >= favorites.length) {
    await _voiceService.speak(
      'هذا الرقم غير موجود في القائمة.',
    );
    return;
  }

  final favorite = favorites[selectedIndex];
final data = favorite.data();

final fullAddress =
    data['address']?.toString() ?? '';

final parts = fullAddress.split('|||');

final address = parts[0];

final latitude = double.parse(parts[1]);

final longitude = double.parse(parts[2]);

await _voiceService.speak(
  'جاري فتح الموقع.',
);

Navigator.pop(
  context,
  {
    'name': data['placeName'],
    'address': address,
    'latitude': latitude,
    'longitude': longitude,
  },
);


  return;
}
if (command.contains('احذف')) {
  final snapshot =
      await favoriteService.getFavorites().first;

  final favorites = snapshot.docs;

  if (favorites.isEmpty) {
    await _voiceService.speak(
      'لا توجد مواقع محفوظة حالياً.',
    );
    return;
  }

  int selectedIndex = -1;

  if (command.contains('واحد') ||
      command.contains('1')) {
    selectedIndex = 0;
  } else if (command.contains('اثنين') ||
             command.contains('2')) {
    selectedIndex = 1;
  } else if (command.contains('ثلاثة') ||
             command.contains('3')) {
    selectedIndex = 2;
  }

  if (selectedIndex == -1) {
    await _voiceService.speak(
      'لم أفهم رقم الموقع.',
    );
    return;
  }

  if (selectedIndex >= favorites.length) {
    await _voiceService.speak(
      'هذا الرقم غير موجود في القائمة.',
    );
    return;
  }

  final favorite = favorites[selectedIndex];
  final data = favorite.data();

  _pendingDeleteId = favorite.id;
_pendingDeleteName =
    data['placeName'] ?? 'موقع غير معروف';

_awaitingDeleteConfirmation = true;

await _speakAndListen(
  'هل أنت متأكد من حذف الموقع '
  '$_pendingDeleteName ؟ '
  'قل نعم للتأكيد أو لا للإلغاء.',
);

return;

}

}

Future<void> _handleVoiceNavigation(
  VoiceNavigationAction action,
) async {
  if (!mounted) return;

  switch (action) {
    case VoiceNavigationAction.home:
      Navigator.pop(context);
      break;

    case VoiceNavigationAction.favorites:
      break;

    case VoiceNavigationAction.profile:
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => const ProfilePage(),
        ),
      );
      break;

    case VoiceNavigationAction.login:
    case VoiceNavigationAction.signup:
    case VoiceNavigationAction.logout:
      break;
  }
}

Future<void> _resumeFavoriteVoice() async {
  _voiceEnabled = true;

  await _speakAndListen(
    'أنت الآن في صفحة المفضلة. '
    'يمكنك قول اعرض المواقع. '
    'أو افتح رقم معين. '
    'أو احذف رقم معين.',
  );
}

void _startSilenceTimer() {
  _silenceTimer?.cancel();

  _silenceTimer = Timer(
    const Duration(seconds: 8),
    () async {
      if (!_voiceEnabled) return;

      if (_awaitingVoiceChoice) {
        await _speakAndListen(
          'هل ترغب باستخدام التجربة الصوتية؟ '
          'قل نعم أو لا.',
        );
      }
    },
  );
}

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: const Text('المواقع المفضلة'),
      ),

      body: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: favoriteService.getFavorites(),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(
              child: CircularProgressIndicator(),
            );
          }

          if (snapshot.hasError) {
            return Center(
              child: Text(
                snapshot.error.toString(),
              ),
            );
          }

          final favorites = snapshot.data?.docs ?? [];

         if (favorites.isEmpty) {
  return const Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.favorite_border,
          size: 80,
          color: Colors.grey,
        ),
        SizedBox(height: 16),
        Text(
          'لا توجد مواقع مفضلة حالياً',
          style: TextStyle(fontSize: 18),
        ),
      ],
    ),
  );
}

return ListView.builder(
            padding: const EdgeInsets.all(12),
            itemCount: favorites.length,
            itemBuilder: (context, index) {
              final favorite = favorites[index];
              final data = favorite.data();

              final name = data['placeName'] ?? 'موقع غير معروف';
              final fullAddress = data['address'] ?? '';

              final parts = fullAddress.split('|||');

              final address = parts[0];

              final latitude = double.parse(parts[1]);

              final longitude = double.parse(parts[2]);
              

              return Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: ListTile(
                  leading: const CircleAvatar(
                    child: Icon(
                      Icons.favorite,
                      color: Colors.red,
                    ),
                  ),

                  title: Text(
                    name,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                    ),
                  ),

                  subtitle: Text(address),

                  onTap: () {
                    Navigator.pop(
                      context,
                      {
                        'name': name,
                        'address': address,
                        'latitude': latitude,
                        'longitude': longitude,
                      },
                    );
                  },

                  trailing: IconButton(
                    icon: const Icon(
                      Icons.delete,
                      color: Colors.red,
                    ),
                    onPressed: () async {
                      final confirm = await showDialog<bool>(
                        context: context,
                        builder: (_) => AlertDialog(
                          title: const Text('حذف الموقع'),
                          content: const Text(
                            'هل أنت متأكد من حذف هذا الموقع من المفضلة؟',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () =>
                                  Navigator.pop(context, false),
                              child: const Text('إلغاء'),
                            ),
                            ElevatedButton(
                              onPressed: () =>
                                  Navigator.pop(context, true),
                              child: const Text('حذف'),
                            ),
                          ],
                        ),
                      );
//الجزء الثالث 
                      if (confirm == true) {
                        await favoriteService.deleteFavorite(
                          favorite.id,
                        );

                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'تم حذف الموقع من المفضلة',
                              ),
                            ),
                          );
                        }
                      }
                    },
                  ),
                ),
              );
            },
          );
        },
      ),
      bottomNavigationBar: AppBottomNavigation(
   currentIndex: 2,
  isSignedIn: FirebaseAuth.instance.currentUser != null,
  onTap: (index) async {

  if (index == 0) {
    showLogoutDialog(context);
  }

  else if (index == 1) {
    Navigator.pop(context);
  }

  else if (index == 2) {
    return;
  }

  else if (index == 3) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const ProfilePage(),
      ),
    );
  }
}
),
    );
  }
}
