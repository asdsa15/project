package com.lifeos.lifeos_app

import java.math.BigDecimal
import java.util.Locale

/**
 * 纯 Kotlin 支付通知解析器（不依赖 Android / org.json，可在普通 JVM 上直接验证）。
 *
 * 处理顺序：渠道/银行短信识别 -> 交易状态闸门（等待付款/关闭/取消/失败/已全额退款直接拒绝）
 * -> 方向（退款 > 收支冲突=未知 > 支出/收入）-> 逐字段抽取金额候选（屏蔽尾号、日期、单号、
 * 满减、百分比；排除余额/额度/优惠/立减等附近数字）-> 打分选唯一最高分。
 *
 * 规则版本：见 RULE_VERSION。任何自动生成入账记录的字段变化都应同步提升该版本。
 */
object PaymentParser {
    const val RULE_VERSION = "payment-rules-2026.12.20.1"

    object Direction {
        const val EXPENSE = "expense"
        const val INCOME = "income"
        const val REFUND = "refund"
        const val UNKNOWN = "unknown"
    }

    object Status {
        const val PAID = "paid"
        const val RECEIVED = "received"
        const val REFUNDED = "refunded"
        const val AWAITING_PAYMENT = "awaiting_payment"
        const val CLOSED = "closed"
        const val CANCELLED = "cancelled"
        const val FAILED = "failed"
        const val FULLY_REFUNDED = "fully_refunded"
        const val UNKNOWN = "unknown"
    }

    /** 通知里可供解析的文本。title/text/subText/bigText/textLines/summaryText 均来自 Notification extras。 */
    data class Input(
        val packageName: String,
        val title: String = "",
        val text: String = "",
        val subText: String = "",
        val bigText: String = "",
        val textLines: List<String> = emptyList(),
        val summaryText: String = "",
        val postTimeMillis: Long = 0L,
    )

    data class Result(
        /** 真实来源包名（旧字段名保留为 source） */
        val source: String,
        /** wechat / alipay / bank_sms */
        val channel: String,
        /** 仅当解析确定且无需人工核对时非空，单位：分 */
        val amountCents: Long?,
        /** 歧义/待核对时保留的最佳金额候选（分），不用于自动入账 */
        val candidateAmountCents: Long?,
        val direction: String,
        val status: String,
        val needsReview: Boolean,
        /** false 表示这条通知不应进入任何记账/核对队列（非支付、等待付款、关闭、失败、已全额退款等） */
        val isPaymentLike: Boolean,
        /** ok / not_payment / non_payable_status / direction_unknown / amount_not_found / amount_ambiguous / status_unknown */
        val reason: String,
        /** 金额命中字段：text / title / bigText / subText / summaryText / textLines[i] */
        val matchedField: String?,
        /** 金额命中片段（仅数字/货币符号本身，如 "¥28.00"），不保存整条通知原文 */
        val matchedToken: String?,
        /** keyword（方向词附近的金额） / currency（带 ¥/$/￥/元 的金额） */
        val amountSource: String?,
        /** 与金额关联的方向词（如 实付/支付/退款/到账） */
        val amountKeyword: String?,
        /** 整条通知判定的方向词 */
        val directionKeyword: String?,
        val statusKeyword: String?,
        val transactionNo: String?,
        val transactionNoKind: String?,
        val merchant: String?,
        /** 无真实交易号时的候选匹配键：channel|direction|amountCents|merchant|minuteBucket（只用于提示合并，绝不用于直接去重） */
        val candidateKey: String?,
        val ruleVersion: String,
    )

    // ---------------------------------------------------------------- 渠道 / 字段

    private val WECHAT_PACKAGES = setOf("com.tencent.mm")
    private val ALIPAY_PACKAGES = setOf("com.eg.android.AlipayGphone", "com.alipay.android.app")

    fun channelFor(packageName: String): String = when (packageName) {
        in WECHAT_PACKAGES -> "wechat"
        in ALIPAY_PACKAGES -> "alipay"
        else -> "bank_sms"
    }

    fun channelLabel(channel: String): String = when (channel) {
        "wechat" -> "微信支付"
        "alipay" -> "支付宝"
        else -> "银行短信"
    }

    private data class Field(val name: String, val value: String, val rank: Int)

    private fun collectFields(input: Input): List<Field> {
        val out = ArrayList<Field>()
        fun add(name: String, raw: String, rank: Int) {
            val v = raw.trim()
            if (v.isNotEmpty() && out.none { it.value == v }) out.add(Field(name, v, rank))
        }
        add("text", input.text, 4)
        add("title", input.title, 3)
        add("bigText", input.bigText, 2)
        add("subText", input.subText, 1)
        add("summaryText", input.summaryText, 0)
        input.textLines.forEachIndexed { i, line -> add("textLines[$i]", line, 0) }
        return out
    }

    // ---------------------------------------------------------------- 关键词表

    private val EXPENSE_KEYWORDS = listOf(
        "支付", "付款", "实付", "消费", "扣款", "扣费", "支出", "转出", "已付",
        "已支付", "已扣款", "付至", "付给",
    )
    private val INCOME_KEYWORDS = listOf(
        "收款", "到账", "收入", "转入", "收到", "入账", "存入", "进账", "已收", "收款成功", "收入到账",
    )
    private val REFUND_KEYWORDS = listOf("退款", "退回", "退还", "退费")

    /** 实付是最终成交金额，比泛化的“支付”更可信。 */
    private val STRONG_KEYWORDS = setOf("实付", "实付金额")

    private val ALL_KEYWORDS: List<String> =
        (EXPENSE_KEYWORDS + INCOME_KEYWORDS + REFUND_KEYWORDS + "实付金额").distinct().sortedByDescending { it.length }

    private val EXPENSE_SET = EXPENSE_KEYWORDS.toSet()
    private val INCOME_SET = INCOME_KEYWORDS.toSet()
    private val REFUND_SET = REFUND_KEYWORDS.toSet()

    private val EXPENSE_EXPLICIT = listOf(
        "支付已成功", "支付成功", "付款成功", "扣款成功", "扣费成功", "扣账成功", "消费成功",
        "交易成功", "交易完成", "支付完成", "付款完成", "已支付", "已付款", "已扣款",
        "已扣费", "已消费", "成功支付", "成功付款", "支出成功",
    ).sortedByDescending { it.length }
    private val INCOME_EXPLICIT = listOf(
        "收款成功", "已收款", "到账成功", "已到账", "收款到账", "收入到账", "转入成功",
        "入账成功", "已入账", "成功收款", "成功到账",
    ).sortedByDescending { it.length }
    private val REFUND_EXPLICIT = listOf(
        "退款已原路退回", "退款已到账", "退款成功", "已退款", "退款到账", "已退回", "已退还",
        "退回成功", "退款完成", "成功退款", "退款已退回",
    ).sortedByDescending { it.length }

    private val FULL_REFUND_REGEX = Regex("(?:已)?全额(?:退款|退回|退还)|全部(?:退款|退回|退还)|退全款")
    private val CLOSED_KEYWORDS = listOf("交易关闭", "订单关闭", "订单已关闭", "交易已关闭", "已关闭")
    private val CANCELLED_KEYWORDS = listOf(
        "交易取消", "订单取消", "交易撤销", "已撤销", "已撤回", "交易作废", "已作废", "已失效", "已取消",
    )
    private val WAITING_KEYWORDS = listOf(
        "等待付款", "待支付", "待付款", "等待支付", "未支付", "未付款", "待您支付", "待您付款",
        "请付款", "请支付", "尚未支付", "待缴费",
    )

    private val BANK_MARKERS = listOf("银行", "信用卡", "借记卡", "储蓄卡", "账户", "帐户", "尾号", "余额", "活期")

    /** 优惠券/红包/立减金/积分到账不是收入；只有当同一条里另有真实支付动作时才继续解析。 */
    private val COUPON_REGEX = Regex("优惠券|代金券|消费券|立减金|红包|返现券|折扣券|满减券|支付券|积分兑换")
    private val REAL_PAYMENT_HINT_REGEX = Regex(
        "支付成功|付款成功|已支付|已付款|已扣款|扣款成功|实付|消费(?!券)|交易成功|支出成功|退款|退回|支出|" +
            "(?:付款|支付|消费|扣款)\\s*[¥￥$]?\\s*\\d"
    )

    // ---------------------------------------------------------------- 文本清洗 / 屏蔽

    private val KEYWORD_SANITIZE_REGEX = Regex(
        "微信支付|支付宝支付|支付宝|云闪付|财付通支付|收款方|收款商户|收款人|付款方|支付方式|付款方式|收款方式"
    )

    /** 渠道品牌词与“收款方/支付方式”等标签不参与方向判断（否则“微信支付”“支付宝”会被误判为支出）。 */
    private fun sanitizeForKeywords(text: String): String = KEYWORD_SANITIZE_REGEX.replace(text) { m ->
        " ".repeat(m.value.length)
    }

    private const val TXN_LABELS =
        "支付宝交易号|交易流水号|业务流水号|商户订单号|商家订单号|商户单号|交易单号|退款单号|支付单号|凭证号|回单号|交易参考号|参考号|交易号|订单号|流水号"

    private val TXN_REGEX = Regex("($TXN_LABELS)\\s*[:：]?\\s*([0-9]{8,40})(?![0-9])")
    private val TXN_MASK_REGEX = Regex("(?:$TXN_LABELS)\\s*[:：]?\\s*[0-9]{4,40}(?![0-9])")
    private val ID_MASK_REGEX = Regex(
        "(?:尾号|卡号|账号|帐号|户号|单号|编号|序号|验证码|手机号|电话|密码|末四位|末位|NO\\.?|No\\.?|ID)\\s*(?:为|是)?\\s*[：:]?\\s*[0-9A-Za-z]{2,40}"
    )
    private val DATE_MASK_REGEX = Regex(
        "\\d{4}\\s*[-/.年]\\s*\\d{1,2}\\s*[-/.月]\\s*\\d{1,2}\\s*[日号]?|" +
            "\\d{1,2}\\s*[-/.月]\\s*\\d{1,2}\\s*[日号]|" +
            "\\d{1,2}\\s*[:：]\\s*\\d{2}(?:\\s*[:：]\\s*\\d{2})?|" +
            "\\d{4}\\s*年"
    )
    private val PROMO_MASK_REGEX = Regex("满\\s*\\d+(?:\\.\\d+)?\\s*元?\\s*减\\s*\\d+(?:\\.\\d+)?\\s*元?")
    private val PERCENT_MASK_REGEX = Regex("\\d+(?:\\.\\d+)?\\s*[%％‰]")

    private fun mask(text: String, regex: Regex): String = regex.replace(text) { m -> " ".repeat(m.value.length) }

    /** 保留字符位置不变，把单号、尾号、日期时间、满减、百分比替换为空格，避免被当成金额。 */
    private fun maskForAmounts(text: String): String {
        var s = mask(text, TXN_MASK_REGEX)
        s = mask(s, ID_MASK_REGEX)
        s = mask(s, DATE_MASK_REGEX)
        s = mask(s, PROMO_MASK_REGEX)
        s = mask(s, PERCENT_MASK_REGEX)
        return s
    }

    // ---------------------------------------------------------------- 金额候选

    private data class KeywordHit(
        val keyword: String,
        val endIndex: Int,
        val gap: Int,
        val direction: String,
        val after: Boolean,
    )

    private data class Candidate(
        val valueCents: Long,
        val fieldName: String,
        val fieldRank: Int,
        val token: String,
        val keyword: String?,
        val keywordGap: Int,
        val keywordDirection: String?,
        val keywordAfter: Boolean,
        val viaCurrency: Boolean,
        val score: Int,
    )

    private data class Selection(val best: Candidate?, val top: Candidate?, val ambiguous: Boolean)

    private val TOKEN_REGEX = Regex(
        "(?<![0-9A-Za-z.,])(?:\\d{1,3}(?:,\\d{3})+|\\d+)(?:\\.\\d{1,2})?(?![0-9A-Za-z]|\\.\\d)"
    )
    private const val CLAUSE_DELIMS = "，,。；;！!？?\n\r|｜"
    private const val KEYWORD_WINDOW = 18
    private const val KEYWORD_MAX_GAP = 10
    private const val KEYWORD_AFTER_WINDOW = 8
    private const val EXCLUSION_WINDOW = 12
    private const val MAX_AMOUNT_CENTS = 100_000_000L // 1,000,000.00 元，与旧逻辑上限一致

    private val EXCLUSION_REGEX = Regex(
        listOf(
            "最低还款", "手续费", "服务费", "保证金", "预授权", "已优惠", "优惠券", "代金券", "立减金",
            "余额", "额度", "可用", "剩余", "优惠", "立减", "满减", "已省", "省了", "节省", "返现",
            "返还", "返利", "红包", "抵扣", "折扣", "减免", "补贴", "积分", "待还", "应还", "最低",
            "限额", "累计", "抵用", "冻结", "满", "减", "券",
        ).sortedByDescending { it.length }.joinToString("|")
    )

    private val IDENTIFIER_BEFORE_REGEX = Regex(
        "(?:尾号|卡号|账号|帐号|户号|单号|编号|序号|验证码|手机号|电话|密码|末四位|末位|NO\\.?|No\\.?|#|ID)\\s*(?:为|是)?\\s*[：:]?\\s*$"
    )
    private val ORDINAL_BEFORE_REGEX = Regex("第\\s*$")
    private const val UNIT_SUFFIX_CHARS = "%％‰年月日号时分秒点期天次笔个张人倍折成楼室路栋页条项岁斤克米升度"
    private const val CURRENCY_PREFIX_CHARS = "¥￥$€£"
    private const val CURRENCY_SUFFIX_CHARS = "元圆块"

    private fun keywordDirection(keyword: String): String? = when {
        keyword in REFUND_SET -> Direction.REFUND
        keyword in EXPENSE_SET -> Direction.EXPENSE
        keyword in INCOME_SET -> Direction.INCOME
        else -> null
    }

    private fun bestKeywordBefore(lookback: String): KeywordHit? {
        if (lookback.isEmpty()) return null
        val windowStart = maxOf(0, lookback.length - KEYWORD_WINDOW)
        var best: KeywordHit? = null
        for (kw in ALL_KEYWORDS) {
            val idx = lookback.lastIndexOf(kw)
            if (idx < windowStart) continue
            val endIdx = idx + kw.length
            val gap = lookback.length - endIdx
            if (gap !in 0..KEYWORD_MAX_GAP) continue
            if (lookback.substring(endIdx).any { it.isDigit() }) continue
            val dir = keywordDirection(kw) ?: continue
            val hit = KeywordHit(kw, endIdx, gap, dir, after = false)
            if (best == null || hit.gap < best.gap || (hit.gap == best.gap && hit.keyword.length > best.keyword.length)) {
                best = hit
            }
        }
        return best
    }

    /**
     * 金额在方向词之前的中文样式：“28.00元的支出”“28元已支付”“20元退款”。
     * 金额与方向词之间只允许空白和“的”（“元/圆/块”先剥掉），避免把“28元优惠后实付25元”的 28 误关联到“实付”。
     */
    private fun bestKeywordAfter(lookahead: String): KeywordHit? {
        if (lookahead.isEmpty()) return null
        var rest = lookahead.take(KEYWORD_AFTER_WINDOW)
        rest = rest.trimStart()
        if (rest.isEmpty()) return null
        if (rest[0] in CURRENCY_SUFFIX_CHARS) rest = rest.substring(1).trimStart()
        if (rest.isEmpty()) return null
        var best: KeywordHit? = null
        for (kw in ALL_KEYWORDS) {
            if (!rest.startsWith(kw)) continue
            val dir = keywordDirection(kw) ?: continue
            val hit = KeywordHit(kw, kw.length, 0, dir, after = true)
            if (best == null || kw.length > best.keyword.length) best = hit
        }
        if (best != null) return best
        // 允许“的”作为唯一间隔：“28.00元的支出”
        if (rest[0] == '的') {
            val shifted = rest.substring(1).trimStart()
            for (kw in ALL_KEYWORDS) {
                if (!shifted.startsWith(kw)) continue
                val dir = keywordDirection(kw) ?: continue
                val hit = KeywordHit(kw, kw.length, 1, dir, after = true)
                if (best == null || kw.length > best.keyword.length) best = hit
            }
        }
        return best
    }

    private fun nearestExclusionEnd(lookback: String): Int {
        if (lookback.isEmpty()) return -1
        val start = maxOf(0, lookback.length - EXCLUSION_WINDOW)
        val window = lookback.substring(start)
        var bestEnd = -1
        for (m in EXCLUSION_REGEX.findAll(window)) {
            val absEnd = start + m.range.last + 1
            if (absEnd > bestEnd) bestEnd = absEnd
        }
        return bestEnd
    }

    private fun hasCurrencyPrefix(text: String, start: Int): Boolean {
        var i = start - 1
        while (i >= 0 && (text[i] == ' ' || text[i] == '\t' || text[i] == '\u00A0')) i--
        if (i < 0) return false
        if (text[i] in CURRENCY_PREFIX_CHARS) return true
        val head = text.substring(0, i + 1)
        return head.endsWith("人民币") ||
            head.endsWith("CNY", ignoreCase = true) ||
            head.endsWith("RMB", ignoreCase = true)
    }

    private fun hasCurrencySuffix(text: String, end: Int): Boolean {
        var i = end
        while (i < text.length && (text[i] == ' ' || text[i] == '\t')) i++
        return i < text.length && text[i] in CURRENCY_SUFFIX_CHARS
    }

    private fun clauseStartOf(s: String, idx: Int): Int {
        var i = idx - 1
        while (i >= 0 && s[i] !in CLAUSE_DELIMS) i--
        return i + 1
    }

    private fun clauseEndOf(s: String, idx: Int): Int {
        var i = idx
        while (i < s.length && s[i] !in CLAUSE_DELIMS) i++
        return i
    }

    /** 返回疑似“非金额”的原因；null 表示该数字 token 可以进入金额打分。 */
    private fun excludedTokenReason(field: String, start: Int, end: Int, lookback: String): String? {
        if (IDENTIFIER_BEFORE_REGEX.containsMatchIn(lookback.takeLast(10))) return "identifier_before"
        if (ORDINAL_BEFORE_REGEX.containsMatchIn(lookback.takeLast(4))) return "ordinal"
        // 09:30 / 28:00 —— 时间
        if (lookback.isNotEmpty() && (lookback.last() == ':' || lookback.last() == '：')) return "time_prefix"
        var i = end
        while (i < field.length && (field[i] == ' ' || field[i] == '\t')) i++
        if (i < field.length) {
            val c = field[i]
            if (c == ':' || c == '：') return "time_suffix"
            if (c in UNIT_SUFFIX_CHARS) return "unit_suffix"
        }
        // 带符号编号：-1234 / A1234（前面紧邻字母或 - / _）
        if (start > 0) {
            val p = field[start - 1]
            if (p == '-' || p == '_' || p == '/' || p == '\\') return "symbol_prefix"
        }
        return null
    }

    private fun valueToCents(token: String): Long? {
        val clean = token.replace(",", "")
        val intPart = clean.substringBefore('.')
        if (intPart.isEmpty() || intPart.length > 7) return null
        return try {
            val cents = BigDecimal(clean).movePointRight(2).longValueExact()
            if (cents <= 0L || cents > MAX_AMOUNT_CENTS) null else cents
        } catch (_: Exception) {
            null
        }
    }

    private fun collectCandidates(fields: List<Field>, direction: String): List<Candidate> {
        val out = ArrayList<Candidate>()
        for (field in fields) {
            val masked = maskForAmounts(field.value)
            for (m in TOKEN_REGEX.findAll(masked)) {
                val start = m.range.first
                val end = m.range.last + 1
                val token = m.value
                val cents = valueToCents(token) ?: continue
                val clauseStart = clauseStartOf(masked, start)
                val clauseEnd = clauseEndOf(masked, end)
                val lookback = masked.substring(clauseStart, start)
                val lookahead = masked.substring(end, clauseEnd)
                if (excludedTokenReason(masked, start, end, lookback) != null) continue

                val exclusionEnd = nearestExclusionEnd(lookback)
                val kwBefore = bestKeywordBefore(lookback)
                // 排除词比方向词更靠近金额（“余额300元”“立减5元”“满100减20”）：该数字不是成交金额。
                if (exclusionEnd >= 0 && (kwBefore == null || exclusionEnd > kwBefore.endIndex)) continue
                val linked = kwBefore ?: bestKeywordAfter(lookahead)
                val viaCurrency = hasCurrencyPrefix(masked, start) || hasCurrencySuffix(masked, end)
                if (linked == null && !viaCurrency) continue // 裸数字（无关键词、无货币标记）永不作为金额

                val score: Int = if (linked != null) {
                    var s = if (linked.direction == direction) 100 else 80
                    if (linked.keyword in STRONG_KEYWORDS) s += 8
                    s -= linked.gap * 2
                    if (linked.after) s -= 12
                    s + field.rank
                } else {
                    50 + field.rank
                }
                out.add(
                    Candidate(
                        valueCents = cents,
                        fieldName = field.name,
                        fieldRank = field.rank,
                        token = token,
                        keyword = linked?.keyword,
                        keywordGap = linked?.gap ?: 0,
                        keywordDirection = linked?.direction,
                        keywordAfter = linked?.after ?: false,
                        viaCurrency = viaCurrency,
                        score = score,
                    )
                )
            }
        }
        return out
    }

    private fun selectCandidate(candidates: List<Candidate>): Selection {
        if (candidates.isEmpty()) return Selection(null, null, false)
        val bestByValue = HashMap<Long, Candidate>()
        for (c in candidates) {
            val cur = bestByValue[c.valueCents]
            if (cur == null || c.score > cur.score) bestByValue[c.valueCents] = c
        }
        val ranked = bestByValue.values.sortedWith(
            compareByDescending<Candidate> { it.score }.thenByDescending { it.fieldRank }.thenBy { it.valueCents }
        )
        val top = ranked[0]
        // 两个不同金额的最高分完全相同：无法判断哪个是实付，交人工核对。
        if (ranked.size >= 2 && ranked[1].score == top.score) return Selection(null, top, true)
        return Selection(top, top, false)
    }

    // ---------------------------------------------------------------- 交易号 / 商户

    private fun extractTransactionNo(text: String): Pair<String, String>? {
        val m = TXN_REGEX.find(text) ?: return null
        val no = m.groupValues[2]
        if (no.length < 8) return null
        return Pair(no, m.groupValues[1])
    }

    private val MERCHANT_LABEL_REGEX = Regex(
        "(?:商户名称|商户全称|商家名称|收款商户|收款方|收款人|交易对象|对方户名|对方名称|对方|商家|商品说明|商品)\\s*[:：]\\s*([^\\s，,。;；\\n]{1,30})"
    )
    private val MERCHANT_PATTERNS = listOf(
        Regex("(?:在|于)\\s*([^\\s，,。;；\\n:：\\d]{1,24}?)\\s*(?:消费|支付|付款|扣款|刷卡)"),
        Regex("(?:向|给)\\s*([^\\s，,。;；\\n:：\\d]{1,24}?)\\s*(?:付款|支付|转账|转款)"),
        Regex("(?:付款给|支付给|转账给|转给)\\s*([^\\s，,。;；\\n:：\\d]{1,24})"),
    )
    private val MERCHANT_PUNCT = "\"'“”‘’()（）[]【】<>《》"
    private val GENERIC_MERCHANTS = setOf(
        "您", "你", "我", "他", "她", "它", "对方", "商家", "商户", "收款方", "付款方", "账户", "帐户",
        "余额", "零钱", "银行卡", "信用卡", "借记卡", "储蓄卡", "人民币", "微信", "支付宝", "银行",
    )

    private fun cleanMerchant(raw: String): String? {
        var s = raw.trim().trim(*MERCHANT_PUNCT.toCharArray())
        while (s.endsWith("的")) s = s.dropLast(1)
        if (s.isEmpty() || s.length > 30 || s in GENERIC_MERCHANTS) return null
        if (s.all { it.isDigit() }) return null
        return s
    }

    private fun extractMerchant(text: String): String? {
        MERCHANT_LABEL_REGEX.find(text)?.let { m ->
            cleanMerchant(m.groupValues[1])?.let { return it }
        }
        val dateMasked = mask(text, DATE_MASK_REGEX)
        for (re in MERCHANT_PATTERNS) {
            val m = re.find(dateMasked) ?: continue
            cleanMerchant(m.groupValues[1])?.let { return it }
        }
        return null
    }

    // ---------------------------------------------------------------- 辅助

    private fun firstKeyword(text: String, keywords: List<String>): String? {
        var best: String? = null
        var bestIdx = Int.MAX_VALUE
        for (kw in keywords) {
            val idx = text.indexOf(kw)
            if (idx < 0) continue
            if (idx < bestIdx || (idx == bestIdx && kw.length > (best?.length ?: 0))) {
                best = kw
                bestIdx = idx
            }
        }
        return best
    }

    private fun firstContained(text: String, keywords: List<String>): String? =
        keywords.firstOrNull { text.contains(it) }

    private fun minuteBucket(postTimeMillis: Long): Long = if (postTimeMillis > 0L) postTimeMillis / 60000L else 0L

    private fun normalizeMerchant(merchant: String?): String {
        val m = merchant?.trim()?.replace(Regex("\\s+"), "")?.replace("|", "/")?.lowercase(Locale.ROOT)
        return if (m.isNullOrEmpty()) "unknown" else m
    }

    private fun candidateKeyFor(
        channel: String,
        direction: String,
        amountCents: Long?,
        merchant: String?,
        postTimeMillis: Long,
    ): String? {
        if (amountCents == null || direction == Direction.UNKNOWN) return null
        return "$channel|$direction|$amountCents|${normalizeMerchant(merchant)}|${minuteBucket(postTimeMillis)}"
    }

    // ---------------------------------------------------------------- 主入口

    fun parse(input: Input): Result {
        val fields = collectFields(input)
        val combined = fields.joinToString("\n") { it.value }
        val channel = channelFor(input.packageName)
        val rawSanitized = sanitizeForKeywords(combined)
        val hasContent = fields.isNotEmpty()
        val looksLikeBank = channel != "bank_sms" || BANK_MARKERS.any { combined.contains(it) }

        val expKw = firstKeyword(rawSanitized, EXPENSE_KEYWORDS)
        val incKw = firstKeyword(rawSanitized, INCOME_KEYWORDS)
        val refKw = firstKeyword(rawSanitized, REFUND_KEYWORDS)
        val hasDirectionSignal = expKw != null || incKw != null || refKw != null
        val direction = when {
            refKw != null -> Direction.REFUND
            expKw != null && incKw != null -> Direction.UNKNOWN
            expKw != null -> Direction.EXPENSE
            incKw != null -> Direction.INCOME
            else -> Direction.UNKNOWN
        }
        val directionKeyword = when (direction) {
            Direction.REFUND -> refKw
            Direction.EXPENSE -> expKw
            Direction.INCOME -> incKw
            else -> expKw ?: incKw
        }

        val txn = extractTransactionNo(combined)
        val merchant = extractMerchant(combined)

        fun result(
            amountCents: Long?,
            candidateAmountCents: Long?,
            dir: String,
            status: String,
            needsReview: Boolean,
            paymentLike: Boolean,
            reason: String,
            matchedField: String?,
            matchedToken: String?,
            amountSource: String?,
            amountKeyword: String?,
            dirKeyword: String?,
            statusKeyword: String?,
            confirmedForCandidateKey: Long?,
        ): Result = Result(
            source = input.packageName,
            channel = channel,
            amountCents = amountCents,
            candidateAmountCents = candidateAmountCents,
            direction = dir,
            status = status,
            needsReview = needsReview,
            isPaymentLike = paymentLike,
            reason = reason,
            matchedField = matchedField,
            matchedToken = matchedToken,
            amountSource = amountSource,
            amountKeyword = amountKeyword,
            directionKeyword = dirKeyword,
            statusKeyword = statusKeyword,
            transactionNo = txn?.first,
            transactionNoKind = txn?.second,
            merchant = merchant,
            candidateKey = candidateKeyFor(channel, dir, confirmedForCandidateKey, merchant, input.postTimeMillis),
            ruleVersion = RULE_VERSION,
        )

        // 1) 非支付 / 非银行短信：不进任何队列
        if (!hasContent || !hasDirectionSignal && firstContained(rawSanitized, EXPENSE_EXPLICIT + INCOME_EXPLICIT + REFUND_EXPLICIT) == null) {
            return result(null, null, direction, Status.UNKNOWN, false, false, "not_payment", null, null, null, null, directionKeyword, null, null)
        }
        if (!looksLikeBank) {
            return result(null, null, direction, Status.UNKNOWN, false, false, "not_payment", null, null, null, null, directionKeyword, null, null)
        }
        if (COUPON_REGEX.containsMatchIn(rawSanitized) && !REAL_PAYMENT_HINT_REGEX.containsMatchIn(rawSanitized)) {
            return result(null, null, direction, Status.UNKNOWN, false, false, "not_payment", null, null, null, null, directionKeyword, null, null)
        }

        // 2) 交易状态闸门：这些状态绝不生成已付/到账/退款记录（isPaymentLike=false，连核对队列也不进）
        fun gate(status: String, keyword: String?): Result = result(
            null, null, direction, status, needsReview = false, paymentLike = false, reason = "non_payable_status",
            matchedField = null, matchedToken = null, amountSource = null, amountKeyword = null,
            dirKeyword = directionKeyword, statusKeyword = keyword, confirmedForCandidateKey = null,
        )

        FULL_REFUND_REGEX.find(rawSanitized)?.let { return gate(Status.FULLY_REFUNDED, it.value) }
        if (rawSanitized.contains("失败")) return gate(Status.FAILED, "失败")
        firstContained(rawSanitized, CLOSED_KEYWORDS)?.let { return gate(Status.CLOSED, it) }
        firstContained(rawSanitized, CANCELLED_KEYWORDS)?.let { return gate(Status.CANCELLED, it) }
        firstContained(rawSanitized, WAITING_KEYWORDS)?.let { return gate(Status.AWAITING_PAYMENT, it) }

        // 3) 金额候选
        val candidates = collectCandidates(fields, direction)
        val selection = selectCandidate(candidates)
        val matched = selection.best ?: selection.top

        fun baseResult(
            amountCents: Long?,
            dir: String,
            status: String,
            needsReview: Boolean,
            reason: String,
            statusKeyword: String?,
        ): Result = result(
            amountCents = amountCents,
            candidateAmountCents = matched?.valueCents,
            dir = dir,
            status = status,
            needsReview = needsReview,
            paymentLike = true,
            reason = reason,
            matchedField = matched?.fieldName,
            matchedToken = matched?.token,
            amountSource = matched?.let { if (it.keyword != null) "keyword" else "currency" },
            amountKeyword = matched?.keyword,
            dirKeyword = directionKeyword,
            statusKeyword = statusKeyword,
            confirmedForCandidateKey = amountCents ?: matched?.valueCents,
        )

        // 4) 方向不明（收支关键词冲突或只有显式状态没有方向词）
        if (direction == Direction.UNKNOWN) {
            return baseResult(null, Direction.UNKNOWN, Status.UNKNOWN, needsReview = true, reason = "direction_unknown", statusKeyword = null)
        }

        // 5) 状态：显式成功词优先，其次由“与金额关联的方向动作词”推导（如 支付28元 / 消费28元 / 退款20元）
        val explicitScore: String? = when (direction) {
            Direction.EXPENSE -> firstContained(rawSanitized, EXPENSE_EXPLICIT)
            Direction.INCOME -> firstContained(rawSanitized, INCOME_EXPLICIT)
            Direction.REFUND -> firstContained(rawSanitized, REFUND_EXPLICIT)
            else -> null
        }
        val derivedScore: String? = selection.best
            ?.takeIf { it.keyword != null && it.keywordDirection == direction }
            ?.keyword
        val statusKeyword = explicitScore ?: derivedScore
        val status = when {
            statusKeyword == null -> Status.UNKNOWN
            direction == Direction.EXPENSE -> Status.PAID
            direction == Direction.INCOME -> Status.RECEIVED
            else -> Status.REFUNDED
        }

        // 6) 歧义 / 缺金额 / 状态不明 → 人工核对
        if (selection.ambiguous) {
            return baseResult(null, direction, status, needsReview = true, reason = "amount_ambiguous", statusKeyword = statusKeyword)
        }
        val best = selection.best
            ?: return baseResult(null, direction, status, needsReview = true, reason = "amount_not_found", statusKeyword = statusKeyword)
        if (status == Status.UNKNOWN) {
            return baseResult(null, direction, status, needsReview = true, reason = "status_unknown", statusKeyword = statusKeyword)
        }

        // 7) 唯一确定：自动入队（仍为待确认，不代表已入账）
        return baseResult(best.valueCents, direction, status, needsReview = false, reason = "ok", statusKeyword = statusKeyword)
    }
}
