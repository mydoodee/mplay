import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:audio_service/audio_service.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import '../models/song.dart';
import '../models/playlist.dart';
import 'api_service.dart';
import 'local_music_service.dart';
import 'usb_storage_service.dart';
import 'playback_state_service.dart';
import '../database/db_helper.dart';
import '../main.dart'; // To access audioHandler

class SongProvider with ChangeNotifier {
  final ApiService _apiService = ApiService();
  final DbHelper _dbHelper = DbHelper();
  final LocalMusicService _localMusicService = LocalMusicService();
  final Dio _dio = Dio();
  bool _startupPrewarmed = false;

  List<Song> _searchResults = [];
  List<Song> get searchResults => _searchResults;
  List<String> _suggestions = [];
  List<String> get suggestions => _suggestions;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  bool _isFetchingMore = false;
  bool get isFetchingMore => _isFetchingMore;

  bool _hasMoreResults = true;
  bool get hasMoreResults => _hasMoreResults;

  String _currentSearchQuery = '';
  final int _pageSize = 20;

  Song? _currentSong;
  Song? get currentSong => _currentSong;

  List<Song> _favorites = [];
  List<Song> get favorites => _favorites;

  List<Playlist> _playlists = [];
  List<Playlist> get playlists => _playlists;

  List<Song> _history = [];
  List<Song> get history => _history;
  bool _isHistoryLoaded = false;
  bool get isHistoryLoaded => _isHistoryLoaded;
  String? _lastHistorySavedSongId;

  // Local Music State
  final List<Song> _localSongs = [];
  List<Song> get localSongs => _localSongs;

  bool _isScanning = false;
  bool get isScanning => _isScanning;

  final List<String> _addedFolders = [];
  List<String> get addedFolders => _addedFolders;

  // USB / External Storage State
  List<StorageVolumeInfo> _usbVolumes = [];
  List<StorageVolumeInfo> get usbVolumes => _usbVolumes;

  StorageVolumeInfo? _selectedUsbVolume;
  StorageVolumeInfo? get selectedUsbVolume => _selectedUsbVolume;

  final Map<String, List<Song>> _usbSongsByVolume = {};
  final Map<String, Map<String, String>> _usbFoldersByVolume = {};
  String _selectedUsbFolder = ''; // '' = ทุกโฟลเดอร์
  String get selectedUsbFolder => _selectedUsbFolder;

  bool _isRefreshingUsb = false;
  bool get isRefreshingUsb => _isRefreshingUsb;

  bool _isScanningUsb = false;
  bool get isScanningUsb => _isScanningUsb;

  bool _hasAllFilesPermission = true;
  bool get hasAllFilesPermission => _hasAllFilesPermission;

  StreamSubscription<Map<String, dynamic>>? _usbEventSub;

  List<Song> usbSongsFor(String volumeId) =>
      _usbSongsByVolume[volumeId] ?? const [];

  List<Song> get selectedUsbSongs {
    final vol = _selectedUsbVolume;
    if (vol == null) return const [];
    final all = _usbSongsByVolume[vol.id] ?? const [];
    if (_selectedUsbFolder.isEmpty) return all;
    final folderMap = _usbFoldersByVolume[vol.id] ?? const {};
    return all
        .where((s) => folderMap[s.filePath ?? ''] == _selectedUsbFolder)
        .toList();
  }

  /// รายชื่อโฟลเดอร์ย่อยที่พบใน USB ที่เลือกอยู่
  List<String> get selectedUsbFolders {
    final vol = _selectedUsbVolume;
    if (vol == null) return const [];
    final folderMap = _usbFoldersByVolume[vol.id];
    if (folderMap == null || folderMap.isEmpty) return const [];
    final unique = folderMap.values.toSet().toList()..sort();
    return unique;
  }

  // Download State
  final Map<String, double> _downloadProgress = {}; // videoId → 0.0-1.0
  Map<String, double> get downloadProgress =>
      Map.unmodifiable(_downloadProgress);
  final Set<String> _downloadingIds = {};

  SongProvider() {
    // Initialize lazily or after the first frame
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadFavorites();
      _loadPlaylists();
      _loadHistory();
      _loadLocalSongs();
      _initAudioListener();
      _loadLastPlaybackState();
      _initUsbListener();
    });
  }

  @override
  void dispose() {
    _usbEventSub?.cancel();
    super.dispose();
  }

  void _initAudioListener() async {
    // Wait for audioHandler to be initialized
    while (audioHandler == null) {
      await Future.delayed(const Duration(milliseconds: 100));
    }

    // Sync current song with audio handler
    audioHandler!.mediaItem.listen((item) async {
      if (item != null && item.id.isNotEmpty) {
        final isLocal = item.extras?['isLocal'] == true;
        final filePath = item.extras?['filePath'] as String?;

        Uint8List? coverArtBytes;
        if (isLocal && filePath != null) {
          // If the song is already in _localSongs, just use its coverArtBytes
          try {
            final existing = _localSongs.firstWhere((s) => s.id == item.id);
            coverArtBytes = existing.coverArtBytes;
          } catch (_) {
            // Extract on the fly if not in RAM (e.g. played from Playlist/History)
            coverArtBytes = await _localMusicService.extractCoverArt(filePath);
          }
        }

        final playedSong = Song(
          id: item.id,
          title: item.title,
          artist: item.artist ?? '',
          thumbnail: item.artUri?.toString() ?? '',
          duration: item.duration?.inSeconds ?? 0,
          isLocal: isLocal,
          filePath: filePath,
          coverArtBytes: coverArtBytes,
        );

        Future.microtask(() {
          _currentSong = playedSong;
          notifyListeners();
        });

        // 🚀 บันทึกประวัติการเล่นเพลงอัตโนมัติ (อัปเดตใน RAM ทันที ไม่ต้อง query DB ซ้ำทุกเพลง)
        if (_lastHistorySavedSongId != item.id) {
          _lastHistorySavedSongId = item.id;
          _history.removeWhere((s) => s.id == playedSong.id);
          _history.insert(0, playedSong);
          if (_history.length > 50) {
            _history = _history.sublist(0, 50);
          }
          notifyListeners();
          _dbHelper.addToHistory(playedSong);
        }
      }
    });
  }

  Future<void> _loadLastPlaybackState() async {
    // Wait for audioHandler to be initialized
    while (audioHandler == null) {
      await Future.delayed(const Duration(milliseconds: 100));
    }

    try {
      final savedState = await PlaybackStateService.loadPlaybackState();
      if (savedState != null) {
        final Song song = savedState['song'] as Song;
        final int positionSec = savedState['position'] as int;
        final List<Song> queueSongs = savedState['queue'] as List<Song>;
        final int queueIndex = savedState['queueIndex'] as int;

        if (queueSongs.isNotEmpty) {
          if (kDebugMode) {
            print('⏮️ Restoring saved playback state: song=${song.title}, position=${positionSec}s');
          }
          await audioHandler!.restoreQueue(
            queueSongs,
            initialIndex: queueIndex,
            position: Duration(seconds: positionSec),
          );
        }
      }
    } catch (e) {
      if (kDebugMode) {
        print('❌ SongProvider: Error restoring playback state: $e');
      }
    }
  }

  Future<void> search(String query) async {
    _suggestions = []; // Clear suggestions when searching
    notifyListeners();
    if (query.isEmpty) return;
    _currentSearchQuery = query;
    _isLoading = true;
    _hasMoreResults = true;
    _searchResults = [];
    notifyListeners();

    final results = await _apiService.searchSongs(
      query,
      limit: _pageSize,
      offset: 0,
    );
    _searchResults = results;

    // 🚀 v82: Prewarm 4 เพลงแรกทันทีที่ค้นหาเจอ คลิกปุ๊บเล่นได้ทันทีแบบ YouTube
    if (results.isNotEmpty) {
      _apiService.prewarm(results.take(4).map((s) => s.id).toList());
    }

    if (results.length < _pageSize) {
      _hasMoreResults = false;
    }

    _isLoading = false;
    notifyListeners();
  }

  /// ล้างผลการค้นหา
  void clearSearch() {
    _searchResults = [];
    _currentSearchQuery = '';
    _hasMoreResults = true;
    _isLoading = false;
    notifyListeners();
  }

  Future<void> searchMore() async {
    if (_isFetchingMore || !_hasMoreResults || _currentSearchQuery.isEmpty) {
      return;
    }

    _isFetchingMore = true;
    notifyListeners();

    try {
      final currentOffset = _searchResults.length;
      final moreResults = await _apiService.searchSongs(
        _currentSearchQuery,
        limit: _pageSize,
        offset: currentOffset,
      );

      if (moreResults.isEmpty) {
        _hasMoreResults = false;
      } else {
        _searchResults.addAll(moreResults);
        if (moreResults.length < _pageSize) {
          _hasMoreResults = false;
        }
      }
    } catch (e) {
      if (kDebugMode) {
        print('Error in searchMore: $e');
      }
    } finally {
      _isFetchingMore = false;
      notifyListeners();
    }
  }

  Future<void> fetchSuggestions(String query) async {
    if (query.trim().isEmpty) {
      _suggestions = [];
      notifyListeners();
      return;
    }
    final suggestions = await _apiService.getSearchSuggestions(query);
    _suggestions = suggestions;
    notifyListeners();
  }

  void clearSuggestions() {
    _suggestions = [];
    notifyListeners();
  }

  Future<void> playSong(Song song, {List<Song>? queue, int index = 0}) async {
    try {
      if (queue != null && queue.isNotEmpty) {
        // หา index จาก song.id เพื่อป้องกันกรณีที่ index ผิดหรือ indexOf คืน -1
        final resolvedIndex = index >= 0 && index < queue.length
            ? index
            : queue.indexWhere((s) => s.id == song.id);
        final safeIndex = resolvedIndex >= 0 ? resolvedIndex : 0;
        await audioHandler?.setQueue(queue, initialIndex: safeIndex);
      } else {
        await audioHandler?.playSong(song);
      }
    } catch (e) {
      if (kDebugMode) {
        print('DB/Audio Error in playSong: $e');
      }
    }
  }

  Future<void> playAll(List<Song> songs, {int initialIndex = 0}) async {
    await audioHandler?.setQueue(songs, initialIndex: initialIndex);
  }

  Future<void> shuffleAll(List<Song> songs) async {
    final shuffled = List<Song>.from(songs)..shuffle();
    await playAll(shuffled);
    await audioHandler?.setShuffleMode(AudioServiceShuffleMode.all);
  }

  Future<void> playNext() async => audioHandler?.skipToNext();
  Future<void> playPrevious() async => audioHandler?.skipToPrevious();

  Future<void> _loadFavorites() async {
    try {
      final rawFavorites = await _dbHelper.getFavorites();
      final pending = <Song>[];
      for (final song in rawFavorites) {
        if (song.id.startsWith('local_') &&
            (song.filePath == null || song.filePath!.isEmpty)) {
          await _dbHelper.removeFavorite(song.id);
        } else {
          pending.add(song);
        }
      }
      _favorites = await Future.wait(pending.map(_withCoverArt));
      notifyListeners();
    } catch (e) {
      if (kDebugMode) print('Error loading favorites: $e');
    }
  }

  Future<void> _loadHistory() async {
    try {
      final rawHistory = await _dbHelper.getHistory();
      final pending = <Song>[];
      final seenIds = <String>{};
      for (final song in rawHistory) {
        if (song.id.startsWith('local_') &&
            (song.filePath == null || song.filePath!.isEmpty)) {
          await _dbHelper.removeFromHistory(song.id);
        } else if (seenIds.add(song.id)) {
          pending.add(song);
        }
      }
      _history = await Future.wait(pending.map(_withCoverArt));
      if (!_startupPrewarmed && _history.isNotEmpty) {
        _startupPrewarmed = true;
        final topIds = _history
            .where((s) => !s.isLocal && !s.isLive)
            .take(4)
            .map((s) => s.id)
            .toList();
        if (topIds.isNotEmpty) {
          _apiService.prewarm(topIds);
        }
      }
    } catch (e) {
      if (kDebugMode) print('Error loading history: $e');
    } finally {
      _isHistoryLoaded = true;
      notifyListeners();
    }
  }

  /// โหลด coverArtBytes จากไฟล์ถ้าเป็นเพลง local
  Future<Song> _withCoverArt(Song song) async {
    if (!song.isLocal || song.filePath == null || song.coverArtBytes != null) {
      return song;
    }
    try {
      final bytes = await _localMusicService.extractCoverArt(song.filePath!);
      if (bytes != null && bytes.isNotEmpty) {
        return Song(
          id: song.id,
          title: song.title,
          artist: song.artist,
          thumbnail: song.thumbnail,
          duration: song.duration,
          isLocal: song.isLocal,
          filePath: song.filePath,
          coverArtBytes: bytes,
        );
      }
    } catch (_) {}
    return song;
  }

  Future<void> toggleFavorite(Song song) async {
    try {
      final isFav = await _dbHelper.isFavorite(song.id);
      if (isFav) {
        await _dbHelper.removeFavorite(song.id);
      } else {
        await _dbHelper.addFavorite(song);
      }
      await _loadFavorites();
    } catch (e) {
      if (kDebugMode) print('Error toggling favorite: $e');
    }
  }

  Future<bool> isFavorite(String videoId) async {
    return await _dbHelper.isFavorite(videoId);
  }

  // ─── Playlists ───

  Future<void> _loadPlaylists() async {
    try {
      final maps = await _dbHelper.getPlaylists();
      _playlists = maps.map((m) => Playlist.fromMap(m)).toList();
      for (var playlist in _playlists) {
        final rawSongs = await _dbHelper.getSongsForPlaylist(playlist.id);
        final validSongs = <Song>[];
        for (final song in rawSongs) {
          if (song.id.startsWith('local_') &&
              (song.filePath == null || song.filePath!.isEmpty)) {
            await _dbHelper.removeSongFromPlaylist(playlist.id, song.id);
          } else {
            // โหลด cover art สำหรับเพลง local ใน playlists
            validSongs.add(await _withCoverArt(song));
          }
        }
        playlist.songs = validSongs;
      }
      notifyListeners();
    } catch (e) {
      if (kDebugMode) print('Error loading playlists: $e');
    }
  }

  Future<void> createNewPlaylist(String name) async {
    try {
      if (name.trim().isEmpty) return;
      await _dbHelper.createPlaylist(name.trim());
      await _loadPlaylists();
    } catch (e) {
      if (kDebugMode) print('Error creating playlist: $e');
    }
  }

  Future<void> deletePlaylist(int id) async {
    try {
      await _dbHelper.deletePlaylist(id);
      await _loadPlaylists();
    } catch (e) {
      if (kDebugMode) print('Error deleting playlist: $e');
    }
  }

  Future<bool> addSongToPlaylist(int playlistId, Song song) async {
    try {
      // ตรวจสอบในแรมก่อนว่าเพลงนี้เคยอยู่ในเพลย์ลิสต์นี้แล้วหรือยัง
      final playlistIndex = _playlists.indexWhere((p) => p.id == playlistId);
      if (playlistIndex != -1) {
        final exists = _playlists[playlistIndex].songs.any((s) => s.id == song.id);
        if (exists) {
          return false;
        }
      }

      final res = await _dbHelper.addSongToPlaylist(playlistId, song);
      if (res > 0) {
        await _loadPlaylists();
        return true;
      }
      return false;
    } catch (e) {
      if (kDebugMode) print('Error adding song to playlist: $e');
      return false;
    }
  }

  Future<void> removeSongFromPlaylist(int playlistId, String videoId) async {
    try {
      await _dbHelper.removeSongFromPlaylist(playlistId, videoId);
      await _loadPlaylists();
    } catch (e) {
      if (kDebugMode) print('Error removing song from playlist: $e');
    }
  }

  // ─── Local Music ───

  /// เพิ่มโฟลเดอร์เพลงจากเครื่อง / USB Drive
  Future<void> addLocalFolder() async {
    _isScanning = true;
    notifyListeners();

    try {
      final songs = await _localMusicService.pickFolderAndScan();
      if (songs.isNotEmpty) {
        // ลบเพลงซ้ำ (เช็คจาก filePath)
        for (final song in songs) {
          final exists = _localSongs.any((s) => s.filePath == song.filePath);
          if (!exists) {
            _localSongs.add(song);
            await _dbHelper.addLocalSong(song);
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        print('Error adding local folder: $e');
      }
    }

    _isScanning = false;
    notifyListeners();
  }

  /// เพิ่มไฟล์เพลงจากเครื่อง
  Future<void> addLocalFiles() async {
    _isScanning = true;
    notifyListeners();

    try {
      final songs = await _localMusicService.pickFiles();
      if (songs.isNotEmpty) {
        for (final song in songs) {
          final exists = _localSongs.any((s) => s.filePath == song.filePath);
          if (!exists) {
            _localSongs.add(song);
            await _dbHelper.addLocalSong(song);
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        print('Error adding local files: $e');
      }
    }

    _isScanning = false;
    notifyListeners();
  }

  /// ลบเพลง local ออกจากรายการ
  void removeLocalSong(Song song) {
    _localSongs.removeWhere((s) => s.filePath == song.filePath);
    _dbHelper.removeLocalSong(song.id);
    notifyListeners();
  }

  /// ลบเพลง local ทั้งหมด
  void clearLocalSongs() {
    _localSongs.clear();
    _dbHelper.clearLocalSongs();
    notifyListeners();
  }

  /// โหลดเพลง local จาก DB พร้อม cover art
  Future<void> _loadLocalSongs() async {
    final songs = await _dbHelper.getLocalSongs();
    _localSongs.clear();
    for (final song in songs) {
      _localSongs.add(await _withCoverArt(song));
    }
    notifyListeners();
  }

  // ─── USB / External Storage ───

  void _initUsbListener() {
    refreshUsbVolumes();
    _usbEventSub?.cancel();
    _usbEventSub = UsbStorageService.events.listen((event) {
      if (kDebugMode) print('🔌 USB storage event: $event');
      refreshUsbVolumes(autoScanNew: true);
    });
  }

  /// รีเฟรชรายชื่อ USB Drive ที่เชื่อมต่ออยู่ทั้งหมด
  Future<void> refreshUsbVolumes({bool autoScanNew = false}) async {
    if (_isRefreshingUsb) return;
    _isRefreshingUsb = true;
    notifyListeners();

    try {
      _hasAllFilesPermission = await UsbStorageService.hasAllFilesPermission();
      final previousIds = _usbVolumes.map((v) => v.id).toSet();
      final detected = await UsbStorageService.getExternalVolumes();
      _usbVolumes = detected;

      final currentIds = detected.map((v) => v.id).toSet();

      // ลบแคชของไดรฟ์ที่ถูกถอดออกแล้ว
      _usbSongsByVolume.removeWhere((id, _) => !currentIds.contains(id));
      _usbFoldersByVolume.removeWhere((id, _) => !currentIds.contains(id));

      // ถ้าไดรฟ์ที่เลือกอยู่ถูกถอดออก → กลับไปดูเพลงในเครื่อง
      if (_selectedUsbVolume != null &&
          !currentIds.contains(_selectedUsbVolume!.id)) {
        _selectedUsbVolume = null;
        _selectedUsbFolder = '';
      } else if (_selectedUsbVolume != null) {
        // อัปเดตข้อมูล volume ล่าสุด (เช่น canRead หลังให้สิทธิ์)
        _selectedUsbVolume = detected.firstWhere(
          (v) => v.id == _selectedUsbVolume!.id,
          orElse: () => _selectedUsbVolume!,
        );
      }

      // ถ้ามี USB เสียบเข้ามาใหม่ → สแกนอัตโนมัติในพื้นหลัง
      if (autoScanNew) {
        for (final vol in detected) {
          if (!previousIds.contains(vol.id)) {
            unawaited(scanUsbVolume(vol, forceRescan: true));
          }
        }
      }
    } catch (e) {
      if (kDebugMode) print('❌ Error refreshing USB volumes: $e');
    } finally {
      _isRefreshingUsb = false;
      notifyListeners();
    }
  }

  /// เลือกดูเพลงจาก USB Drive ที่ระบุ (ส่ง null เพื่อกลับไปดูเพลงในเครื่อง)
  Future<void> selectUsbVolume(StorageVolumeInfo? volume) async {
    _selectedUsbVolume = volume;
    _selectedUsbFolder = '';
    notifyListeners();

    if (volume != null && !_usbSongsByVolume.containsKey(volume.id)) {
      await scanUsbVolume(volume);
    }
  }

  /// เลือกกรองโฟลเดอร์ย่อยภายใน USB Drive ('' = ทุกโฟลเดอร์)
  void selectUsbFolder(String folder) {
    _selectedUsbFolder = folder;
    notifyListeners();
  }

  /// สแกนไฟล์เพลงทั้งหมดใน USB Drive
  Future<void> scanUsbVolume(
    StorageVolumeInfo volume, {
    bool forceRescan = false,
  }) async {
    if (!forceRescan && _usbSongsByVolume.containsKey(volume.id)) return;

    _isScanningUsb = true;
    notifyListeners();

    try {
      await _localMusicService.requestPermission();
      _hasAllFilesPermission = await UsbStorageService.hasAllFilesPermission();

      final result = await UsbStorageService.scanVolumeAudioFiles(volume);
      _usbSongsByVolume[volume.id] = result.songs;
      _usbFoldersByVolume[volume.id] = result.folderByFilePath;
    } catch (e) {
      if (kDebugMode) print('❌ Error scanning USB ${volume.path}: $e');
    } finally {
      _isScanningUsb = false;
      notifyListeners();
    }
  }

  /// ขอสิทธิ์เข้าถึงไฟล์ทั้งหมดสำหรับ Android 11+ (ช่วยให้อ่าน USB Drive ได้ทุกโฟลเดอร์)
  Future<void> requestAllFilesPermissionForUsb() async {
    await UsbStorageService.requestAllFilesPermission();
  }

  /// ลบประวัติการเล่นเพลงทั้งหมด
  Future<void> clearHistory() async {
    await _dbHelper.clearHistory();
    _history.clear();
    _lastHistorySavedSongId = null;
    notifyListeners();
  }

  /// ลบเพลงออกจากประวัติ
  Future<void> removeFromHistory(Song song) async {
    await _dbHelper.removeFromHistory(song.id);
    _history.removeWhere((s) => s.id == song.id);
    if (_lastHistorySavedSongId == song.id) {
      _lastHistorySavedSongId = null;
    }
    notifyListeners();
  }

  // ─── Download ───

  /// ตรวจสอบว่าเพลงนี้ download แล้วหรือยัง
  bool isDownloaded(String videoId) {
    return _localSongs.any(
      (s) => s.filePath != null && s.filePath!.contains(videoId),
    );
  }

  /// ตรวจสอบว่ากำลัง download อยู่หรือไม่
  bool isDownloading(String videoId) {
    return _downloadingIds.contains(videoId);
  }

  /// ดาวน์โหลดเพลงจาก YouTube แล้วบันทึกเป็นไฟล์ local
  Future<bool> downloadSong(Song song) async {
    if (song.isLocal) return false;
    if (isDownloaded(song.id)) return false;
    if (_downloadingIds.contains(song.id)) return false;

    _downloadingIds.add(song.id);
    _downloadProgress[song.id] = 0.0;
    notifyListeners();

    try {
      // 1. ดึง direct audio URL จาก Server
      final audioResult = await _apiService.getAudioUrl(song.id);
      if (audioResult == null) {
        throw Exception('ไม่สามารถดึง URL เพลงได้');
      }
      final audioUrl = audioResult['url'] as String;

      // 2. เตรียม path สำหรับบันทึกไฟล์ → Download/Mplay
      Directory downloadDir;
      if (Platform.isAndroid) {
        downloadDir = Directory('/storage/emulated/0/Download/Mplay');
      } else {
        final dir = await getApplicationDocumentsDirectory();
        downloadDir = Directory('${dir.path}/Mplay');
      }
      if (!await downloadDir.exists()) {
        await downloadDir.create(recursive: true);
      }

      // ใช้ชื่อไฟล์จาก title + [videoId] เพื่อป้องกันชื่อซ้ำและให้ isDownloaded() ตรวจพบได้จริง
      final safeTitle = song.title.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
      final filePath = '${downloadDir.path}/$safeTitle [${song.id}].m4a';

      // 3. ดาวน์โหลดไฟล์ด้วย Dio (reuse client + throttle progress เพื่อไม่ให้ UI กระตุก)
      DateTime lastNotify = DateTime.now();
      await _dio.download(
        audioUrl,
        filePath,
        onReceiveProgress: (received, total) {
          if (total > 0) {
            _downloadProgress[song.id] = received / total;
            // อัปเดต UI ไม่เกิน 2 ครั้ง/วินาที เพื่อประหยัด CPU
            final now = DateTime.now();
            if (now.difference(lastNotify).inMilliseconds > 500 ||
                received == total) {
              lastNotify = now;
              notifyListeners();
            }
          }
        },
        options: Options(
          headers: {'User-Agent': 'Mozilla/5.0'},
          receiveTimeout: const Duration(minutes: 5),
        ),
      );

      // 4. ตรวจสอบว่าไฟล์ถูกบันทึกสำเร็จ
      final file = File(filePath);
      if (!await file.exists() || await file.length() == 0) {
        throw Exception('ไฟล์ download ไม่สมบูรณ์');
      }

      // 5. สร้าง Song object สำหรับ local file
      final localSong = Song.fromLocalFile(
        filePath: filePath,
        title: song.title,
        artist: song.artist,
        duration: song.duration,
      );

      // 6. บันทึกเข้า local_songs DB + RAM list
      final exists = _localSongs.any((s) => s.filePath == filePath);
      if (!exists) {
        _localSongs.insert(0, await _withCoverArt(localSong));
        await _dbHelper.addLocalSong(localSong);
      }

      _downloadProgress[song.id] = 1.0;
      _downloadingIds.remove(song.id);
      notifyListeners();

      if (kDebugMode) print('✅ Downloaded: ${song.title} → $filePath');
      return true;
    } catch (e) {
      if (kDebugMode) print('❌ Download failed for ${song.title}: $e');
      _downloadProgress.remove(song.id);
      _downloadingIds.remove(song.id);
      notifyListeners();
      return false;
    }
  }
}
