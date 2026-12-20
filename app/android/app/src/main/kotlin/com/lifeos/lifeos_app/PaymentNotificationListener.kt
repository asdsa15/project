package com.lifeos.lifeos_app

import android.app.Notification
import android.content.Context
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * 支付通知监听服务（方案 2.2 隐私约束）：
 * 仅在本地解析微信/支付宝/银行短信中的结构化金额、收支类型与时间，
 * 绝不保存或上传通知原文；结果写入本地待确认队列，由记录人一键确认后入账。
 *
 * 解析规则全部在纯 Kotlin 的 [PaymentParser] 中（可独立验证）；本服务只负责：
 * 1. 读取通知各文本字段与通知标识（key/id/tag/postTime）；
 * 2. 对「已支付/到账/退款成功」且解析唯一的结果写入旧的待确认队列 `queue_json`（字段向后兼容，并追加结构化字段）；
 * 3. 对歧义/状态不明/方向冲突的结果写入 `review_queue_json` 人工核对队列（绝不入 `queue_json`，旧版 Dart 不会自动入账）；
 * 4. 「等待付款/待支付/交易关闭/已取消/失败/已全额退款/非支付」直接忽略。
 *
 * 去重键：
 * - 真实交易号存在：dedup_basis = "${source}|txn|${direction}|${transactionNo}"（同一交易号的通知重发只留一条）；
 * - 无交易号：dedup_basis = "${source}|notif|${notificationKeyHash}|${textHash}"，
 *   仅「同一通知 key/id/tag + 同一文本版本」才判为重发；同一分钟两笔同额但通知标识不同 → 两条都保留。
 * - `candidate_key` 仅用于 Dart 侧无交易号时找候选（来源+方向+金额+商户+分钟），绝不用于直接去重。
 */
class PaymentNotificationListener : NotificationListenerService() {

    companion object {
        const val PREFS_NAME = "lifeos_pending_tx"
        const val KEY_QUEUE = "queue_json"

        /** 人工核对队列（待核对、不自动入账）。与 queue_json 同文件、独立键，旧版 Dart/ack 不受影响。 */
        const val KEY_REVIEW = "review_queue_json"
        const val MAX_REVIEW_ITEMS = 200

        private const val TEXT_HASH_VERSION = "v1"
        private const val DEDUP_STRATEGY_TXN = "transaction_no"
        private const val DEDUP_STRATEGY_NOTIF = "notification_identity"

        /** 微信 / 支付宝：全量解析规则（方向必须明确）。 */
        private val PAYMENT_PACKAGES = setOf(
            "com.tencent.mm",
            "com.eg.android.AlipayGphone",
            "com.alipay.android.app",
        )

        /** 短信与银行 App：沿用银行短信规则，且必须含银行特征词+明确收支方向+唯一金额才入账。 */
        private val BANK_PACKAGES = setOf(
            // 系统短信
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
            // 银行 App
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
        )

        internal fun isSupportedPackage(pkg: String): Boolean =
            pkg in PAYMENT_PACKAGES || pkg in BANK_PACKAGES
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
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
        val lines: List<String> = try {
            extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
                ?.mapNotNull { it?.toString() }
                ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        if (title.isBlank() && text.isBlank() && bigText.isBlank() && lines.all { it.isBlank() }) return

        val postTime = if (sbn.postTime > 0) sbn.postTime else System.currentTimeMillis()
        val parsed = PaymentParser.parse(
            PaymentParser.Input(
                packageName = pkg,
                title = title,
                text = text,
                subText = subText,
                bigText = bigText,
                textLines = lines,
                summaryText = summaryText,
                postTimeMillis = postTime,
            )
        )

        // 解析器判定为非支付 / 待付款 / 交易关闭 / 已取消 / 失败 / 已全额退款：不生成任何已付记录，也不进核对队列。
        if (!parsed.isPaymentLike) return

        val channel = parsed.channel
        val channelName = PaymentParser.channelLabel(channel)
        val occurredAt = isoUtc(postTime)
        val minuteBucket = postTime / 60000L
        val linesJoined = lines.joinToString("\n")

        // 文本版本：任何展示字段变化都视为新版本（同一通知 key 先显示「支付中」再更新为「支付成功」会得到不同 hash）。
        val textHash = sha256("$TEXT_HASH_VERSION\n$title\n$text\n$subText\n$bigText\n$linesJoined\n$summaryText")
        // 通知身份：包名 + notification key + id + tag（不含 postTime：重发时 postTime 可能变化）。
        val notificationKeyHash = sha256("$pkg|${sbn.key.orEmpty()}|${sbn.id}|${sbn.tag.orEmpty()}")
        val tagHash: String? = sbn.tag?.takeIf { it.isNotEmpty() }?.let { sha256(it) }

        if (parsed.needsReview) {
            val reviewId = sha256("$pkg|review|$notificationKeyHash|$textHash|${parsed.ruleVersion}")
            val review = JSONObject().apply {
                put("review_id", reviewId)
                put("review_kind", "payment_review")
                put("needs_review", true)
                put("reason", parsed.reason)
                put("amount_cents", JSONObject.NULL) // 绝不把候选金额当已确认金额
                put("candidate_amount_cents", parsed.candidateAmountCents ?: JSONObject.NULL)
                put("direction", parsed.direction)
                put("status", parsed.status)
                put("channel", channel)
                put("category", channelName)
                put("source", parsed.source)
                put("rule_version", parsed.ruleVersion)
                put("matched_field", parsed.matchedField ?: JSONObject.NULL)
                put("matched_token", parsed.matchedToken ?: JSONObject.NULL)
                put("amount_source", parsed.amountSource ?: JSONObject.NULL)
                put("amount_keyword", parsed.amountKeyword ?: JSONObject.NULL)
                put("direction_keyword", parsed.directionKeyword ?: JSONObject.NULL)
                put("status_keyword", parsed.statusKeyword ?: JSONObject.NULL)
                put("transaction_no", parsed.transactionNo ?: JSONObject.NULL)
                put("transaction_no_kind", parsed.transactionNoKind ?: JSONObject.NULL)
                put("merchant", parsed.merchant ?: JSONObject.NULL)
                put("candidate_key", parsed.candidateKey ?: JSONObject.NULL)
                put("text_hash", textHash)
                put("notification_key_hash", notificationKeyHash)
                put("notification_id", sbn.id)
                put("notification_tag_hash", tagHash ?: JSONObject.NULL)
                put("post_time", postTime)
                put("minute_bucket", minuteBucket)
                put("occurred_at", occurredAt)
            }
            enqueueReview(applicationContext, review)
            return
        }

        val amountCents = parsed.amountCents ?: return // isPaymentLike 且非 needsReview 时必有 amountCents；防御性兜底

        val dedupStrategy: String
        val dedupBasis: String
        if (!parsed.transactionNo.isNullOrBlank()) {
            dedupStrategy = DEDUP_STRATEGY_TXN
            dedupBasis = "${parsed.source}|txn|${parsed.direction}|${parsed.transactionNo}"
        } else {
            dedupStrategy = DEDUP_STRATEGY_NOTIF
            dedupBasis = "${parsed.source}|notif|$notificationKeyHash|$textHash"
        }
        // dedup_hash 保持为旧版 Dart 传给 ackPayment() 的键，也用于 queue_json 内去重与 ack 删除。
        val dedupHash = sha256(dedupBasis)
        val queueId = sha256("${parsed.source}|queue|$notificationKeyHash|$textHash")

        val item = JSONObject().apply {
            // ---------- 旧版兼容字段（app_state.dart:863-899 当前只读这些） ----------
            put("amount", amountCents / 100.0) // 元，Double；精确分值见 amount_cents
            put("type", parsed.direction) // expense / income / refund
            put("category", channelName)
            put("note", "$channelName 自动识别（${parsed.ruleVersion}）")
            put("occurred_at", occurredAt)
            put("dedup_hash", dedupHash)
            // ---------- 新增结构化字段（旧版 Dart 会忽略，留在队列 JSON 中） ----------
            put("queue_id", queueId)
            put("amount_cents", amountCents)
            put("direction", parsed.direction)
            put("status", parsed.status)
            put("channel", channel)
            put("source", parsed.source)
            put("rule_version", parsed.ruleVersion)
            put("matched_field", parsed.matchedField ?: JSONObject.NULL)
            put("matched_token", parsed.matchedToken ?: JSONObject.NULL)
            put("amount_source", parsed.amountSource ?: JSONObject.NULL)
            put("amount_keyword", parsed.amountKeyword ?: JSONObject.NULL)
            put("direction_keyword", parsed.directionKeyword ?: JSONObject.NULL)
            put("status_keyword", parsed.statusKeyword ?: JSONObject.NULL)
            put("transaction_no", parsed.transactionNo ?: JSONObject.NULL)
            put("transaction_no_kind", parsed.transactionNoKind ?: JSONObject.NULL)
            put("merchant", parsed.merchant ?: JSONObject.NULL)
            put("candidate_key", parsed.candidateKey ?: JSONObject.NULL)
            put("dedup_strategy", dedupStrategy)
            put("dedup_basis", dedupBasis)
            put("dedup_version", 2)
            put("text_hash", textHash)
            put("notification_key_hash", notificationKeyHash)
            put("notification_id", sbn.id)
            put("notification_tag_hash", tagHash ?: JSONObject.NULL)
            put("notification_posted_time", sbn.postTime)
            put("post_time", postTime)
            put("minute_bucket", minuteBucket)
            put("needs_review", false)
        }

        enqueue(applicationContext, item)
    }

    /** 待确认队列：保持原有重写式入队；同 dedup_hash 只保留第一条。 */
    private fun enqueue(context: Context, item: JSONObject) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val arr = try {
            JSONArray(prefs.getString(KEY_QUEUE, "[]"))
        } catch (_: Exception) {
            JSONArray()
        }

        val hash = item.optString("dedup_hash")
        for (i in 0 until arr.length()) {
            if (arr.optJSONObject(i)?.optString("dedup_hash") == hash) return
        }
        arr.put(item)
        prefs.edit().putString(KEY_QUEUE, arr.toString()).apply()
    }

    /** 人工核对队列：与待确认队列物理隔离；超上限丢弃最旧项。 */
    private fun enqueueReview(context: Context, item: JSONObject) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val arr = try {
            JSONArray(prefs.getString(KEY_REVIEW, "[]"))
        } catch (_: Exception) {
            JSONArray()
        }

        val id = item.optString("review_id")
        for (i in 0 until arr.length()) {
            if (arr.optJSONObject(i)?.optString("review_id") == id) return
        }
        while (arr.length() >= MAX_REVIEW_ITEMS) arr.remove(0)
        arr.put(item)
        prefs.edit().putString(KEY_REVIEW, arr.toString()).apply()
    }

    private fun isoUtc(epochMillis: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date(epochMillis))
    }

    private fun sha256(input: String): String {
        val bytes = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
        return bytes.joinToString("") { "%02x".format(it) }
    }
}
