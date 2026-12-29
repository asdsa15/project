package com.lifeos.lifeos_app

import android.Manifest
import android.annotation.SuppressLint
import android.app.AppOpsManager
import android.app.usage.UsageStatsManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.Address
import android.location.Geocoder
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.provider.Settings
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import android.app.Activity
import android.net.Uri
import android.provider.OpenableColumns
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets

class MainActivity : AudioServiceActivity() {
    private val channelName = "com.lifeos/native"

    /**
     * 分享草稿的持久队列（仅本 Activity 主线程读写）。
     *
     * - 接收分享时同步 commit 到 SharedPreferences：进程在 Flutter 确认保存前被杀也不丢原文。
     * - 两阶段：Dart 先 peek 读取（不清），入箱成功后再 ack(id) 删除；重复 peek/resume 不重复消费。
     * - 旧接口 consumeSharedText 保持兼容：返回最早一条并删除（旧客户端行为）。
     */
    private val shareDraftPrefs by lazy {
        getSharedPreferences(SHARE_DRAFT_PREFS_NAME, Context.MODE_PRIVATE)
    }
    private val shareDrafts: JSONArray by lazy { loadShareDrafts() }

    /** 上次从启动 Intent 接收分享的指纹；仅用于避免重建 Activity 时把同一个 Intent 再记一遍。 */
    private var lastHandledShareIntentKey: String? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private val geocodeExecutor: ExecutorService = Executors.newCachedThreadPool()
    private val mainExecutor: Executor = Executor { command -> mainHandler.post(command) }

    /** 进行中的定位请求（含正在等待权限弹窗的）；只在主线程读写。 */
    private var activeAttempt: LocationAttempt? = null

    /** 文本文件选择（pickTextFile）等待 onActivityResult 的 MethodChannel 结果；只在主线程读写。 */
    private var pendingPickResult: MethodChannel.Result? = null
    /** 读取账单文件的单线程执行器（≤2MB 同步 I/O 不占主线程）。 */
    private val fileReadExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    /** 按需听歌识曲 6 秒 PCM 采样线程（不在主线程阻塞）。 */
    private val audioRecordExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private var pendingAudioSampleResult: MethodChannel.Result? = null

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PICK_TEXT_FILE) return
        val result = pendingPickResult
        pendingPickResult = null
        if (result == null) return
        if (resultCode != Activity.RESULT_OK) {
            result.success(null)
            return
        }
        val uri = data?.data
        if (uri == null) {
            result.success(null)
            return
        }
        fileReadExecutor.execute {
            try {
                val name = displayNameOf(uri) ?: uri.lastPathSegment ?: "账单文件"
                val bytes = readBytesLimited(uri, MAX_IMPORT_BYTES)
                if (bytes == null) {
                    mainHandler.post { result.error("TOO_LARGE", "文件超过 2MB，请拆分后再导入", null) }
                    return@execute
                }
                val content = decodeText(bytes)
                mainHandler.post {
                    try {
                        result.success(mapOf("name" to name, "content" to content))
                    } catch (_: Exception) {
                    }
                }
            } catch (e: Exception) {
                mainHandler.post { result.error("READ_FAILED", e.message ?: "读取文件失败", null) }
            }
        }
    }

    private fun startPickTextFile(result: MethodChannel.Result) {
        if (pendingPickResult != null) {
            result.error("BUSY", "正在选择文件，请稍候", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        pendingPickResult = result
        try {
            startActivityForResult(intent, REQ_PICK_TEXT_FILE)
        } catch (e: Exception) {
            pendingPickResult = null
            result.error("PICK_FAILED", e.message ?: "无法打开文件选择器", null)
        }
    }

    /** SAF 文档 URI 的显示名（content:// 一般拿不到 path）；失败返回 null 由调用方兜底。 */
    private fun displayNameOf(uri: Uri): String? {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (index >= 0) {
                        val name = cursor.getString(index)
                        if (!name.isNullOrBlank()) return name
                    }
                }
            }
        } catch (_: Exception) {
        }
        return null
    }

    /** 读取 URI 全部字节；超过 maxBytes 时立即返回 null（不继续读，避免大文件占内存）。 */
    private fun readBytesLimited(uri: Uri, maxBytes: Int): ByteArray? {
        val input = contentResolver.openInputStream(uri) ?: throw java.io.IOException("无法打开文件")
        input.use { stream ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(16 * 1024)
            var total = 0
            while (true) {
                val read = stream.read(buffer)
                if (read < 0) break
                total += read
                if (total > maxBytes) return null
                out.write(buffer, 0, read)
            }
            return out.toByteArray()
        }
    }

    /** 按 UTF-8 严格解码（MalformedInput 时回退 GBK），并去掉开头的 BOM。 */
    private fun decodeText(bytes: ByteArray): String {
        var text: String = try {
            StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString()
        } catch (_: CharacterCodingException) {
            try {
                String(bytes, Charset.forName("GBK"))
            } catch (_: Exception) {
                String(bytes, StandardCharsets.UTF_8)
            }
        }
        if (text.startsWith("\uFEFF")) text = text.substring(1)
        return text
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        lastHandledShareIntentKey = savedInstanceState?.getString(STATE_SHARE_INTENT_KEY)
        handleShareIntent(intent, fromCreate = true)
        PaymentNotificationListener.scheduleWatchdog(this)
    }

    override fun onSaveInstanceState(outState: android.os.Bundle) {
        super.onSaveInstanceState(outState)
        lastHandledShareIntentKey?.let { outState.putString(STATE_SHARE_INTENT_KEY, it) }
    }

    override fun onResume() {
        super.onResume()
        syncServerConfigToCaptureStore()
        PaymentNotificationListener.ensureBound(this)
    }

    /** 把 Flutter 主进程的 server_url / api_key 镜像到多进程共享文件，供 :capture 轻进程读取。 */
    private fun syncServerConfigToCaptureStore() {
        try {
            val flutterPrefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            val baseUrl = flutterPrefs.getString("flutter.server_url", null) ?: ""
            val apiKey = flutterPrefs.getString("flutter.api_key", null) ?: ""
            if (baseUrl.isNotBlank() && apiKey.isNotBlank()) {
                CaptureSharedStore.saveServerConfig(this, baseUrl, apiKey)
            }
        } catch (_: Exception) {
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // singleTop 热启动：每次 onNewIntent 都是用户新发起的一次分享，即使文本相同也要另记一条。
        handleShareIntent(intent, fromCreate = false)
    }

    private fun handleShareIntent(intent: Intent?, fromCreate: Boolean) {
        if (intent?.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            val shared = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!shared.isNullOrBlank()) {
                val key = intent.toUri(Intent.URI_INTENT_SCHEME)
                // 旋转/进程重建时系统会重投同一个启动 Intent：已记录过就不再追加。
                if (!(fromCreate && key == lastHandledShareIntentKey)) {
                    val drafts = shareDrafts
                    while (drafts.length() >= MAX_SHARE_DRAFTS) {
                        drafts.remove(0)
                    }
                    drafts.put(
                        JSONObject()
                            .put("id", UUID.randomUUID().toString())
                            .put("text", shared)
                            .put("ts", System.currentTimeMillis())
                    )
                    persistShareDrafts()
                }
                lastHandledShareIntentKey = key
            }
        }
    }

    /** 一次性读取「分享到 LifeOS 音乐」的歌名文本并清除（不混入收集箱队列）。 */
    private fun consumeMusicShareText(): String? {
        val prefs = getSharedPreferences(MusicShareActivity.MUSIC_SHARE_PREFS, Context.MODE_PRIVATE)
        val text = prefs.getString(MusicShareActivity.MUSIC_SHARE_TEXT_KEY, null)
        if (!text.isNullOrBlank()) {
            prefs.edit().remove(MusicShareActivity.MUSIC_SHARE_TEXT_KEY).commit()
            return text.trim()
        }
        return null
    }

    private var audioSampleDurationMs: Int = 6000

    private fun requestAudioSample(result: MethodChannel.Result, durationMs: Int) {
        if (pendingAudioSampleResult != null) {
            result.error("BUSY", "上一段识曲录音尚未结束", null)
            return
        }
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            pendingAudioSampleResult = result
            audioSampleDurationMs = durationMs
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_RECORD_AUDIO_PERMISSION)
            return
        }
        startAudioSampleRecording(result, durationMs)
    }

    private fun startAudioSampleRecording(result: MethodChannel.Result, durationMs: Int) {
        pendingAudioSampleResult = result
        audioRecordExecutor.execute {
            var recorder: android.media.AudioRecord? = null
            try {
                val sampleRate = 16000
                val channelConfig = android.media.AudioFormat.CHANNEL_IN_MONO
                val audioFormat = android.media.AudioFormat.ENCODING_PCM_16BIT
                val minBuf = android.media.AudioRecord.getMinBufferSize(sampleRate, channelConfig, audioFormat)
                val bufSize = if (minBuf > 0) maxOf(minBuf, 4096) else 4096
                val ar = android.media.AudioRecord(
                    android.media.MediaRecorder.AudioSource.MIC,
                    sampleRate,
                    channelConfig,
                    audioFormat,
                    bufSize,
                )
                recorder = ar
                val pcm = ByteArrayOutputStream()
                val buf = ByteArray(bufSize)
                ar.startRecording()
                val deadline = System.currentTimeMillis() + durationMs
                while (System.currentTimeMillis() < deadline) {
                    val n = ar.read(buf, 0, buf.size)
                    if (n > 0) pcm.write(buf, 0, n)
                    if (pcm.size() > 1024 * 1024) break
                }
                try {
                    ar.stop()
                } catch (_: Exception) {
                }
                val raw = pcm.toByteArray()
                if (raw.isEmpty()) {
                    mainHandler.post {
                        if (pendingAudioSampleResult === result) pendingAudioSampleResult = null
                        result.error("EMPTY_AUDIO", "未采集到声音片段，请靠近声源重试", null)
                    }
                    return@execute
                }
                val wav = buildPcm16Wav(raw, sampleRate)
                val b64 = android.util.Base64.encodeToString(wav, android.util.Base64.NO_WRAP)
                mainHandler.post {
                    if (pendingAudioSampleResult === result) pendingAudioSampleResult = null
                    result.success(b64)
                }
            } catch (e: Exception) {
                mainHandler.post {
                    if (pendingAudioSampleResult === result) pendingAudioSampleResult = null
                    result.error("RECORD_FAILED", e.message ?: "录音失败", null)
                }
            } finally {
                try {
                    recorder?.release()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun buildPcm16Wav(pcm: ByteArray, sampleRate: Int): ByteArray {
        val totalDataLen = pcm.size + 36
        val byteRate = sampleRate * 2
        val header = ByteBuffer.allocate(44)
            .order(java.nio.ByteOrder.LITTLE_ENDIAN)
            .apply {
                put(byteArrayOf('R'.code.toByte(), 'I'.code.toByte(), 'F'.code.toByte(), 'F'.code.toByte()))
                putInt(totalDataLen)
                put(byteArrayOf('W'.code.toByte(), 'A'.code.toByte(), 'V'.code.toByte(), 'E'.code.toByte()))
                put(byteArrayOf('f'.code.toByte(), 'm'.code.toByte(), 't'.code.toByte(), ' '.code.toByte()))
                putInt(16)
                putShort(1) // PCM
                putShort(1) // mono
                putInt(sampleRate)
                putInt(byteRate)
                putShort(2) // block align
                putShort(16) // bits per sample
                put(byteArrayOf('d'.code.toByte(), 'a'.code.toByte(), 't'.code.toByte(), 'a'.code.toByte()))
                putInt(pcm.size)
            }
            .array()
        return header + pcm
    }

    private fun loadShareDrafts(): JSONArray {
        val cleaned = JSONArray()
        try {
            val raw = shareDraftPrefs.getString(SHARE_DRAFT_PREFS_KEY, null)
            if (!raw.isNullOrBlank()) {
                val parsed = JSONArray(raw)
                for (i in 0 until parsed.length()) {
                    val obj = parsed.optJSONObject(i) ?: continue
                    val id = obj.optString("id", "")
                    val text = obj.optString("text", "")
                    if (id.isNotBlank() && text.isNotBlank()) {
                        cleaned.put(JSONObject().put("id", id).put("text", text))
                    }
                }
            }
        } catch (_: Exception) {
        }
        return cleaned
    }

    private fun persistShareDrafts() {
        try {
            // commit 同步落盘：只有确认写入成功后才认为草稿已安全接收。
            shareDraftPrefs.edit().putString(SHARE_DRAFT_PREFS_KEY, shareDrafts.toString()).commit()
        } catch (_: Exception) {
        }
    }

    /** 两阶段读取：只返回最早一条草稿 {id, text}，不删除；没有则 null。 */
    private fun peekSharedDraft(): Map<String, String>? {
        val drafts = shareDrafts
        if (drafts.length() == 0) return null
        val first = drafts.optJSONObject(0) ?: return null
        val id = first.optString("id", "")
        val text = first.optString("text", "")
        if (id.isBlank() || text.isBlank()) return null
        return mapOf("id" to id, "text" to text)
    }

    /** 入箱成功后确认删除对应草稿；返回是否确实删除了一条。 */
    private fun ackSharedDraft(id: String?): Boolean {
        if (id.isNullOrBlank()) return false
        val drafts = shareDrafts
        var removed = false
        for (i in drafts.length() - 1 downTo 0) {
            val obj = drafts.optJSONObject(i) ?: continue
            if (obj.optString("id", "") == id) {
                drafts.remove(i)
                removed = true
            }
        }
        if (removed) persistShareDrafts()
        return removed
    }

    /** 旧接口：返回最早一条并立即删除（旧版 Flutter 客户端仍按此协议工作）。 */
    private fun consumeSharedDraftLegacy(): String? {
        val drafts = shareDrafts
        if (drafts.length() == 0) return null
        val first = drafts.optJSONObject(0)
        drafts.remove(0)
        persistShareDrafts()
        val text = first?.optString("text", "") ?: ""
        return if (text.isBlank()) null else text
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "enableReminders" -> {
                        if (android.os.Build.VERSION.SDK_INT >= 33 &&
                            checkSelfPermission("android.permission.POST_NOTIFICATIONS") != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                            requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), 413)
                        } else if (!getSystemService(android.app.NotificationManager::class.java).areNotificationsEnabled()) {
                            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.parse("package:$packageName")))
                        }
                        result.success(null)
                    }
                    "setReminders" -> {
                        ReminderReceiver.schedule(this, JSONArray(call.arguments as String))
                        result.success(getSystemService(android.app.NotificationManager::class.java).areNotificationsEnabled())
                    }
                    "hasUsagePermission" -> result.success(hasUsagePermission())
                    "openUsageSettings" -> {
                        startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS))
                        result.success(true)
                    }
                    "getYesterdayScreenStats" -> {
                        if (!hasUsagePermission()) {
                            result.error("NO_PERMISSION", "未授予使用情况访问权限", null)
                        } else {
                            result.success(getYesterdayScreenStats())
                        }
                    }
                    "hasNotificationPermission" -> result.success(hasNotificationPermission())
                    "openNotificationSettings" -> {
                        startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
                        result.success(true)
                    }
                    // ---- 自动记账权限引导 / 健康检查（v1.6）----
                    "isIgnoringBatteryOptimizations" -> result.success(isIgnoringBatteryOptimizations())
                    "openBatteryOptimizationSettings" -> result.success(openBatteryOptimizationSettings())
                    "openAutoStartSettings" -> result.success(openAutoStartSettings())
                    "getCaptureHealth" -> result.success(getCaptureHealth())
                    "recordCaptureEvent" -> {
                        val ms = (call.arguments as? Number)?.toLong() ?: System.currentTimeMillis()
                        PaymentNotificationListener.recordCaptureEvent(this, ms)
                        result.success(true)
                    }
                    "rebindCaptureService" -> {
                        val ok = PaymentNotificationListener.ensureBound(this, force = true)
                        PaymentNotificationListener.scheduleWatchdog(this)
                        val scanned = PaymentNotificationListener.scanActiveNotificationsNow(this)
                        result.success(ok || scanned > 0)
                    }
                    "scanActivePaymentNotifications" -> {
                        PaymentNotificationListener.ensureBound(this)
                        result.success(PaymentNotificationListener.scanActiveNotificationsNow(this))
                    }
                    "ackCaptureOutage" -> {
                        PaymentNotificationListener.ackCaptureOutage(this)
                        result.success(true)
                    }
                    "requestMediaLocationPermission" -> {
                        requestMediaLocationPermission(result)
                    }
                    "ackPayment" -> {
                        ackPaymentItem(call.arguments as? String)
                        result.success(null)
                    }
                    "drainPendingPayments" -> result.success(drainPendingPayments())
                    "drainPendingPaymentReviews" -> result.success(drainPendingPaymentReviews())
                    "ackPaymentReview" -> {
                        val reviewId = call.arguments as? String
                        if (reviewId.isNullOrBlank()) {
                            result.error("BAD_ARGS", "缺少 review_id", null)
                        } else {
                            ackPaymentReviewItem(reviewId)
                            result.success(null)
                        }
                    }
                    "drainReminderEvents" -> result.success(drainReminderEvents())
                    // 两阶段新接口：peek 不清、ack 才清（进程重启/保存失败都可重试）。
                    "peekSharedText" -> result.success(peekSharedDraft())
                    "ackSharedText" -> result.success(ackSharedDraft(call.arguments as? String))
                    // 旧接口保留：返回文本并删除，旧 Dart 客户端仍可工作。
                    "consumeSharedText" -> result.success(consumeSharedDraftLegacy())
                    "consumeMusicShareText" -> result.success(consumeMusicShareText())
                    "recordAudioSample" -> {
                        val args = call.arguments as? Map<*, *>
                        val durationMs = ((args?.get("durationMs") as? Number)?.toInt() ?: 6000).coerceIn(3000, 10000)
                        requestAudioSample(result, durationMs)
                    }
                    "pickTextFile" -> startPickTextFile(result)
                    "scheduleFocusAlarm" -> {
                        val args = call.arguments as? Map<*, *>
                        val atMillis = (args?.get("atMillis") as? Number)?.toLong() ?: 0L
                        val title = args?.get("title") as? String ?: "专注结束"
                        val body = args?.get("body") as? String ?: ""
                        result.success(ReminderReceiver.scheduleFocus(this, atMillis, title, body))
                    }
                    "cancelFocusAlarm" -> {
                        ReminderReceiver.cancelFocus(this)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        // 实时天气定位：仅在用户点「使用当前定位」时申请权限并取一次坐标，坐标只回传 Dart 给 Open-Meteo。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LOCATION_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestLocation" -> startLocationRequest(result)
                    else -> result.notImplemented()
                }
            }
    }

    private var pendingMediaLocationResult: MethodChannel.Result? = null

    private fun requestMediaLocationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.success(true)
            return
        }
        val needed = mutableListOf<String>()
        if (checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            needed.add(Manifest.permission.ACCESS_MEDIA_LOCATION)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.READ_MEDIA_IMAGES)
            }
        } else {
            if (checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.READ_EXTERNAL_STORAGE)
            }
        }
        if (needed.isEmpty()) {
            result.success(true)
            return
        }
        pendingMediaLocationResult?.success(false)
        pendingMediaLocationResult = result
        requestPermissions(needed.toTypedArray(), REQ_MEDIA_LOCATION_PERMISSIONS)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_RECORD_AUDIO_PERMISSION) {
            val cb = pendingAudioSampleResult
            val durationMs = audioSampleDurationMs
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
                if (cb != null) startAudioSampleRecording(cb, durationMs)
            } else {
                pendingAudioSampleResult = null
                cb?.error("PERMISSION_DENIED", "未授予麦克风权限，无法听歌识曲", null)
            }
            return
        }
        if (requestCode == REQ_MEDIA_LOCATION_PERMISSIONS) {
            val cb = pendingMediaLocationResult
            pendingMediaLocationResult = null
            val ok = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) == PackageManager.PERMISSION_GRANTED
            cb?.success(ok)
            return
        }
        if (requestCode != REQ_LOCATION_PERMISSIONS) return
        val attempt = activeAttempt ?: return
        if (attempt.completed.get()) return
        // 任一定位权限被授予即可继续（Android 12+ 用户可能只给模糊定位）；以实际权限状态为准。
        val granted = grantResults.any { it == PackageManager.PERMISSION_GRANTED } || hasLocationPermission()
        if (granted) {
            beginLocating(attempt)
        } else {
            finishError(attempt, "permission_denied", "未授予定位权限")
        }
    }

    override fun onDestroy() {
        // 页面销毁时把挂着的请求明确失败，避免 Dart 侧 Future 永远等待。
        activeAttempt?.let { attempt ->
            finishError(attempt, "cancelled", "定位请求已取消，请重试")
        }
        pendingPickResult?.let { pending ->
            pendingPickResult = null
            try {
                pending.success(null)
            } catch (_: Exception) {
            }
        }
        fileReadExecutor.shutdownNow()
        audioRecordExecutor.shutdownNow()
        pendingAudioSampleResult?.let { pending ->
            pendingAudioSampleResult = null
            try {
                pending.error("CANCELLED", "Activity 销毁，录音取消", null)
            } catch (_: Exception) {
            }
        }
        mainHandler.removeCallbacksAndMessages(null)
        geocodeExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun hasLocationPermission(): Boolean {
        val fine = checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
        val coarse = checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED
        return fine || coarse
    }

    /** 入口：已授权直接定位；未授权先运行时申请（同时声明精确与模糊定位）。 */
    private fun startLocationRequest(result: MethodChannel.Result) {
        if (activeAttempt != null) {
            result.error("busy", "正在定位，请稍候", null)
            return
        }
        val attempt = LocationAttempt(result)
        activeAttempt = attempt
        if (hasLocationPermission()) {
            beginLocating(attempt)
        } else {
            requestPermissions(
                arrayOf(
                    Manifest.permission.ACCESS_FINE_LOCATION,
                    Manifest.permission.ACCESS_COARSE_LOCATION,
                ),
                REQ_LOCATION_PERMISSIONS,
            )
        }
    }

    @SuppressLint("MissingPermission")
    private fun beginLocating(attempt: LocationAttempt) {
        if (attempt.completed.get()) return
        if (!hasLocationPermission()) {
            finishError(attempt, "permission_denied", "未授予定位权限")
            return
        }
        val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        if (lm == null) {
            finishError(attempt, "unavailable", MSG_UNAVAILABLE)
            return
        }
        val gpsOn = isProviderEnabled(lm, LocationManager.GPS_PROVIDER)
        val networkOn = isProviderEnabled(lm, LocationManager.NETWORK_PROVIDER)
        if (!gpsOn && !networkOn) {
            finishError(attempt, "location_disabled", "系统定位已关闭，请在设置中开启定位服务")
            return
        }
        // 优先 GPS；不可用或超时后回退网络定位。
        val providers = ArrayList<String>(2)
        if (gpsOn) providers.add(LocationManager.GPS_PROVIDER)
        if (networkOn) providers.add(LocationManager.NETWORK_PROVIDER)
        tryProvider(attempt, lm, providers, 0)
    }

    private fun isProviderEnabled(lm: LocationManager, provider: String): Boolean = try {
        lm.isProviderEnabled(provider)
    } catch (_: Exception) {
        false
    }

    /**
     * 依次尝试 providers[index]：
     * - API >= 30：getCurrentLocation + CancellationSignal，10 秒超时后取消并回退下一个 provider；
     * - API < 30：足够新的 lastKnownLocation 直接可用，否则 requestSingleUpdate + 10 秒超时。
     * 全部失败后回退到任一 provider 的最后已知位置；仍无则报 unavailable。
     */
    private fun tryProvider(
        attempt: LocationAttempt,
        lm: LocationManager,
        providers: List<String>,
        index: Int,
    ) {
        if (attempt.completed.get()) return
        if (index >= providers.size) {
            fallbackToLastKnown(attempt, lm)
            return
        }
        val provider = providers[index]
        clearProviderAttempt(attempt)
        val token = ++attempt.attemptId
        val timeout = Runnable {
            if (attempt.completed.get() || attempt.attemptId != token) return@Runnable
            clearProviderAttempt(attempt)
            attempt.attemptId++
            tryProvider(attempt, lm, providers, index + 1)
        }
        attempt.timeoutRunnable = timeout

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val signal = CancellationSignal()
            attempt.cancelSignal = signal
            try {
                mainHandler.postDelayed(timeout, PROVIDER_TIMEOUT_MS)
                lm.getCurrentLocation(provider, signal, mainExecutor) { location ->
                    mainHandler.post {
                        if (attempt.completed.get() || attempt.attemptId != token) return@post
                        clearProviderAttempt(attempt)
                        attempt.attemptId++
                        if (location != null) {
                            deliverFix(attempt, location)
                        } else {
                            tryProvider(attempt, lm, providers, index + 1)
                        }
                    }
                }
            } catch (_: SecurityException) {
                finishError(attempt, "permission_denied", "未授予定位权限")
            } catch (_: Exception) {
                clearProviderAttempt(attempt)
                attempt.attemptId++
                tryProvider(attempt, lm, providers, index + 1)
            }
            return
        }

        val fresh = freshLastKnown(lm, provider)
        if (fresh != null) {
            deliverFix(attempt, fresh)
            return
        }
        @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
        val listener = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                mainHandler.post {
                    if (attempt.completed.get() || attempt.attemptId != token) return@post
                    clearProviderAttempt(attempt)
                    attempt.attemptId++
                    deliverFix(attempt, location)
                }
            }

            override fun onStatusChanged(provider: String?, status: Int, extras: android.os.Bundle?) {}
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
        }
        attempt.listener = listener
        try {
            @Suppress("DEPRECATION")
            lm.requestSingleUpdate(provider, listener, Looper.getMainLooper())
            mainHandler.postDelayed(timeout, PROVIDER_TIMEOUT_MS)
        } catch (_: SecurityException) {
            finishError(attempt, "permission_denied", "未授予定位权限")
        } catch (_: Exception) {
            clearProviderAttempt(attempt)
            attempt.attemptId++
            tryProvider(attempt, lm, providers, index + 1)
        }
    }

    /** 旧系统 lastKnownLocation 足够新（<= 10 分钟）时直接用，避免无谓等待定位。 */
    @SuppressLint("MissingPermission")
    private fun freshLastKnown(lm: LocationManager, provider: String): Location? {
        val loc = try {
            lm.getLastKnownLocation(provider)
        } catch (_: SecurityException) {
            null
        } catch (_: Exception) {
            null
        } ?: return null
        val ageMs = if (loc.elapsedRealtimeNanos > 0) {
            (SystemClock.elapsedRealtimeNanos() - loc.elapsedRealtimeNanos) / 1_000_000L
        } else {
            System.currentTimeMillis() - loc.time
        }
        return if (ageMs <= MAX_LAST_KNOWN_AGE_MS) loc else null
    }

    /** 所有 provider 都拿不到时，回退到最近一次 lastKnownLocation（任一 provider）。 */
    @SuppressLint("MissingPermission")
    private fun fallbackToLastKnown(attempt: LocationAttempt, lm: LocationManager) {
        if (attempt.completed.get()) return
        var best: Location? = null
        for (provider in listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER, LocationManager.PASSIVE_PROVIDER)) {
            val loc = try {
                lm.getLastKnownLocation(provider)
            } catch (_: SecurityException) {
                null
            } catch (_: Exception) {
                null
            } ?: continue
            if (best == null || loc.elapsedRealtimeNanos > best.elapsedRealtimeNanos) best = loc
        }
        if (best != null) {
            deliverFix(attempt, best)
        } else {
            finishError(attempt, "unavailable", MSG_UNAVAILABLE)
        }
    }

    /** 拿到坐标：先做反向地理编码取地名，再回传 {lat, lng, label, accuracy}。 */
    private fun deliverFix(attempt: LocationAttempt, location: Location) {
        if (attempt.completed.get()) return
        val lat = location.latitude
        val lng = location.longitude
        if (lat.isNaN() || lng.isNaN() || lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) {
            finishError(attempt, "unavailable", MSG_UNAVAILABLE)
            return
        }
        val accuracy: Double? = if (location.hasAccuracy()) location.accuracy.toDouble() else null
        clearProviderAttempt(attempt)
        val token = ++attempt.attemptId
        // 地理编码可能因无网/慢而阻塞：最多等 GEOCODE_TIMEOUT_MS，超时先把坐标回传、地名降级为「当前位置」。
        val timeout = Runnable {
            if (attempt.completed.get() || attempt.attemptId != token) return@Runnable
            finishSuccess(attempt, lat, lng, "当前位置", accuracy)
        }
        attempt.timeoutRunnable = timeout
        mainHandler.postDelayed(timeout, GEOCODE_TIMEOUT_MS)
        geocodeExecutor.execute {
            val label = reverseGeocode(lat, lng)
            mainHandler.post {
                if (attempt.completed.get() || attempt.attemptId != token) return@post
                finishSuccess(attempt, lat, lng, label, accuracy)
            }
        }
    }

    /** 在后台线程调用（旧版 Geocoder 可能做网络 I/O）；任何异常/空结果都降级为「当前位置」。 */
    @Suppress("DEPRECATION")
    private fun reverseGeocode(lat: Double, lng: Double): String {
        return try {
            if (!Geocoder.isPresent()) return "当前位置"
            val geocoder = Geocoder(applicationContext, Locale.CHINA)
            val addresses: List<Address>? = geocoder.getFromLocation(lat, lng, 1)
            val address = addresses?.firstOrNull() ?: return "当前位置"
            listOf(address.locality, address.subLocality, address.subAdminArea, address.adminArea)
                .map { it?.trim() }
                .firstOrNull { !it.isNullOrEmpty() } ?: "当前位置"
        } catch (_: Exception) {
            "当前位置"
        }
    }

    private fun finishSuccess(
        attempt: LocationAttempt,
        lat: Double,
        lng: Double,
        label: String,
        accuracy: Double?,
    ) {
        if (!attempt.completed.compareAndSet(false, true)) return
        cleanupAttempt(attempt)
        if (activeAttempt === attempt) activeAttempt = null
        attempt.result.success(
            mapOf(
                "lat" to lat,
                "lng" to lng,
                "label" to label,
                "accuracy" to accuracy,
            ),
        )
    }

    private fun finishError(attempt: LocationAttempt, code: String, message: String) {
        if (!attempt.completed.compareAndSet(false, true)) return
        cleanupAttempt(attempt)
        if (activeAttempt === attempt) activeAttempt = null
        attempt.result.error(code, message, null)
    }

    private fun cleanupAttempt(attempt: LocationAttempt) {
        attempt.attemptId++
        clearProviderAttempt(attempt)
    }

    /** 移除本轮 provider 的超时回调、取消进行中的单次定位并注销监听。 */
    private fun clearProviderAttempt(attempt: LocationAttempt) {
        attempt.timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        attempt.timeoutRunnable = null
        attempt.cancelSignal?.let { signal ->
            try {
                signal.cancel()
            } catch (_: Exception) {
            }
        }
        attempt.cancelSignal = null
        attempt.listener?.let { listener ->
            val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            try {
                lm?.removeUpdates(listener)
            } catch (_: Exception) {
            }
        }
        attempt.listener = null
    }

    private fun hasUsagePermission(): Boolean {
        val appOps = getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val mode = appOps.unsafeCheckOpNoThrow(
            AppOpsManager.OPSTR_GET_USAGE_STATS,
            Process.myUid(),
            packageName
        )
        return mode == AppOpsManager.MODE_ALLOWED
    }

    private fun hasNotificationPermission(): Boolean {
        val enabled = Settings.Secure.getString(contentResolver, "enabled_notification_listeners")
            ?: return false
        return enabled.contains(packageName)
    }

    // ---------------------------------------------------------------------
    // 自动记账权限引导 / 健康检查（v1.6）
    // ---------------------------------------------------------------------

    /** 是否已加入电池优化白名单；Android 6.0 以下没有 Doze 省电限制，视为已放行。 */
    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return try {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return false
            pm.isIgnoringBatteryOptimizations(packageName)
        } catch (_: Exception) {
            false
        }
    }

    /** 仅在能解析到目标 Activity 时启动；任何异常都吞掉并返回 false，由调用方走下一级兜底。 */
    private fun startActivitySafely(intent: Intent): Boolean {
        return try {
            if (intent.resolveActivity(packageManager) == null) return false
            startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun openAppDetailsSettings(): Boolean {
        return startActivitySafely(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
        )
    }

    /**
     * 打开电池优化设置：
     * 1. 已放行 → 无需跳转，直接返回 true；
     * 2. Manifest 声明并授予了 REQUEST_IGNORE_BATTERY_OPTIMIZATIONS → 先尝试系统「允许忽略电池优化」请求弹窗；
     * 3. 未声明 / 弹窗不可用 → 系统电池优化列表页（无需权限，安全兜底）；
     * 4. 仍不可用 → 应用详情页。
     * 不向 Flutter 抛异常，只返回是否成功派发（或已放行）。
     */
    private fun openBatteryOptimizationSettings(): Boolean {
        if (isIgnoringBatteryOptimizations()) return true
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val canRequest = try {
                checkSelfPermission(Manifest.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS) ==
                    PackageManager.PERMISSION_GRANTED
            } catch (_: Exception) {
                false
            }
            if (canRequest) {
                val direct = Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName"),
                )
                if (startActivitySafely(direct)) return true
            }
            if (startActivitySafely(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))) {
                return true
            }
        }
        return openAppDetailsSettings()
    }

    /**
     * 按厂商打开「自启动 / 后台运行」管理页。Android 没有标准 API，逐个尝试候选 Component，
     * 能解析就启动；全部失败时回退应用详情页（用户可再手动进电池/自启动），绝不崩溃。
     */
    private fun openAutoStartSettings(): Boolean {
        val manufacturer = (Build.MANUFACTURER ?: "").lowercase(Locale.US)
        val brand = (Build.BRAND ?: "").lowercase(Locale.US)
        fun isAny(vararg keys: String) = keys.any { manufacturer.contains(it) || brand.contains(it) }
        val candidates = mutableListOf<Pair<String, String>>()
        when {
            isAny("huawei", "honor", "hihonor") -> candidates += listOf(
                "com.huawei.systemmanager" to "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
                "com.huawei.systemmanager" to "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity",
                "com.huawei.systemmanager" to "com.huawei.systemmanager.optimize.process.ProtectActivity",
                "com.hihonor.systemmanager" to "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
                "com.hihonor.systemmanager" to "com.hihonor.systemmanager.appcontrol.activity.StartupAppControlActivity",
            )
            isAny("xiaomi", "redmi", "poco") -> candidates += listOf(
                "com.miui.securitycenter" to "com.miui.permcenter.autostart.AutoStartManagementActivity",
            )
            isAny("oppo", "realme", "oneplus") -> candidates += listOf(
                "com.oplus.safecenter" to "com.oplus.safecenter.permission.startup.StartupAppListActivity",
                "com.coloros.safecenter" to "com.coloros.safecenter.permission.startup.StartupAppListActivity",
                "com.coloros.safecenter" to "com.coloros.safecenter.startupapp.StartupAppListActivity",
                "com.oppo.safe" to "com.oppo.safe.permission.startup.StartupAppListActivity",
                "com.oneplus.security" to "com.oneplus.security.chainlaunch.view.ChainLaunchAppListActivity",
            )
            isAny("vivo", "iqoo") -> candidates += listOf(
                "com.vivo.permissionmanager" to "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
                "com.iqoo.secure" to "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity",
                "com.iqoo.secure" to "com.iqoo.secure.safeguard.PurviewTabActivity",
            )
        }
        // 其他厂商 / 移植 ROM：试一次常见的小米入口，再回退应用详情页。
        candidates += "com.miui.securitycenter" to "com.miui.permcenter.autostart.AutoStartManagementActivity"
        for ((pkg, cls) in candidates) {
            if (startActivitySafely(Intent().setComponent(ComponentName(pkg, cls)))) return true
        }
        return openAppDetailsSettings()
    }

    /** 取队列条目里最大的 post_time（epoch ms）或 occurred_at（ISO UTC），没有则返回 0。 */
    private fun latestCapturedEventMillis(items: JSONArray): Long {
        var maxMs = 0L
        for (i in 0 until items.length()) {
            val obj = items.optJSONObject(i) ?: continue
            val postTime = obj.optLong("post_time", 0L)
            if (postTime > maxMs) maxMs = postTime
            val occurredAt = obj.optString("occurred_at", "")
            if (occurredAt.isNotEmpty()) {
                val parsed = parseIsoUtcMillis(occurredAt)
                if (parsed > maxMs) maxMs = parsed
            }
        }
        return maxMs
    }

    private fun parseIsoUtcMillis(raw: String): Long {
        return try {
            val sdf = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
            sdf.timeZone = TimeZone.getTimeZone("UTC")
            sdf.isLenient = false
            sdf.parse(raw)?.time ?: 0L
        } catch (_: Exception) {
            0L
        }
    }

    /**
     * 自动记账健康检查：返回 JSON 字符串。
     * - 通知使用权 / 电池优化白名单：实时读取系统状态；
     * - 自启动：无标准 API，固定 "unknown"（附带 manufacturer 供界面展示厂商指引）；
     * - last_event_at：epoch ms 或 null。只读 Listener 的 queue_json / review_queue_json（同一把锁），
     *   取条目里最大的 post_time / occurred_at；因确认入账后条目会被删除，再把观测到的最大值记到
     *   MainActivity 自己的 prefs（lifeos_capture_health / last_event_at_ms）作为单调水位，不写 Listener 的文件；
     * - pending_payment_count / pending_review_count：待确认 / 待人工核对条数。
     */
    private fun getCaptureHealth(): String {
        var queueCount = 0
        var reviewCount = 0
        var latestEventMs = 0L
        try {
            val queue = CaptureSharedStore.readArray(this, CaptureSharedStore.FILE_QUEUE)
            val review = CaptureSharedStore.readArray(this, CaptureSharedStore.FILE_REVIEW)
            queueCount = queue.length()
            reviewCount = review.length()
            latestEventMs = maxOf(latestCapturedEventMillis(queue), latestCapturedEventMillis(review))
        } catch (_: Exception) {
        }
        var lastEventAtMs = latestEventMs
        var listenerConnected = false
        var lastHeartbeatAtMs = 0L
        var outageStart = 0L
        var outageEnd = 0L
        var outageAcked = true
        var recentDiag = "[]"
        try {
            val health = CaptureSharedStore.readHealth(this)
            val watermark = health.optLong(PaymentNotificationListener.HEALTH_KEY_LAST_EVENT_AT, 0L)
            if (watermark > lastEventAtMs) lastEventAtMs = watermark
            if (latestEventMs > watermark) {
                CaptureSharedStore.updateHealth(this) { obj ->
                    obj.put(PaymentNotificationListener.HEALTH_KEY_LAST_EVENT_AT, latestEventMs)
                }
            }
            listenerConnected = health.optBoolean(PaymentNotificationListener.HEALTH_KEY_LISTENER_CONNECTED, false)
            lastHeartbeatAtMs = health.optLong(PaymentNotificationListener.HEALTH_KEY_LAST_HEARTBEAT_AT, 0L)
            outageStart = health.optLong(PaymentNotificationListener.HEALTH_KEY_OUTAGE_START_MS, 0L)
            outageEnd = health.optLong(PaymentNotificationListener.HEALTH_KEY_OUTAGE_END_MS, 0L)
            outageAcked = health.optBoolean(PaymentNotificationListener.HEALTH_KEY_OUTAGE_ACKED, true)
            recentDiag = health.optString(PaymentNotificationListener.HEALTH_KEY_RECENT_DIAG, "[]")
        } catch (_: Exception) {
        }
        val notificationAccess = try {
            hasNotificationPermission()
        } catch (_: Exception) {
            false
        }
        if (notificationAccess && !listenerConnected) {
            PaymentNotificationListener.ensureBound(this)
        }
        return try {
            JSONObject().apply {
                put("notification_access", notificationAccess)
                put("listener_connected", listenerConnected)
                if (lastHeartbeatAtMs > 0L) put("last_heartbeat_at", lastHeartbeatAtMs) else put("last_heartbeat_at", JSONObject.NULL)
                put("battery_optimization_ignored", isIgnoringBatteryOptimizations())
                put("battery_optimization_supported", Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
                put("autostart_settings_available", "unknown")
                put("manufacturer", Build.MANUFACTURER ?: "")
                if (lastEventAtMs > 0L) put("last_event_at", lastEventAtMs) else put("last_event_at", JSONObject.NULL)
                put("pending_payment_count", queueCount)
                put("pending_review_count", reviewCount)
                if (outageStart > 0L && outageEnd > outageStart) {
                    put("outage_start_at", outageStart)
                    put("outage_end_at", outageEnd)
                    put("outage_acked", outageAcked)
                }
                put("recent_diag", recentDiag)
            }.toString()
        } catch (_: Exception) {
            "{}"
        }
    }

    private fun getYesterdayScreenStats(): Map<String, Any> {
        val cal = Calendar.getInstance()
        cal.set(Calendar.HOUR_OF_DAY, 0)
        cal.set(Calendar.MINUTE, 0)
        cal.set(Calendar.SECOND, 0)
        cal.set(Calendar.MILLISECOND, 0)
        val endMs = cal.timeInMillis
        cal.add(Calendar.DAY_OF_YEAR, -1)
        val startMs = cal.timeInMillis

        val dateStr = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(cal.time)
        val usm = getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
        val stats = usm.queryUsageStats(UsageStatsManager.INTERVAL_DAILY, startMs, endMs) ?: emptyList()

        val totalsByPkg = mutableMapOf<String, Long>()
        for (s in stats) {
            if (s.totalTimeInForeground > 0) {
                totalsByPkg[s.packageName] = (totalsByPkg[s.packageName] ?: 0L) + s.totalTimeInForeground
            }
        }

        val totalMs = totalsByPkg.values.sum()
        val totalMin = (totalMs / 60000L).toInt()

        val topApps = JSONArray()
        totalsByPkg.entries
            .sortedByDescending { it.value }
            .take(5)
            .forEach { (pkg, ms) ->
                val label = try {
                    val info = packageManager.getApplicationInfo(pkg, 0)
                    packageManager.getApplicationLabel(info).toString()
                } catch (_: Exception) {
                    pkg
                }
                topApps.put(JSONObject().apply {
                    put("app", label)
                    put("package", pkg)
                    put("minutes", (ms / 60000L).toInt())
                })
            }

        return mapOf(
            "metric_date" to dateStr,
            "screen_time_min" to totalMin,
            "top_apps_json" to topApps.toString()
        )
    }

    private fun drainPendingPayments(): String {
        return CaptureSharedStore.readArrayRaw(this, CaptureSharedStore.FILE_QUEUE)
    }

    /** 从跨进程待确认队列 queue.json 中按 dedup_hash 移除。 */
    private fun ackPaymentItem(dedupHash: String?) {
        CaptureSharedStore.updateArray(this, CaptureSharedStore.FILE_QUEUE) { items ->
            var changed = false
            for (i in items.length() - 1 downTo 0) {
                if (items.optJSONObject(i)?.optString("dedup_hash") == dedupHash) {
                    items.remove(i)
                    changed = true
                }
            }
            changed
        }
    }

    /** 人工核对队列：从跨进程共享文件只读。 */
    private fun drainPendingPaymentReviews(): String {
        return CaptureSharedStore.readArrayRaw(this, CaptureSharedStore.FILE_REVIEW)
    }

    /** 从跨进程人工核对队列 review_queue.json 中按 review_id 移除并原子写回。 */
    private fun ackPaymentReviewItem(reviewId: String) {
        CaptureSharedStore.updateArray(this, CaptureSharedStore.FILE_REVIEW) { items ->
            var changed = false
            for (i in items.length() - 1 downTo 0) {
                if (items.optJSONObject(i)?.optString("review_id") == reviewId) {
                    items.remove(i)
                    changed = true
                }
            }
            changed
        }
    }

    /** 提醒事件审计（ReminderReceiver 写入）：只读，不清空；由 Dart 展示未送达/未确认提醒。 */
    private fun drainReminderEvents(): String {
        // 事件存放在 ReminderReceiver 自己的 prefs 文件里，不是 lifeos_pending_tx。
        val eventPrefs = getSharedPreferences(ReminderReceiver.EVENTS_PREFS_NAME, Context.MODE_PRIVATE)
        val raw = eventPrefs.getString(ReminderReceiver.KEY_EVENTS, "[]") ?: "[]"
        return raw
    }

    private fun readJsonArray(raw: String?): JSONArray = try {
        JSONArray(raw ?: "[]")
    } catch (_: Exception) {
        JSONArray()
    }

    companion object {
        /** 串行化 lifeos_pending_tx 两个队列的读-改-写（ackPayment / ackPaymentReview / drain）。 */
        private val PENDING_TX_LOCK = Any()
        private const val LOCATION_CHANNEL = "com.lifeos.lifeos_app/location"
        private const val REQ_LOCATION_PERMISSIONS = 414
        /** 选择账单文本文件（ACTION_OPEN_DOCUMENT）的 requestCode，与定位权限 414 区分。 */
        private const val REQ_PICK_TEXT_FILE = 416
        /** 相册 EXIF 回填申请 ACCESS_MEDIA_LOCATION 的 requestCode。 */
        private const val REQ_MEDIA_LOCATION_PERMISSIONS = 418
        private const val REQ_RECORD_AUDIO_PERMISSION = 419
        /** 单个账单文本文件的大小上限（2MB），超过直接报错不读入内存。 */
        private const val MAX_IMPORT_BYTES = 2 * 1024 * 1024
        /** 单个定位源的最长等待时间；超时后回退下一个定位源。 */
        private const val PROVIDER_TIMEOUT_MS = 10_000L
        /** 反向地理编码最长等待时间；超时先回传坐标并把地名降级为「当前位置」。 */
        private const val GEOCODE_TIMEOUT_MS = 5_000L
        /** 旧系统上 lastKnownLocation 视为「足够新」的最大年龄。 */
        private const val MAX_LAST_KNOWN_AGE_MS = 10 * 60 * 1000L
        private const val MSG_UNAVAILABLE = "当前位置暂时拿不到，请到开阔处或开启系统定位后重试"
        /** 自动记账健康检查的本地水位（只存最近一次观测到的支付通知时间，不存通知内容）。 */
        private const val CAPTURE_HEALTH_PREFS_NAME = "lifeos_capture_health"
        private const val CAPTURE_HEALTH_KEY_LAST_EVENT_AT = "last_event_at_ms"
        /** 分享草稿持久队列（独立文件，不随 Flutter 账号分区变化；归属由 Dart 侧确认身份决定）。 */
        private const val SHARE_DRAFT_PREFS_NAME = "lifeos_share_drafts"
        private const val SHARE_DRAFT_PREFS_KEY = "drafts_v1"
        private const val STATE_SHARE_INTENT_KEY = "lifeos_handled_share_intent"
        /** 最多保留的待处理分享条数；超出丢弃最旧的，避免异常情况下无限增长。 */
        private const val MAX_SHARE_DRAFTS = 20
    }

    /** 一次定位请求的状态；completed 保证 MethodChannel.Result 只回一次，attemptId 丢弃迟到的旧回调。 */
    private class LocationAttempt(val result: MethodChannel.Result) {
        val completed = AtomicBoolean(false)
        var attemptId: Int = 0
        var timeoutRunnable: Runnable? = null
        var cancelSignal: CancellationSignal? = null
        var listener: LocationListener? = null
    }
}
