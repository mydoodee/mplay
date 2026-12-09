import 'dart:async';
import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';
import 'package:flutter/foundation.dart';
import '../models/song.dart';
import '../config/api_config.dart';
import 'api_service.dart';
import 'playback_state_service.dart';

class MyAudioHandler extends BaseAudioHandler {
  final equalizer = AndroidEqualizer();
  final loudnessEnhancer = AndroidLoudnessEnhancer();

  // สร้าง Player พร้อมตั้งค่าให้โหลด Buffer เพลงเก็บไว้ล่วงหน้าเยอะๆ (5-10 นาที) เพื่อไม่ให้เพลงหยุดกลางคัน
  late final AudioPlayer _player;

  // ใช้ ConcatenatingAudioSource เพื่อระบบ Gapless Playback
  final _playlist = ConcatenatingAudioSource(children: []);
  Timer? _positionTimer;
  Timer? _loadingWatchdog;
  Timer? _changingSongTimeout; // auto-reset _isChangingSong
  Timer? _persistenceTimer;
  bool _isChangingSong = false;
  bool _isHandlingError = false; // ป้องกัน handlePlaybackError ซ้อนกัน
  int _recoveryGeneration = 0; // ยกเลิก recovery ที่ค้างอยู่เมื่อผู้ใช้/watchdog ข้ามเพลงไปแล้ว
  static const int _maxQueueSize = 200; // จำกัดขนาด queue

  // 🔴 Circuit breaker: นับความล้มเหลวต่อเนื่องของแต่ละเพลง
  final Map<String, int> _songFailureCount = {};
  static const int _maxSongFailures = 2; // ถ้าล้มเหลวเกินนี้ → skip

  MyAudioHandler() {
    _player = AudioPlayer(
      audioPipeline: AudioPipeline(
        androidAudioEffects: [equalizer, loudnessEnhancer],
      ),
      audioLoadConfiguration: AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          minBufferDuration: const Duration(seconds: 30),
          maxBufferDuration: const Duration(minutes: 2),
          bufferForPlaybackDuration: const Duration(seconds: 1),
          bufferForPlaybackAfterRebufferDuration: const Duration(seconds: 2),
          targetBufferBytes:
              1024 * 1024 * 10, // 10MB — ประหยัด RAM
        ),
        darwinLoadControl: DarwinLoadControl(
          preferredForwardBufferDuration: const Duration(minutes: 2),
          automaticallyWaitsToMinimizeStalling: false,
        ),
      ),
    );
    _init();
  }

  Future<void> _init() async {
    await _player.setAudioSource(_playlist);
    _player.playbackEventStream.listen(
      _broadcastState,
      onError: (Object e, StackTrace st) {
        // 🔧 ป้องกัน Unhandled Exception จาก playback errors
        if (kDebugMode) print('🎵 PlaybackEvent error (broadcast): $e');
      },
    );

    // อัพเดทปุ่มเล่น/หยุดเมื่อสถานะการเล่นเปลี่ยน
    _player.playingStream.listen((playing) {
      _broadcastState(_player.playbackEvent);
      _saveCurrentState();
    });

    // Sync shuffle mode changes -> update UI button state
    _player.shuffleModeEnabledStream.listen((enabled) {
      playbackState.add(
        playbackState.value.copyWith(
          shuffleMode: enabled
              ? AudioServiceShuffleMode.all
              : AudioServiceShuffleMode.none,
        ),
      );
    });

    // Sync loop/repeat mode changes -> update UI button state
    _player.loopModeStream.listen((mode) {
      AudioServiceRepeatMode repeatMode;
      switch (mode) {
        case LoopMode.one:
          repeatMode = AudioServiceRepeatMode.one;
          break;
        case LoopMode.all:
          repeatMode = AudioServiceRepeatMode.all;
          break;
        default:
          repeatMode = AudioServiceRepeatMode.none;
      }
      playbackState.add(playbackState.value.copyWith(repeatMode: repeatMode));
    });

    // เลื่อนเวลาเพลงโชว์ที่จอ UI (ลดโหลด UI เหลือ 2 frame/วิ เพื่อประหยัด CPU)
    _positionTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_player.playing && _player.processingState == ProcessingState.ready) {
        playbackState.add(
          playbackState.value.copyWith(
            updatePosition: _player.position,
            bufferedPosition: _player.bufferedPosition,
          ),
        );
      }
    });

    _persistenceTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _saveCurrentState();
    });

    // ตรวจจับการเปลี่ยนเพลงผ่าน sequenceStateStream เพื่อให้ได้ tag (MediaItem) ที่ถูกต้องเสมอ
    // แก้ปัญหา UI (ตัว select) เด้งไปมาเมื่อ index ของ playlist และ queue ไม่ตรงกันชั่วคราว
    _player.sequenceStateStream.listen((sequenceState) {
      if (sequenceState?.currentSource != null) {
        final tag = sequenceState!.currentSource!.tag;
        if (tag is MediaItem) {
          mediaItem.add(tag);
          _saveCurrentState();

          // สั่ง pre-cache โดยใช้ index จาก queue (ค้นหาจาก id ปัจจุบัน)
          final currentIndexInQueue = queue.value.indexWhere(
            (item) => item.id == tag.id,
          );
          if (currentIndexInQueue != -1) {
            _preCacheNextTracksInServer(currentIndexInQueue);
          }
        }
      }
    });

    // 🚀 เพิ่มระบบจัดการ Error ของ Player
    _player.playbackEventStream.listen(
      (event) {
        // ตรวจจับ stuck loading: ถ้าอยู่ใน loading นานเกิน 20 วินาทีให้ recover
        if (event.processingState == ProcessingState.loading) {
          _startLoadingWatchdog();
        } else {
          _cancelLoadingWatchdog();
        }
      },
      onError: (Object e, StackTrace st) {
        if (kDebugMode) print('🎵 Player Stream Error: $e');
        _handlePlaybackError();
      },
    );

    // ตรวจจับ state ของ player
    _player.playerStateStream.listen((state) {
      // 🔧 เมื่อ playlist เล่นจบทั้งหมด (completed) — ไม่ต้อง recover ใดๆ
      if (state.processingState == ProcessingState.completed) {
        if (kDebugMode) print('⏹️ Playlist completed — all songs done');
        return;
      }

      // 🔧 idle ที่ไม่คาดคิด (ไม่ใช่ระหว่างเปลี่ยนเพลง)
      if (state.processingState == ProcessingState.idle && !_isChangingSong) {
        Future.delayed(const Duration(milliseconds: 800), () {
          if (_player.processingState != ProcessingState.idle ||
              _isChangingSong) {
            return;
          }
          // 🔧 ถ้า _isHandlingError = true → ปล่อยให้ error handler จัดการ ไม่ต้อง advance ซ้ำ
          if (_isHandlingError) return;
          if (_player.playing) return;

          // ลอง advance ไปเพลงถัดไปก่อน
          final currentIdx = _player.currentIndex ?? 0;
          final nextIdx = currentIdx + 1;
          if (nextIdx < queue.value.length) {
            if (kDebugMode) {
              print('🔄 Idle detected — advancing to next song ($nextIdx)');
            }
            _safeSkipToIndex(nextIdx);
          } else {
            // ไม่มีเพลงถัดไป — ลอง recover เพลงปัจจุบัน
            if (kDebugMode) print('🔄 Idle detected — recovering current song');
            _recoverIdlePlayer();
          }
        });
      }
    });
  }

  void _handlePlaybackError() {
    _cancelLoadingWatchdog();
    final currentItem = mediaItem.value;
    if (currentItem == null) return;

    // 🔴 Circuit breaker: ป้องกัน handlePlaybackError ทำงานซ้อนกัน
    if (_isHandlingError) {
      if (kDebugMode) {
        print('⚠️ Already handling error — skipping duplicate call');
      }
      return;
    }
    _isHandlingError = true;

    // นับความล้มเหลวของเพลงนี้
    final failCount = (_songFailureCount[currentItem.id] ?? 0) + 1;
    _songFailureCount[currentItem.id] = failCount;

    if (kDebugMode) {
      print('🔴 Song failure count: $failCount for ${currentItem.id}');
    }

    // ถ้าล้มเหลวเกิน limit → skip ไปเพลงถัดไปทันที ไม่ลอง recover
    if (failCount >= _maxSongFailures) {
      if (kDebugMode) print('🚫 Circuit breaker: skipping stuck song → next');
      _recoveryGeneration++;
      _isHandlingError = false;
      _endChangingSong();
      _songFailureCount.remove(currentItem.id); // reset สำหรับเพลงนี้
      _autoSkipToNext();
      return;
    }

    final myGeneration = ++_recoveryGeneration;
    // 🔒 ล็อก guard ทันทีเพื่อป้องกัน idle handler ทำงานซ้อนระหว่างรอ 1 วินาที
    _startChangingSongGuard();

    Future.delayed(const Duration(seconds: 1), () async {
      if (myGeneration != _recoveryGeneration) return;
      try {
        if (kDebugMode) {
          print('🔄 Attempting stream recovery for: ${currentItem.id}');
        }
        final result = await ApiService().getAudioUrl(currentItem.id);
        if (myGeneration != _recoveryGeneration) return;
        if (result != null) {
          final resolvedUrl = result['url'] as String;
          final isLive = result['isLive'] == true ||
              currentItem.extras?['isLive'] == true;
          final newSource = AudioSource.uri(
            Uri.parse(resolvedUrl),
            tag: currentItem,
            headers: {
              'User-Agent': 'Mozilla/5.0',
              if (isLive) 'Accept-Encoding': 'identity',
            },
          );

          final index = _player.currentIndex ?? 0;
          if (index >= queue.value.length ||
              queue.value[index].id != currentItem.id) {
            return;
          }
          if (index < _playlist.length) {
            await _playlist.removeAt(index);
            await _playlist.insert(index, newSource);
          }

          // 🔧 หลัง source error ต้อง stop + setAudioSource ใหม่เสมอ
          if (kDebugMode) print('🔧 Recovery: stop + reinitialize player');
          try {
            await _player.stop();
          } catch (_) {}
          if (myGeneration != _recoveryGeneration) return;
          await _player
              .setAudioSource(
                _playlist,
                initialIndex: index,
                initialPosition: Duration.zero,
              )
              .timeout(
                const Duration(seconds: 25),
                onTimeout: () {
                  throw TimeoutException('setAudioSource stuck > 25s');
                },
              );
          if (myGeneration != _recoveryGeneration) return;
          _player.play();
          if (kDebugMode) print('✅ Recovery success: playing index=$index');
        } else {
          if (kDebugMode) {
            print('❌ Direct recovery failed: No URL → auto-skip next');
          }
          _autoSkipToNext();
        }
      } catch (e) {
        if (myGeneration != _recoveryGeneration) return;
        if (kDebugMode) print('❌ Direct recovery failed: $e → auto-skip next');
        _autoSkipToNext();
      } finally {
        if (myGeneration == _recoveryGeneration) {
          _endChangingSong();
          _isHandlingError = false;
        }
      }
    });
  }

  /// Skip ไปเพลงถัดไปอัตโนมัติ (ใช้เมื่อ recovery ล้มเหลว)
  void _autoSkipToNext() {
    final nextIdx = (_player.currentIndex ?? 0) + 1;
    if (nextIdx < queue.value.length) {
      if (kDebugMode) print('⏭️ Auto-skipping to next song at index $nextIdx');
      _safeSkipToIndex(nextIdx);
    } else if (kDebugMode) {
      print('⚠️ No more songs to auto-skip to');
    }
  }

  /// ดึง player กลับมาเล่นเมื่อหลุดไปอยู่ใน idle state
  Future<void> _recoverIdlePlayer() async {
    try {
      final currentIndex = _player.currentIndex;
      if (currentIndex != null && currentIndex < _playlist.length) {
        if (kDebugMode) {
          print('🔄 Recovering idle player at index $currentIndex');
        }
        await _player.seek(Duration.zero, index: currentIndex);
        await _player.play();
      }
    } catch (e) {
      if (kDebugMode) print('❌ Idle recovery failed: $e');
    }
  }

  void _startLoadingWatchdog() {
    _loadingWatchdog?.cancel();
    // ตั้ง 28s (นานกว่า server WORKER_TIMEOUT 25s) ป้องกัน watchdog ยิงซ้อนกับ URL resolve
    _loadingWatchdog = Timer(const Duration(seconds: 28), () {
      if (_player.processingState == ProcessingState.loading ||
          _player.processingState == ProcessingState.buffering) {
        if (kDebugMode) print('⚠️ Loading watchdog triggered — player stuck');
        // 🔧 ถ้า recovery เองค้าง → force skip ไปเพลงถัดไปเลย
        if (_isHandlingError) {
          if (kDebugMode) {
            print('⚠️ Watchdog: recovery stuck → force auto-skip next');
          }
          _recoveryGeneration++;
          _isHandlingError = false;
          _endChangingSong();
          _autoSkipToNext();
          return;
        }
        _forceResetIfStuck();
      }
    });
  }

  void _cancelLoadingWatchdog() {
    _loadingWatchdog?.cancel();
    _loadingWatchdog = null;
  }

  /// ปลดล็อก _isChangingSong อัตโนมัติ ป้องกัน deadlock
  void _startChangingSongGuard({bool isLive = false}) {
    _changingSongTimeout?.cancel();
    _isChangingSong = true;
    // Live stream ใช้ 60s เพราะ HLS buffer นานกว่าเพลงปกติ
    // เพลงปกติใช้ 28s เพื่อให้ครอบคลุม timeout ของ network (25s)
    final duration = isLive
        ? const Duration(seconds: 60)
        : const Duration(seconds: 28);
    _changingSongTimeout = Timer(duration, () {
      if (_isChangingSong) {
        if (kDebugMode) {
          print('⚠️ _isChangingSong timeout — force reset (isLive=$isLive)');
        }
        _isChangingSong = false;
      }
    });
  }

  void _endChangingSong() {
    _changingSongTimeout?.cancel();
    _isChangingSong = false;
  }

  /// Reset player ทั้งระบบเมื่อค้างรุนแรง
  Future<void> _forceResetIfStuck() async {
    if (kDebugMode) print('🔧 Force resetting stuck player...');
    _endChangingSong();
    _cancelLoadingWatchdog();
    try {
      await _player.stop();
    } catch (_) {}

    // ลอง re-play เพลงปัจจุบัน
    final currentItem = mediaItem.value;
    if (currentItem != null) {
      final currentIdx = _player.currentIndex ?? 0;
      if (currentIdx < _playlist.length) {
        try {
          await _player.seek(Duration.zero, index: currentIdx);
          _player.play();
          if (kDebugMode) print('✅ Force reset succeeded');
        } catch (e) {
          if (kDebugMode) print('❌ Force reset failed: $e');
          // ถ้ายังไม่ได้ → ลอง recovery ด้วย direct URL
          _handlePlaybackError();
        }
      }
    }
  }

  /// ลบ source เก่าที่เล่นผ่านไปแล้ว ประหยัด memory
  Future<void> _trimOldSources() async {
    final currentIdx = _player.currentIndex ?? 0;
    // ลบ source ที่อยู่ห่างจากตำแหน่งปัจจุบันมากกว่า 50 ตัว
    if (currentIdx > 50 && _playlist.length > _maxQueueSize) {
      final removeCount = currentIdx - 30; // เก็บไว้ 30 เพลงก่อนหน้า
      if (removeCount > 0) {
        try {
          await _playlist.removeRange(0, removeCount);
          // อัปเดต queue ให้ตรงกัน
          final currentQueue = List<MediaItem>.from(queue.value);
          currentQueue.removeRange(0, removeCount);
          queue.add(currentQueue);
          if (kDebugMode) print('🧹 Trimmed $removeCount old sources');
        } catch (e) {
          if (kDebugMode) print('❌ Trim failed: $e');
        }
      }
    }
  }

  /// ตรวจสอบและเพิ่ม AudioSource ให้ _playlist ครบถึง targetIndex
  /// แก้ปัญหา: skip ไปเพลงที่ _playlist ยังไม่มี source → player หยุดทำงาน
  Future<void> _ensurePlaylistHasIndex(int targetIndex) async {
    while (_playlist.length <= targetIndex) {
      final idx = _playlist.length;
      if (idx >= queue.value.length) break;

      final item = queue.value[idx];
      final isLocal = item.extras?['isLocal'] == true;
      final filePath = item.extras?['filePath'] as String?;

      final AudioSource source;
      if (isLocal && filePath != null) {
        source = AudioSource.file(filePath, tag: item);
      } else {
        source = AudioSource.uri(
          Uri.parse(ApiConfig.streamUrl(item.id)),
          tag: item,
          headers: {'User-Agent': 'Mozilla/5.0'},
        );
      }
      if (kDebugMode) {
        print('➕ Adding missing source at idx=$idx: ${item.title}');
      }
      await _playlist.add(source);
    }
  }

  /// Skip ไปยัง index ที่ต้องการอย่างปลอดภัย
  /// — ตรวจให้ _playlist มี source พร้อมก่อนเสมอ
  /// — อัปเดต UI ทันที
  Future<void> _safeSkipToIndex(int index) async {
    if (index < 0 || index >= queue.value.length || _isChangingSong) return;

    _startChangingSongGuard();
    mediaItem.add(queue.value[index]);

    try {
      await _ensurePlaylistHasIndex(index);
      await _player.seek(Duration.zero, index: index);
      _player.play();
    } catch (e) {
      if (kDebugMode) print('❌ safeSkipToIndex($index) error: $e');
      _handlePlaybackError();
    } finally {
      _endChangingSong();
    }
  }

  Future<void> _preCacheNextTracksInServer(int currentIndex) async {
    // หยุด pre-cache ถ้า player กำลังมีปัญหา ป้องกัน flood server
    if (_isHandlingError || _isChangingSong) return;
    if (_player.processingState == ProcessingState.loading ||
        _player.processingState == ProcessingState.buffering) {
      return;
    }

    final nextIds = <String>[];
    for (int offset = 1; offset <= 2; offset++) {
      int nextIndex = currentIndex + offset;
      if (nextIndex < queue.value.length) {
        final songId = queue.value[nextIndex].id;
        if (!songId.startsWith('local_') &&
            (_songFailureCount[songId] ?? 0) < _maxSongFailures) {
          nextIds.add(songId);
        }
      }
    }
    if (nextIds.isNotEmpty) {
      ApiService().prewarm(nextIds);
    }
  }

  // =============================================
  // ระบบเล่นเพลง & โหลดคิว
  // =============================================

  /// รีเซ็ต failure count เมื่อเล่นเพลงสำเร็จ
  void _onPlaybackStartedSuccessfully(String songId) {
    _songFailureCount.remove(songId);
    _isHandlingError = false;
  }

  Future<void> playSong(Song song) async {
    final item = _songToMediaItem(song);
    int existingIndex = queue.value.indexWhere((i) => i.id == song.id);

    // 🚀 อัพเดท UI ทันทีไม่ต้องรอโหลด
    mediaItem.add(item);

    if (!song.isLocal && song.duration == 0) {
      if (kDebugMode) {
        print('ℹ️ Song has no duration (may be live): ${song.title}');
      }
    }

    if (existingIndex != -1) {
      // มีอยู่ในคิวแล้ว seek + play ทันที
      _startChangingSongGuard();
      try {
        await _player.seek(Duration.zero, index: existingIndex);
        _player.play();
        _onPlaybackStartedSuccessfully(song.id);
      } catch (e) {
        if (kDebugMode) print('❌ Seek to existing error: $e');
      } finally {
        _endChangingSong();
      }
    } else {
      // เพิ่มเข้าคิวใหม่
      final currentQueue = List<MediaItem>.from(queue.value);
      currentQueue.add(item);
      queue.add(currentQueue);
      final targetIndex = currentQueue.length - 1;

      final AudioSource source;
      if (song.isLocal && song.filePath != null) {
        source = AudioSource.file(song.filePath!, tag: item);
      } else {
        String streamUri = ApiConfig.streamUrl(song.id);

        // 🔴 Live stream — ดึง HLS URL โดยตรง (ไม่ผ่าน proxy)
        if (song.isLive || song.duration == 0) {
          if (kDebugMode) print('📡 Live song — fetching HLS URL directly...');
          try {
            final result = await ApiService()
                .getAudioUrl(song.id)
                .timeout(const Duration(seconds: 25));
            if (result != null) {
              streamUri = result['url'] as String;
              if (kDebugMode) {
                print('✅ Got live/HLS URL: isLive=${result['isLive']}');
              }
            }
          } catch (e) {
            if (kDebugMode) print('⚠️ Live URL fetch failed, using proxy: $e');
          }
        }
        source = AudioSource.uri(
          Uri.parse(streamUri),
          tag: item,
          headers: {
            'User-Agent': 'Mozilla/5.0',
            // ป้องกัน ExoPlayer GZIP double-decompress บน HLS manifest
            if (song.isLive || song.duration == 0)
              'Accept-Encoding': 'identity',
          },
        );
      }

      _recoveryGeneration++;
      _isHandlingError = false;
      _startChangingSongGuard(isLive: song.isLive);
      try {
        await Future(() async {
          await _playlist.add(source);
          if (song.isLive) {
            // Live: ไม่ seek ไป Duration.zero เพราะ live ไม่มีจุดเริ่ม
            await _player.seek(null, index: targetIndex);
          } else {
            await _player.seek(Duration.zero, index: targetIndex);
          }
          _player.play();
          _onPlaybackStartedSuccessfully(song.id);
        }).timeout(
          // Live: ใช้ 60s เพราะ HLS ต้องโหลด manifest + buffer segment
          song.isLive
              ? const Duration(seconds: 60)
              : const Duration(seconds: 25),
          onTimeout: () {
            final state = _player.processingState;
            // ถ้าเล่นอยู่เรียบร้อย (ready/buffering) — ไม่ต้อง reset
            if (state == ProcessingState.ready ||
                state == ProcessingState.buffering) {
              if (kDebugMode) {
                print(
                  'ℹ️ Live timeout — player is $state, releasing guard only',
                );
              }
              _endChangingSong(); // แค่ release guard ไม่ต้อง reset
            } else {
              if (kDebugMode) {
                print(
                  '⏱ playSong timeout — source may be live/broken (state=$state)',
                );
              }
              _forceResetIfStuck();
            }
          },
        );
        unawaited(_trimOldSources());
      } catch (e) {
        if (kDebugMode) print('❌ Playback error in playSong: $e');
        _handlePlaybackError();
      } finally {
        _endChangingSong();
      }
    }
  }

  Future<void> setQueue(List<Song> songs, {int initialIndex = 0}) async {
    if (songs.isEmpty) return;

    _recoveryGeneration++;
    _isHandlingError = false;
    _startChangingSongGuard();
    songs = List<Song>.from(songs);

    final items = songs.map(_songToMediaItem).toList();
    queue.add(items);

    if (initialIndex >= 0 && initialIndex < items.length) {
      mediaItem.add(items[initialIndex]);
    }

    final Song firstSong = songs[initialIndex];

    // 🎯 สร้าง AudioSource ทุกเพลงทันที (lightweight — ไม่ได้โหลด audio ทันที)
    // just_audio จะโหลด audio จริงเมื่อถึงเพลงนั้น
    final allSources = songs.asMap().entries.map((entry) {
      final i = entry.key;
      final s = entry.value;
      return s.isLocal && s.filePath != null
          ? AudioSource.file(s.filePath!, tag: items[i])
          : AudioSource.uri(
              Uri.parse(ApiConfig.streamUrl(s.id)),
              tag: items[i],
              headers: {
                'User-Agent': 'Mozilla/5.0',
                if (s.isLive || s.duration == 0) 'Accept-Encoding': 'identity',
              },
            );
    }).toList();

    try {
      await _player.stop();
      await _playlist.clear();
      // โหลดทั้งหมดพร้อมกันครั้งเดียว — ป้องกัน race condition
      await _playlist.addAll(allSources);
      await _player.seek(Duration.zero, index: initialIndex);
      await _player.play();
      _onPlaybackStartedSuccessfully(firstSong.id);
      if (kDebugMode) {
        print('✅ setQueue: loaded ${allSources.length} sources, '
            'playing at index=$initialIndex');
      }
    } catch (e) {
      if (kDebugMode) print('❌ Error in setQueue: $e');
      _handlePlaybackError();
    } finally {
      _endChangingSong();
    }

    // 🚀 v82: Prewarm 3 เพลงถัดไปบน server (background, non-blocking)
    if (songs.length > 1) {
      Future.microtask(() {
        final nextIds = <String>[];
        for (int i = initialIndex + 1;
            i < songs.length && i < initialIndex + 4;
            i++) {
          if (!songs[i].isLocal) nextIds.add(songs[i].id);
        }
        if (nextIds.isNotEmpty) {
          ApiService().prewarm(nextIds);
        }
      });
    }
  }

  // =============================================
  // การเปลี่ยนเพลง
  // =============================================

  @override
  Future<void> skipToNext() async {
    // 🔓 User-initiated: force-clear any stuck guard — user intent > auto ops
    _recoveryGeneration++;
    _isHandlingError = false;
    if (_isChangingSong) {
      if (kDebugMode) {
        print('⚠️ skipToNext: force-clearing stuck _isChangingSong');
      }
      _endChangingSong();
      _cancelLoadingWatchdog();
    }
    final nextIndex = (_player.currentIndex ?? 0) + 1;
    if (kDebugMode) {
      print(
        '⏭️ skipToNext: currentIdx=${_player.currentIndex}, '
        'nextIdx=$nextIndex, queueLen=${queue.value.length}, '
        'playlistLen=${_playlist.length}',
      );
    }
    if (nextIndex < queue.value.length) {
      await _safeSkipToIndex(nextIndex);
    } else if (kDebugMode) {
      print('⚠️ skipToNext: no next song available');
    }
  }

  @override
  Future<void> skipToPrevious() async {
    // 🔓 User-initiated: force-clear any stuck guard
    _recoveryGeneration++;
    _isHandlingError = false;
    if (_isChangingSong) {
      if (kDebugMode) {
        print('⚠️ skipToPrevious: force-clearing stuck _isChangingSong');
      }
      _endChangingSong();
      _cancelLoadingWatchdog();
    }
    if (_player.position > const Duration(seconds: 3)) {
      await _player.seek(Duration.zero);
    } else {
      final prevIndex = (_player.currentIndex ?? 0) - 1;
      if (prevIndex >= 0) {
        await _safeSkipToIndex(prevIndex);
      }
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    // 🔓 User-initiated: force-clear any stuck guard
    _recoveryGeneration++;
    _isHandlingError = false;
    if (_isChangingSong) {
      if (kDebugMode) {
        print('⚠️ skipToQueueItem: force-clearing stuck _isChangingSong');
      }
      _endChangingSong();
      _cancelLoadingWatchdog();
    }
    if (index >= 0 && index < queue.value.length) {
      await _safeSkipToIndex(index);
    }
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    switch (repeatMode) {
      case AudioServiceRepeatMode.none:
        await _player.setLoopMode(LoopMode.off);
        break;
      case AudioServiceRepeatMode.one:
        await _player.setLoopMode(LoopMode.one);
        break;
      case AudioServiceRepeatMode.all:
      case AudioServiceRepeatMode.group:
        await _player.setLoopMode(LoopMode.all);
        break;
    }
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    if (shuffleMode == AudioServiceShuffleMode.none) {
      await _player.setShuffleModeEnabled(false);
    } else {
      await _player.setShuffleModeEnabled(true);
    }
  }

  @override
  Future<void> play() async {
    try {
      await _player.play();
    } catch (e) {
      if (kDebugMode) print('❌ Manual play error: $e');
    }
  }

  @override
  Future<void> pause() async {
    try {
      await _player.pause();
    } catch (e) {
      if (kDebugMode) print('❌ Manual pause error: $e');
    }
  }

  @override
  Future<void> seek(Duration position) async {
    try {
      await _player.seek(position);
    } catch (e) {
      if (kDebugMode) print('❌ Manual seek error: $e');
    }
  }

  @override
  Future<void> stop() async {
    _cancelLoadingWatchdog();
    _endChangingSong();
    await _player.stop();
    _positionTimer?.cancel();
    _persistenceTimer?.cancel();
  }

  MediaItem _songToMediaItem(Song song) {
    Uri? artUri;
    if (song.isLocal) {
      artUri = null;
    } else {
      artUri = Uri.parse(song.thumbnailUrl);
    }

    return MediaItem(
      id: song.id,
      album: song.isLocal ? 'Local Music' : 'YouTube Music',
      title: song.title,
      artist: song.artist,
      artUri: artUri,
      // Live stream: ตั้ง duration = null เพราะ HLS ไม่รู้ความยาวล่วงหน้า
      duration: song.isLive ? null : Duration(seconds: song.duration),
      extras: {
        'isLocal': song.isLocal,
        'isLive': song.isLive,
        'filePath': song.filePath,
      },
    );
  }

  void _broadcastState(PlaybackEvent event) {
    final playing = _player.playing;
    playbackState.add(
      playbackState.value.copyWith(
        controls: [
          MediaControl.skipToPrevious,
          if (playing) MediaControl.pause else MediaControl.play,
          MediaControl.stop,
          MediaControl.skipToNext,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
          MediaAction.setRepeatMode,
          MediaAction.setShuffleMode,
        },
        androidCompactActionIndices: const [0, 1, 3],
        processingState: const {
          ProcessingState.idle: AudioProcessingState.idle,
          ProcessingState.loading: AudioProcessingState.loading,
          ProcessingState.buffering: AudioProcessingState.buffering,
          ProcessingState.ready: AudioProcessingState.ready,
          ProcessingState.completed: AudioProcessingState.completed,
        }[_player.processingState]!,
        playing: playing,
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: event.currentIndex ?? (_player.currentIndex ?? 0),
      ),
    );
  }

  Song _mediaItemToSong(MediaItem item) {
    return Song(
      id: item.id,
      title: item.title,
      artist: item.artist ?? '',
      thumbnail: item.artUri?.toString() ?? '',
      duration: item.duration?.inSeconds ?? 0,
      isLocal: item.extras?['isLocal'] == true,
      isLive: item.extras?['isLive'] == true,
      filePath: item.extras?['filePath'] as String?,
    );
  }

  void _saveCurrentState() {
    final currentItem = mediaItem.value;
    if (currentItem == null || currentItem.id.isEmpty) return;
    
    final currentQueue = queue.value.map(_mediaItemToSong).toList();
    if (currentQueue.isEmpty) return;

    final song = _mediaItemToSong(currentItem);
    final position = _player.position.inSeconds;
    final queueIndex = _player.currentIndex ?? 0;

    PlaybackStateService.savePlaybackState(
      song: song,
      position: position,
      queue: currentQueue,
      queueIndex: queueIndex,
    );
  }

  Future<void> restoreQueue(List<Song> songs, {int initialIndex = 0, Duration position = Duration.zero}) async {
    if (songs.isEmpty) return;

    _startChangingSongGuard();
    songs = List<Song>.from(songs);

    final items = songs.map(_songToMediaItem).toList();
    queue.add(items);

    if (initialIndex >= 0 && initialIndex < items.length) {
      mediaItem.add(items[initialIndex]);
    }

    final allSources = songs.asMap().entries.map((entry) {
      final i = entry.key;
      final s = entry.value;
      return s.isLocal && s.filePath != null
          ? AudioSource.file(s.filePath!, tag: items[i])
          : AudioSource.uri(
              Uri.parse(ApiConfig.streamUrl(s.id)),
              tag: items[i],
              headers: {
                'User-Agent': 'Mozilla/5.0',
                if (s.isLive || s.duration == 0) 'Accept-Encoding': 'identity',
              },
            );
    }).toList();

    try {
      await _player.stop();
      await _playlist.clear();
      await _playlist.addAll(allSources);
      await _player.seek(position, index: initialIndex);
      if (kDebugMode) {
        print('✅ restoreQueue: loaded ${allSources.length} sources, position=${position.inSeconds}s, index=$initialIndex (paused)');
      }
    } catch (e) {
      if (kDebugMode) print('❌ Error in restoreQueue: $e');
    } finally {
      _endChangingSong();
    }
  }
}
