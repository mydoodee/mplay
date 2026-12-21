import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config/api_config.dart';

class HeartbeatService {
  static final HeartbeatService _instance = HeartbeatService._internal();
  factory HeartbeatService() => _instance;
  HeartbeatService._internal();

  Timer? _timer;
  String? _deviceId;
  String? _deviceName;
  String _appVersion = '';

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _deviceId = prefs.getString('device_id');
    
    if (_deviceId == null) {
      // Generate a simple unique ID since we don't have uuid package
      final random = Random().nextInt(1000000);
      _deviceId = 'dev_${DateTime.now().millisecondsSinceEpoch}_$random';
      await prefs.setString('device_id', _deviceId!);
    }

    _deviceName = _getDeviceName();
    try {
      final info = await PackageInfo.fromPlatform();
      _appVersion = '${info.version}+${info.buildNumber}';
    } catch (_) {}

    // Send immediately on init
    _sendHeartbeat();

    // Send every 5 minutes (ลดจาก 1 นาที เพื่อประหยัด battery/network)
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(minutes: 5), (timer) {
      _sendHeartbeat();
    });
  }

  void dispose() {
    _timer?.cancel();
  }

  String _getDeviceName() {
    if (kIsWeb) return 'Web Browser';
    if (Platform.isAndroid) return 'Android Device';
    if (Platform.isIOS) return 'iOS Device';
    if (Platform.isWindows) return 'Windows Desktop';
    if (Platform.isMacOS) return 'Mac Desktop';
    if (Platform.isLinux) return 'Linux Desktop';
    return 'Unknown Device';
  }

  Future<void> _sendHeartbeat() async {
    try {
      final url = Uri.parse(ApiConfig.heartbeatUrl);

      await http.post(
        url,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'deviceId': _deviceId,
          'deviceName': _deviceName,
          'platform': kIsWeb ? 'web' : Platform.operatingSystem,
          'appVersion': _appVersion,
        }),
      ).timeout(const Duration(seconds: 10));
      debugPrint('❤️ Heartbeat sent to mplay_web');
    } catch (e) {
      debugPrint('⚠️ Heartbeat failed: $e');
    }
  }
}
