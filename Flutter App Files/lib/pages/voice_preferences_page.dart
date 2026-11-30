import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_tts/flutter_tts.dart';

import '../services/arabic_voice_command.dart';
import '../services/permission_service.dart';
import '../services/speech_recognition_service.dart';
import '../services/voice_feedback_service.dart';
import '../services/voice_preferences_service.dart';

enum _GuideStep { optIn, leave, edit }

class VoicePreferencesPage extends StatefulWidget {
  const VoicePreferencesPage({
    super.key,
    this.preferencesService,
    this.recognition,
    this.feedback,
    this.requestMicrophone = PermissionService.requestMicrophonePermission,
  });

  final VoicePreferencesService? preferencesService;
  final SpeechRecognitionService? recognition;
  final VoiceFeedbackService? feedback;
  final Future<bool> Function(BuildContext) requestMicrophone;

  @override
  State<VoicePreferencesPage> createState() => _VoicePreferencesPageState();
}

class _VoicePreferencesPageState extends State<VoicePreferencesPage> {
  static const _intro =
      'أنت الآن في صفحة تفضيلات الصوت. هل تريد استخدام التجربة الصوتية؟ قل نعم أو لا.';
  static const _leavePrompt =
      'هل تريد الرجوع إلى الملف الشخصي؟ قل نعم للرجوع، أو لا لتعديل التفضيلات هنا.';
  static const _ratePrompt =
      'قل سرعة بطيئة، أو متوسطة، أو سريعة. ولتغيير السرعة خطوة واحدة قل أسرع أو أبطأ.';
  static const _commands =
      'لاختيار الصوت قل سارة أو عبد العزيز. $_ratePrompt '
      'قل معاينة لسماع الاختيار، ثم حفظ التغييرات. للعودة قل رجوع.';
  static const _sample =
      'مرحبًا، هذا مثال على الصوت وسرعة الكلام اللذين اخترتهما.';

  late final _preferences =
      widget.preferencesService ?? VoicePreferencesService();
  late final _speech = widget.recognition ?? SpeechRecognitionService.instance;
  late final _voice = widget.feedback ?? VoiceFeedbackService.instance;

  String _voicePersona = 'sara';
  double _speechRate = 1.0;
  bool _loading = true;
  bool _saving = false;
  bool _loadFailed = false;
  bool _voiceUnavailable = false;
  int _generation = 0;
  Completer<String?>? _answer;
  FlutterTts? _deviceVoice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadPreferences());
  }

  @override
  void dispose() {
    _stopGuide();
    super.dispose();
  }

  bool _current(int turn) =>
      mounted &&
      turn == _generation &&
      ModalRoute.of(context)?.isCurrent == true;

  Future<void> _stopGuide() async {
    _generation++;
    final answer = _answer;
    if (answer != null && !answer.isCompleted) answer.complete(null);
    final device = _deviceVoice;
    _deviceVoice = null;
    await Future.wait([
      _speech.cancelListening(),
      _voice.stop(),
      if (device != null) device.stop().then<void>((_) {}),
    ]);
  }

  Future<void> _loadPreferences() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final saved = await _preferences.load();
      if (!mounted) return;
      setState(() {
        _voicePersona = saved.voicePersona;
        _speechRate = saved.speechRate;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
      return;
    }
    await _startGuide();
  }

  Future<void> _startGuide() async {
    final turn = ++_generation;
    if (!_current(turn)) return;
    if (MediaQuery.accessibleNavigationOf(context)) {
      await SemanticsService.sendAnnouncement(
        View.of(context),
        'تفضيلات الصوت. اختر الصوت وسرعة الكلام ثم احفظ التغييرات.',
        TextDirection.rtl,
      );
      return;
    }
    setState(() => _voiceUnavailable = false);
    var step = _GuideStep.optIn;
    var prompt = _intro;
    var hasPermission = false;
    try {
      while (_current(turn)) {
        // Use the draft selection for previews without changing other pages.
        await _voice.speak(
          prompt,
          voicePersona: _voicePersona,
          speechRate: _speechRate,
        );
        if (!mounted || !_current(turn)) return;
        if (!hasPermission) {
          hasPermission = await widget.requestMicrophone(context);
          if (!_current(turn)) return;
          if (!hasPermission) {
            setState(() => _voiceUnavailable = true);
            return;
          }
        }
        final text = await _listenOnce(turn);
        if (!mounted || !_current(turn)) return;
        final command = normalizeVoiceCommand(text ?? '');
        if (command == 'ادخال يدوي' || command == 'ايقاف الصوت') return;
        switch (step) {
          case _GuideStep.optIn:
            if (isVoiceNo(command)) return;
            if (isVoiceYes(command)) step = _GuideStep.leave;
            prompt = step == _GuideStep.leave ? _leavePrompt : _intro;
          case _GuideStep.leave:
            if (isVoiceYes(command)) {
              Navigator.pop(context);
              return;
            }
            if (isVoiceNo(command)) step = _GuideStep.edit;
            prompt = step == _GuideStep.edit ? _commands : _leavePrompt;
          case _GuideStep.edit:
            if (command == 'رجوع' || command == 'الملف الشخصي') {
              Navigator.pop(context);
              return;
            }
            prompt = await _editByVoice(command);
        }
      }
    } catch (error) {
      if (!_current(turn)) return;
      debugPrint('Voice preferences guide failed: $error');
      setState(() => _voiceUnavailable = true);
      const message =
          'تعذرت التجربة الصوتية. يمكنك إعادة تشغيلها أو تعديل التفضيلات باللمس.';
      _showMessage(message);
      try {
        final tts = _deviceVoice = FlutterTts();
        if (await tts.setLanguage('ar') == 1 && _current(turn)) {
          await tts.speak('تفضيلات الصوت. $message');
        }
      } catch (error) {
        debugPrint('Device announcement failed: $error');
      }
    }
  }

  Future<String?> _listenOnce(int turn) async {
    final answer = _answer = Completer<String?>();
    void finish(String? text) {
      if (!answer.isCompleted) answer.complete(text);
    }

    try {
      final started = await _speech.startListening(
        localeId: _speech.arabicLocaleId,
        useLastPartialOnStop: true,
        onResult: finish,
        onStatus: (status) {
          if (status == 'notListening' || status == 'done') finish(null);
        },
        onError: (message) {
          if (!answer.isCompleted) finish(null);
        },
      );
      if (!_current(turn)) return null;
      if (!started) throw StateError('Speech input unavailable');
      return await answer.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () async {
          await _speech.stopListening();
          finish(null);
          return answer.future;
        },
      );
    } finally {
      if (identical(_answer, answer)) _answer = null;
      if (turn == _generation) await _speech.cancelListening();
    }
  }

  Future<String> _editByVoice(String recognized) async {
    final command = recognized.replaceAll('ة', 'ه');
    switch (command) {
      case 'ساره':
      case 'صوت ساره':
        setState(() => _voicePersona = 'sara');
        return 'اخترت صوت سارة. $_sample قل حفظ التغييرات لحفظ اختيارك.';
      case 'عبد العزيز':
      case 'عبدالعزيز':
      case 'صوت عبد العزيز':
      case 'صوت عبدالعزيز':
        setState(() => _voicePersona = 'abdulaziz');
        return 'اخترت صوت عبد العزيز. $_sample قل حفظ التغييرات لحفظ اختيارك.';
      case 'تغيير الصوت':
      case 'الصوت':
        return 'قل سارة أو عبد العزيز.';
      case 'سرعه الكلام':
      case 'تغيير سرعه الكلام':
        return _ratePrompt;
      case 'معاينه':
        return _sample;
      case 'حفظ':
      case 'احفظ':
      case 'حفظ التغييرات':
        return await _savePreferences();
    }
    final speed = command.replaceFirst(RegExp(r'^سرعه '), '');
    final rate = switch (speed) {
      'بطيئه' || 'بطيء' => 0.4,
      'متوسطه' || 'متوسط' => 0.7,
      'سريعه' || 'سريع' => 1.0,
      'اسرع' => ((_speechRate * 10).round() + 1).clamp(3, 10) / 10,
      'ابطا' => ((_speechRate * 10).round() - 1).clamp(3, 10) / 10,
      _ => null,
    };
    if (rate == null) return _commands;
    setState(() => _speechRate = rate);
    return 'سرعة الكلام الآن ${_rateDescription(rate)}. $_sample قل حفظ التغييرات لحفظ اختيارك.';
  }

  Future<void> _previewByTouch() async {
    final stop = _stopGuide();
    final turn = _generation;
    await stop;
    if (!_current(turn)) return;
    try {
      await _voice.speak(
        _sample,
        voicePersona: _voicePersona,
        speechRate: _speechRate,
      );
    } catch (error) {
      if (_current(turn)) _showMessage('تعذر تشغيل معاينة الصوت.');
    }
  }

  Future<String> _savePreferences() async {
    final saved = VoicePreferences(
      voicePersona: _voicePersona,
      speechRate: _speechRate,
    );
    setState(() => _saving = true);
    var message = 'تم حفظ التغييرات.';
    try {
      await _preferences.save(saved);
      await _voice.applyPreferences(
        voicePersona: saved.voicePersona,
        speechRate: saved.speechRate,
      );
    } catch (error) {
      message = 'تعذر حفظ التغييرات. تحقق من الاتصال ثم حاول مرة أخرى.';
      debugPrint('Could not save voice preferences: $error');
    } finally {
      if (mounted) {
        setState(() => _saving = false);
        _showMessage(message);
      }
    }
    return message;
  }

  Future<void> _saveByTouch() async {
    if (_saving) return;
    final stop = _stopGuide();
    final turn = _generation;
    await stop;
    if (!_current(turn) || _saving) return;
    final message = await _savePreferences();
    if (!_current(turn)) return;
    try {
      await _voice.speak(message);
    } catch (error) {
      debugPrint('Could not announce save result: $error');
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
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
                        'اختر الصوت وسرعة الكلام المناسبة لك.',
                        style: theme.textTheme.bodyLarge,
                      ),
                      if (_voiceUnavailable)
                        TextButton.icon(
                          onPressed: _startGuide,
                          icon: const Icon(Icons.mic),
                          label: const Text('إعادة تشغيل التجربة الصوتية'),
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
                          DropdownMenuItem(value: 'sara', child: Text('سارة')),
                          DropdownMenuItem(
                            value: 'abdulaziz',
                            child: Text('عبدالعزيز'),
                          ),
                        ],
                        onTap: _stopGuide,
                        onChanged: (value) {
                          if (value == null) return;
                          setState(() => _voicePersona = value);
                          unawaited(_previewByTouch());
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
                        onChangeStart: (_) => _stopGuide(),
                        onChanged: (value) =>
                            setState(() => _speechRate = value),
                        onChangeEnd: (_) => _previewByTouch(),
                      ),
                      const Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [Text('بطيئة'), Text('سريعة')],
                      ),
                      const SizedBox(height: 32),
                      FilledButton.icon(
                        onPressed: _saving ? null : _saveByTouch,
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
