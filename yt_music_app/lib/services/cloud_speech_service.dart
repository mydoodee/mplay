import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import '../config/api_config.dart';

enum CloudSttStatus { ok, noSpeech, notConfigured, error }

class CloudSttResult {
  final CloudSttStatus status;
  final String? text;
  final String? message;

  const CloudSttResult({required this.status, this.text, this.message});
}

/// CloudSpeechService — บันทึกเสียงแล้วส่งไปแปลงเป็นข้อความผ่าน Backend API
/// ใช้เป็น Fallback บนอุปกรณ์ที่ไม่มี Google Speech Recognizer (เช่น จอรถยนต์ AOSP)
class CloudSpeechService {
  static AudioRecorder? _recorder;
  static String? _currentPath;
  static bool _isRecording = false;

  static bool get isRecording => _isRecording;

  /// ส่งเสียง Base64 (WAV หรือ M4A) ไปแปลงเป็นข้อความผ่าน Backend API
  static Future<CloudSttResult> transcribeAudioBase64({
    required String base64Audio,
    String locale = 'th-TH',
    String format = 'wav',
    int sampleRate = 16000,
  }) async {
    try {
      if (base64Audio.length < 400) {
        return const CloudSttResult(status: CloudSttStatus.noSpeech);
      }

      if (kDebugMode) {
        print(
          '🎙️ CloudSpeechService: Sending $format audio (base64 len=${base64Audio.length}, locale=$locale)...',
        );
      }

      final response = await http
          .post(
            Uri.parse(ApiConfig.speechToTextUrl),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'audio': base64Audio,
              'locale': locale,
              'format': format,
              'sampleRate': sampleRate,
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (response.statusCode == 200) {
        final data = json.decode(utf8.decode(response.bodyBytes));
        final text = (data['text'] as String?)?.trim();
        if (kDebugMode) print('✅ CloudSpeechService STT result: "$text"');
        if (text != null && text.isNotEmpty) {
          return CloudSttResult(status: CloudSttStatus.ok, text: text);
        }
        return const CloudSttResult(status: CloudSttStatus.noSpeech);
      }

      if (response.statusCode == 503) {
        if (kDebugMode) {
          print('⚠️ CloudSpeechService 503 (not configured): ${response.body}');
        }
        return const CloudSttResult(
          status: CloudSttStatus.notConfigured,
          message: 'STT_NOT_CONFIGURED',
        );
      }

      if (kDebugMode) {
        print(
          '❌ CloudSpeechService API error: ${response.statusCode} - ${response.body}',
        );
      }
      return CloudSttResult(
        status: CloudSttStatus.error,
        message: 'HTTP_${response.statusCode}',
      );
    } catch (e) {
      if (kDebugMode) print('❌ CloudSpeechService transcribe error: $e');
      return CloudSttResult(
        status: CloudSttStatus.error,
        message: e.toString(),
      );
    }
  }

  /// เริ่มอัดเสียงจากไมค์ (ใช้เป็น fallback บน Windows/iOS หรือเมื่อ native AudioRecord ใช้ไม่ได้)
  static Future<bool> startRecording() async {
    try {
      _recorder ??= AudioRecorder();

      final hasPermission = await _recorder!.hasPermission();
      if (!hasPermission) {
        if (kDebugMode) print('🎙️ CloudSpeechService: No mic permission');
        return false;
      }

      final tempDir = await getTemporaryDirectory();
      _currentPath = '${tempDir.path}/speech_record.m4a';

      // ลบไฟล์เก่าถ้ามีอยู่
      final file = File(_currentPath!);
      if (await file.exists()) {
        await file.delete();
      }

      await _recorder!.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          sampleRate: 16000,
          numChannels: 1,
        ),
        path: _currentPath!,
      );

      _isRecording = true;
      if (kDebugMode) print('🎙️ CloudSpeechService: Recording started');
      return true;
    } catch (e) {
      if (kDebugMode) print('❌ CloudSpeechService startRecording error: $e');
      _isRecording = false;
      return false;
    }
  }

  /// หยุดอัดเสียง แล้วส่งไฟล์ไปยัง Backend API พร้อมสถานะละเอียด
  static Future<CloudSttResult> stopAndRecognizeDetailed({
    String locale = 'th-TH',
  }) async {
    if (!_isRecording || _recorder == null) {
      return const CloudSttResult(status: CloudSttStatus.noSpeech);
    }

    try {
      final path = await _recorder!.stop();
      _isRecording = false;

      if (path == null || !await File(path).exists()) {
        if (kDebugMode) print('❌ CloudSpeechService: Record file not found');
        return const CloudSttResult(status: CloudSttStatus.noSpeech);
      }

      final audioFile = File(path);
      final fileSize = await audioFile.length();
      if (fileSize < 1000) {
        if (kDebugMode) {
          print('⚠️ CloudSpeechService: File too small ($fileSize bytes)');
        }
        return const CloudSttResult(status: CloudSttStatus.noSpeech);
      }

      final audioBytes = await audioFile.readAsBytes();
      final base64Audio = base64Encode(audioBytes);
      return await transcribeAudioBase64(
        base64Audio: base64Audio,
        locale: locale,
        format: 'm4a',
        sampleRate: 16000,
      );
    } catch (e) {
      if (kDebugMode) print('❌ CloudSpeechService stopAndRecognize error: $e');
      _isRecording = false;
      return CloudSttResult(
        status: CloudSttStatus.error,
        message: e.toString(),
      );
    }
  }

  /// หยุดอัดเสียง แล้วส่งไฟล์ไปยัง Backend API เพื่อแปลงเป็นข้อความ
  /// คืนค่า String ข้อความที่แปลงได้ หรือ null ถ้าไม่พบเสียงพูด/เกิด error
  static Future<String?> stopAndRecognize({String locale = 'th-TH'}) async {
    final result = await stopAndRecognizeDetailed(locale: locale);
    return result.status == CloudSttStatus.ok ? result.text : null;
  }

  /// อ่านระดับเสียงปัจจุบันแบบ normalized 0.0 - 1.0 สำหรับทำแอนิเมชันคลื่นเสียงและตรวจจับความเงียบ
  static Future<double> getNormalizedAmplitude() async {
    if (!_isRecording || _recorder == null) return 0.0;
    try {
      final amp = await _recorder!.getAmplitude();
      // amp.current ปกติอยู่ช่วง -60 dB (เงียบ) ถึง 0 dB (ดังสุด)
      final normalized = ((amp.current + 50.0) / 45.0).clamp(0.0, 1.0);
      return normalized;
    } catch (_) {
      return 0.0;
    }
  }

  /// ยกเลิกการอัดเสียง
  static Future<void> cancel() async {
    try {
      if (_recorder != null && _isRecording) {
        await _recorder!.stop();
      }
    } catch (_) {}
    _isRecording = false;
  }
}
