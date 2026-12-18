import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'l10n/app_localizations.dart';
import 'dart:io';
import 'services/audio_handler.dart';
import 'services/song_provider.dart';
import 'services/equalizer_provider.dart';
import 'screens/splash_screen.dart';

/// Bypass SSL certificate date errors only for trusted app domains
/// (common on car head units and emulators running Android 12-14 with wrong clock).
class MyHttpOverrides extends HttpOverrides {
  static bool _isTrustedHost(String host) {
    return host == 'music.growkub.com' ||
        host == 'mplay.growkub.com' ||
        host.endsWith('.ytimg.com') ||
        host == 'suggestqueries.google.com';
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..badCertificateCallback =
          (X509Certificate cert, String host, int port) => _isTrustedHost(host);
  }
}

// Global audio handler (nullable to prevent LateInitializationError)
MyAudioHandler? audioHandler;
// Global EQ provider — set after audioHandler is ready in SplashScreen
EqualizerProvider? equalizerProvider;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Fix SSL certificate issues on car head units / emulators
  HttpOverrides.global = MyHttpOverrides();

  // Init sqflite for desktop platforms (fast, local only)
  if (Platform.isWindows || Platform.isLinux) {
    try {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    } catch (e) {
      // Ignore if not on desktop
    }
  }

  // Run app immediately — SplashScreen handles heavy async init
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => SongProvider()),
      ],
      child: const MyApp(),
    ),
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'M-PLAY',
      debugShowCheckedModeBanner: false,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.black,
          elevation: 0,
        ),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFFF5722), // Deep Orange
          brightness: Brightness.dark,
          surface: Colors.black,
        ),
        textTheme: ThemeData.dark().textTheme.apply(
          bodyColor: Colors.white,
          displayColor: Colors.white,
          fontFamily: 'sans-serif',
        ),
      ),
      home: const SplashScreen(),
    );
  }
}
