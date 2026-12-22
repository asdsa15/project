package com.lifeos.lifeos_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * LifeOS v1.6 A.1 支付场景矩阵 —— PaymentParser 纯 JVM 单元测试（JUnit 4）。
 *
 * 覆盖：金额解析/格式化、SHA-256、微信/支付宝消费、优惠券/红包抵扣拆分（不重复扣减、红包抵扣不重复记）、
 * 收款/退款/部分退款、红包（待补金额/已知金额/发出/存入零钱）、自动扣款（会员订阅/通讯/居家等）、
 * 内部划转（只写事件不计收支）、转账（转出/转入/群收款 AA）、失败/取消/待支付/纯优惠券通知忽略、
 * 去重源（交易号优先 / 分钟桶兜底）、looksLikePayment、分类映射、标题截断等。
 */
class PaymentParserTest {

    private fun p(body: String): PaymentParser.Result =
        PaymentParser.parse(body) ?: throw AssertionError("应该能解析但返回 null: $body")

    private fun assertIgnored(body: String) {
        val r = PaymentParser.parse(body)
        assertNull("应该被忽略（返回 null）: [$body] 实际=$r", r)
    }

    private fun ruleVersion(): String = PaymentParser.RULE_VERSION

    // ------------------------------------------------------------------
    // 基础：版本 / 金额 / 哈希
    // ------------------------------------------------------------------

    @Test
    fun ruleVersionMatchesPlan() {
        assertEquals("payment-rules-2026.12.21.2", PaymentParser.RULE_VERSION)
        assertEquals(6, PaymentParser.ALL_KINDS.size)
        assertEquals(
            listOf("payment", "transfer", "red_packet", "refund", "auto_debit", "internal_move"),
            PaymentParser.ALL_KINDS,
        )
    }

    @Test
    fun parseMoneyWholeAndDecimals() {
        assertEquals(1200L, PaymentParser.parseMoneyToCents("12"))
        assertEquals(1L, PaymentParser.parseMoneyToCents("0.01"))
        assertEquals(1230L, PaymentParser.parseMoneyToCents("12.3"))
        assertEquals(10L, PaymentParser.parseMoneyToCents("0.1"))
        assertEquals(10000L, PaymentParser.parseMoneyToCents("100"))
    }

    @Test
    fun parseMoneyThousandsSeparator() {
        assertEquals(123456L, PaymentParser.parseMoneyToCents("1,234.56"))
        assertEquals(100000000L, PaymentParser.parseMoneyToCents("1,000,000"))
        assertEquals(123456L, PaymentParser.parseMoneyToCents(" 1,234.56 "))
    }

    @Test
    fun parseMoneyRejectsInvalid() {
        assertNull(PaymentParser.parseMoneyToCents(null))
        assertNull(PaymentParser.parseMoneyToCents(""))
        assertNull(PaymentParser.parseMoneyToCents("abc"))
        assertNull(PaymentParser.parseMoneyToCents("-5"))
        assertNull(PaymentParser.parseMoneyToCents("12.345"))
        assertNull(PaymentParser.parseMoneyToCents("1.2.3"))
        assertNull(PaymentParser.parseMoneyToCents("12."))
        assertNull(PaymentParser.parseMoneyToCents(".5"))
        // 千分位逗号按分隔符宽松处理（"1,23.4" → 123.4 → 12340 分），不视为非法金额
        assertEquals(12340L, PaymentParser.parseMoneyToCents("1,23.4"))
    }

    @Test
    fun parseMoneyRejectsAbsurdWhole() {
        assertNull(PaymentParser.parseMoneyToCents("1000000001"))
        assertEquals(100000000000L, PaymentParser.parseMoneyToCents("1000000000.00"))
    }

    @Test
    fun formatCentsCases() {
        assertEquals("1234.56", PaymentParser.formatCents(123456L))
        assertEquals("0.05", PaymentParser.formatCents(5L))
        assertEquals("0.00", PaymentParser.formatCents(0L))
        assertEquals("-0.50", PaymentParser.formatCents(-50L))
    }

    @Test
    fun sha256KnownVector() {
        assertEquals(
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            PaymentParser.sha256Hex("abc"),
        )
        val h = PaymentParser.sha256Hex("中文-支付")
        assertEquals(64, h.length)
        assertTrue(Regex("^[0-9a-f]{64}$").matches(h))
        assertEquals(h, PaymentParser.sha256Hex("中文-支付"))
        assertNotEquals(h, PaymentParser.sha256Hex("中文-支付2"))
    }

    // ------------------------------------------------------------------
    // payment：微信/支付宝普通消费、优惠券、收入、分类
    // ------------------------------------------------------------------

    @Test
    fun wechatPaymentExpense() {
        val r = p("微信支付\n支付成功\n¥25.50\n美团外卖")
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertEquals(2550L, r.amountCents)
        assertEquals("餐饮", r.category)
        assertEquals("微信支付", r.title)
        assertFalse(r.isRefund)
        assertFalse(r.needsAmount)
        assertFalse(r.excludeFromLedger)
        assertTrue(r.writesTransaction)
        assertEquals(0L, r.couponCents)
        assertEquals(0L, r.redPacketCents)
        assertNull(r.serialNo)
        assertEquals(2550L, r.actualPaidCents)
        assertTrue(r.appliedRules.contains("rule_version:${ruleVersion()}"))
    }

    @Test
    fun couponGrossMinusCoupon() {
        val r = p("微信支付\n订单金额30.00元\n优惠券5.00元\n商户:瑞幸咖啡")
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals(2500L, r.amountCents)
        assertEquals(500L, r.couponCents)
        assertEquals("瑞幸咖啡", r.counterparty)
        assertEquals("瑞幸咖啡", r.merchant)
        assertEquals("餐饮", r.category)
        assertTrue(r.writesTransaction)
        assertTrue(r.appliedRules.any { it.startsWith("gross_minus_coupon:") })
    }

    @Test
    fun netAmountTakesPriorityOverGross() {
        val r = p("支付宝\n订单金额¥50.00\n优惠券¥10.00\n实际支付¥40.00\n商户:海底捞")
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals(4000L, r.amountCents)
        assertEquals(1000L, r.couponCents)
        assertEquals("海底捞", r.counterparty)
        assertEquals("餐饮", r.category)
    }

    @Test
    fun netMarkerPreventsDoubleDeductionOfRedPacketCoupon() {
        val r = p("微信支付\n红包抵扣¥5.00\n已支付¥25.00")
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals(500L, r.couponCents)
        assertEquals(2500L, r.amountCents) // 已支付=实付，不能再减 5 元
        assertEquals(0L, r.redPacketCents) // 支付抵扣红包不是独立的红包事件
        assertFalse(r.appliedRules.any { it.startsWith("generic_minus_coupon:") })
        assertFalse(r.appliedRules.any { it.contains("red_packet") })
    }

    @Test
    fun redPacketCouponVerbForm() {
        val r = p("微信支付\n使用红包抵扣5元\n订单金额:30元")
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals(500L, r.couponCents)
        assertEquals(2500L, r.amountCents)
        assertEquals(0L, r.redPacketCents)
    }

    @Test
    fun genericCurrencyMinusCouponWithoutNetMarker() {
        val r = p("微信支付\n¥30.00\n优惠券¥5.00\n商户:超市")
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals(500L, r.couponCents)
        assertEquals(2500L, r.amountCents)
        assertEquals("购物", r.category)
        assertTrue(r.appliedRules.any { it.startsWith("generic_minus_coupon:2500") })
    }

    @Test
    fun pureCouponNoticeIsNotPayment() {
        assertIgnored("微信支付\n优惠券已到账\n满100减20元")
        assertIgnored("优惠券即将过期\n满50减10元")
        assertIgnored("优惠券已到账，满100减20元")
        assertIgnored("领取成功！满100减20元优惠券已放入卡包")
        assertIgnored("支付宝 立减金已到账 满30减5元")
    }

    @Test
    fun alipayPaymentExpenseWithMerchant() {
        val r = p("支付宝\n付款成功\n实付¥18.80\n收款方:滴滴出行")
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals(1880L, r.amountCents)
        assertEquals("滴滴出行", r.counterparty)
        assertEquals("滴滴出行", r.merchant)
        assertEquals("交通", r.category)
        assertEquals("支付宝", r.title)
    }

    @Test
    fun shopCategoryAndMerchant() {
        val r = p("微信支付\n已支付¥12.00\n商户:7-11便利店")
        assertEquals(1200L, r.amountCents)
        assertEquals("expense", r.type)
        assertEquals("购物", r.category)
        assertEquals("7-11便利店", r.counterparty)
    }

    @Test
    fun incomeNotificationReceipt() {
        val r = p("支付宝\n收款到账\n收款金额¥200.00")
        assertEquals("payment", r.kind)
        assertEquals("income", r.type)
        assertEquals("income", r.direction)
        assertEquals(20000L, r.amountCents)
        assertEquals("收入", r.category)
        assertTrue(r.writesTransaction)
        assertFalse(r.isRefund)
    }

    @Test
    fun qrReceiptCodeIsPaymentIncomeNotTransfer() {
        val r = p("微信支付\n二维码收款到账¥88.00")
        assertEquals("payment", r.kind)
        assertEquals("income", r.type)
        assertEquals("income", r.direction)
        assertEquals(8800L, r.amountCents)
        assertEquals("收入", r.category)
    }

    @Test
    fun categoryMappingTable() {
        val cases = listOf(
            "微信支付\n支付成功¥35.00\n海底捞火锅" to "餐饮",
            "支付宝\n支付成功¥15.00\n滴滴出行" to "交通",
            "淘宝购物\n已支付¥99.00\n商户:淘宝" to "购物",
            "微信支付\n已支付¥45.00\n万达电影票" to "娱乐",
            "支付宝\n支付成功¥120.00\n市第一医院挂号" to "医疗",
            "支付宝\n支付成功¥3000.00\n房租" to "居家",
            "微信支付\n支付成功¥199.00\n在线教育课程" to "教育",
            "微信支付\n支付成功¥12.00\n快递费" to "生活",
        )
        for ((body, expected) in cases) {
            val r = p(body)
            assertEquals("category for [$body]", expected, r.category)
            assertEquals("kind for [$body]", "payment", r.kind)
            assertEquals("type for [$body]", "expense", r.type)
            assertTrue("high confidence for [$body]", r.categoryConfidence >= 0.85)
            assertEquals("parser", r.categorySource)
        }
        // v2.0：关键词一个都没命中时不再写死「其他」：分类留空 + 低置信度，由规则/历史/人工补全
        val unknown = p("微信支付\n支付成功¥100.00\n商户:某小店")
        assertEquals("", unknown.category)
        assertTrue(unknown.categoryConfidence < 0.5)
        assertTrue(unknown.appliedRules.contains("category_low_confidence"))
        assertEquals("parser", unknown.categorySource)
        assertTrue(unknown.candidateCategories.isEmpty())
    }

    @Test
    fun titleIsFirstLineAndTruncatedTo48() {
        val longTitle = "A".repeat(60)
        val r = p("$longTitle\n支付成功¥10.00")
        assertEquals(48, r.title.length)
        assertEquals("A".repeat(48), r.title)
        assertEquals(1000L, r.amountCents)
        assertEquals("payment", r.kind)
    }

    @Test
    fun smallAndLargeAmountBoundaries() {
        val one = p("微信支付\n支付成功\n¥0.01")
        assertEquals(1L, one.amountCents)
        assertEquals("", one.category) // 无关键词命中 → 空分类 + 低置信度
        assertTrue(one.categoryConfidence < 0.5)
        assertEquals("expense", one.type)
        val big = p("微信支付\n支付成功\n¥99,999.99")
        assertEquals(9999999L, big.amountCents)
        assertEquals("expense", big.type)
    }

    @Test
    fun zeroAmountIsIgnored() {
        assertIgnored("微信支付\n支付成功\n¥0.00")
    }

    // ------------------------------------------------------------------
    // refund：退款 / 部分退款 / 关联原单
    // ------------------------------------------------------------------

    @Test
    fun partialRefundWithRelatedTxn() {
        val r = p(
            "微信支付\n退款成功\n退款金额¥20.00\n交易单号:420000202612200001\n原交易单号:420000202612100009"
        )
        assertEquals("refund", r.kind)
        assertTrue(r.isRefund)
        assertEquals("income", r.type)
        assertEquals("refund", r.direction)
        assertEquals(2000L, r.amountCents)
        assertEquals("退款", r.category)
        assertEquals("420000202612200001", r.serialNo)
        assertEquals("420000202612100009", r.relatedTxnNo)
        assertFalse(r.excludeFromLedger)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun fullRefundIsIncomeRefund() {
        val r = p("微信支付\n已全额退款¥50.00")
        assertEquals("refund", r.kind)
        assertTrue(r.isRefund)
        assertEquals("income", r.type)
        assertEquals("refund", r.direction)
        assertEquals(5000L, r.amountCents)
        assertEquals("退款", r.category)
        assertEquals("income", r.category.let { if (it == "退款") "income" else it })
    }

    @Test
    fun refundFailedIsIgnored() {
        assertIgnored("微信支付\n退款失败\n¥50.00")
    }

    @Test
    fun refundInProgressIsIgnored() {
        assertIgnored("微信支付\n退款申请已提交\n¥50.00")
        assertIgnored("支付宝\n退款处理中 ¥30.00")
        assertIgnored("微信支付\n退款审核中\n¥30.00")
    }

    // ------------------------------------------------------------------
    // 失败 / 取消 / 待支付 / 非支付通知
    // ------------------------------------------------------------------

    @Test
    fun failedOrCancelledPaymentsAreIgnored() {
        assertIgnored("微信支付\n支付失败\n¥25.00")
        assertIgnored("支付宝\n交易已取消\n¥10.00")
        assertIgnored("微信支付\n订单已关闭\n¥10.00")
        assertIgnored("支付宝\n未支付成功 ¥10.00")
        assertIgnored("微信支付\n交易关闭 ¥10.00")
        assertIgnored("微信支付\n订单关闭 ¥10.00")
        assertIgnored("招商银行\n扣款失败 金额25.00元")
    }

    @Test
    fun pendingPaymentsAreIgnored() {
        assertIgnored("微信支付\n待支付\n¥25.00")
        assertIgnored("支付宝\n等待付款 ¥9.90")
        assertIgnored("请尽快支付¥25.00")
        assertIgnored("微信支付\n等待支付 ¥5.00")
    }

    @Test
    fun nonPaymentTextIsIgnored() {
        assertIgnored("")
        assertIgnored("   ")
        assertIgnored("你好，今天天气不错")
        assertIgnored("您的验证码是123456，请勿泄露")
        assertIgnored("微信\n张三: 明天一起吃饭吗")
        assertIgnored("支付宝\n蚂蚁森林能量已收取")
    }

    @Test
    fun datetimeIsNotTreatedAsMoney() {
        // 没有可用金额 → 不猜数字（日期/时间被剔除，不能把 2026 或 10 当扣款金额；p() 要求非 null，此处直接断言 parse 为 null）
        assertNull(PaymentParser.parse("微信支付\n自动扣款\n2026-12-20 10:30:00\n会员续费"))
        assertNull(PaymentParser.parse("微信支付\n自动扣款\n2026-12-20 10:30:00"))
        assertNull(PaymentParser.parse("自动扣款\n定时扣款\n10:30:00\n续费"))
    }

    @Test
    fun dateTimeRemovedBeforeAmountExtraction() {
        val r = p("微信支付\n支付成功\n2026-12-20 21:15:30\n¥30.00")
        assertEquals(3000L, r.amountCents)
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
    }

    // ------------------------------------------------------------------
    // red_packet：红包（待补金额 / 已知金额 / 发出 / 存入零钱）
    // ------------------------------------------------------------------

    @Test
    fun redPacketNeedsAmountWhenAmountHidden() {
        val r = p("微信\n你收到一个红包\n微信红包")
        assertEquals("red_packet", r.kind)
        assertTrue(r.needsAmount)
        assertEquals(0L, r.amountCents)
        assertEquals(0L, r.redPacketCents)
        assertEquals(0L, r.couponCents)
        assertFalse(r.excludeFromLedger)
        assertFalse(r.writesTransaction)
        assertEquals("income", r.type)
        assertEquals("income", r.direction)
        assertEquals("红包", r.category)
        assertNull(r.actualPaidCents)
        assertTrue(r.appliedRules.any { it.contains("red_packet_needs_amount") })
    }

    @Test
    fun redPacketReceivedWithAmount() {
        val r = p("微信\n你领取了张三的红包\n¥5.00")
        assertEquals("red_packet", r.kind)
        assertEquals("income", r.type)
        assertEquals("income", r.direction)
        assertFalse(r.needsAmount)
        assertEquals(500L, r.amountCents)
        assertEquals(500L, r.redPacketCents)
        assertTrue(r.writesTransaction)
        assertEquals("红包", r.category)
        assertEquals("张三", r.counterparty)
        assertEquals("张三", r.merchant)
    }

    @Test
    fun redPacketSentNeedsAmountWhenUnknown() {
        val r = p("微信\n你发了一个红包\n红包金额待对方领取")
        assertEquals("red_packet", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertTrue(r.needsAmount)
        assertEquals(0L, r.amountCents)
        assertFalse(r.writesTransaction)
        assertFalse(r.excludeFromLedger)
        assertEquals("红包", r.category)
        assertNull(r.counterparty)
    }

    @Test
    fun redPacketSentWithKnownAmount() {
        val r = p("微信\n你已发出一个红包\n红包金额¥66.00")
        assertEquals("red_packet", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertFalse(r.needsAmount)
        assertEquals(6600L, r.amountCents)
        assertEquals(6600L, r.redPacketCents)
        assertEquals("红包", r.category)
    }

    @Test
    fun redPacketDepositedToBalance() {
        val r = p("微信支付\n红包已存入零钱\n¥6.66")
        assertEquals("red_packet", r.kind)
        assertEquals("income", r.type)
        assertEquals("income", r.direction)
        assertFalse(r.needsAmount)
        assertEquals(666L, r.amountCents)
        assertEquals(666L, r.redPacketCents)
        assertEquals("红包", r.category)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun redPacketNeedsAmountFlagIsConsistentWithWritesTransaction() {
        val needs = p("微信\n你收到一个红包\n微信红包")
        assertTrue(needs.needsAmount)
        assertFalse(needs.writesTransaction)
        val known = p("微信\n你收到一个红包\n¥8.88")
        assertFalse(known.needsAmount)
        assertTrue(known.writesTransaction)
        assertEquals(888L, known.amountCents)
        assertEquals("red_packet", known.kind)
        assertEquals("income", known.type)
    }

    // ------------------------------------------------------------------
    // auto_debit：自动扣款 / 续费
    // ------------------------------------------------------------------

    @Test
    fun autoDebitVideoMembership() {
        val r = p("微信支付\n已自动扣款¥25.00\n腾讯视频VIP会员连续包月")
        assertEquals("auto_debit", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertEquals(2500L, r.amountCents)
        assertEquals("会员订阅", r.category)
        assertTrue(r.writesTransaction)
        assertFalse(r.excludeFromLedger)
        assertFalse(r.needsAmount)
    }

    @Test
    fun autoDebitMusicMembership() {
        val r = p("支付宝\n自动续费扣款成功\n¥19.90\n网易云音乐黑胶VIP")
        assertEquals("auto_debit", r.kind)
        assertEquals("expense", r.type)
        assertEquals(1990L, r.amountCents)
        assertEquals("会员订阅", r.category)
    }

    @Test
    fun autoDebitTelecom() {
        val r = p("中国移动\n自动扣款\n话费¥50.00")
        assertEquals("auto_debit", r.kind)
        assertEquals("expense", r.type)
        assertEquals(5000L, r.amountCents)
        assertEquals("通讯", r.category)
    }

    @Test
    fun autoDebitUtility() {
        val r = p("支付宝\n电费自动缴费¥86.50")
        assertEquals("auto_debit", r.kind)
        assertEquals("expense", r.type)
        assertEquals(8650L, r.amountCents)
        assertEquals("居家", r.category)
    }

    @Test
    fun autoDebitPlainNumberAmount() {
        val r = p("微信支付\n自动扣款15\n会员续费")
        assertEquals("auto_debit", r.kind)
        assertEquals("expense", r.type)
        assertEquals(1500L, r.amountCents)
        assertEquals("会员订阅", r.category)
    }

    @Test
    fun autoDebitBankSmsBody() {
        val body = "【招商银行】您尾号1234的储蓄卡12月20日10:30自动扣款25.00元，余额1000.00元。"
        val r = p(body)
        assertEquals("auto_debit", r.kind)
        assertEquals("expense", r.type)
        assertEquals(2500L, r.amountCents) // 取扣款金额，不取余额
        assertEquals("自动扣款", r.category)
        assertTrue(r.writesTransaction)
    }

    // ------------------------------------------------------------------
    // internal_move：内部划转只写事件、不计收支
    // ------------------------------------------------------------------

    @Test
    fun internalMoveCreditCardRepayment() {
        val r = p("招商银行信用卡\n还款成功\n¥1,200.00")
        assertEquals("internal_move", r.kind)
        assertTrue(r.excludeFromLedger)
        assertFalse(r.writesTransaction)
        assertFalse(r.needsAmount)
        assertEquals(120000L, r.amountCents)
        assertEquals("unknown", r.direction)
        assertEquals("还款", r.category)
        assertFalse(r.isRefund)
    }

    @Test
    fun internalMoveWithdraw() {
        val r = p("支付宝\n零钱提现\n提现到银行卡\n¥500.00")
        assertEquals("internal_move", r.kind)
        assertTrue(r.excludeFromLedger)
        assertFalse(r.writesTransaction)
        assertEquals(50000L, r.amountCents)
        assertEquals("unknown", r.direction)
        assertEquals("理财", r.category)
    }

    @Test
    fun internalMoveYuEBaoTransferIn() {
        val r = p("支付宝\n余额宝转入¥1000.00")
        assertEquals("internal_move", r.kind)
        assertTrue(r.excludeFromLedger)
        assertFalse(r.writesTransaction)
        assertEquals(100000L, r.amountCents)
        assertEquals("unknown", r.direction)
        assertEquals("理财", r.category)
    }

    @Test
    fun internalMoveBalanceTopup() {
        val r = p("微信支付\n零钱充值成功\n¥200.00")
        assertEquals("internal_move", r.kind)
        assertTrue(r.excludeFromLedger)
        assertFalse(r.writesTransaction)
        assertEquals(20000L, r.amountCents)
        assertEquals("unknown", r.direction)
        assertEquals("理财", r.category)
    }

    @Test
    fun internalMoveOwnAccountTransfer() {
        val r = p("招商银行\n本人账户互转\n¥1,000.00")
        assertEquals("internal_move", r.kind)
        assertTrue(r.excludeFromLedger)
        assertFalse(r.writesTransaction)
        assertEquals(100000L, r.amountCents)
        assertEquals("unknown", r.direction)
    }

    @Test
    fun internalMoveWithoutAmountIsIgnored() {
        assertIgnored("支付宝\n余额宝转入\n成功")
        assertIgnored("支付宝\n余额宝转入\n2026-12-20 09:00")
    }

    // ------------------------------------------------------------------
    // transfer：转出 / 转入 / 群收款 AA
    // ------------------------------------------------------------------

    @Test
    fun transferOutToCounterparty() {
        val r = p("支付宝\n已向张三转账¥100.00")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertEquals(10000L, r.amountCents)
        assertEquals("转账", r.category)
        assertEquals("张三", r.counterparty)
        assertEquals("张三", r.merchant)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun transferInFromCounterparty() {
        val r = p("支付宝\n张三向你转账¥200.00\n已到账")
        assertEquals("transfer", r.kind)
        assertEquals("income", r.type)
        assertEquals("income", r.direction)
        assertEquals(20000L, r.amountCents)
        assertEquals("转账", r.category)
        assertEquals("张三", r.counterparty)
    }

    @Test
    fun transferSuccessOutWithNoCounterpartyKeyword() {
        val r = p("微信支付\n您已成功转账¥50.00")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertEquals(5000L, r.amountCents)
        assertEquals("转账", r.category)
        assertNull(r.counterparty)
    }

    @Test
    fun groupAAReceipt() {
        val r = p("微信支付\n群收款\n你已收到群收款¥33.00")
        assertEquals("transfer", r.kind)
        assertEquals("income", r.type)
        assertEquals("income", r.direction)
        assertEquals(3300L, r.amountCents)
        assertEquals("转账", r.category)
    }

    @Test
    fun groupAAPaymentOut() {
        val r = p("微信支付\n向群收款发起付款\n¥20.00")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertEquals(2000L, r.amountCents)
        assertEquals("转账", r.category)
    }

    // ------------------------------------------------------------------
    // 银行短信 / 去重 / 快速过滤
    // ------------------------------------------------------------------

    @Test
    fun bankSmsSpendingParsed() {
        val body = "【中国工商银行】您尾号5678的借记卡12月20日10:30支出(消费)25.00元，余额1000.00元。"
        val r = p(body)
        assertEquals("payment", r.kind)
        assertEquals("expense", r.type)
        assertEquals(2500L, r.amountCents)
        assertEquals("", r.category) // 银行短信无分类关键词 → 空分类 + 低置信度
        assertTrue(r.categoryConfidence < 0.5)
        assertEquals("parser", r.categorySource)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun dedupBySerialIgnoresMinuteBucket() {
        val body = "微信支付\n支付成功\n¥25.50\n交易单号:420000202612200009"
        val r1 = p(body)
        val r2 = p(body)
        assertEquals("420000202612200009", r1.serialNo)
        assertEquals(2550L, r1.amountCents)
        val src1 = PaymentParser.dedupSource(r1, "com.tencent.mm", 100L)
        assertEquals("serial|com.tencent.mm|payment|420000202612200009", src1)
        assertEquals(src1, PaymentParser.dedupSource(r2, "com.tencent.mm", 200L))
        assertNotEquals(src1, PaymentParser.dedupSource(r2, "com.eg.android.AlipayGphone", 200L))
        val other = p("微信支付\n支付成功\n¥25.50\n交易单号:420000202612200010")
        assertNotEquals(src1, PaymentParser.dedupSource(other, "com.tencent.mm", 100L))
    }

    @Test
    fun serialFromLongDigitsWithoutLabel() {
        val r = p("支付宝\n支付成功¥10.00\n4200002026122000012345")
        assertEquals("4200002026122000012345", r.serialNo)
        assertEquals(1000L, r.amountCents)
        assertEquals("payment", r.kind)
    }

    @Test
    fun dedupFallbackByMinuteBucket() {
        val r = p("微信支付\n支付成功\n¥25.50\n美团外卖")
        assertNull(r.serialNo)
        val src100 = PaymentParser.dedupSource(r, "com.tencent.mm", 100L)
        assertEquals("fallback|com.tencent.mm|payment|expense|2550|微信支付|100", src100)
        assertEquals(src100, PaymentParser.dedupSource(r, "com.tencent.mm", 100L))
        assertNotEquals(src100, PaymentParser.dedupSource(r, "com.tencent.mm", 101L))
        val otherAmount = p("微信支付\n支付成功\n¥25.51\n美团外卖")
        assertNotEquals(src100, PaymentParser.dedupSource(otherAmount, "com.tencent.mm", 100L))
    }

    @Test
    fun dedupHashIsSha256OfSource() {
        val r = p("微信支付\n支付成功\n¥25.50\n美团外卖")
        val h = PaymentParser.dedupHash(r, "com.tencent.mm", 100L)
        assertEquals(PaymentParser.sha256Hex(PaymentParser.dedupSource(r, "com.tencent.mm", 100L)), h)
        assertEquals(64, h.length)
        assertTrue(Regex("^[0-9a-f]{64}$").matches(h))
    }

    @Test
    fun looksLikePaymentCases() {
        assertTrue(PaymentParser.looksLikePayment("微信支付", "支付成功 ¥25.50"))
        assertTrue(PaymentParser.looksLikePayment("银行短信", "您尾号1234储蓄卡消费25元"))
        assertTrue(PaymentParser.looksLikePayment("", "到账通知 100元"))
        assertTrue(PaymentParser.looksLikePayment("微信支付", "退款成功 ¥20"))
        assertTrue(PaymentParser.looksLikePayment("微信", "你收到一个红包"))
        assertFalse(PaymentParser.looksLikePayment("微信支付", "支付失败 ¥25"))
        assertFalse(PaymentParser.looksLikePayment("微信支付", "待支付 ¥25"))
        assertFalse(PaymentParser.looksLikePayment("", "你好"))
        assertFalse(PaymentParser.looksLikePayment(null, null))
        assertFalse(PaymentParser.looksLikePayment("", ""))
    }

    // ------------------------------------------------------------------
    // Result 模型不变量
    // ------------------------------------------------------------------

    @Test
    fun resultInvariants() {
        val coupon = p("微信支付\n订单金额30.00元\n优惠券5.00元")
        assertNotEquals(coupon.amountCents, coupon.couponCents)
        assertEquals(2500L, coupon.amountCents)
        val refund = p("微信支付\n退款金额¥20.00")
        assertEquals("refund", refund.direction)
        assertTrue(refund.isRefund)
        val internal = p("支付宝\n余额宝转入¥1000.00")
        assertTrue(internal.excludeFromLedger)
        assertFalse(internal.writesTransaction)
        assertFalse(internal.needsAmount)
        val red = p("微信\n你收到一个红包\n微信红包")
        assertTrue(red.needsAmount)
        assertFalse(red.writesTransaction)
        assertFalse(red.excludeFromLedger)
        val unknownDefault = PaymentParser.Result("t", 100L, "其他", "expense", "t")
        assertEquals("payment", unknownDefault.kind)
        assertEquals("expense", unknownDefault.direction)
        assertTrue(unknownDefault.writesTransaction)
        assertFalse(unknownDefault.needsReview)
        assertEquals(1.0, unknownDefault.categoryConfidence, 0.0001)
        assertEquals("parser", unknownDefault.categorySource)
    }

    // ------------------------------------------------------------------
    // 个人转账规则（v1.9 第 2 节）：微信聊天型 [转账] / 支付宝 / 银行 / AA 群收款
    // ------------------------------------------------------------------

    @Test
    fun wechatChatTransferBracketPlainAmountIsAmbiguousReview() {
        val r = p("张三\n[转账] 100.00")
        assertEquals("transfer", r.kind)
        assertEquals(10000L, r.amountCents)
        assertTrue(r.needsReview)
        assertFalse(r.needsAmount)
        assertEquals("unknown", r.direction)
        assertEquals("expense", r.type) // 中性占位，方向未知
        assertFalse(r.writesTransaction)
        assertEquals("转账", r.category)
        assertEquals("张三", r.counterparty)
        assertTrue(r.appliedRules.contains("transfer_ambiguous_review"))
        assertTrue(r.appliedRules.contains("transfer_personal_chat"))
        assertTrue(r.appliedRules.contains("rule_version:${ruleVersion()}"))
    }

    @Test
    fun wechatChatTransferCurrencySymbolAndAmount() {
        val yen = p("张三\n[转账] ¥100.00\n你已收款")
        assertEquals("transfer", yen.kind)
        assertEquals(10000L, yen.amountCents)
        assertEquals("income", yen.type)
        assertEquals("income", yen.direction)
        assertFalse(yen.needsReview)
        assertTrue(yen.writesTransaction)
        val rmb = p("张三\n[转账] RMB 1,234.56\n已收款")
        assertEquals("transfer", rmb.kind)
        assertEquals(123456L, rmb.amountCents)
        assertEquals("income", rmb.direction)
        assertTrue(rmb.writesTransaction)
    }

    @Test
    fun wechatChatTransferNoAmountReturnsNeedsAmountResult() {
        val r = p("张三\n[转账]")
        assertEquals("transfer", r.kind)
        assertTrue(r.needsAmount)
        assertTrue(r.needsReview)
        assertEquals(0L, r.amountCents)
        assertNull(r.actualPaidCents)
        assertFalse(r.writesTransaction)
        assertEquals("unknown", r.direction)
        assertTrue(r.appliedRules.any { it.contains("transfer_needs_amount") })
        assertTrue(r.appliedRules.contains("transfer_ambiguous_review"))
    }

    @Test
    fun wechatChatTransferReceivedAndAccepted() {
        val received = p("张三\n[转账] 100.00\n你已收款")
        assertEquals("income", received.direction)
        assertEquals(10000L, received.amountCents)
        assertTrue(received.writesTransaction)
        assertEquals("张三", received.counterparty)

        val accepted = p("张三\n[转账] 100.00\n已被接收")
        assertEquals("transfer", accepted.kind)
        assertEquals("expense", accepted.direction)
        assertEquals(10000L, accepted.amountCents)
        assertFalse(accepted.needsReview)
        assertTrue(accepted.writesTransaction)
    }

    @Test
    fun wechatChatTransferToCounterpartyIsExpense() {
        val r = p("张三\n转账给李四 100.00")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.type)
        assertEquals("expense", r.direction)
        assertEquals(10000L, r.amountCents)
        assertEquals("李四", r.counterparty)
        assertFalse(r.needsReview)
        assertTrue(r.writesTransaction)
        assertTrue(r.appliedRules.contains("transfer_out"))
    }

    @Test
    fun wechatPersonalReceiptWithoutTransferWord() {
        val r = p("张三\n你已收款 100.00")
        assertEquals("transfer", r.kind)
        assertEquals("income", r.direction)
        assertEquals(10000L, r.amountCents)
        assertEquals("张三", r.counterparty)
        assertTrue(r.writesTransaction)
        assertTrue(r.appliedRules.contains("transfer_personal_chat"))
    }

    @Test
    fun wechatChatTransferThousandsSeparatorWithReceipt() {
        val r = p("张三\n[转账] 1,234.56\n已收款")
        assertEquals("transfer", r.kind)
        assertEquals(123456L, r.amountCents)
        assertEquals("income", r.direction)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun alipayTransferSuccessIsExpenseWithCounterparty() {
        val r = p("支付宝\n转账成功\n¥100.00\n收款方:张三")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.direction)
        assertEquals("expense", r.type)
        assertEquals(10000L, r.amountCents)
        assertEquals("张三", r.counterparty)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun alipayYouTransferredToCounterparty() {
        val r = p("支付宝\n你已转账给张三¥88.50")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.direction)
        assertEquals(8850L, r.amountCents)
        assertEquals("张三", r.counterparty)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun alipayReceivedTransferFromCounterparty() {
        val r = p("支付宝\n收到张三的转账\n¥200.00")
        assertEquals("transfer", r.kind)
        assertEquals("income", r.direction)
        assertEquals("income", r.type)
        assertEquals(20000L, r.amountCents)
        assertEquals("张三", r.counterparty)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun alipayPhoneNumberTransfer() {
        val success = p("支付宝\n手机号转账成功\n金额100.00元")
        assertEquals("transfer", success.kind)
        assertEquals("expense", success.direction)
        assertEquals(10000L, success.amountCents)
        assertTrue(success.writesTransaction)

        val ambiguous = p("支付宝\n手机号转账 100.00")
        assertEquals("transfer", ambiguous.kind)
        assertEquals(10000L, ambiguous.amountCents)
        assertTrue(ambiguous.needsReview)
        assertEquals("unknown", ambiguous.direction)
        assertFalse(ambiguous.writesTransaction)
    }

    @Test
    fun alipayAAReceiptAndGroupCollection() {
        val receipt = p("支付宝\nAA收款\n你已收到AA收款¥30.00")
        assertEquals("transfer", receipt.kind)
        assertEquals("income", receipt.direction)
        assertEquals(3000L, receipt.amountCents)
        assertTrue(receipt.writesTransaction)

        val initiated = p("微信支付\n发起AA收款\n¥120.00")
        assertEquals("transfer", initiated.kind)
        assertEquals(12000L, initiated.amountCents)
        assertTrue(initiated.needsReview)
        assertEquals("unknown", initiated.direction)
        assertFalse(initiated.writesTransaction)
    }

    @Test
    fun wechatGroupCollectionReceivedAndPaid() {
        val received = p("微信支付\n群收款\n你已收到群收款¥33.00")
        assertEquals("income", received.direction)
        assertEquals(3300L, received.amountCents)
        assertTrue(received.writesTransaction)

        val paid = p("微信支付\n向群收款发起付款\n¥20.00")
        assertEquals("expense", paid.direction)
        assertEquals(2000L, paid.amountCents)
        assertFalse(paid.needsReview)
        assertTrue(paid.writesTransaction)
    }

    @Test
    fun bankTransferOutAndIn() {
        val out = p("【招商银行】您尾号1234的储蓄卡12月20日10:30转出100.00元，余额1000.00元。")
        assertEquals("transfer", out.kind)
        assertEquals("expense", out.direction)
        assertEquals(10000L, out.amountCents)
        assertFalse(out.needsReview)
        assertTrue(out.writesTransaction)
        assertTrue(out.appliedRules.contains("transfer_bank_keyword"))

        val inc = p("【招商银行】您尾号1234的储蓄卡12月20日10:30转入200.00元，余额1200.00元。")
        assertEquals("transfer", inc.kind)
        assertEquals("income", inc.direction)
        assertEquals(20000L, inc.amountCents)
        assertTrue(inc.writesTransaction)
    }

    @Test
    fun bankRemittanceOutWithThousandsSeparator() {
        val r = p("【工商银行】向张三汇款1,000.00元")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.direction)
        assertEquals(100000L, r.amountCents)
        assertEquals("张三", r.counterparty)
        assertTrue(r.writesTransaction)
    }

    @Test
    fun bankBalanceIsNotTreatedAsTransferAmount() {
        val r = p("【招商银行】余额1000.00元，转出100.00元")
        assertEquals("transfer", r.kind)
        assertEquals("expense", r.direction)
        assertEquals(10000L, r.amountCents)
    }

    @Test
    fun bankTransferIncomeAndExpenseWording() {
        val income = p("【建设银行】转账收入 500.00元")
        assertEquals("transfer", income.kind)
        assertEquals("income", income.direction)
        assertEquals(50000L, income.amountCents)
        assertTrue(income.writesTransaction)

        val expense = p("【建设银行】转账支出 300.00元")
        assertEquals("transfer", expense.kind)
        assertEquals("expense", expense.direction)
        assertEquals(30000L, expense.amountCents)
        assertTrue(expense.writesTransaction)
    }

    @Test
    fun transferAmbiguousDirectionNeverWritesTransaction() {
        val cases = listOf(
            "张三\n[转账] ¥50.00",
            "微信\n张三\n[转账] 50.00",
            "支付宝\n手机号转账 50.00",
        )
        for (body in cases) {
            val r = p(body)
            assertEquals("kind for [$body]", "transfer", r.kind)
            assertTrue("needsReview for [$body]", r.needsReview)
            assertEquals("direction for [$body]", "unknown", r.direction)
            assertFalse("writesTransaction for [$body]", r.writesTransaction)
            assertTrue("rule tag for [$body]", r.appliedRules.contains("transfer_ambiguous_review"))
        }
    }

    @Test
    fun transferFailureCancelAndPendingAreNotParsed() {
        assertIgnored("张三\n[转账] 100.00\n转账失败")
        assertIgnored("支付宝\n转账已取消\n¥100.00")
        assertIgnored("【招商银行】汇款失败 金额500.00元")
        assertIgnored("【招商银行】转出失败 金额500.00元")
        assertIgnored("微信\n张三\n[转账] 100.00\n待确认收款")
        assertIgnored("支付宝\n等待对方收款\n¥100.00")
        assertIgnored("微信\n张三\n待对方确认收款 ¥100.00")
    }

    @Test
    fun looksReviewableCapturesUnparsedPaymentLikeNotifications() {
        assertTrue(PaymentParser.looksReviewable("张三\n[转账]"))
        assertTrue(PaymentParser.looksReviewable("支付宝\n等待对方收款\n¥100.00"))
        assertTrue(PaymentParser.looksReviewable("某App\n收款 100.00元"))
        assertFalse(PaymentParser.looksReviewable("张三\n[转账] 100.00\n转账失败"))
        assertFalse(PaymentParser.looksReviewable("【招商银行】您尾号1234的储蓄卡余额1000.00元"))
        assertFalse(PaymentParser.looksReviewable("【招商银行】您的验证码是123456，请勿泄露"))
        assertFalse(PaymentParser.looksReviewable("微信支付\n优惠券已到账\n满100减20元"))
        assertFalse(PaymentParser.looksReviewable("微信支付\n待支付\n¥25.00"))
        assertFalse(PaymentParser.looksReviewable("你好，今天天气不错"))
    }

    @Test
    fun extractAmountCentsForUnparsedNotifications() {
        assertEquals(10000L, PaymentParser.extractAmountCents("张三\n[转账] 100.00"))
        assertEquals(123456L, PaymentParser.extractAmountCents("转账给张三 1,234.56"))
        assertEquals(2500L, PaymentParser.extractAmountCents("【招商银行】尾号1234余额1000.00元，消费25.00元"))
        assertNull(PaymentParser.extractAmountCents("您的验证码是123456"))
        assertNull(PaymentParser.extractAmountCents(""))
    }

    // ------------------------------------------------------------------
    // v2.0：银行营销/广告过滤（15+ 条营销文案全部不入账/不进待核对）
    // ------------------------------------------------------------------

    @Test
    fun bankMarketingTextsAreNeverParsedOrReviewable() {
        val marketingCases = listOf(
            // 1 账单已出 + 应还 + 可申请分期
            "尾号1234信用卡本期账单已出，应还¥5,000.00，可申请分期",
            "【XX银行】您尾号1234信用卡本期账单已出，应还¥5,000.00，可申请分期",
            // 2 消费立减优惠待领取
            "您有一笔消费立减20元优惠待领取",
            "支付宝 立减20元 优惠待领取 点击领取",
            // 3 额度提升
            "您的额度已提升至¥50,000，点击查看",
            "【XX银行】恭喜您信用额度提升至50000元，点击查看详情",
            // 4 积分兑换
            "积分可兑换¥30话费券",
            "您有8800积分可兑换好礼，回复TD退订",
            // 5 最低还款 / 分期利率
            "本月账单最低还款¥500.00，分期利率低至0.35%",
            "【XX银行】本期账单可办理分期，分期利率低至0.3%，回复TD退订",
            // 6 免息 / 抽奖 / 活动
            "刷卡免息30天，参与活动抽奖赢好礼",
            "消费满100元可参与抽奖，100%中奖，点击领取",
            // 7 授信 / 借款 / 开通 / 推荐
            "您的授信额度¥200,000，借款利率低至3.6%，推荐办理开通",
            "推荐您办理XX信用卡，开通即送积分，回复T退订",
            // 8 还款提醒（未扣款）
            "温馨提示：您的信用卡账单应还¥1,200.00即将到期，请及时还款",
            "您的还款日临近，最低还款¥120.00，可申请分期",
            // 9 营销活动+领券
            "银行App活动中心：每日抽奖，立减金待领取",
            "首次开通电子账户，领取20元优惠券",
        )
        assertEquals(18, marketingCases.size)
        for (body in marketingCases) {
            val parsed = PaymentParser.parse(body)
            assertNull("营销文案不应解析成功: [$body] 实际=$parsed", parsed)
            assertFalse("营销文案不应进入待核对: [$body]", PaymentParser.looksReviewable(body))
            // 带银行/短信通道 + 106 服务号也不能绕过（无强交易证据）
            assertNull("营销文案(短信通道)不应解析: [$body]", PaymentParser.parse(body, channel = "sms", sender = "106900123456"))
            assertNull("营销文案(银行通道)不应解析: [$body]", PaymentParser.parse(body, channel = "bank_app"))
            assertFalse("营销文案(服务号)不应进入待核对: [$body]", PaymentParser.looksReviewable(body, channel = "sms", sender = "106900123456"))
        }
    }

    @Test
    fun realTransactionsWithEvidenceStillParse() {
        // 真实交易即使带营销词（如优惠/立减/分期商户名）也能解析：存在强交易证据词
        val realCases = listOf(
            "微信支付\n支付成功\n¥25.50\n美团外卖" to 2550L,
            "支付宝\n付款成功\n实付¥18.80\n收款方:滴滴出行" to 1880L,
            "微信支付\n支付成功¥25.00\n立减¥5.00\n海底捞火锅" to 2500L,
            "【中国工商银行】您尾号5678的借记卡12月20日10:30支出(消费)25.00元，余额1000.00元。" to 2500L,
            "【招商银行】您尾号1234的储蓄卡12月20日10:30自动扣款25.00元，余额1000.00元。" to 2500L,
            "支付宝\n退款成功\n退款金额¥20.00" to 2000L,
            "【建设银行】转账支出 300.00元" to 30000L,
            "微信支付\n您已成功转账¥50.00" to 5000L,
        )
        for ((body, expected) in realCases) {
            val r = PaymentParser.parse(body)
            assertNotNull("真实交易应可解析: [$body]", r)
            assertEquals("amount for [$body]", expected, r!!.amountCents)
            assertTrue("writesTransaction for [$body]", r.writesTransaction)
        }
    }

    @Test
    fun channelGateRequiresEvidenceAndAmountForSmsAndBankAndServiceNumber() {
        // 短信/银行通道：无交易证据词 → 丢弃（即使有金额/银行词）
        assertNull(PaymentParser.parse("【招商银行】您尾号1234的储蓄卡余额1000.00元，消费25.00元", channel = "sms"))
        assertNull(PaymentParser.parse("【XX银行】您尾号1234信用卡本月账单¥5,000.00", channel = "bank_app"))
        // 有证据词但无明确金额 → 丢弃
        assertNull(PaymentParser.parse("【招商银行】您尾号1234的储蓄卡支付成功", channel = "sms"))
        // 有证据词 + 明确金额 → 正常解析
        val sms = p2("【招商银行】您尾号1234的储蓄卡12月20日10:30自动扣款25.00元，余额1000.00元。", "sms")
        assertEquals(2500L, sms.amountCents)
        assertEquals("auto_debit", sms.kind)
        val bank = p2("【中国工商银行】您尾号5678的借记卡12月20日10:30支出(消费)25.00元，余额1000.00元。", "bank_app")
        assertEquals(2500L, bank.amountCents)
        // 1069/1065/106 服务号：无证据词 → 丢弃；有证据词+金额 → 解析
        assertNull(PaymentParser.parse("106900123456", sender = "106900123456"))
        assertNull(PaymentParser.parse("您的额度已提升至¥50,000", sender = "106900123456"))
        val service = PaymentParser.parse("您的借记卡尾号1234消费25.00元，支付成功", channel = "sms", sender = "10655000123456")
        assertNotNull(service)
        assertEquals(2500L, service!!.amountCents)
        assertNull(PaymentParser.parse("【106900123456】您有一笔消费立减20元优惠待领取"))
        // WeChat 等非银行通道不受强证据闸门限制（保持既有行为）
        val wechat = p("微信支付\n支付成功\n¥25.50\n美团外卖")
        assertEquals(2550L, wechat.amountCents)
        // 红包/转账等原有语义不被服务号/通道误杀
        assertTrue(PaymentParser.looksReviewable("张三\n[转账]"))
        assertFalse(PaymentParser.looksReviewable("尾号1234信用卡本期账单已出，应还¥5,000.00，可申请分期", channel = "sms", sender = "106900123456"))
    }

    @Test
    fun amountSemanticsExcludedForBalanceDueLimitRatePointsAndCoupon() {
        // 应还/额度/积分/利率 后的数字不得当作交易金额
        val cases = listOf(
            "【银行】应还¥5,000.00，额度提升至¥50,000，利率3.5%，积分可兑换¥30",
            "最低还款¥500.00，分期利率0.35%，优惠¥20",
            "可用额度¥8,888.00，本期应还¥1,200.00",
        )
        for (body in cases) {
            val r = PaymentParser.parse(body)
            assertNull("仅含非交易语义金额不得解析为交易: [$body] 实际=$r", r)
        }
        // 同时存在真实交易金额与应还/额度时，只取真实金额
        val r = p("【招商银行】您尾号1234的储蓄卡12月20日10:30支出25.00元，可用额度¥50,000.00，积分可兑换¥30，余额1000.00元。")
        assertEquals(2500L, r.amountCents)
        val r2 = p("支付宝\n支付成功¥30.00\n优惠¥5.00\n实际支付¥25.00")
        assertEquals(2500L, r2.amountCents)
        assertEquals(500L, r2.couponCents)
    }

    @Test
    fun categoryConfidenceAndCandidatesFlow() {
        val food = p("微信支付\n支付成功\n¥25.50\n美团外卖")
        assertEquals("餐饮", food.category)
        assertTrue(food.categoryConfidence >= 0.85)
        assertEquals("parser", food.categorySource)
        assertTrue(food.candidateCategories.contains("餐饮"))

        val transfer = p("支付宝\n已向张三转账¥100.00")
        assertEquals("转账", transfer.category)
        assertEquals(1.0, transfer.categoryConfidence, 0.0001)
        assertEquals(listOf("转账"), transfer.candidateCategories)

        val low = p("微信支付\n支付成功\n¥12.00\n商户:某某商贸")
        assertEquals("", low.category)
        assertTrue(low.categoryConfidence < 0.5)
        assertEquals("parser", low.categorySource)
        assertTrue(low.appliedRules.contains("category_low_confidence"))

        val income = p("支付宝\n收款到账\n收款金额¥200.00")
        assertEquals("收入", income.category)
        assertTrue(income.categoryConfidence >= 0.75)
    }

    @Test
    fun bankCardTransferSmsAndAppNotificationsAreParsed() {
        val out1 = p2("【工商银行】您尾号1234卡12月22日11:20跨行转账500.00元，对方户名：张三，余额1,200.00元。", "sms")
        assertEquals("transfer", out1.kind)
        assertEquals("expense", out1.type)
        assertEquals(50000L, out1.amountCents)
        assertTrue(out1.writesTransaction)

        val out2 = p2("【招商银行】您账户1234于12月22日11:20网银转账人民币1,000.00元，收款人：李四，余额2,000.00元。", "bank_app")
        assertEquals("transfer", out2.kind)
        assertEquals("expense", out2.type)
        assertEquals(100000L, out2.amountCents)
        assertTrue(out2.writesTransaction)

        val out3 = p2("【建设银行】12月22日向北京某某科技有限公司转账2,500.00元，余额8,000.00元。", "sms")
        assertEquals("transfer", out3.kind)
        assertEquals("expense", out3.type)
        assertEquals(250000L, out3.amountCents)
        assertTrue(out3.writesTransaction)

        val in1 = p2("【中国银行】您尾号5678借记卡12月22日11:20他行汇入人民币800.00元，余额1,800.00元。", "sms")
        assertEquals("transfer", in1.kind)
        assertEquals("income", in1.type)
        assertEquals(80000L, in1.amountCents)
        assertTrue(in1.writesTransaction)
    }

    private fun p2(body: String, channel: String, sender: String? = null): PaymentParser.Result =
        PaymentParser.parse(body, channel = channel, sender = sender)
            ?: throw AssertionError("应该能解析但返回 null: $body")
}
