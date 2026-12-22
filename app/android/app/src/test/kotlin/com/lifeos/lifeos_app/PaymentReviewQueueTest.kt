package com.lifeos.lifeos_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 人工核对队列（review_queue_json）条目构造器 —— 纯 JVM 单元测试（无 Android 依赖）。
 * 覆盖 JSON 字段契约、脱敏（长数字）、长度截断、未解析/歧义方向/缺金额三类条目、去重稳定性与 JSON 转义。
 */
class PaymentReviewQueueTest {

    private val occurredAt = "2026-12-21T00:00:00.000Z"
    private val postTime = 1_767_225_600_000L

    private fun unparsed(body: String, title: String = ""): PaymentReviewQueue.Item =
        PaymentReviewQueue.buildForUnparsed(
            packageName = "com.tencent.mm",
            channel = "wechat",
            rawTitle = title,
            rawBody = body,
            postTime = postTime,
            occurredAt = occurredAt,
            notificationIdentity = "notif-hash-1",
            textHash = "text-hash-1",
        )

    @Test
    fun contractFieldsAndOrder() {
        val item = unparsed("张三\n[转账] 100.00", "张三")
        assertEquals(
            listOf(
                "review_id", "dedup_hash", "kind", "reason", "package_name", "channel", "title",
                "raw_summary", "amount_cents", "direction", "type", "occurred_at", "post_time", "rule_version",
                "category", "category_confidence", "category_source", "candidate_categories",
            ),
            item.toMap().keys.toList(),
        )
        assertEquals("transfer", item.kind)
        assertEquals("unparsed", item.reason)
        assertEquals("com.tencent.mm", item.packageName)
        assertEquals("wechat", item.channel)
        assertEquals("张三", item.title)
        assertEquals(10000L, item.amountCents)
        assertNull(item.direction)
        assertNull(item.type)
        assertEquals(occurredAt, item.occurredAt)
        assertEquals(postTime, item.postTime)
        assertEquals(PaymentParser.RULE_VERSION, item.ruleVersion)
        assertTrue(item.reviewId.startsWith("rev_"))
        assertEquals(64, item.dedupHash.length)
        assertEquals("rev_${item.dedupHash}", item.reviewId)

        val json = item.toJson()
        assertTrue(json.startsWith("{"))
        assertTrue(json.endsWith("}"))
        assertTrue(json.contains("\"review_id\":\"rev_${item.dedupHash}\""))
        assertTrue(json.contains("\"kind\":\"transfer\""))
        assertTrue(json.contains("\"reason\":\"unparsed\""))
        assertTrue(json.contains("\"amount_cents\":10000"))
        assertTrue(json.contains("\"direction\":null"))
        assertTrue(json.contains("\"type\":null"))
        assertTrue(json.contains("\"post_time\":$postTime"))
        assertTrue(json.contains("\"rule_version\":\"${PaymentParser.RULE_VERSION}\""))
    }

    @Test
    fun unparsedUnknownKindAndNoAmount() {
        val item = unparsed("某App\n通知 你好")
        assertEquals("unknown", item.kind)
        assertEquals("unparsed", item.reason)
        assertNull(item.amountCents)
        assertNull(item.category)
        assertNull(item.categoryConfidence)
        assertTrue(item.candidateCategories.isEmpty())
        assertTrue(item.toJson().contains("\"amount_cents\":null"))
        assertTrue(item.toJson().contains("\"candidate_categories\":[]"))
    }

    @Test
    fun unparsedTransferTitleFallsBackToFirstLine() {
        val item = unparsed("张三\n[转账]", title = "")
        assertEquals("张三", item.title)
        assertEquals("transfer", item.kind)
    }

    @Test
    fun ambiguousDirectionResultBecomesReviewItem() {
        val parsed = PaymentParser.parse("张三\n[转账] 100.00")!!
        assertTrue(parsed.needsReview)
        val item = PaymentReviewQueue.buildForResult(
            result = parsed,
            packageName = "com.tencent.mm",
            channel = "wechat",
            rawTitle = "张三",
            rawBody = "张三\n[转账] 100.00",
            postTime = postTime,
            occurredAt = occurredAt,
            notificationIdentity = "notif-hash-1",
            textHash = "text-hash-2",
        )
        assertEquals("transfer", item.kind)
        assertEquals("ambiguous_direction", item.reason)
        assertEquals(10000L, item.amountCents)
        assertEquals("unknown", item.direction)
        assertEquals("auto", item.type)
        assertEquals("张三", item.title)
        // v2.0：解析结果带入分类/置信度/来源/候选分类，并序列化到队列 JSON
        assertEquals("转账", item.category)
        assertEquals(1.0, item.categoryConfidence!!, 0.0001)
        assertEquals("parser", item.categorySource)
        assertEquals(listOf("转账"), item.candidateCategories)
        val json = item.toJson()
        assertTrue(json.contains("\"category\":\"转账\""))
        assertTrue(json.contains("\"category_confidence\":1.0"))
        assertTrue(json.contains("\"category_source\":\"parser\""))
        assertTrue(json.contains("\"candidate_categories\":[\"转账\"]"))
    }

    @Test
    fun noAmountTransferResultBecomesReviewItem() {
        val parsed = PaymentParser.parse("支付宝\n向张三转账")!!
        assertTrue(parsed.needsAmount)
        assertFalse(parsed.writesTransaction)
        val item = PaymentReviewQueue.buildForResult(
            result = parsed,
            packageName = "com.eg.android.AlipayGphone",
            channel = "alipay",
            rawTitle = "支付宝",
            rawBody = "支付宝\n向张三转账",
            postTime = postTime,
            occurredAt = occurredAt,
            notificationIdentity = "notif-hash-2",
            textHash = "text-hash-3",
        )
        assertEquals("transfer", item.kind)
        assertEquals("no_amount", item.reason)
        assertNull(item.amountCents)
        assertEquals("expense", item.direction)
        assertEquals("expense", item.type)
        assertTrue(item.toJson().contains("\"amount_cents\":null"))
        assertTrue(item.toJson().contains("\"direction\":\"expense\""))
    }

    @Test
    fun sanitizeMasksLongDigitsButKeepsAmountsAndTail4() {
        val masked = PaymentReviewQueue.maskSensitive(
            "卡号6222021234567890123 手机13800138000 尾号1234 金额1234.56 流水420000202612200001"
        )
        assertFalse(masked.contains("6222021234567890123"))
        assertFalse(masked.contains("13800138000"))
        assertFalse(masked.contains("420000202612200001"))
        assertTrue(masked.contains("****0123"))
        assertTrue(masked.contains("****8000"))
        assertTrue(masked.contains("尾号1234"))
        assertTrue(masked.contains("金额1234.56"))
    }

    @Test
    fun summaryAndTitleAreTruncatedAndMasked() {
        val longBody = "标题\n" + "A".repeat(260) + " 卡号6222021234567890123"
        val item = unparsed(longBody, title = "T".repeat(80))
        assertEquals(60, item.title.length)
        assertTrue(item.rawSummary.length <= 200)
        assertFalse(item.rawSummary.contains("6222021234567890123"))
        assertTrue(item.rawSummary.startsWith("标题 A"))
        assertFalse(item.toJson().contains("6222021234567890123"))
    }

    @Test
    fun dedupStableForSameIdentityAndText() {
        val a = unparsed("张三\n[转账] 100.00", "张三")
        val b = unparsed("张三\n[转账] 100.00", "张三")
        assertEquals(a.reviewId, b.reviewId)
        assertEquals(a.dedupHash, b.dedupHash)
        val otherText = PaymentReviewQueue.buildForUnparsed(
            "com.tencent.mm", "wechat", "张三", "张三\n[转账] 100.00", postTime, occurredAt,
            notificationIdentity = "notif-hash-1", textHash = "text-hash-other",
        )
        assertNotEquals(a.dedupHash, otherText.dedupHash)
        val otherPkg = PaymentReviewQueue.buildForUnparsed(
            "com.eg.android.AlipayGphone", "alipay", "张三", "张三\n[转账] 100.00", postTime, occurredAt,
            notificationIdentity = "notif-hash-1", textHash = "text-hash-1",
        )
        assertNotEquals(a.dedupHash, otherPkg.dedupHash)
    }

    @Test
    fun jsonEscapesQuotesBackslashAndControlChars() {
        val item = PaymentReviewQueue.buildItem(
            packageName = "com.tencent.mm",
            channel = "wechat",
            rawTitle = "昵称\"A\\B",
            rawBody = "line1\t\"quoted\"\\path\u0001",
            postTime = postTime,
            occurredAt = occurredAt,
            kind = "unknown",
            reason = "unparsed",
            amountCents = null,
            direction = null,
            type = null,
            notificationIdentity = "id",
            textHash = "hash",
        )
        val json = item.toJson()
        assertTrue(json.contains("\\\"A\\\\B"))
        // 制表符等空白在脱敏阶段被归一为空格；控制字符仍以 \uXXXX 转义
        assertTrue(json.contains("\\\"quoted\\\"\\\\path"))
        assertTrue(json.contains("\\u0001"))
        assertEquals(1, Regex("\"review_id\"").findAll(json).count())
    }
}
