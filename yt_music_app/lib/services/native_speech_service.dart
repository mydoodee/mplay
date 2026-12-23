import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Service ที่เรียก Android SpeechRecognizer API โดยตรง (in-process)
/// พร้อม fallback chain ไปยัง on-device และ Activity-based Google Speech Dialog
class NativeSpeechService {
  static const _channel = MethodChannel('com.ytmusic.yt_music_app/speech');
  static const _eventChannel = EventChannel(
    'com.ytmusic.yt_music_app/speech_events',
  );

  /// Cached broadcast stream — ป้องกันไม่ให้เรียก receiveBroadcastStream() ซ้ำ
  static Stream<Map<String, dynamic>>? _cachedEventStream;

  /// แปลง locale เช่น "th" -> "th-TH", "en" -> "en-US"
  static String normalizeLocale(String locale) {
    final lower = locale.trim().toLowerCase().replaceAll('_', '-');
    if (lower.startsWith('th')) return 'th-TH';
    if (lower.startsWith('en')) return 'en-US';
    return locale.isEmpty ? 'th-TH' : locale.replaceAll('_', '-');
  }

  /// เช็คว่ามี speech recognizer พร้อมใช้งานบนอุปกรณ์นี้หรือไม่ (Android เท่านั้น)
  static Future<bool> isAvailable() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final result = await _channel.invokeMethod<bool>(
        'checkRecognizerAvailable',
      );
      return result ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// เตรียม EventChannel ให้พร้อมรับ events ก่อนเริ่ม recognition
  static Future<void> ensureEventChannelReady() async {
    if (kIsWeb || !Platform.isAndroid) return;
    if (_cachedEventStream == null) {
      _cachedEventStream = _eventChannel.receiveBroadcastStream().map((event) {
        if (event is Map) {
          return Map<String, dynamic>.from(event);
        }
        return <String, dynamic>{'event': 'unknown'};
      }).asBroadcastStream();

      await Future.delayed(const Duration(milliseconds: 60));
    }
  }

  /// เริ่มรับเสียงแบบ YouTube (in-process live partial results + RMS เป็นตัวหลัก)
  static Future<String?> recognize({
    String locale = 'th-TH',
    bool preferActivity = false,
  }) async {
    if (kIsWeb || !Platform.isAndroid) {
      throw PlatformException(
        code: 'NO_RECOGNIZER',
        message: 'Native speech recognizer is only available on Android',
      );
    }

    await ensureEventChannelReady();
    final normalizedLocale = normalizeLocale(locale);

    final result = await _channel
        .invokeMethod<String>('startVoiceRecognition', {
          'locale': normalizedLocale,
          'preferActivity': preferActivity,
        })
        .timeout(
          const Duration(seconds: 25),
          onTimeout: () {
            stop();
            return null;
          },
        );
    return result;
  }

  /// หยุดการฟัง
  static Future<void> stop() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('stopVoiceRecognition');
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  /// เริ่มอัดเสียง PCM 16kHz WAV ผ่าน Android AudioRecord โดยตรง (auto-probe AudioSource + Adaptive VAD)
  /// ใช้เป็น Layer 2 Fallback บนจอรถยนต์ AOSP ที่ไม่มี Google Speech Recognizer
  static Future<bool> startPcmRecording() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    await ensureEventChannelReady();
    try {
      final ok = await _channel.invokeMethod<bool>('startPcmRecording');
      return ok ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// หยุดอัดเสียง PCM แล้วส่ง event `pcmReady` (wavBase64) ออกมาทันที
  static Future<void> stopPcmRecording() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('stopPcmRecording');
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  /// ยกเลิกการอัดเสียง PCM โดยไม่ส่งไฟล์
  static Future<void> cancelPcmRecording() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('cancelPcmRecording');
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  /// ล้าง cache ของ Speech Engine ที่จำไว้ (ใช้เวลาอยากให้ระบบค้นหาใหม่)
  static Future<void> clearPreferredEngine() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('clearPreferredEngine');
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  /// เช็คว่าเครื่องนี้จำไว้ว่าต้องเปิด AI Voice ทันที (0ms) หรือไม่ (สำหรับจอรถยนต์ที่ไม่มี Google Voice)
  static Future<bool> getPreferAiVoice() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>('getPreferAiVoice');
      return res ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// บันทึกโหมดเสียงที่ใช้งานได้ดีบนเครื่องนี้ (ทำให้ครั้งถัดไปเปิดไมค์ทันทีใน 0ms)
  static Future<void> setPreferAiVoice(bool prefer) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setPreferAiVoice', {'prefer': prefer});
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  /// ดึงข้อมูลวินิจฉัย Speech Recognizer บนเครื่อง (services, default, cached engine)
  static Future<Map<String, dynamic>> getDiagnostics() async {
    if (kIsWeb || !Platform.isAndroid) return {};
    try {
      final res = await _channel.invokeMethod<Map>('getSpeechDiagnostics');
      if (res != null) return Map<String, dynamic>.from(res);
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
    return {};
  }

  /// Stream ของ speech events (engine, ready, speechStart, speechEnd, partialResult, finalResult, rms, pcmReady, pcmError, error)
  static Stream<Map<String, dynamic>> get events {
    if (kIsWeb || !Platform.isAndroid) {
      return const Stream.empty();
    }
    _cachedEventStream ??= _eventChannel.receiveBroadcastStream().map((event) {
      if (event is Map) {
        return Map<String, dynamic>.from(event);
      }
      return <String, dynamic>{'event': 'unknown'};
    }).asBroadcastStream();
    return _cachedEventStream!;
  }
}
