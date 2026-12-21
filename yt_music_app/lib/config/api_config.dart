class ApiConfig {
  // 🌐 Production Server (Audio & Search)
  static const String _productionUrl = 'https://music.growkub.com/api';
  // 🌐 Web Admin & Telemetry Backend (mplay_web)
  static const String _webBackendUrl = 'https://mplay.growkub.com/api';

  static String get baseUrl {
    return _productionUrl;
  }

  static String searchUrl(String query, {int limit = 20, int offset = 0}) => 
    '$baseUrl/search?q=${Uri.encodeComponent(query)}&limit=$limit&offset=$offset';
  static String streamUrl(String videoId) => '$baseUrl/stream/$videoId';
  static String infoUrl(String videoId) => '$baseUrl/info/$videoId';
  static String audioUrl(String videoId) => '$baseUrl/audio-url/$videoId';
  static String get speechToTextUrl => '$baseUrl/speech-to-text';
  static String get prewarmUrl => '$baseUrl/prewarm';
  static String get heartbeatUrl => '$_webBackendUrl/heartbeat';
  static String get coffeeQrUrl => '$_webBackendUrl/coffee';
  
  // 📥 Update URL
  static String get updateUrl => 'https://music.growkub.com/version.json';
}
