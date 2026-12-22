import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/native_speech_service.dart';
import '../services/cloud_speech_service.dart';

enum _VoiceMode { native, cloud }

enum _VoiceUiState { initializing, listening, processing, done, idle, error }

/// YouTube-style Voice Search Screen
/// - คลิกไมค์แล้วฟังทันที (1 คลิก พูดได้เลย)
/// - แสดงคำพูดแบบ Real-time + คลื่นเสียงสีแดงตอบสนองตามความดังของเสียงพูด (RMS)
/// - หยุดพูดแล้วค้นหาเพลงให้ทันทีอัตโนมัติ
/// - Fallback อัตโนมัติ: Native SpeechRecognizer -> Activity -> Cloud AI (Groq Whisper)
class VoiceSearchDialog extends StatefulWidget {
  final String initialLocale;
  const VoiceSearchDialog({super.key, required this.initialLocale});

  @override
  State<VoiceSearchDialog> createState() => _VoiceSearchDialogState();
}

class _VoiceSearchDialogState extends State<VoiceSearchDialog>
    with TickerProviderStateMixin {
  late String _locale;
  _VoiceMode _mode = _VoiceMode.native;
  _VoiceUiState _uiState = _VoiceUiState.initializing;

  String _recognizedWords = '';
  String _partialWords = '';
  String _errorMessage = '';
  String _activeEngineLabel = '';
  bool _showTextInput = false;
  bool _activityLaunched = false;
  bool _hasCompleted = false;
  bool _usingNativePcm = false;

  // Real-time sound level (0.0 .. 1.0)
  double _soundLevel = 0.0;
  StreamSubscription<Map<String, dynamic>>? _eventSub;

  // Cloud fallback silence detection (used for non-Android plugin recorder)
  Timer? _cloudPollTimer;
  Timer? _cloudMaxTimer;
  bool _cloudHeardVoice = false;
  DateTime? _cloudSilenceSince;

  final TextEditingController _textController = TextEditingController();
  final FocusNode _textFocusNode = FocusNode();

  late AnimationController _pulseController;
  late AnimationController _waveController;

  bool get _isThai => _locale.startsWith('th');

  @override
  void initState() {
    super.initState();
    _locale = NativeSpeechService.normalizeLocale(widget.initialLocale);

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat(reverse: true);

    _waveController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();

    _initAndStart();
  }

  Future<void> _initAndStart() async {
    // 1. ขอสิทธิ์ไมโครโฟน
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      try {
        var status = await Permission.microphone.status;
        if (!status.isGranted) {
          status = await Permission.microphone.request();
          if (!status.isGranted) {
            if (!mounted) return;
            setState(() {
              _uiState = _VoiceUiState.error;
              _errorMessage = _isThai
                  ? 'กรุณาอนุญาตการใช้ไมโครโฟนเพื่อค้นหาด้วยเสียง'
                  : 'Please allow microphone access for voice search.';
            });
            return;
          }
        }
      } catch (_) {
        // permission_handler อาจไม่รองรับบน head unit บางรุ่น → ลองฟังต่อ
      }
    }

    if (!mounted) return;

    // 2. ตรวจสอบว่ามี Native Speech Recognizer บน Android หรือไม่
    final nativeAvailable = await NativeSpeechService.isAvailable();
    if (!mounted) return;

    if (nativeAvailable) {
      _startNativeListening();
    } else {
      // Fallback ไปใช้ Cloud Whisper AI (ใช้ได้บนจอรถยนต์ AOSP และ Windows!)
      await _startCloudListening();
    }
  }

  void _startNativeListening() {
    if (_hasCompleted) return;
    _cancelCloudTimers();
    NativeSpeechService.cancelPcmRecording();
    CloudSpeechService.cancel();
    HapticFeedback.mediumImpact();

    setState(() {
      _mode = _VoiceMode.native;
      _usingNativePcm = false;
      _uiState = _VoiceUiState.listening;
      _recognizedWords = '';
      _partialWords = '';
      _errorMessage = '';
      _activeEngineLabel = '';
      _activityLaunched = false;
      _soundLevel = 0.0;
    });

    _eventSub?.cancel();
    _eventSub = NativeSpeechService.events.listen((event) {
      if (!mounted || _hasCompleted || _mode != _VoiceMode.native) return;
      final eventType = event['event'] as String?;

      switch (eventType) {
        case 'engine':
          final name = (event['name'] as String? ?? '').trim();
          if (name.isNotEmpty) {
            setState(() => _activeEngineLabel = name);
          }
          break;
        case 'ready':
          setState(() {
            _uiState = _VoiceUiState.listening;
            _errorMessage = '';
          });
          break;
        case 'speechStart':
          setState(() => _uiState = _VoiceUiState.listening);
          break;
        case 'rms':
          final raw = (event['value'] as num?)?.toDouble() ?? 0.0;
          // Android RMS ปกติอยู่ช่วง -2 ถึง 10 dB
          final normalized = ((raw + 2.0) / 12.0).clamp(0.0, 1.0);
          setState(() {
            // smooth easing
            _soundLevel = _soundLevel * 0.55 + normalized * 0.45;
          });
          break;
        case 'partialResult':
          final text = (event['text'] as String? ?? '').trim();
          if (text.isNotEmpty) {
            setState(() => _partialWords = text);
          }
          break;
        case 'finalResult':
          final text = (event['text'] as String? ?? '').trim();
          if (text.isNotEmpty) {
            setState(() {
              _recognizedWords = text;
              _soundLevel = 0.0;
            });
          }
          break;
        case 'activityLaunched':
          setState(() {
            _activityLaunched = true;
            _uiState = _VoiceUiState.listening;
            _errorMessage = '';
          });
          break;
        case 'speechEnd':
          setState(() {
            _soundLevel = 0.0;
            if (_partialWords.isNotEmpty || _recognizedWords.isNotEmpty) {
              _uiState = _VoiceUiState.processing;
            }
          });
          break;
        case 'error':
          final code = event['code'] as String? ?? '';
          // ข้าม error ระหว่างทางที่ native กำลัง auto-advance / สลับไป Cloud AI
          if (code == 'WATCHDOG_TIMEOUT' || code == 'DEAD_MIC_ENGINE') break;
          // ถ้าได้ข้อความบางส่วนแล้วแต่ recognizer ตัด → ใช้ข้อความนั้นค้นหาเลย
          if ((code == 'NO_MATCH' || code == 'SPEECH_TIMEOUT') &&
              _partialWords.trim().isNotEmpty) {
            _completeWithText(_partialWords.trim());
            return;
          }
          if (code == 'NO_MATCH' ||
              code == 'SPEECH_TIMEOUT' ||
              code == 'PERMISSION_ERROR') {
            setState(() {
              _soundLevel = 0.0;
              _uiState = _VoiceUiState.idle;
              _errorMessage = _getFriendlyError(code);
            });
          }
          break;
      }
    });

    NativeSpeechService.recognize(locale: _locale)
        .then((result) {
          if (!mounted || _hasCompleted || _mode != _VoiceMode.native) return;
          final text = result?.trim() ?? '';
          if (text.isNotEmpty) {
            _completeWithText(text);
          } else if (_partialWords.trim().isNotEmpty) {
            _completeWithText(_partialWords.trim());
          } else {
            setState(() {
              _soundLevel = 0.0;
              _uiState = _VoiceUiState.idle;
              if (_errorMessage.isEmpty) {
                _errorMessage = _isThai
                    ? 'ไม่ได้ยินเสียงพูด แตะไมค์เพื่อลองอีกครั้ง'
                    : 'Didn\'t catch that. Tap the mic to try again.';
              }
            });
          }
        })
        .catchError((e) async {
          if (!mounted || _hasCompleted || _mode != _VoiceMode.native) return;
          String errStr = e.toString();
          if (e is PlatformException) {
            if (e.code == 'CANCELLED') return;
            errStr = '${e.code}: ${e.message ?? ''}';
          }

          // ถ้าเป็นสิทธิ์ไมโครโฟนจริงๆ ให้แจ้งผู้ใช้
          if (errStr.contains('PERMISSION_ERROR') ||
              errStr.contains('INSUFFICIENT_PERMISSIONS')) {
            setState(() {
              _soundLevel = 0.0;
              _uiState = _VoiceUiState.error;
              _errorMessage = _getFriendlyError(errStr);
            });
            return;
          }

          // Error อื่นๆ ทุกชนิดจาก Native (เช่น NO_RECOGNIZER, AUDIO_ERROR, SERVER_ERROR,
          // CLIENT_ERROR, DEAD_MIC_ENGINE ฯลฯ) → สลับไปใช้ AudioRecord PCM + Cloud AI อัตโนมัติ!
          await _startCloudListening();
        });
  }

  /// Cloud AI Voice Search (Layer 2)
  /// - บน Android: ใช้ Native AudioRecord 16kHz PCM WAV โดยตรง (auto-probe AudioSource + Adaptive VAD)
  /// - บน Windows / iOS หรือถ้า AudioRecord ไม่พร้อม: ใช้ record plugin fallback
  Future<void> _startCloudListening() async {
    if (_hasCompleted) return;
    _eventSub?.cancel();
    _cancelCloudTimers();
    await NativeSpeechService.stop();
    if (!mounted || _hasCompleted) return;
    HapticFeedback.mediumImpact();

    setState(() {
      _mode = _VoiceMode.cloud;
      _usingNativePcm = false;
      _uiState = _VoiceUiState.listening;
      _recognizedWords = '';
      _partialWords = '';
      _errorMessage = '';
      _activeEngineLabel = 'AI Voice';
      _activityLaunched = false;
      _soundLevel = 0.0;
      _cloudHeardVoice = false;
      _cloudSilenceSince = null;
    });

    if (!kIsWeb && Platform.isAndroid) {
      await NativeSpeechService.ensureEventChannelReady();
      if (!mounted || _hasCompleted) return;

      _eventSub?.cancel();
      _eventSub = NativeSpeechService.events.listen((event) async {
        if (!mounted || _hasCompleted || _mode != _VoiceMode.cloud) return;
        final eventType = event['event'] as String?;

        switch (eventType) {
          case 'engine':
            final name = (event['name'] as String? ?? '').trim();
            if (name.isNotEmpty) {
              setState(() => _activeEngineLabel = name);
            }
            break;
          case 'ready':
          case 'speechStart':
            setState(() {
              _uiState = _VoiceUiState.listening;
              _errorMessage = '';
            });
            break;
          case 'rms':
            final raw = (event['value'] as num?)?.toDouble() ?? 0.0;
            final normalized = ((raw + 2.0) / 12.0).clamp(0.0, 1.0);
            setState(() {
              _soundLevel = _soundLevel * 0.5 + normalized * 0.5;
            });
            break;
          case 'speechEnd':
            setState(() {
              _soundLevel = 0.0;
              _uiState = _VoiceUiState.processing;
            });
            break;
          case 'pcmReady':
            final wavBase64 = event['wavBase64'] as String? ?? '';
            setState(() {
              _soundLevel = 0.0;
              _uiState = _VoiceUiState.processing;
            });
            final sttResult = await CloudSpeechService.transcribeAudioBase64(
              base64Audio: wavBase64,
              locale: _locale,
              format: 'wav',
              sampleRate: 16000,
            );
            if (!mounted || _hasCompleted) return;
            _handleCloudSttResult(sttResult);
            break;
          case 'pcmError':
            final code = event['code'] as String? ?? '';
            if (code == 'PERMISSION_ERROR') {
              setState(() {
                _soundLevel = 0.0;
                _uiState = _VoiceUiState.error;
                _errorMessage = _getFriendlyError('PERMISSION_ERROR');
              });
            } else if (code == 'AUDIO_TOO_SHORT') {
              setState(() {
                _soundLevel = 0.0;
                _uiState = _VoiceUiState.idle;
                _errorMessage = _isThai
                    ? 'ไม่ได้ยินเสียงพูด แตะไมค์เพื่อลองอีกครั้ง'
                    : 'Didn\'t catch that. Tap the mic to try again.';
              });
            } else {
              // fallback ไปใช้ record plugin ถ้า AudioRecord เปิดไม่ได้
              await _startPluginCloudRecording();
            }
            break;
        }
      });

      final started = await NativeSpeechService.startPcmRecording();
      if (!mounted || _hasCompleted) return;
      if (started) {
        _usingNativePcm = true;
        return;
      }
    }

    await _startPluginCloudRecording();
  }

  Future<void> _startPluginCloudRecording() async {
    if (_hasCompleted) return;
    _eventSub?.cancel();
    _cancelCloudTimers();
    _usingNativePcm = false;

    final started = await CloudSpeechService.startRecording();
    if (!mounted || _hasCompleted) return;

    if (!started) {
      setState(() {
        _uiState = _VoiceUiState.error;
        _errorMessage = _isThai
            ? 'ไม่พบไมโครโฟนที่พร้อมใช้งาน กรุณาพิมพ์ค้นหาแทน'
            : 'Microphone unavailable. You can type to search.';
        _showTextInput = true;
      });
      Future.delayed(const Duration(milliseconds: 250), () {
        if (mounted) _textFocusNode.requestFocus();
      });
      return;
    }

    // ตรวจจับระดับเสียงเพื่อทำคลื่นเสียง + หยุดอัตโนมัติเมื่อพูดจบ (เงียบ 1.5 วิ)
    _cloudPollTimer = Timer.periodic(const Duration(milliseconds: 100), (_) async {
      if (!mounted || _uiState != _VoiceUiState.listening) return;
      final level = await CloudSpeechService.getNormalizedAmplitude();
      if (!mounted || _uiState != _VoiceUiState.listening) return;

      setState(() {
        _soundLevel = _soundLevel * 0.45 + level * 0.55;
      });

      if (level > 0.22) {
        _cloudHeardVoice = true;
        _cloudSilenceSince = null;
      } else if (_cloudHeardVoice) {
        _cloudSilenceSince ??= DateTime.now();
        if (DateTime.now().difference(_cloudSilenceSince!).inMilliseconds >= 1500) {
          _stopCloudAndRecognize();
        }
      }
    });

    // จำกัดเวลาอัดสูงสุด 10 วินาที
    _cloudMaxTimer = Timer(const Duration(seconds: 10), () {
      if (mounted && _uiState == _VoiceUiState.listening) {
        _stopCloudAndRecognize();
      }
    });
  }

  void _handleCloudSttResult(CloudSttResult result) {
    if (!mounted || _hasCompleted) return;
    switch (result.status) {
      case CloudSttStatus.ok:
        _completeWithText(result.text!.trim());
        break;
      case CloudSttStatus.notConfigured:
        setState(() {
          _soundLevel = 0.0;
          _uiState = _VoiceUiState.error;
          _errorMessage = _isThai
              ? 'ระบบ AI Voice บนเซิร์ฟเวอร์ยังไม่ได้ตั้งค่าคีย์ (GROQ_API_KEY) กรุณาพิมพ์ค้นหาหรืออัปเดต Google App'
              : 'Server AI Voice is not configured. Please type to search or update Google App.';
        });
        break;
      case CloudSttStatus.error:
        setState(() {
          _soundLevel = 0.0;
          _uiState = _VoiceUiState.idle;
          _errorMessage = _isThai
              ? 'เชื่อมต่อระบบแปลงเสียงไม่ได้ แตะไมค์เพื่อลองอีกครั้ง'
              : 'Could not reach speech service. Tap mic to retry.';
        });
        break;
      case CloudSttStatus.noSpeech:
        setState(() {
          _soundLevel = 0.0;
          _uiState = _VoiceUiState.idle;
          _errorMessage = _isThai
              ? 'ไม่ได้ยินเสียงพูด แตะไมค์เพื่อลองอีกครั้ง'
              : 'Didn\'t catch that. Tap the mic to try again.';
        });
        break;
    }
  }

  Future<void> _stopCloudAndRecognize() async {
    _cancelCloudTimers();
    if (_usingNativePcm) {
      setState(() {
        _uiState = _VoiceUiState.processing;
        _soundLevel = 0.0;
      });
      await NativeSpeechService.stopPcmRecording();
      return;
    }

    if (!CloudSpeechService.isRecording) return;

    setState(() {
      _uiState = _VoiceUiState.processing;
      _soundLevel = 0.0;
    });

    final result = await CloudSpeechService.stopAndRecognizeDetailed(
      locale: _locale,
    );
    if (!mounted || _hasCompleted) return;
    _handleCloudSttResult(result);
  }

  void _cancelCloudTimers() {
    _cloudPollTimer?.cancel();
    _cloudPollTimer = null;
    _cloudMaxTimer?.cancel();
    _cloudMaxTimer = null;
  }

  /// จบการค้นหาด้วยเสียง → แสดงข้อความที่จับได้สั้นๆ แล้วเด้งกลับไปค้นหาเพลงทันที (แบบ YouTube)
  void _completeWithText(String text) {
    if (_hasCompleted || !mounted) return;
    _hasCompleted = true;
    _cancelCloudTimers();
    _eventSub?.cancel();
    HapticFeedback.lightImpact();

    setState(() {
      _recognizedWords = text;
      _uiState = _VoiceUiState.done;
      _soundLevel = 0.0;
      _errorMessage = '';
    });

    Future.delayed(const Duration(milliseconds: 350), () {
      if (mounted) {
        Navigator.pop(context, text);
      }
    });
  }

  void _toggleLanguage() {
    final nextLocale = _isThai ? 'en-US' : 'th-TH';
    NativeSpeechService.stop();
    NativeSpeechService.cancelPcmRecording();
    CloudSpeechService.cancel();
    _cancelCloudTimers();

    setState(() {
      _locale = nextLocale;
      _errorMessage = '';
      _partialWords = '';
      _recognizedWords = '';
    });

    if (_mode == _VoiceMode.native) {
      _startNativeListening();
    } else {
      _startCloudListening();
    }
  }

  void _toggleVoiceMode() {
    if (_uiState == _VoiceUiState.processing || _uiState == _VoiceUiState.done) {
      return;
    }
    NativeSpeechService.stop();
    NativeSpeechService.cancelPcmRecording();
    CloudSpeechService.cancel();
    _cancelCloudTimers();

    if (_mode == _VoiceMode.native) {
      _startCloudListening();
    } else {
      _startNativeListening();
    }
  }

  void _handleMicTap() {
    if (_uiState == _VoiceUiState.processing || _uiState == _VoiceUiState.done) {
      return;
    }

    if (_uiState == _VoiceUiState.listening) {
      if (_mode == _VoiceMode.cloud) {
        _stopCloudAndRecognize();
      } else {
        // ถ้าระหว่างฟังมีคำพูดที่จับได้แล้ว → ค้นหาเลย
        if (_partialWords.trim().isNotEmpty) {
          final text = _partialWords.trim();
          NativeSpeechService.stop();
          _completeWithText(text);
        } else {
          NativeSpeechService.stop();
          setState(() {
            _uiState = _VoiceUiState.idle;
            _soundLevel = 0.0;
          });
        }
      }
    } else {
      // เริ่มฟังใหม่
      if (_mode == _VoiceMode.native) {
        _startNativeListening();
      } else {
        _startCloudListening();
      }
    }
  }

  String _getFriendlyError(String code) {
    if (code.contains('PERMISSION_ERROR') ||
        code.contains('INSUFFICIENT_PERMISSIONS')) {
      return _isThai
          ? 'กรุณาอนุญาตสิทธิ์การใช้ไมโครโฟนในการตั้งค่า'
          : 'Please grant microphone permission in Settings.';
    }
    if (code.contains('NETWORK_ERROR') ||
        code.contains('NETWORK_TIMEOUT') ||
        code.contains('SERVER_ERROR')) {
      return _isThai
          ? 'เชื่อมต่ออินเทอร์เน็ตไม่ได้ กรุณาลองใหม่'
          : 'Network error. Please check your connection.';
    }
    if (code.contains('NO_MATCH') || code.contains('SPEECH_TIMEOUT')) {
      return _isThai
          ? 'ไม่ได้ยินเสียงพูด แตะไมค์เพื่อพูดอีกครั้ง'
          : 'Didn\'t hear that. Tap the mic to try again.';
    }
    return _isThai
        ? 'ไม่สามารถรับเสียงได้ แตะไมค์เพื่อลองอีกครั้ง'
        : 'Voice search interrupted. Tap mic to retry.';
  }

  @override
  void dispose() {
    _pulseController.dispose();
    _waveController.dispose();
    _eventSub?.cancel();
    _cancelCloudTimers();
    _textController.dispose();
    _textFocusNode.dispose();
    NativeSpeechService.stop();
    NativeSpeechService.cancelPcmRecording();
    CloudSpeechService.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isListening = _uiState == _VoiceUiState.listening;
    final isProcessing = _uiState == _VoiceUiState.processing;
    final isDone = _uiState == _VoiceUiState.done;
    final displayText = _recognizedWords.isNotEmpty
        ? _recognizedWords
        : _partialWords;

    return Scaffold(
      backgroundColor: const Color(0xFF0F0F0F),
      body: SafeArea(
        child: Column(
          children: [
            // ── Top Bar (YouTube Style: Close + Language Toggle) ──
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: const Icon(
                      Icons.close_rounded,
                      color: Colors.white,
                      size: 28,
                    ),
                    onPressed: () => Navigator.pop(context),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!_showTextInput && !kIsWeb && Platform.isAndroid) ...[
                        GestureDetector(
                          onTap: _toggleVoiceMode,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF222222),
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.12),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _mode == _VoiceMode.cloud
                                      ? Icons.auto_awesome_rounded
                                      : Icons.graphic_eq_rounded,
                                  color: _mode == _VoiceMode.cloud
                                      ? const Color(0xFFFF9800)
                                      : Colors.white70,
                                  size: 15,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  _mode == _VoiceMode.cloud
                                      ? 'AI Voice'
                                      : 'Google',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      if (!_showTextInput)
                        GestureDetector(
                          onTap: _toggleLanguage,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF222222),
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.12),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.language_rounded,
                                  color: Colors.white70,
                                  size: 16,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  _isThai ? 'ไทย' : 'English',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (_showTextInput)
                        IconButton(
                          icon: const Icon(
                            Icons.mic_rounded,
                            color: Color(0xFFFF0000),
                            size: 26,
                          ),
                          onPressed: () {
                            setState(() {
                              _showTextInput = false;
                              _errorMessage = '';
                            });
                            _initAndStart();
                          },
                        ),
                    ],
                  ),
                ],
              ),
            ),

            // ── Main Content ──
            if (_showTextInput)
              Expanded(child: _buildTextInputFallback())
            else ...[
              // Upper Caption Area (YouTube Style)
              Expanded(
                flex: 3,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 32,
                    vertical: 20,
                  ),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Subtle status pill
                        Row(
                          children: [
                            AnimatedContainer(
                              duration: const Duration(milliseconds: 250),
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: isDone
                                    ? const Color(0xFF4CAF50)
                                    : isListening
                                    ? const Color(0xFFFF0000)
                                    : isProcessing
                                    ? const Color(0xFFF15A24)
                                    : const Color(0xFF666666),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              isDone
                                  ? (_isThai ? 'กำลังค้นหา...' : 'Searching...')
                                  : isProcessing
                                  ? (_isThai
                                        ? 'กำลังแปลงเสียงเป็นข้อความ...'
                                        : 'Processing speech...')
                                  : _activityLaunched
                                  ? (_isThai
                                        ? 'กำลังเปิดระบบรับเสียง...'
                                        : 'Opening voice input...')
                                  : isListening
                                  ? (_mode == _VoiceMode.cloud
                                        ? (_isThai
                                              ? 'กำลังฟัง (${_activeEngineLabel.isNotEmpty ? _activeEngineLabel : 'AI Voice'})...'
                                              : 'Listening (${_activeEngineLabel.isNotEmpty ? _activeEngineLabel : 'AI Voice'})...')
                                        : (_isThai
                                              ? 'กำลังฟัง...'
                                              : 'Listening...'))
                                  : (_isThai ? 'แตะไมค์เพื่อพูด' : 'Tap mic to speak'),
                              style: TextStyle(
                                color: isDone
                                    ? const Color(0xFF4CAF50)
                                    : Colors.white60,
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),

                        // Big YouTube Live Transcript
                        if (displayText.isNotEmpty)
                          Text(
                            displayText,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 32,
                              fontWeight: FontWeight.w500,
                              height: 1.3,
                            ),
                          )
                        else if (_errorMessage.isNotEmpty)
                          Text(
                            _errorMessage,
                            style: const TextStyle(
                              color: Color(0xFFCCCCCC),
                              fontSize: 22,
                              fontWeight: FontWeight.w400,
                              height: 1.4,
                            ),
                          )
                        else
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _isThai
                                    ? 'พูดชื่อเพลงหรือศิลปินได้เลย'
                                    : 'Speak a song or artist name',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 28,
                                  fontWeight: FontWeight.w500,
                                  height: 1.3,
                                ),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                _isThai
                                    ? 'เช่น "เพลงลูกทุ่งฮิต" หรือ "บอดี้สแลม"'
                                    : 'Try saying "Top hits" or an artist name',
                                style: const TextStyle(
                                  color: Color(0xFF777777),
                                  fontSize: 15,
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              ),

              // ── Center-Bottom: YouTube Reactive Red Mic Button ──
              Expanded(
                flex: 3,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 210,
                      height: 210,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          // Reactive Outer Sound Wave Ring 2
                          if (isListening && !_activityLaunched)
                            AnimatedBuilder(
                              animation: _waveController,
                              builder: (context, _) {
                                final idleWave =
                                    0.06 *
                                    math.sin(
                                      _waveController.value * 2 * math.pi,
                                    );
                                final scale =
                                    1.0 + (_soundLevel * 0.85) + idleWave;
                                return Transform.scale(
                                  scale: scale.clamp(0.95, 1.95),
                                  child: Container(
                                    width: 108,
                                    height: 108,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: const Color(
                                        0xFFFF0000,
                                      ).withValues(alpha: 0.14),
                                    ),
                                  ),
                                );
                              },
                            ),
                          // Reactive Inner Sound Wave Ring 1
                          if (isListening && !_activityLaunched)
                            AnimatedBuilder(
                              animation: _pulseController,
                              builder: (context, _) {
                                final baseScale =
                                    1.06 +
                                    (_pulseController.value * 0.1) +
                                    (_soundLevel * 0.45);
                                return Transform.scale(
                                  scale: baseScale.clamp(1.0, 1.65),
                                  child: Container(
                                    width: 100,
                                    height: 100,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: const Color(
                                        0xFFFF0000,
                                      ).withValues(alpha: 0.26),
                                    ),
                                  ),
                                );
                              },
                            ),

                          // Core Mic Button
                          GestureDetector(
                            onTap: _handleMicTap,
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 220),
                              width: 88,
                              height: 88,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: isDone
                                    ? const Color(0xFF2E7D32)
                                    : isListening
                                    ? const Color(0xFFFF0000)
                                    : isProcessing
                                    ? const Color(0xFFF15A24)
                                    : const Color(0xFF222222),
                                border: !isListening && !isProcessing && !isDone
                                    ? Border.all(
                                        color: const Color(0xFFFF0000),
                                        width: 2,
                                      )
                                    : null,
                                boxShadow: isListening
                                    ? [
                                        BoxShadow(
                                          color: const Color(
                                            0xFFFF0000,
                                          ).withValues(alpha: 0.45),
                                          blurRadius: 28,
                                          spreadRadius: 4,
                                        ),
                                      ]
                                    : [],
                              ),
                              child: Center(
                                child: isProcessing
                                    ? const SizedBox(
                                        width: 30,
                                        height: 30,
                                        child: CircularProgressIndicator(
                                          color: Colors.white,
                                          strokeWidth: 3,
                                        ),
                                      )
                                    : Icon(
                                        isDone
                                            ? Icons.check_rounded
                                            : Icons.mic_rounded,
                                        color: Colors.white,
                                        size: 40,
                                      ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // Hint below mic
                    Text(
                      isProcessing
                          ? (_isThai ? 'กำลังค้นหาเพลง...' : 'Recognizing...')
                          : isListening
                          ? (_mode == _VoiceMode.cloud
                                ? (_isThai
                                      ? 'พูดเสร็จแล้วรอสักครู่ หรือแตะไมค์เพื่อค้นหาเลย'
                                      : 'Finish speaking or tap mic to search')
                                : (_isThai
                                      ? 'พูดจบแล้วระบบจะค้นหาให้อัตโนมัติ'
                                      : 'Will search automatically when done'))
                          : (_isThai
                                ? 'แตะไมค์เพื่อพูดอีกครั้ง'
                                : 'Tap the mic to try again'),
                      style: const TextStyle(
                        color: Color(0xFF888888),
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 20),

                    // Keyboard fallback pill
                    GestureDetector(
                      onTap: () {
                        NativeSpeechService.stop();
                        NativeSpeechService.cancelPcmRecording();
                        CloudSpeechService.cancel();
                        _cancelCloudTimers();
                        setState(() {
                          _uiState = _VoiceUiState.idle;
                          _showTextInput = true;
                        });
                        Future.delayed(const Duration(milliseconds: 200), () {
                          if (mounted) _textFocusNode.requestFocus();
                        });
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1C1C1C),
                          borderRadius: BorderRadius.circular(24),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.keyboard_rounded,
                              color: Colors.white60,
                              size: 18,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              _isThai ? 'พิมพ์ค้นหาแทน' : 'Type to search',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTextInputFallback() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: const BoxDecoration(
              color: Color(0xFF1C1C1C),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.keyboard_rounded,
              color: Colors.white70,
              size: 34,
            ),
          ),
          const SizedBox(height: 16),
          Text(
            _isThai ? 'พิมพ์เพื่อค้นหาเพลง' : 'Type to search songs',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 17,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 20),
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF1C1C1C),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: const Color(0xFFFF0000).withValues(alpha: 0.45),
                width: 1.5,
              ),
            ),
            child: TextField(
              controller: _textController,
              focusNode: _textFocusNode,
              textInputAction: TextInputAction.search,
              style: const TextStyle(color: Colors.white, fontSize: 17),
              decoration: InputDecoration(
                hintText: _isThai ? 'พิมพ์ชื่อเพลงหรือศิลปิน...' : 'Type song or artist...',
                hintStyle: const TextStyle(
                  color: Color(0xFF666666),
                  fontSize: 15,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 16,
                ),
                border: InputBorder.none,
                suffixIcon: IconButton(
                  icon: const Icon(
                    Icons.search_rounded,
                    color: Color(0xFFFF0000),
                    size: 26,
                  ),
                  onPressed: () {
                    final text = _textController.text.trim();
                    if (text.isNotEmpty) Navigator.pop(context, text);
                  },
                ),
              ),
              onSubmitted: (text) {
                final trimmed = text.trim();
                if (trimmed.isNotEmpty) Navigator.pop(context, trimmed);
              },
            ),
          ),
          if (_errorMessage.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text(
              _errorMessage,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Color(0xFFFF8A80),
                fontSize: 13,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
