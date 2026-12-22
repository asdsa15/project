package com.lifeos.lifeos_app

import java.security.MessageDigest
import java.util.Locale

/**
 * 支付通知解析器（LifeOS v1.6 记账准确性核心）。
 *
 * 规则版本见 [RULE_VERSION]，与服务端 `payment_events.rule_version` 同源。
 *
 * 场景矩阵（方案 A.1）：
 *  - payment      ：普通消费/收款（支出或收入），实付 = 订单金额 - 优惠券（若原文给的是原价）；
 *  - transfer     ：转账/群收款/AA 收款：按原文方向记支出或收入；
 *  - red_packet   ：红包：拆分优惠券与红包；待领取/未展示金额时 needsAmount=true、amountCents=0（服务端落库为 null），
 *                   补金额后才计收入，绝不进入普通支出重复记；
 *  - refund       ：退款（含部分退款）：按实际退款金额记收入，isRefund=true，可选关联原交易单号；
 *  - auto_debit   ：自动扣款/自动续费/免密代扣：记支出，分类到会员订阅/通讯/居家等；
 *  - internal_move：内部划转（信用卡还款、零钱提现、余额宝/零钱通互转等）：只写事件、不计收支。
 *
 * 纯 Kotlin（仅 JDK 标准库），无 Android 依赖，可在 JVM 单测直接运行。
 */
object PaymentParser {

    /** 规则版本（与方案 A.1 对齐；改动任何阈值/正则/场景必须同步升版本）。 */
    const val RULE_VERSION = "payment-rules-2026.12.22.1"

    const val KIND_PAYMENT = "payment"
    const val KIND_TRANSFER = "transfer"
    const val KIND_RED_PACKET = "red_packet"
    const val KIND_REFUND = "refund"
    const val KIND_AUTO_DEBIT = "auto_debit"
    const val KIND_INTERNAL_MOVE = "internal_move"

    /** transactions.type / 会计分录方向 */
    const val TYPE_EXPENSE = "expense"
    const val TYPE_INCOME = "income"

    /** payment_events.direction（refund 单列；unknown 仅内部划转等不计收支场景） */
    const val DIRECTION_EXPENSE = "expense"
    const val DIRECTION_INCOME = "income"
    const val DIRECTION_REFUND = "refund"
    const val DIRECTION_UNKNOWN = "unknown"

    val ALL_KINDS: List<String> = listOf(
        KIND_PAYMENT, KIND_TRANSFER, KIND_RED_PACKET, KIND_REFUND, KIND_AUTO_DEBIT, KIND_INTERNAL_MOVE
    )

    /**
     * 解析结果。
     *
     * 兼容字段：title / amountCents / category / type / merchant / isRefund。
     * v1.6 新增：kind / counterparty / serialNo / relatedTxnNo / needsAmount / excludeFromLedger /
     *          couponCents / redPacketCents / actualPaidCents / appliedRules。
     *
     * 约定：
     *  - amountCents 为入账金额（已扣减优惠券后的实付/实收；内部划转与红包仅作展示金额）；
     *  - excludeFromLedger=true 时监听器不得写 transactions，只能写 payment_events；
     *  - needsAmount=true 时 amountCents=0（无金额），服务端落库为 amount_cents=null、待补金额；
     *  - needsReview=true 表示无法可靠判定方向（如个人聊天裸「[转账]」），direction=unknown，
     *    writesTransaction=false（绝不自动记一笔猜测方向的分录），由监听器转入人工核对队列；
     *  - actualPaidCents=null 表示原文没有可用的实际支付金额（待补）。
     *  - v2.0：categoryConfidence 表示分类置信度（明确关键词命中=高；兜底时 category="" 且置信度低）；
     *          categorySource 固定为 "parser"；candidateCategories 为候选分类（高置信时含主分类）。
     */
    data class Result(
        val title: String,
        val amountCents: Long,
        val category: String,
        val type: String,
        val merchant: String,
        val isRefund: Boolean = false,
        val kind: String = KIND_PAYMENT,
        val counterparty: String? = null,
        val serialNo: String? = null,
        val relatedTxnNo: String? = null,
        val needsAmount: Boolean = false,
        val excludeFromLedger: Boolean = false,
        val couponCents: Long = 0L,
        val redPacketCents: Long = 0L,
        val actualPaidCents: Long? = null,
        val appliedRules: List<String> = emptyList(),
        val needsReview: Boolean = false,
        val categoryConfidence: Double = 1.0,
        val categorySource: String = "parser",
        val candidateCategories: List<String> = emptyList(),
    ) {
        /** payment_events.direction：refund→refund；needsReview/internal_move→unknown；其余按 type。 */
        val direction: String
            get() = when {
                isRefund || kind == KIND_REFUND -> DIRECTION_REFUND
                needsReview -> DIRECTION_UNKNOWN
                kind == KIND_INTERNAL_MOVE -> DIRECTION_UNKNOWN
                type == TYPE_INCOME -> DIRECTION_INCOME
                else -> DIRECTION_EXPENSE
            }

        /** 是否应该写入 transactions（false=只写 payment_events 事件 / 进人工核对队列）。 */
        val writesTransaction: Boolean
            get() = !excludeFromLedger && !needsAmount && !needsReview && amountCents > 0L
    }

    // ---------------------------------------------------------------------
    // 正则（局部变量，避免初始化顺序问题）
    // ---------------------------------------------------------------------

    private const val MONEY = "(\\d{1,3}(?:,\\d{3})+(?:\\.\\d{1,2})?|\\d+(?:\\.\\d{1,2})?)"

    private fun rx(pattern: String): Regex = Regex(pattern, RegexOption.IGNORE_CASE)

    private val SUCCESS_NEGATIVE = rx(
        "退款失败|支付失败|付款失败|交易失败|扣款失败|扣费失败|还款失败|转账失败|汇款失败|转出失败|转入失败|收款失败|转账已取消|转账已撤回|转账已退回|对方已退还|已取消|订单已关闭|订单关闭|未支付成功|支付超时|交易关闭|已过期|已失效|支付未完成"
    )
    private val PENDING_NEGATIVE = rx(
        "待支付|等待付款|等待支付|请尽快支付|请于.*支付|未付款|退款申请已提交|退款申请中|退款处理中|退款审核中|退款申请已受理" +
            "|待确认收款|等待确认收款|等待对方收款|待对方确认收款|待对方收款|待对方接收|等待对方接收|转账待收款|待收款"
    )

    private val REFUND_RE = rx("退款|退回|退还|退票|返现|原路退|冲正|\\brefund\\b")
    private val INTERNAL_MOVE_RE = rx(
        "信用卡还款|还信用卡|花呗还款|白条还款|借呗还款|自动还款|手动还款|提前还款|还款成功|成功还款|信用借还|零钱提现|提现到银行卡|提现申请|提现成功|余额提现|零钱充值|余额充值|充值到零钱|充值零钱|转入零钱通|转出零钱通|零钱通转入|零钱通转出|转入余额宝|转出余额宝|余额宝转入|余额宝转出|理财申购|基金申购|购买理财|基金赎回|赎回成功|定期转入|定期转出|内部划转|内部转账|资金归集|本人账户互转|本人名下.*互转"
    )
    private val RED_PACKET_RE = rx(
        "微信红包|拼手气红包|普通红包|口令红包|群红包|现金红包|红包已存入零钱|红包已领取|红包待领取|领取了.{0,4}红包|收到.{0,4}红包|发了一个红包|发出了一个红包|给你发了?一个红包|红包金额|\\bred\\s*packet\\b|\\bred\\s*envelope\\b|红包"
    )
    private val RED_PACKET_COUPON_RE = rx("红包(?:已)?(?:抵扣|抵现|抵用|立减|优惠|-)|(?:使用|用了|抵扣)红包")
    private val RED_PACKET_RECEIPT_RE = rx("收到|领取|存入零钱|已存入|红包金额|发了一个红包|发了?一个红包")
    private val RED_PACKET_SENT_RE = rx("(?<!给)你发(?:了)?一个?红包|发出(?:了)?一个?红包|发送红包成功|我给你发了?一个红包")

    // 转账：含微信聊天型 [转账]/已收款/已被接收、支付宝转账/手机号转账、银行 转出/转入/汇出/汇入/汇款/跨行转账等
    private val TRANSFER_RE = rx("转账|群收款|AA收款|aa收款|转出|转入|汇出|汇入|汇款|跨行转账|网银转账|手机银行转账|他行转账|行内转账|转账支取")
    // 个人聊天转账触发词（不含「转账」字样时单独触发；商户收款场景由 MERCHANT_RECEIPT_RE 排除）
    private val PERSONAL_TRANSFER_RE = rx(
        "\\[转账\\]|【转账】|转账给你|你已收款|已收款|已收钱|已被接收|确认收款|手机号转账"
    )
    private val MERCHANT_RECEIPT_RE = rx(
        "微信支付|支付宝|二维码收款|收款码|商户|商家|收款到账|收款金额|经营收款|收款成功|支付成功|付款成功|已支付|已付款"
    )
    private val AUTO_DEBIT_RE = rx(
        "自动扣款|自动续费|自动缴费|自动代扣|自动扣费|免密支付|免密扣款|免密代扣|签约代扣|委托代扣|连续包月|连续包季|连续包年|自动充值|定期扣款|已自动扣款|代扣成功|成功代扣|代扣"
    )

    private val PAYMENT_CONTEXT_RE = rx(
        "支付|付款|消费|扣款|扣费|收款|收入|到账|入账|支出|交易成功|已支付|已付款|买单|结账|账单|微信支付|支付宝|扫二维码|二维码付款|商户"
    )
    private val INCOME_RE = rx("收款|到账|收入|入账|收到|已存入|存入零钱|返现|发放|工资|报销")
    private val EXPENSE_RE = rx("支出|支付成功|付款成功|已支付|已付款|消费|扣款|扣费|扣除|付款|支出")
    private val TRANSFER_IN_RE = rx(
        "收款|已收钱|到账|收到|向你转账|给你转(?:账|了)?|转入|汇入|来账|付款人[:：]|付款方[:：]|汇款人[:：]|已收款|确认收款|转账给你|转给你"
    )
    private val TRANSFER_OUT_RE = rx(
        "向.{0,24}转账|向.{0,24}(?:群收款|AA收款).{0,6}(?:付款|支付)|向.{0,24}汇款" +
            "|付款给|转给|已转出|转账给|已成功转账|转账成功|成功转账|已转账|转账完成|发起转账|发起(?:群收款|AA收款)" +
            "|转出|汇出|汇款给|已汇款|汇款成功|转账支出|转账支取|跨行转账|网银转账|手机银行转账|他行转账|行内转账|支取|扣划" +
            "|收款人[:：]|收款方[:：]|对方户名[:：]|已被接收|你已转账|你已向|支出"
    )
    // 方向保护：同时命中收支时优先明确收入信号；其次明确支出信号；都没有明确信号才判歧义（needsReview）。
    private val EXPLICIT_TRANSFER_INCOME_RE = rx(
        "已收钱|已收款|收款成功|到账|入账|收到|向你转账|给你转|确认收款|已存入|已收到|转账给你|转给你|转账收入|转入|汇入|来账|付款人[:：]|付款方[:：]|汇款人[:：]"
    )
    private val EXPLICIT_TRANSFER_OUT_RE = rx(
        "向.{0,24}转账|向.{0,24}(?:群收款|AA收款).{0,6}(?:付款|支付)|向.{0,24}汇款" +
            "|付款给|转给|已转出|转账给|已成功转账|转账成功|成功转账|已转账|转账完成|发起转账" +
            "|转出|汇出|汇款给|已汇款|汇款成功|转账支出|转账支取|跨行转账|网银转账|手机银行转账|他行转账|行内转账|支取|扣划" +
            "|收款人[:：]|收款方[:：]|对方户名[:：]|已被接收|你已转账|你已向"
    )
    // 未解析通知的人工核对候选（review_queue_json）：转账/支付特征词 + 金额特征（金额可放宽为纯小数/千分位）
    private val REVIEW_STRONG_KEYWORD_RE = rx(
        "转账|转出|转入|汇出|汇入|汇款|群收款|AA收款|收款码|已收钱|已收款|到账|红包|退款" +
            "|待确认收款|等待对方收款|待对方确认收款|待对方接收|等待对方接收"
    )
    private val REVIEW_GENERIC_KEYWORD_RE = rx("支付|付款|消费|收款|扣款|扣费|支出|收入|账单|交易|金额")
    private val REVIEW_AMOUNT_RE = rx(
        "(?:¥|￥|RMB|CNY|人民币)\\s*" + MONEY + "|" + MONEY + "\\s*元|\\d{1,3}(?:,\\d{3})+\\.\\d{1,2}|\\d+\\.\\d{1,2}"
    )

    // 纯优惠券/立减金到账、领取成功、过期提醒通知（没有真实交易发生）：保持 not_payment，
    // 防止「优惠券已到账 满100减20元」被当成收入 20 元。注意：支付账单里的「优惠券¥5.00」不是此类通知。
    private val COUPON_NOTICE_RE = rx(
        "(?:优惠券|代金券|抵用券|立减金|券包)[^\\n]{0,16}(?:已到账|到账|已发放|已领取|领取成功|即将过期|已过期|过期|已放入|待使用|可使用)" +
            "|(?:已到账|领取成功|已领取|已发放|即将过期|已过期)[^\\n]{0,12}(?:优惠券|代金券|抵用券|立减金|券包)"
    )
    // 真实交易发生的证据词（与优惠券通知同时出现时，才允许继续按支付/退款解析）。
    private val TRANSACTION_EVIDENCE_RE = rx(
        "支付成功|付款成功|交易成功|扣款成功|扣费成功|已支付|已付款|实付|实际支付|实际付款|付款金额|支付金额|扣款金额|扣费金额|订单金额|订单总价|商品金额|合计金额|交易金额|消费|退款成功|退款金额|收款成功|收款到账|到账金额|收款金额|收款成功"
    )
    // 明确表示「金额已是实付/实退」的语义标记（此时通用金额不再二次扣减优惠券）。
    private val NET_MARKER_RE = rx(
        "已支付|已付款|实际支付|实际付款|实付款|实付|已扣款|已扣费|支付成功|付款成功|交易成功|成功付款|扣款成功|扣费成功|收款成功|收款到账|到账金额|退款成功|实退"
    )
    // 「使用红包抵扣5元 / 红包已抵¥5」等动词后置的红包抵扣写法（红包本身不是待补金额事件，只是支付时的优惠）。
    private val COUPON_RED_VERB_RE = rx(
        "(?:使用|用了|已用)?红包(?:已)?(?:抵扣|抵现|抵用|立减|优惠)\\s*[:：]?\\s*(?:[-－—]\\s*)?(?:¥|￥|RMB|CNY|人民币)?\\s*" + MONEY + "\\s*元?"
    )

    private val SERIAL_RE = rx("(?:交易单号|交易号|订单号|商户单号|商家订单号|流水号|凭证号|支付单号|业务单号|单号)\\s*[:：]?\\s*([A-Za-z0-9_\\-]{6,40})")
    private val RELATED_TXN_RE = rx("(?:原交易单号|原订单号|原交易号|原商户单号|原单号|原流水号|原支付单号|对应订单号|关联订单号|原交易)\\s*[:：]?\\s*([A-Za-z0-9_\\-]{6,40})")
    private val LONG_DIGITS_RE = rx("(?<![A-Za-z0-9])\\d{15,34}(?![A-Za-z0-9])")

    private val DATETIME_RE = rx("\\d{4}[-/年]\\d{1,2}[-/月]\\d{1,2}日?(?:\\s*\\d{1,2}:\\d{2}(?::\\d{2})?)?|\\d{1,2}月\\d{1,2}日\\s*\\d{1,2}:\\d{2}(?::\\d{2})?|\\d{1,2}:\\d{2}(?::\\d{2})?")

    // 优惠券 / 营销优惠（不含普通红包本身；红包抵扣在 payment 场景下并入优惠）
    private val COUPON_RE = rx(
        "(?:优惠券|优惠金额|优惠|立减|满减|券抵扣|抵扣券|折扣|减免|红包抵扣|红包抵现|红包已抵|(?:使用|用了)红包)\\s*[:：]?\\s*(?:[-－—]\\s*)?(?:¥|￥|RMB|CNY|人民币)?\\s*" + MONEY + "\\s*元?"
    )
    private val COUPON_GENERIC_RED_RE = rx("(?:红包)\\s*[:：]?\\s*(?:[-－—]\\s*)?(?:¥|￥|RMB|CNY|人民币)?\\s*" + MONEY + "\\s*元?\\s*(?:抵扣|抵现|已抵|立减|优惠)")

    // 净额关键词（金额已经是实际支付/到账）
    private val NET_AMOUNT_RE = rx(
        "(?:实付款?金额|实付款|实际支付|实际付款|实付|实际到账|实收金额|实收|实际收入|付款金额|支付金额|扣款金额|扣费金额|退款金额|实退|实际退款)\\s*[:：]?\\s*(?:人民币|RMB|CNY|¥|￥)?\\s*" + MONEY + "\\s*元?"
    )
    // 总额关键词（需要减去优惠券）
    private val GROSS_AMOUNT_RE = rx(
        "(?:订单金额|订单总金额|订单总价|订单原价|商品金额|商品总价|原价|原金额|总金额|总价|合计金额|合计|共计|消费金额|交易金额|应付金额|应付款|付款总金额)\\s*[:：]?\\s*(?:人民币|RMB|CNY|¥|￥)?\\s*" + MONEY + "\\s*元?"
    )
    // 收款/到账金额关键词
    private val RECEIPT_AMOUNT_RE = rx(
        "(?:收款金额|到账金额|入账金额|收入金额|收到金额|收款|到账|入账|收入|到账成功|到账通知)\\s*[:：]?\\s*(?:人民币|RMB|CNY|¥|￥)?\\s*" + MONEY + "\\s*元?"
    )
    // 红包金额关键词
    private val RED_PACKET_AMOUNT_RE = rx(
        "(?:红包金额|金额|红包)\\s*[:：]?\\s*(?:人民币|RMB|CNY|¥|￥)?\\s*" + MONEY + "\\s*元?(?![\\d.])"
    )
    // 通用：带货币符号或「元」的金额
    private val CURRENCY_AMOUNT_RE = rx("(?:¥|￥|RMB|CNY|人民币)\\s*" + MONEY + "|" + MONEY + "\\s*元")
    // 扣款/自动扣款等无货币符号的数字
    private val PLAIN_AMOUNT_RE = rx(
        "(?:扣款|扣费|支付|付款|消费|转账|收款|退款|到账|收入|支出|金额)\\s*[:：]?\\s*" + MONEY + "(?!\\s*(?:元|天|日|月|年|小时|分钟|秒|%|倍|笔|次|期))"
    )
    // 余额/额度/应还（不能当交易金额）：银行短信常带「余额1000.00元」「本期应还¥5,000.00」
    private val BALANCE_RE = rx(
        "(?:余额|可用余额|账户余额|当前余额|可用额度|信用额度|授信额度|总额度|额度|剩余额度|应还金额|应还款?|本期应还|最低还款|剩余应还)" +
            "\\s*[:：]?\\s*(?:人民币|RMB|CNY|¥|￥)?\\s*" + MONEY + "\\s*元?"
    )

    // v2.0：营销/广告文案特征词（银行/服务号营销短信；命中且无强交易证据词 → 丢弃，不进入待核对/入账）
    private val MARKETING_RE = rx(
        "账单已出|本期账单|应还(?:金额|款)?|最低还款|可申请分期|申请分期|分期利率|分期|免息|" +
            "额度(?:已)?提升|提升额度|授信额度|授信|借款|贷款|利率|积分(?:可)?(?:兑|兑换|换|抵)|" +
            "抽奖|立减|优惠待领取|待领取|优惠活动|活动|办理|开通|推荐|退订|回复\\s*(?:TD|T)|回T|点击领取|立即领取|可领取|" +
            "领取(?:优惠|奖励|立减|现金|话费券|豪礼)"
    )

    // v2.0：强交易证据词（真实交易必须出现：支付成功/扣款成功/消费支出/入账/到账/转出/转入/银行转账/退款成功…）
    private val STRONG_EVIDENCE_RE = rx(
        "支付成功|付款成功|交易成功|扣款成功|扣费成功|消费支出|转账成功|转账收入|转账支出|转出成功|转入成功|" +
            "跨行转账|网银转账|手机银行转账|他行转账|行内转账|转账支取|已转账|转账完成|转账给|向.{0,24}转账|转账金额|" +
            "汇款成功|已汇款|汇款给|银联入账|银联支出|快捷支付|刷卡消费|" +
            "收款成功|收款到账|退款成功|还款成功|提现成功|充值成功|代扣成功|已支付|已付款|已扣款|已扣费|" +
            "实付|实际支付|实际付款|消费金额|付款金额|支付金额|扣款金额|自动扣款|自动续费|自动缴费|成功扣款|" +
            "支出|入账|到账|转出|转入|汇出|汇入|汇款|支取|代发|退款|收款"
    )

    // v2.0：1069/1065/106 短信服务号（标题或正文首行以服务号出现）
    private val SERVICE_NUMBER_RE = rx("^(?:【)?(?:\\+?86[-\\s]?)?106\\d{2,}")

    // v2.0：金额语义排除（优惠券提取后应用：应还/额度/利率/积分/立减/优惠/最低还款/分期 后面的数字不是交易金额）
    private val NON_TXN_AMOUNT_RE = rx(
        "(?:应还(?:金额|款)?|本期应还|最低还款|可用额度|信用额度|授信额度|总额度|剩余额度|" +
            "额度(?:已)?提升(?:至|到)?|提升(?:至|到)?|分期利率|利率|分期(?:金额|手续费|本金)?|" +
            "积分(?:可)?(?:兑|兑换|换)|可兑换|立减|优惠(?:券|金额)?|满减|减免|折扣|抽奖)" +
            "[^\\d¥￥\\n]{0,10}(?:人民币|RMB|CNY|¥|￥)?\\s*" + MONEY + "\\s*元?"
    )
    // 转账专用金额：转账/转出/转入/汇出/汇款/收款/到账/已收款 等关键词后的金额
    // 支持 `[转账] 100.00`、`转账金额:100.00`、`转账成功 金额500.00元`、`转出1,234.56元` 等写法
    private val TRANSFER_AMOUNT_RE = rx(
        "(?:转账(?:成功|已成功|完成)?|转出|转入|汇出|汇款(?:成功)?|收款(?:成功|到账)?|到账|已收钱|已收款|收钱)" +
            "(?:\\s*金额)?[\\s\\]\\[】\\[【:：]{0,6}(?:人民币|RMB|CNY|¥|￥)?\\s*" + MONEY +
            "(?!\\s*(?:天|日|月|年|小时|分钟|秒|%|倍|笔|次|期|个|张|人|条))(?![\\d.])"
    )
    // 转账兜底金额：无货币符号的纯小数 / 千分位小数（如「转账给张三 100.00」「[转账] 1,234.56」）
    private val BARE_DECIMAL_RE = rx(
        "(?<![\\d.,])(\\d{1,3}(?:,\\d{3})+\\.\\d{1,2}|\\d+\\.\\d{2})(?![\\d.])"
    )

    // ---------------------------------------------------------------------
    // 对外 API
    // ---------------------------------------------------------------------

    /**
     * 解析通知文本。返回 null 表示不是可识别的支付事件（包括失败/取消/待支付的交易、银行营销广告）。
     *
     * @param body 通知标题 + 正文（多行用 \n 分隔，合并在同一字符串）
     * @param channel v2.0 可选来源通道：wechat / alipay / sms / bank_app（缺省 null，保持旧调用兼容）
     * @param sender v2.0 可选发送方/标题（用于识别 1069/1065/106 服务号短信）；缺省从正文首行推断
     */
    fun parse(body: String, channel: String? = null, sender: String? = null): Result? {
        val raw = body.trim()
        if (raw.isEmpty()) return null
        val text = normalizeText(raw)
        val lower = text.lowercase(Locale.ROOT)
        val rules = ArrayList<String>()

        // 0) 失败/取消/待支付 → 不是有效交易
        val neg = SUCCESS_NEGATIVE.find(text)
        if (neg != null) {
            // 「退款失败」里含「退款」，但整体失败；「已完成退款」不含上述词，正常
            return null
        }
        if (PENDING_NEGATIVE.containsMatchIn(text) && !INTERNAL_MOVE_RE.containsMatchIn(text) && !RED_PACKET_RE.containsMatchIn(text)) {
            // 待支付/等待付款不算已发生交易；红包「待领取」不走这里（它有 RED_PACKET_RE）
            return null
        }
        // 纯优惠券/立减金到账、过期提醒：没有真实交易证据 → 保持 not_payment（不记收入，不记优惠券）。
        if (COUPON_NOTICE_RE.containsMatchIn(text) && !TRANSACTION_EVIDENCE_RE.containsMatchIn(text)) return null

        // 0.5 v2.0：银行/短信广告过滤与通道强制证据
        val hasEvidence = STRONG_EVIDENCE_RE.containsMatchIn(text)
        val hasMarketing = MARKETING_RE.containsMatchIn(text)
        val channelKey = (channel ?: "").trim().lowercase(Locale.ROOT)
        val senderText = (sender ?: "").trim()
        val firstLine = raw.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }.orEmpty()
        val serviceNumber = isServiceNumber(senderText) || SERVICE_NUMBER_RE.containsMatchIn(normalizeText(firstLine))
        val bankOrSmsChannel = channelKey == "sms" || channelKey == "mms" || channelKey == "bank_app" ||
            channelKey == "bank" || channelKey.contains("sms") || channelKey.contains("mms")
        // 银行/短信/服务号通道：必须同时有强交易证据词 + 明确金额
        val requiresEvidence = bankOrSmsChannel || serviceNumber
        if (requiresEvidence) {
            if (!hasEvidence) return null
            if (!hasExplicitAmount(text)) return null
        }
        // 营销文案：无强交易证据词 → 直接丢弃（不解析、不进待核对）
        if (hasMarketing && !hasEvidence) return null
        if (serviceNumber && !hasEvidence) return null

        // 1) 场景判定
        val isRefund = REFUND_RE.containsMatchIn(text)
        val isInternal = !isRefund && INTERNAL_MOVE_RE.containsMatchIn(text)
        val redPacketCouponLike = RED_PACKET_COUPON_RE.containsMatchIn(text) && !RED_PACKET_RECEIPT_RE.containsMatchIn(text)
        val isRedPacket = !isRefund && !isInternal && !redPacketCouponLike && RED_PACKET_RE.containsMatchIn(text)
        val personalTransfer = PERSONAL_TRANSFER_RE.containsMatchIn(text) && !MERCHANT_RECEIPT_RE.containsMatchIn(text)
        val isTransfer = !isRefund && !isInternal && !isRedPacket && (TRANSFER_RE.containsMatchIn(text) || personalTransfer)
        val isAutoDebit = !isRefund && !isInternal && !isRedPacket && !isTransfer && AUTO_DEBIT_RE.containsMatchIn(text)

        val kind: String = when {
            isRefund -> KIND_REFUND
            isInternal -> KIND_INTERNAL_MOVE
            isRedPacket -> KIND_RED_PACKET
            isTransfer -> KIND_TRANSFER
            isAutoDebit -> KIND_AUTO_DEBIT
            else -> KIND_PAYMENT
        }

        // 2) 工作副本：移除日期时间与长单号，避免被当成金额
        var work = DATETIME_RE.replace(text, " ")
        val serialNo = SERIAL_RE.find(text)?.groupValues?.getOrNull(1)?.trim()?.takeIf { it.isNotEmpty() }
            ?: LONG_DIGITS_RE.find(text)?.value?.takeIf { it.length in 16..34 }
        val relatedTxnNo = RELATED_TXN_RE.find(text)?.groupValues?.getOrNull(1)?.trim()?.takeIf { it.isNotEmpty() }
        work = LONG_DIGITS_RE.replace(work, " ")
        work = SERIAL_RE.replace(work, " ")
        work = RELATED_TXN_RE.replace(work, " ")
        // 余额/可用额度不是交易金额（银行短信/银行 App 常附带）
        work = BALANCE_RE.replace(work, " ")

        // 3) 优惠券（仅 payment / auto_debit / transfer 支出场景有意义；红包自身不算优惠券）
        var couponCents = 0L
        val couponSpans = ArrayList<IntRange>()
        if (kind == KIND_PAYMENT || kind == KIND_AUTO_DEBIT || kind == KIND_TRANSFER) {
            val couponMatches = ArrayList<MatchResult>()
            COUPON_RE.findAll(work).forEach { couponMatches.add(it) }
            COUPON_GENERIC_RED_RE.findAll(work).forEach { couponMatches.add(it) }
            COUPON_RED_VERB_RE.findAll(work).forEach { couponMatches.add(it) }
            // 多个正则可能命中同一段文本（如「红包抵扣¥5」被 COUPON_RE 与 COUPON_RED_VERB_RE 同时命中）：
            // 按起点排序，后命中若与已采纳区间重叠则跳过，避免重复扣减优惠。
            couponMatches.sortBy { it.range.first }
            for (m in couponMatches) {
                val cents = parseMoneyToCents(m.groupValues[1]) ?: continue
                // 排除把「付款金额¥30」当作优惠券的误匹配：金额前文若紧跟「付款/支付/实付」等，不纳入
                val prefix = m.value.take(12)
                if (Regex("实付|付款金额|支付金额|收款|到账").containsMatchIn(prefix) && !prefix.contains("优惠") && !prefix.contains("抵扣") && !prefix.contains("立减") && !prefix.contains("满减")) continue
                // 0 元优惠无意义；区间重叠视为同一条优惠
                if (cents <= 0L) continue
                if (couponSpans.any { it.first <= m.range.last && m.range.first <= it.last }) continue
                couponCents += cents
                couponSpans.add(m.range)
                rules.add("coupon:$cents")
            }
            // 去掉优惠金额片段，避免被当作主金额
            if (couponSpans.isNotEmpty()) {
                val chars = StringBuilder(work)
                for (r in couponSpans) {
                    for (i in r.first..r.last) if (i in chars.indices) chars.setCharAt(i, ' ')
                }
                work = chars.toString()
            }
        }
        // v2.0：应还/额度/利率/积分/立减/优惠/最低还款/分期 后面的数字不能当作交易金额（优惠券已在上一步提取）
        val strippedNonTxn = NON_TXN_AMOUNT_RE.replace(work, " ")
        if (strippedNonTxn != work) {
            work = strippedNonTxn
            rules.add("non_txn_amount_excluded")
        }

        // 4) 主金额提取
        var amountCents: Long = 0L
        var needsAmount = false
        var redPacketCents = 0L
        var amountSource = ""

        fun firstMoney(re: Regex, source: String): Long? {
            for (m in re.findAll(work)) {
                var rawMoney: String? = null
                for (gi in 1 until m.groupValues.size) {
                    if (m.groupValues[gi].isNotEmpty()) {
                        rawMoney = m.groupValues[gi]
                        break
                    }
                }
                val c = parseMoneyToCents(rawMoney) ?: continue
                if (c > 0L) {
                    amountSource = source
                    return c
                }
            }
            return null
        }

        if (kind == KIND_RED_PACKET) {
            // 红包：先找红包金额/通用金额；找不到就是待补金额
            val explicit = firstMoney(RED_PACKET_AMOUNT_RE, "red_packet_keyword")
            if (explicit != null) {
                redPacketCents = explicit
                amountCents = explicit
                rules.add("red_packet_amount:$explicit")
            } else {
                val generic = firstMoney(CURRENCY_AMOUNT_RE, "red_packet_currency") ?: firstMoney(PLAIN_AMOUNT_RE, "red_packet_plain")
                if (generic != null) {
                    redPacketCents = generic
                    amountCents = generic
                    rules.add("red_packet_amount:$generic")
                } else {
                    needsAmount = true
                    rules.add("red_packet_needs_amount")
                }
            }
        } else {
            // 4.0 转账：优先取转账/转出/转入/汇出/汇款/收款/到账关键词后的金额（含纯数字、千分位、无符号）
            var net: Long? = null
            if (kind == KIND_TRANSFER) {
                net = firstMoney(TRANSFER_AMOUNT_RE, "transfer_keyword")
                if (net != null) rules.add("transfer_amount_keyword:$net")
            }
            // 4.1 净额关键词优先
            if (net == null) net = firstMoney(NET_AMOUNT_RE, "net_keyword")
            // 4.2 到账/收款金额
            if (net == null) net = firstMoney(RECEIPT_AMOUNT_RE, "receipt_keyword")
            // 4.3 总额关键词（需扣优惠券）
            if (net == null) {
                val gross = firstMoney(GROSS_AMOUNT_RE, "gross_keyword")
                if (gross != null) {
                    net = if (couponCents > 0L && gross > couponCents) {
                        rules.add("gross_minus_coupon:${gross - couponCents}")
                        gross - couponCents
                    } else {
                        gross
                    }
                }
            }
            // 4.4 通用金额
            if (net == null) {
                val generic = firstMoney(CURRENCY_AMOUNT_RE, "currency")
                    ?: firstMoney(PLAIN_AMOUNT_RE, "plain_keyword")
                if (generic != null) {
                    // 仅当原文没有「已支付/实付/支付成功」等净额语义时，通用金额才视为原价并扣减优惠券；
                    // 例如「红包抵扣¥5.00 已支付¥25.00」中的 ¥25.00 已是实付，不能再次扣 5 元。
                    val genericIsGross = couponCents > 0L && generic > couponCents &&
                        amountSource == "currency" && !NET_MARKER_RE.containsMatchIn(text)
                    net = if (genericIsGross) {
                        rules.add("generic_minus_coupon:${generic - couponCents}")
                        generic - couponCents
                    } else {
                        generic
                    }
                }
            }
            // 4.5 转账兜底：无符号纯小数/千分位金额（如「转账给张三 100.00」「[转账] 1,234.56」）
            if (net == null && kind == KIND_TRANSFER) {
                val bare = firstMoney(BARE_DECIMAL_RE, "transfer_bare")
                if (bare != null) {
                    net = bare
                    rules.add("transfer_amount_bare:$bare")
                }
            }
            if (net == null) {
                if (kind == KIND_TRANSFER) {
                    // 转账无金额（如聊天消息仅「[转账]」）：不返回 null，标记 needsAmount 走收件箱/人工核对
                    needsAmount = true
                    rules.add("transfer_needs_amount")
                } else {
                    // 无金额：仅明确的结构化场景（内部划转）允许，其余无法识别
                    return null
                }
            } else {
                amountCents = net
            }
        }

        // 5) 入参金额合法性（防 0 / 异常大额）
        if (amountCents < 0L) return null

        // 6) 方向与分录类型
        var type: String
        var direction: String
        var isRefundOut = false
        var needsReview = false
        when (kind) {
            KIND_REFUND -> {
                type = TYPE_INCOME
                direction = DIRECTION_REFUND
                isRefundOut = true
                rules.add("refund_actual_amount")
            }
            KIND_INTERNAL_MOVE -> {
                type = if (INCOME_RE.containsMatchIn(text) && !EXPENSE_RE.containsMatchIn(text)) TYPE_INCOME else TYPE_EXPENSE
                direction = DIRECTION_UNKNOWN
                rules.add("internal_move_exclude_ledger")
            }
            KIND_RED_PACKET -> {
                val sent = RED_PACKET_SENT_RE.containsMatchIn(text)
                type = if (sent) TYPE_EXPENSE else TYPE_INCOME
                direction = if (sent) DIRECTION_EXPENSE else DIRECTION_INCOME
                rules.add(if (sent) "red_packet_sent" else "red_packet_income")
            }
            KIND_TRANSFER -> {
                // 方向保护：明确收入信号优先；其次明确支出信号；两者都无（如裸「[转账]」）→ 不猜方向、not 自动入账。
                val explicitIn = EXPLICIT_TRANSFER_INCOME_RE.containsMatchIn(text)
                val explicitOut = EXPLICIT_TRANSFER_OUT_RE.containsMatchIn(text)
                val inc = TRANSFER_IN_RE.containsMatchIn(text)
                val out = TRANSFER_OUT_RE.containsMatchIn(text)
                val income: Boolean? = when {
                    explicitIn -> true
                    explicitOut -> false
                    inc && !out -> true
                    out && !inc -> false
                    else -> null
                }
                if (income == null) {
                    needsReview = true
                    type = TYPE_EXPENSE
                    direction = DIRECTION_UNKNOWN
                    rules.add("transfer_ambiguous_review")
                    rules.add("transfer_direction_unknown")
                } else {
                    type = if (income) TYPE_INCOME else TYPE_EXPENSE
                    direction = if (income) DIRECTION_INCOME else DIRECTION_EXPENSE
                    rules.add(if (income) "transfer_in" else "transfer_out")
                }
                if (personalTransfer) rules.add("transfer_personal_chat")
                if (Regex("转出|转入|汇出|汇款").containsMatchIn(text)) rules.add("transfer_bank_keyword")
            }
            KIND_AUTO_DEBIT -> {
                type = TYPE_EXPENSE
                direction = DIRECTION_EXPENSE
                rules.add("auto_debit_expense")
            }
            else -> {
                val income = when {
                    INCOME_RE.containsMatchIn(text) && !Regex("支出|付款成功|支付成功|已支付|已付款|扣款|扣费|消费").containsMatchIn(text) -> true
                    Regex("(?:^|\\s)收入(?:[:：\\s]|$)").containsMatchIn(text) -> true
                    else -> false
                }
                type = if (income) TYPE_INCOME else TYPE_EXPENSE
                direction = if (income) DIRECTION_INCOME else DIRECTION_EXPENSE
                rules.add(if (income) "payment_income" else "payment_expense")
            }
        }

        // 7) 分类（主分类 + 置信度 + 候选分类）
        val decision = categorizeDecision(kind, text, type)
        if (decision.confidence < 0.5) rules.add("category_low_confidence")
        // 8) 标题与商户/交易对方
        val title = extractTitle(raw)
        val counterparty = extractCounterparty(kind, text, raw)
        val merchant = counterparty ?: title

        val actualPaid: Long? = when {
            needsAmount -> null
            kind == KIND_RED_PACKET -> amountCents
            kind == KIND_INTERNAL_MOVE -> amountCents
            else -> amountCents
        }

        return Result(
            title = title,
            amountCents = amountCents,
            category = decision.category,
            type = type,
            merchant = merchant,
            isRefund = isRefundOut,
            kind = kind,
            counterparty = counterparty,
            serialNo = serialNo,
            relatedTxnNo = relatedTxnNo,
            needsAmount = needsAmount,
            excludeFromLedger = kind == KIND_INTERNAL_MOVE,
            couponCents = couponCents,
            redPacketCents = redPacketCents,
            actualPaidCents = actualPaid,
            appliedRules = rules,
            needsReview = needsReview,
            categoryConfidence = decision.confidence,
            categorySource = "parser",
            candidateCategories = decision.candidates,
        ).let { r ->
            // 附加规则说明（保持 data class copy 的可读性）
            r.copy(appliedRules = rules + listOf("regex_rules:v1", "rule_version:$RULE_VERSION"))
        }
    }

    // ---------------------------------------------------------------------
    // 金额 / 去重 / 辅助
    // ---------------------------------------------------------------------

    /** "1,234.56" / "0.01" / "12" → 分；非法（超过 2 位小数、非数字、溢出）→ null。 */
    fun parseMoneyToCents(raw: String?): Long? {
        if (raw == null) return null
        val s = raw.trim().replace(",", "").replace("，", "")
        if (s.isEmpty()) return null
        if (!Regex("^\\d+(?:\\.\\d{1,2})?$").matches(s)) return null
        val parts = s.split(".")
        val whole = parts[0].toLongOrNull() ?: return null
        val frac = if (parts.size == 2) parts[1].padEnd(2, '0').toLongOrNull() ?: return null else 0L
        if (whole > 1_000_000_000L) return null
        return whole * 100L + frac
    }

    /** 分 → "12.30"（用于通知/调试）。 */
    fun formatCents(cents: Long): String {
        val sign = if (cents < 0) "-" else ""
        val abs = kotlin.math.abs(cents)
        return sign + (abs / 100L) + "." + (abs % 100L).toString().padStart(2, '0')
    }

    /**
     * 去重源串：优先交易单号；没有单号时用 场景|类型|金额|主体|分钟级时间桶（避免相同金额的连续两笔被误合并）。
     * @param minuteBucket 由监听器传入（例如 postedAt / 60_000）
     */
    fun dedupSource(r: Result, packageName: String, minuteBucket: Long): String {
        val serial = r.serialNo?.takeIf { it.isNotEmpty() }
        if (serial != null) return "serial|$packageName|${r.kind}|$serial"
        return listOf(
            "fallback", packageName, r.kind, r.type, r.amountCents.toString(),
            r.counterparty ?: r.merchant, minuteBucket.toString()
        ).joinToString("|")
    }

    /** SHA-256 十六进制（去重哈希；服务端还会再按 owner 包一层）。 */
    fun sha256Hex(input: String): String {
        val md = MessageDigest.getInstance("SHA-256")
        val bytes = md.digest(input.toByteArray(Charsets.UTF_8))
        val sb = StringBuilder(bytes.size * 2)
        for (b in bytes) sb.append(String.format(Locale.ROOT, "%02x", b.toInt() and 0xFF))
        return sb.toString()
    }

    /** 完整去重哈希：dedup = sha256(dedupSource)。 */
    fun dedupHash(r: Result, packageName: String, minuteBucket: Long): String = sha256Hex(dedupSource(r, packageName, minuteBucket))

    /** 通知文本归一（全角符号→半角、全角空格→空格）；纯字符串处理，无 Android 依赖。 */
    internal fun normalizeText(raw: String): String =
        raw.replace('\u3000', ' ').replace("：", ":").replace("，", ",").replace("（", "(").replace("）", ")")

    /**
     * 从通知文本中尽力提取金额（分），用于未解析通知的人工核对条目（不判断是否支付/成功）。
     * 会先剥离日期时间、长单号、交易号与余额/额度，避免把日期/卡号/余额当金额。
     */
    fun extractAmountCents(body: String): Long? {
        val raw = body.trim()
        if (raw.isEmpty()) return null
        val text = normalizeText(raw)
        var work = DATETIME_RE.replace(text, " ")
        work = LONG_DIGITS_RE.replace(work, " ")
        work = SERIAL_RE.replace(work, " ")
        work = RELATED_TXN_RE.replace(work, " ")
        work = BALANCE_RE.replace(work, " ")
        work = NON_TXN_AMOUNT_RE.replace(work, " ")

        fun first(re: Regex): Long? {
            for (m in re.findAll(work)) {
                for (gi in 1 until m.groupValues.size) {
                    val v = m.groupValues[gi]
                    if (v.isNotEmpty()) {
                        val c = parseMoneyToCents(v)
                        if (c != null && c > 0L) return c
                        break
                    }
                }
            }
            return null
        }
        return first(TRANSFER_AMOUNT_RE)
            ?: first(NET_AMOUNT_RE)
            ?: first(RECEIPT_AMOUNT_RE)
            ?: first(CURRENCY_AMOUNT_RE)
            ?: first(PLAIN_AMOUNT_RE)
            ?: first(BARE_DECIMAL_RE)
    }

    /**
     * 是否是「看起来像支付/转账，但规则未解析成功」的通知（用于监听器写入人工核对队列，避免静默丢弃）。
     * 显式失败/取消/关闭、纯优惠券通知、普通待支付（非转账）返回 false。
     */
    fun looksReviewable(body: String, channel: String? = null, sender: String? = null): Boolean {
        val raw = body.trim()
        if (raw.isEmpty()) return false
        val text = normalizeText(raw)
        if (SUCCESS_NEGATIVE.containsMatchIn(text)) return false
        if (COUPON_NOTICE_RE.containsMatchIn(text) && !TRANSACTION_EVIDENCE_RE.containsMatchIn(text)) return false
        // v2.0：营销广告无强交易证据词 → 不是待核对账单（不进 review_queue）
        val hasEvidence = STRONG_EVIDENCE_RE.containsMatchIn(text)
        val hasMarketing = MARKETING_RE.containsMatchIn(text)
        if (hasMarketing && !hasEvidence) return false
        val channelKey = (channel ?: "").trim().lowercase(Locale.ROOT)
        val senderText = (sender ?: "").trim()
        val firstLine = raw.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }.orEmpty()
        val serviceNumber = isServiceNumber(senderText) || SERVICE_NUMBER_RE.containsMatchIn(normalizeText(firstLine))
        val bankOrSmsChannel = channelKey == "sms" || channelKey == "mms" || channelKey == "bank_app" ||
            channelKey == "bank" || channelKey.contains("sms") || channelKey.contains("mms")
        if ((bankOrSmsChannel || serviceNumber) && !hasEvidence) return false
        val amountText = DATETIME_RE.replace(text, " ")
        val hasAmount = REVIEW_AMOUNT_RE.containsMatchIn(amountText)
        val strong = REVIEW_STRONG_KEYWORD_RE.containsMatchIn(text)
        val generic = REVIEW_GENERIC_KEYWORD_RE.containsMatchIn(text)
        if (PENDING_NEGATIVE.containsMatchIn(text) && !strong) return false
        return strong || (generic && hasAmount)
    }

    /** 是否看起来像一条支付类通知（用于监听器快速过滤 package/title，不解析金额）。 */
    fun looksLikePayment(title: String?, text: String?): Boolean {
        val t = (title ?: "") + " " + (text ?: "")
        if (t.isBlank()) return false
        if (SUCCESS_NEGATIVE.containsMatchIn(t)) return false
        if (PENDING_NEGATIVE.containsMatchIn(t) && !INTERNAL_MOVE_RE.containsMatchIn(t) && !RED_PACKET_RE.containsMatchIn(t)) return false
        if (REFUND_RE.containsMatchIn(t) || INTERNAL_MOVE_RE.containsMatchIn(t) || RED_PACKET_RE.containsMatchIn(t)) return true
        if (TRANSFER_RE.containsMatchIn(t) || AUTO_DEBIT_RE.containsMatchIn(t)) return true
        return PAYMENT_CONTEXT_RE.containsMatchIn(t)
    }

    // ---------------------------------------------------------------------
    // 内部辅助
    // ---------------------------------------------------------------------

    data class CategoryDecision(val category: String, val confidence: Double, val candidates: List<String>)

    private fun categorizeDecision(kind: String, text: String, type: String): CategoryDecision {
        if (kind == KIND_REFUND) return CategoryDecision("退款", 1.0, listOf("退款"))
        if (kind == KIND_RED_PACKET) return CategoryDecision("红包", 1.0, listOf("红包"))
        if (kind == KIND_TRANSFER) return CategoryDecision("转账", 1.0, listOf("转账"))
        if (kind == KIND_INTERNAL_MOVE) {
            val cat = when {
                Regex("还款|借呗|花呗|白条").containsMatchIn(text) -> "还款"
                Regex("提现|充值|转入|转出|零钱通|余额宝|理财|基金|赎回").containsMatchIn(text) -> "理财"
                else -> "内部划转"
            }
            return CategoryDecision(cat, if (cat == "内部划转") 0.9 else 0.95, listOf(cat))
        }
        if (kind == KIND_AUTO_DEBIT) {
            val t = text.lowercase(Locale.ROOT)
            val cat = when {
                Regex("视频|音乐|会员|爱奇艺|腾讯|优酷|芒果|bilibili|哔哩|网易云|qq音乐|网盘|云存储|icloud|订阅|续费|连续包|netflix|spotify|wps|office|百度网盘|夸克|知乎|微博|keep|迅雷").containsMatchIn(t) -> "会员订阅"
                Regex("话费|流量|手机|移动|联通|电信|宽带|中国移动|中国联通|中国电信").containsMatchIn(t) -> "通讯"
                Regex("电费|水费|燃气|物业|房租|国家电网|南方电网|供电").containsMatchIn(t) -> "居家"
                Regex("保险|寿险|车险|医疗险|重疾|意外险|平安保险|众安").containsMatchIn(t) -> "保险"
                Regex("加油|停车|高速|etc|充电桩|特斯拉|比亚迪|车辆|车险").containsMatchIn(t) -> "交通"
                Regex("游戏|steam|app store|google play|点券|网易游戏|米哈游|原神").containsMatchIn(t) -> "娱乐"
                else -> "自动扣款"
            }
            val conf = if (cat == "自动扣款") 0.85 else 0.9
            return CategoryDecision(cat, conf, listOf(cat))
        }
        // payment / 普通
        val t = text.lowercase(Locale.ROOT)
        val groups: List<Pair<String, Regex>> = listOf(
            "收入" to Regex("工资|薪资|薪酬|奖金|报销|利息|分红|退税"),
            "餐饮" to Regex("餐|饭|美团外卖|饿了么|肯德基|麦当劳|星巴克|瑞幸|奶茶|咖啡|小吃|火锅|烧烤|食堂|早餐|午餐|晚餐|夜宵|美食|零食|水果|汉堡|必胜客|海底捞|喜茶|蜜雪"),
            "交通" to Regex("滴滴|出行|地铁|公交|打车|高铁|火车|机票|航空|加油|停车|高速|共享单车|哈啰|青桔|12306|出租车|网约车|过路费"),
            "购物" to Regex("超市|便利店|淘宝|京东|拼多多|天猫|购物|商场|百货|7-11|全家|罗森|盒马|永辉|沃尔玛|山姆|优衣库|唯品会|闲鱼|得物|小米之家"),
            "娱乐" to Regex("电影|游戏|视频|音乐|会员|娱乐|ktv|演出|门票|steam|网吧"),
            "医疗" to Regex("医院|药房|药店|挂号|体检|疫苗|诊所|医疗|口腔|牙科"),
            "居家" to Regex("房租|电费|水费|燃气|物业|宽带|居家|家政|装修|家具|宜家"),
            "教育" to Regex("学费|培训|教育|课程|考试|书店|图书|得到|知识付费"),
            "生活" to Regex("快递|话费|流量|理发|洗衣|生活服务|闪送|跑腿"),
        )
        val matched = ArrayList<String>()
        for ((cat, re) in groups) {
            if (cat == "收入" && type != TYPE_INCOME) continue
            if (re.containsMatchIn(t)) matched.add(cat)
        }
        if (matched.isNotEmpty()) {
            return CategoryDecision(matched.first(), 0.9, matched.toList())
        }
        if (type == TYPE_INCOME) {
            return CategoryDecision("收入", 0.8, listOf("收入"))
        }
        // 兜底（一个关键词都没命中）：不再写死「其他」，留空并给低置信度，交给规则/历史/人工
        return CategoryDecision("", 0.3, emptyList())
    }

    /** 兼容旧测试/内部调用：只返回分类名（低置信度返回空串）。 */
    private fun categorize(kind: String, text: String, type: String): String =
        categorizeDecision(kind, text, type).category

    /** 文本中是否有明确的交易金额（剥离日期/长单号/余额/语义排除金额后）。 */
    private fun hasExplicitAmount(text: String): Boolean {
        var work = DATETIME_RE.replace(text, " ")
        work = LONG_DIGITS_RE.replace(work, " ")
        work = SERIAL_RE.replace(work, " ")
        work = RELATED_TXN_RE.replace(work, " ")
        work = BALANCE_RE.replace(work, " ")
        work = NON_TXN_AMOUNT_RE.replace(work, " ")
        return REVIEW_AMOUNT_RE.containsMatchIn(work) || PLAIN_AMOUNT_RE.containsMatchIn(work) || BARE_DECIMAL_RE.containsMatchIn(work)
    }

    /** 发送方是否为 1069/1065/106 服务号（或带【】包裹的服务号）。 */
    internal fun isServiceNumber(sender: String): Boolean {
        val s = normalizeText(sender).trim()
        if (s.isEmpty()) return false
        val cleaned = s.trim('【', '】', '[', ']', ' ', '\n')
        return SERVICE_NUMBER_RE.containsMatchIn(cleaned)
    }

    private fun extractTitle(raw: String): String {
        val firstLine = raw.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() } ?: raw.trim()
        return if (firstLine.length > 48) firstLine.substring(0, 48) else firstLine
    }

    private fun extractCounterparty(kind: String, text: String, raw: String = ""): String? {
        val patterns = when (kind) {
            KIND_TRANSFER -> listOf(
                "收到\\s*([^\\s,，。:：¥￥\\d]{1,16}?)\\s*的?转账",
                "([^\\s,，。:：¥￥\\d]{1,16}?)\\s*的转账",
                "向\\s*([^\\s,，。:：¥￥\\d]{1,16}?)\\s*(?:转账|汇款)",
                "转账给\\s*([^\\s,，。:：¥￥\\d]{1,16})",
                "转给\\s*([^\\s,，。:：¥￥\\d]{1,16})",
                "([^\\s,，。:：¥￥\\d]{1,16}?)\\s*(?:向你|给你|向您|给您)转账",
                "(?:收款人|收款方|对方|转账对象)\\s*[:：]?\\s*([^\\s,，。:：]{1,16})"
            )
            KIND_RED_PACKET -> listOf(
                "(?:领取了|领取|抢到了?|收到)\\s*([^\\s,，。:：的]{1,12})\\s*的?红包",
                "([^\\s,，。:：]{1,16}?)\\s*(?:给你发|向你发|给你|向你|发了|发出的?|的)(?:了)?(?:一个|个)?红包",
                "(?:发红包|发送红包|收到)\\s*(?:人)?\\s*[:：]?\\s*([^\\s,，。:：]{1,16})",
                "(?:对方|发送方|领取人)\\s*[:：]?\\s*([^\\s,，。:：]{1,16})"
            )
            KIND_REFUND -> listOf(
                "(?:退款至|退回至|退款到)\\s*([^\\s,，。:：]{1,16})",
                "(?:商户|商家|对方)\\s*[:：]?\\s*([^\\s,，。:：]{1,16})"
            )
            else -> listOf(
                "(?:商户|商家|收款方|收款人|付款给|交易对方|对方账户|对方)\\s*[:：]?\\s*([^\\s,，。:：]{1,16})"
            )
        }
        for (p in patterns) {
            val m = Regex(p).find(text) ?: continue
            var v = m.groupValues.getOrNull(1)?.trim()?.trim('"', '\'', '“', '”', '。', ',', '，') ?: continue
            if (v.length < 2) continue
            // 去掉明显的噪声词
            v = v.replace(Regex("^(?:您|你|我)"), "").trim()
            if (v.length in 1..20 && !Regex("^(?:成功|失败|已到账|收款|付款|支付|转账|一个|个|了|他|她|TA|ta|您的|你的|我的|红包|一个红包|领取|待领取|已领取|发送|发送方|对方|收|发|收钱|已收)$").matches(v)) return v
        }
        // 个人聊天型转账（标题=对方昵称，如「张三\n[转账] 100.00」「张三\n你已收款」）：标题可作为交易对方
        if (kind == KIND_TRANSFER && raw.isNotBlank()) {
            val firstLine = raw.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }.orEmpty()
            if (firstLine.length in 1..20 &&
                !Regex("微信|支付宝|银行|短信|支付|收款|付款|转账|成功|失败|通知|助手|服务|¥|￥|[0-9]").containsMatchIn(firstLine)
            ) return firstLine.replace(Regex("^(?:您|你|我)"), "").trim().takeIf { it.length >= 1 }
        }
        return null
    }
}
