// LifeOS 2.7.x · D 财务日历（「未来 30 天」）。
//
// 只读 `/api/finance-calendar`：把订阅、固定费用、信用卡/贷款到期、预计收入与
// 待收报销按具体日期列成日历，并给出「已确认流水」口径的区间净支出
// （已确认支出 − 已确认退款；转账/信用卡还款与待核对流水不计入）。
//
// 本页只建立/解除「发生项 ↔ 已有流水」的关联，不新建、不修改任何流水。
// 需要挂载到导航时由外层把 FinanceCalendarPage 作为目标页：
// `FinanceCalendarPage(state: state)`（本文件不修改任何既有文件）。
import 'dart:math';

// 与全站页面一致使用 flutter/material：material_ui 的 AppBar 需要其自有的
// MaterialLocalizations，在宿主 MaterialApp 下无法解析，故此处沿用旧包并忽略
// 弃用提示。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import 'finance_calendar_api.dart';

/* -------------------------------------------------------------------------- */
/* 展示辅助                                                                      */
/* -------------------------------------------------------------------------- */

/// 整数分 → `¥1,234.50`（负数带 `-` 前缀）。
String _money(int cents) {
  final negative = cents < 0;
  final abs = cents.abs();
  final whole = (abs ~/ 100).toString();
  final grouped = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) grouped.write(',');
    grouped.write(whole[i]);
  }
  final frac = (abs % 100).toString().padLeft(2, '0');
  return '${negative ? '-' : ''}¥$grouped.$frac';
}

DateTime? _parseDay(String iso) {
  if (iso.length < 10) return null;
  return DateTime.tryParse(iso.substring(0, 10));
}

/// `M月D日`；与今天不在同一年时带年份。
String _cnDate(String iso, {String? todayIso}) {
  final day = _parseDay(iso);
  if (day == null) return iso;
  final today = _parseDay(todayIso ?? '');
  if (today != null && day.year != today.year) {
    return '${day.year}年${day.month}月${day.day}日';
  }
  return '${day.month}月${day.day}日';
}

String _weekday(String iso) {
  final day = _parseDay(iso);
  if (day == null) return '';
  const names = <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  return names[day.weekday - 1];
}

/// 相对今天的标签：今天 / 明天 / 已逾期；其余返回 null。
String? _relativeTag(String iso, String todayIso) {
  final day = _parseDay(iso);
  final today = _parseDay(todayIso);
  if (day == null || today == null) return null;
  final diff = day.difference(today).inDays;
  if (diff == 0) return '今天';
  if (diff == 1) return '明天';
  if (diff < 0) return '已逾期';
  return null;
}

String _kindLabel(String kind) {
  switch (kind) {
    case 'subscription':
      return '订阅';
    case 'recurring':
      return '固定费用';
    case 'credit_card':
      return '信用卡';
    case 'loan':
      return '贷款';
    case 'income':
      return '收入';
    case 'reimbursement':
      return '报销';
    default:
      return '其他';
  }
}

String _cycleLabel(String raw) {
  switch (raw.toLowerCase()) {
    case 'monthly':
      return '每月';
    case 'quarterly':
      return '每季';
    case 'yearly':
    case 'annual':
      return '每年';
    case 'weekly':
      return '每周';
    case 'daily':
      return '每天';
    default:
      return raw;
  }
}

String _statusLabel(String status) {
  switch (status) {
    case 'pending':
      return '待处理';
    case 'confirmed':
      return '已确认';
    case 'skipped':
      return '已跳过';
    default:
      return status;
  }
}

class _KindStyle {
  const _KindStyle(this.icon, this.bg, this.fg);

  final IconData icon;
  final Color bg;
  final Color fg;
}

_KindStyle _kindStyle(String kind, ColorScheme cs) {
  switch (kind) {
    case 'subscription':
      return _KindStyle(
        Icons.autorenew_rounded,
        cs.primaryContainer,
        cs.onPrimaryContainer,
      );
    case 'recurring':
      return _KindStyle(
        Icons.receipt_long_outlined,
        cs.secondaryContainer,
        cs.onSecondaryContainer,
      );
    case 'credit_card':
      return _KindStyle(
        Icons.credit_card_outlined,
        cs.tertiaryContainer,
        cs.onTertiaryContainer,
      );
    case 'loan':
      return _KindStyle(
        Icons.account_balance_outlined,
        cs.surfaceContainerHighest,
        cs.onSurfaceVariant,
      );
    case 'income':
      return _KindStyle(
        Icons.payments_outlined,
        cs.tertiaryContainer,
        cs.onTertiaryContainer,
      );
    case 'reimbursement':
      return _KindStyle(
        Icons.request_quote_outlined,
        cs.secondaryContainer,
        cs.onSecondaryContainer,
      );
    default:
      return _KindStyle(
        Icons.event_outlined,
        cs.surfaceContainerHighest,
        cs.onSurfaceVariant,
      );
  }
}

String _itemMeta(FinanceCalendarItem item) {
  final parts = <String>[];
  final kindLabel = _kindLabel(item.kind);
  parts.add(kindLabel);
  final category = item.category?.trim() ?? '';
  if (category.isNotEmpty && category != kindLabel) parts.add(category);
  final counterparty = item.counterparty?.trim() ?? '';
  if (counterparty.isNotEmpty) parts.add(counterparty);
  final note = item.note?.trim() ?? '';
  if (note.isNotEmpty) parts.add(note);
  final cycle = item.billingCycle?.trim() ?? '';
  if (cycle.isNotEmpty) parts.add(_cycleLabel(cycle));
  return parts.join(' · ');
}

/// 金额展示：CNY → `±¥36.00`；其他币种 → `±USD 36.00`（保留原币）；未知 → 金额待定。
String _amountLabel(FinanceCalendarItem item) {
  if (!item.amountKnown) return '金额待定';
  final cents = item.amountCents!;
  final sign = item.incoming ? '+' : '-';
  if (item.currency == 'CNY' || item.currency.isEmpty) {
    return '$sign${_money(cents)}';
  }
  final major = cents ~/ 100;
  final minor = (cents % 100).toString().padLeft(2, '0');
  return '$sign${item.currency} $major.$minor';
}

String _errorText(Object error) {
  if (error is ApiException) {
    if (error.statusCode == 401) return '登录已失效，请重新登录后再试';
    if (error.statusCode == 403) return '无权操作：${error.message}';
    final message = error.message.trim();
    if (message.isNotEmpty) return message;
    return '请求失败（HTTP ${error.statusCode}）';
  }
  return '网络异常：$error';
}

String _txnTypeLabel(String type) {
  switch (type) {
    case 'income':
      return '收入';
    case 'expense':
      return '支出';
    case 'transfer':
      return '转账';
    default:
      return type.isEmpty ? '流水' : type;
  }
}

/* -------------------------------------------------------------------------- */
/* 页面                                                                         */
/* -------------------------------------------------------------------------- */

enum _ItemAction { confirmHandled, confirmLink, skip, unskip, unmatch }

class _LinkChoice {
  const _LinkChoice.auto() : txnId = null;
  const _LinkChoice.txn(this.txnId);

  final String? txnId;
  bool get isAuto => txnId == null;
}

/// 财务日历页（未来 30 天）。
///
/// 用法：`FinanceCalendarPage(state: appState)`；金额全部来自服务端整数分。
class FinanceCalendarPage extends StatefulWidget {
  const FinanceCalendarPage({
    super.key,
    required this.state,
    this.embedded = false,
  });

  final AppState state;

  /// 嵌入宿主页面（如「资金日历」的「未来 30 天」页签）时去掉自身的
  /// Scaffold/AppBar，由宿主提供页面骨架与返回按钮。
  final bool embedded;

  @override
  State<FinanceCalendarPage> createState() => _FinanceCalendarPageState();
}

class _FinanceCalendarPageState extends State<FinanceCalendarPage> {
  late final FinanceCalendarApi _api;
  final Random _random = Random();
  int _seq = 0;

  String _filter = 'pending';
  bool _loading = true;
  bool _busy = false;
  String? _error;
  FinanceCalendarView? _view;
  FinanceSummary? _summary;

  /// 同一次操作重试时复用同一个幂等键：'操作|发生项 key|版本' → key。
  final Map<String, String> _idemKeys = <String, String>{};

  @override
  void initState() {
    super.initState();
    _api = FinanceCalendarApi(widget.state);
    _reload(quiet: true);
  }

  // ------------------------------ 数据加载 ------------------------------

  Future<bool> _reload({bool quiet = false}) async {
    if (!quiet && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final view = await _api.fetchCalendar(filter: _filter);
      FinanceSummary? summary;
      String? summaryWarning;
      try {
        summary = await _api.fetchSummary(from: view.from, days: view.days);
      } catch (error) {
        summaryWarning = _errorText(error);
      }
      if (!mounted) return false;
      setState(() {
        _view = view;
        _summary = summary;
        _loading = false;
        _error = null;
      });
      if (summaryWarning != null) {
        _showSnack('收支汇总加载失败：$summaryWarning');
      }
      return true;
    } catch (error) {
      if (!mounted) return false;
      final message = _errorText(error);
      if (_view == null) {
        setState(() {
          _loading = false;
          _error = message;
        });
      } else {
        setState(() => _loading = false);
        _showSnack('刷新失败：$message', error: true);
      }
      return false;
    }
  }

  Future<void> _changeFilter(String value) async {
    if (value == _filter || _loading || _busy) return;
    final previous = _filter;
    setState(() {
      _filter = value;
      _loading = true;
    });
    final ok = await _reload(quiet: true);
    if (!ok && mounted) {
      // 新筛选没取到数据：保持旧筛选，旧列表仍然对得上。
      setState(() => _filter = previous);
      if (_view == null) {
        await _reload(quiet: true);
      }
    }
  }

  // ------------------------------ 动作 ------------------------------

  String _idemKey(String bucket, String key, int version) {
    final id = '$bucket|$key|$version';
    return _idemKeys.putIfAbsent(id, () {
      final micros = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      final rnd = _random.nextInt(0x7fffffff).toRadixString(36);
      return 'fc-$micros-${_seq++}-$rnd';
    });
  }

  Future<OccurrenceActionResult> _dispatch(
    String op,
    String key,
    Map<String, dynamic> body,
  ) {
    final version = body['expected_version'] as int;
    final idem = body['idempotency_key'] as String;
    switch (op) {
      case 'confirm-handled':
        return _api.confirmHandled(
          key,
          expectedVersion: version,
          idempotencyKey: idem,
        );
      case 'confirm-auto':
        return _api.confirmAutoLink(
          key,
          expectedVersion: version,
          idempotencyKey: idem,
        );
      case 'confirm-txn':
        return _api.confirmLinkTxn(
          key,
          body['txn_id'] as String,
          expectedVersion: version,
          idempotencyKey: idem,
        );
      case 'skip':
        return _api.skip(key, expectedVersion: version, idempotencyKey: idem);
      case 'unskip':
        return _api.unskip(key, expectedVersion: version, idempotencyKey: idem);
      case 'unmatch':
        return _api.unmatch(
          key,
          expectedVersion: version,
          idempotencyKey: idem,
        );
    }
    throw ArgumentError.value(op, 'op');
  }

  Future<void> _runAction({
    required FinanceCalendarItem item,
    required String bucket,
    required String op,
    required Map<String, dynamic> extra,
    required String successText,
  }) async {
    if (_busy) return;
    setState(() => _busy = true);
    final versionAtStart = item.version;
    final idem = _idemKey(bucket, item.key, versionAtStart);
    final body = <String, dynamic>{
      ...extra,
      'expected_version': versionAtStart,
      'idempotency_key': idem,
    };
    try {
      final result = await _dispatch(op, item.key, body);
      _idemKeys.remove('$bucket|${item.key}|$versionAtStart');
      if (!mounted) return;
      final suffix = result.replayed ? '（重复操作，结果一致）' : '';
      _showSnack('$successText$suffix');
      await _reload(quiet: true);
    } on ApiException catch (error) {
      if (!mounted) return;
      await _onActionError(error, item);
    } catch (error) {
      if (!mounted) return;
      _showSnack('操作失败：${_errorText(error)}', error: true);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _onActionError(
    ApiException error,
    FinanceCalendarItem item,
  ) async {
    final code = error.code ?? '';
    final message = error.message.trim();
    final text = message.isEmpty ? '操作失败（HTTP ${error.statusCode}）' : message;
    if (error.statusCode < 500) {
      // 服务端明确拒绝了这次请求：下次点击用新的幂等键，避免重放旧错误。
      final suffix = '|${item.key}|${item.version}';
      _idemKeys.removeWhere((key, _) => key.endsWith(suffix));
    }
    if (code == 'ambiguous_match') {
      final candidates = _candidatesFrom(error.body?['candidates']);
      if (!mounted) return;
      await _showAmbiguousDialog(item, candidates, text);
      if (mounted) await _reload(quiet: true);
      return;
    }
    if (code == 'version_conflict') {
      _showSnack('$text，已刷新到最新状态，请重试', error: true);
      await _reload(quiet: true);
      return;
    }
    const reloadCodes = <String>{
      'already_confirmed',
      'occurrence_skipped',
      'txn_already_linked',
      'no_matching_transaction',
      'source_unavailable',
      'occurrence_not_found',
      'txn_not_found',
    };
    if (reloadCodes.contains(code)) {
      _showSnack(text, error: true);
      await _reload(quiet: true);
      return;
    }
    _showSnack(text, error: true);
    if (error.statusCode == 409) {
      await _reload(quiet: true);
    }
  }

  List<MatchCandidate> _candidatesFrom(Object? raw) {
    if (raw is! List) return const <MatchCandidate>[];
    final out = <MatchCandidate>[];
    for (final element in raw) {
      if (element is Map) {
        out.add(MatchCandidate.fromJson(Map<String, dynamic>.from(element)));
      }
    }
    return out;
  }

  String _candidateLine(MatchCandidate c) {
    final name = c.merchant.isNotEmpty
        ? c.merchant
        : (c.note.isNotEmpty
              ? c.note
              : (c.category.isNotEmpty ? c.category : '未命名流水'));
    return <String>[
      if (c.date.isNotEmpty) c.date,
      _money(c.amountCents),
      if (c.currency.isNotEmpty && c.currency != 'CNY') c.currency,
      name,
    ].join(' · ');
  }

  Future<void> _showAmbiguousDialog(
    FinanceCalendarItem item,
    List<MatchCandidate> candidates,
    String message,
  ) {
    return showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        final theme = Theme.of(dialogCtx);
        final cs = theme.colorScheme;
        return AlertDialog(
          title: const Text('找到多笔可能的流水'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '「${item.title}」· ${_cnDate(item.occurrenceDate)} · ${_amountLabel(item)}',
                  ),
                  const SizedBox(height: 6),
                  Text(
                    message.isEmpty ? '无法自动判断该关联哪一笔，未做任何关联。' : message,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (candidates.isEmpty)
                    Text(
                      '服务端没有返回候选明细，请稍后重试，或重新点开这笔手动选择。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.35,
                      ),
                    )
                  else
                    for (final c in candidates)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              Icons.receipt_long_outlined,
                              size: 16,
                              color: cs.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                _candidateLine(c),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  const SizedBox(height: 8),
                  Text(
                    '请回到列表重新点开这笔，在「确认并关联流水」里手动选择其中一笔；也可以先「确认已处理」，之后再解除关联补关联。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: const Text('知道了'),
            ),
          ],
        );
      },
    );
  }

  void _showSnack(String text, {bool error = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final cs = Theme.of(context).colorScheme;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: error ? cs.error : null,
        content: Text(text, style: error ? TextStyle(color: cs.onError) : null),
        duration: Duration(seconds: error ? 5 : 3),
      ),
    );
  }

  // ------------------------------ 弹层 ------------------------------

  Future<void> _onItemTap(FinanceCalendarItem item) async {
    if (_busy || _loading) return;
    final action = await _actionSheet(item);
    if (!mounted || action == null) return;
    switch (action) {
      case _ItemAction.confirmHandled:
        await _runAction(
          item: item,
          bucket: 'confirm-handled',
          op: 'confirm-handled',
          extra: const <String, dynamic>{'mode': 'handled'},
          successText: '已标记为本期已处理',
        );
        break;
      case _ItemAction.confirmLink:
        final choice = await _pickLink(item);
        if (!mounted || choice == null) return;
        if (choice.isAuto) {
          await _runAction(
            item: item,
            bucket: 'confirm-auto',
            op: 'confirm-auto',
            extra: const <String, dynamic>{},
            successText: '已确认并关联流水',
          );
        } else {
          await _runAction(
            item: item,
            bucket: 'confirm-txn:${choice.txnId}',
            op: 'confirm-txn',
            extra: <String, dynamic>{'txn_id': choice.txnId},
            successText: '已确认并关联流水',
          );
        }
        break;
      case _ItemAction.skip:
        await _runAction(
          item: item,
          bucket: 'skip',
          op: 'skip',
          extra: const <String, dynamic>{},
          successText: '已跳过本期',
        );
        break;
      case _ItemAction.unskip:
        await _runAction(
          item: item,
          bucket: 'unskip',
          op: 'unskip',
          extra: const <String, dynamic>{},
          successText: '已恢复为待处理',
        );
        break;
      case _ItemAction.unmatch:
        await _runAction(
          item: item,
          bucket: 'unmatch',
          op: 'unmatch',
          extra: const <String, dynamic>{},
          successText: '已解除关联，原流水保持不变',
        );
        break;
    }
  }

  Future<_ItemAction?> _actionSheet(FinanceCalendarItem item) {
    return showModalBottomSheet<_ItemAction>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetCtx) {
        final theme = Theme.of(sheetCtx);
        final cs = theme.colorScheme;
        final style = _kindStyle(item.kind, cs);
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: style.bg,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(style.icon, size: 20, color: style.fg),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.title,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_kindLabel(item.kind)} · ${_cnDate(item.occurrenceDate, todayIso: _view?.today)} · ${_amountLabel(item)} · ${_statusLabel(item.status)}${item.overdue ? '（已逾期）' : ''}',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                              height: 1.3,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                if (item.pending) ...[
                  FilledButton.icon(
                    onPressed: () =>
                        Navigator.pop(sheetCtx, _ItemAction.confirmHandled),
                    icon: const Icon(Icons.check_circle_outline),
                    label: const Text('确认已处理'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () =>
                        Navigator.pop(sheetCtx, _ItemAction.confirmLink),
                    icon: const Icon(Icons.link),
                    label: const Text('确认并关联流水'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () => Navigator.pop(sheetCtx, _ItemAction.skip),
                    icon: const Icon(Icons.skip_next_outlined),
                    label: const Text('跳过本期'),
                  ),
                ] else if (item.skipped) ...[
                  FilledButton.icon(
                    onPressed: () =>
                        Navigator.pop(sheetCtx, _ItemAction.unskip),
                    icon: const Icon(Icons.undo),
                    label: const Text('恢复待处理'),
                  ),
                ] else if (item.confirmed) ...[
                  if (item.hasLink && item.linksVisible) ...[
                    OutlinedButton.icon(
                      onPressed: () =>
                          Navigator.pop(sheetCtx, _ItemAction.unmatch),
                      icon: const Icon(Icons.link_off),
                      label: const Text('解除关联'),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '解除关联只移除本期与流水的关联并恢复为待处理，原流水不做任何修改。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ] else if (item.hasLink && item.shared)
                    Text(
                      '本期已由其他成员确认并关联，关联明细仅本人可见。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.35,
                      ),
                    )
                  else
                    Text(
                      '本期已标记为已处理，没有关联流水。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                ],
                const SizedBox(height: 12),
                Text(
                  '以上操作只记录本期的处理状态，不会新建、修改或删除任何流水。',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  String _txnTitle(Map<String, dynamic> txn) {
    for (final key in const <String>[
      'merchant',
      'counterparty',
      'note',
      'category',
    ]) {
      final value = (txn[key] ?? '').toString().trim();
      if (value.isNotEmpty) return value;
    }
    return '未命名流水';
  }

  int _txnCents(Map<String, dynamic> txn) {
    final amount = num.tryParse((txn['amount'] ?? '').toString()) ?? 0;
    return (amount * 100).round();
  }

  String _txnCurrency(Map<String, dynamic> txn) {
    final currency = (txn['currency'] ?? '').toString().trim().toUpperCase();
    return currency.isEmpty ? 'CNY' : currency;
  }

  /// 与发生项同类型的真实流水：退款永不可关联；转账只能用于还款类到期。
  bool _txnCompatible(String kind, Map<String, dynamic> txn) {
    final txnKind = (txn['kind'] ?? 'payment').toString().toLowerCase();
    final type = (txn['type'] ?? '').toString().toLowerCase();
    final category = (txn['category'] ?? '').toString();
    final isRefund =
        txnKind == 'refund' || type == 'refund' || category.contains('退款');
    if (isRefund) return false;
    final isTransfer =
        txnKind == 'transfer' ||
        txnKind == 'internal_move' ||
        type == 'transfer';
    switch (kind) {
      case 'subscription':
      case 'recurring':
        return type == 'expense' && !isTransfer;
      case 'income':
      case 'reimbursement':
        return type == 'income' && !isTransfer;
      case 'loan':
      case 'credit_card':
        return type == 'expense' || isTransfer;
      default:
        return false;
    }
  }

  /// 本机已确认、同周期（前后 10 天内）且类型兼容的流水，优先同金额。
  List<Map<String, dynamic>> _compatibleTransactions(FinanceCalendarItem item) {
    final day = _parseDay(item.occurrenceDate);
    if (day == null) return const <Map<String, dynamic>>[];
    final scored =
        <
          ({
            Map<String, dynamic> txn,
            int diff,
            bool sameAmount,
            int amountDelta,
          })
        >[];
    for (final txn in widget.state.transactions) {
      final id = (txn['id'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      final confirmStatus = (txn['confirm_status'] ?? 'confirmed').toString();
      if (confirmStatus == 'pending') continue;
      if ((txn['deleted_at'] ?? '').toString().trim().isNotEmpty) continue;
      if (!_txnCompatible(item.kind, txn)) continue;
      final occurred = DateTime.tryParse((txn['occurred_at'] ?? '').toString())
          ?.toLocal();
      if (occurred == null) continue;
      final txnDay = DateTime(occurred.year, occurred.month, occurred.day);
      final diff = txnDay.difference(day).inDays.abs();
      if (diff > 10) continue;
      final cents = _txnCents(txn);
      final sameAmount =
          item.amountCents != null &&
          item.amountCents! > 0 &&
          cents == item.amountCents &&
          _txnCurrency(txn) == item.currency;
      final amountDelta = item.amountCents == null
          ? 0
          : (cents - item.amountCents!).abs();
      scored.add((
        txn: txn,
        diff: diff,
        sameAmount: sameAmount,
        amountDelta: amountDelta,
      ));
    }
    scored.sort((a, b) {
      if (a.sameAmount != b.sameAmount) return a.sameAmount ? -1 : 1;
      if (a.diff != b.diff) return a.diff.compareTo(b.diff);
      return a.amountDelta.compareTo(b.amountDelta);
    });
    return <Map<String, dynamic>>[for (final s in scored.take(12)) s.txn];
  }

  Future<_LinkChoice?> _pickLink(FinanceCalendarItem item) {
    final txns = _compatibleTransactions(item);
    return showModalBottomSheet<_LinkChoice>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetCtx) {
        final theme = Theme.of(sheetCtx);
        final cs = theme.colorScheme;
        final maxHeight = MediaQuery.of(sheetCtx).size.height * 0.72;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '确认并关联流水',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '「${item.title}」· ${_amountLabel(item)} · ${_cnDate(item.occurrenceDate, todayIso: _view?.today)}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '只关联本机已确认的真实流水，不会新建或修改交易。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                    children: [
                      ListTile(
                        leading: CircleAvatar(
                          backgroundColor: cs.primaryContainer,
                          foregroundColor: cs.onPrimaryContainer,
                          child: const Icon(
                            Icons.auto_awesome_outlined,
                            size: 18,
                          ),
                        ),
                        title: const Text('自动匹配'),
                        subtitle: const Text(
                          '由服务端按同周期、同金额寻找唯一匹配；找不到或有多笔时不会自动确认',
                        ),
                        onTap: () =>
                            Navigator.pop(sheetCtx, const _LinkChoice.auto()),
                      ),
                      const Divider(height: 12),
                      if (txns.isEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                          child: Text(
                            '本机账单里没有找到到期日前后 10 天内可关联的已确认流水。可试试「自动匹配」，或返回选择「确认已处理」。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                              height: 1.4,
                            ),
                          ),
                        )
                      else ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                          child: Text(
                            '本机可选流水（${txns.length} 笔）',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: cs.onSurfaceVariant,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        for (final txn in txns)
                          _txnTile(sheetCtx, theme, item, txn),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _txnTile(
    BuildContext sheetCtx,
    ThemeData theme,
    FinanceCalendarItem item,
    Map<String, dynamic> txn,
  ) {
    final cs = theme.colorScheme;
    final id = (txn['id'] ?? '').toString();
    final cents = _txnCents(txn);
    final currency = _txnCurrency(txn);
    final type = (txn['type'] ?? '').toString().toLowerCase();
    final occurred = DateTime.tryParse((txn['occurred_at'] ?? '').toString())
        ?.toLocal();
    final dateText = occurred == null
        ? ''
        : '${occurred.month}月${occurred.day}日';
    final typeLabel = _txnTypeLabel(type);
    final meta = <String>[
      if (dateText.isNotEmpty) dateText,
      typeLabel,
      if (currency != 'CNY' && currency != item.currency) currency,
      if (cents != item.amountCents) '金额与本期不同',
    ].join(' · ');
    final IconData icon;
    if (type == 'income') {
      icon = Icons.south_west_rounded;
    } else if (type == 'expense') {
      icon = Icons.north_east_rounded;
    } else {
      icon = Icons.swap_horiz_rounded;
    }
    return ListTile(
      dense: true,
      leading: Icon(icon, size: 20, color: cs.onSurfaceVariant),
      title: Text(
        _txnTitle(txn),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Text(
        _money(cents),
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w700,
        ),
      ),
      onTap: () => Navigator.pop(sheetCtx, _LinkChoice.txn(id)),
    );
  }

  // ------------------------------ 构建 ------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final view = _view;
    final showBar = view != null && (_loading || _busy);
    final body = view == null
        ? (_loading
              ? const Center(child: CircularProgressIndicator())
              : _buildError(theme))
        : _buildContent(theme, view);
    if (widget.embedded) {
      return Column(
        children: [
          if (showBar) const LinearProgressIndicator(minHeight: 2),
          Expanded(child: body),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('财务日历'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: (_busy || _loading) ? null : () => _reload(),
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
        bottom: showBar
            ? const PreferredSize(
                preferredSize: Size.fromHeight(2),
                child: LinearProgressIndicator(minHeight: 2),
              )
            : null,
      ),
      body: body,
    );
  }

  Widget _buildError(ThemeData theme) {
    final cs = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 44, color: cs.onSurfaceVariant),
            const SizedBox(height: 10),
            Text(
              '财务日历加载失败',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _error ?? '未知错误',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: _loading ? null : () => _reload(),
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  String _rangeLabel(String from, String to) {
    final a = _parseDay(from);
    final b = _parseDay(to);
    if (a == null || b == null) return '';
    if (a.year == b.year) return '${a.month}月${a.day}日 – ${b.month}月${b.day}日';
    return '${a.year}年${a.month}月${a.day}日 – ${b.year}年${b.month}月${b.day}日';
  }

  Widget _buildContent(ThemeData theme, FinanceCalendarView view) {
    final cs = theme.colorScheme;
    final summary = _summary;
    final todayIso = view.today;
    final groups = <String, List<FinanceCalendarItem>>{};
    for (final item in view.items) {
      groups
          .putIfAbsent(item.occurrenceDate, () => <FinanceCalendarItem>[])
          .add(item);
    }
    final dates = groups.keys.toList()..sort();
    final empty = switch (_filter) {
      'all' => (
        message: '未来 ${view.days} 天没有安排任何收支',
        hint: '订阅、固定费用、还款日、收入计划与待收报销都会出现在这里。',
      ),
      'confirmed' => (message: '还没有已确认的发生项', hint: '在「待处理」里确认后会显示在这里。'),
      'skipped' => (message: '没有已跳过的发生项', hint: '跳过本期后可在「已跳过」里恢复为待处理。'),
      _ => (
        message: '未来 ${view.days} 天没有待处理的收支',
        hint: '可切换到「全部」查看已确认或已跳过的发生项。',
      ),
    };
    final range = _rangeLabel(view.from, view.to);
    return RefreshIndicator(
      onRefresh: () => _reload(quiet: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 28),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '未来 ${view.days} 天',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${range.isEmpty ? '' : '$range · '}订阅、固定费用、还款日、预计收入与待收报销',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
          if (summary != null) ...[
            _SummaryCard(summary: summary, view: view),
            const SizedBox(height: 10),
          ],
          _buildFilterChips(view),
          const SizedBox(height: 4),
          if (dates.isEmpty)
            _EmptyState(message: empty.message, hint: empty.hint)
          else
            for (final date in dates) ...[
              _dayHeader(theme, date, groups[date]!.length, todayIso),
              for (final item in groups[date]!)
                _OccurrenceTile(
                  item: item,
                  onTap: (_busy || _loading) ? null : () => _onItemTap(item),
                ),
            ],
          if (view.undatedReceivables.isNotEmpty) ...[
            const SizedBox(height: 8),
            _UndatedCard(items: view.undatedReceivables),
          ],
          if (summary != null && _filter != 'pending') ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                '上方汇总始终按「已确认流水」口径计算，不受当前筛选影响。',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFilterChips(FinanceCalendarView view) {
    final counts = view.summary;
    final options = <({String value, String label, int count})>[
      (value: 'pending', label: '待处理', count: counts.pending),
      (value: 'all', label: '全部', count: counts.total),
      (value: 'confirmed', label: '已确认', count: counts.confirmed),
      (value: 'skipped', label: '已跳过', count: counts.skipped),
    ];
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final option in options)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text('${option.label} ${option.count}'),
                selected: _filter == option.value,
                showCheckmark: false,
                onSelected: (_) => _changeFilter(option.value),
              ),
            ),
        ],
      ),
    );
  }

  Widget _dayHeader(ThemeData theme, String date, int count, String todayIso) {
    final cs = theme.colorScheme;
    final tag = _relativeTag(date, todayIso);
    Color tagBg = cs.secondaryContainer;
    Color tagFg = cs.onSecondaryContainer;
    if (tag == '今天') {
      tagBg = cs.primaryContainer;
      tagFg = cs.onPrimaryContainer;
    } else if (tag == '已逾期') {
      tagBg = cs.errorContainer;
      tagFg = cs.onErrorContainer;
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 10, 2, 6),
      child: Row(
        children: [
          // 日期与相对标签用 Wrap 排在左侧：大字号窄屏时标签可换行，不撑破行。
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 2,
              children: [
                Text(
                  '${_cnDate(date, todayIso: todayIso)} ${_weekday(date)}',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (tag != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: tagBg,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      tag,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: tagFg,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '$count 项',
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/* -------------------------------------------------------------------------- */
/* 子组件                                                                       */
/* -------------------------------------------------------------------------- */

class _Pill extends StatelessWidget {
  const _Pill(this.label, {required this.bg, required this.fg, this.icon});

  final String label;
  final Color bg;
  final Color fg;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: fg),
            const SizedBox(width: 3),
          ],
          // 标签在窄列里允许折行：字号放大后 Wrap 只给到有限宽度，不用 Row 硬撑。
          Flexible(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: fg,
                height: 1.3,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InlineStat extends StatelessWidget {
  const _InlineStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$label ',
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          TextSpan(
            text: value,
            style: theme.textTheme.labelMedium?.copyWith(
              color: cs.onSurface,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    required this.label,
    required this.value,
    required this.color,
    this.sub,
    this.emphasized = false,
  });

  final String label;
  final String value;
  final Color color;
  final String? sub;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: emphasized
            ? cs.errorContainer.withValues(alpha: 0.55)
            : cs.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              maxLines: 1,
              style: theme.textTheme.titleMedium?.copyWith(
                color: color,
                fontWeight: FontWeight.w800,
                height: 1.2,
              ),
            ),
          ),
          if (sub != null)
            Text(
              sub!,
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.summary, required this.view});

  final FinanceSummary summary;
  final FinanceCalendarView view;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final totals = summary.totals;
    final planned = summary.planned;
    final plannedMissing = planned.missingFxCount > 0
        ? planned.missingFxCount
        : view.summary.missingFxCount;
    final missingCurrencies = <String>[];
    for (final bucket in summary.missingFx) {
      final currency = bucket.currency.trim();
      if (currency.isNotEmpty && !missingCurrencies.contains(currency)) {
        missingCurrencies.add(currency);
      }
    }
    final fxParts = <String>[];
    if (summary.missingFx.isNotEmpty) {
      final label = missingCurrencies.isEmpty
          ? '${summary.missingFx.length} 个币种'
          : missingCurrencies.join('、');
      fxParts.add('已确认流水有 $label 缺少汇率');
    }
    if (plannedMissing > 0) fxParts.add('未来日历有 $plannedMissing 项缺少汇率');
    final fxText = '${fxParts.join('；')}。缺汇率的金额未计入净支出，按原币单独展示，请先在汇率设置里补齐。';
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.account_balance_wallet_outlined,
                  size: 18,
                  color: cs.primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '近 ${summary.days} 天已确认收支',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Text(
                  '已确认口径',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _MetricTile(
                    label: '已确认支出',
                    value: _money(totals.expenseCents),
                    sub: '${totals.expenseCount} 笔',
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _MetricTile(
                    label: '已确认退款',
                    value: _money(totals.refundCents),
                    sub: '${totals.refundCount} 笔',
                    color: cs.tertiary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _MetricTile(
                    label: '已确认收入',
                    value: _money(totals.incomeCents),
                    sub: '${totals.incomeCount} 笔',
                    color: cs.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _MetricTile(
                    label: '净支出',
                    value: _money(totals.netExpenseCents),
                    sub: '支出 − 退款',
                    color: cs.error,
                    emphasized: true,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.surface,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '日历预计（待处理）',
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  _InlineStat(label: '待处理', value: '${planned.pendingCount} 项'),
                  _InlineStat(
                    label: '预计支出',
                    value: _money(planned.pendingOutCents),
                  ),
                  _InlineStat(
                    label: '预计收入',
                    value: _money(planned.pendingInCents),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.swap_horiz_rounded,
                  size: 15,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '转账与信用卡还款（${summary.transfers.count} 笔）不计入支出；待核对 ${summary.pending.count} 笔单列，不计入净支出。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
            if (fxParts.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: cs.errorContainer.withValues(alpha: 0.75),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 16,
                      color: cs.onErrorContainer,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        fxText,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onErrorContainer,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _OccurrenceTile extends StatelessWidget {
  const _OccurrenceTile({required this.item, required this.onTap});

  final FinanceCalendarItem item;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final style = _kindStyle(item.kind, cs);
    final amountColor = !item.amountKnown
        ? cs.onSurfaceVariant
        : (item.incoming ? cs.primary : cs.onSurface);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: style.bg,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(style.icon, size: 20, color: style.fg),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _itemMeta(item),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.3,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (item.overdue)
                          _Pill(
                            '已逾期',
                            bg: cs.errorContainer,
                            fg: cs.onErrorContainer,
                          ),
                        if (item.pending)
                          _Pill(
                            '待处理',
                            bg: cs.secondaryContainer,
                            fg: cs.onSecondaryContainer,
                          ),
                        if (item.confirmed)
                          _Pill(
                            '已确认',
                            bg: cs.primaryContainer,
                            fg: cs.onPrimaryContainer,
                          ),
                        if (item.skipped)
                          _Pill(
                            '已跳过',
                            bg: cs.surfaceContainerHighest,
                            fg: cs.onSurfaceVariant,
                          ),
                        if (item.shared)
                          _Pill(
                            '家庭共享',
                            bg: cs.tertiaryContainer,
                            fg: cs.onTertiaryContainer,
                            icon: Icons.group_outlined,
                          ),
                        if (item.confirmed && item.hasLink && item.linksVisible)
                          _Pill(
                            '已关联 ${item.links.length} 笔流水',
                            bg: cs.surfaceContainerHighest,
                            fg: cs.onSurfaceVariant,
                            icon: Icons.link,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    _amountLabel(item),
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: amountColor,
                    ),
                    textAlign: TextAlign.right,
                  ),
                  if (item.currency.isNotEmpty && item.currency != 'CNY') ...[
                    const SizedBox(height: 2),
                    if (!item.amountKnown)
                      Text(
                        item.currency,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      )
                    else if (item.amountCnyCents != null)
                      Text(
                        '≈ ${_money(item.amountCnyCents!)}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      )
                    else
                      Text(
                        item.fxMissing ? '汇率缺失' : '未换算',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: item.fxMissing
                              ? cs.error
                              : cs.onSurfaceVariant,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                  ] else if (item.fxMissing) ...[
                    const SizedBox(height: 2),
                    Text(
                      '汇率缺失',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.error,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.message, required this.hint});

  final String message;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 28),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: [
          Icon(
            Icons.event_available_outlined,
            size: 36,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(height: 8),
          Text(
            message,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            hint,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _UndatedCard extends StatelessWidget {
  const _UndatedCard({required this.items});

  final List<UndatedReceivable> items;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final shown = items.take(5).toList(growable: false);
    return Card(
      margin: const EdgeInsets.only(top: 4, bottom: 8),
      elevation: 0,
      color: cs.tertiaryContainer.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.request_quote_outlined,
                  size: 16,
                  color: cs.onTertiaryContainer,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '另有 ${items.length} 笔待收报销没有到期日，未列入上方日期与汇总',
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: cs.onTertiaryContainer,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            for (final r in shown)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        <String>[
                          r.title,
                          if ((r.counterparty ?? '').trim().isNotEmpty)
                            r.counterparty!.trim(),
                        ].join(' · '),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurface,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '待收 ${_money(r.remainingCents)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
            if (shown.length < items.length)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '…另有 ${items.length - shown.length} 笔',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
