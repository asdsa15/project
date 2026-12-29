import 'ledger_date_page.dart';

import 'dart:async';

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../utils/ledger_search_query.dart';
import '../utils/period.dart' show parseLedgerTimestamp;
import 'txn_detail_page.dart';

/// 独立「账单搜索」页：名称/商户/备注/分类模糊、精确金额（如 186.6）、区间（100-250 / 100~250）、
/// 归属胶囊与金额段组合筛选，游标分页每页 30 条，进入详情返回后保留筛选条件。
class LedgerSearchPage extends StatefulWidget {
  const LedgerSearchPage({
    super.key,
    required this.state,
    this.initialScope = 'all',
    this.useRemote = true,
    this.onEditTransaction,
    this.initialWindow,
    this.onDeleteTransaction,
  });

  final AppState state;
  final String initialScope;

  /// 是否尝试服务端索引检索（测试离线场景可传 false）。
  final ({
    DateTime? start,
    DateTime? end,
    String title,
    String metricLabel,
    bool isCurrent,
  })?
  initialWindow;
  final bool useRemote;
  final Future<void> Function(Map<String, dynamic> tx)? onEditTransaction;
  final Future<void> Function(Map<String, dynamic> tx)? onDeleteTransaction;

  @override
  State<LedgerSearchPage> createState() => _LedgerSearchPageState();
}

class _LedgerSearchPageState extends State<LedgerSearchPage> {
  static const int _pageSize = 30;

  final TextEditingController _ctrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  Timer? _debounce;
  String _rawQuery = '';
  late String _scope = widget.initialScope; // all / family / personal
  String _amountBand = 'all'; // all / under50 / 50to200 / over200

  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _localFiltered = [];
  String? _cursor;
  bool _hasMore = false;
  bool _loading = false;
  bool _loadingMore = false;
  bool _remoteFailed = false;
  String? _remoteError;
  int _remoteTotal = -1;

  int _searchSeq = 0;
  int? _remoteNet;
  late DateTime? _from = widget.initialWindow?.start;
  late DateTime? _to = widget.initialWindow?.end;
  String _type = 'all';
  LedgerQuerySpec get _effectiveSpec {
    final base = parseLedgerQuery(_rawQuery);
    if (_amountBand == 'all') return base;
    final low = _amountBand == 'under50'
        ? 0.0
        : _amountBand == 'over200'
        ? 200.01
        : 50.0;
    final high = _amountBand == 'under50'
        ? 49.99
        : _amountBand == 'over200'
        ? double.infinity
        : 200.0;
    final min = base.exactAmount ?? base.minAmount ?? 0;
    final max = base.exactAmount ?? base.maxAmount ?? double.infinity;
    return LedgerQuerySpec(
      text: base.text,
      minAmount: min > low ? min : low,
      maxAmount: max < high
          ? max
          : high.isFinite
          ? high
          : null,
    );
  }

  Future<void> _selectDate() async {
    final selection = await Navigator.push<LedgerDateSelection>(
      context,
      MaterialPageRoute(
        builder: (_) => LedgerDatePage(
          state: widget.state,
          scope: _scope,
          initialAnchor: _from,
          initialRange: _from != null && _to != null
              ? DateTimeRange(
                  start: _from!,
                  end: _to!.subtract(const Duration(days: 1)),
                )
              : null,
        ),
      ),
    );
    if (!mounted || selection == null) return;
    final a = selection.anchor;
    final day = DateTime(a.year, a.month, a.day);
    switch (selection.mode) {
      case 'all':
        _from = null;
        _to = null;
      case 'custom':
        _from = selection.range!.start;
        _to = selection.range!.end.add(const Duration(days: 1));
      case 'day':
        _from = day;
        _to = day.add(const Duration(days: 1));
      case 'week':
        _from = day.subtract(Duration(days: day.weekday - 1));
        _to = _from!.add(const Duration(days: 7));
      default:
        _from = DateTime(a.year, a.month);
        _to = DateTime(a.year, a.month + 1);
    }
    await _runSearch(reset: true);
  }

  @override
  void initState() {
    super.initState();
    _memberId = widget.state.currentMember?['id'];
    widget.state.addListener(_onMemberChange);
    _runSearch(reset: true);
    _scrollCtrl.addListener(_onScroll);
  }

  Object? _memberId;
  void _onMemberChange() {
    if (!mounted || _memberId == widget.state.currentMember?['id']) return;
    _memberId = widget.state.currentMember?['id'];
    _debounce?.cancel();
    _ctrl.clear();
    _rawQuery = '';
    _scope = 'all';
    _type = 'all';
    _amountBand = 'all';
    _from = null;
    _to = null;
    _runSearch(reset: true);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onMemberChange);
    _debounce?.cancel();
    _ctrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_hasMore || _loadingMore || _loading) return;
    if (_scrollCtrl.position.pixels >=
        _scrollCtrl.position.maxScrollExtent - 200) {
      unawaited(_loadMore());
    }
  }

  List<Map<String, dynamic>> _applyLocal(List<Map<String, dynamic>> source) {
    final spec = _effectiveSpec;
    final list = source
        .where(
          (tx) =>
              tx['confirm_status'] != 'pending' &&
              tx['deleted_at'] == null &&
              (tx['owner_id'] == null || tx['owner_id'] == _memberId),
        )
        .where((tx) {
          final at = parseLedgerTimestamp(tx['occurred_at'])?.toLocal();
          return (_from == null || at != null && !at.isBefore(_from!)) &&
              (_to == null || at != null && at.isBefore(_to!));
        })
        .where(
          (tx) => ledgerMatchesQuerySpec(
            tx,
            spec,
            scope: _scope,
            typeFilter: _type,
          ),
        )
        .toList();
    list.sort((a, b) {
      final ta =
          parseLedgerTimestamp(a['occurred_at']) ??
          DateTime.fromMillisecondsSinceEpoch(0);
      final tb =
          parseLedgerTimestamp(b['occurred_at']) ??
          DateTime.fromMillisecondsSinceEpoch(0);
      return tb.compareTo(ta);
    });
    return list;
  }

  Future<void> _runSearch({required bool reset}) async {
    final seq = ++_searchSeq;
    _remoteFailed = false;
    _remoteTotal = -1;
    _remoteNet = null;
    _loadingMore = false;
    final local = _applyLocal(widget.state.transactions);
    if (reset) {
      setState(() {
        _localFiltered = local;
        _items = local.take(_pageSize).toList(growable: false);
        _hasMore = local.length > _pageSize;
        _cursor = null;
        _loading =
            widget.state.isConfigured &&
            widget.useRemote &&
            widget.state.pendingOutboxCount == 0;
        _remoteError = _loading
            ? null
            : '本机已同步范围 · 待同步 ${widget.state.pendingOutboxCount} 笔';
      });
    }

    if (!_loading) {
      return;
    }
    final spec = _effectiveSpec;
    try {
      final params = ledgerQuerySpecToParams(spec, scope: _scope);
      final res = await widget.state.client.getLedgerTransactions(
        confirmed: true,
        type: _type,
        from: _from?.toUtc().toIso8601String(),
        to: _to?.toUtc().toIso8601String(),
        scope: params['scope'] ?? _scope,
        q: params['q'],
        amount: params['amount'] != null
            ? double.tryParse(params['amount']!)
            : null,
        minAmount: params['min_amount'] != null
            ? double.tryParse(params['min_amount']!)
            : null,
        maxAmount: params['max_amount'] != null
            ? double.tryParse(params['max_amount']!)
            : null,
        limit: _pageSize,
      );

      if (!mounted || seq != _searchSeq) return;
      if (res['net_cents'] is! num) throw StateError('缺少完整统计');
      final rows = (res['items'] as List? ?? const [])
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .where((m) => m['confirm_status'] != 'pending')
          .toList();
      setState(() {
        _items = rows;
        _cursor = res['next_cursor']?.toString();
        _hasMore = res['has_more'] == true;
        _remoteTotal = (res['total_count'] as num?)?.toInt() ?? -1;
        _loading = false;
        _remoteNet = (res['net_cents'] as num).toInt();
      });
    } catch (e) {
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _remoteFailed = true;
        _remoteError = '服务端检索暂不可用，已使用本机账本检索';
        _items = local.take(_pageSize).toList(growable: false);
        _hasMore = local.length > _pageSize;
        _cursor = null;
        _loading = false;
      });
    }
  }

  Future<void> _loadMore() async {
    final seq = _searchSeq;
    if (_loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    try {
      if (!_remoteFailed &&
          widget.state.isConfigured &&
          widget.useRemote &&
          _cursor != null) {
        final spec = _effectiveSpec;
        final params = ledgerQuerySpecToParams(spec, scope: _scope);
        final res = await widget.state.client.getLedgerTransactions(
          confirmed: true,
          type: _type,
          from: _from?.toUtc().toIso8601String(),
          to: _to?.toUtc().toIso8601String(),
          scope: params['scope'] ?? _scope,
          q: params['q'],
          amount: params['amount'] != null
              ? double.tryParse(params['amount']!)
              : null,
          minAmount: params['min_amount'] != null
              ? double.tryParse(params['min_amount']!)
              : null,
          maxAmount: params['max_amount'] != null
              ? double.tryParse(params['max_amount']!)
              : null,
          limit: _pageSize,
          cursor: _cursor,
        );
        if (!mounted || seq != _searchSeq) return;
        final rows = (res['items'] as List? ?? const [])
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .where((m) => m['confirm_status'] != 'pending')
            .toList();
        final seen = _items.map((e) => e['id']?.toString()).toSet();
        setState(() {
          _items = [
            ..._items,
            ...rows.where((e) => seen.add(e['id']?.toString())),
          ];
          _cursor = res['next_cursor']?.toString();
          _hasMore = res['has_more'] == true;
        });
      } else {
        // 本机分页：已加载数量向后推进 30 条
        setState(() {
          final nextLen = (_items.length + _pageSize).clamp(
            0,
            _localFiltered.length,
          );
          _items = _localFiltered.sublist(0, nextLen);
          _hasMore = _items.length < _localFiltered.length;
        });
      }
    } catch (_) {
      if (mounted && seq == _searchSeq) {
        _remoteNet = null;
        _remoteTotal = -1;
        _items = _localFiltered.take(_pageSize).toList();
        _remoteError = '服务端续页失败，显示本机已同步范围';
        setState(() {
          _remoteFailed = true;
          _hasMore = _localFiltered.length > _items.length;
        });
      }
    } finally {
      if (mounted && seq == _searchSeq) setState(() => _loadingMore = false);
    }
  }

  Future<void> _openDetail(Map<String, dynamic> tx) async {
    final res = await Navigator.push<Map<String, dynamic>>(
      context,
      MaterialPageRoute(
        builder: (_) => TxnDetailPage(
          transaction: tx,
          state: widget.state,
          onEdit: widget.onEditTransaction,
          onDelete: widget.onDeleteTransaction,
        ),
      ),
    );
    if (!mounted) return;
    if (res != null && res['deleted'] == true) {
      setState(() {
        _items.removeWhere((e) => e['id']?.toString() == res['id']?.toString());
      });
      unawaited(_runSearch(reset: true));
      return;
    }
    if (res != null && res['id'] != null) {
      final idx = _items.indexWhere(
        (e) => e['id']?.toString() == res['id']?.toString(),
      );
      if (idx >= 0) setState(() => _items[idx] = {..._items[idx], ...res});
      unawaited(_runSearch(reset: true));
    }
  }

  int get _hitCount {
    if (!_remoteFailed && _remoteTotal >= 0) {
      // 服务端返回权威命中总数；净支出合计取完整本地匹配（本机已同步同一数据集）以保证准确
      return _remoteTotal;
    }
    return _localFiltered.length;
  }

  double get _netExpense =>
      (_remoteNet ??
          _localFiltered.fold<int>(0, (sum, tx) => sum + ledgerNetCents(tx))) /
      100;

  Widget _scopePill(String value, String label) {
    final active = _scope == value;
    return Expanded(
      child: InkWell(
        key: ValueKey('ledger_search_scope_$value'),
        borderRadius: BorderRadius.circular(999),
        onTap: () {
          setState(() => _scope = value);
          _runSearch(reset: true);
        },
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            boxShadow: active
                ? const [BoxShadow(color: Color(0x12000000), blurRadius: 4)]
                : null,
          ),
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: active ? const Color(0xFF1D4ED8) : const Color(0xFF6B7280),
            ),
          ),
        ),
      ),
    );
  }

  Widget _bandChip(String value, String label) {
    final active = _amountBand == value;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        key: ValueKey('ledger_search_band_$value'),
        label: Text(label, maxLines: 1, style: const TextStyle(fontSize: 12)),
        selected: active,
        showCheckmark: false,
        selectedColor: const Color(0xFFE8EEFC),
        labelStyle: TextStyle(
          color: active ? const Color(0xFF1D4ED8) : const Color(0xFF6B7280),
        ),
        onSelected: (_) {
          setState(() {
            _amountBand = value;
            _rawQuery = _ctrl.text;
          });
          _runSearch(reset: true);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F6FA),
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF171A22),
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text(
          '搜索账单',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
      ),
      body: Column(
        children: [
          Container(
            color: Colors.white,
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextButton(
                        onPressed: _selectDate,
                        child: Text(
                          _from == null
                              ? '全部历史'
                              : '${_from!.toString().substring(0, 10)} – ${_to!.subtract(const Duration(days: 1)).toString().substring(0, 10)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    DropdownButton<String>(
                      value: _type,
                      items: const [
                        DropdownMenuItem(value: 'all', child: Text('全部收支')),
                        DropdownMenuItem(value: 'expense', child: Text('支出')),
                        DropdownMenuItem(value: 'income', child: Text('收入')),
                      ],
                      onChanged: (value) {
                        _type = value!;
                        _runSearch(reset: true);
                      },
                    ),
                  ],
                ),
                TextField(
                  key: const ValueKey('ledger_search_input'),
                  controller: _ctrl,
                  autofocus: false,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _runSearch(reset: true),
                  onChanged: (v) {
                    setState(() {
                      _rawQuery = v;
                      _searchSeq++;
                    });
                    _debounce?.cancel();
                    _debounce = Timer(
                      const Duration(milliseconds: 250),
                      () => _runSearch(reset: true),
                    );
                  },
                  decoration: InputDecoration(
                    hintText: '名称 / 商户 / 备注，或金额 186.6、区间 100-250',
                    hintStyle: const TextStyle(
                      fontSize: 13,
                      color: Color(0xFF9CA3AF),
                    ),
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      size: 20,
                      color: Color(0xFF6B7280),
                    ),
                    suffixIcon: _rawQuery.isEmpty
                        ? null
                        : IconButton(
                            key: const ValueKey('ledger_search_clear_btn'),
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: () {
                              _debounce?.cancel();
                              _ctrl.clear();
                              setState(() {
                                _rawQuery = '';
                                _amountBand = 'all';
                              });
                              _runSearch(reset: true);
                            },
                          ),
                    filled: true,
                    fillColor: const Color(0xFFF5F6FA),
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE9ECF3),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    children: [
                      _scopePill('all', '全部归属'),
                      _scopePill('family', '家庭公账'),
                      _scopePill('personal', '个人支出'),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _bandChip('all', '全部金额'),
                      _bandChip('under50', '不足 50'),
                      _bandChip('50to200', '50–200'),
                      _bandChip('over200', '超过 200'),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '命中 $_hitCount 笔 · ${_netExpense < 0 ? '净退回' : '净支出'} ¥${_netExpense.abs().toStringAsFixed(2)}',
                        key: const ValueKey('ledger_search_summary'),
                        maxLines: 2,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF171A22),
                        ),
                      ),
                    ),
                    if (_loading)
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                  ],
                ),
                if (_remoteError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _remoteError!,
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFF6B7280),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: _items.isEmpty && !_loading
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          '没有匹配的账单，换个关键词或金额试试',
                          style: TextStyle(color: Color(0xFF6B7280)),
                        ),
                        if (_rawQuery.isNotEmpty ||
                            _amountBand != 'all' ||
                            _type != 'all') ...[
                          const SizedBox(height: 10),
                          OutlinedButton(
                            key: const ValueKey('ledger_search_reset_filters'),
                            onPressed: () {
                              _debounce?.cancel();
                              _ctrl.clear();
                              setState(() {
                                _rawQuery = '';
                                _amountBand = 'all';
                                _type = 'all';
                              });
                              _runSearch(reset: true);
                            },
                            child: const Text('清除条件'),
                          ),
                        ],
                      ],
                    ),
                  )
                : ListView.builder(
                    key: const ValueKey('ledger_search_results'),
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                    itemCount:
                        _items.length + (_hasMore || _loadingMore ? 1 : 0),
                    itemBuilder: (_, i) {
                      if (i >= _items.length) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Center(
                            child: OutlinedButton(
                              key: const ValueKey('ledger_search_load_more'),
                              onPressed: _loadingMore ? null : _loadMore,
                              child: Text(
                                _loadingMore
                                    ? '加载中…'
                                    : '加载更多（已显示 ${_items.length} 条）',
                              ),
                            ),
                          ),
                        );
                      }
                      final tx = _items[i];
                      final amt = ((tx['amount'] as num?) ?? 0).toDouble();
                      final isInc =
                          tx['type'] == 'income' || tx['type'] == 'refund';
                      final shared = isTxSharedWithFamily(tx);
                      final at = parseLedgerTimestamp(tx['occurred_at'])
                          ?.toLocal();
                      final time = at == null
                          ? ''
                          : '${at.month}/${at.day} ${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
                      final title =
                          ((tx['note'] ??
                                      tx['counterparty'] ??
                                      tx['category'] ??
                                      '')
                                  as Object)
                              .toString();
                      return Card(
                        key: ValueKey('ledger_search_item_${tx['id']}'),
                        elevation: 0,
                        color: Colors.white,
                        margin: const EdgeInsets.only(bottom: 8),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: const BorderSide(color: Color(0xFFEBEDF2)),
                        ),
                        child: ListTile(
                          onTap: () => _openDetail(tx),
                          leading: CircleAvatar(
                            radius: 18,
                            backgroundColor: isInc
                                ? const Color(0xFFDCFCE7)
                                : const Color(0xFFE8EEFC),
                            child: Icon(
                              isInc
                                  ? Icons.south_west_rounded
                                  : Icons.north_east_rounded,
                              size: 18,
                              color: isInc
                                  ? const Color(0xFF059669)
                                  : const Color(0xFF2563EB),
                            ),
                          ),
                          title: Text(
                            title.isEmpty
                                ? (tx['category']?.toString() ?? '账单')
                                : title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14.5,
                            ),
                          ),
                          subtitle: Row(
                            children: [
                              Container(
                                margin: const EdgeInsets.only(right: 6, top: 4),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: shared
                                      ? const Color(0xFFE0F2FE)
                                      : const Color(0xFFF3E8FF),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  shared ? '家庭' : '个人',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: shared
                                        ? const Color(0xFF0369A1)
                                        : const Color(0xFF6D28D9),
                                  ),
                                ),
                              ),
                              Expanded(
                                child: Text(
                                  '${tx['category'] ?? '其他'} · $time',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    color: Color(0xFF6B7280),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          trailing: Text(
                            '${isInc ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                              color: isInc
                                  ? const Color(0xFF059669)
                                  : const Color(0xFF171A22),
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
