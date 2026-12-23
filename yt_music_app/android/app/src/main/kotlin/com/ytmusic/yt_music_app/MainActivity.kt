package com.ytmusic.yt_music_app

import android.Manifest
import android.annotation.SuppressLint
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.hardware.usb.UsbManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaMetadataRetriever
import android.media.MediaRecorder
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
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
import android.speech.RecognitionService
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Base64
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import com.ryanheise.audioservice.AudioServiceActivity
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

class MainActivity : AudioServiceActivity() {

    private val TAG = "MPlaySpeech"
    private val USB_TAG = "MPlayUSB"
    private val CHANNEL = "com.ytmusic.yt_music_app/speech"
    private val EVENT_CHANNEL = "com.ytmusic.yt_music_app/speech_events"
    private val STORAGE_CHANNEL = "com.ytmusic.yt_music_app/storage"
    private val STORAGE_EVENT_CHANNEL = "com.ytmusic.yt_music_app/storage_events"
    private val SPEECH_ACTIVITY_REQUEST_CODE = 19283
    private val SPEECH_PREFS = "mplay_speech_prefs"
    private val KEY_WORKING_ENGINE = "working_speech_engine"
    private val KEY_WORKING_AUDIO_SOURCE = "working_audio_source_v2"
    private val KEY_PREFER_AI_VOICE = "prefer_ai_voice_v1"

    private var pendingResult: MethodChannel.Result? = null
    private var speechRecognizer: SpeechRecognizer? = null
    @Volatile private var eventSink: EventChannel.EventSink? = null
    @Volatile private var storageEventSink: EventChannel.EventSink? = null
    private var isRecognizerListening = false
    private var currentLocale = "th-TH"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()

    // ── USB / Media mount broadcast receivers ──
    private var mediaMountReceiver: BroadcastReceiver? = null
    private var usbAttachReceiver: BroadcastReceiver? = null

    // ── Multi-engine candidate queue (YouTube-grade Car Head Unit compatibility) ──
    private sealed class SpeechCandidate(val key: String, val label: String) {
        object Default : SpeechCandidate("default", "System Default")
        class Explicit(val component: ComponentName) :
            SpeechCandidate("svc:${component.flattenToShortString()}", component.packageName)
        object OnDevice : SpeechCandidate("on_device", "On-Device")
        class Activity(val targetPackage: String?) :
            SpeechCandidate(
                if (targetPackage != null) "act:$targetPackage" else "act:default",
                if (targetPackage != null) "Activity ($targetPackage)" else "Voice Activity"
            )
    }

    private val candidateQueue = ArrayDeque<SpeechCandidate>()
    private var activeCandidate: SpeechCandidate? = null
    private var activityLaunchTimeMs: Long = 0L

    // ── Per-attempt telemetry (detects silent/dead vendor stubs on car head units) ──
    private var gotAnyCallback = false
    private var gotSpeechStart = false
    private var rmsCount = 0
    private var minRms = Float.MAX_VALUE
    private var maxRms = -Float.MAX_VALUE
    private var lastPartialText = ""

    // ── Watchdog timer ──
    // ตรวจจับกรณี SpeechRecognizer สร้างสำเร็จแต่ startListening() ไม่ตอบอะไรเลย
    private val watchdogHandler = Handler(Looper.getMainLooper())
    private var watchdogRunnable: Runnable? = null

    // ── Native AudioRecord PCM WAV Capture (Layer 2 fallback for pure-AOSP car head units) ──
    private val pcmRecordingActive = AtomicBoolean(false)
    private val pcmStopRequested = AtomicBoolean(false)
    private val pcmCancelRequested = AtomicBoolean(false)
    private var pcmThread: Thread? = null

    // ─────────────────────────────────────────────────
    //  Safe helpers & Preferences
    // ─────────────────────────────────────────────────

    private fun getSavedEngineKey(): String? {
        return try {
            getSharedPreferences(SPEECH_PREFS, Context.MODE_PRIVATE)
                .getString(KEY_WORKING_ENGINE, null)
        } catch (_: Exception) {
            null
        }
    }

    private fun saveWorkingEngineKey(key: String) {
        try {
            getSharedPreferences(SPEECH_PREFS, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_WORKING_ENGINE, key)
                .apply()
            Log.d(TAG, "Saved working speech engine: $key")
        } catch (_: Exception) {
        }
    }

    private fun clearWorkingEngineKey() {
        try {
            getSharedPreferences(SPEECH_PREFS, Context.MODE_PRIVATE)
                .edit()
                .remove(KEY_WORKING_ENGINE)
                .remove(KEY_WORKING_AUDIO_SOURCE)
                .remove(KEY_PREFER_AI_VOICE)
                .apply()
        } catch (_: Exception) {
        }
    }

    private fun getPreferAiVoice(): Boolean {
        return try {
            getSharedPreferences(SPEECH_PREFS, Context.MODE_PRIVATE)
                .getBoolean(KEY_PREFER_AI_VOICE, false)
        } catch (_: Exception) {
            false
        }
    }

    private fun setPreferAiVoice(prefer: Boolean) {
        try {
            getSharedPreferences(SPEECH_PREFS, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_PREFER_AI_VOICE, prefer)
                .apply()
            Log.d(TAG, "Saved preferAiVoice=$prefer")
        } catch (_: Exception) {
        }
    }

    private fun getSavedAudioSource(): Int? {
        return try {
            val prefs = getSharedPreferences(SPEECH_PREFS, Context.MODE_PRIVATE)
            if (prefs.contains(KEY_WORKING_AUDIO_SOURCE)) {
                prefs.getInt(KEY_WORKING_AUDIO_SOURCE, -1).takeIf { it >= 0 }
            } else {
                null
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun saveWorkingAudioSource(source: Int) {
        try {
            getSharedPreferences(SPEECH_PREFS, Context.MODE_PRIVATE)
                .edit()
                .putInt(KEY_WORKING_AUDIO_SOURCE, source)
                .apply()
        } catch (_: Exception) {
        }
    }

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
        candidateQueue.clear()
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
        candidateQueue.clear()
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

    private fun resetAttemptTelemetry() {
        gotAnyCallback = false
        gotSpeechStart = false
        rmsCount = 0
        minRms = Float.MAX_VALUE
        maxRms = -Float.MAX_VALUE
        lastPartialText = ""
    }

    // ─────────────────────────────────────────────────
    //  Multi-Engine Discovery (Solves Car Head Unit Default-Stub Issue)
    // ─────────────────────────────────────────────────

    private fun getSystemDefaultRecognitionService(): String {
        return try {
            Settings.Secure.getString(contentResolver, "voice_recognition_service") ?: ""
        } catch (_: Exception) {
            ""
        }
    }

    private fun queryInstalledRecognitionServices(): List<ComponentName> {
        return try {
            val intent = Intent(RecognitionService.SERVICE_INTERFACE)
            val resolved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.queryIntentServices(
                    intent,
                    PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_ALL.toLong())
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.queryIntentServices(intent, PackageManager.MATCH_ALL)
            }
            resolved.mapNotNull { ri ->
                val si = ri.serviceInfo ?: return@mapNotNull null
                if (!si.enabled) return@mapNotNull null
                ComponentName(si.packageName, si.name)
            }.distinctBy { it.flattenToShortString() }
        } catch (e: Exception) {
            Log.w(TAG, "queryInstalledRecognitionServices failed", e)
            emptyList()
        }
    }

    private fun querySpeechActivityPackages(): List<String> {
        return try {
            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
            val resolved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.queryIntentActivities(
                    intent,
                    PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_ALL.toLong())
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.queryIntentActivities(intent, PackageManager.MATCH_ALL)
            }
            resolved.mapNotNull { it.activityInfo?.packageName }.distinct()
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun servicePriority(pkg: String): Int {
        return when (pkg) {
            "com.google.android.googlequicksearchbox" -> 0
            "com.google.android.tts" -> 1
            "com.google.android.as" -> 5
            else -> 3
        }
    }

    private fun isGooglePackage(pkg: String): Boolean {
        return pkg.startsWith("com.google.android.")
    }

    /**
     * สร้างลำดับ candidate ของ Speech Recognizer ที่ดีที่สุดสำหรับอุปกรณ์นี้:
     * - บนมือถือ Android: Default (Google) จะถูกใช้ทันที 0ms เหมือนเดิม 100%
     * - บนจอรถยนต์ Android (FYT/TS10/TS18/UIS7862/MTK):
     *   หากค่า default ไม่ได้ตั้ง หรือถูกตั้งเป็น stub จีน (txznet/aispeech/iflytek)
     *   จะข้ามไป bind ตรงเข้า Google App / Speech Services by Google (2-arg createSpeechRecognizer)
     *   โดยไม่ต้องให้ผู้ใช้ไปตั้งค่าอะไรใน Settings เลย (เหมือน YouTube!)
     * - หากเคยสำเร็จด้วย engine ไหน จะจำไว้ใน SharedPreferences เพื่อเปิดใช้ทันทีในครั้งถัดไป
     */
    private fun buildSpeechCandidates(preferActivity: Boolean): List<SpeechCandidate> {
        val list = mutableListOf<SpeechCandidate>()
        val defaultAvailable = try {
            SpeechRecognizer.isRecognitionAvailable(this)
        } catch (_: Exception) {
            false
        }
        val defaultSvc = getSystemDefaultRecognitionService()
        val installedServices = queryInstalledRecognitionServices()
            .sortedBy { servicePriority(it.packageName) }
        val activityPackages = querySpeechActivityPackages()

        val googleServices = installedServices.filter {
            it.packageName == "com.google.android.googlequicksearchbox" ||
                it.packageName == "com.google.android.tts"
        }
        val otherServices = installedServices.filter {
            it.packageName != "com.google.android.googlequicksearchbox" &&
                it.packageName != "com.google.android.tts"
        }

        if (preferActivity) {
            if (activityPackages.contains("com.google.android.googlequicksearchbox")) {
                list.add(SpeechCandidate.Activity("com.google.android.googlequicksearchbox"))
            }
            if (activityPackages.isNotEmpty()) {
                list.add(SpeechCandidate.Activity(null))
            }
            return list.distinctBy { it.key }
        }

        val defaultIsGoogle = defaultSvc.isNotEmpty() && isGooglePackage(defaultSvc)

        if (defaultAvailable && (defaultIsGoogle || googleServices.isEmpty())) {
            // มือถือ Android ปกติ (หรือไม่มี Google service แยก): ลอง System Default ก่อนทันที
            list.add(SpeechCandidate.Default)
            for (comp in googleServices) {
                if (!defaultSvc.contains(comp.className)) {
                    list.add(SpeechCandidate.Explicit(comp))
                }
            }
        } else {
            // จอรถยนต์ที่ default ว่าง หรือเป็น stub ของผู้ผลิต แต่มี Google App / Google TTS ติดตั้งอยู่:
            // ลอง bind ตรงไป Google RecognitionService ก่อนทันที!
            for (comp in googleServices) {
                list.add(SpeechCandidate.Explicit(comp))
            }
            if (defaultAvailable) {
                list.add(SpeechCandidate.Default)
            }
        }

        // ลอง RecognitionService อื่นๆ ที่มีในเครื่อง
        for (comp in otherServices) {
            if (defaultSvc.isEmpty() || !defaultSvc.contains(comp.className)) {
                list.add(SpeechCandidate.Explicit(comp))
            }
        }

        // On-device recognizer (Android 12+)
        if (isOnDeviceAvailableSafe()) {
            list.add(SpeechCandidate.OnDevice)
        }

        // Activity-based recognition (เลือก Google App ก่อนถ้ามี)
        if (activityPackages.contains("com.google.android.googlequicksearchbox")) {
            list.add(SpeechCandidate.Activity("com.google.android.googlequicksearchbox"))
        } else if (activityPackages.contains("com.google.android.tts")) {
            list.add(SpeechCandidate.Activity("com.google.android.tts"))
        } else if (activityPackages.isNotEmpty()) {
            list.add(SpeechCandidate.Activity(null))
        }

        val unique = list.distinctBy { it.key }.toMutableList()

        // ถ้าเคยจำ engine ที่ใช้งานได้ดีบนเครื่องนี้ไว้ → ย้ายขึ้นมาลองเป็นตัวแรก (0ms!)
        val savedKey = getSavedEngineKey()
        if (savedKey != null) {
            val idx = unique.indexOfFirst { it.key == savedKey }
            if (idx > 0) {
                val cached = unique.removeAt(idx)
                unique.add(0, cached)
            }
        }

        Log.d(
            TAG,
            "Built speech candidates (defaultSvc='$defaultSvc', saved='$savedKey'): " +
                unique.joinToString(" -> ") { it.key }
        )
        return unique
    }

    // ─────────────────────────────────────────────────
    //  Watchdog — ตรวจจับ recognizer ที่ค้างไม่ตอบ
    // ─────────────────────────────────────────────────

    private fun startWatchdog(timeoutMs: Long = 3500L) {
        cancelWatchdog()
        watchdogRunnable = Runnable {
            if (!gotAnyCallback && pendingResult != null) {
                Log.w(
                    TAG,
                    "Watchdog fired after ${timeoutMs}ms on candidate=${activeCandidate?.key}"
                )
                safeSendEvent(mapOf("event" to "error", "code" to "WATCHDOG_TIMEOUT"))
                safeDestroyRecognizer()
                advanceToNextCandidate("WATCHDOG_TIMEOUT")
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

    private fun launchActivityCandidate(candidate: SpeechCandidate.Activity, locale: String) {
        safeDestroyRecognizer()
        cancelWatchdog()

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, locale)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, locale)
            putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, packageName)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            putExtra(
                RecognizerIntent.EXTRA_PROMPT,
                if (locale.startsWith("th")) "พูดชื่อเพลงหรือศิลปิน..." else "Speak song or artist..."
            )
            if (candidate.targetPackage != null) {
                setPackage(candidate.targetPackage)
            }
        }

        try {
            activityLaunchTimeMs = System.currentTimeMillis()
            Log.d(TAG, "Launching Activity speech recognition (${candidate.key})")
            safeSendEvent(mapOf("event" to "engine", "name" to candidate.label))
            safeSendEvent(mapOf("event" to "activityLaunched"))
            startActivityForResult(intent, SPEECH_ACTIVITY_REQUEST_CODE)
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "Activity candidate not found: ${candidate.key}", e)
            advanceToNextCandidate("NO_SPEECH_ACTIVITY")
        } catch (e: Exception) {
            Log.w(TAG, "Failed to launch speech Activity: ${candidate.key}", e)
            advanceToNextCandidate("ACTIVITY_LAUNCH_ERROR")
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)

        if (requestCode == SPEECH_ACTIVITY_REQUEST_CODE) {
            val elapsedMs = System.currentTimeMillis() - activityLaunchTimeMs
            if (resultCode == RESULT_OK && data != null) {
                val results = data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                val text = results?.firstOrNull()?.trim() ?: ""
                Log.d(TAG, "Activity result: text='$text' (${elapsedMs}ms)")

                if (text.isNotEmpty()) {
                    activeCandidate?.let { saveWorkingEngineKey(it.key) }
                    safeSendEvent(mapOf("event" to "finalResult", "text" to text))
                    safeSuccess(text)
                } else {
                    safeSuccess(null)
                }
            } else {
                Log.d(TAG, "Activity result: cancelled (resultCode=$resultCode, elapsed=${elapsedMs}ms)")
                // บนจอรถยนต์ที่ Activity พัง/ไม่ได้ตั้งค่า Activity จะปิดตัวเองทันทีภายใน < 900ms
                // ให้สลับไปตัวถัดไปหรือ Cloud AI แทนการค้างอยู่เฉยๆ
                if (elapsedMs < 900L) {
                    if (candidateQueue.isNotEmpty()) {
                        advanceToNextCandidate("ACTIVITY_INSTANT_CANCEL")
                    } else {
                        safeError("NO_RECOGNIZER", "Speech activity failed immediately", null)
                    }
                } else {
                    safeSuccess(null)
                }
            }
        }
    }

    // ─────────────────────────────────────────────────
    //  Native AudioRecord PCM WAV Recorder (Layer 2)
    //  ใช้ตรงกับ Audio HAL แบบเดียวกับ YouTube พร้อม auto-probe AudioSource + Adaptive VAD
    // ─────────────────────────────────────────────────

    private fun audioSourceName(source: Int): String = when (source) {
        MediaRecorder.AudioSource.VOICE_RECOGNITION -> "VOICE_RECOGNITION"
        MediaRecorder.AudioSource.MIC -> "MIC"
        MediaRecorder.AudioSource.DEFAULT -> "DEFAULT"
        MediaRecorder.AudioSource.VOICE_COMMUNICATION -> "VOICE_COMMUNICATION"
        else -> "SOURCE_$source"
    }

    private fun startPcmRecording(): Boolean {
        cancelWatchdog()
        safeDestroyRecognizer()
        stopPcmRecordingInternal(cancel = true)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED
        ) {
            safeSendEvent(mapOf("event" to "pcmError", "code" to "PERMISSION_ERROR"))
            return false
        }

        pcmRecordingActive.set(true)
        pcmStopRequested.set(false)
        pcmCancelRequested.set(false)

        val worker = Thread({
            runPcmCaptureLoop()
        }, "MPlayPcmRecorder")
        pcmThread = worker
        worker.start()
        return true
    }

    private fun stopPcmRecordingInternal(cancel: Boolean) {
        if (cancel) {
            pcmCancelRequested.set(true)
        } else {
            pcmStopRequested.set(true)
        }
        val t = pcmThread
        if (cancel && t != null && t.isAlive && Thread.currentThread() != t) {
            try {
                t.join(400)
            } catch (_: InterruptedException) {
            }
        }
        if (cancel) {
            pcmRecordingActive.set(false)
            pcmThread = null
        }
    }

    @SuppressLint("MissingPermission")
    private fun runPcmCaptureLoop() {
        val sampleRate = 16000
        val channelConfig = AudioFormat.CHANNEL_IN_MONO
        val audioFormat = AudioFormat.ENCODING_PCM_16BIT
        val minBufBytes = AudioRecord.getMinBufferSize(sampleRate, channelConfig, audioFormat)
        if (minBufBytes <= 0) {
            pcmRecordingActive.set(false)
            safeSendEvent(mapOf("event" to "pcmError", "code" to "AUDIO_INIT_FAILED"))
            return
        }

        val bufferSize = max(minBufBytes * 2, sampleRate * 2 / 4) // >= 250ms buffer
        // สำคัญสำหรับจอรถยนต์: ลอง MIC และ VOICE_COMMUNICATION ก่อน VOICE_RECOGNITION
        // เพราะ VOICE_RECOGNITION ปิด hardware AGC ทำให้ไมค์หน้าจอรถยนต์เบามาก (-42dB)
        val probeOrder = mutableListOf(
            MediaRecorder.AudioSource.MIC,
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.DEFAULT,
            MediaRecorder.AudioSource.VOICE_RECOGNITION
        )
        val savedSource = getSavedAudioSource()
        if (savedSource != null) {
            probeOrder.remove(savedSource)
            probeOrder.add(0, savedSource)
        }

        var activeRecord: AudioRecord? = null
        var agc: AutomaticGainControl? = null
        var ns: NoiseSuppressor? = null
        var chosenSource = -1
        val pcmStream = ByteArrayOutputStream(sampleRate * 2 * 5)
        val chunkShorts = ShortArray(960) // 60ms @ 16kHz
        val chunkBytes = ByteArray(chunkShorts.size * 2)

        // 1) Auto-probe AudioSource (ตรวจสอบ AC signal หลังหัก DC offset เพื่อไม่หลง channel เงียบที่มีแค่ DC bias)
        for (source in probeOrder) {
            if (pcmCancelRequested.get()) break
            var candidateRec: AudioRecord? = null
            try {
                candidateRec = AudioRecord(source, sampleRate, channelConfig, audioFormat, bufferSize)
                if (candidateRec.state != AudioRecord.STATE_INITIALIZED) {
                    candidateRec.release()
                    continue
                }
                candidateRec.startRecording()
                if (candidateRec.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                    candidateRec.release()
                    continue
                }

                // ตรวจสอบ 240ms แรก (4 chunks × 60ms) — เร็วขึ้นและหัก DC offset ออกก่อนเช็ก
                val probePcm = ByteArrayOutputStream(12000)
                var maxAcAbs = 0
                var readOk = true
                for (i in 0 until 4) {
                    if (pcmCancelRequested.get()) {
                        readOk = false
                        break
                    }
                    val n = candidateRec.read(chunkShorts, 0, chunkShorts.size)
                    if (n <= 0) {
                        readOk = false
                        break
                    }
                    var sum = 0L
                    for (j in 0 until n) sum += chunkShorts[j].toLong()
                    val mean = (sum / n).toInt()
                    for (j in 0 until n) {
                        val ac = abs(chunkShorts[j].toInt() - mean)
                        if (ac > maxAcAbs) maxAcAbs = ac
                        chunkBytes[j * 2] = (chunkShorts[j].toInt() and 0xFF).toByte()
                        chunkBytes[j * 2 + 1] = ((chunkShorts[j].toInt() shr 8) and 0xFF).toByte()
                    }
                    probePcm.write(chunkBytes, 0, n * 2)
                }

                if (readOk && (maxAcAbs > 12 || source == probeOrder.last())) {
                    activeRecord = candidateRec
                    chosenSource = source
                    pcmStream.write(probePcm.toByteArray())
                    if (maxAcAbs > 12) {
                        saveWorkingAudioSource(source)
                    }
                    // เปิด Hardware AGC + NoiseSuppressor (ถ้าฮาร์ดแวร์รองรับ) ช่วยเร่งเสียงไมค์ในรถเหมือน YouTube
                    try {
                        val sessionId = candidateRec.audioSessionId
                        if (AutomaticGainControl.isAvailable()) {
                            agc = AutomaticGainControl.create(sessionId)?.apply { enabled = true }
                        }
                        if (NoiseSuppressor.isAvailable()) {
                            ns = NoiseSuppressor.create(sessionId)?.apply { enabled = true }
                        }
                    } catch (_: Exception) {
                    }
                    Log.d(
                        TAG,
                        "PCM AudioRecord ready using ${audioSourceName(source)} (probeMaxAc=$maxAcAbs, agc=${agc?.enabled}, ns=${ns?.enabled})"
                    )
                    break
                } else {
                    Log.w(TAG, "PCM AudioSource ${audioSourceName(source)} returned silent/DC-only audio (maxAc=$maxAcAbs), trying next...")
                    try {
                        candidateRec.stop()
                    } catch (_: Exception) {
                    }
                    candidateRec.release()
                }
            } catch (e: SecurityException) {
                Log.e(TAG, "PCM RECORD_AUDIO permission denied", e)
                try {
                    candidateRec?.release()
                } catch (_: Exception) {
                }
                pcmRecordingActive.set(false)
                safeSendEvent(mapOf("event" to "pcmError", "code" to "PERMISSION_ERROR"))
                return
            } catch (e: Exception) {
                Log.w(TAG, "PCM AudioSource ${audioSourceName(source)} failed: ${e.message}")
                try {
                    candidateRec?.release()
                } catch (_: Exception) {
                }
            }
        }

        if (pcmCancelRequested.get()) {
            try {
                agc?.release()
                ns?.release()
                activeRecord?.stop()
                activeRecord?.release()
            } catch (_: Exception) {
            }
            pcmRecordingActive.set(false)
            return
        }

        if (activeRecord == null) {
            pcmRecordingActive.set(false)
            safeSendEvent(mapOf("event" to "pcmError", "code" to "AUDIO_SOURCE_UNAVAILABLE"))
            return
        }

        safeSendEvent(mapOf("event" to "engine", "name" to "AI Voice (${audioSourceName(chosenSource)})"))
        safeSendEvent(mapOf("event" to "ready"))

        // 2) Fast DC-Corrected Adaptive Car-Cabin VAD loop
        // จับเสียงพูดเบาๆ จากไมค์หน้าจอรถยนต์ได้ไวและหยุดภายใน 0.85 วิหลังพูดจบ
        val startTimeMs = System.currentTimeMillis()
        val maxDurationMs = 6000L
        val calibrationMs = 240L
        val silenceAutoStopMs = 850L
        val minSpeechMs = 240L

        var calibrationSumDbfs = 0.0
        var calibrationChunks = 0
        var noiseFloorDbfs = -52.0
        var consecutiveSpeechChunks = 0
        var heardSpeech = false
        var speechStartTimeMs = 0L
        var speechStartByteOffset = 0
        var speechEndByteOffset = 0
        var silenceStartMs = 0L
        var lastRmsEmitMs = 0L

        try {
            while (!pcmCancelRequested.get() && !pcmStopRequested.get()) {
                val now = System.currentTimeMillis()
                if (now - startTimeMs >= maxDurationMs) break

                val n = activeRecord.read(chunkShorts, 0, chunkShorts.size)
                if (n <= 0) {
                    if (n < 0) break
                    continue
                }

                // หัก DC offset ออกก่อนคำนวณ RMS เพื่อให้ไมค์ที่มี DC bias (+100) ไม่บังเสียงพูด
                var sum = 0L
                for (i in 0 until n) sum += chunkShorts[i].toLong()
                val mean = sum.toDouble() / n

                var sumSq = 0.0
                for (i in 0 until n) {
                    val sample = chunkShorts[i].toInt()
                    val ac = sample - mean
                    sumSq += ac * ac
                    chunkBytes[i * 2] = (sample and 0xFF).toByte()
                    chunkBytes[i * 2 + 1] = ((sample shr 8) and 0xFF).toByte()
                }
                val chunkOffset = pcmStream.size()
                pcmStream.write(chunkBytes, 0, n * 2)

                val rmsNorm = sqrt(sumSq / n) / 32768.0
                val dbfs = if (rmsNorm > 1e-6) 20.0 * log10(rmsNorm) else -96.0
                val elapsed = now - startTimeMs

                // แปลง dBFS (-60..-15) เป็นสเกล -2..10 ให้วงคลื่นเสียงตอบสนองไวแม้ไมค์รถเบา
                if (now - lastRmsEmitMs >= 65L) {
                    lastRmsEmitMs = now
                    val mappedRms = (((dbfs + 60.0) / 45.0).coerceIn(0.0, 1.0) * 12.0) - 2.0
                    safeSendEvent(mapOf("event" to "rms", "value" to mappedRms))
                }

                if (elapsed <= calibrationMs) {
                    calibrationSumDbfs += dbfs.coerceIn(-75.0, -20.0)
                    calibrationChunks++
                    noiseFloorDbfs = (calibrationSumDbfs / calibrationChunks).coerceIn(-68.0, -20.0)
                    continue
                }

                val triggerThreshold = min(max(noiseFloorDbfs + 4.2, -56.0), -16.0)
                val continueThreshold = min(max(noiseFloorDbfs + 2.2, -59.0), -19.0)

                if (!heardSpeech) {
                    if (dbfs >= triggerThreshold) {
                        consecutiveSpeechChunks++
                        if (consecutiveSpeechChunks >= 2) {
                            heardSpeech = true
                            speechStartTimeMs = now
                            // เก็บเผื่อก่อนเริ่มพูด ~360ms (11520 bytes) เพื่อไม่ให้พยางค์แรกขาด
                            speechStartByteOffset = max(0, chunkOffset - 11520)
                            speechEndByteOffset = pcmStream.size()
                            silenceStartMs = 0L
                            safeSendEvent(mapOf("event" to "speechStart"))
                            Log.d(TAG, "PCM VAD speechStart (dbfs=%.1f, floor=%.1f, trig=%.1f)".format(dbfs, noiseFloorDbfs, triggerThreshold))
                        }
                    } else {
                        consecutiveSpeechChunks = 0
                        noiseFloorDbfs = (noiseFloorDbfs * 0.90 + dbfs.coerceIn(-72.0, -20.0) * 0.10)
                    }
                } else {
                    if (dbfs >= continueThreshold) {
                        silenceStartMs = 0L
                        speechEndByteOffset = pcmStream.size()
                    } else {
                        if (silenceStartMs == 0L) {
                            silenceStartMs = now
                        } else if (now - silenceStartMs >= silenceAutoStopMs &&
                            (now - speechStartTimeMs) >= minSpeechMs
                        ) {
                            Log.d(TAG, "PCM VAD auto-stop after ${now - silenceStartMs}ms silence (total=${now - startTimeMs}ms)")
                            break
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "PCM capture loop error", e)
        } finally {
            try {
                agc?.release()
                ns?.release()
            } catch (_: Exception) {
            }
            try {
                activeRecord.stop()
            } catch (_: Exception) {
            }
            try {
                activeRecord.release()
            } catch (_: Exception) {
            }
            pcmRecordingActive.set(false)
        }

        if (pcmCancelRequested.get()) {
            return
        }

        val fullPcm = pcmStream.toByteArray()
        // ตัดช่วงเงียบหัว-ท้ายออกก่อนส่ง (เหลือเฉพาะช่วงพูด + margin ~320ms) ช่วยให้อัปโหลดและ AI แปลงไวขึ้น 3 เท่า!
        val rawPcm = if (heardSpeech && speechEndByteOffset > speechStartByteOffset) {
            val trimStart = max(0, speechStartByteOffset) and -2
            val trimEnd = min(fullPcm.size, speechEndByteOffset + 10240) and -2
            if (trimEnd - trimStart >= 6400) {
                fullPcm.copyOfRange(trimStart, trimEnd)
            } else {
                fullPcm
            }
        } else {
            fullPcm
        }

        val durationMs = ((rawPcm.size.toLong() * 1000L) / (sampleRate * 2)).toInt()
        if (rawPcm.size < 3200) {
            safeSendEvent(mapOf("event" to "pcmError", "code" to "AUDIO_TOO_SHORT"))
            return
        }

        safeSendEvent(mapOf("event" to "speechEnd"))
        val wavBytes = buildWavBytes(rawPcm, sampleRate, 1, 16)
        val wavBase64 = Base64.encodeToString(wavBytes, Base64.NO_WRAP)
        Log.d(TAG, "PCM WAV ready: ${wavBytes.size} bytes, ${durationMs}ms, source=${audioSourceName(chosenSource)}")

        safeSendEvent(
            mapOf(
                "event" to "pcmReady",
                "wavBase64" to wavBase64,
                "durationMs" to durationMs,
                "audioSource" to audioSourceName(chosenSource),
                "heardSpeech" to heardSpeech
            )
        )
    }

    private fun buildWavBytes(
        pcmData: ByteArray,
        sampleRate: Int,
        channels: Int,
        bitsPerSample: Int
    ): ByteArray {
        val byteRate = sampleRate * channels * bitsPerSample / 8
        val blockAlign = (channels * bitsPerSample / 8).toShort()
        val totalDataLen = pcmData.size + 36
        val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray(Charsets.US_ASCII))
            putInt(totalDataLen)
            put("WAVE".toByteArray(Charsets.US_ASCII))
            put("fmt ".toByteArray(Charsets.US_ASCII))
            putInt(16) // PCM subchunk size
            putShort(1) // AudioFormat = 1 (PCM)
            putShort(channels.toShort())
            putInt(sampleRate)
            putInt(byteRate)
            putShort(blockAlign)
            putShort(bitsPerSample.toShort())
            put("data".toByteArray(Charsets.US_ASCII))
            putInt(pcmData.size)
        }.array()

        val out = ByteArray(44 + pcmData.size)
        System.arraycopy(header, 0, out, 0, 44)
        System.arraycopy(pcmData, 0, out, 44, pcmData.size)
        return out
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
                        startYouTubeStyleRecognition(locale, preferActivity, result)
                    }
                    "stopVoiceRecognition" -> {
                        stopRecognition()
                        result.success(null)
                    }
                    "startPcmRecording" -> {
                        val ok = startPcmRecording()
                        result.success(ok)
                    }
                    "stopPcmRecording" -> {
                        stopPcmRecordingInternal(cancel = false)
                        result.success(null)
                    }
                    "cancelPcmRecording" -> {
                        stopPcmRecordingInternal(cancel = true)
                        result.success(null)
                    }
                    "clearPreferredEngine" -> {
                        clearWorkingEngineKey()
                        result.success(null)
                    }
                    "getPreferAiVoice" -> {
                        result.success(getPreferAiVoice())
                    }
                    "setPreferAiVoice" -> {
                        val prefer = call.argument<Boolean>("prefer") ?: false
                        setPreferAiVoice(prefer)
                        result.success(null)
                    }
                    "getSpeechDiagnostics" -> {
                        val services = queryInstalledRecognitionServices().map { it.flattenToShortString() }
                        val activities = querySpeechActivityPackages()
                        result.success(
                            mapOf(
                                "defaultAvailable" to SpeechRecognizer.isRecognitionAvailable(this),
                                "defaultService" to getSystemDefaultRecognitionService(),
                                "onDeviceAvailable" to isOnDeviceAvailableSafe(),
                                "installedServices" to services,
                                "activityPackages" to activities,
                                "savedEngine" to (getSavedEngineKey() ?: ""),
                                "savedAudioSource" to (getSavedAudioSource()?.let { audioSourceName(it) } ?: "")
                            )
                        )
                    }
                    "checkRecognizerAvailable" -> {
                        val available = SpeechRecognizer.isRecognitionAvailable(this)
                        val onDeviceAvailable = isOnDeviceAvailableSafe()
                        val installedServices = queryInstalledRecognitionServices()
                        val activityAvailable = querySpeechActivityPackages().isNotEmpty()

                        Log.d(
                            TAG,
                            "checkAvailable: default=$available, services=${installedServices.size}, " +
                                "onDevice=$onDeviceAvailable, activity=$activityAvailable"
                        )
                        result.success(
                            available || installedServices.isNotEmpty() || onDeviceAvailable || activityAvailable
                        )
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
    //  Recognition — YouTube-style Multi-Engine Auto-Discovery
    // ─────────────────────────────────────────────────

    private fun startYouTubeStyleRecognition(
        locale: String,
        preferActivity: Boolean,
        result: MethodChannel.Result
    ) {
        if (pendingResult != null) {
            safeError("CANCELLED", "New request started", null)
        }
        stopPcmRecordingInternal(cancel = true)
        pendingResult = result
        currentLocale = locale
        safeDestroyRecognizer()
        candidateQueue.clear()
        activeCandidate = null

        val candidates = buildSpeechCandidates(preferActivity)
        if (candidates.isEmpty()) {
            Log.w(TAG, "No native speech recognizer candidate available")
            safeError("NO_RECOGNIZER", "No native speech recognizer installed", null)
            return
        }

        candidateQueue.addAll(candidates)
        advanceToNextCandidate("INIT")
    }

    private fun advanceToNextCandidate(reason: String) {
        if (pendingResult == null) return
        cancelWatchdog()
        safeDestroyRecognizer()

        if (candidateQueue.isEmpty()) {
            Log.e(TAG, "All speech candidates exhausted (lastReason=$reason)")
            safeError("NO_RECOGNIZER", "All native speech engines failed ($reason)", null)
            return
        }

        val next = candidateQueue.removeFirst()
        activeCandidate = next
        resetAttemptTelemetry()
        Log.d(TAG, "Trying speech candidate: ${next.key} (reason=$reason, remaining=${candidateQueue.size})")

        when (next) {
            is SpeechCandidate.Activity -> {
                launchActivityCandidate(next, currentLocale)
            }
            is SpeechCandidate.Default -> {
                speechRecognizer = try {
                    SpeechRecognizer.createSpeechRecognizer(this)
                } catch (e: Exception) {
                    Log.w(TAG, "createSpeechRecognizer(default) failed", e)
                    advanceToNextCandidate("CREATE_DEFAULT_FAILED")
                    return
                }
                safeSendEvent(mapOf("event" to "engine", "name" to next.label))
                setupRecognitionListenerAndStart(currentLocale)
            }
            is SpeechCandidate.Explicit -> {
                speechRecognizer = try {
                    SpeechRecognizer.createSpeechRecognizer(this, next.component)
                } catch (e: Exception) {
                    Log.w(TAG, "createSpeechRecognizer(${next.component.flattenToShortString()}) failed", e)
                    advanceToNextCandidate("CREATE_EXPLICIT_FAILED")
                    return
                }
                safeSendEvent(mapOf("event" to "engine", "name" to next.label))
                setupRecognitionListenerAndStart(currentLocale)
            }
            is SpeechCandidate.OnDevice -> {
                speechRecognizer = try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        SpeechRecognizer.createOnDeviceSpeechRecognizer(this)
                    } else {
                        advanceToNextCandidate("ON_DEVICE_UNSUPPORTED")
                        return
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "createOnDeviceSpeechRecognizer failed", e)
                    advanceToNextCandidate("CREATE_ON_DEVICE_FAILED")
                    return
                }
                safeSendEvent(mapOf("event" to "engine", "name" to next.label))
                setupRecognitionListenerAndStart(currentLocale)
            }
        }
    }

    // ─────────────────────────────────────────────────
    //  Recognition listener + start listening
    // ─────────────────────────────────────────────────

    private fun setupRecognitionListenerAndStart(locale: String) {
        val currentCandidateKey = activeCandidate?.key ?: ""

        speechRecognizer?.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {
                gotAnyCallback = true
                cancelWatchdog()
                isRecognizerListening = true
                Log.d(TAG, "onReadyForSpeech ($currentCandidateKey)")
                safeSendEvent(mapOf("event" to "ready"))
            }

            override fun onBeginningOfSpeech() {
                gotAnyCallback = true
                gotSpeechStart = true
                Log.d(TAG, "onBeginningOfSpeech ($currentCandidateKey)")
                safeSendEvent(mapOf("event" to "speechStart"))
            }

            override fun onRmsChanged(rmsdB: Float) {
                gotAnyCallback = true
                rmsCount++
                if (rmsdB < minRms) minRms = rmsdB
                if (rmsdB > maxRms) maxRms = rmsdB
                safeSendEvent(mapOf("event" to "rms", "value" to rmsdB.toDouble()))
            }

            override fun onBufferReceived(buffer: ByteArray?) {}

            override fun onEndOfSpeech() {
                gotAnyCallback = true
                isRecognizerListening = false
                Log.d(TAG, "onEndOfSpeech ($currentCandidateKey)")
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

                val rmsSpread = if (rmsCount > 0) (maxRms - minRms) else 0f
                Log.d(
                    TAG,
                    "onError: $errorMsg (code=$error) on $currentCandidateKey " +
                        "(gotSpeechStart=$gotSpeechStart, rmsCount=$rmsCount, rmsSpread=$rmsSpread, remaining=${candidateQueue.size})"
                )

                safeDestroyRecognizer()

                val isUserSilenceOrNoMatch = error == SpeechRecognizer.ERROR_NO_MATCH ||
                    error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT
                val isPermissionError = error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS

                // ถ้าได้ข้อความบางส่วนแล้วแต่ engine ตัด → คืนข้อความนั้นทันที
                if (isUserSilenceOrNoMatch && lastPartialText.isNotEmpty()) {
                    saveWorkingEngineKey(currentCandidateKey)
                    safeSendEvent(mapOf("event" to "finalResult", "text" to lastPartialText))
                    safeSuccess(lastPartialText)
                    return
                }

                // ตรวจจับ dead/stub recognizer บนจอรถยนต์: คืน NO_MATCH / SPEECH_TIMEOUT โดยไม่ได้รับเสียงใดๆ เลย
                val looksLikeDeadEngine = isUserSilenceOrNoMatch &&
                    !gotSpeechStart &&
                    (rmsCount == 0 || rmsSpread < 1.0f)

                if ((!isUserSilenceOrNoMatch && !isPermissionError) || looksLikeDeadEngine) {
                    // ถ้าเคยจำ engine นี้ไว้แต่ตอนนี้พัง ให้ล้าง cache ออก
                    if (getSavedEngineKey() == currentCandidateKey && !isUserSilenceOrNoMatch) {
                        clearWorkingEngineKey()
                    }
                    if (candidateQueue.isNotEmpty()) {
                        Log.d(TAG, "Auto-advancing from $currentCandidateKey ($errorMsg, dead=$looksLikeDeadEngine)")
                        mainHandler.postDelayed({
                            if (pendingResult != null) {
                                advanceToNextCandidate(errorMsg)
                            }
                        }, 180)
                        return
                    }
                    if (looksLikeDeadEngine) {
                        // ทุก native engine ไม่มีเสียงเข้าเลย → ให้ Flutter สลับไปใช้ AudioRecord PCM + Cloud AI!
                        safeSendEvent(mapOf("event" to "error", "code" to "DEAD_MIC_ENGINE"))
                        safeError("NO_RECOGNIZER", "Native recognizer received no audio", null)
                        return
                    }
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
                val text = matches?.firstOrNull()?.trim() ?: ""

                Log.d(TAG, "onResults: text='$text' ($currentCandidateKey)")
                if (text.isNotEmpty()) {
                    saveWorkingEngineKey(currentCandidateKey)
                    safeSendEvent(mapOf("event" to "finalResult", "text" to text))
                    runOnUiThread { safeSuccess(text) }
                } else if (lastPartialText.isNotEmpty()) {
                    saveWorkingEngineKey(currentCandidateKey)
                    safeSendEvent(mapOf("event" to "finalResult", "text" to lastPartialText))
                    runOnUiThread { safeSuccess(lastPartialText) }
                } else {
                    runOnUiThread { safeSuccess(null) }
                }
            }

            override fun onPartialResults(partialResults: Bundle?) {
                gotAnyCallback = true
                val matches = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                val text = matches?.firstOrNull()?.trim() ?: ""
                if (text.isNotEmpty()) {
                    lastPartialText = text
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
            putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, packageName)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            // ความไวกำลังดีแบบ YouTube: หยุดพูด ~1.5-1.8 วินาทีแล้วค้นหาทันที
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 1800L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 1500L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, 800L)
        }

        try {
            // หมายเหตุสำคัญสำหรับจอรถยนต์:
            // ห้าม request AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE (USAGE_ASSISTANT) ก่อน startListening
            // เพราะ home_screen.dart ได้ pause เพลงไปแล้ว และการแย่ง AudioFocus แบบ ASSISTANT
            // ทำให้ MCU ของจอรถยนต์สลับช่องสัญญาณเสียง/ปิดไมค์ จนเกิด ERROR_AUDIO หรือไม่ได้ยินเสียง
            speechRecognizer?.startListening(intent)
            Log.d(TAG, "startListening() called ($currentCandidateKey, locale=$locale)")
            startWatchdog(3500L)
        } catch (e: Exception) {
            Log.e(TAG, "startListening failed on $currentCandidateKey", e)
            safeDestroyRecognizer()
            advanceToNextCandidate("START_LISTENING_EXCEPTION")
        }
    }

    private fun stopRecognition() {
        cancelWatchdog()
        safeDestroyRecognizer()
        stopPcmRecordingInternal(cancel = true)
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
        stopPcmRecordingInternal(cancel = true)
        unregisterStorageReceivers()
        ioExecutor.shutdownNow()
        super.onDestroy()
    }
}
