import 'package:flutter/material.dart';

import '../services/api_client.dart';
import '../utils/period.dart' show parseLedgerTimestamp;
import '../utils/reconcile_merge.dart' show beijingDayKey;
import '../widgets/todo_formatters.dart' show formatMoney;

/// 合并面板的用户决策结果。
enum DuplicateMergeAction { merged, keepBoth, snoozed }

class DuplicateMergeResult {
  const DuplicateMergeResult._({
    required this.action,
    this.keptId,
    this.keptRow,
    this.removedIds = const <String>[],
  });

  const DuplicateMergeResult.merged({
    required String keptId,
    required Map<String, dynamic> keptRow,
    required List<String> removedIds,
  }) : this._(
         action: DuplicateMergeAction.merged,
         keptId: keptId,
         keptRow: keptRow,
         removedIds: removedIds,
       );

  const DuplicateMergeResult.keepBoth()
    : this._(action: DuplicateMergeAction.keepBoth);

  const DuplicateMergeResult.snoozed()
    : this._(action: DuplicateMergeAction.snoozed);

  final DuplicateMergeAction action;
  final String? keptId;
  final Map<String, dynamic>? keptRow;
  final List<String> removedIds;
}

String duplicateSourceLabel(Object? raw) {
  final s = (raw ?? '').toString().trim().toLowerCase();
  switch (s) {
    case 'manual':
      return '手动记账';
    case 'auto_notification':
    case 'notification':
    case 'payment_event':
      return '支付通知';
    case 'wechat':
    case 'wechat_bill':
      return '微信账单';
    case 'alipay':
    case 'alipay_bill':
      return '支付宝账单';
    case 'import':
    case 'csv':
    case 'bill_import':
      return '账单导入';
    case 'ocr':
    case 'ai_ocr':
      return '拍图识账';
    case 'recurring':
      return '周期记账';
    default:
      return s.isEmpty ? '账本记录' : s;
  }
}

String _candidateTitle(Map<String, dynamic> row) {
  for (final k in const ['counterparty', 'title', 'note', 'category']) {
    final v = (row[k] ?? '').toString().trim();
    if (v.isNotEmpty) return v;
  }
  return '未命名账单';
}

String _candidateTimeHm(Map<String, dynamic> row) {
  final raw = (row['occurred_at'] ?? '').toString().trim();
  final dt = parseLedgerTimestamp(raw)?.toLocal();
  if (dt == null) return raw.length >= 16 ? raw.substring(11, 16) : raw;
  return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
}

String _candidateFullTime(Map<String, dynamic> row) {
  final raw = (row['occurred_at'] ?? '').toString().trim();
  final dt = parseLedgerTimestamp(raw)?.toLocal();
  if (dt == null) return raw;
  return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
}

double _candidateAmount(Map<String, dynamic> row) {
  final v = row['amount'];
  if (v is num) return v.toDouble();
  return double.tryParse((v ?? '').toString()) ?? 0;
}

bool _candidateIsShared(Map<String, dynamic> row) {
  final v = row['is_shared'];
  return v == 1 || v == true || v == '1';
}

String? _localPairBlockedReason(
  Map<String, dynamic> a,
  Map<String, dynamic> b,
) {
  final csA = (a['confirm_status'] ?? 'confirmed').toString();
  final csB = (b['confirm_status'] ?? 'confirmed').toString();
  if (csA != 'confirmed' || csB != 'confirmed') {
    return '包含待确认流水，请先确认入账或关联通知';
  }
  if ((a['type'] ?? 'expense').toString() !=
      (b['type'] ?? 'expense').toString()) {
    return '收支方向相反，禁止直接合并';
  }
  final kindA = (a['kind'] ?? 'payment').toString();
  final kindB = (b['kind'] ?? 'payment').toString();
  if (kindA != kindB || kindA == 'transfer') {
    return '退款或转账与普通消费不能直接合并';
  }
  final ca = (_candidateAmount(a) * 100).round();
  final cb = (_candidateAmount(b) * 100).round();
  if (ca != cb) {
    return '金额不一致，仅建议核实，不支持直接合并';
  }
  if (_candidateIsShared(a) != _candidateIsShared(b)) {
    return '归属不同（家庭账与个人账），禁止直接合并';
  }
  final ta = parseLedgerTimestamp(a['occurred_at']);
  final tb = parseLedgerTimestamp(b['occurred_at']);
  if (ta == null ||
      tb == null ||
      ta.difference(tb).abs() > const Duration(minutes: 10)) {
    return '发生时间间隔超过 10 分钟，仅建议核实，不支持直接合并';
  }
  final splitA = (a['split_json'] ?? '').toString().trim();
  final splitB = (b['split_json'] ?? '').toString().trim();
  if (a['has_split'] == true ||
      b['has_split'] == true ||
      splitA.isNotEmpty ||
      splitB.isNotEmpty) {
    return '包含 AA 分摊记录，暂不支持直接合并';
  }
  return null;
}

/// 账本页与待核对页共用的疑似重复合并确认面板。
///
/// 约束：
/// - 默认不预选保留项；点击整行选择保留项；
/// - 3 笔以上允许勾选参与范围，未勾选的不动；
/// - 候选不足、服务端不支持或规则不允许时展示原因并禁用提交，绝不回退单笔删除。
Future<DuplicateMergeResult?> showDuplicateMergeSheet(
  BuildContext context, {
  required List<Map<String, dynamic>> candidates,
  required LifeOsApiClient client,
  bool? serverCanMerge,
  String? serverBlockedReason,
  bool sameAmountDiffMerchant = false,
  Future<void> Function()? onKeepBoth,
  VoidCallback? onSnooze,
}) {
  return showModalBottomSheet<DuplicateMergeResult>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) => _DuplicateMergeSheetBody(
      candidates: candidates,
      client: client,
      serverCanMerge: serverCanMerge,
      serverBlockedReason: serverBlockedReason,
      sameAmountDiffMerchant: sameAmountDiffMerchant,
      onKeepBoth: onKeepBoth,
      onSnooze: onSnooze,
    ),
  );
}

class _DuplicateMergeSheetBody extends StatefulWidget {
  const _DuplicateMergeSheetBody({
    required this.candidates,
    required this.client,
    this.serverCanMerge,
    this.serverBlockedReason,
    this.sameAmountDiffMerchant = false,
    this.onKeepBoth,
    this.onSnooze,
  });

  final List<Map<String, dynamic>> candidates;
  final LifeOsApiClient client;
  final bool? serverCanMerge;
  final String? serverBlockedReason;
  final bool sameAmountDiffMerchant;
  final Future<void> Function()? onKeepBoth;
  final VoidCallback? onSnooze;

  @override
  State<_DuplicateMergeSheetBody> createState() =>
      _DuplicateMergeSheetBodyState();
}

class _DuplicateMergeSheetBodyState extends State<_DuplicateMergeSheetBody> {
  String? _keepId;
  late final Set<String> _includedIds;
  final Set<String> _expandedIds = <String>{};
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _includedIds = widget.candidates
        .map((c) => (c['id'] ?? '').toString())
        .where((id) => id.isNotEmpty)
        .toSet();
  }

  bool get _isMulti => widget.candidates.length >= 3;

  List<Map<String, dynamic>> get _participating => widget.candidates
      .where((c) => _includedIds.contains((c['id'] ?? '').toString()))
      .toList(growable: false);

  String? get _blockedReason {
    if (widget.candidates.length < 2) {
      return widget.serverBlockedReason ??
          '服务端未提供明确的对照候选账单，无法安全合并（已禁用提交）';
    }
    if (widget.serverCanMerge == false) {
      return widget.serverBlockedReason ?? '当前组合不符合安全合并条件，仅建议核实';
    }
    final part = _participating;
    if (part.length < 2) {
      return '请至少勾选 2 笔参与合并的账单';
    }
    final anchor = _keepId != null
        ? part.firstWhere(
            (c) => c['id']?.toString() == _keepId,
            orElse: () => part.first,
          )
        : part.first;
    for (final other in part) {
      if (other['id']?.toString() == anchor['id']?.toString()) continue;
      if (other['can_merge'] == false) {
        final r = (other['merge_blocked_reason'] ?? '').toString().trim();
        return r.isNotEmpty ? r : '所选账单不符合安全合并条件';
      }
      final reason = _localPairBlockedReason(anchor, other);
      if (reason != null) return reason;
    }
    return null;
  }

  bool get _sameAmountDiffMerchant {
    if (widget.sameAmountDiffMerchant) return true;
    final cps = _participating
        .map((c) => (c['counterparty'] ?? '').toString().trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toSet();
    return cps.length >= 2;
  }

  bool get _canSubmit =>
      !_busy &&
      _blockedReason == null &&
      _keepId != null &&
      _includedIds.contains(_keepId) &&
      _participating.length >= 2;

  Future<void> _submitMerge() async {
    if (!_canSubmit) return;
    final keepId = _keepId!;
    final part = _participating;
    final keptRow = part.firstWhere((c) => c['id']?.toString() == keepId);
    final removeIds = part
        .map((c) => c['id'].toString())
        .where((id) => id != keepId)
        .toList(growable: false);
    final expectedVersions = <String, String>{};
    for (final row in part) {
      final id = (row['id'] ?? '').toString();
      final upd = (row['updated_at'] ?? '').toString().trim();
      if (id.isNotEmpty && upd.isNotEmpty) expectedVersions[id] = upd;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.client.mergeLedgerRows(
        keepId,
        removeIds,
        expectedVersions: expectedVersions.isEmpty ? null : expectedVersions,
      );
      if (!mounted) return;
      Navigator.of(context).pop(
        DuplicateMergeResult.merged(
          keptId: keepId,
          keptRow: keptRow,
          removedIds: removeIds,
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      String msg;
      if (e.statusCode == 404 || e.statusCode == 501) {
        msg = '当前服务端未升级合并接口，已禁止提交（不会误删账单）';
      } else if (e.code == 'merge_has_split' ||
          e.code == 'merge_has_relations' ||
          e.code == 'merge_conflict') {
        msg = e.message.trim().isNotEmpty ? e.message.trim() : '账单已变化，请刷新后重新核对';
      } else {
        msg = e.message.trim().isNotEmpty
            ? e.message.trim()
            : '合并失败（${e.statusCode}），请刷新核对';
      }
      setState(() {
        _busy = false;
        _error = msg;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '网络异常，合并结果未确认，请刷新账本核对后再试';
      });
    }
  }

  Future<void> _handleKeepBoth() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (widget.onKeepBoth != null) await widget.onKeepBoth!();
      if (!mounted) return;
      Navigator.of(context).pop(const DuplicateMergeResult.keepBoth());
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '保存「分别保留」失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final blocked = _blockedReason;
    final part = _participating;
    final keptRow = _keepId == null
        ? null
        : widget.candidates.cast<Map<String, dynamic>?>().firstWhere(
            (c) => c?['id']?.toString() == _keepId,
            orElse: () => null,
          );
    final isIncome = (keptRow?['type'] ?? 'expense').toString() == 'income';
    final keptAmt = keptRow != null ? _candidateAmount(keptRow) : 0.0;

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.86,
        ),
        child: SingleChildScrollView(
          key: const Key('duplicate_merge_sheet'),
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.candidates.length <= 2
                    ? '这两笔是同一次消费吗？'
                    : '这 ${widget.candidates.length} 笔是同一次消费吗？',
                style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              Text(
                _isMulti
                    ? '勾选参与合并的账单，并点击要保留的那一笔；未勾选的账单保持不动。'
                    : '点击整行选择要保留的一笔，另一笔会可恢复地归档。',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              if (_sameAmountDiffMerchant) ...[
                const SizedBox(height: 10),
                Container(
                  key: const Key('duplicate_diff_merchant_notice'),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: Colors.amber.shade700.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 18,
                        color: Colors.amber.shade900,
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          '同额不同商户，请仔细核实是否为同一次消费后再合并',
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (blocked != null) ...[
                const SizedBox(height: 10),
                Container(
                  key: const Key('duplicate_merge_blocked_banner'),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: cs.errorContainer.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.block_rounded, size: 18, color: cs.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          blocked,
                          style: tt.bodySmall?.copyWith(
                            color: cs.onErrorContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              for (final row in widget.candidates) _buildCandidateRow(context, row),
              const SizedBox(height: 10),
              Container(
                key: const Key('duplicate_merge_summary'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  keptRow != null && blocked == null
                      ? '合并后保留 1 笔，计入${isIncome ? '收入' : '支出'} ¥${formatMoney(keptAmt)}。${part.length} 条来源都能查到。'
                      : '请先选择要保留的那一笔，合并后原来源与凭证均可在详情中追溯或恢复。',
                  style: tt.bodySmall?.copyWith(
                    color: cs.onSurface,
                    fontWeight: keptRow != null ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  key: const Key('duplicate_merge_error'),
                  style: tt.bodySmall?.copyWith(
                    color: cs.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: FilledButton(
                      key: const Key('duplicate_merge_confirm_btn'),
                      onPressed: _canSubmit ? _submitMerge : null,
                      child: _busy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('合并为 1 笔'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('duplicate_merge_keep_both_btn'),
                      onPressed: _busy ? null : _handleKeepBoth,
                      child: const Text('分别保留'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Center(
                child: TextButton(
                  key: const Key('duplicate_merge_snooze_btn'),
                  onPressed: _busy
                      ? null
                      : () {
                          widget.onSnooze?.call();
                          Navigator.of(
                            context,
                          ).pop(const DuplicateMergeResult.snoozed());
                        },
                  child: const Text('稍后再看'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCandidateRow(BuildContext context, Map<String, dynamic> row) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final id = (row['id'] ?? '').toString();
    final included = _includedIds.contains(id);
    final selected = _keepId == id && included;
    final expanded = _expandedIds.contains(id);
    final title = _candidateTitle(row);
    final hm = _candidateTimeHm(row);
    final amt = _candidateAmount(row);
    final src = duplicateSourceLabel(row['source']);
    final isShared = _candidateIsShared(row);
    final cat = (row['category'] ?? '').toString().trim();
    final note = (row['note'] ?? '').toString().trim();
    final cp = (row['counterparty'] ?? '').toString().trim();

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected
            ? cs.primaryContainer.withValues(alpha: 0.45)
            : cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: Key('duplicate_candidate_row_$id'),
          onTap: _busy || !included
              ? null
              : () => setState(() {
                  _keepId = id;
                  _error = null;
                }),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: selected
                    ? cs.primary
                    : cs.outlineVariant.withValues(alpha: 0.55),
                width: selected ? 1.5 : 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (_isMulti)
                      SizedBox(
                        width: 32,
                        height: 32,
                        child: Checkbox(
                          key: Key('duplicate_candidate_check_$id'),
                          value: included,
                          onChanged: _busy
                              ? null
                              : (v) => setState(() {
                                  if (v == true) {
                                    _includedIds.add(id);
                                  } else {
                                    _includedIds.remove(id);
                                    if (_keepId == id) _keepId = null;
                                  }
                                }),
                        ),
                      ),
                    Icon(
                      selected
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_off_rounded,
                      size: 20,
                      color: !included
                          ? cs.outlineVariant
                          : (selected ? cs.primary : cs.onSurfaceVariant),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      hm,
                      style: tt.labelMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tt.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: included
                              ? cs.onSurface
                              : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '¥${formatMoney(amt)}',
                      style: tt.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    SizedBox(width: _isMulti ? 60 : 28),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        src,
                        style: tt.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      isShared ? '家庭' : '个人',
                      style: tt.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    if (selected) ...[
                      const SizedBox(width: 8),
                      Container(
                        key: Key('duplicate_candidate_kept_badge_$id'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: cs.primary,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '保留此笔',
                          style: tt.labelSmall?.copyWith(
                            color: cs.onPrimary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                    const Spacer(),
                    InkWell(
                      key: Key('duplicate_candidate_expand_$id'),
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => setState(() {
                        if (expanded) {
                          _expandedIds.remove(id);
                        } else {
                          _expandedIds.add(id);
                        }
                      }),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          expanded ? '收起' : '详情',
                          style: tt.labelSmall?.copyWith(color: cs.primary),
                        ),
                      ),
                    ),
                  ],
                ),
                if (expanded) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '时间：${_candidateFullTime(row)}',
                          style: tt.labelSmall,
                        ),
                        Text(
                          '分类：${cat.isEmpty ? '未分类' : cat} · 归属：${isShared ? '家庭共享' : '个人私账'}',
                          style: tt.labelSmall,
                        ),
                        if (cp.isNotEmpty)
                          Text('商户：$cp', style: tt.labelSmall),
                        if (note.isNotEmpty)
                          Text('备注：$note', style: tt.labelSmall),
                        if (row['has_split'] == true ||
                            (row['split_json'] ?? '').toString().isNotEmpty)
                          Text(
                            '分摊：包含 AA 分摊',
                            style: tt.labelSmall?.copyWith(color: cs.error),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 合并成功后的结果卡（避免最后一组处理完出现空白页让人以为全删了）。
class DuplicateMergeOutcomeCard extends StatelessWidget {
  const DuplicateMergeOutcomeCard({
    super.key,
    required this.title,
    required this.amount,
    required this.keptRow,
    required this.onViewBill,
    required this.onUndo,
    this.outsideFilterHint,
    this.undoBusy = false,
  });

  final String title;
  final double amount;
  final Map<String, dynamic> keptRow;
  final VoidCallback onViewBill;
  final VoidCallback onUndo;
  final String? outsideFilterHint;
  final bool undoBusy;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final occurred = (keptRow['occurred_at'] ?? '').toString();
    final dt = parseLedgerTimestamp(occurred);
    final dateText = dt != null ? beijingDayKey(dt.toUtc()) : occurred;
    final scopeText = _candidateIsShared(keptRow) ? '家庭' : '个人';
    return Card(
      key: const Key('duplicate_merge_outcome_card'),
      color: cs.secondaryContainer.withValues(alpha: 0.55),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.check_circle_rounded,
                  size: 18,
                  color: cs.primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '已合并，保留 $title ¥${formatMoney(amount)}',
                    style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              outsideFilterHint ??
                  '归属：$scopeText · 日期：$dateText · 原来源与凭证均保留可查',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  key: const Key('duplicate_merge_outcome_view_btn'),
                  onPressed: onViewBill,
                  child: const Text('查看账单'),
                ),
                const SizedBox(width: 6),
                FilledButton.tonal(
                  key: const Key('duplicate_merge_outcome_undo_btn'),
                  onPressed: undoBusy ? null : onUndo,
                  child: Text(undoBusy ? '撤销中…' : '撤销'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
