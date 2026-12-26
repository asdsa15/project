// 健康数据页（LifeOS v1.6 · C 手环/健康接入）。
//
// 独立页面：不依赖路由，不修改 main.dart / profile_page.dart / trends_page.dart；
// 挂载方式（由 lead 后续接路由）：
//   Navigator.push(context, MaterialPageRoute(builder: (_) => HealthPage(state: state)));
// 也可单独构造：HealthPage(service: HealthService(LifeOsApiClient(baseUrl: ..., apiKey: ...)))。
//
// 页面结构：
//  1) 最新数据三张卡：步数 / 静息心率 / 睡眠（评分 + 时长）；缺失指标显示「暂无数据」，不显示 0；
//  2) 来源与更新时间（source_label / source_device / updated_at）；
//  3) 三个入口：导入 CSV（文本粘贴，pubspec 无 file_picker，不新增依赖）、截图识图（image_picker
//     已有依赖；识图只提取不落库 → 弹出确认表单 → 用户点保存才以 source=screenshot_ai 落库）、
//     手动补录（source=manual）；
//  4) 近 7 天趋势（CustomPaint 柱状图，可切换步数/静息心率/睡眠评分/睡眠时长；缺失日留空显示「—」）。

import 'package:flutter/material.dart';

import 'medication_page.dart';

import 'package:image_picker/image_picker.dart';

import '../services/app_state.dart';
import '../services/health_service.dart';
import '../widgets/health/health_metric_card.dart';
import '../widgets/health/health_trend_chart.dart';

class HealthPage extends StatefulWidget {
  /// 现有 AppState（仅用于读取 `state.client` 的 baseUrl + apiKey）。与 [service] 二选一。
  final AppState? state;

  /// 直接注入健康服务（优先于 [state]）；测试可传 Fake HealthService。
  final HealthService? service;

  /// 截图选择器；默认用 image_picker 从相册选择。测试可注入假实现。
  final HealthImagePicker? imagePicker;

  /// 当前时间来源；默认 DateTime.now。测试可固定日期。
  final DateTime Function()? now;

  const HealthPage({
    super.key,
    this.state,
    this.service,
    this.imagePicker,
    this.now,
  });

  @override
  State<HealthPage> createState() => _HealthPageState();
}

class _HealthPageState extends State<HealthPage> {
  HealthService? _service;
  List<HealthTrendSlot> _slots = const [];
  HealthDay? _latest;
  bool _llmConfigured = false;
  bool _loading = true;
  bool _loadedOnce = false;
  String? _error;
  bool _recognizing = false;

  @override
  void initState() {
    super.initState();
    _resolveService();
    // _loading 初始即为 true，_load 内不会在 initState 里重复 setState。
    _load();
  }

  void _resolveService() {
    _service =
        widget.service ??
        (widget.state != null ? HealthService(widget.state!.client) : null);
  }

  DateTime _now() => widget.now?.call() ?? DateTime.now();

  Future<void> _load() async {
    // 从 AppState 取服务时每次刷新都重新读取（服务器地址/密钥可能在设置里改过）。
    if (widget.service == null && widget.state != null) _resolveService();
    final svc = _service;
    if (svc == null) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadedOnce = true;
        _error = '未配置服务器：请传入 HealthService，或通过 state 使用当前登录配置';
      });
      return;
    }
    if (!_loading && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final results = await Future.wait<Object?>([
        svc.fetchDaily(days: 7),
        svc.fetchLatest(),
      ]);
      if (!mounted) return;
      final daily = results[0] as HealthDailyResult;
      final latest = results[1] as HealthDay?;
      setState(() {
        _latest = latest;
        _llmConfigured = daily.llmConfigured;
        _slots = buildHealthTrendSlots(days: daily.days, today: _now());
        _loading = false;
        _loadedOnce = true;
        _error = null;
      });
    } on HealthServiceException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
        _loadedOnce = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '加载健康数据失败：$e';
        _loading = false;
        _loadedOnce = true;
      });
    }
  }

  void _snack(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message), action: action));
  }

  // ---------------------------------------------------------------------------
  // 入口：CSV 导入 / 截图识图 / 手动补录
  // ---------------------------------------------------------------------------

  Future<void> _openImportDialog() async {
    final svc = _service;
    if (svc == null) {
      _snack('未配置服务器，无法导入 CSV');
      return;
    }
    final summary = await showDialog<HealthImportSummary>(
      context: context,
      builder: (_) => _ImportDialog(service: svc),
    );
    if (summary == null || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _ImportResultDialog(summary: summary),
    );
    if (!mounted) return;
    await _load();
  }

  Future<void> _openRecordDialog({
    String source = 'manual',
    HealthRecognizeResult? recognized,
  }) async {
    final svc = _service;
    if (svc == null) {
      _snack('未配置服务器，无法保存');
      return;
    }
    final result = await showDialog<HealthSaveResult>(
      context: context,
      builder: (_) => _RecordDialog(
        service: svc,
        now: _now(),
        source: source,
        recognized: recognized,
      ),
    );
    if (result == null || !mounted) return;
    _snack(result.message);
    await _load();
  }

  Future<HealthPickedImage?> _pickFromGallery() async {
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选择截图'),
              onTap: () => Navigator.pop(sheetCtx, ImageSource.gallery),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('拍照识别'),
              onTap: () => Navigator.pop(sheetCtx, ImageSource.camera),
            ),
          ],
        ),
      ),
    );
    if (source == null) return null;
    final picker = ImagePicker();
    final file = await picker.pickImage(
      source: source,
      maxWidth: 1600,
      maxHeight: 1600,
      imageQuality: 88,
    );
    if (file == null) return null;
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw StateError('图片为空');
    final name = file.name.toLowerCase();
    final mime = name.endsWith('.png')
        ? 'image/png'
        : (name.endsWith('.webp') ? 'image/webp' : 'image/jpeg');
    return HealthPickedImage(bytes, mime);
  }

  Future<void> _recognizeFromScreenshot() async {
    final svc = _service;
    if (svc == null) {
      _snack('未配置服务器，无法识图');
      return;
    }
    HealthPickedImage? picked;
    try {
      picked = await (widget.imagePicker ?? _pickFromGallery)();
    } catch (e) {
      _snack('选择图片失败：$e');
      return;
    }
    if (picked == null || !mounted) return;
    setState(() => _recognizing = true);
    try {
      final result = await svc.recognizeImage(picked.bytes, mime: picked.mime);
      if (!mounted) return;
      setState(() => _recognizing = false);
      // 识图只提取不落库：弹确认表单，用户点保存才以 screenshot_ai 写入。
      await _openRecordDialog(source: 'screenshot_ai', recognized: result);
    } on HealthServiceException catch (e) {
      if (!mounted) return;
      setState(() => _recognizing = false);
      if (e.isLlmNotConfigured ||
          e.code.startsWith('client_boundary_blocked_')) {
        _snack(
          e.message,
          action: SnackBarAction(
            label: '手动补录',
            onPressed: () => _openRecordDialog(source: 'manual'),
          ),
        );
      } else {
        _snack('识图失败：${e.message}');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _recognizing = false);
      _snack('识图失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // 视图
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('健康数据'),
        actions: [
          if (widget.state != null)
            IconButton(
              tooltip: '服药打卡',
              icon: const Icon(Icons.medication_outlined, size: 21),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => MedicationPage(state: widget.state!),
                ),
              ),
            ),
          IconButton(
            key: const Key('health-refresh'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
          children: _buildBody(context, cs),
        ),
      ),
    );
  }

  List<Widget> _buildBody(BuildContext context, ColorScheme cs) {
    if (!_loadedOnce && _loading) {
      return const [
        Padding(
          padding: EdgeInsets.symmetric(vertical: 72),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(),
                SizedBox(height: 14),
                Text('正在加载健康数据…', style: TextStyle(fontSize: 13)),
              ],
            ),
          ),
        ),
      ];
    }

    final children = <Widget>[];
    if (_loading) {
      children.add(
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: LinearProgressIndicator(minHeight: 2),
        ),
      );
    }
    if (_error != null) children.add(_errorBanner(cs));
    children.add(_latestHeader(context));

    final latest = _latest;
    final int? steps = latest?.steps;
    final int? hr = latest?.restingHr;
    final int? score = latest?.sleepScore;
    final int? sleepMinutes = latest?.sleepMinutes;

    children.add(
      IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: HealthMetricCard(
                key: const Key('health-card-steps'),
                title: '步数',
                icon: Icons.directions_walk_rounded,
                value: steps == null ? null : formatStepsValue(steps),
                unit: '步',
                accent: const Color(0xFF2B8CE6),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: HealthMetricCard(
                key: const Key('health-card-hr'),
                title: '静息心率',
                icon: Icons.favorite_rounded,
                value: hr == null ? null : formatHeartRateValue(hr),
                unit: '次/分',
                accent: const Color(0xFFE5534B),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: HealthMetricCard(
                key: const Key('health-card-sleep'),
                title: '睡眠',
                icon: Icons.bedtime_rounded,
                value: score == null ? null : formatSleepScoreValue(score),
                unit: '分',
                secondaryLabel: '时长',
                secondaryValue: sleepMinutes == null
                    ? null
                    : formatSleepMinutes(sleepMinutes),
                accent: const Color(0xFF7C5CE6),
              ),
            ),
          ],
        ),
      ),
    );
    children.add(const SizedBox(height: 10));
    children.add(_sourceLine(latest, cs));
    children.add(const SizedBox(height: 12));
    children.add(_actionRow());
    children.add(const SizedBox(height: 14));
    children.add(_trendCard(context));
    children.add(const SizedBox(height: 12));
    children.add(_footnote(cs));
    return children;
  }

  Widget _errorBanner(ColorScheme cs) {
    return Container(
      key: const Key('health-error'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: cs.errorContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 18, color: cs.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _error!,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: cs.onErrorContainer,
              ),
            ),
          ),
          TextButton(
            key: const Key('health-retry'),
            onPressed: _loading ? null : _load,
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }

  Widget _latestHeader(BuildContext context) {
    final theme = Theme.of(context);
    final latest = _latest;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 2, 2, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              latest == null ? '最新健康数据' : '最新健康数据 · ${latest.date}',
              style: theme.textTheme.titleMedium,
            ),
          ),
          Text(
            _loading ? '同步中…' : (_error == null ? '已同步' : '同步失败'),
            style: TextStyle(
              fontSize: 11.5,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _sourceLine(HealthDay? latest, ColorScheme cs) {
    final style = TextStyle(
      fontSize: 12,
      height: 1.45,
      color: cs.onSurfaceVariant,
    );
    if (latest == null) {
      return Row(
        children: [
          Icon(Icons.source_outlined, size: 14, color: cs.onSurfaceVariant),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              '来源：暂无数据',
              key: const Key('health-source-line'),
              style: style,
            ),
          ),
        ],
      );
    }
    final buf = StringBuffer(
      '来源：${latest.sourceLabel.isEmpty ? latest.source : latest.sourceLabel}',
    );
    if (latest.sourceDevice != null) buf.write(' · ${latest.sourceDevice}');
    final updatedRaw = latest.updatedAt.isNotEmpty
        ? latest.updatedAt
        : latest.recordedAt;
    buf.write(' · 更新于 ${formatHealthDateTime(updatedRaw)}');
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(
            Icons.source_outlined,
            size: 14,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            buf.toString(),
            key: const Key('health-source-line'),
            style: style,
          ),
        ),
      ],
    );
  }

  Widget _actionRow() {
    final busy = _recognizing;
    final outlined = OutlinedButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      minimumSize: const Size(0, 36),
    );
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        OutlinedButton.icon(
          key: const Key('health-import-csv'),
          style: outlined,
          onPressed: busy ? null : _openImportDialog,
          icon: const Icon(Icons.file_upload_outlined, size: 17),
          label: const Text('导入 CSV'),
        ),
        OutlinedButton.icon(
          key: const Key('health-recognize'),
          style: outlined,
          onPressed: busy ? null : _recognizeFromScreenshot,
          icon: _recognizing
              ? const SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.document_scanner_outlined, size: 17),
          label: Text(_recognizing ? '识别中…' : '截图识图'),
        ),
        FilledButton.icon(
          key: const Key('health-manual-add'),
          style: FilledButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            minimumSize: const Size(0, 36),
          ),
          onPressed: busy ? null : () => _openRecordDialog(source: 'manual'),
          icon: const Icon(Icons.edit_note_rounded, size: 18),
          label: const Text('手动补录'),
        ),
      ],
    );
  }

  Widget _trendCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final slots = _slots.isNotEmpty
        ? _slots
        : buildHealthTrendSlots(days: const [], today: _now());
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
        child: HealthTrendChart(slots: slots),
      ),
    );
  }

  Widget _footnote(ColorScheme cs) {
    final llmHint = _loadedOnce && _error == null && !_llmConfigured
        ? ' 服务端未配置大模型，截图识图暂不可用，可改用 CSV 导入或手动补录。'
        : '';
    return Text(
      '数据来源：CSV 导入（华为运动健康导出的文件）、截图识图、手动补录。'
      '同一天多来源冲突时按「华为运动健康 SDK > 健康平台 > CSV 导入 > 截图识图 > 自动采集 > 手动补录」保留；'
      '未接入华为 Health Kit SDK，不会自动从手环同步。$llmHint',
      style: TextStyle(fontSize: 11.5, height: 1.5, color: cs.onSurfaceVariant),
    );
  }
}

// ---------------------------------------------------------------------------
// 手动补录 / 识图确认表单
// ---------------------------------------------------------------------------

class _RecordDialog extends StatefulWidget {
  const _RecordDialog({
    required this.service,
    required this.now,
    required this.source,
    this.recognized,
  });

  final HealthService service;
  final DateTime now;

  /// 'manual' | 'screenshot_ai'
  final String source;
  final HealthRecognizeResult? recognized;

  @override
  State<_RecordDialog> createState() => _RecordDialogState();
}

class _RecordDialogState extends State<_RecordDialog> {
  late final TextEditingController _date;
  late final TextEditingController _steps;
  late final TextEditingController _hr;
  late final TextEditingController _score;
  late final TextEditingController _sleep;
  String? _error;
  bool _saving = false;

  bool get _isRecognized => widget.source == 'screenshot_ai';

  @override
  void initState() {
    super.initState();
    final f = widget.recognized?.fields;
    _date = TextEditingController(text: f?.date ?? formatYmd(widget.now));
    _steps = TextEditingController(text: f?.steps?.toString() ?? '');
    _hr = TextEditingController(text: f?.restingHr?.toString() ?? '');
    _score = TextEditingController(text: f?.sleepScore?.toString() ?? '');
    _sleep = TextEditingController(text: f?.sleepMinutes?.toString() ?? '');
  }

  @override
  void dispose() {
    _date.dispose();
    _steps.dispose();
    _hr.dispose();
    _score.dispose();
    _sleep.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final date = normalizeHealthDateInput(_date.text);
    final errors = <String>[];
    if (date == null) errors.add('日期格式不正确，请填写如 2026-12-20 的有效日期');

    int? readInt(TextEditingController c, String label, int min, int max) {
      final raw = c.text
          .trim()
          .replaceAll(',', '')
          .replaceAll('，', '')
          .replaceAll(' ', '');
      if (raw.isEmpty) return null;
      final v = int.tryParse(raw);
      if (v == null) {
        errors.add('$label需为整数');
        return null;
      }
      if (v < min || v > max) {
        errors.add('$label需在 $min–$max 之间');
        return null;
      }
      return v;
    }

    final steps = readInt(_steps, '步数', 0, 200000);
    final hr = readInt(_hr, '静息心率', 20, 250);
    final score = readInt(_score, '睡眠评分', 0, 100);
    final sleep = readInt(_sleep, '睡眠时长（分钟）', 0, 1440);
    if (errors.isEmpty &&
        steps == null &&
        hr == null &&
        score == null &&
        sleep == null) {
      errors.add('至少填写一项健康指标（留空表示未记录，不会按 0 保存）');
    }
    if (errors.isNotEmpty) {
      setState(() => _error = errors.join('；'));
      return;
    }

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final result = await widget.service.saveRecord(
        date: date!,
        steps: steps,
        restingHr: hr,
        sleepScore: score,
        sleepMinutes: sleep,
        source: widget.source,
      );
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } on HealthServiceException catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final warnings = widget.recognized?.warnings ?? const <String>[];
    return AlertDialog(
      title: Text(_isRecognized ? '确认识图结果' : '手动补录'),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _isRecognized
                    ? '来源：截图识图（优先于手动补录，低于 CSV 与设备同步）。识别结果仅供参考，请核对后保存。'
                    : '来源：手动补录（优先级最低：不会覆盖已有更高优先级来源的数据，只补充缺失字段）。',
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (warnings.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: cs.tertiaryContainer.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    warnings.join('\n'),
                    key: const Key('health-record-warnings'),
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.45,
                      color: cs.onTertiaryContainer,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                key: const Key('health-record-date'),
                controller: _date,
                keyboardType: TextInputType.datetime,
                decoration: const InputDecoration(
                  labelText: '日期（睡眠记在醒来日）',
                  helperText: '格式 YYYY-MM-DD，例如 2026-12-20',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('health-record-steps'),
                controller: _steps,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '步数',
                  hintText: '留空 = 未记录',
                  suffixText: '步',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('health-record-hr'),
                controller: _hr,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '静息心率（20–250）',
                  hintText: '留空 = 未记录',
                  suffixText: '次/分',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('health-record-score'),
                controller: _score,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '睡眠评分（0–100）',
                  hintText: '留空 = 未记录',
                  suffixText: '分',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('health-record-sleep'),
                controller: _sleep,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '睡眠时长（分钟）',
                  hintText: '留空 = 未记录',
                  helperText: '例如 445 = 7 小时 25 分；留空的字段不会按 0 保存',
                  suffixText: '分钟',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  key: const Key('health-record-error'),
                  style: TextStyle(fontSize: 12, height: 1.4, color: cs.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('health-record-cancel'),
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('health-record-save'),
          onPressed: _saving ? null : _submit,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// CSV 导入（文本粘贴）
// ---------------------------------------------------------------------------

class _ImportDialog extends StatefulWidget {
  const _ImportDialog({required this.service});

  final HealthService service;

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  final TextEditingController _csv = TextEditingController();
  final TextEditingController _device = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _csv.dispose();
    _device.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final csv = _csv.text;
    if (csv.replaceAll('\uFEFF', '').trim().isEmpty) {
      setState(() => _error = '请先粘贴 CSV 内容');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final device = _device.text.trim();
      final summary = await widget.service.importCsv(
        csv,
        device: device.isEmpty ? null : device,
      );
      if (!mounted) return;
      Navigator.of(context).pop(summary);
    } on HealthServiceException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '导入失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('导入 CSV'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '把华为运动健康导出的 CSV（或通用表格，逗号/制表符/分号分隔）粘贴到下面。'
                '支持中英文列名：日期、步数、静息心率、睡眠评分、睡眠时长（分钟 / 小时 / 7小时25分）、设备、更新时间；'
                '带 BOM、多种日期格式均可识别。点击「开始导入」后由服务端按来源优先级写入，并返回统计与跳过原因。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('health-import-csv-input'),
                controller: _csv,
                minLines: 6,
                maxLines: 10,
                style: const TextStyle(
                  fontSize: 12.5,
                  height: 1.4,
                  fontFamily: 'monospace',
                ),
                decoration: const InputDecoration(
                  hintText: '日期,步数,静息心率,睡眠评分,睡眠时长\n2026-12-18,8532,61,88,445',
                  hintStyle: TextStyle(fontSize: 12),
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('health-import-device'),
                controller: _device,
                decoration: const InputDecoration(
                  labelText: '设备 / 文件名（可选）',
                  hintText: '例如：华为手环 9 / band9.csv',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  key: const Key('health-import-error'),
                  style: TextStyle(fontSize: 12, height: 1.4, color: cs.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('health-import-cancel'),
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('health-import-submit'),
          onPressed: _busy ? null : _submit,
          child: Text(_busy ? '导入中…' : '开始导入'),
        ),
      ],
    );
  }
}

class _ImportResultDialog extends StatelessWidget {
  const _ImportResultDialog({required this.summary});

  final HealthImportSummary summary;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final skipped = summary.skippedRows;
    return AlertDialog(
      title: const Text('导入完成'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                summary.summaryLine,
                key: const Key('health-import-stats'),
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  height: 1.45,
                ),
              ),
              if (summary.dates.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '涉及日期：${summary.dates.join('、')}',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.45,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              if (skipped.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  '跳过原因（${skipped.length} 条）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                for (final r in skipped)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '第 ${r.row} 行${r.date == null ? '' : '（${r.date}）'}：${r.reason}',
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        FilledButton(
          key: const Key('health-import-done'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('知道了'),
        ),
      ],
    );
  }
}
