package com.lifeos.lifeos_app

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile

/**
 * 跨进程安全的支付捕获共享存储（主进程 MainActivity <-> 独立轻进程 :capture 共享）。
 *
 * Android 的 SharedPreferences 不支持多进程并发读写（内存缓存不同步）；本类使用
 * `filesDir/capture_ipc/` 下的独立 JSON 文件 + OS 级 `FileChannel.lock()` + `.tmp` 原子替换，
 * 保证两个进程之间 100% 强一致、无缓存陈旧、不损坏文件，并自动平滑迁移旧版 SharedPreferences 数据。
 */
object CaptureSharedStore {
    private const val DIR_NAME = "capture_ipc"
    private const val LOCK_FILE = ".ipc.lock"

    const val FILE_QUEUE = "queue.json"
    const val FILE_REVIEW = "review_queue.json"
    const val FILE_EVENTS = "payment_events.json"
    const val FILE_SEEN = "seen_fingerprints.json"
    const val FILE_HEALTH = "health.json"
    const val FILE_CONFIG = "config.json"

    private val IN_PROCESS_LOCK = Any()

    @Volatile
    private var migrated = false

    private fun dir(context: Context): File {
        val d = File(context.applicationContext.filesDir, DIR_NAME)
        if (!d.exists()) d.mkdirs()
        return d
    }

    private fun <T> withFileLock(context: Context, block: (File) -> T): T {
        synchronized(IN_PROCESS_LOCK) {
            val d = dir(context)
            val lockFile = File(d, LOCK_FILE)
            RandomAccessFile(lockFile, "rw").use { raf ->
                raf.channel.lock().use {
                    return block(d)
                }
            }
        }
    }

    private fun readTextUnlocked(file: File, defaultText: String): String {
        if (!file.exists()) return defaultText
        return try {
            file.readText(Charsets.UTF_8).ifBlank { defaultText }
        } catch (_: Exception) {
            defaultText
        }
    }

    private fun writeTextAtomicUnlocked(file: File, text: String) {
        val tmp = File(file.parentFile, "${file.name}.tmp")
        tmp.writeText(text, Charsets.UTF_8)
        if (!tmp.renameTo(file)) {
            file.writeText(text, Charsets.UTF_8)
            tmp.delete()
        }
    }

    /** 首次升级从旧 SharedPreferences 一次性平滑迁移数据，确保老队列与健康水位不丢失。 */
    fun ensureMigrated(context: Context) {
        if (migrated) return
        try {
            withFileLock(context) { d ->
                val marker = File(d, ".migrated_v1")
                if (marker.exists()) {
                    migrated = true
                    return@withFileLock
                }
                val app = context.applicationContext
                val legacyTx = app.getSharedPreferences(PaymentNotificationListener.PREFS_NAME, Context.MODE_PRIVATE)
                val qFile = File(d, FILE_QUEUE)
                if (!qFile.exists()) {
                    val raw = legacyTx.getString(PaymentNotificationListener.KEY_QUEUE, null)
                    if (!raw.isNullOrBlank()) writeTextAtomicUnlocked(qFile, raw)
                }
                val rFile = File(d, FILE_REVIEW)
                if (!rFile.exists()) {
                    val raw = legacyTx.getString(PaymentNotificationListener.KEY_REVIEW, null)
                    if (!raw.isNullOrBlank()) writeTextAtomicUnlocked(rFile, raw)
                }
                val eFile = File(d, FILE_EVENTS)
                if (!eFile.exists()) {
                    val raw = legacyTx.getString(PaymentNotificationListener.KEY_EVENTS, null)
                    if (!raw.isNullOrBlank()) writeTextAtomicUnlocked(eFile, raw)
                }
                val sFile = File(d, FILE_SEEN)
                if (!sFile.exists()) {
                    val raw = legacyTx.getString(PaymentNotificationListener.KEY_SEEN_FINGERPRINTS, null)
                    if (!raw.isNullOrBlank()) writeTextAtomicUnlocked(sFile, raw)
                }
                val hFile = File(d, FILE_HEALTH)
                if (!hFile.exists()) {
                    val legacyHealth = app.getSharedPreferences(PaymentNotificationListener.HEALTH_PREFS_NAME, Context.MODE_PRIVATE)
                    val obj = JSONObject().apply {
                        put(PaymentNotificationListener.HEALTH_KEY_LAST_EVENT_AT, legacyHealth.getLong(PaymentNotificationListener.HEALTH_KEY_LAST_EVENT_AT, 0L))
                        put(PaymentNotificationListener.HEALTH_KEY_LISTENER_CONNECTED, legacyHealth.getBoolean(PaymentNotificationListener.HEALTH_KEY_LISTENER_CONNECTED, false))
                        put(PaymentNotificationListener.HEALTH_KEY_LAST_HEARTBEAT_AT, legacyHealth.getLong(PaymentNotificationListener.HEALTH_KEY_LAST_HEARTBEAT_AT, 0L))
                        put(PaymentNotificationListener.HEALTH_KEY_OUTAGE_START_MS, legacyHealth.getLong(PaymentNotificationListener.HEALTH_KEY_OUTAGE_START_MS, 0L))
                        put(PaymentNotificationListener.HEALTH_KEY_OUTAGE_END_MS, legacyHealth.getLong(PaymentNotificationListener.HEALTH_KEY_OUTAGE_END_MS, 0L))
                        put(PaymentNotificationListener.HEALTH_KEY_OUTAGE_ACKED, legacyHealth.getBoolean(PaymentNotificationListener.HEALTH_KEY_OUTAGE_ACKED, true))
                        put(PaymentNotificationListener.HEALTH_KEY_RECENT_DIAG, legacyHealth.getString(PaymentNotificationListener.HEALTH_KEY_RECENT_DIAG, "[]") ?: "[]")
                    }
                    writeTextAtomicUnlocked(hFile, obj.toString())
                }
                writeTextAtomicUnlocked(marker, "1")
                migrated = true
            }
        } catch (_: Exception) {
        }
    }

    fun readArrayRaw(context: Context, fileName: String): String {
        ensureMigrated(context)
        return try {
            withFileLock(context) { d ->
                readTextUnlocked(File(d, fileName), "[]")
            }
        } catch (_: Exception) {
            "[]"
        }
    }

    fun readArray(context: Context, fileName: String): JSONArray = try {
        JSONArray(readArrayRaw(context, fileName))
    } catch (_: Exception) {
        JSONArray()
    }

    fun updateArray(context: Context, fileName: String, mutate: (JSONArray) -> Boolean) {
        ensureMigrated(context)
        try {
            withFileLock(context) { d ->
                val f = File(d, fileName)
                val arr = try {
                    JSONArray(readTextUnlocked(f, "[]"))
                } catch (_: Exception) {
                    JSONArray()
                }
                if (mutate(arr)) {
                    writeTextAtomicUnlocked(f, arr.toString())
                }
            }
        } catch (_: Exception) {
        }
    }

    /** 原子完成：查重持久化指纹库 + 查重目标队列 + 写入新条目 + 记录新指纹。 */
    fun enqueueWithSeenDedup(
        context: Context,
        queueFile: String,
        item: JSONObject,
        cap: Int,
        maxSeen: Int,
    ): Boolean {
        ensureMigrated(context)
        return try {
            withFileLock(context) { d ->
                val hash = item.optString("dedup_hash")
                val seenKey = "$queueFile|$hash"
                val seenFile = File(d, FILE_SEEN)
                val seenArr = try {
                    JSONArray(readTextUnlocked(seenFile, "[]"))
                } catch (_: Exception) {
                    JSONArray()
                }
                if (hash.isNotEmpty()) {
                    for (i in 0 until seenArr.length()) {
                        if (seenArr.optString(i) == seenKey) return@withFileLock false
                    }
                }
                val qFile = File(d, queueFile)
                val arr = try {
                    JSONArray(readTextUnlocked(qFile, "[]"))
                } catch (_: Exception) {
                    JSONArray()
                }
                for (i in 0 until arr.length()) {
                    if (arr.optJSONObject(i)?.optString("dedup_hash") == hash) return@withFileLock false
                }
                if (cap > 0) while (arr.length() >= cap) arr.remove(0)
                arr.put(item)
                if (hash.isNotEmpty()) {
                    while (seenArr.length() >= maxSeen) seenArr.remove(0)
                    seenArr.put(seenKey)
                    writeTextAtomicUnlocked(seenFile, seenArr.toString())
                }
                writeTextAtomicUnlocked(qFile, arr.toString())
                true
            }
        } catch (_: Exception) {
            false
        }
    }

    fun readHealth(context: Context): JSONObject {
        ensureMigrated(context)
        return try {
            withFileLock(context) { d ->
                JSONObject(readTextUnlocked(File(d, FILE_HEALTH), "{}"))
            }
        } catch (_: Exception) {
            JSONObject()
        }
    }

    fun updateHealth(context: Context, mutate: (JSONObject) -> Unit) {
        ensureMigrated(context)
        try {
            withFileLock(context) { d ->
                val f = File(d, FILE_HEALTH)
                val obj = try {
                    JSONObject(readTextUnlocked(f, "{}"))
                } catch (_: Exception) {
                    JSONObject()
                }
                mutate(obj)
                writeTextAtomicUnlocked(f, obj.toString())
            }
        } catch (_: Exception) {
        }
    }

    /** 主进程镜像服务器地址与 API Key 到共享文件，供 :capture 轻进程上传支付事件使用。 */
    fun saveServerConfig(context: Context, baseUrl: String, apiKey: String) {
        try {
            withFileLock(context) { d ->
                val obj = JSONObject().apply {
                    put("server_url", baseUrl.trim().trimEnd('/'))
                    put("api_key", apiKey.trim())
                }
                writeTextAtomicUnlocked(File(d, FILE_CONFIG), obj.toString())
            }
        } catch (_: Exception) {
        }
    }

    fun readServerConfig(context: Context): Pair<String, String> {
        return try {
            withFileLock(context) { d ->
                val obj = JSONObject(readTextUnlocked(File(d, FILE_CONFIG), "{}"))
                Pair(obj.optString("server_url", "").trim().trimEnd('/'), obj.optString("api_key", "").trim())
            }
        } catch (_: Exception) {
            Pair("", "")
        }
    }
}
