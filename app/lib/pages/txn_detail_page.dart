import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_state.dart';
import '../services/payment_inbox_service.dart' show categorySourceLabel;
import '../utils/ledger_aa.dart' show decodeAaSplit;
import '../utils/ledger_search_query.dart';
import '../utils/period.dart' show parseLedgerTimestamp;
import '../widgets/duplicate_merge_sheet.dart' show duplicateSourceLabel;
import '../widgets/todo_formatters.dart' show formatMoney;

/// 独立「账目详情页」：承载完整明细、分类规则、同步状态、小票缩略图、原始通知全文、
/// AA 拆分与公私账转换，使主账本列表保持轻量。
class TxnDetailPage extends StatefulWidget {
  const TxnDetailPage({
    super.key,
    required this.transaction,
    this.state,
    this.onEdit,
    this.onDelete,
  });

  final Map<String, dynamic> transaction;
  final AppState? state;
  final Future<void> Function(Map<String, dynamic> tx)? onEdit;
  final Future<void> Function(Map<String, dynamic> tx)? onDelete;

  @override
  State<TxnDetailPage> createState() => _TxnDetailPageState();
}

class _TxnDetailPageState extends State<TxnDetailPage> {
  late Map<String, dynamic> _tx = Map<String, dynamic>.of(widget.transaction);
  String? _rawNotification;
  String? _receiptUrl;
  bool _loadingExtra = false;
  bool _scopeBusy = false;
  List<Map<String, dynamic>> _mergeHistory = const <Map<String, dynamic>>[];
  final Set<String> _restoringIds = <String>{};

  bool get _isPositive => _tx['type'] == 'income' || _tx['type'] == 'refund';

  @override
  void initState() {
    super.initState();
    _receiptUrl = (_tx['receipt_url'] ?? _tx['image_url'] ?? '')
        .toString()
        .trim();
    final inlineRaw = (_tx['raw_text'] ?? '').toString().trim();
    if (inlineRaw.isNotEmpty) _rawNotification = inlineRaw;
    if (widget.state?.isConfigured == true) {
      _loadExtra();
    }
  }

  Future<void> _loadExtra() async {
    final s = widget.state;
    if (s == null) return;
    setState(() => _loadingExtra = true);
    try {
      final res = await s.client.requestJson(
        'GET',
        '/api/payment-events/inbox?status=all&limit=200',
      );
      final items = (res['items'] as List? ?? const [])
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
      final txId = _tx['id']?.toString() ?? '';
      final channelNo = (_tx['channel_txn_no'] ?? '').toString();
      Map<String, dynamic>? matched;
      for (final e in items) {
        if (txId.isNotEmpty && e['linked_txn_id']?.toString() == txId) {
          matched = e;
          break;
        }
        if (channelNo.isNotEmpty &&
            e['transaction_no']?.toString() == channelNo) {
          matched = e;
        }
      }
      if (!mounted) return;
      if (matched != null) {
        final matchedRow = matched;
        setState(() {
          final raw = (matchedRow['raw_text'] ?? '').toString().trim();
          if (raw.isNotEmpty) _rawNotification = raw;
          final evImg =
              (matchedRow['image_url'] ?? matchedRow['receipt_url'] ?? '')
                  .toString()
                  .trim();
          if (evImg.isNotEmpty) _receiptUrl = evImg;
        });
      }
      if (txId.isNotEmpty) {
        try {
          final mRes = await s.client.getLedgerMerges(keptId: txId);
          final mItems = (mRes['items'] as List? ?? const [])
              .whereType<Map>()
              .map((m) => Map<String, dynamic>.from(m))
              .toList(growable: false);
          if (mounted) setState(() => _mergeHistory = mItems);
        } catch (_) {
          // 合并历史拉取失败不阻塞详情展示
        }
      }
    } catch (_) {
      // 网络不可用时保留本地已有字段，不阻塞详情查看
    } finally {
      if (mounted) setState(() => _loadingExtra = false);
    }
  }

  Future<void> _restoreMergedRow(String removedId) async {
    final s = widget.state;
    if (s == null || _restoringIds.contains(removedId)) return;
    setState(() => _restoringIds.add(removedId));
    try {
      await s.client.restoreLedgerRow(removedId);
      await s.syncAll();
      if (!mounted) return;
      setState(() {
        _restoringIds.remove(removedId);
        _mergeHistory = _mergeHistory
            .where((m) => m['removed_id']?.toString() != removedId)
            .toList(growable: false);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已恢复原账单')),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _restoringIds.remove(removedId));
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('恢复失败，请刷新后重试')),
      );
    }
  }

  String _resolveImageUrl(String raw) {
    if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
    final base =
        widget.state?.serverUrl.trim().replaceAll(RegExp(r'/+$'), '') ?? '';
    if (base.isEmpty) return raw;
    return raw.startsWith('/') ? '$base$raw' : '$base/$raw';
  }

  Future<void> _toggleShared() async {
    final s = widget.state;
    if (s == null || _scopeBusy) return;
    final nextShared = !isTxSharedWithFamily(_tx);
    setState(() => _scopeBusy = true);
    try {
      final updated = {..._tx, 'is_shared': nextShared ? 1 : 0};
      await s.saveTransaction(updated);
      if (!mounted) return;
      setState(() => _tx = updated);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(nextShared ? '已转为家庭共享账' : '已转为个人私账')),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('转换失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _scopeBusy = false);
    }
  }

  String _sourceLabel(dynamic src) {
    switch (src?.toString()) {
      case 'manual':
        return '手动记账';
      case 'auto_notification':
        return '支付通知自动记账';
      case 'import':
        return '账单文件导入';
      case 'recurring':
        return '周期自动账';
      default:
        return src?.toString().isNotEmpty == true ? src.toString() : '手动记账';
    }
  }

  Widget _sectionCard(String title, List<Widget> children) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFEBEDF2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: Color(0xFF6B7280),
            ),
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }

  Widget _kvRow(String label, String value) {
    if (value.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 84,
            child: Text(
              label,
              style: const TextStyle(fontSize: 13, color: Color(0xFF6B7280)),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 13.5,
                color: Color(0xFF171A22),
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final txId = _tx['id']?.toString() ?? '';
    final amt = (_tx['amount'] as num?)?.toDouble() ?? 0;
    final isRefund =
        _tx['kind'] == 'refund' || _tx['category']?.toString() == '退款';
    final isShared = isTxSharedWithFamily(_tx);
    final note = (_tx['note'] ?? '').toString().trim();
    final counterparty = (_tx['counterparty'] ?? '').toString().trim();
    final cat = (_tx['category'] ?? '其他').toString();
    final srcLabel = categorySourceLabel(_tx['category_source']).trim();
    final at = parseLedgerTimestamp(_tx['occurred_at'])?.toLocal();
    final atText = at == null
        ? (_tx['occurred_at'] ?? '').toString()
        : '${at.year}-${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')} '
              '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
    final status = _tx['confirm_status'] == 'pending' ? '待确认入账' : '已入账';
    final split = decodeAaSplit(_tx['split_json']);

    // 关联退款 / 原交易：同成员账本中通过 related_txn_no 或同交易单号关联的其它记录
    final related = <Map<String, dynamic>>[];
    final s = widget.state;
    if (s != null) {
      final serial = (_tx['channel_txn_no'] ?? '').toString();
      for (final other in s.transactions) {
        if (other['id']?.toString() == txId) continue;
        final rel = (_tx['related_txn_no'] ?? '').toString();
        final otherRel = (other['related_txn_no'] ?? '').toString();
        if ((rel.isNotEmpty && other['channel_txn_no']?.toString() == rel) ||
            (serial.isNotEmpty && otherRel == serial)) {
          related.add(other);
        }
      }
    }

    return Scaffold(
      backgroundColor: const Color(0xFFF5F6FA),
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF171A22),
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text(
          '账目详情',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
        ),
        actions: [
          IconButton(
            tooltip: '复制金额',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: amt.toStringAsFixed(2)));
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('金额已复制')));
            },
            icon: const Icon(Icons.copy_rounded, size: 19),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
        children: [
          // 金额主卡
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFF1D4ED8),
                  Color(0xFF2563EB),
                  Color(0xFF0EA5E9),
                ],
              ),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: isShared
                            ? const Color(0xFFE0F2FE)
                            : const Color(0xFFF3E8FF),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        isShared ? '家庭公账' : '个人私账',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: isShared
                              ? const Color(0xFF0369A1)
                              : const Color(0xFF6D28D9),
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        status,
                        style: const TextStyle(
                          fontSize: 11,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  '${_isPositive ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
                  maxLines: 1,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  note.isNotEmpty
                      ? note
                      : (counterparty.isNotEmpty ? counterparty : cat),
                  maxLines: 2,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _sectionCard('基础信息', [
            _kvRow('交易时间', atText),
            _kvRow('分类', isRefund ? '退款 · $cat' : cat),
            _kvRow('交易对方', counterparty),
            _kvRow('备注', note),
            _kvRow('来源渠道', _sourceLabel(_tx['source'])),
            _kvRow('收支方向', _tx['type'] == 'income' ? '收入' : '支出'),
            _kvRow('交易单号', (_tx['channel_txn_no'] ?? '').toString()),
            _kvRow('记录编号', txId),
          ]),
          _sectionCard('分类规则与同步', [
            _kvRow('分类来源', srcLabel.isNotEmpty ? srcLabel : '默认分类 / 未命中自动规则'),
            _kvRow('规则标识', (_tx['category_source'] ?? '').toString()),
            _kvRow(
              '同步状态',
              _tx['change_seq'] != null
                  ? '已同步（序号 ${_tx['change_seq']}）'
                  : '本机记录 · 随同步上送',
            ),
          ]),
          if (_receiptUrl != null && _receiptUrl!.isNotEmpty)
            _sectionCard('购物小票 / 凭证', [
              GestureDetector(
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (_) => Dialog(
                    backgroundColor: Colors.black,
                    insetPadding: EdgeInsets.zero,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: InteractiveViewer(
                            child: Image.network(
                              _resolveImageUrl(_receiptUrl!),
                              fit: BoxFit.contain,
                            ),
                          ),
                        ),
                        Positioned(
                          top: 36,
                          right: 16,
                          child: IconButton(
                            color: Colors.white,
                            onPressed: () => Navigator.pop(context),
                            icon: const Icon(Icons.close),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.network(
                        _resolveImageUrl(_receiptUrl!),
                        width: 76,
                        height: 96,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => Container(
                          width: 76,
                          height: 96,
                          color: const Color(0xFFF3F4F6),
                          child: const Icon(Icons.receipt_long_outlined),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Text(
                        '点击放大查看原图',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Color(0xFF6B7280),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ]),
          _sectionCard('原始通知全文', [
            if (_loadingExtra)
              const LinearProgressIndicator(minHeight: 2)
            else if (_rawNotification != null && _rawNotification!.isNotEmpty)
              SelectableText(
                _rawNotification!,
                style: const TextStyle(
                  fontSize: 12.5,
                  height: 1.55,
                  color: Color(0xFF374151),
                ),
              )
            else
              const Text(
                '无关联原始通知文本（手动记账或文件导入流水无通知原文）',
                style: TextStyle(fontSize: 12.5, color: Color(0xFF9CA3AF)),
              ),
          ]),
          if (split != null && split.isNotEmpty)
            _sectionCard('AA 拆分', [
              for (final p in split)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Expanded(child: Text(p['name'].toString())),
                      Text(
                        '¥${(p['amount'] as num).toStringAsFixed(2)}',
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
            ]),
          if (_mergeHistory.isNotEmpty)
            _sectionCard('合并历史与来源追溯', [
              for (final m in _mergeHistory)
                ListTile(
                  key: ValueKey('txn_detail_merge_${m['removed_id']}'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${m['removed_title'] ?? m['removed_id']} · ${duplicateSourceLabel(m['removed_source'])}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '合并时间：${(m['merged_at'] ?? '').toString().replaceFirst('T', ' ').split('.').first}',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  trailing: TextButton(
                    key: ValueKey('txn_detail_merge_restore_${m['removed_id']}'),
                    onPressed:
                        _restoringIds.contains(m['removed_id']?.toString())
                        ? null
                        : () => _restoreMergedRow(
                            m['removed_id']?.toString() ?? '',
                          ),
                    child: const Text('恢复'),
                  ),
                ),
            ]),
          if (related.isNotEmpty)
            _sectionCard('关联退款 / 关联流水', [
              for (final r in related)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text((r['note'] ?? r['category'] ?? '').toString()),
                  subtitle: Text(r['kind'] == 'refund' ? '退款冲抵' : '关联交易'),
                  trailing: Text(
                    '¥${((r['amount'] as num?) ?? 0).toStringAsFixed(2)}',
                  ),
                ),
            ]),
          Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  key: const ValueKey('txn_detail_toggle_scope'),
                  onPressed: widget.state != null && !_scopeBusy
                      ? _toggleShared
                      : null,
                  icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                  label: Text(isShared ? '转为个人账' : '转为家庭账', maxLines: 1),
                ),
              ),
              if (widget.onEdit != null) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('txn_detail_edit'),
                    onPressed: () async {
                      await widget.onEdit!(_tx);
                      if (!mounted) return;
                      final updated = widget.state?.transactions
                          .where((tx) => tx['id'] == txId)
                          .firstOrNull;
                      if (updated != null) {
                        setState(() => _tx = Map.of(updated));
                        await _loadExtra();
                      }
                    },
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    label: const Text('编辑'),
                  ),
                ),
              ],
            ],
          ),
          if (widget.onDelete != null) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const ValueKey('txn_detail_delete'),
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFFE11D48),
              ),
              onPressed: () async {
                final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('删除此笔账单？'),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('删除'),
                      ),
                    ],
                  ),
                );
                if (confirmed != true || !context.mounted) return;
                try {
                  await widget.onDelete!(_tx);
                  if (context.mounted)
                    Navigator.of(context).pop(<String, dynamic>{
                      'deleted': true,
                      'id': txId,
                      'queued': (widget.state?.pendingOutboxCount ?? 0) > 0,
                    });
                } catch (_) {
                  if (context.mounted)
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(const SnackBar(content: Text('删除失败，请重试')));
                }
              },
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              label: const Text('删除此笔账单'),
            ),
          ],
          const SizedBox(height: 6),
          Center(
            child: Text(
              formatMoney(amt),
              style: const TextStyle(fontSize: 10, color: Color(0xFF9CA3AF)),
            ),
          ),
        ],
      ),
    );
  }
}
