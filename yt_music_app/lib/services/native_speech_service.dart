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

  /// Stream ของ speech events (ready, speechStart, speechEnd, partialResult, finalResult, rms, error)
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
