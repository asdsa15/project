/// 今日待核对（v1.7）纯 Dart 合并逻辑。
///
/// 不依赖 Flutter / shared_preferences：`outboxEntries` 既可传 `OutboxEntry`
/// 对象（鸭子类型读取字段），也可传已序列化的 `Map`，方便单测。
library;

/// 「需要我处理」分区状态。
const String kReconcileNeedsMe = 'needs_me';

/// 「系统重试中」分区状态。
const String kReconcileSystemRetrying = 'system_retrying';

/// 疑似重复（服务端 `duplicate_suspect`）。
const String kReasonDuplicateSuspect = 'duplicate_suspect';

/// 需要补金额。
const String kReasonNeedsAmount = 'needs_amount';

/// 需要选分类。
const String kReasonNeedsCategory = 'needs_category';

/// 识别失败待处理。
const String kReasonRecognitionFailed = 'recognition_failed';

/// 本机发件箱条目同步失败。
const String kReasonOutboxFailed = 'outbox_failed';

/// 本机发件箱条目等待同步（系统重试中）。
const String kReasonOutboxPending = 'outbox_pending';

const Map<String, String> _reasonLabels = <String, String>{
  'needs_amount': '需要补金额',
  'payment_pending': '待确认入账',
  'needs_category': '需要选分类',
  'needs_account': '需要选账户',
  'needs_merchant': '需要补商户',
  'duplicate_suspect': '疑似重复',
  'recognition_failed': '识别失败待处理',
  'ocr_failed': '识别失败待处理',
  'payment_failed': '入账失败待处理',
  'payment_retry': '入账重试中',
  'retry_failed': '重试失败待处理',
  'bill_pending': '待确认账单',
  'system_retrying': '系统重试中',
  'outbox_failed': '同步失败待处理',
  'outbox_pending': '系统重试中',
  'unknown': '待核对',
};

/// 原因 code → 中文状态标签；未知 code 原样回退，空值回退「待核对」。
String reconcileReasonLabel(String reason) {
  final key = reason.trim();
  if (key.isEmpty) return '待核对';
  final mapped = _reasonLabels[key];
  if (mapped != null) return mapped;
  // 服务端 payment_pending 的 detail 里明确写了「待补金额」时按补金额展示。
  return key;
}

/// 一条待核对项（服务端 needs_me / system_retrying 或本机发件箱合并后的统一模型）。
class ReconcileItem {
  /// 稳定去重 ID。
  final String id;

  /// 来源：`server`（服务端）或 `outbox`（本机发件箱）。
  final String source;

  final String title;

  /// 金额（元）；`null` 表示金额待补。
  final double? amount;

  /// 发生/创建日期（`YYYY-MM-DD` 或 ISO 串）。
  final String? date;

  /// 原因 code（见 [reconcileReasonLabel]）。
  final String reason;

  /// 分区状态：`needs_me` 或 `system_retrying`。
  final String status;

  /// 服务端或本地给出的补充说明。
  final String? detail;

  /// 服务端原始来源 ID（可空）。
  final String? sourceId;

  /// v2.5.15：服务端为 duplicate_suspect 生成的内容指纹（不依赖交易 ID）。
  final String? fingerprint;

  /// v2.5.22：服务端给出的疑似重复候选集合与可合并判定（客户端绝不按金额猜配对）。
  final List<String> candidateIds;
  final List<Map<String, dynamic>> candidates;
  final bool? canMerge;
  final String? mergeBlockedReason;
  final bool sameAmountDiffMerchant;

  const ReconcileItem({
    required this.id,
    required this.source,
    required this.title,
    this.amount,
    this.date,
    required this.reason,
    required this.status,
    this.detail,
    this.sourceId,
    this.fingerprint,
    this.candidateIds = const <String>[],
    this.candidates = const <Map<String, dynamic>>[],
    this.canMerge,
    this.mergeBlockedReason,
    this.sameAmountDiffMerchant = false,
  });

  bool get isNeedsMe => status == kReconcileNeedsMe;
  bool get isRetrying => status == kReconcileSystemRetrying;
  bool get hasAmount => amount != null;

  /// 中文原因标签（未知 code 回退原串）。
  String get reasonLabel => reconcileReasonLabel(reason);

  @override
  String toString() =>
      'ReconcileItem($id, $status, $reason, amount=$amount, title=$title)';
}

/// 合并后的两个分区与计数。
class ReconcileMergeResult {
  /// 需要我处理（服务端 needs_me + 本机 failed 发件箱条目）。
  final List<ReconcileItem> needsMe;

  /// 系统重试中（服务端 system_retrying + 本机 pending/unknown 发件箱条目）。
  final List<ReconcileItem> retrying;

  const ReconcileMergeResult({
    required this.needsMe,
    required this.retrying,
  });

  int get needsMeCount => needsMe.length;
  int get retryingCount => retrying.length;
  int get totalCount => needsMe.length + retrying.length;

  /// 两组都空才是空态：「今天没有需要核对的账」。
  bool get isEmpty => needsMe.isEmpty && retrying.isEmpty;
  bool get isNotEmpty => !isEmpty;

  List<ReconcileItem> get all => <ReconcileItem>[...needsMe, ...retrying];
}

Map<String, dynamic> _asMap(dynamic raw) {
  if (raw is Map) {
    return raw.map((k, v) => MapEntry<String, dynamic>(k.toString(), v));
  }
  return const <String, dynamic>{};
}

String _str(dynamic v) => v == null ? '' : v.toString().trim();

double? _asAmount(dynamic v) {
  double? d;
  if (v is num) {
    d = v.toDouble();
  } else if (v != null) {
    d = double.tryParse(v.toString().trim());
  }
  if (d == null || !d.isFinite) return null;
  return double.parse(d.toStringAsFixed(2));
}

String? _asDate(dynamic v) {
  final s = _str(v);
  if (s.isEmpty) return null;
  if (s.length >= 10 && RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(s)) {
    return s.substring(0, 10);
  }
  return s;
}

ReconcileItem? _serverItem(dynamic raw, {required String fallbackStatus}) {
  final m = _asMap(raw);
  if (m.isEmpty) return null;
  final kind = _str(m['kind'] ?? m['reason']);
  final key = _str(m['key'] ?? m['id']);
  final sourceId = _str(m['source_id']);
  final titleRaw = _str(m['title']);
  final detail = _str(m['detail']);
  final date = _asDate(m['occurred_at'] ?? m['date'] ?? m['created_at']);
  double? amount = _asAmount(m['amount']);
  if (amount == null) {
    final cents = _asAmount(m['amount_cents']);
    if (cents != null) amount = double.parse((cents / 100).toStringAsFixed(2));
  }
  final statusRaw = _str(m['status']);
  final status = statusRaw == kReconcileSystemRetrying ||
          statusRaw == kReconcileNeedsMe
      ? statusRaw
      : fallbackStatus;

  var reason = kind.isEmpty ? 'unknown' : kind;
  // 服务端 payment_pending 实际只有「待补金额」与「待确认入账」两种 detail。
  if (kind == 'payment_pending' && detail.contains('补金额')) {
    reason = kReasonNeedsAmount;
  }
  final title = titleRaw.isNotEmpty
      ? titleRaw
      : (detail.isNotEmpty ? detail : reconcileReasonLabel(reason));

  String id = key;
  if (id.isEmpty && sourceId.isNotEmpty && kind.isNotEmpty) {
    id = '$kind:$sourceId';
  }
  if (id.isEmpty) {
    id = 'server:$kind:${date ?? ''}:${amount ?? ''}:$title';
  }
  final fingerprint = _str(m['fingerprint']);
  final rawCandidateIds = m['candidate_ids'];
  final candidateIds = rawCandidateIds is List
      ? rawCandidateIds
            .map((e) => _str(e))
            .where((e) => e.isNotEmpty)
            .toList(growable: false)
      : const <String>[];
  final rawCandidates = m['candidates'];
  final candidates = rawCandidates is List
      ? rawCandidates
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList(growable: false)
      : const <Map<String, dynamic>>[];
  final canMerge = m['can_merge'] is bool ? m['can_merge'] as bool : null;
  final mergeBlockedReason = _str(m['merge_blocked_reason']);
  final sameAmountDiffMerchant = m['same_amount_diff_merchant'] == true;
  return ReconcileItem(
    id: id,
    source: 'server',
    title: title,
    amount: amount,
    date: date,
    reason: reason,
    status: status,
    detail: detail.isEmpty ? null : detail,
    sourceId: sourceId.isEmpty ? null : sourceId,
    fingerprint: fingerprint.isEmpty ? null : fingerprint,
    candidateIds: candidateIds,
    candidates: candidates,
    canMerge: canMerge,
    mergeBlockedReason: mergeBlockedReason.isEmpty ? null : mergeBlockedReason,
    sameAmountDiffMerchant: sameAmountDiffMerchant,
  );
}

const Map<String, String> _resourceLabels = <String, String>{
  'todos': '待办',
  'transactions': '记账',
  'payment-events': '支付记录',
  'subscriptions': '订阅',
  'recurring-rules': '周期记账',
  'recurring_bills': '周期账单',
  'bills': '账单',
  'shopping': '购物清单',
  'shopping-items': '购物项',
  'goals': '目标',
  'events': '日程',
  'homework': '作业',
  'homework-records': '作业记录',
  'trip-memories': '旅行回忆',
  'trip-participants': '旅行成员',
  'pantry-items': '食材库存',
  'focus-sessions': '专注记录',
  'task-handoffs': '任务交接',
  'medications': '药品',
  'medication-logs': '服药记录',
  'assets': '资产',
  'pets': '宠物',
  'family-members': '家庭成员',
  'member-settings': '成员设置',
};

Map<String, dynamic> _outboxToMap(dynamic entry) {
  if (entry is Map) return _asMap(entry);
  if (entry == null) return const <String, dynamic>{};
  try {
    final dynamic e = entry;
    final dynamic payload = e.payload;
    return <String, dynamic>{
      'op': e.op,
      'resource': e.resource,
      'id': e.id,
      'payload': payload is Map ? Map<String, dynamic>.from(payload) : null,
      'attempts': e.attempts,
      'created_at': e.createdAt,
      'status': e.status,
      'last_error': e.lastError,
    };
  } catch (_) {
    return const <String, dynamic>{};
  }
}

ReconcileItem? _outboxItem(dynamic rawEntry, {required DateTime now}) {
  final e = _outboxToMap(rawEntry);
  if (e.isEmpty) return null;
  final resource = _str(e['resource']);
  final entryId = _str(e['id']);
  final op = _str(e['op']).isEmpty ? 'upsert' : _str(e['op']);
  final statusRaw = _str(e['status']).toLowerCase();
  final failed = statusRaw == 'failed';
  final attempts = e['attempts'] is num
      ? (e['attempts'] as num).toInt()
      : int.tryParse(_str(e['attempts'])) ?? 0;
  final payload = _asMap(e['payload']);
  final payloadTitle = _pickPayloadTitle(payload);
  final label = _resourceLabels[resource] ?? (resource.isEmpty ? '记录' : resource);
  final verb = op == 'delete' ? '删除' : '';
  final title = payloadTitle.isNotEmpty
      ? '$verb$label「$payloadTitle」'
      : '$verb$label';
  final created = _str(e['created_at'] ?? e['createdAt']);
  final date = _asDate(created);
  final lastError = _str(e['last_error'] ?? e['lastError']);

  final String detail;
  if (failed) {
    detail = lastError.isNotEmpty ? lastError : '同步失败，等待重新提交';
  } else if (attempts > 0) {
    detail = '已尝试 $attempts 次，等待网络恢复后自动重试';
  } else {
    detail = '已保存在本机，等待同步到服务器后自动核对';
  }

  String id = 'outbox:$resource:$entryId';
  if (entryId.isEmpty) {
    id = 'outbox:$resource:$op:$created:${payloadTitle.hashCode}';
  }
  // 显式引用 now 以保留参数位（保留未来的相对时间文案能力，不影响结果）。
  assert(now.year > 0);
  return ReconcileItem(
    id: id,
    source: 'outbox',
    title: title,
    amount: _asAmount(payload['amount']),
    date: date,
    reason: failed ? kReasonOutboxFailed : kReasonOutboxPending,
    status: failed ? kReconcileNeedsMe : kReconcileSystemRetrying,
    detail: detail,
    sourceId: entryId.isEmpty ? null : entryId,
  );
}

String _pickPayloadTitle(Map<String, dynamic> payload) {
  for (final key in const <String>[
    'title',
    'name',
    'merchant',
    'counterparty',
    'note',
    'content',
    'summary',
    'label',
  ]) {
    final v = _str(payload[key]);
    if (v.isNotEmpty) return v;
  }
  return '';
}

/// 合并服务端待核对结果与本机发件箱。
///
/// - 服务端 `needs_me` → 「需要我处理」；服务端 `system_retrying`（或
///   [serverRetrying] 里的条目）→ 「系统重试中」。
/// - 本机发件箱 `failed` → 「需要我处理」；`pending` / 未知状态 → 「系统重试中」。
/// - 去重：按稳定 ID（服务端 `key`/`id`，本机 `outbox:<resource>:<id>`），
///   先出现者优先；服务端条目优先于本机条目，同 ID 不重复计数。
/// - [serverResponse] 可直接传 `GET /api/reconcile/today` 的整个响应体
///   （读取 `items` / `needs_me` / `system_retrying`）。
ReconcileMergeResult mergeReconcile({
  List<dynamic>? serverNeedsMe,
  List<dynamic>? serverRetrying,
  Iterable<dynamic>? outboxEntries,
  List<dynamic>? serverItems,
  Map<String, dynamic>? serverResponse,
  DateTime? now,
  String? currentMemberId,
}) {
  final needs = <String, ReconcileItem>{};
  final retry = <String, ReconcileItem>{};
  final seen = <String>{};

  void addNeeds(ReconcileItem? item) {
    if (item == null) return;
    if (!seen.add(item.id)) return;
    needs[item.id] = item;
  }

  void addRetry(ReconcileItem? item) {
    if (item == null) return;
    if (!seen.add(item.id)) return;
    retry[item.id] = item;
  }

  final rawNeeds = <dynamic>[...?serverNeedsMe];
  final rawRetry = <dynamic>[...?serverRetrying];
  if (serverResponse != null) {
    final resp = _asMap(serverResponse);
    final rn = resp['needs_me'];
    if (rn is List) rawNeeds.addAll(rn);
    final rr = resp['system_retrying'] ?? resp['retrying'];
    if (rr is List) rawRetry.addAll(rr);
    final items = resp['items'];
    if (items is List) {
      for (final it in items) {
        final m = _asMap(it);
        if (_str(m['status']) == kReconcileSystemRetrying) {
          rawRetry.add(it);
        } else {
          rawNeeds.add(it);
        }
      }
    }
  }
  if (serverItems != null) {
    for (final it in serverItems) {
      final m = _asMap(it);
      if (_str(m['status']) == kReconcileSystemRetrying) {
        rawRetry.add(it);
      } else {
        rawNeeds.add(it);
      }
    }
  }

  for (final raw in rawNeeds) {
    addNeeds(_serverItem(raw, fallbackStatus: kReconcileNeedsMe));
  }
  for (final raw in rawRetry) {
    addRetry(_serverItem(raw, fallbackStatus: kReconcileSystemRetrying));
  }
  final clock = now ?? DateTime.now();
  for (final entry in outboxEntries ?? const <dynamic>[]) {
    // Phase 2 账号严格隔离：发件箱条目若带明确归属人且不是当前成员，绝不混入当前账号待核对。
    if (currentMemberId != null && currentMemberId.trim().isNotEmpty) {
      final map = _outboxToMap(entry);
      final payload = _asMap(map['payload']);
      final owner = _str(
        map['owner_id'] ?? map['user_id'] ?? payload['owner_id'] ?? payload['user_id'],
      );
      if (owner.isNotEmpty && owner != currentMemberId) continue;
    }
    final item = _outboxItem(entry, now: clock);
    if (item == null) continue;
    if (item.isNeedsMe) {
      addNeeds(item);
    } else {
      addRetry(item);
    }
  }

  return ReconcileMergeResult(
    needsMe: List<ReconcileItem>.unmodifiable(needs.values),
    retrying: List<ReconcileItem>.unmodifiable(retry.values),
  );
}

/// 净消费 = 消费 − 退款；还信用卡（内部划转/转账）不计入消费。
///
/// 例：消费 300、退款 50（另有一笔 30 退款）→ 220；还信用卡 300 不参与计算。
/// 与 `creditCardRepayment` 参数仅为语义显式：归类上它属于转账，不进入消费。
double netConsumption({
  required num expense,
  required num refund,
  required num creditCardRepayment,
}) {
  // 还信用卡是账户间划转（转账/内部流转），不是新消费：不计入、也不扣减。
  assert(creditCardRepayment.isFinite || true);
  final net = expense.toDouble() - refund.toDouble();
  if (!net.isFinite) return 0;
  final rounded = double.parse(net.toStringAsFixed(2));
  return rounded == 0 ? 0 : rounded;
}

/// 某笔流水是否计入消费：只有支出且不是转账（`kind == 'transfer'`，含还信用卡）。
bool countsTowardConsumption({required String type, String? kind}) {
  final t = type.trim().toLowerCase();
  final k = (kind ?? '').trim().toLowerCase();
  if (k == 'transfer' || k == 'repayment') return false;
  return t == 'expense';
}

/// 北京时间的日期键（`YYYY-MM-DD`）。
String beijingDayKey(DateTime time) {
  final bj = time.toUtc().add(const Duration(hours: 8));
  return '${bj.year.toString().padLeft(4, '0')}-'
      '${bj.month.toString().padLeft(2, '0')}-'
      '${bj.day.toString().padLeft(2, '0')}';
}

/// 把用户输入的金额（元）解析成「分」；空白、非数字、≤0、超过两位小数返回 null。
///
/// 允许前导 `¥`/`￥`、千分位逗号与首尾空白；不接受负数、科学计数法。
int? parseYuanToCents(String raw) {
  var s = raw.trim();
  s = s.replaceAll('¥', '').replaceAll('￥', '').replaceAll(',', '').replaceAll(' ', '');
  if (s.isEmpty) return null;
  if (!RegExp(r'^\d+(\.\d{1,2})?$').hasMatch(s)) return null;
  final parts = s.split('.');
  final yuan = int.tryParse(parts.first);
  if (yuan == null) return null;
  var centsPart = parts.length > 1 ? parts[1] : '';
  while (centsPart.length < 2) {
    centsPart = '${centsPart}0';
  }
  final cents = int.tryParse(centsPart);
  if (cents == null) return null;
  final total = yuan * 100 + cents;
  if (total <= 0) return null;
  // 上限 9,999,999.99 元：与固定开销等接口的金额上限保持一致。
  if (total > 999999999) return null;
  return total;
}

/// 今日收支概览（元）。净消费只按「支出 − 退款」计算。
class ConsumptionSummary {
  /// 今日消费合计（支出，不含转账/还信用卡）。
  final double expense;

  /// 今日退款合计（冲减消费）。
  final double refund;

  /// 今日还信用卡/内部划转合计（不计入净消费）。
  final double creditCardRepayment;

  /// 今日净消费 = [expense] − [refund]。
  final double net;

  final int expenseCount;
  final int refundCount;
  final int creditCardRepaymentCount;

  const ConsumptionSummary({
    this.expense = 0,
    this.refund = 0,
    this.creditCardRepayment = 0,
    this.net = 0,
    this.expenseCount = 0,
    this.refundCount = 0,
    this.creditCardRepaymentCount = 0,
  });
}

double _round2(num v) {
  final r = double.parse(v.toDouble().toStringAsFixed(2));
  return r == 0 ? 0 : r;
}

bool _isRefundRow(Map<String, dynamic> row) {
  final kind = _str(row['kind']).toLowerCase();
  if (kind == 'refund') return true;
  final type = _str(row['type']).toLowerCase();
  if (type != 'income') return false;
  final category = _str(row['category']).trim();
  final note = _str(row['note']).trimLeft();
  return category == '退款' || note.startsWith('退款');
}

/// 汇总某一天（北京时间 [beijingDate]，`YYYY-MM-DD`）的收支：
/// 只统计未删除、非 `pending` 的流水；普通收入、红包收入不计入；
/// 还信用卡/内部划转（`kind == 'transfer'`）单独列出，不进入消费也不扣减。
ConsumptionSummary summarizeDayConsumption(
  Iterable<dynamic> transactions, {
  required String beijingDate,
}) {
  var expense = 0.0;
  var refund = 0.0;
  var transfer = 0.0;
  var expenseCount = 0;
  var refundCount = 0;
  var transferCount = 0;
  for (final raw in transactions) {
    if (raw is! Map) continue;
    final row = _asMap(raw);
    if (row['deleted_at'] != null) continue;
    if (_str(row['confirm_status']).toLowerCase() == 'pending') continue;
    final when = DateTime.tryParse(_str(row['occurred_at']));
    if (when == null) continue;
    if (beijingDayKey(when) != beijingDate) continue;
    final amount = _asAmount(row['amount']) ?? 0;
    if (amount <= 0) continue;
    final type = _str(row['type']).toLowerCase();
    final kind = _str(row['kind']).toLowerCase();
    // 服务端 v17：还信用卡与账户互转都记为 kind=transfer。
    if (kind == 'transfer' || kind == 'repayment') {
      transfer += amount;
      transferCount++;
      continue;
    }
    if (type == 'expense') {
      expense += amount;
      expenseCount++;
    } else if (_isRefundRow(row)) {
      refund += amount;
      refundCount++;
    }
    // 其余（工资等普通收入、红包收入）不影响净消费。
  }
  final e = _round2(expense);
  final r = _round2(refund);
  final t = _round2(transfer);
  return ConsumptionSummary(
    expense: e,
    refund: r,
    creditCardRepayment: t,
    net: netConsumption(
      expense: e,
      refund: r,
      creditCardRepayment: t,
    ),
    expenseCount: expenseCount,
    refundCount: refundCount,
    creditCardRepaymentCount: transferCount,
  );
}
