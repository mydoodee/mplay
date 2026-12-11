import 'dart:convert';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../models/song.dart';
import '../config/api_config.dart';

class ApiService {
  // 🎵 Singleton pattern — ใช้ client เดียวกันตลอดเพื่อ connection pooling
  static final ApiService _instance = ApiService._internal();
  factory ApiService() => _instance;
  ApiService._internal();

  final http.Client _client = http.Client();

  // ⏱️ Timeout settings (aligned with server WORKER_TIMEOUT = 25s)
  static const Duration _searchTimeout = Duration(seconds: 25);
  static const Duration _urlTimeout = Duration(seconds: 25);
  static const Duration _infoTimeout = Duration(seconds: 20);
  final Map<String, DateTime> _recentPrewarms = {};
  static const Duration _prewarmCooldown = Duration(seconds: 60);

  Future<List<Song>> searchSongs(
    String query, {
    int limit = 20,
    int offset = 0,
  }) async {
    try {
      final response = await _client
          .get(
            Uri.parse(ApiConfig.searchUrl(query, limit: limit, offset: offset)),
          )
          .timeout(_searchTimeout);

      if (response.statusCode == 200) {
        final Map<String, dynamic> data = json.decode(
          utf8.decode(response.bodyBytes),
        );
        final List<dynamic> results = data['results'] ?? [];
        return results.map((json) => Song.fromJson(json)).toList();
      } else {
        throw Exception('Failed to load songs: ${response.statusCode}');
      }
    } on TimeoutException {
      if (kDebugMode) {
        print('ApiService Error (Search): Timeout');
      }
      return [];
    } catch (e) {
      if (kDebugMode) {
        print('ApiService Error (Search): $e');
      }
      return [];
    }
  }

  /// 🔍 Fetch search suggestions from YouTube's public API
  Future<List<String>> getSearchSuggestions(String query) async {
    if (query.trim().isEmpty) return [];
    try {
      final response = await _client.get(
        Uri.parse(
          'https://suggestqueries.google.com/complete/search?client=youtube&ds=yt&q=${Uri.encodeComponent(query)}',
        ),
      );

      if (response.statusCode == 200) {
        // Response format is typically: window.google.ac.h(["query",[["suggestion1",0],["suggestion2",0]],...])
        // Or sometimes just JSON: ["query",["suggestion1","suggestion2",...]]
        final String body = response.body;
        
        // Simple regex to extract JSON part if it's wrapped in a callback
        final jsonMatch = RegExp(r'\[.*\]').firstMatch(body);
        if (jsonMatch != null) {
          final List<dynamic> data = json.decode(jsonMatch.group(0)!);
          if (data.length >= 2 && data[1] is List) {
            return (data[1] as List).map((e) {
              if (e is List && e.isNotEmpty) {
                return e[0].toString(); // Extract just the text from [text, type, ...]
              }
              return e.toString();
            }).toList();
          }
        }
      }
      return [];
    } catch (e) {
      if (kDebugMode) {
        print('ApiService Error (Suggestions): $e');
      }
      return [];
    }
  }

  Future<Song?> getSongInfo(String videoId) async {
    try {
      final response = await _client
          .get(Uri.parse(ApiConfig.infoUrl(videoId)))
          .timeout(_infoTimeout);

      if (response.statusCode == 200) {
        final Map<String, dynamic> data = json.decode(
          utf8.decode(response.bodyBytes),
        );
        return Song.fromJson(data);
      } else {
        throw Exception('Failed to load song info: ${response.statusCode}');
      }
    } on TimeoutException {
      if (kDebugMode) {
        print('ApiService Error (Info): Timeout');
      }
      return null;
    } catch (e) {
      if (kDebugMode) {
        print('ApiService Error (Info): $e');
      }
      return null;
    }
  }

  /// 🎵 Get direct audio URL with retry
  /// Returns Map: { 'url': String, 'isLive': bool, 'isHls': bool } or null
  Future<Map<String, dynamic>?> getAudioUrl(String videoId) async {
    // Attempt 1
    Map<String, dynamic>? result = await _fetchAudioUrl(videoId);
    if (result != null) return result;

    // Attempt 2 — retry once
    if (kDebugMode) {
      print('🔄 Retrying audio URL for: $videoId');
    }
    await Future.delayed(const Duration(milliseconds: 500));
    result = await _fetchAudioUrl(videoId);
    return result;
  }

  Future<Map<String, dynamic>?> _fetchAudioUrl(String videoId) async {
    try {
      final response = await _client
          .get(Uri.parse(ApiConfig.audioUrl(videoId)))
          .timeout(_urlTimeout);

      if (response.statusCode == 200) {
        final Map<String, dynamic> data = json.decode(
          utf8.decode(response.bodyBytes),
        );
        final url = data['url'] as String?;
        if (url != null && url.isNotEmpty) {
          return {
            'url': url,
            'isLive': data['isLive'] == true,
            'isHls': data['isHls'] == true,
          };
        }
      }
      return null;
    } on TimeoutException {
      if (kDebugMode) {
        print('ApiService Error (URL): Timeout for $videoId');
      }
      return null;
    } catch (e) {
      if (kDebugMode) {
        print('ApiService Error (URL): $e');
      }
      return null;
    }
  }

  /// 📦 Batch pre-resolve URLs for queue
  Future<Map<String, String?>> batchResolveUrls(List<String> videoIds) async {
    try {
      final response = await _client
          .post(
            Uri.parse('${ApiConfig.baseUrl}/audio-urls'),
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'videoIds': videoIds}),
          )
          .timeout(const Duration(seconds: 30));

      if (response.statusCode == 200) {
        final data = json.decode(utf8.decode(response.bodyBytes));
        final Map<String, dynamic> urls = data['urls'] ?? {};
        // รองรับทั้ง String format เดิม และ Map format ใหม่ { url, isLive, isHls }
        return urls.map((key, value) {
          if (value is Map) {
            return MapEntry(key, value['url'] as String?);
          }
          return MapEntry(key, value as String?);
        });
      }
      return {};
    } catch (e) {
      if (kDebugMode) {
        print('ApiService Error (Batch): $e');
      }
      return {};
    }
  }

  /// 🚀 v82: Prewarm server cache for instant playback (fire-and-forget, deduplicated)
  void prewarm(List<String> videoIds) {
    try {
      final now = DateTime.now();
      _recentPrewarms.removeWhere(
        (_, ts) => now.difference(ts) > _prewarmCooldown,
      );
      final ids = videoIds
          .where((id) => !id.startsWith('local_') && id.isNotEmpty)
          .where((id) {
            final last = _recentPrewarms[id];
            return last == null || now.difference(last) > _prewarmCooldown;
          })
          .take(10)
          .toList();
      if (ids.isEmpty) return;
      for (final id in ids) {
        _recentPrewarms[id] = now;
      }
      _client.post(
        Uri.parse(ApiConfig.prewarmUrl),
        headers: {'Content-Type': 'application/json'},
        body: json.encode({'videoIds': ids}),
      ).catchError((_) => http.Response('{}', 500));
    } catch (_) {}
  }
}
