package com.lifeos.lifeos_app

import android.app.AlarmManager
import android.app.Notification
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 支付通知监听服务（LifeOS v1.6 A.1 支付场景全覆盖）。
 *
 * 解析规则全部在纯 Kotlin 的 [PaymentParser] 中（可独立 JVM 验证）；本服务只负责：
 * 1. 读取通知各文本字段与通知标识（key/id/tag/postTime）；
 * 2. 调用 [PaymentParser.parse]；非支付 / 失败 / 取消 / 待支付 直接忽略；
 * 3. 按解析结果分流（**绝不重复记账**）：
 *    - 可直接入账的事件（payment / transfer / auto_debit / refund，且金额确定 `writesTransaction=true`）：
 *      写入旧的待确认队列 `queue_json`（字段向后兼容，另附 v1.6 结构化字段 kind / counterparty / transaction_no /
 *      related_txn_no / needs_amount / exclude_from_ledger / rule_version，新版 Dart 可原样透传到 transactions）；
 *      其中 kind=transfer 的确定转账**额外**写入 `payment_events_json`（`auto_imported=true`、`status=pending`、
 *      脱敏 `raw_summary`）并尽力上传服务端，仅作事件留痕，不改事务去重键（Dart 事务去重仍为 `memberId|rawHash`）；
 *    - 必须只写事件、不计收支的事件（红包待补金额 needs_amount=true、内部划转 internal_move）：
 *      写入 v1.6 新队列 `payment_events_json`（**不进** `queue_json`，旧版 Dart 不会把它们误记成消费或丢弃），
 *      并在后台线程尽力上传到服务端 `POST /api/payment-events`（服务端按 owner 去重；成功即出队，失败留待下次重试）；
 *    - 需人工核对的通知（解析失败但含金额/转账特征、方向无法判定 needsReview、转账缺金额 needsAmount）：
 *      写入 `review_queue_json`（按 `dedup_hash` 去重，上限 200），**不进** `queue_json` / `payment_events_json`，
 *      由 Dart 经 MainActivity `drainPendingPaymentReviews` / `ackPaymentReview(review_id)` 展示与确认，
 *      绝不自动记一笔猜测方向或缺失金额的分录；
 * 4. 隐私：只在本地解析金额/方向/时间/商户；**不保存、不上传通知原文**（raw_text 不上传，仅发结构化字段）；
 *    `raw_summary` 为脱敏摘要（长数字串 >= 8 位替换为 ****后4位，截断 <= 200 字符），标题脱敏截断 <= 60；
 *    服务端地址与 API Key 读取 Flutter shared_preferences（`flutter.server_url` / `flutter.api_key`），未配置时仅本地暂存。
 *
 * 去重键（与旧版语义一致并兼容 v1.6）：
 * - dedup_hash = sha256(PaymentParser.dedupSource(...) + "|" + notificationKeyHash)；
 *   有交易号时 dedupSource = serial|包名|kind|交易号（同一交易号重发只留一条）；
 *   无交易号时含金额/方向/对方/分钟桶，再叠加通知身份（key/id/tag）与文本版本，避免同分钟同额两笔被误合并。
 * - `payment_events_json` 与服务端 `dedup_key` 使用同一 dedup_hash，重传幂等。
 *
 * 队列键（与 MainActivity 的 drain/ack/capture-health 契约保持一致）：
 * - `queue_json`：待确认队列（旧版 Dart `drainPendingPayments` + `ackPayment(dedup_hash)` 读取/删除）；
 * - `review_queue_json`：人工核对队列（Dart 经 `drainPendingPaymentReviews` 读取、`ackPaymentReview(review_id)` 确认删除；
 *   条目含 `review_id/dedup_hash/kind/reason/package_name/channel/title/raw_summary/amount_cents/direction/type/
 *   occurred_at/post_time/rule_version`，见 [PaymentReviewQueue]）；
 * - `payment_events_json`：v1.6 新增，只由本服务写；条目以 `dedup_hash` 去重，超上限淘汰最旧项。
 */
class PaymentNotificationListener : NotificationListenerService() {

    companion object {
        const val PREFS_NAME = "lifeos_pending_tx"
        const val KEY_QUEUE = "queue_json"
        /** v2.5.11：持久化已处理通知指纹（最近 500 条），防止每次更新 App 重连扫通知栏重复识别已确认/已忽略的旧通知。 */
        const val KEY_SEEN_FINGERPRINTS = "seen_fingerprints_json"
        private const val MAX_SEEN_FINGERPRINTS = 500

        /** 人工核对队列（MainActivity `drainPendingPaymentReviews` / `ackPaymentReviewItem(review_id)` 读取/删除）。 */
        const val KEY_REVIEW = "review_queue_json"
        const val MAX_REVIEW_ITEMS = PaymentReviewQueue.MAX_REVIEW_ITEMS

        /** v1.6 支付事件队列（红包待补金额 / 内部划转）：独立于 queue_json，旧版 Dart 不会读取。 */
        const val KEY_EVENTS = "payment_events_json"
        const val MAX_EVENT_ITEMS = 200

        const val CHANNEL_WECHAT = "wechat"
        const val CHANNEL_ALIPAY = "alipay"
        const val CHANNEL_BANK_APP = "bank_app"
        const val CHANNEL_SMS = "sms"
        const val SOURCE_NOTIFICATION = "notification"

        /** 微信 / 支付宝：全量解析规则（方向必须明确）。 */
        private val PAYMENT_PACKAGES = setOf(
            "com.tencent.mm",
            "com.eg.android.AlipayGphone",
            "com.alipay.android.app",
            "hk.alipay.wallet",
        )

        /** 系统短信：沿用银行短信规则，且必须含银行特征词+明确收支方向+唯一金额才入账。 */
        private val SMS_PACKAGES = setOf(
            "com.android.mms",
            "com.android.Messaging",
            "com.google.android.apps.messaging",
            "com.samsung.android.messaging",
            "com.huawei.message",
            "com.coloros.mms",
            "com.oneplus.mms",
            "com.vivo.mms",
            "com.oppo.mms",
            "com.sonyericsson.conversations",
            "com.hihonor.mms",
            "com.hihonor.message",
        )

        /** 银行 App：与短信同一套额外闸门（银行特征词）。 */
        private val BANK_PACKAGES = setOf(
            "com.icbc",
            "com.chinamworld.main",
            "com.chinamworld.bocmbci",
            "com.android.bankabc",
            "com.bankcomm.Bankcomm",
            "com.cmbchina.ccd.pluto.cmbActivity",
            "com.ecitic.bank.mobile",
            "com.psbc.mobilebank",
            "com.cebbank.mobile.cemb",
            "com.spdb.mobilebank.per",
            "com.cib.cibmb",
            "com.cgbchina.xpt",
            "com.pingan.paces.ccms",
            "com.cmbc.cc.mbank",
            "com.unionpay",
            "com.hxb.mobile.client",
            "com.bankofbeijing.mobilebank",
            "cn.com.shbank.mper",
        )

        /** 银行短信 / 银行 App 的额外闸门：必须出现银行/账户/交易特征词，避免普通短信里的数字被误记。 */
        private val BANK_CONTEXT_RE = Regex(
            "银行|储蓄卡|信用卡|借记卡|账户|尾号|余额|消费|支出|入账|到账|扣款|代扣|还款|交易|转出|转入|转账|汇款|汇出|汇入|动账|活期|卡号|网银|银联|支取|退款|收入"
        )

        /** 通知身份哈希（包名 + key + id + tag；不含时间）。 */
        private const val TEXT_HASH_VERSION = "v2"

        /** 支付事件队列（KEY_EVENTS）读-改-写互斥；与 MainActivity.PENDING_TX_LOCK 相互独立（键不同，不会踩踏）。 */
        private val EVENT_QUEUE_LOCK = Any()

        /** 上传线程单飞标记：避免多条通知并发重复上传同一批事件。 */
        private val uploadInFlight = AtomicBoolean(false)

        /** 自动记账健康水位与心跳存储（与 MainActivity 共享同一 prefs，确保捕获即更新）。 */
        const val HEALTH_PREFS_NAME = "lifeos_capture_health"
        const val HEALTH_KEY_LAST_EVENT_AT = "last_event_at_ms"
        const val HEALTH_KEY_LISTENER_CONNECTED = "listener_connected"
        const val HEALTH_KEY_LAST_HEARTBEAT_AT = "last_heartbeat_at_ms"
        const val HEALTH_KEY_RECENT_DIAG = "recent_diag_json"
        /** v2.5.9：记录服务中断时段（过夜被杀/断连 >= 2 小时），打开 App 时明确提示用户核对补录 */
        const val HEALTH_KEY_OUTAGE_START_MS = "outage_start_ms"
        const val HEALTH_KEY_OUTAGE_END_MS = "outage_end_ms"
        const val HEALTH_KEY_OUTAGE_ACKED = "outage_acked"
        private const val OUTAGE_MIN_GAP_MS = 2L * 3600L * 1000L
        private const val MAX_DIAG_ITEMS = 20

        /** v2.5.12：跨进程触发 :capture 轻进程扫描通知栏现存支付通知的定向内部广播。 */
        const val ACTION_SCAN_ACTIVE_NOTIFICATIONS = "com.lifeos.lifeos_app.ACTION_SCAN_ACTIVE_NOTIFICATIONS"

        @Volatile
        private var activeInstance: PaymentNotificationListener? = null

        /** 主动扫描通知栏中尚未划掉的现存支付通知（同进程直接扫，跨进程通过内部广播唤醒 :capture 进程扫）。 */
        fun scanActiveNotificationsNow(context: Context? = null): Int {
            val svc = activeInstance
            if (svc != null) return svc.scanActiveNotificationsInternal()
            if (context != null) {
                try {
                    val intent = Intent(ACTION_SCAN_ACTIVE_NOTIFICATIONS).setPackage(context.packageName)
                    context.applicationContext.sendBroadcast(intent)
                } catch (_: Exception) {
                }
            }
            return 0
        }

        /** 标记最近一次中断提示已核对，关闭记账页补录横幅。 */
        fun ackCaptureOutage(context: Context) {
            CaptureSharedStore.updateHealth(context) { obj ->
                obj.put(HEALTH_KEY_OUTAGE_ACKED, true)
            }
        }

        /** 用于测试或系统检测到异常中断时写入中断时段。 */
        fun recordOutageIfNeeded(context: Context, prevHeartbeatMs: Long, nowMs: Long) {
            if (prevHeartbeatMs <= 0L) return
            val gap = nowMs - prevHeartbeatMs
            if (gap < OUTAGE_MIN_GAP_MS) return
            CaptureSharedStore.updateHealth(context) { obj ->
                obj.put(HEALTH_KEY_OUTAGE_START_MS, prevHeartbeatMs)
                obj.put(HEALTH_KEY_OUTAGE_END_MS, nowMs)
                obj.put(HEALTH_KEY_OUTAGE_ACKED, false)
            }
        }

        /** 记录最近 20 条支付通道通知的脱敏诊断摘要（绝不存敏感原文，便于排查漏记原因）。 */
        fun recordCaptureDiag(context: Context, pkg: String, channel: String, outcome: String, summary: String) {
            CaptureSharedStore.updateHealth(context) { obj ->
                val arr = try {
                    JSONArray(obj.optString(HEALTH_KEY_RECENT_DIAG, "[]"))
                } catch (_: Exception) {
                    JSONArray()
                }
                val item = JSONObject().apply {
                    put("ts", System.currentTimeMillis())
                    put("pkg", pkg)
                    put("channel", channel)
                    put("outcome", outcome)
                    put("summary", PaymentReviewQueue.sanitizeSummary(summary).take(60))
                }
                arr.put(item)
                while (arr.length() > MAX_DIAG_ITEMS) arr.remove(0)
                obj.put(HEALTH_KEY_RECENT_DIAG, arr.toString())
            }
        }
        private const val WATCHDOG_INTERVAL_MS = 2 * 60 * 60 * 1000L
        private const val WATCHDOG_STALE_MS = 3 * 60 * 60 * 1000L
        private const val WATCHDOG_REQ_CODE = 417
        private const val KEEP_ALIVE_CHANNEL = "lifeos_capture_keepalive"
        private const val KEEP_ALIVE_NOTIFICATION_ID = 41901

        fun recordCaptureEvent(context: Context, eventMs: Long) {
            val now = System.currentTimeMillis()
            val effective = if (eventMs > 0L) eventMs else now
            CaptureSharedStore.updateHealth(context) { obj ->
                val prev = obj.optLong(HEALTH_KEY_LAST_EVENT_AT, 0L)
                if (effective > prev) obj.put(HEALTH_KEY_LAST_EVENT_AT, effective)
                obj.put(HEALTH_KEY_LAST_HEARTBEAT_AT, now)
            }
        }

        fun updateHeartbeat(context: Context, connected: Boolean, isReconnect: Boolean = false) {
            val now = System.currentTimeMillis()
            CaptureSharedStore.updateHealth(context) { obj ->
                val wasConnected = obj.optBoolean(HEALTH_KEY_LISTENER_CONNECTED, false)
                val prevBeat = obj.optLong(HEALTH_KEY_LAST_HEARTBEAT_AT, 0L)
                // 仅在真实断连恢复或服务重建重连（onListenerConnected）时判定中断，
                // 避免服务一直存活但 2 小时内未收到通知导致误报中断。
                if (connected && prevBeat > 0L && (!wasConnected || isReconnect) && (now - prevBeat) >= OUTAGE_MIN_GAP_MS) {
                    obj.put(HEALTH_KEY_OUTAGE_START_MS, prevBeat)
                    obj.put(HEALTH_KEY_OUTAGE_END_MS, now)
                    obj.put(HEALTH_KEY_OUTAGE_ACKED, false)
                }
                obj.put(HEALTH_KEY_LISTENER_CONNECTED, connected)
                obj.put(HEALTH_KEY_LAST_HEARTBEAT_AT, now)
            }
        }

        fun hasNotificationAccess(context: Context): Boolean {
            return try {
                val flat = Settings.Secure.getString(context.contentResolver, "enabled_notification_listeners") ?: ""
                flat.split(':').any { it.startsWith("${context.packageName}/") }
            } catch (_: Exception) {
                false
            }
        }

        /** 看门狗：已授权但未连接或心跳超时时主动触发 requestRebind 拉起监听服务；若服务仍存活则续期心跳。 */
        fun ensureBound(context: Context, force: Boolean = false): Boolean {
            val app = context.applicationContext
            if (!hasNotificationAccess(app)) return false
            if (!force && activeInstance != null) {
                updateHeartbeat(app, connected = true, isReconnect = false)
                return true
            }
            val health = CaptureSharedStore.readHealth(app)
            val connected = health.optBoolean(HEALTH_KEY_LISTENER_CONNECTED, false)
            val lastBeat = health.optLong(HEALTH_KEY_LAST_HEARTBEAT_AT, 0L)
            val stale = !connected || (lastBeat > 0L && System.currentTimeMillis() - lastBeat > WATCHDOG_STALE_MS)
            if (!force && !stale) return true
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    requestRebind(ComponentName(app, PaymentNotificationListener::class.java))
                    true
                } else {
                    false
                }
            } catch (_: Exception) {
                false
            }
        }

        /** 定时巡检闹钟（每 2 小时，非唤醒 RTC）：绝不在夜间息屏时强行唤醒 CPU，只在系统活跃时顺带检查重连。 */
        fun scheduleWatchdog(context: Context) {
            val app = context.applicationContext
            try {
                val alarms = app.getSystemService(AlarmManager::class.java) ?: return
                val intent = Intent(app, ReminderReceiver::class.java).apply {
                    action = ReminderReceiver.ACTION_CAPTURE_WATCHDOG
                }
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                val pending = PendingIntent.getBroadcast(app, WATCHDOG_REQ_CODE, intent, flags)
                alarms.setInexactRepeating(
                    AlarmManager.RTC,
                    System.currentTimeMillis() + WATCHDOG_INTERVAL_MS,
                    WATCHDOG_INTERVAL_MS,
                    pending,
                )
            } catch (_: Exception) {
            }
        }

        internal fun isSupportedPackage(pkg: String): Boolean =
            pkg in PAYMENT_PACKAGES || pkg in SMS_PACKAGES || pkg in BANK_PACKAGES

        internal fun channelOf(pkg: String): String = when {
            pkg == "com.tencent.mm" -> CHANNEL_WECHAT
            pkg == "com.eg.android.AlipayGphone" || pkg == "com.alipay.android.app" -> CHANNEL_ALIPAY
            pkg in SMS_PACKAGES -> CHANNEL_SMS
            else -> CHANNEL_BANK_APP
        }

        internal fun channelLabel(channel: String): String = when (channel) {
            CHANNEL_WECHAT -> "微信支付"
            CHANNEL_ALIPAY -> "支付宝"
            CHANNEL_SMS -> "银行短信"
            CHANNEL_BANK_APP -> "银行"
            else -> "自动记账"
        }
    }

    private var scanReceiver: BroadcastReceiver? = null

    /**
     * 在独立纯原生子进程（:capture，不启动 Flutter 引擎、无任何定时轮询、内存仅 ~10MB）内
     * 挂载静默前台服务，既防止国产 ROM 过夜杀监听，又让主 Flutter 进程退后台彻底休眠省电。
     */
    private fun startSilentForegroundKeepAlive() {
        try {
            val mgr = getSystemService(android.app.NotificationManager::class.java) ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = android.app.NotificationChannel(
                    KEEP_ALIVE_CHANNEL,
                    "自动记账独立轻量守护",
                    android.app.NotificationManager.IMPORTANCE_MIN,
                ).apply {
                    description = "仅保活独立纯原生监听轻进程，不拉起主界面，极低功耗"
                    setShowBadge(false)
                    enableLights(false)
                    enableVibration(false)
                    setSound(null, null)
                }
                mgr.createNotificationChannel(ch)
            }
            val open = PendingIntent.getActivity(
                this,
                419,
                Intent(this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, KEEP_ALIVE_CHANNEL)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }
            val noti = builder
                .setSmallIcon(android.R.drawable.ic_menu_agenda)
                .setContentTitle("LifeOS 轻量记账守护")
                .setContentText("独立轻进程静默监听支付通知")
                .setOngoing(true)
                .setContentIntent(open)
                .build()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    KEEP_ALIVE_NOTIFICATION_ID,
                    noti,
                    android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(KEEP_ALIVE_NOTIFICATION_ID, noti)
            }
        } catch (_: Exception) {
        }
    }

    private fun registerScanReceiver() {
        if (scanReceiver != null) return
        val r = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action == ACTION_SCAN_ACTIVE_NOTIFICATIONS) {
                    scanActiveNotificationsInternal()
                }
            }
        }
        try {
            val filter = IntentFilter(ACTION_SCAN_ACTIVE_NOTIFICATIONS)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(r, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(r, filter)
            }
            scanReceiver = r
        } catch (_: Exception) {
        }
    }

    private fun unregisterScanReceiver() {
        val r = scanReceiver ?: return
        scanReceiver = null
        try {
            unregisterReceiver(r)
        } catch (_: Exception) {
        }
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        activeInstance = this
        CaptureSharedStore.ensureMigrated(applicationContext)
        registerScanReceiver()
        startSilentForegroundKeepAlive()
        updateHeartbeat(applicationContext, connected = true, isReconnect = true)
        scheduleWatchdog(applicationContext)
        // 服务恢复连上后，立刻补扫通知栏里现存未划掉的支付通知
        scanActiveNotificationsInternal()
    }

    override fun onListenerDisconnected() {
        unregisterScanReceiver()
        if (activeInstance === this) activeInstance = null
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        updateHeartbeat(applicationContext, connected = false)
        super.onListenerDisconnected()
        ensureBound(applicationContext, force = true)
    }

    internal fun scanActiveNotificationsInternal(): Int {
        var scanned = 0
        try {
            val list = activeNotifications ?: return 0
            for (sbn in list) {
                if (sbn == null) continue
                val pkg = sbn.packageName ?: continue
                if (!isSupportedPackage(pkg)) continue
                try {
                    handle(sbn)
                    scanned++
                } catch (_: Exception) {
                }
            }
        } catch (_: Exception) {
        }
        return scanned
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        updateHeartbeat(applicationContext, connected = true, isReconnect = false)
        if (sbn == null) return
        try {
            handle(sbn)
        } catch (_: Exception) {
            // 单条通知字段异常不得让监听服务崩溃或影响后续通知。
        }
    }

    private fun handle(sbn: StatusBarNotification) {
        val pkg = sbn.packageName ?: return
        if (!isSupportedPackage(pkg)) return
        val extras = sbn.notification?.extras ?: return

        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        val subText = extras.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString().orEmpty()
        val bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString().orEmpty()
        val summaryText = extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT)?.toString().orEmpty()
        val tickerText = sbn.notification?.tickerText?.toString().orEmpty()
        val lines: List<String> = try {
            extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
                ?.mapNotNull { it?.toString() }
                ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        // 兼容 Android MessagingStyle（微信/银行/短信新版本常把真实文本放在 EXTRA_MESSAGES 中）
        val msgLines: List<String> = try {
            @Suppress("DEPRECATION")
            val rawMsgs = extras.getParcelableArray(Notification.EXTRA_MESSAGES)
            rawMsgs?.mapNotNull { p ->
                val b = p as? android.os.Bundle ?: return@mapNotNull null
                val sender = b.getCharSequence("sender")?.toString().orEmpty().trim()
                val msgText = b.getCharSequence("text")?.toString().orEmpty().trim()
                when {
                    sender.isNotEmpty() && msgText.isNotEmpty() -> "$sender: $msgText"
                    msgText.isNotEmpty() -> msgText
                    else -> null
                }
            } ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        val allParts = listOf(title, text, subText, bigText, summaryText, tickerText) + lines + msgLines
        if (allParts.all { it.isBlank() }) return

        val channel = channelOf(pkg)
        val channelName = channelLabel(channel)

        val postTime = if (sbn.postTime > 0) sbn.postTime else System.currentTimeMillis()
        val seenParts = LinkedHashSet<String>()
        val body = buildString {
            for (part in allParts) {
                val t = part.trim()
                if (t.isNotEmpty() && seenParts.add(t)) {
                    if (isNotEmpty()) append('\n')
                    append(t)
                }
            }
        }
        val occurredAt = isoUtc(postTime)

        // 文本版本：任何展示字段变化都视为新版本（同一通知 key 先显示「支付中」再更新为「支付成功」会得到不同 hash）。
        val textHash = PaymentParser.sha256Hex(
            "$TEXT_HASH_VERSION\n$title\n$text\n$subText\n$bigText\n${lines.joinToString("\n")}\n$summaryText"
        )
        // 通知身份：包名 + notification key + id + tag（不含 postTime：重发时 postTime 可能变化）。
        val notificationKeyHash = PaymentParser.sha256Hex("$pkg|${sbn.key.orEmpty()}|${sbn.id}|${sbn.tag.orEmpty()}")

        // 银行短信 / 银行 App：额外闸门（支付语境 + 银行特征词），避免普通短信被误当消费。
        val bankOrSms = channel == CHANNEL_BANK_APP || channel == CHANNEL_SMS
        var parsed: PaymentParser.Result? = null
        if (!bankOrSms) {
            parsed = PaymentParser.parse(body, channel = channel, sender = title)
        } else {
            val gate = (listOf(title, text, subText, bigText, summaryText) + lines).joinToString(" ")
            val gateOk = PaymentParser.looksLikePayment(title, gate) && BANK_CONTEXT_RE.containsMatchIn(gate)
            // v2.0：通道信息传入 parser：银行/短信必须强交易证据词 + 明确金额；106 服务号无证据直接丢弃
            if (gateOk) parsed = PaymentParser.parse(body, channel = channel, sender = title)
        }

        if (parsed == null) {
            // 解析器判定为非支付 / 待付款 / 交易关闭 / 已取消 / 失败 / 已全额退款：
            // 不静默丢弃——若通知看起来像支付/转账（含金额特征或转账关键词），进入人工核对队列（脱敏摘要）。
            // v2.0：营销广告/服务号无交易证据 → looksReviewable=false，不进待核对也不入账。
            if (PaymentParser.looksReviewable(body, channel = channel, sender = title)) {
                val item = PaymentReviewQueue.buildForUnparsed(
                    packageName = pkg,
                    channel = channel,
                    rawTitle = title,
                    rawBody = body,
                    postTime = postTime,
                    occurredAt = occurredAt,
                    notificationIdentity = notificationKeyHash,
                    textHash = textHash,
                )
                enqueueByDedup(applicationContext, KEY_REVIEW, JSONObject(item.toJson()), cap = MAX_REVIEW_ITEMS)
                recordCaptureDiag(applicationContext, pkg, channel, "review_unparsed", body)
            } else {
                recordCaptureDiag(applicationContext, pkg, channel, "ignored_non_payment", body)
            }
            return
        }

        // 方向无法判定 / 转账缺金额：不进 queue_json（绝不自动记一笔猜测方向或缺失金额的分录），改入人工核对队列。
        if (parsed.needsReview || (parsed.needsAmount && parsed.kind == PaymentParser.KIND_TRANSFER)) {
            val item = PaymentReviewQueue.buildForResult(
                result = parsed,
                packageName = pkg,
                channel = channel,
                rawTitle = title,
                rawBody = body,
                postTime = postTime,
                occurredAt = occurredAt,
                notificationIdentity = notificationKeyHash,
                textHash = textHash,
            )
            enqueueByDedup(applicationContext, KEY_REVIEW, JSONObject(item.toJson()), cap = MAX_REVIEW_ITEMS)
            recordCaptureDiag(applicationContext, pkg, channel, "review_ambiguous", body)
            return
        }

        val minuteBucket = postTime / 60000L
        // 脱敏摘要（标题/正文合并、长数字串打码、<=200 字符），用于事件留痕与人工核对，不保存通知原文。
        val rawSummary = PaymentReviewQueue.sanitizeSummary(body)

        // 去重键：有交易号时按交易号幂等去重；无交易号时采用 5 秒高频桶 + textHash，
        // 避免微信/支付宝高频连刷同金额（复用同一 notification key）在 1 分钟内被误合并。
        val burstBucket = postTime / 5000L
        val dedupBasis = PaymentParser.dedupSource(parsed, pkg, minuteBucket)
        val dedupHash = if (!parsed.serialNo.isNullOrBlank()) {
            PaymentParser.sha256Hex(dedupBasis)
        } else {
            PaymentParser.sha256Hex("$dedupBasis|$notificationKeyHash|$burstBucket|$textHash")
        }
        val eventId = PaymentParser.sha256Hex("$pkg|event|$dedupHash")

        val noteText = buildList {
            if (parsed.kind == PaymentParser.KIND_INTERNAL_MOVE) {
                add("内部划转不计收支（${PaymentParser.RULE_VERSION}）")
            } else if (parsed.kind == PaymentParser.KIND_RED_PACKET && parsed.needsAmount) {
                add("红包待补金额（${PaymentParser.RULE_VERSION}）")
            } else {
                add("$channelName 自动识别（${PaymentParser.RULE_VERSION}）")
            }
            parsed.counterparty?.takeIf { it.isNotBlank() }?.let { add(it) }
        }.joinToString(" · ")

        val event = JSONObject().apply {
            // ---------- 标识与场景 ----------
            put("event_id", eventId)
            put("kind", parsed.kind)
            put("direction", parsed.direction)
            // 旧版 Dart 约定：退款记为 type=refund（它映射成 income + 分类「退款」）；其余为 expense/income。
            put("type", if (parsed.isRefund) "refund" else parsed.type)
            // ---------- 金额 ----------
            if (parsed.needsAmount) {
                put("amount_cents", JSONObject.NULL) // 红包待补金额：绝不猜金额
                put("amount", JSONObject.NULL)
            } else {
                put("amount_cents", parsed.amountCents)
                put("amount", parsed.amountCents / 100.0)
            }
            put("needs_amount", parsed.needsAmount)
            put("exclude_from_ledger", parsed.excludeFromLedger)
            // ---------- 展示 / 入账所需 ----------
            put("status", if (parsed.kind == PaymentParser.KIND_INTERNAL_MOVE) "recorded" else "pending")
            put("category", parsed.category)
            // v2.0：分类置信度、来源与候选分类（低置信度 category 可能为空串，由服务端规则/历史补全）
            put("category_confidence", parsed.categoryConfidence)
            put("category_source", parsed.categorySource)
            put("candidate_categories", JSONArray(parsed.candidateCategories))
            put("note", noteText)
            put("occurred_at", occurredAt)
            // ---------- 兼容字段 ----------
            put("dedup_hash", dedupHash)
            put("needs_review", false)
            // ---------- v1.6 结构化字段 ----------
            put("merchant", parsed.merchant)
            put("counterparty", parsed.counterparty ?: JSONObject.NULL)
            put("transaction_no", parsed.serialNo ?: JSONObject.NULL)
            put("related_txn_no", parsed.relatedTxnNo ?: JSONObject.NULL)
            put("coupon_cents", parsed.couponCents)
            put("red_packet_cents", parsed.redPacketCents)
            put("channel", channel)
            put("source", SOURCE_NOTIFICATION)
            put("package_name", pkg)
            put("rule_version", PaymentParser.RULE_VERSION)
            put("post_time", postTime)
            put("minute_bucket", minuteBucket)
            put("text_hash", textHash)
            put("notification_key_hash", notificationKeyHash)
            // 脱敏摘要（<=200，长数字串已打码）；绝不包含通知原文
            put("raw_summary", rawSummary)
        }

        if (parsed.writesTransaction) {
            if (parsed.kind == PaymentParser.KIND_TRANSFER) {
                // 确定的转账额外写一条 payment_events 事件留痕（auto_imported=true 表示已由 Dart 自动入账，
                // 服务端按 dedup_key 幂等；同一 dedup_hash 与事务侧 dedup 互不冲突），不改变 queue_json 旧行为。
                val trace = JSONObject(event.toString()).apply {
                    put("status", "pending")
                    put("auto_imported", true)
                }
                enqueueByDedup(applicationContext, KEY_EVENTS, trace, cap = MAX_EVENT_ITEMS)
                triggerUpload(applicationContext)
            }
            // 金额确定且可入账：走旧待确认队列（旧版 Dart 自动入账；v1.6 字段随条目携带，供新版 Dart 透传 kind/counterparty）。
            enqueueByDedup(applicationContext, KEY_QUEUE, event, cap = 0)
            recordCaptureDiag(applicationContext, pkg, channel, "queued_tx:${parsed.amountCents}", body)
        } else {
            // 红包待补金额 / 内部划转：只入 v1.6 事件队列，绝不写旧 transactions 队列（不计收支、不重复记）。
            enqueueByDedup(applicationContext, KEY_EVENTS, event, cap = MAX_EVENT_ITEMS)
            triggerUpload(applicationContext)
            recordCaptureDiag(applicationContext, pkg, channel, "event:${parsed.kind}", body)
        }
    }

    private fun fileForKey(key: String): String = when (key) {
        KEY_QUEUE -> CaptureSharedStore.FILE_QUEUE
        KEY_REVIEW -> CaptureSharedStore.FILE_REVIEW
        KEY_EVENTS -> CaptureSharedStore.FILE_EVENTS
        else -> CaptureSharedStore.FILE_QUEUE
    }

    /** 按 dedup_hash 去重入队，并检查跨进程持久化指纹库防止更新 App 后重复识别已处理的旧通知。 */
    private fun enqueueByDedup(context: Context, key: String, item: JSONObject, cap: Int) {
        val inserted = CaptureSharedStore.enqueueWithSeenDedup(
            context = context,
            queueFile = fileForKey(key),
            item = item,
            cap = cap,
            maxSeen = MAX_SEEN_FINGERPRINTS,
        )
        if (inserted) {
            val eventMs = item.optLong("post_time", 0L)
            recordCaptureEvent(context, if (eventMs > 0L) eventMs else System.currentTimeMillis())
        }
    }

    private fun readArray(raw: String?): JSONArray = try {
        JSONArray(raw ?: "[]")
    } catch (_: Exception) {
        JSONArray()
    }

    // ---------------------------------------------------------------------
    // 尽力上传 payment_events_json → POST /api/payment-events（后台线程；不阻塞通知回调）
    // ---------------------------------------------------------------------

    private fun triggerUpload(context: Context) {
        val app = context.applicationContext
        if (!uploadInFlight.compareAndSet(false, true)) return
        val worker = Thread {
            try {
                uploadPendingEvents(app)
            } catch (_: Exception) {
                // 网络/服务不可用：保留队列，下次通知再重试。
            } finally {
                uploadInFlight.set(false)
            }
        }
        worker.isDaemon = true
        worker.start()
    }

    /**
     * 逐条上传，遇到网络/鉴权/限流/服务端错误即停（保留剩余条目）；服务端已成功（200/201）或判重（409）的条目出队。
     * 业务校验 400/422 不出队也不阻断后续（跳过，留待规则修复后重传；服务端按 dedup_key 幂等）。
     */
    private fun uploadPendingEvents(context: Context) {
        val arr = CaptureSharedStore.readArray(context, CaptureSharedStore.FILE_EVENTS)
        val snapshot = ArrayList<JSONObject>()
        for (i in 0 until arr.length()) {
            arr.optJSONObject(i)?.let { snapshot.add(it) }
        }
        if (snapshot.isEmpty()) return

        val (baseUrl, apiKey) = CaptureSharedStore.readServerConfig(context)
        if (baseUrl.isEmpty() || apiKey.isEmpty()) return
        val endpoint = if (baseUrl.endsWith("/api")) "$baseUrl/payment-events" else "$baseUrl/api/payment-events"

        val uploaded = ArrayList<String>()
        for (ev in snapshot) {
            val hash = ev.optString("dedup_hash")
            val code = postEvent(endpoint, apiKey, buildUploadPayload(ev))
            when {
                code == 200 || code == 201 || code == 409 -> uploaded.add(hash)
                code == 400 || code == 422 -> continue // 结构校验失败：不阻断后续、不静默丢弃
                else -> break // 网络(-1)/401/403/408/429/5xx：保留剩余条目下次重试
            }
        }
        if (uploaded.isNotEmpty()) removeEvents(context, uploaded)
    }

    /**
     * 上传载荷：只含结构化字段（不含 raw_text / 通知原文；raw_summary 为已脱敏摘要 <=200）；
     * dedup_key 复用本地 dedup_hash（事务侧 dedup 为 `${memberId}|${rawHash}`，互不冲突）。
     */
    private fun buildUploadPayload(ev: JSONObject): JSONObject {
        val p = JSONObject()
        p.put("kind", ev.optString("kind", PaymentParser.KIND_PAYMENT))
        p.put("direction", ev.optString("direction", PaymentParser.DIRECTION_UNKNOWN))
        if (!ev.isNull("amount_cents")) p.put("amount_cents", ev.optLong("amount_cents"))
        p.put("occurred_at", ev.optString("occurred_at"))
        p.put("channel", ev.optString("channel", CHANNEL_WECHAT))
        p.put("source", SOURCE_NOTIFICATION)
        p.put("package_name", ev.optString("package_name"))
        for (k in listOf("merchant", "counterparty", "transaction_no", "related_txn_no", "note", "rule_version", "raw_summary")) {
            if (!ev.isNull(k)) {
                val raw = ev.optString(k)
                val v = if (k == "raw_summary") raw.take(PaymentReviewQueue.MAX_SUMMARY_CHARS) else raw
                if (v.isNotEmpty()) p.put(k, v)
            }
        }
        if (ev.has("auto_imported") && !ev.isNull("auto_imported")) {
            p.put("auto_imported", ev.optBoolean("auto_imported", false))
        }
        p.put("dedup_key", ev.optString("dedup_hash"))
        return p
    }

    /** 返回 HTTP 状态码；网络异常返回 -1。 */
    private fun postEvent(endpoint: String, apiKey: String, payload: JSONObject): Int {
        var conn: HttpURLConnection? = null
        return try {
            val c = URL(endpoint).openConnection() as HttpURLConnection
            conn = c
            c.requestMethod = "POST"
            c.connectTimeout = 5000
            c.readTimeout = 8000
            c.doOutput = true
            c.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            c.setRequestProperty("X-API-Key", apiKey)
            c.outputStream.use { it.write(payload.toString().toByteArray(Charsets.UTF_8)) }
            val code = c.responseCode
            try {
                (if (code >= 400) c.errorStream else c.inputStream)?.use { it.readBytes() }
            } catch (_: Exception) {
            }
            code
        } catch (_: Exception) {
            -1
        } finally {
            try {
                conn?.disconnect()
            } catch (_: Exception) {
            }
        }
    }

    private fun removeEvents(context: Context, hashes: List<String>) {
        if (hashes.isEmpty()) return
        val drop = hashes.toSet()
        CaptureSharedStore.updateArray(context, CaptureSharedStore.FILE_EVENTS) { arr ->
            var changed = false
            for (i in arr.length() - 1 downTo 0) {
                if (arr.optJSONObject(i)?.optString("dedup_hash") in drop) {
                    arr.remove(i)
                    changed = true
                }
            }
            changed
        }
    }

    private fun isoUtc(epochMillis: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date(epochMillis))
    }
}
