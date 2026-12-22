package com.lifeos.lifeos_app

/**
 * 支付通知人工核对队列（`review_queue_json`）条目的纯 Kotlin 构造器（无 Android 依赖，可 JVM 单测）。
 *
 * 使用场景：
 *  - 解析失败但「看起来像支付/转账」的通知（`reason = "unparsed"`，不再静默丢弃）；
 *  - 解析成功但方向无法可靠判定（`needsReview`，`reason = "ambiguous_direction"`）；
 *  - 转账缺少金额（`needsAmount`，`reason = "no_amount"`）。
 *
 * 隐私：条目只保存脱敏后的 `title`（<=60 字符）与 `raw_summary`（<=200 字符，长数字串 >= 8 位替换为
 * `****` + 后 4 位），不保存通知原文。`review_id` / `dedup_hash` 均由包名 + 通知身份 + 文本版本哈希得到，
 * 同一条通知重发不会重复入队。
 *
 * JSON 字段契约（与 MainActivity `drainPendingPaymentReviews` / `ackPaymentReviewItem(review_id)` 对齐）：
 * `review_id, dedup_hash, kind("unknown"|"transfer"), reason("unparsed"|"ambiguous_direction"|"no_amount"),
 *  package_name, channel, title, raw_summary, amount_cents(number|null), direction("income"|"expense"|"unknown"|null),
 *  type("auto"|"expense"|"income"|null), occurred_at(isoUtc), post_time(epochMs), rule_version`。
 */
object PaymentReviewQueue {

    const val KIND_UNKNOWN = "unknown"
    const val KIND_TRANSFER = "transfer"

    const val REASON_UNPARSED = "unparsed"
    const val REASON_AMBIGUOUS_DIRECTION = "ambiguous_direction"
    const val REASON_NO_AMOUNT = "no_amount"

    const val MAX_REVIEW_ITEMS = 200
    const val MAX_TITLE_CHARS = 60
    const val MAX_SUMMARY_CHARS = 200

    private val LONG_DIGIT_RUN_RE = Regex("(?<![\\d.])\\d{8,}(?![\\d.])")
    private val WHITESPACE_RE = Regex("\\s+")
    private val TRANSFER_KIND_RE = Regex(
        "转账|转出|转入|汇出|汇款|群收款|AA收款|aa收款|已收钱|已收款|待确认收款|等待对方收款|待对方确认收款|收到.{0,8}转账|向你转账|给你转"
    )

    data class Item(
        val reviewId: String,
        val dedupHash: String,
        val kind: String,
        val reason: String,
        val packageName: String,
        val channel: String,
        val title: String,
        val rawSummary: String,
        val amountCents: Long?,
        val direction: String?,
        val type: String?,
        val occurredAt: String,
        val postTime: Long,
        val ruleVersion: String = PaymentParser.RULE_VERSION,
        val category: String? = null,
        val categoryConfidence: Double? = null,
        val categorySource: String? = null,
        val candidateCategories: List<String> = emptyList(),
    ) {
        /** 有序字段表（键名与 JSON 契约一致；null 值保留为 null；v2.0 追加分类置信度/候选分类）。 */
        fun toMap(): LinkedHashMap<String, Any?> = linkedMapOf(
            "review_id" to reviewId,
            "dedup_hash" to dedupHash,
            "kind" to kind,
            "reason" to reason,
            "package_name" to packageName,
            "channel" to channel,
            "title" to title,
            "raw_summary" to rawSummary,
            "amount_cents" to amountCents,
            "direction" to direction,
            "type" to type,
            "occurred_at" to occurredAt,
            "post_time" to postTime,
            "rule_version" to ruleVersion,
            "category" to category,
            "category_confidence" to categoryConfidence,
            "category_source" to categorySource,
            "candidate_categories" to candidateCategories,
        )

        /** 纯 Kotlin JSON 序列化（监听器可直接 `JSONObject(item.toJson())`）。 */
        fun toJson(): String = buildString {
            append('{')
            var first = true
            for ((k, v) in toMap()) {
                if (!first) append(',')
                first = false
                append('"').append(k).append("\":")
                when (v) {
                    null -> append("null")
                    is Number, is Boolean -> append(v.toString())
                    is List<*> -> {
                        append('[')
                        var firstItem = true
                        for (item in v) {
                            if (!firstItem) append(',')
                            firstItem = false
                            if (item == null) append("null") else appendJsonString(item.toString())
                        }
                        append(']')
                    }
                    else -> appendJsonString(v.toString())
                }
            }
            append('}')
        }
    }

    /** 长数字串（>=8 位且不是小数金额的一部分：卡号/手机号/账号/流水号）→ `****` + 后 4 位。 */
    fun maskSensitive(raw: String): String = LONG_DIGIT_RUN_RE.replace(raw) { m ->
        val digits = m.value
        "****" + digits.takeLast(4)
    }

    fun sanitizeText(raw: String, maxChars: Int): String {
        val masked = maskSensitive(raw)
        val collapsed = WHITESPACE_RE.replace(masked, " ").trim()
        return if (collapsed.length > maxChars) collapsed.substring(0, maxChars).trimEnd() else collapsed
    }

    fun sanitizeTitle(raw: String): String = sanitizeText(raw, MAX_TITLE_CHARS)

    fun sanitizeSummary(raw: String): String = sanitizeText(raw, MAX_SUMMARY_CHARS)

    fun buildItem(
        packageName: String,
        channel: String,
        rawTitle: String,
        rawBody: String,
        postTime: Long,
        occurredAt: String,
        kind: String,
        reason: String,
        amountCents: Long?,
        direction: String?,
        type: String?,
        notificationIdentity: String,
        textHash: String,
        category: String? = null,
        categoryConfidence: Double? = null,
        categorySource: String? = null,
        candidateCategories: List<String> = emptyList(),
    ): Item {
        val dedupHash = PaymentParser.sha256Hex("review|$packageName|$notificationIdentity|$textHash")
        val titleSource = rawTitle.trim().ifBlank {
            rawBody.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }.orEmpty()
        }
        return Item(
            reviewId = "rev_$dedupHash",
            dedupHash = dedupHash,
            kind = if (kind == KIND_TRANSFER) KIND_TRANSFER else KIND_UNKNOWN,
            reason = reason,
            packageName = packageName,
            channel = channel,
            title = sanitizeTitle(titleSource),
            rawSummary = sanitizeSummary(rawBody),
            amountCents = amountCents?.takeIf { it > 0L },
            direction = direction,
            type = type,
            occurredAt = occurredAt,
            postTime = postTime,
            ruleVersion = PaymentParser.RULE_VERSION,
            category = category?.trim()?.takeIf { it.isNotEmpty() },
            categoryConfidence = categoryConfidence,
            categorySource = categorySource,
            candidateCategories = candidateCategories,
        )
    }

    /** 未解析通知：kind 按转账特征推断，amount 尽力提取，方向不猜（null）。 */
    fun buildForUnparsed(
        packageName: String,
        channel: String,
        rawTitle: String,
        rawBody: String,
        postTime: Long,
        occurredAt: String,
        notificationIdentity: String,
        textHash: String,
    ): Item {
        val normalized = PaymentParser.normalizeText(rawBody)
        val kind = if (TRANSFER_KIND_RE.containsMatchIn(normalized)) KIND_TRANSFER else KIND_UNKNOWN
        return buildItem(
            packageName = packageName,
            channel = channel,
            rawTitle = rawTitle,
            rawBody = rawBody,
            postTime = postTime,
            occurredAt = occurredAt,
            kind = kind,
            reason = REASON_UNPARSED,
            amountCents = PaymentParser.extractAmountCents(rawBody),
            direction = null,
            type = null,
            notificationIdentity = notificationIdentity,
            textHash = textHash,
        )
    }

    /** 解析结果需要人工核对（needsReview / 转账缺金额）：带已知金额/方向/类型。 */
    fun buildForResult(
        result: PaymentParser.Result,
        packageName: String,
        channel: String,
        rawTitle: String,
        rawBody: String,
        postTime: Long,
        occurredAt: String,
        notificationIdentity: String,
        textHash: String,
    ): Item {
        val reason = when {
            result.needsReview -> REASON_AMBIGUOUS_DIRECTION
            result.needsAmount -> REASON_NO_AMOUNT
            else -> REASON_UNPARSED
        }
        val kind = if (result.kind == PaymentParser.KIND_TRANSFER) KIND_TRANSFER else KIND_UNKNOWN
        val direction = when {
            result.needsReview -> PaymentParser.DIRECTION_UNKNOWN
            result.direction == PaymentParser.DIRECTION_INCOME ||
                result.direction == PaymentParser.DIRECTION_EXPENSE ||
                result.direction == PaymentParser.DIRECTION_UNKNOWN -> result.direction
            else -> null
        }
        val type = when {
            result.needsReview -> "auto"
            result.type == PaymentParser.TYPE_INCOME || result.type == PaymentParser.TYPE_EXPENSE -> result.type
            else -> null
        }
        return buildItem(
            packageName = packageName,
            channel = channel,
            rawTitle = rawTitle,
            rawBody = rawBody,
            postTime = postTime,
            occurredAt = occurredAt,
            kind = kind,
            reason = reason,
            amountCents = if (result.needsAmount) null else result.amountCents.takeIf { it > 0L },
            direction = direction,
            type = type,
            notificationIdentity = notificationIdentity,
            textHash = textHash,
            category = result.category,
            categoryConfidence = result.categoryConfidence,
            categorySource = result.categorySource,
            candidateCategories = result.candidateCategories,
        )
    }

    private fun StringBuilder.appendJsonString(s: String) {
        append('"')
        for (ch in s) {
            when (ch) {
                '"' -> append("\\\"")
                '\\' -> append("\\\\")
                '\n' -> append("\\n")
                '\r' -> append("\\r")
                '\t' -> append("\\t")
                '\b' -> append("\\b")
                '\u000C' -> append("\\f")
                else -> if (ch < ' ') {
                    append("\\u")
                    append(ch.code.toString(16).padStart(4, '0'))
                } else {
                    append(ch)
                }
            }
        }
        append('"')
    }
}
