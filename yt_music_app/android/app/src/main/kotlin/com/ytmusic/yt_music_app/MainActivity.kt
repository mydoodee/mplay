package com.ytmusic.yt_music_app

import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.os.storage.StorageManager
import android.provider.MediaStore
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import com.ryanheise.audioservice.AudioServiceActivity
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors

class MainActivity : AudioServiceActivity() {

    private val TAG = "MPlaySpeech"
    private val USB_TAG = "MPlayUSB"
    private val CHANNEL = "com.ytmusic.yt_music_app/speech"
    private val EVENT_CHANNEL = "com.ytmusic.yt_music_app/speech_events"
    private val STORAGE_CHANNEL = "com.ytmusic.yt_music_app/storage"
    private val STORAGE_EVENT_CHANNEL = "com.ytmusic.yt_music_app/storage_events"
    private val SPEECH_ACTIVITY_REQUEST_CODE = 19283

    private var pendingResult: MethodChannel.Result? = null
    private var speechRecognizer: SpeechRecognizer? = null
    @Volatile private var eventSink: EventChannel.EventSink? = null
    @Volatile private var storageEventSink: EventChannel.EventSink? = null
    private var isRecognizerListening = false
    private var retryCount = 0
    private var currentLocale = "th-TH"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()

    // ── USB / Media mount broadcast receivers ──
    private var mediaMountReceiver: BroadcastReceiver? = null
    private var usbAttachReceiver: BroadcastReceiver? = null

    // ── Watchdog timer ──
    // ตรวจจับกรณี SpeechRecognizer สร้างสำเร็จแต่ startListening() ไม่ตอบอะไรเลย
    private val watchdogHandler = Handler(Looper.getMainLooper())
    private var watchdogRunnable: Runnable? = null
    private var gotAnyCallback = false

    // ── Track ว่าใช้ recognizer แบบไหนอยู่ ──
    private var usingOnDeviceRecognizer = false
    // ── Track ว่า Activity-based ลองแล้วหรือยัง ──
    private var triedActivityApproach = false

    // ── Audio Focus management ──
    // บน head unit บางรุ่น SpeechRecognizer ไม่ได้ request audio focus เอง
    // ทำให้เพลงยังเล่นอยู่ขณะไมค์ฟัง → ต้อง request เองเพื่อให้เพลง pause
    private var audioManager: AudioManager? = null
    private var audioFocusRequest: AudioFocusRequest? = null
    private var hadAudioFocus = false

    // ─────────────────────────────────────────────────
    //  Audio Focus helpers
    // ─────────────────────────────────────────────────

    /**
     * Request AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE ก่อนเริ่ม speech recognition
     * เพื่อบังคับให้ music player (just_audio / audio_service) pause
     * บน head unit ที่ SpeechRecognizer ไม่ได้ request audio focus เอง
     */
    private fun requestAudioFocusForSpeech() {
        try {
            if (audioManager == null) {
                audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ASSISTANT)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()

                val focusReq = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
                    .setAudioAttributes(attrs)
                    .setAcceptsDelayedFocusGain(false)
                    .setWillPauseWhenDucked(true)
                    .build()

                audioFocusRequest = focusReq
                val result = audioManager?.requestAudioFocus(focusReq)
                hadAudioFocus = (result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
                Log.d(TAG, "requestAudioFocus: result=$result, granted=$hadAudioFocus")
            } else {
                @Suppress("DEPRECATION")
                val result = audioManager?.requestAudioFocus(
                    null,
                    AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE
                )
                hadAudioFocus = (result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
            }
        } catch (e: Exception) {
            Log.w(TAG, "requestAudioFocusForSpeech failed (non-fatal)", e)
        }
    }

    /**
     * คืน audio focus กลับไปให้ music player เล่นต่อ
     */
    private fun abandonAudioFocusForSpeech() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val req = audioFocusRequest
                if (req != null && hadAudioFocus) {
                    audioManager?.abandonAudioFocusRequest(req)
                    Log.d(TAG, "abandonAudioFocus: released")
                }
            } else if (hadAudioFocus) {
                @Suppress("DEPRECATION")
                audioManager?.abandonAudioFocus(null)
            }
        } catch (e: Exception) {
            Log.w(TAG, "abandonAudioFocusForSpeech failed (non-fatal)", e)
        } finally {
            hadAudioFocus = false
            audioFocusRequest = null
        }
    }

    // ─────────────────────────────────────────────────
    //  Safe helpers
    // ─────────────────────────────────────────────────

    private fun safeSendEvent(data: Map<String, Any>) {
        runOnUiThread {
            try {
                eventSink?.success(data)
            } catch (e: Exception) {
                Log.w(TAG, "safeSendEvent: failed to send event", e)
            }
        }
    }

    private fun safeSendStorageEvent(data: Map<String, Any>) {
        runOnUiThread {
            try {
                storageEventSink?.success(data)
            } catch (e: Exception) {
                Log.w(USB_TAG, "safeSendStorageEvent failed", e)
            }
        }
    }

    private fun safeSuccess(value: Any?) {
        cancelWatchdog()
        abandonAudioFocusForSpeech() // คืน audio focus ให้เพลงเล่นต่อ
        val res = pendingResult
        pendingResult = null
        try {
            res?.success(value)
        } catch (e: Exception) {
            Log.w(TAG, "safeSuccess: Reply already submitted", e)
        }
    }

    private fun safeError(code: String, message: String?, details: Any?) {
        cancelWatchdog()
        abandonAudioFocusForSpeech() // คืน audio focus ให้เพลงเล่นต่อ
        val res = pendingResult
        pendingResult = null
        try {
            res?.error(code, message, details)
        } catch (e: Exception) {
            Log.w(TAG, "safeError: Reply already submitted", e)
        }
    }

    private fun safeDestroyRecognizer() {
        val recognizer = speechRecognizer
        speechRecognizer = null
        isRecognizerListening = false
        if (recognizer != null) {
            try {
                recognizer.cancel()
            } catch (e: Exception) {
                Log.w(TAG, "safeDestroyRecognizer: cancel() failed", e)
            }
            try {
                recognizer.destroy()
            } catch (e: Exception) {
                Log.w(TAG, "safeDestroyRecognizer: destroy() failed", e)
            }
        }
    }

    // ─────────────────────────────────────────────────
    //  Watchdog — ตรวจจับ recognizer ที่ค้างไม่ตอบ
    // ─────────────────────────────────────────────────

    private fun startWatchdog(locale: String, timeoutMs: Long = 4000L) {
        cancelWatchdog()
        gotAnyCallback = false
        watchdogRunnable = Runnable {
            if (!gotAnyCallback && pendingResult != null) {
                Log.w(
                    TAG,
                    "Watchdog fired! No callback after ${timeoutMs}ms. " +
                        "onDevice=$usingOnDeviceRecognizer, triedActivity=$triedActivityApproach"
                )
                safeSendEvent(mapOf("event" to "error", "code" to "WATCHDOG_TIMEOUT"))

                safeDestroyRecognizer()

                // ── Fallback chain ──
                if (!usingOnDeviceRecognizer && !triedActivityApproach) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && isOnDeviceAvailableSafe()) {
                        Log.d(TAG, "Watchdog -> trying on-device recognizer...")
                        val retryResult = pendingResult ?: return@Runnable
                        pendingResult = null
                        startWithOnDeviceRecognizer(locale, retryResult)
                    } else {
                        Log.d(TAG, "Watchdog -> trying Activity-based recognizer...")
                        tryActivityBasedRecognition(locale)
                    }
                } else if (usingOnDeviceRecognizer && !triedActivityApproach) {
                    Log.d(TAG, "Watchdog -> trying Activity-based recognizer...")
                    tryActivityBasedRecognition(locale)
                } else {
                    Log.e(TAG, "Watchdog: all approaches failed")
                    safeError("NO_RECOGNIZER", "Speech recognizer did not respond", null)
                }
            }
        }
        watchdogHandler.postDelayed(watchdogRunnable!!, timeoutMs)
    }

    private fun cancelWatchdog() {
        watchdogRunnable?.let { watchdogHandler.removeCallbacks(it) }
        watchdogRunnable = null
    }

    private fun isOnDeviceAvailableSafe(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                SpeechRecognizer.isOnDeviceRecognitionAvailable(this)
            } catch (_: Exception) {
                false
            }
        } else {
            false
        }
    }

    // ─────────────────────────────────────────────────
    //  Activity-based recognition (Fallback)
    // ─────────────────────────────────────────────────

    private fun tryActivityBasedRecognition(locale: String) {
        triedActivityApproach = true
        safeDestroyRecognizer()

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, locale)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, locale)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            putExtra(
                RecognizerIntent.EXTRA_PROMPT,
                if (locale.startsWith("th")) "พูดชื่อเพลงหรือศิลปิน..." else "Speak song or artist..."
            )
        }

        try {
            requestAudioFocusForSpeech()
            Log.d(TAG, "Launching Activity-based speech recognition")
            safeSendEvent(mapOf("event" to "activityLaunched"))
            startActivityForResult(intent, SPEECH_ACTIVITY_REQUEST_CODE)
        } catch (e: ActivityNotFoundException) {
            Log.e(TAG, "No speech recognition Activity found", e)
            safeSendEvent(mapOf("event" to "error", "code" to "NO_SPEECH_ACTIVITY"))
            safeError("NO_RECOGNIZER", "ไม่พบระบบค้นหาด้วยเสียงบนอุปกรณ์", null)
        } catch (e: Exception) {
            Log.e(TAG, "Failed to launch speech Activity", e)
            safeError("NO_RECOGNIZER", "ไม่สามารถเปิดระบบค้นหาด้วยเสียงได้: ${e.message}", null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)

        if (requestCode == SPEECH_ACTIVITY_REQUEST_CODE) {
            if (resultCode == RESULT_OK && data != null) {
                val results = data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                val text = results?.firstOrNull() ?: ""
                Log.d(TAG, "Activity result: text='$text'")

                if (text.isNotEmpty()) {
                    safeSendEvent(mapOf("event" to "finalResult", "text" to text))
                    safeSuccess(text)
                } else {
                    safeSuccess(null)
                }
            } else {
                Log.d(TAG, "Activity result: cancelled (resultCode=$resultCode)")
                safeSuccess(null)
            }
        }
    }

    // ─────────────────────────────────────────────────
    //  Flutter Engine setup
    // ─────────────────────────────────────────────────

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // ── Speech EventChannel ──
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                }
            })

        // ── Speech MethodChannel ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startVoiceRecognition" -> {
                        val locale = call.argument<String>("locale") ?: "th-TH"
                        val preferActivity = call.argument<Boolean>("preferActivity") ?: false
                        retryCount = 0
                        triedActivityApproach = false
                        startYouTubeStyleRecognition(locale, preferActivity, result)
                    }
                    "stopVoiceRecognition" -> {
                        stopRecognition()
                        result.success(null)
                    }
                    "checkRecognizerAvailable" -> {
                        val available = SpeechRecognizer.isRecognitionAvailable(this)
                        val onDeviceAvailable = isOnDeviceAvailableSafe()
                        val activityAvailable = try {
                            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
                            intent.resolveActivity(packageManager) != null
                        } catch (_: Exception) {
                            false
                        }

                        Log.d(
                            TAG,
                            "checkAvailable: default=$available, onDevice=$onDeviceAvailable, activity=$activityAvailable"
                        )
                        result.success(available || onDeviceAvailable || activityAvailable)
                    }
                    else -> result.notImplemented()
                }
            }

        // ── USB / External Storage EventChannel ──
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    storageEventSink = events
                    registerStorageReceivers()
                }

                override fun onCancel(arguments: Any?) {
                    storageEventSink = null
                }
            })

        // ── USB / External Storage MethodChannel ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getStorageVolumes" -> {
                        ioExecutor.execute {
                            try {
                                val volumes = detectExternalStorageVolumes()
                                mainHandler.post { result.success(volumes) }
                            } catch (e: Exception) {
                                Log.e(USB_TAG, "getStorageVolumes error", e)
                                mainHandler.post { result.success(emptyList<Map<String, Any>>()) }
                            }
                        }
                    }
                    "scanVolumeAudioFiles" -> {
                        val path = call.argument<String>("path") ?: ""
                        val volumeName = call.argument<String>("volumeName")
                        ioExecutor.execute {
                            try {
                                val files = scanAudioFilesInVolume(path, volumeName)
                                mainHandler.post { result.success(files) }
                            } catch (e: Exception) {
                                Log.e(USB_TAG, "scanVolumeAudioFiles error", e)
                                mainHandler.post { result.success(emptyList<Map<String, Any>>()) }
                            }
                        }
                    }
                    "hasAllFilesPermission" -> {
                        val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            Environment.isExternalStorageManager()
                        } else {
                            true
                        }
                        result.success(granted)
                    }
                    "requestAllFilesPermission" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            try {
                                val intent = Intent(
                                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                    Uri.parse("package:$packageName")
                                )
                                startActivity(intent)
                                result.success(true)
                            } catch (_: Exception) {
                                try {
                                    startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                                    result.success(true)
                                } catch (e: Exception) {
                                    Log.e(USB_TAG, "Failed to open all files permission settings", e)
                                    result.success(false)
                                }
                            }
                        } else {
                            result.success(true)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    // ─────────────────────────────────────────────────
    //  Recognition — YouTube-style In-App Live First
    // ─────────────────────────────────────────────────

    /**
     * กลยุทธ์ลำดับการลอง (YouTube-style Live Captions First):
     *   1. In-process default SpeechRecognizer → แสดงคำพูด real-time + คลื่นเสียงตามระดับเสียง (RMS) ในหน้า YouTube UI ทันที
     *   2. On-device SpeechRecognizer (Android 12+) → fallback ถ้า default ไม่ตอบ
     *   3. Activity-based Google Speech Dialog → fallback สุดท้ายระดับ native
     *   4. หากไม่มีเลย → ส่ง NO_RECOGNIZER กลับไปให้ Flutter สลับไปใช้ CloudSpeechService (Groq Whisper) อัตโนมัติ
     */
    private fun startYouTubeStyleRecognition(
        locale: String,
        preferActivity: Boolean,
        result: MethodChannel.Result
    ) {
        if (pendingResult != null) {
            safeError("CANCELLED", "New request started", null)
        }
        pendingResult = result
        currentLocale = locale
        safeDestroyRecognizer()

        if (preferActivity) {
            tryActivityBasedRecognition(locale)
            return
        }

        val defaultAvailable = try {
            SpeechRecognizer.isRecognitionAvailable(this)
        } catch (_: Exception) {
            false
        }

        if (defaultAvailable) {
            Log.d(TAG, "Using in-process default SpeechRecognizer (YouTube-style live)")
            startWithDefaultRecognizer(locale, result)
            return
        }

        if (isOnDeviceAvailableSafe()) {
            Log.d(TAG, "Default unavailable -> using on-device SpeechRecognizer")
            startWithOnDeviceRecognizer(locale, result)
            return
        }

        val activityAvailable = try {
            Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).resolveActivity(packageManager) != null
        } catch (_: Exception) {
            false
        }

        if (activityAvailable) {
            Log.d(TAG, "In-process unavailable -> falling back to Activity-based recognition")
            tryActivityBasedRecognition(locale)
        } else {
            Log.w(TAG, "No native speech recognizer available")
            safeError("NO_RECOGNIZER", "No native speech recognizer installed", null)
        }
    }

    private fun startWithOnDeviceRecognizer(locale: String, result: MethodChannel.Result) {
        pendingResult = result
        currentLocale = locale
        usingOnDeviceRecognizer = true
        safeDestroyRecognizer()

        speechRecognizer = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                SpeechRecognizer.createOnDeviceSpeechRecognizer(this)
            } else {
                tryActivityBasedRecognition(locale)
                return
            }
        } catch (e: Exception) {
            Log.e(TAG, "createOnDeviceSpeechRecognizer failed", e)
            tryActivityBasedRecognition(locale)
            return
        }

        Log.d(TAG, "On-device SpeechRecognizer created OK")
        setupRecognitionListenerAndStart(locale)
    }

    private fun startWithDefaultRecognizer(locale: String, result: MethodChannel.Result) {
        pendingResult = result
        currentLocale = locale
        usingOnDeviceRecognizer = false
        safeDestroyRecognizer()

        speechRecognizer = try {
            SpeechRecognizer.createSpeechRecognizer(this)
        } catch (e: Exception) {
            Log.e(TAG, "createSpeechRecognizer (default) failed", e)
            if (isOnDeviceAvailableSafe()) {
                startWithOnDeviceRecognizer(locale, result)
            } else {
                tryActivityBasedRecognition(locale)
            }
            return
        }

        Log.d(TAG, "Default SpeechRecognizer created OK")
        setupRecognitionListenerAndStart(locale)
    }

    // ─────────────────────────────────────────────────
    //  Recognition listener + start listening
    // ─────────────────────────────────────────────────

    private fun setupRecognitionListenerAndStart(locale: String) {
        speechRecognizer?.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {
                gotAnyCallback = true
                cancelWatchdog()
                isRecognizerListening = true
                Log.d(TAG, "onReadyForSpeech (onDevice=$usingOnDeviceRecognizer)")
                safeSendEvent(mapOf("event" to "ready"))
            }

            override fun onBeginningOfSpeech() {
                gotAnyCallback = true
                Log.d(TAG, "onBeginningOfSpeech")
                safeSendEvent(mapOf("event" to "speechStart"))
            }

            override fun onRmsChanged(rmsdB: Float) {
                gotAnyCallback = true
                safeSendEvent(mapOf("event" to "rms", "value" to rmsdB.toDouble()))
            }

            override fun onBufferReceived(buffer: ByteArray?) {}

            override fun onEndOfSpeech() {
                gotAnyCallback = true
                isRecognizerListening = false
                Log.d(TAG, "onEndOfSpeech")
                safeSendEvent(mapOf("event" to "speechEnd"))
            }

            override fun onError(error: Int) {
                gotAnyCallback = true
                cancelWatchdog()
                isRecognizerListening = false
                val errorMsg = when (error) {
                    SpeechRecognizer.ERROR_AUDIO -> "AUDIO_ERROR"
                    SpeechRecognizer.ERROR_CLIENT -> "CLIENT_ERROR"
                    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "PERMISSION_ERROR"
                    SpeechRecognizer.ERROR_NETWORK -> "NETWORK_ERROR"
                    SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "NETWORK_TIMEOUT"
                    SpeechRecognizer.ERROR_NO_MATCH -> "NO_MATCH"
                    SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "RECOGNIZER_BUSY"
                    SpeechRecognizer.ERROR_SERVER -> "SERVER_ERROR"
                    SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "SPEECH_TIMEOUT"
                    12 -> "LANGUAGE_NOT_SUPPORTED"
                    13 -> "LANGUAGE_UNAVAILABLE"
                    else -> "UNKNOWN_ERROR"
                }

                Log.d(
                    TAG,
                    "onError: $errorMsg (code=$error), onDevice=$usingOnDeviceRecognizer, triedActivity=$triedActivityApproach"
                )

                safeDestroyRecognizer()

                val isUserSilenceOrNoMatch = error == SpeechRecognizer.ERROR_NO_MATCH ||
                    error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT
                val isPermissionError = error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS

                // ── Fallback logic on system error ──
                if (!isUserSilenceOrNoMatch && !isPermissionError && !triedActivityApproach) {
                    Log.d(TAG, "Error fallback ($errorMsg): trying next recognizer...")
                    mainHandler.postDelayed({
                        if (pendingResult != null) {
                            if (!usingOnDeviceRecognizer && isOnDeviceAvailableSafe()) {
                                val retryResult = pendingResult ?: return@postDelayed
                                pendingResult = null
                                startWithOnDeviceRecognizer(currentLocale, retryResult)
                            } else {
                                tryActivityBasedRecognition(currentLocale)
                            }
                        }
                    }, 250)
                    return
                }

                safeSendEvent(mapOf("event" to "error", "code" to errorMsg))

                runOnUiThread {
                    if (isUserSilenceOrNoMatch) {
                        safeSuccess(null)
                    } else {
                        safeError("SPEECH_ERROR", errorMsg, null)
                    }
                }
            }

            override fun onResults(results: Bundle?) {
                gotAnyCallback = true
                cancelWatchdog()
                isRecognizerListening = false
                val matches = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                val text = matches?.firstOrNull() ?: ""

                Log.d(TAG, "onResults: text='$text' (onDevice=$usingOnDeviceRecognizer)")
                safeSendEvent(mapOf("event" to "finalResult", "text" to text))

                runOnUiThread {
                    safeSuccess(text.ifEmpty { null })
                }
            }

            override fun onPartialResults(partialResults: Bundle?) {
                gotAnyCallback = true
                val matches = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                val text = matches?.firstOrNull() ?: ""
                if (text.isNotEmpty()) {
                    safeSendEvent(mapOf("event" to "partialResult", "text" to text))
                }
            }

            override fun onEvent(eventType: Int, params: Bundle?) {}
        })

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, locale)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, locale)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            // ความไวกำลังดีแบบ YouTube: หยุดพูด ~1.5-2 วินาทีแล้วค้นหาทันที
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 1800L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 1500L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, 800L)
        }

        try {
            requestAudioFocusForSpeech()
            speechRecognizer?.startListening(intent)
            Log.d(TAG, "startListening() called (onDevice=$usingOnDeviceRecognizer, locale=$locale)")
            startWatchdog(locale, 4000L)
        } catch (e: Exception) {
            Log.e(TAG, "startListening failed", e)
            safeDestroyRecognizer()

            if (!triedActivityApproach) {
                tryActivityBasedRecognition(locale)
            } else {
                safeError("NO_RECOGNIZER", "ไม่สามารถเริ่มฟังเสียงได้: ${e.message}", null)
            }
        }
    }

    private fun stopRecognition() {
        cancelWatchdog()
        safeDestroyRecognizer()
        safeSuccess(null)
    }

    // ─────────────────────────────────────────────────
    //  USB / External Storage Detection & Fast Scanner
    // ─────────────────────────────────────────────────

    private fun registerStorageReceivers() {
        if (mediaMountReceiver == null) {
            mediaMountReceiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    val action = intent?.action ?: return
                    val path = intent.data?.path ?: ""
                    Log.d(USB_TAG, "Media broadcast: action=$action, path=$path")
                    // รอระบบ mount เสร็จสมบูรณ์เล็กน้อยก่อนแจ้ง Flutter
                    mainHandler.postDelayed({
                        safeSendStorageEvent(
                            mapOf(
                                "event" to action,
                                "path" to path
                            )
                        )
                    }, 600)
                }
            }
            val mediaFilter = IntentFilter().apply {
                addAction(Intent.ACTION_MEDIA_MOUNTED)
                addAction(Intent.ACTION_MEDIA_UNMOUNTED)
                addAction(Intent.ACTION_MEDIA_REMOVED)
                addAction(Intent.ACTION_MEDIA_EJECT)
                addAction(Intent.ACTION_MEDIA_BAD_REMOVAL)
                addDataScheme("file")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(mediaMountReceiver, mediaFilter, Context.RECEIVER_EXPORTED)
            } else {
                @Suppress("DEPRECATION")
                registerReceiver(mediaMountReceiver, mediaFilter)
            }
        }

        if (usbAttachReceiver == null) {
            usbAttachReceiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    val action = intent?.action ?: return
                    Log.d(USB_TAG, "USB broadcast: action=$action")
                    // USB storage ใช้เวลาประมาณ 1.5-2 วิในการ mount หลังเสียบ
                    val delayMs = if (action == UsbManager.ACTION_USB_DEVICE_ATTACHED) 1800L else 500L
                    mainHandler.postDelayed({
                        safeSendStorageEvent(
                            mapOf(
                                "event" to action,
                                "path" to ""
                            )
                        )
                    }, delayMs)
                }
            }
            val usbFilter = IntentFilter().apply {
                addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
                addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(usbAttachReceiver, usbFilter, Context.RECEIVER_EXPORTED)
            } else {
                @Suppress("DEPRECATION")
                registerReceiver(usbAttachReceiver, usbFilter)
            }
        }
    }

    private fun unregisterStorageReceivers() {
        try {
            mediaMountReceiver?.let { unregisterReceiver(it) }
        } catch (_: Exception) {
        }
        mediaMountReceiver = null

        try {
            usbAttachReceiver?.let { unregisterReceiver(it) }
        } catch (_: Exception) {
        }
        usbAttachReceiver = null
    }

    private fun detectExternalStorageVolumes(): List<Map<String, Any>> {
        val resultList = mutableListOf<Map<String, Any>>()
        val seenCanonicalPaths = mutableSetOf<String>()

        fun addVolumeIfValid(
            rawPath: String,
            name: String,
            isRemovable: Boolean,
            isPrimary: Boolean,
            volumeName: String? = null,
            uuid: String? = null
        ) {
            if (rawPath.isBlank()) return
            val dir = File(rawPath)
            if (!dir.exists() || !dir.isDirectory) return

            val canonical = try {
                dir.canonicalPath
            } catch (_: Exception) {
                dir.absolutePath
            }
            if (!seenCanonicalPaths.add(canonical)) return

            val canRead = try {
                dir.canRead() && dir.listFiles() != null
            } catch (_: Exception) {
                false
            }

            var totalBytes = 0L
            var freeBytes = 0L
            try {
                val stat = StatFs(canonical)
                totalBytes = stat.totalBytes
                freeBytes = stat.availableBytes
            } catch (_: Exception) {
            }

            val lowerName = name.lowercase(Locale.ROOT)
            val lowerPath = canonical.lowercase(Locale.ROOT)
            val isUsb = !isPrimary && (
                lowerName.contains("usb") ||
                    lowerName.contains("otg") ||
                    lowerName.contains("flash") ||
                    lowerName.contains("mass") ||
                    lowerPath.contains("usb") ||
                    lowerPath.contains("udisk") ||
                    lowerPath.contains("otg") ||
                    isRemovable
                )

            val displayName = name.ifBlank {
                val base = dir.name
                if (base.isNotBlank()) "USB ($base)" else "USB Drive"
            }

            val map = mutableMapOf<String, Any>(
                "id" to (uuid ?: canonical),
                "name" to displayName,
                "path" to canonical,
                "state" to "mounted",
                "isRemovable" to isRemovable,
                "isPrimary" to isPrimary,
                "isUsb" to isUsb,
                "canRead" to canRead,
                "totalBytes" to totalBytes,
                "freeBytes" to freeBytes
            )
            if (!volumeName.isNullOrBlank()) {
                map["volumeName"] = volumeName
            }
            resultList.add(map)
        }

        // 1) Official Android StorageManager API (API 24+)
        try {
            val storageManager = getSystemService(Context.STORAGE_SERVICE) as? StorageManager
            val volumes = storageManager?.storageVolumes ?: emptyList()
            for (vol in volumes) {
                if (vol.isPrimary) continue
                if (vol.state != Environment.MEDIA_MOUNTED) continue

                var volPath: String? = null
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    volPath = vol.directory?.absolutePath
                }
                if (volPath.isNullOrBlank()) {
                    volPath = try {
                        vol.javaClass.getMethod("getPath").invoke(vol) as? String
                    } catch (_: Exception) {
                        null
                    }
                }
                if (volPath.isNullOrBlank() && !vol.uuid.isNullOrBlank()) {
                    volPath = "/storage/${vol.uuid}"
                }

                val mediaStoreVolName = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    vol.mediaStoreVolumeName
                } else {
                    vol.uuid?.lowercase(Locale.ROOT)
                }

                val desc = try {
                    vol.getDescription(this)
                } catch (_: Exception) {
                    "USB Drive"
                }

                if (!volPath.isNullOrBlank()) {
                    addVolumeIfValid(
                        rawPath = volPath,
                        name = desc,
                        isRemovable = vol.isRemovable,
                        isPrimary = vol.isPrimary,
                        volumeName = mediaStoreVolName,
                        uuid = vol.uuid
                    )
                }
            }
        } catch (e: Exception) {
            Log.w(USB_TAG, "StorageManager scan failed", e)
        }

        // 2) Fallback via getExternalFilesDirs(null)
        try {
            val extDirs = getExternalFilesDirs(null)
            for (i in 1 until extDirs.size) {
                val appDir = extDirs[i] ?: continue
                val full = appDir.absolutePath
                val androidIdx = full.indexOf("/Android/data/")
                if (androidIdx > 0) {
                    val rootPath = full.substring(0, androidIdx)
                    val base = File(rootPath).name
                    addVolumeIfValid(
                        rawPath = rootPath,
                        name = "USB / External ($base)",
                        isRemovable = true,
                        isPrimary = false,
                        volumeName = base.lowercase(Locale.ROOT),
                        uuid = base
                    )
                }
            }
        } catch (e: Exception) {
            Log.w(USB_TAG, "getExternalFilesDirs scan failed", e)
        }

        // 3) Fallback mount-point scan (Android car head units / OTG ROMs)
        val ignoredStorageNames = setOf(
            "emulated", "self", "knox-emulated", "enc_emulated",
            "asec", "obb", "runtime", "pass_through", "installer",
            "androidwritable", "user", "sdcard", "sdcard0"
        )

        val storageRoot = File("/storage")
        try {
            storageRoot.listFiles()?.forEach { child ->
                val nameLower = child.name.lowercase(Locale.ROOT)
                if (child.isDirectory && !ignoredStorageNames.contains(nameLower)) {
                    addVolumeIfValid(
                        rawPath = child.absolutePath,
                        name = "USB (${child.name})",
                        isRemovable = true,
                        isPrimary = false,
                        volumeName = nameLower,
                        uuid = child.name
                    )
                }
            }
        } catch (_: Exception) {
        }

        val headUnitRoots = listOf(
            "/mnt/usb_storage",
            "/mnt/usbhost",
            "/mnt/usbhost0",
            "/mnt/usbhost1",
            "/mnt/usbhost2",
            "/mnt/udisk",
            "/mnt/udisk0",
            "/mnt/udisk1",
            "/mnt/udisk2",
            "/mnt/external_sd",
            "/mnt/usb",
            "/mnt/media_rw"
        )
        for (root in headUnitRoots) {
            val rootFile = File(root)
            if (!rootFile.exists() || !rootFile.isDirectory) continue
            val children = try {
                rootFile.listFiles()
            } catch (_: Exception) {
                null
            }
            // /mnt/media_rw หรือ /mnt/usb_storage มักมีโฟลเดอร์ย่อยเป็นแต่ละไดรฟ์
            if (root == "/mnt/media_rw" || root == "/mnt/usb_storage") {
                children?.forEach { sub ->
                    if (sub.isDirectory && !sub.name.startsWith(".")) {
                        addVolumeIfValid(
                            rawPath = sub.absolutePath,
                            name = "USB (${sub.name})",
                            isRemovable = true,
                            isPrimary = false,
                            volumeName = sub.name.lowercase(Locale.ROOT),
                            uuid = sub.name
                        )
                    }
                }
            } else {
                // ถ้ารากมีไฟล์หรือโฟลเดอร์อยู่ข้างใน แสดงว่า mount อยู่จริง
                val statOk = try {
                    StatFs(rootFile.absolutePath).totalBytes > 0
                } catch (_: Exception) {
                    false
                }
                if (statOk && children != null && children.isNotEmpty()) {
                    addVolumeIfValid(
                        rawPath = rootFile.absolutePath,
                        name = "USB (${rootFile.name})",
                        isRemovable = true,
                        isPrimary = false,
                        uuid = rootFile.name
                    )
                }
            }
        }

        Log.d(USB_TAG, "Detected ${resultList.size} external/USB volumes: $resultList")
        return resultList
    }

    private fun scanAudioFilesInVolume(
        rootPath: String,
        volumeName: String?
    ): List<Map<String, Any>> {
        val supportedExts = setOf("mp3", "m4a", "flac", "wav", "ogg", "aac", "opus", "wma")
        val skipDirs = setOf(
            "android", "lost.dir", "system volume information",
            "\$recycle.bin", ".trash", ".trashes", ".spotlight-v100", "__macosx"
        )

        val resultsByPath = LinkedHashMap<String, Map<String, Any>>()

        // 1) Fast MediaStore lookup (works even under Scoped Storage with READ_MEDIA_AUDIO!)
        val mediaStoreMeta = mutableMapOf<String, Map<String, Any>>()
        try {
            val audioUri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !volumeName.isNullOrBlank()) {
                try {
                    MediaStore.Audio.Media.getContentUri(volumeName.lowercase(Locale.ROOT))
                } catch (_: Exception) {
                    MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
                }
            } else {
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
            }

            val projection = arrayOf(
                MediaStore.Audio.Media.DATA,
                MediaStore.Audio.Media.TITLE,
                MediaStore.Audio.Media.ARTIST,
                MediaStore.Audio.Media.DURATION,
                MediaStore.Audio.Media.DISPLAY_NAME
            )
            val selection = if (rootPath.isNotBlank()) "${MediaStore.Audio.Media.DATA} LIKE ?" else null
            val selectionArgs = if (rootPath.isNotBlank()) arrayOf("$rootPath%") else null

            contentResolver.query(audioUri, projection, selection, selectionArgs, null)?.use { cursor ->
                val dataIdx = cursor.getColumnIndex(MediaStore.Audio.Media.DATA)
                val titleIdx = cursor.getColumnIndex(MediaStore.Audio.Media.TITLE)
                val artistIdx = cursor.getColumnIndex(MediaStore.Audio.Media.ARTIST)
                val durIdx = cursor.getColumnIndex(MediaStore.Audio.Media.DURATION)
                val dispIdx = cursor.getColumnIndex(MediaStore.Audio.Media.DISPLAY_NAME)

                while (cursor.moveToNext()) {
                    val filePath = if (dataIdx >= 0) cursor.getString(dataIdx) else null
                    if (filePath.isNullOrBlank()) continue
                    val file = File(filePath)
                    val ext = file.extension.lowercase(Locale.ROOT)
                    if (!supportedExts.contains(ext)) continue
                    if (file.name.startsWith("._") || file.name.startsWith(".")) continue

                    val fallbackTitle = file.nameWithoutExtension
                    val rawTitle = if (titleIdx >= 0) cursor.getString(titleIdx) else null
                    val rawArtist = if (artistIdx >= 0) cursor.getString(artistIdx) else null
                    val durMs = if (durIdx >= 0) cursor.getLong(durIdx) else 0L
                    val dispName = if (dispIdx >= 0) cursor.getString(dispIdx) else file.name

                    val cleanArtist = if (rawArtist.isNullOrBlank() || rawArtist == "<unknown>") {
                        "Unknown Artist"
                    } else {
                        rawArtist
                    }
                    val folder = getRelativeFolder(rootPath, file)

                    val entry = mapOf<String, Any>(
                        "path" to filePath,
                        "title" to (if (!rawTitle.isNullOrBlank()) rawTitle else fallbackTitle),
                        "artist" to cleanArtist,
                        "duration" to (durMs / 1000L).toInt(),
                        "folder" to folder,
                        "fileName" to (dispName ?: file.name)
                    )
                    mediaStoreMeta[filePath] = entry
                    resultsByPath[filePath] = entry
                }
            }
        } catch (e: Exception) {
            Log.w(USB_TAG, "MediaStore query warning for $rootPath: ${e.message}")
        }

        // 2) Direct filesystem walk (catches freshly plugged USB files before MediaStore indexes them)
        if (rootPath.isNotBlank()) {
            val rootDir = File(rootPath)
            if (rootDir.exists() && rootDir.isDirectory) {
                val queue = ArrayDeque<File>()
                queue.add(rootDir)
                var count = 0
                val maxFiles = 2000

                while (queue.isNotEmpty() && count < maxFiles) {
                    val current = queue.removeFirst()
                    val children = try {
                        current.listFiles()
                    } catch (_: Exception) {
                        null
                    } ?: continue

                    for (child in children) {
                        val name = child.name
                        if (name.startsWith(".")) continue
                        if (child.isDirectory) {
                            if (!skipDirs.contains(name.lowercase(Locale.ROOT))) {
                                queue.addLast(child)
                            }
                        } else if (child.isFile) {
                            val ext = child.extension.lowercase(Locale.ROOT)
                            if (!supportedExts.contains(ext)) continue
                            val filePath = child.absolutePath
                            count++

                            if (resultsByPath.containsKey(filePath)) continue

                            var title = child.nameWithoutExtension
                            var artist = "Unknown Artist"
                            var durationSec = 0

                            // Fast native metadata read (only for files not already in MediaStore)
                            val retriever = MediaMetadataRetriever()
                            try {
                                retriever.setDataSource(filePath)
                                val metaTitle = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE)
                                val metaArtist = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST)
                                val metaDur = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                                if (!metaTitle.isNullOrBlank()) title = metaTitle.trim()
                                if (!metaArtist.isNullOrBlank()) artist = metaArtist.trim()
                                if (!metaDur.isNullOrBlank()) {
                                    durationSec = ((metaDur.toLongOrNull() ?: 0L) / 1000L).toInt()
                                }
                            } catch (_: Exception) {
                            } finally {
                                try {
                                    retriever.release()
                                } catch (_: Exception) {
                                }
                            }

                            resultsByPath[filePath] = mapOf(
                                "path" to filePath,
                                "title" to title,
                                "artist" to artist,
                                "duration" to durationSec,
                                "folder" to getRelativeFolder(rootPath, child),
                                "fileName" to name
                            )
                        }
                    }
                }
            }
        }

        val sorted = resultsByPath.values.sortedBy {
            (it["title"] as? String ?: "").lowercase(Locale.ROOT)
        }
        Log.d(USB_TAG, "Scanned ${sorted.size} audio files in $rootPath")
        return sorted
    }

    private fun getRelativeFolder(rootPath: String, file: File): String {
        val parentPath = file.parent ?: return "/"
        val cleanRoot = rootPath.trimEnd('/')
        if (parentPath == cleanRoot) return "/"
        return if (parentPath.startsWith("$cleanRoot/")) {
            parentPath.removePrefix("$cleanRoot/")
        } else {
            file.parentFile?.name ?: "/"
        }
    }

    override fun onDestroy() {
        cancelWatchdog()
        safeDestroyRecognizer()
        abandonAudioFocusForSpeech()
        unregisterStorageReceivers()
        ioExecutor.shutdownNow()
        super.onDestroy()
    }
}
