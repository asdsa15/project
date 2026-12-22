import 'dart:convert';

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/report_service.dart';
import '../services/report_stream_service.dart';
import 'ai_chat_page.dart';
import 'trends_page.dart';

const Color _kOrangeFg = Color(0xFF9A4A00);
const Color _kOrangeBg = Color(0xFFFFF1DC);
const Color _kOrangeBorder = Color(0xFFF0A23A);
const Color _kBlueFg = Color(0xFF1D4ED8);
const Color _kBlueBg = Color(0xFFE8F1FF);

String _describeError(Object e) {
  if (e is ReportApiException) return e.message;
  return e.toString();
}

Widget _pill(String text, {Color fg = const Color(0xFF334155), Color bg = const Color(0xFFEEF2F7)}) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
    child: Text(text, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: fg)),
  );
}

// ===========================================================================
// 报告中心：日/周/月切换 + 历史快照列表 + 生成入口
// ===========================================================================

/// 报告中心（可独立打开；由趋势页右上角「报告中心」按钮进入，lead 可再接入主入口）。
/// 所有数据只来自当前成员的快照（服务端按 API Key 的 owner 隔离）。
class ReportCenterPage extends StatefulWidget {
  final AppState state;
  final ReportService? reportService;

  /// 可选注入的报告流式生成客户端；为空时按 [_service] 的 baseUrl/apiKey 自建。
  final ReportStreamService? streamService;
  final String initialType;

  const ReportCenterPage({
    super.key,
    required this.state,
    this.reportService,
    this.streamService,
    this.initialType = 'weekly',
  });

  @override
  State<ReportCenterPage> createState() => _ReportCenterPageState();
}

class _ReportCenterPageState extends State<ReportCenterPage> {
  late String _type;
  bool _loading = true;
  String? _error;
  List<ReportHistoryItem> _items = const [];
  int _total = 0;
  bool _allVersions = false;
  bool _generating = false;
  String? _genError;
  int _seq = 0;

  bool get _configured => widget.reportService != null || widget.state.isConfigured;

  ReportService get _service =>
      widget.reportService ?? ReportService(baseUrl: widget.state.serverUrl, apiKey: widget.state.apiKey);

  ReportStreamService get _streamService =>
      widget.streamService ?? ReportStreamService(baseUrl: _service.baseUrl, apiKey: _service.apiKey);

  @override
  void initState() {
    super.initState();
    _type = kReportTypes.contains(widget.initialType) ? widget.initialType : 'weekly';
    _load(initial: true);
  }

  Future<void> _load({bool initial = false, bool silent = false}) async {
    final seq = ++_seq;
    if (!_configured) {
      if (initial) {
        _loading = false;
        _items = const [];
        _total = 0;
        _error = null;
      } else {
        setState(() {
          _loading = false;
          _items = const [];
          _total = 0;
          _error = null;
        });
      }
      return;
    }
    if (initial) {
      _loading = true;
      _error = null;
    } else if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final page = await _service.getHistory(type: _type, limit: 50, allVersions: _allVersions);
      if (!mounted || seq != _seq) return;
      setState(() {
        _items = page.items;
        _total = page.total;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        _error = _describeError(e);
        _loading = false;
      });
    }
  }

  Future<void> _generate() async {
    if (_generating || !_configured) return;
    final label = reportTypeLabel(_type);
    setState(() {
      _generating = true;
      _genError = null;
    });
    try {
      final snap = await _service.generate(type: _type, force: false);
      if (!mounted) return;
      setState(() => _generating = false);
      await _load(silent: true);
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ReportDetailPage(
            snapshot: snap,
            service: _service,
            state: widget.state,
            streamService: _streamService,
          ),
        ),
      );
      if (mounted) await _load(silent: true);
    } catch (e) {
      if (!mounted) return;
      final msg = _describeError(e);
      setState(() {
        _generating = false;
        _genError = msg;
      });
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('$label生成失败：$msg')));
    }
  }

  Future<void> _openDetail(ReportHistoryItem item) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ReportDetailPage(
          type: item.type,
          periodKey: item.periodKey,
          service: _service,
          state: widget.state,
          streamService: _streamService,
        ),
      ),
    );
    if (mounted) await _load(silent: true);
  }

  @override
  Widget build(BuildContext context) {
    final label = reportTypeLabel(_type);
    return Scaffold(
      appBar: AppBar(
        title: const Text('报告中心'),
        actions: [
          TextButton.icon(
            key: const Key('report-generate-button'),
            onPressed: _generating || !_configured ? null : _generate,
            icon: _generating
                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.auto_awesome, size: 18),
            label: Text(_generating ? '生成中…' : '生成$label'),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: SegmentedButton<String>(
              key: const Key('report-type-switch'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 'daily', icon: Icon(Icons.today_outlined), label: Text('日报')),
                ButtonSegment(value: 'weekly', icon: Icon(Icons.calendar_view_week_outlined), label: Text('周报')),
                ButtonSegment(value: 'monthly', icon: Icon(Icons.calendar_month_outlined), label: Text('月报')),
              ],
              selected: {_type},
              onSelectionChanged: (v) {
                final next = v.first;
                if (next == _type) return;
                setState(() {
                  _type = next;
                  _items = const [];
                  _total = 0;
                  _error = null;
                });
                _load();
              },
            ),
          ),
          if (_generating)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const LinearProgressIndicator(minHeight: 3),
                  const SizedBox(height: 4),
                  Text(
                    '正在生成$label（AI 解读与数字校验中），请稍候…',
                    key: const Key('report-center-generating'),
                    style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          if (_genError != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Text(
                '生成失败：$_genError',
                key: const Key('report-center-gen-error'),
                style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.error),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '历史快照${_total > 0 ? '（$_total）' : ''}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                ChoiceChip(
                  key: const Key('report-all-versions-toggle'),
                  label: const Text('含历史版本'),
                  visualDensity: VisualDensity.compact,
                  selected: _allVersions,
                  onSelected: (v) {
                    setState(() => _allVersions = v);
                    _load();
                  },
                ),
              ],
            ),
          ),
          Expanded(child: _buildBody(context)),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final label = reportTypeLabel(_type);
    if (_loading) {
      return Center(
        key: const Key('report-center-loading'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 10),
            Text('正在加载$label…', style: TextStyle(color: cs.onSurfaceVariant)),
          ],
        ),
      );
    }
    if (_error != null) {
      return Center(
        key: const Key('report-center-error'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 40, color: cs.error),
              const SizedBox(height: 8),
              Text('报告加载失败：$_error', textAlign: TextAlign.center, style: TextStyle(color: cs.error, height: 1.45)),
              const SizedBox(height: 12),
              FilledButton.tonal(
                key: const Key('report-center-retry'),
                onPressed: _load,
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (!_configured) {
      return Center(
        key: const Key('report-center-empty'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined, size: 44, color: cs.onSurfaceVariant),
              const SizedBox(height: 10),
              const Text('尚未连接服务器', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text('连接后即可查看与生成$label。', textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        key: const Key('report-center-empty'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.article_outlined, size: 44, color: cs.onSurfaceVariant),
              const SizedBox(height: 10),
              Text('还没有$label快照', style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(
                '点右上角「生成$label」创建第一份${_allVersions ? '（将包含全部历史版本）' : ''}快照；同一周期重复生成默认返回已有快照。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => _load(silent: true),
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
        itemCount: _items.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (_, i) => _historyCard(context, _items[i]),
      ),
    );
  }

  Widget _historyCard(BuildContext context, ReportHistoryItem item) {
    final cs = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('report-history-${item.id}'),
        onTap: () => _openDetail(item),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text(item.displayTitle, style: Theme.of(context).textTheme.titleSmall)),
                  if (item.degraded)
                    _pill('降级', fg: _kOrangeFg, bg: _kOrangeBg)
                  else
                    _pill(item.llmUsed ? 'AI 解读' : '模板', fg: _kBlueFg, bg: _kBlueBg),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '${item.periodKey} · v${item.version}${item.isCurrent ? ' 当前' : ' 历史'}${item.truncated ? ' · 已截断' : ''}',
                style: small,
              ),
              if (item.overviewExcerpt.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    item.overviewExcerpt,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurface),
                  ),
                ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Text('${item.wordCount}/${item.wordLimit} 字', style: small),
                  const SizedBox(width: 10),
                  Expanded(child: Text(formatReportTime(item.createdAt), style: small, textAlign: TextAlign.right, overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 2),
                  Icon(Icons.chevron_right, size: 18, color: cs.onSurfaceVariant),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ===========================================================================
// v1.8 下钻：facts.key_numbers_items / anomalies_drilldowns → 「查看明细」入口
// ===========================================================================

/// 可下钻的一条数字（key_numbers_items 里的条目，或 anomalies_drilldowns 里的 transactions 元信息）。
class ReportDrilldownEntry {
  /// 全局下钻序号（key_numbers 条目在前、anomalies 条目在后），对应 Key `report_drilldown_<index>`。
  final int index;
  final String label;
  final String value;
  final String route;
  final Map<String, dynamic> filter;

  /// 非空表示该条目来自 anomalies_drilldowns[anomalyIndex]。
  final int? anomalyIndex;

  /// 非空表示该条目来自 key_numbers_items[itemIndex]。
  final int? itemIndex;

  const ReportDrilldownEntry({
    required this.index,
    required this.label,
    required this.value,
    required this.route,
    required this.filter,
    this.anomalyIndex,
    this.itemIndex,
  });

  bool get isAnomaly => anomalyIndex != null;
}

/// 异常下钻元信息（含 route=budgets 等暂不能跳账本的条目——它们仍可「追问」）。
class ReportAnomalyEntry {
  /// anomalies_drilldowns 内的序号，对应 Key `report_anomaly_ask_<index>`。
  final int index;
  final String label;
  final String route;
  final Map<String, dynamic> filter;

  /// route=transactions 时对应的下钻入口（含全局下钻序号）；其它 route 为 null。
  final ReportDrilldownEntry? drilldown;

  const ReportAnomalyEntry({
    required this.index,
    required this.label,
    required this.route,
    required this.filter,
    this.drilldown,
  });
}

Map<String, dynamic>? _rdMap(dynamic v) {
  if (v is Map) return Map<String, dynamic>.from(v);
  if (v is String && v.trim().startsWith('{')) {
    try {
      final d = jsonDecode(v);
      if (d is Map) return Map<String, dynamic>.from(d);
    } catch (_) {
      // 非 JSON 字符串忽略
    }
  }
  return null;
}

List<Map<String, dynamic>> _rdMapList(dynamic v) {
  if (v is! List) return const [];
  final out = <Map<String, dynamic>>[];
  for (final it in v) {
    final m = _rdMap(it);
    if (m != null && m.isNotEmpty) out.add(m);
  }
  return out;
}

Map<String, dynamic> _rdReport(ReportSnapshot s) => _rdMap(s.raw['report']) ?? <String, dynamic>{};

List<Map<String, dynamic>> _rdKeyNumberItems(ReportSnapshot s) {
  final report = _rdReport(s);
  final facts = s.facts;
  final reportFacts = _rdMap(report['facts']);
  final candidates = <dynamic>[
    s.raw['key_numbers_items'],
    report['key_numbers_items'],
    facts['key_numbers_items'],
    facts['key_numbers'],
    reportFacts?['key_numbers_items'],
    reportFacts?['key_numbers'],
  ];
  for (final c in candidates) {
    if (c is List) {
      final maps = _rdMapList(c);
      if (maps.isNotEmpty) return maps;
    }
  }
  return const [];
}

List<Map<String, dynamic>> _rdAnomalyMetas(ReportSnapshot s) {
  final report = _rdReport(s);
  final reportFacts = _rdMap(report['facts']);
  final reportAnomalies = reportFacts == null ? null : _rdMap(reportFacts['anomalies']);
  final candidates = <dynamic>[
    s.raw['anomalies_drilldowns'],
    s.raw['anomaly_drilldowns'],
    report['anomalies_drilldowns'],
    s.anomalies['drilldowns'],
    s.facts['anomalies_drilldowns'],
    reportAnomalies?['drilldowns'],
    reportAnomalies?['anomalies_drilldowns'],
  ];
  for (final c in candidates) {
    final maps = _rdMapList(c);
    if (maps.isNotEmpty) return maps;
  }
  return const [];
}

({String route, Map<String, dynamic> filter, String? label})? _rdDrilldownInfo(Map<String, dynamic> raw) {
  final dd = _rdMap(raw['drilldown']);
  final src = dd ?? raw;
  final route = (src['route'] ?? raw['route'] ?? '').toString().trim();
  if (route.isEmpty) return null;
  final filter = _rdMap(src['filter']) ?? _rdMap(raw['filter']) ?? <String, dynamic>{};
  final labelRaw = (dd?['label'] ?? raw['label'] ?? raw['title'] ?? raw['name'] ?? '').toString().trim();
  return (route: route, filter: filter, label: labelRaw.isEmpty ? null : labelRaw);
}

String _rdAnomalyLabel(Map<String, dynamic> meta, Map<String, dynamic> filter) {
  final label = (meta['label'] ?? meta['title'] ?? meta['name'] ?? '').toString().trim();
  if (label.isNotEmpty) return label;
  final type = (meta['kind'] ?? meta['type'] ?? filter['type'] ?? '').toString().trim().toLowerCase();
  if (type.contains('duplicate') || filter['duplicate'] == true) return '疑似重复流水';
  if (type.contains('large') || filter['large'] == true) return '大额支出明细';
  return '异常明细';
}

/// 可点击「查看明细」的条目（仅 route=transactions；预算类异常无账本下钻入口）。
List<ReportDrilldownEntry> reportDrilldownEntries(ReportSnapshot s) {
  final out = <ReportDrilldownEntry>[];
  final items = _rdKeyNumberItems(s);
  for (var j = 0; j < items.length; j++) {
    final item = items[j];
    final info = _rdDrilldownInfo(item);
    if (info == null || info.route != 'transactions') continue;
    final label = (item['label'] ?? item['name'] ?? item['title'] ?? '').toString().trim();
    final value = (item['value'] ?? item['display'] ?? '').toString().trim();
    out.add(ReportDrilldownEntry(
      index: out.length,
      label: label,
      value: value,
      route: info.route,
      filter: info.filter,
      itemIndex: j,
    ));
  }
  final metas = _rdAnomalyMetas(s);
  for (var i = 0; i < metas.length; i++) {
    final meta = metas[i];
    final info = _rdDrilldownInfo(meta);
    if (info == null || info.route != 'transactions') continue;
    out.add(ReportDrilldownEntry(
      index: out.length,
      label: info.label ?? _rdAnomalyLabel(meta, info.filter),
      value: '',
      route: info.route,
      filter: info.filter,
      anomalyIndex: i,
    ));
  }
  return out;
}

/// 异常条目（每一个都可「追问」，对应 Key `report_anomaly_ask_<index>`）。
List<ReportAnomalyEntry> reportAnomalyEntries(ReportSnapshot s) {
  final drilldowns = reportDrilldownEntries(s);
  final metas = _rdAnomalyMetas(s);
  final out = <ReportAnomalyEntry>[];
  for (var i = 0; i < metas.length; i++) {
    final meta = metas[i];
    final info = _rdDrilldownInfo(meta);
    final route = info?.route ?? '';
    final filter = info?.filter ?? <String, dynamic>{};
    ReportDrilldownEntry? dd;
    for (final d in drilldowns) {
      if (d.anomalyIndex == i) {
        dd = d;
        break;
      }
    }
    out.add(ReportAnomalyEntry(
      index: i,
      label: info?.label ?? _rdAnomalyLabel(meta, filter),
      route: route,
      filter: filter,
      drilldown: dd,
    ));
  }
  return out;
}

/// 下钻筛选条件的人类可读摘要（category / from~to / type / duplicate / min_amount）。
String reportFilterSummary(Map<String, dynamic> filter) {
  final parts = <String>[];
  final type = (filter['type'] ?? filter['txn_type'] ?? '').toString().trim().toLowerCase();
  if (type == 'expense') {
    parts.add('仅支出');
  } else if (type == 'income') {
    parts.add('仅收入');
  }
  final category = (filter['category'] ?? '').toString().trim();
  if (category.isNotEmpty) parts.add('分类：$category');
  final from = (filter['from'] ?? filter['start'] ?? filter['date_from'] ?? '').toString().trim();
  final to = (filter['to'] ?? filter['end'] ?? filter['date_to'] ?? '').toString().trim();
  if (from.isNotEmpty || to.isNotEmpty) {
    parts.add('${from.isEmpty ? '不限' : from} ~ ${to.isEmpty ? '至今' : to}');
  }
  if (filter['duplicate'] == true) parts.add('疑似重复');
  final minAmount = filter['min_amount'] ?? filter['amount_gte'] ?? filter['min'];
  if (minAmount != null && minAmount.toString().trim().isNotEmpty) parts.add('金额 ≥ $minAmount');
  return parts.join(' · ');
}

// ===========================================================================
// 报告详情：固定章节 + 结构化数字 + 降级/截断标识 + 生成按钮
// ===========================================================================

class ReportDetailPage extends StatefulWidget {
  /// 已知快照（生成后直接传入）；为空时按 [type] + [periodKey] 从 [service] 拉取。
  final ReportSnapshot? snapshot;
  final ReportService? service;
  final String? type;
  final String? periodKey;

  /// v1.8：用于「追问」打开 AiChatPage 与「查看明细」打开 TrendsPage。
  /// 旧调用方不传时，v1.8 的追问/下钻入口隐藏，其他行为不变。
  final AppState? state;

  /// v1.8：报告流式生成客户端；为空时走旧 `service.generate`（兼容旧调用）。
  final ReportStreamService? streamService;

  const ReportDetailPage({
    super.key,
    this.snapshot,
    this.service,
    this.type,
    this.periodKey,
    this.state,
    this.streamService,
  });

  @override
  State<ReportDetailPage> createState() => _ReportDetailPageState();
}

class _ReportDetailPageState extends State<ReportDetailPage> {
  ReportSnapshot? _snapshot;
  bool _loading = false;
  String? _loadError;
  bool _generating = false;
  String? _genError;
  int _seq = 0;

  // v1.8 流式生成状态
  bool _usedStream = false;
  bool _streamFactsReady = false;
  ReportSnapshot? _streamPreview;

  /// 流式不可用回退旧生成时的降级说明（_streamFellBack=true 时展示降级标记）。
  String? _streamFallbackNote;
  bool _streamFellBack = false;

  String? get _type => (_snapshot?.type.isNotEmpty ?? false) ? _snapshot!.type : widget.type;
  String? get _periodKey => (_snapshot != null && _snapshot!.periodKey.isNotEmpty) ? _snapshot!.periodKey : widget.periodKey;
  bool get _canGenerate => widget.service != null && (_type ?? '').isNotEmpty && (_periodKey ?? '').isNotEmpty;

  @override
  void initState() {
    super.initState();
    _snapshot = widget.snapshot;
    if (_snapshot == null) {
      _load(initial: true);
    }
  }

  Future<void> _load({bool initial = false}) async {
    final service = widget.service;
    final type = widget.type;
    final key = widget.periodKey;
    if (service == null || type == null || type.isEmpty || key == null || key.isEmpty) {
      if (initial) {
        _loading = false;
        _loadError = '缺少报告标识，无法加载';
      } else {
        setState(() {
          _loading = false;
          _loadError = '缺少报告标识，无法加载';
        });
      }
      return;
    }
    final seq = ++_seq;
    if (initial) {
      _loading = true;
      _loadError = null;
    } else {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final snap = await service.getSnapshot(type, key);
      if (!mounted || seq != _seq) return;
      setState(() {
        _snapshot = snap;
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        _loading = false;
        _loadError = _describeError(e);
      });
    }
  }

  void _showGeneratedSnack(ReportSnapshot next) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          '已生成新版本 v${next.version}${next.degraded ? '（降级模板报告）' : ''}${_streamFellBack ? '（流式不可用，已回退普通生成）' : ''}',
        ),
      ),
    );
  }

  String _streamErrorText(Object e) {
    if (e is ReportStreamException) return e.message;
    return _describeError(e);
  }

  /// 优先流式重新生成：facts 先渲染关键数字 → delta 逐段追加正文 → done 后刷新 snapshot。
  /// 流式 404/非 2xx/中断/未 done 时返回 null 或抛错，由调用方回退旧 `service.generate` 并显示降级标记。
  Future<void> _regenerate() async {
    final service = widget.service;
    final type = _type;
    final key = _periodKey;
    if (service == null || type == null || type.isEmpty || key == null || key.isEmpty || _generating) return;
    setState(() {
      _generating = true;
      _genError = null;
      _streamPreview = null;
      _streamFactsReady = false;
      _streamFallbackNote = null;
      _streamFellBack = false;
      _usedStream = false;
    });

    final stream = widget.streamService;
    if (stream != null) {
      String? fallbackReason;
      try {
        final outcome = await _consumeStream(stream: stream, service: service, type: type, key: key);
        if (!mounted) return;
        if (outcome != null) {
          setState(() {
            _snapshot = outcome.snapshot;
            _streamPreview = null;
            _generating = false;
            _genError = null;
            _usedStream = true;
            _streamFellBack = false;
            _streamFallbackNote = outcome.note;
            _streamFactsReady = false;
          });
          _showGeneratedSnack(outcome.snapshot);
          return;
        }
        fallbackReason = '流式连接提前结束（未收到 done 事件）';
      } catch (e) {
        fallbackReason = _streamErrorText(e);
      }
      if (!mounted) return;
      // 流式失败：丢弃半成品预览，回退旧 generate；旧快照在成功前保持不动。
      setState(() {
        _streamPreview = null;
        _streamFactsReady = false;
        _streamFellBack = true;
        _streamFallbackNote = '流式生成降级：$fallbackReason，已回退普通生成';
      });
    }

    try {
      final next = await service.generate(
        type: type,
        date: type == 'daily' ? key : null,
        period: type == 'daily' ? null : key,
        force: true,
      );
      if (!mounted) return;
      setState(() {
        _snapshot = next;
        _generating = false;
        _genError = null;
        _usedStream = false;
      });
      _showGeneratedSnack(next);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _generating = false;
        _genError = _describeError(e);
      });
    }
  }

  /// 消费 `/api/reports/generate-stream` 的 SSE 事件并实时更新预览。
  /// 正常收到 done 返回最终快照与降级说明；流提前结束（未 done）返回 null。
  Future<({ReportSnapshot snapshot, String? note})?> _consumeStream({
    required ReportStreamService stream,
    required ReportService service,
    required String type,
    required String key,
  }) async {
    final existing = _snapshot;
    final previewRaw = <String, dynamic>{
      'type': type,
      'period_key': key,
      'title': existing != null && existing.title.isNotEmpty ? existing.title : '${reportTypeLabel(type)} $key',
      'period_start': existing?.periodStart ?? '',
      'period_end': existing?.periodEnd ?? '',
      'timezone': existing?.timezone ?? 'Asia/Shanghai',
      if (existing != null && existing.version > 0) 'version': existing.version,
      'degraded': false,
      'llm_used': true,
      'facts': <String, dynamic>{},
      'sections': <Map<String, dynamic>>[],
    };
    final sections = <String, ReportSection>{};
    final sectionOrder = <String>[];
    ReportSnapshot? doneSnapshot;
    String? doneNote;
    var completed = false;
    ReportStreamException? streamError;

    try {
    await for (final ev in stream.streamGenerate(
      type: type,
      date: type == 'daily' ? key : null,
      period: type == 'daily' ? null : key,
      force: true,
    )) {
      if (!mounted) return null;
      // done 之后继续把流读到自然结束（不 break / 不提前 cancel，避免在 async* 的 yield 点挂起取消流程）；
      // 终止事件之后的任何事件/收尾异常都不再影响结果。
      if (completed) continue;
      if (ev.isFacts) {
        final facts = _rdMap(ev.data['facts']);
        if (facts != null) previewRaw['facts'] = facts;
        if (ev.data['key_numbers'] != null) previewRaw['key_numbers'] = ev.data['key_numbers'];
        if (ev.data['key_numbers_items'] is List) previewRaw['key_numbers_items'] = ev.data['key_numbers_items'];
        if (ev.data['anomalies_drilldowns'] is List) previewRaw['anomalies_drilldowns'] = ev.data['anomalies_drilldowns'];
        final rt = (ev.data['report_type'] ?? '').toString().trim();
        if (rt.isNotEmpty) previewRaw['type'] = rt;
        final pk = (ev.data['period_key'] ?? '').toString().trim();
        if (pk.isNotEmpty) previewRaw['period_key'] = pk;
        // facts 先到：先把已保存的关键数字渲染出来（正文此时可能还是空的）。
        setState(() {
          _streamFactsReady = true;
          _streamPreview = ReportSnapshot(Map<String, dynamic>.from(previewRaw));
        });
        continue;
      }
      if (ev.isDelta) {
        final text = (ev.data['text'] ?? ev.data['delta'] ?? ev.data['content'] ?? '').toString();
        if (text.isEmpty) continue;
        final secKeyRaw = (ev.data['section'] ?? '').toString().trim();
        final secKey = secKeyRaw.isEmpty ? 'overview' : secKeyRaw;
        final titleRaw = (ev.data['section_title'] ?? ev.data['title'] ?? '').toString().trim();
        final prev = sections[secKey];
        if (prev == null) {
          sectionOrder.add(secKey);
          sections[secKey] = ReportSection(
            key: secKey,
            title: titleRaw.isNotEmpty ? titleRaw : (kReportSectionTitles[secKey] ?? secKey),
            content: text,
          );
        } else {
          sections[secKey] = ReportSection(
            key: prev.key,
            title: titleRaw.isNotEmpty ? titleRaw : prev.title,
            content: '${prev.content}$text',
          );
        }
        final ordered = ReportSnapshot.orderedSections(<ReportSection>[for (final k in sectionOrder) sections[k]!]);
        previewRaw['sections'] = <Map<String, dynamic>>[
          for (final sec in ordered) <String, dynamic>{'key': sec.key, 'title': sec.title, 'content': sec.content},
        ];
        previewRaw['word_count'] = ordered.fold<int>(0, (a, sec) => a + sec.content.length);
        setState(() {
          _streamPreview = ReportSnapshot(Map<String, dynamic>.from(previewRaw));
        });
        continue;
      }
      if (ev.isDone) {
        final snapMap = _rdMap(ev.data['snapshot']);
        if (snapMap != null && snapMap.isNotEmpty) {
          doneSnapshot = ReportSnapshot.fromJson(Map<String, dynamic>.from(snapMap));
        } else {
          final repMap = _rdMap(ev.data['report']);
          if (repMap != null && repMap.isNotEmpty) {
            final merged = Map<String, dynamic>.from(repMap);
            merged.putIfAbsent('type', () => previewRaw['type']);
            merged.putIfAbsent('period_key', () => previewRaw['period_key']);
            merged['facts'] = merged['facts'] ?? previewRaw['facts'];
            final rawSections = merged['sections'];
            if (rawSections == null || (rawSections is List && rawSections.isEmpty)) {
              merged['sections'] = previewRaw['sections'];
            }
            final sid = ev.data['snapshot_id'];
            if (sid != null && merged['id'] == null) merged['id'] = sid;
            doneSnapshot = ReportSnapshot.fromJson(merged);
          }
        }
        final degraded = ev.data['degraded'] == true || ev.data['llm_used'] == false;
        final reason = (ev.data['degraded_reason'] ?? ev.data['degraded_message'] ?? '').toString().trim();
        if (degraded || reason.isNotEmpty) {
          doneNote = reason.isNotEmpty ? reason : 'AI 解读不可用，已返回模板报告';
        }
        completed = true;
        // 不 break：收到 done 后继续把流读到自然结束（循环开头的 completed 判断会忽略后续事件）。
        // 原因：在 flutter_test 的 FakeAsync 下，于 async* 生成器的 yield 点 cancel 订阅会让收尾流程挂起，
        // 永远等不到 onDone；让服务端正常关闭流即可。done 之后的收尾错误由下方 catch 中的 completed 判断忽略。
        continue;
      }
      if (ev.isError) {
        final m = (ev.data['message'] ?? ev.data['error'] ?? '流式生成返回错误').toString();
        streamError = ReportStreamException(m, code: ev.data['code']?.toString());
        // 不在此处直接 throw / break：那会取消对 async* 生成器的订阅，flutter_test 的 FakeAsync
        // 下该取消流程可能挂起。ReportStreamService 把 error 事件作为最后一个事件发出后正常结束流
        // （服务端发完 error 后也会立刻 end()），这里先记下错误，待流自然结束后在循环外抛出并回退旧 generate。
        continue;
      }
    }
    } catch (e) {
      // 已收到 done 之后的连接收尾异常（如服务端关闭时的读错误）不影响最终结果。
      if (!completed) {
        if (streamError != null) throw streamError;
        rethrow;
      }
    }
    if (!completed) {
      if (streamError != null) throw streamError;
      return null;
    }
    var next = doneSnapshot;
    if (next == null) {
      try {
        next = await service.getSnapshot(previewRaw['type'].toString(), previewRaw['period_key'].toString());
      } catch (_) {
        // done 未携带 snapshot 且刷新失败：用已累积的预览快照兜底展示，不让用户白等。
        next = ReportSnapshot(Map<String, dynamic>.from(previewRaw));
      }
    }
    if (doneNote == null && next.degraded) {
      doneNote = next.degradedMessage.isNotEmpty
          ? next.degradedMessage
          : (next.degradedReason != null
              ? 'AI 解读不可用（${reportDegradedReasonLabel(next.degradedReason)}），已返回模板报告'
              : 'AI 解读不可用，已返回模板报告');
    }
    return (snapshot: next, note: doneNote);
  }

  // ---------------------------------------------------------------------------
  // v1.8：下钻（查看明细）与追问（带 contextReportId 打开 AiChatPage）
  // ---------------------------------------------------------------------------

  void _openDrilldown(ReportDrilldownEntry entry) {
    final state = widget.state;
    if (state == null) return;
    // 现有 TrendsPage 仅支持 initialView；筛选条件通过路由 arguments 传给后续接入的
    // TrendsPage.initialFilter（见 docs/v18/patch-requests/vision-app.md），当前先落到账本趋势页。
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: RouteSettings(
          name: 'report_drilldown_${entry.route}',
          arguments: <String, dynamic>{'route': entry.route, 'filter': entry.filter, 'reportId': _snapshot?.id ?? ''},
        ),
        builder: (_) => TrendsPage(
          state: state,
          reportService: widget.service,
          initialView: TrendsView.finance,
        ),
      ),
    );
  }

  void _askAi({String? initialPrompt}) {
    final state = widget.state;
    if (state == null) return;
    final type = _type ?? '';
    final key = _periodKey ?? '';
    final prompt = (initialPrompt != null && initialPrompt.trim().isNotEmpty)
        ? initialPrompt.trim()
        : '请解读这份${reportTypeLabel(type)}（$key）的关键数字与异常，并给出可执行的建议。';
    final reportId = _snapshot?.id ?? '';
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AiChatPage(
          state: state,
          contextReportId: reportId.isNotEmpty ? reportId : null,
          initialQuery: prompt,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 流式生成期间展示实时预览（facts 先到 + delta 逐段追加）；完成后 _streamPreview 清空、展示最终快照。
    final s = _streamPreview ?? _snapshot;
    return Scaffold(
      appBar: AppBar(
        title: const Text('报告详情'),
        actions: [
          TextButton.icon(
            key: const Key('report-detail-generate'),
            onPressed: !_canGenerate || _generating ? null : _regenerate,
            icon: _generating
                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh, size: 18),
            label: Text(_generating ? '生成中…' : '生成新版本'),
          ),
        ],
      ),
      body: _buildBody(context, s),
    );
  }

  Widget _buildBody(BuildContext context, ReportSnapshot? s) {
    final cs = Theme.of(context).colorScheme;
    if (_loading && s == null) {
      return Center(
        key: const Key('report-detail-loading'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 10),
            Text('正在加载报告…', style: TextStyle(color: cs.onSurfaceVariant)),
          ],
        ),
      );
    }
    if (s == null) {
      return Center(
        key: const Key('report-detail-error'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 40, color: cs.error),
              const SizedBox(height: 8),
              Text('报告加载失败：${_loadError ?? '未找到报告'}', textAlign: TextAlign.center, style: TextStyle(color: cs.error, height: 1.45)),
              const SizedBox(height: 12),
              FilledButton.tonal(
                key: const Key('report-detail-retry'),
                onPressed: _load,
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    final small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.5);
    final sections = s.sections;
    final figures = reportHeadlineFigures(s);
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 28),
      children: [
        Card(
          key: const Key('report-detail-header'),
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(s.title, style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                Text('${reportTypeLabel(s.type)} · 周期 ${s.periodKey}', style: small),
                if (s.periodStart.isNotEmpty && s.periodEnd.isNotEmpty)
                  Text('统计区间 ${s.periodStart} ~ ${s.periodEnd} · ${s.timezone}', style: small),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _pill('第 ${s.version} 版'),
                    _pill(s.isCurrent ? '当前版本' : '历史版本', fg: s.isCurrent ? _kBlueFg : _kOrangeFg, bg: s.isCurrent ? _kBlueBg : _kOrangeBg),
                    if (s.degraded)
                      _pill('降级 · 模板报告', fg: _kOrangeFg, bg: _kOrangeBg)
                    else
                      _pill(s.llmUsed ? 'AI 解读' : '模板报告', fg: _kBlueFg, bg: _kBlueBg),
                    _pill('${s.wordCount}/${s.wordLimit > 0 ? s.wordLimit : '—'} 字'),
                    if (s.truncated) _pill('已截断', fg: _kOrangeFg, bg: _kOrangeBg),
                    if (_usedStream) _pill('流式生成', fg: _kBlueFg, bg: _kBlueBg),
                  ],
                ),
                if (s.createdAt.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('生成时间 ${formatReportTime(s.createdAt)}', style: small),
                  ),
                if (widget.state != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        key: const Key('report_ask_ai'),
                        onPressed: _generating ? null : () => _askAi(),
                        icon: const Icon(Icons.chat_bubble_outline, size: 16),
                        label: const Text('追问 AI'),
                      ),
                    ),
                  ),
                if (s.degraded && s.llmRejectedSentences > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '已剔除 ${s.llmRejectedSentences} 句数字被改写的解读，仅保留事实表数字与模板内容。',
                      style: const TextStyle(fontSize: 12, color: _kOrangeFg, height: 1.45),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (s.degraded) ...[
          const SizedBox(height: 10),
          _degradedBanner(context, s),
        ],
        if (s.truncated) ...[
          const SizedBox(height: 10),
          _truncatedBanner(context, s),
        ],
        if (_generating) ...[
          const SizedBox(height: 10),
          const LinearProgressIndicator(minHeight: 3),
          const SizedBox(height: 4),
          Text(
            '正在重新生成新版本（force 重算，旧版本保留可审计），请稍候…',
            key: const Key('report-detail-generating'),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          if (widget.streamService != null)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                _streamFellBack
                    ? '流式生成不可用，正在回退普通生成（旧版本保留可审计）…'
                    : (_streamFactsReady
                        ? '正在流式生成：关键数字已就绪${(_streamPreview?.sections.isNotEmpty ?? false) ? '，已追加 ${_streamPreview!.sections.length} 个章节，正文逐段追加中' : '，等待正文逐段返回'}…'
                        : '正在连接流式生成，等待关键数字…'),
                key: const Key('report-stream-status'),
                style: TextStyle(fontSize: 12, color: _streamFellBack ? _kOrangeFg : cs.primary, height: 1.4),
              ),
            ),
        ],
        if (_streamFallbackNote != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const Key('report-stream-degraded'),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: _kOrangeBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _kOrangeBorder),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(_streamFellBack ? Icons.swap_vert : Icons.warning_amber_rounded, size: 16, color: _kOrangeFg),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _streamFellBack ? '已降级 · $_streamFallbackNote' : '服务端降级提示：$_streamFallbackNote',
                    style: const TextStyle(fontSize: 12, height: 1.45, color: _kOrangeFg, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (_genError != null) ...[
          const SizedBox(height: 10),
          Text('生成失败：$_genError', key: const Key('report-detail-gen-error'), style: TextStyle(fontSize: 12.5, color: cs.error, height: 1.45)),
        ],
        if (figures.isNotEmpty) ...[
          const SizedBox(height: 10),
          _figuresCard(context, figures),
        ],
        _drilldownCard(context, s),
        const SizedBox(height: 12),
        for (final sec in sections) ...[
          _sectionCard(context, sec),
          const SizedBox(height: 10),
        ],
        if (sections.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Center(child: Text('该快照没有可展示的章节内容', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))),
          ),
        const SizedBox(height: 4),
        Text(
          '数字口径：按 ${s.timezone} 时区由 SQL 聚合当前成员数据，作为事实表传给模型；AI 只做解读与建议，不得改写数字。超限内容在句子边界截断并保留关键数字。',
          style: TextStyle(fontSize: 11.5, height: 1.5, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _drilldownRow(
    BuildContext context, {
    required String label,
    required String value,
    required Map<String, dynamic> filter,
    required Widget trailing,
    String? extraNote,
  }) {
    final cs = Theme.of(context).colorScheme;
    final summary = reportFilterSummary(filter);
    final head = value.isEmpty ? label : (label.isEmpty ? value : '$label：$value');
    final note = (extraNote ?? '').trim();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  head.isEmpty ? '异常项' : head,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurface, height: 1.4),
                ),
                if (summary.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text('筛选：$summary', style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.4)),
                  ),
                if (note.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(note, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.4)),
                  ),
              ],
            ),
          ),
          trailing,
        ],
      ),
    );
  }

  /// v1.8：key_numbers / anomalies 带 transactions 下钻时展示「查看明细」；每个异常项都有「追问」。
  Widget _drilldownCard(BuildContext context, ReportSnapshot s) {
    final drilldowns = reportDrilldownEntries(s);
    final anomalies = reportAnomalyEntries(s);
    final keyItems = _rdKeyNumberItems(s);
    if (drilldowns.isEmpty && anomalies.isEmpty && keyItems.isEmpty) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final keyNumberRows = drilldowns.where((e) => !e.isAnomaly).toList(growable: false);

    Widget drillButton(ReportDrilldownEntry e) {
      return TextButton(
        key: ValueKey('report_drilldown_${e.index}'),
        onPressed: widget.state == null ? null : () => _openDrilldown(e),
        style: TextButton.styleFrom(visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 8)),
        child: const Text('查看明细'),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Card(
        key: const Key('report-drilldown-card'),
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.account_tree_outlined, size: 18, color: cs.primary),
                  const SizedBox(width: 6),
                  Expanded(child: Text('数字明细与异常追问', style: Theme.of(context).textTheme.titleSmall)),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '「查看明细」打开账本趋势页核对原始流水；「追问」让 AI 结合本报告上下文解读。',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.45),
              ),
              const SizedBox(height: 4),
              // facts.key_numbers_items 的全部数字都展示（流式 facts 先到时即为「关键数字」）；
              // 仅带 transactions 下钻的条目附加「查看明细」按钮。
              for (var j = 0; j < keyItems.length; j++)
                Builder(builder: (context) {
                  final item = keyItems[j];
                  final label = (item['label'] ?? item['name'] ?? item['title'] ?? '').toString().trim();
                  final value = (item['value'] ?? item['display'] ?? '').toString().trim();
                  ReportDrilldownEntry? entry;
                  for (final e in keyNumberRows) {
                    if (e.itemIndex == j) {
                      entry = e;
                      break;
                    }
                  }
                  return _drilldownRow(
                    context,
                    label: label,
                    value: value,
                    filter: entry?.filter ?? const <String, dynamic>{},
                    trailing: entry == null ? const SizedBox.shrink() : drillButton(entry),
                  );
                }),
              for (final a in anomalies)
                _drilldownRow(
                  context,
                  label: a.label,
                  value: '',
                  filter: a.filter,
                  extraNote: a.route.isNotEmpty && a.route != 'transactions'
                      ? (a.route == 'budgets' ? '预算明细（暂无可跳转页面，可直接追问）' : '')
                      : null,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (a.drilldown != null) drillButton(a.drilldown!),
                      TextButton(
                        key: ValueKey('report_anomaly_ask_${a.index}'),
                        onPressed: widget.state == null
                            ? null
                            : () => _askAi(
                                  initialPrompt: '请解读这个异常项：${a.label}'
                                      '${reportFilterSummary(a.filter).isNotEmpty ? '（${reportFilterSummary(a.filter)}）' : ''}',
                                ),
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 8)),
                        child: const Text('追问'),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _degradedBanner(BuildContext context, ReportSnapshot s) {
    final message = s.degradedMessage.isNotEmpty
        ? s.degradedMessage
        : 'AI 解读不可用（${reportDegradedReasonLabel(s.degradedReason)}），已返回由数据库事实表生成的模板报告，未编造任何数据。';
    return Container(
      key: const Key('report-degraded-banner'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _kOrangeBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _kOrangeBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.warning_amber_rounded, size: 20, color: _kOrangeFg),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('降级提示 · 当前为模板化报告', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _kOrangeFg)),
                const SizedBox(height: 2),
                Text(message, style: const TextStyle(fontSize: 12.5, height: 1.45, color: _kOrangeFg)),
                if (s.degradedReason != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text('原因：${reportDegradedReasonLabel(s.degradedReason)}', style: const TextStyle(fontSize: 11.5, color: _kOrangeFg, height: 1.4)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _truncatedBanner(BuildContext context, ReportSnapshot s) {
    final names = s.truncatedSections.map((k) => kReportSectionTitles[k] ?? k).join('、');
    return Container(
      key: const Key('report-truncated-banner'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _kBlueBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF9CC1FF)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.content_cut, size: 18, color: _kBlueFg),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '内容已达 ${s.wordLimit} 字上限，超限部分已在句子边界截断，关键数字已保留。${names.isNotEmpty ? '被截断章节：$names' : ''}',
              style: const TextStyle(fontSize: 12.5, height: 1.45, color: _kBlueFg),
            ),
          ),
        ],
      ),
    );
  }

  Widget _figuresCard(BuildContext context, List<ReportFigure> figures) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('report-figures-card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.fact_check_outlined, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(child: Text('结构化数字（来自数据库事实表）', style: Theme.of(context).textTheme.titleSmall)),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 14,
              runSpacing: 10,
              children: [
                for (final fig in figures)
                  SizedBox(
                    width: 92,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(fig.label, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
                        const SizedBox(height: 2),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            fig.value,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: fig.emphasize ? cs.primary : cs.onSurface,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  IconData _sectionIcon(String key) {
    switch (key) {
      case 'overview':
        return Icons.summarize_outlined;
      case 'key_numbers':
        return Icons.pin_outlined;
      case 'trends':
        return Icons.show_chart;
      case 'risks':
        return Icons.warning_amber_rounded;
      case 'suggestions':
        return Icons.task_alt;
      case 'limitations':
        return Icons.info_outline;
      default:
        return Icons.article_outlined;
    }
  }

  Widget _sectionCard(BuildContext context, ReportSection sec) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: ValueKey('report-section-${sec.key}'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(_sectionIcon(sec.key), size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(child: Text(sec.title, style: Theme.of(context).textTheme.titleMedium)),
              ],
            ),
            const SizedBox(height: 8),
            Text(sec.content, style: TextStyle(fontSize: 14, height: 1.65, color: cs.onSurface)),
          ],
        ),
      ),
    );
  }
}
