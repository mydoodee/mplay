import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models/song.dart';
import 'local_music_service.dart';

/// ข้อมูลไดรฟ์ภายนอก / USB Drive ที่เชื่อมต่ออยู่
class StorageVolumeInfo {
  final String id;
  final String name;
  final String path;
  final bool isRemovable;
  final bool isPrimary;
  final bool isUsb;
  final bool canRead;
  final int totalBytes;
  final int freeBytes;
  final String? volumeName;

  const StorageVolumeInfo({
    required this.id,
    required this.name,
    required this.path,
    this.isRemovable = true,
    this.isPrimary = false,
    this.isUsb = true,
    this.canRead = true,
    this.totalBytes = 0,
    this.freeBytes = 0,
    this.volumeName,
  });

  factory StorageVolumeInfo.fromMap(Map<dynamic, dynamic> map) {
    return StorageVolumeInfo(
      id: (map['id'] ?? map['path'] ?? '').toString(),
      name: (map['name'] ?? 'USB Drive').toString(),
      path: (map['path'] ?? '').toString(),
      isRemovable: map['isRemovable'] == true,
      isPrimary: map['isPrimary'] == true,
      isUsb: map['isUsb'] != false,
      canRead: map['canRead'] != false,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
      freeBytes: (map['freeBytes'] as num?)?.toInt() ?? 0,
      volumeName: map['volumeName']?.toString(),
    );
  }

  /// แสดงขนาดพื้นที่ เช่น "12.4 GB / 32.0 GB"
  String get formattedSpace {
    if (totalBytes <= 0) return '';
    final usedBytes = (totalBytes - freeBytes).clamp(0, totalBytes);
    return '${_formatBytes(usedBytes)} / ${_formatBytes(totalBytes)}';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    if (bytes >= gb) {
      return '${(bytes / gb).toStringAsFixed(1)} GB';
    }
    return '${(bytes / mb).toStringAsFixed(0)} MB';
  }
}

/// ผลลัพธ์การสแกนเพลงจาก USB พร้อมข้อมูลโฟลเดอร์ย่อย
class UsbScanResult {
  final List<Song> songs;
  final Map<String, String> folderByFilePath;

  const UsbScanResult({
    required this.songs,
    required this.folderByFilePath,
  });
}

/// Service ตรวจจับและอ่านเพลงจาก USB Drive / External Storage (Android & Windows)
class UsbStorageService {
  static const _channel = MethodChannel('com.ytmusic.yt_music_app/storage');
  static const _eventChannel = EventChannel(
    'com.ytmusic.yt_music_app/storage_events',
  );

  static Stream<Map<String, dynamic>>? _cachedEventStream;

  /// Stream แจ้งเตือนแบบ Real-time เมื่อเสียบหรือถอด USB (Android)
  static Stream<Map<String, dynamic>> get events {
    if (kIsWeb || !Platform.isAndroid) {
      return const Stream.empty();
    }
    _cachedEventStream ??= _eventChannel.receiveBroadcastStream().map((event) {
      if (event is Map) {
        return Map<String, dynamic>.from(event);
      }
      return <String, dynamic>{'event': 'changed'};
    }).asBroadcastStream();
    return _cachedEventStream!;
  }

  /// ค้นหาไดรฟ์ USB / External Storage ที่เสียบอยู่ทั้งหมด
  static Future<List<StorageVolumeInfo>> getExternalVolumes() async {
    if (kIsWeb) return [];

    if (Platform.isAndroid) {
      try {
        final rawList = await _channel.invokeMethod<List<dynamic>>(
          'getStorageVolumes',
        );
        if (rawList == null) return [];
        return rawList
            .whereType<Map>()
            .map((m) => StorageVolumeInfo.fromMap(m))
            .where((v) => v.path.isNotEmpty)
            .toList();
      } catch (e) {
        if (kDebugMode) print('UsbStorageService: getExternalVolumes error: $e');
        return [];
      }
    }

    if (Platform.isWindows) {
      return _detectWindowsRemovableDrives();
    }

    return [];
  }

  /// ตรวจจับ USB Drive บน Windows (DriveType = 2 คือ Removable Disk)
  static Future<List<StorageVolumeInfo>> _detectWindowsRemovableDrives() async {
    try {
      final result = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        'Get-CimInstance Win32_LogicalDisk -Filter "DriveType=2" | Select-Object DeviceID,VolumeName,Size,FreeSpace | ConvertTo-Json -Compress',
      ]).timeout(const Duration(seconds: 4));

      if (result.exitCode != 0) return [];
      final out = (result.stdout as String).trim();
      if (out.isEmpty) return [];

      final decoded = jsonDecode(out);
      final items = decoded is List ? decoded : [decoded];
      final volumes = <StorageVolumeInfo>[];

      for (final item in items) {
        if (item is! Map) continue;
        final deviceId = (item['DeviceID'] ?? '').toString();
        if (deviceId.isEmpty) continue;
        final path = '$deviceId\\';
        if (!await Directory(path).exists()) continue;

        final volLabel = (item['VolumeName'] ?? '').toString().trim();
        final name = volLabel.isNotEmpty ? '$volLabel ($deviceId)' : 'USB Drive ($deviceId)';
        volumes.add(
          StorageVolumeInfo(
            id: deviceId,
            name: name,
            path: path,
            isRemovable: true,
            isPrimary: false,
            isUsb: true,
            canRead: true,
            totalBytes: (item['Size'] as num?)?.toInt() ?? 0,
            freeBytes: (item['FreeSpace'] as num?)?.toInt() ?? 0,
          ),
        );
      }
      return volumes;
    } catch (e) {
      if (kDebugMode) print('UsbStorageService: Windows USB detect error: $e');
      return [];
    }
  }

  /// สแกนไฟล์เพลงทั้งหมดใน USB Drive แบบรวดเร็ว
  static Future<UsbScanResult> scanVolumeAudioFiles(
    StorageVolumeInfo volume,
  ) async {
    if (kIsWeb) {
      return const UsbScanResult(songs: [], folderByFilePath: {});
    }

    if (Platform.isAndroid) {
      try {
        final rawList = await _channel.invokeMethod<List<dynamic>>(
          'scanVolumeAudioFiles',
          {
            'path': volume.path,
            'volumeName': volume.volumeName,
          },
        );

        final songs = <Song>[];
        final folderMap = <String, String>{};

        if (rawList != null) {
          for (final item in rawList) {
            if (item is! Map) continue;
            final path = (item['path'] ?? '').toString();
            if (path.isEmpty) continue;

            final title = (item['title'] ?? '').toString();
            final artist = (item['artist'] ?? 'Unknown Artist').toString();
            final duration = (item['duration'] as num?)?.toInt() ?? 0;
            final folder = (item['folder'] ?? '/').toString();

            songs.add(
              Song.fromLocalFile(
                filePath: path,
                title: title.isNotEmpty ? title : path.split('/').last,
                artist: artist.isNotEmpty ? artist : 'Unknown Artist',
                duration: duration,
              ),
            );
            folderMap[path] = folder;
          }
        }

        return UsbScanResult(songs: songs, folderByFilePath: folderMap);
      } catch (e) {
        if (kDebugMode) print('UsbStorageService: scanVolumeAudioFiles error: $e');
      }
    }

    // Fallback สำหรับ Windows หรือกรณี native ไม่คืนผลลัพธ์
    final localService = LocalMusicService();
    final songs = await localService.scanDirectory(volume.path);
    final folderMap = <String, String>{};
    final cleanRoot = volume.path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    for (final s in songs) {
      final fp = s.filePath;
      if (fp == null) continue;
      final normalized = fp.replaceAll('\\', '/');
      final lastSlash = normalized.lastIndexOf('/');
      final parent = lastSlash > 0 ? normalized.substring(0, lastSlash) : '/';
      if (parent == cleanRoot || parent.isEmpty) {
        folderMap[fp] = '/';
      } else if (parent.startsWith('$cleanRoot/')) {
        folderMap[fp] = parent.substring(cleanRoot.length + 1);
      } else {
        folderMap[fp] = parent.split('/').last;
      }
    }
    return UsbScanResult(songs: songs, folderByFilePath: folderMap);
  }

  /// ตรวจสอบว่าได้รับสิทธิ์เข้าถึงไฟล์ทั้งหมด (MANAGE_EXTERNAL_STORAGE) หรือยัง (Android 11+)
  static Future<bool> hasAllFilesPermission() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      final result = await _channel.invokeMethod<bool>('hasAllFilesPermission');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// เปิดหน้าตั้งค่าเพื่อขอสิทธิ์เข้าถึงไฟล์ทั้งหมด (สำหรับอ่าน USB Drive โดยตรงบน Android 11+)
  static Future<bool> requestAllFilesPermission() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      final result = await _channel.invokeMethod<bool>(
        'requestAllFilesPermission',
      );
      return result ?? false;
    } catch (_) {
      return false;
    }
  }
}
