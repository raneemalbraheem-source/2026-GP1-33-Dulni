import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_tts/flutter_tts.dart';

import '../services/voice_feedback_service.dart';
import '../services/voice_preferences_service.dart';

class VoicePreferencesPage extends StatefulWidget {
  const VoicePreferencesPage({super.key});

  @override
  State<VoicePreferencesPage> createState() => _VoicePreferencesPageState();
}

class _VoicePreferencesPageState extends State<VoicePreferencesPage> {
  static const _introduction =
      'أنت الآن في صفحة تفضيلات الصوت. يمكنك اختيار الصوت وسرعة الكلام، '
      'ثم الضغط على حفظ التغييرات.';
  final VoicePreferencesService _preferencesService =
      VoicePreferencesService();
  final VoiceFeedbackService _voiceService = VoiceFeedbackService.instance;

  String _voicePersona = 'sara';
  double _speechRate = 1.0;
  bool _loading = true;
  bool _saving = false;
  bool _loadFailed = false;
  bool _introSuperseded = false;
  FlutterTts? _deviceVoice;

  @override
  void initState() {
    super.initState();
    _loadPreferences();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_announceEntry());
    });
  }

  @override
  void dispose() {
    unawaited(_endDeviceIntroduction());
    unawaited(_voiceService.stop());
    super.dispose();
  }

  bool get _canAnnounceEntry =>
      mounted && !_introSuperseded && ModalRoute.of(context)?.isCurrent == true;

  Future<void> _announceEntry() async {
    if (!_canAnnounceEntry) return;
    if (MediaQuery.accessibleNavigationOf(context)) {
      await SemanticsService.sendAnnouncement(
        View.of(context), _introduction, TextDirection.rtl,
      );
      return;
    }
    try {
      await _voiceService.speak(_introduction);
    } catch (error) {
      debugPrint('Voice Preferences introduction failed: $error');
      if (!_canAnnounceEntry) return;
      // The page name is still useful when the online voice is unavailable.
      try {
        final tts = _deviceVoice = FlutterTts();
        if (await tts.setLanguage('ar') == 1 && _canAnnounceEntry) {
          await tts.speak(_introduction);
        }
      } catch (error) {
        debugPrint('Device voice introduction failed: $error');
      }
    }
  }

  Future<void> _endDeviceIntroduction() async {
    _introSuperseded = true;
    final tts = _deviceVoice;
    _deviceVoice = null;
    if (tts == null) return;
    try {
      await tts.stop();
    } catch (error) {
      debugPrint('Could not stop the device voice: $error');
    }
  }

  Future<void> _loadPreferences() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });

    try {
      final preferences = await _preferencesService.load();
      if (!mounted) return;
      setState(() {
        _voicePersona = preferences.voicePersona;
        _speechRate = preferences.speechRate;
        _loading = false;
      });
      await _voiceService.applyPreferences(
        voicePersona: _voicePersona,
        speechRate: _speechRate,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
      debugPrint('Could not load voice preferences: $error');
    }
  }

  Future<void> _speak(String message) async {
    try {
      await _voiceService.speak(message);
    } catch (error) {
      debugPrint('Voice preferences guidance failed: $error');
    }
  }

  Future<void> _previewSelectedVoice(String persona) async {
    await _endDeviceIntroduction();
    if (!mounted) return;
    try {
      await _voiceService.speak(
        'مرحبًا، هذا مثال صوتي لمعاينة الصوت المحدد.',
        voicePersona: persona,
        speechRate: _speechRate,
      );
    } catch (error) {
      debugPrint('Selected voice preview failed: $error');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تعذر تشغيل معاينة الصوت.')),
      );
    }
  }

  Future<void> _savePreferences() async {
    setState(() => _saving = true);
    await _endDeviceIntroduction();
    if (!mounted) return;

    try {
      final preferences = VoicePreferences(
        voicePersona: _voicePersona,
        speechRate: _speechRate,
      );
      await _preferencesService.save(preferences);
      await _voiceService.applyPreferences(
        voicePersona: _voicePersona,
        speechRate: _speechRate,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم حفظ التغييرات.')),
      );
      await _speak('تم حفظ التغييرات وتطبيق الصوت وسرعة الكلام المحددين.');
    } catch (error) {
      if (!mounted) return;
      debugPrint('Could not save voice preferences: $error');
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('تعذر حفظ التغييرات. تحقق من الاتصال ثم حاول مرة أخرى.'),
        ),
      );
      await _speak('تعذر حفظ التغييرات. تحقق من الاتصال ثم حاول مرة أخرى.');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _rateDescription(double rate) {
    if (rate < 0.55) return 'بطيئة';
    if (rate < 0.8) return 'متوسطة';
    return 'سريعة';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('تفضيلات الصوت')),
        body: SafeArea(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _loadFailed
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text(
                              'تعذر تحميل تفضيلات الصوت.',
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton(
                              onPressed: _loadPreferences,
                              child: const Text('إعادة المحاولة'),
                            ),
                          ],
                        ),
                      ),
                    )
                  : AbsorbPointer(
                      absorbing: _saving,
                      child: ListView(
                        padding: const EdgeInsets.all(24),
                        children: [
                          Text(
                            'اختاري الصوت وسرعة الكلام المناسبة لك.',
                            style: theme.textTheme.bodyLarge,
                          ),
                          const SizedBox(height: 24),
                          DropdownButtonFormField<String>(
                            initialValue: _voicePersona,
                            decoration: const InputDecoration(
                              labelText: 'الصوت',
                              prefixIcon: Icon(Icons.record_voice_over),
                              border: OutlineInputBorder(),
                            ),
                            items: const [
                              DropdownMenuItem(
                                value: 'sara',
                                child: Text('سارة'),
                              ),
                              DropdownMenuItem(
                                value: 'abdulaziz',
                                child: Text('عبدالعزيز'),
                              ),
                            ],
                            onChanged: (value) {
                              if (value != null) {
                                setState(() => _voicePersona = value);
                                unawaited(_previewSelectedVoice(value));
                              }
                            },
                          ),
                          const SizedBox(height: 32),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'سرعة الكلام',
                                  style: theme.textTheme.titleMedium,
                                ),
                              ),
                              Text(_rateDescription(_speechRate)),
                            ],
                          ),
                          Slider(
                            value: _speechRate,
                            min: 0.3,
                            max: 1.0,
                            divisions: 7,
                            label: _speechRate.toStringAsFixed(1),
                            onChanged: (value) =>
                                setState(() => _speechRate = value),
                          ),
                          const Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [Text('بطيئة'), Text('سريعة')],
                          ),
                          const SizedBox(height: 32),
                          FilledButton.icon(
                            onPressed: _saving ? null : _savePreferences,
                            icon: _saving
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.save_outlined),
                            label: const Text('حفظ التغييرات'),
                          ),
                        ],
                      ),
                    ),
        ),
      ),
    );
  }
}
