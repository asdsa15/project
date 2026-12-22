// 足迹 F4 年度回顾短片页（v2.3）：
//
// 流程：选成员范围（全家 / 我 / 指定成员）与年份 → 勾选素材（照片 / 备注 / 回忆）
// → 实时生成分镜预览（年度概览 / 城市卡片 / 里程与停留 / 照片与回忆）→ 自动播放预览
// → 导出 / 取消并清理临时文件；低性能可选低清分镜或改用既有长图。
//
// 导出能力边界（按方案 §14 如实标注）：项目没有视频编码器，导出为
// 「分镜帧序列（PNG）+ storyboard.json」，不是 MP4；界面与保存路径均明示格式。
// 导出目录建立临时作业目录，取消 / 关闭 / 切换选择时自动清理；保存后复制到文档目录
// 并删除临时目录。

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../data/china_region_tree.dart';
import '../services/annual_film_exporter.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/travel_film.dart';
import '../utils/trip_scope.dart';
import '../widgets/common/common.dart';
import '../widgets/travel_city_marks.dart';
import '../widgets/travel_share_card.dart';

/// 保存 / 丢弃导出结果的回调（测试可注入；默认走真实文档目录与临时目录清理）。
typedef AnnualFilmSaveHandler = Future<String> Function(AnnualFilmExportResult result);
typedef AnnualFilmDiscardHandler = Future<void> Function(AnnualFilmExportResult? result);

/// 默认 34 省简称（与足迹页统计口径一致：底图省份树）。
List<String> _knownShortNames() => List<String>.unmodifiable(
      ChinaRegionTree.instance.provinces.map((p) => regionShortName(p.name)),
    );

class TravelAnnualReviewPage extends StatefulWidget {
  const TravelAnnualReviewPage({
    super.key,
    required this.state,
    this.exporter,
    this.tempRoot,
    this.documentsDir,
    this.frameRenderer,
    this.saveExport,
    this.discardExport,
    this.initialSelection,
    this.knownProvinceShortNames,
    this.now,
    this.autoPlay = false,
  });

  final AppState state;

  /// 测试可注入的导出器；默认 [AnnualFilmStoryboardExporter]。
  final AnnualFilmExporter? exporter;

  /// 测试可注入的临时根目录 / 文档目录（不传用系统目录）。
  final Directory? tempRoot;
  final Directory? documentsDir;

  /// 测试可注入的帧渲染函数（不传用 dart:ui 默认渲染）。
  final AnnualFilmFrameRenderer? frameRenderer;

  /// 测试可注入的保存 / 丢弃回调（不传用真实文档目录与临时目录清理）。
  final AnnualFilmSaveHandler? saveExport;
  final AnnualFilmDiscardHandler? discardExport;

  final AnnualFilmSelection? initialSelection;
  final List<String>? knownProvinceShortNames;
  final DateTime? now;

  /// 进入后是否自动播放预览（测试默认关闭；页面内可随时播放 / 暂停）。
  final bool autoPlay;

  @override
  State<TravelAnnualReviewPage> createState() => _TravelAnnualReviewPageState();
}

class _TravelAnnualReviewPageState extends State<TravelAnnualReviewPage> {
  late AnnualFilmSelection _selection;
  final Set<String> _pickedMembers = <String>{};
  int _slideIndex = 0;
  bool _playing = false;
  Timer? _playTimer;
  AnnualFilmExporter? _exporterOverride;
  AnnualFilmExportResult? _job;
  bool _exporting = false;
  bool _saving = false;
  String _error = '';
  String _savedPath = '';

  AnnualFilmExporter get _exporter => _exporterOverride ?? widget.exporter ?? defaultAnnualFilmExporter();

  @override
  void initState() {
    super.initState();
    final initial = widget.initialSelection ?? const AnnualFilmSelection();
    _selection = initial;
    _pickedMembers.addAll(initial.memberIds);
    if (widget.autoPlay) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _startPlay();
      });
    }
  }

  @override
  void dispose() {
    _stopPlay();
    _discardJobSync();
    super.dispose();
  }

  void _discardJobSync() {
    final job = _job;
    _job = null;
    if (job == null) return;
    // 关闭 / 取消：立即异步删除临时作业目录（不阻塞 pop）。
    unawaited(_discard(job));
  }

  Future<void> _discard(AnnualFilmExportResult? job) async {
    if (job == null) return;
    final handler = widget.discardExport;
    if (handler != null) {
      await handler(job);
    } else {
      await discardAnnualFilmExport(job);
    }
  }

  Future<void> _invalidateJob() async {
    final job = _job;
    if (job == null) return;
    _job = null;
    await _discard(job);
  }

  void _updateSelection(AnnualFilmSelection next) {
    unawaited(_invalidateJob());
    _stopPlay();
    setState(() {
      _selection = next;
      _slideIndex = 0;
      _error = '';
      _savedPath = '';
      _job = null;
    });
  }

  // ---------------------------------------------------------------------------
  // 选中数据（与地图 / 统计同一可见集合）
  // ---------------------------------------------------------------------------

  List<String> get _known => widget.knownProvinceShortNames ?? _knownShortNames();

  TripScopeResult _scope() {
    final state = widget.state;
    return deriveTripScope(TripScopeFilter(
      trips: state.trips,
      participants: state.tripParticipants,
      memories: state.tripMemories,
      members: state.familyMembers,
      currentMemberId: state.currentMember?['id']?.toString(),
      view: _selection.view,
      memberIds: _selection.memberIds,
      year: _selection.year,
      today: widget.now ?? DateTime.now(),
    ));
  }

  List<Map<String, dynamic>> _visibleMemories(TripScopeResult scope) {
    final ids = <String>{for (final t in scope.trips) tripRowId(t)};
    return <Map<String, dynamic>>[
      for (final m in widget.state.tripMemories)
        if (ids.contains((m['trip_id'] ?? '').toString())) m,
    ];
  }

  AnnualFilm _film(TripScopeResult scope) {
    final trips = scope.occurredTrips;
    final labels = <String>[];
    if (_selection.view == kTripScopeAll) {
      labels.add('全家');
    } else if (_selection.view == kTripScopeMine) {
      labels.add('我');
    } else {
      final nameById = <String, String>{
        for (final m in widget.state.familyMembers) (m['id'] ?? '').toString().trim(): memberDisplayName(m),
      };
      for (final id in _selection.memberIds) {
        final n = nameById[id];
        if (n != null && n.isNotEmpty) labels.add(n);
      }
      if (labels.isEmpty) labels.add('选的成员');
    }
    return buildAnnualFilm(
      trips: trips,
      memories: _visibleMemories(scope),
      knownProvinceShortNames: _known,
      selection: _selection,
      now: widget.now ?? DateTime.now(),
      scopeLabel: labels.join('、'),
    );
  }

  List<int> _availableYears(TripScopeResult scope) {
    final years = <int>{...scope.availableYears};
    final nowYear = (widget.now ?? DateTime.now()).year;
    if (years.isEmpty) years.add(nowYear);
    return years.toList()..sort((a, b) => b.compareTo(a));
  }

  // ---------------------------------------------------------------------------
  // 自动播放
  // ---------------------------------------------------------------------------

  void _stopPlay() {
    _playTimer?.cancel();
    _playTimer = null;
  }

  void _startPlay([AnnualFilm? film]) {
    final f = film ?? _film(_scope());
    if (f.slides.isEmpty) return;
    _stopPlay();
    setState(() {
      _playing = true;
      if (_slideIndex >= f.slides.length) _slideIndex = 0;
    });
    _scheduleNext(f);
  }

  void _scheduleNext(AnnualFilm film) {
    _playTimer?.cancel();
    if (!_playing) return;
    final idx = _slideIndex.clamp(0, film.slides.length - 1);
    final ms = film.slides[idx].durationMs;
    _playTimer = Timer(Duration(milliseconds: ms), () {
      if (!mounted || !_playing) return;
      if (_slideIndex >= film.slides.length - 1) {
        setState(() => _playing = false);
        return;
      }
      setState(() => _slideIndex += 1);
      _scheduleNext(film);
    });
  }

  void _togglePlay(AnnualFilm film) {
    if (_playing) {
      _stopPlay();
      setState(() => _playing = false);
    } else {
      _startPlay(film);
    }
  }

  // ---------------------------------------------------------------------------
  // 导出 / 保存 / 取消
  // ---------------------------------------------------------------------------

  Future<void> _export(AnnualFilm film) async {
    if (_exporting) return;
    await _invalidateJob();
    setState(() {
      _exporting = true;
      _error = '';
      _savedPath = '';
    });
    try {
      final exporter = _exporter;
      final result = await exporter.export(
        film,
        quality: _selection.quality,
        rootDir: widget.tempRoot,
        renderer: widget.frameRenderer,
      );
      if (!mounted) {
        await _discard(result);
        return;
      }
      setState(() {
        _job = result;
        _exporting = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _exporting = false;
        _error = '导出失败：$e';
      });
    }
  }

  Future<void> _save() async {
    final job = _job;
    if (job == null || _saving) return;
    setState(() {
      _saving = true;
      _error = '';
    });
    try {
      final saver = widget.saveExport;
      final path = saver != null
          ? await saver(job)
          : await saveAnnualFilmExport(job, documentsDir: widget.documentsDir);
      if (!mounted) return;
      setState(() {
        _saving = false;
        _savedPath = path;
        _job = null; // 临时目录已删除，输出在文档目录。
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：$e';
      });
    }
  }

  Future<void> _longImage(TripScopeResult scope) async {
    final trips = scope.occurredTrips;
    final marks = buildTravelCityMarks(trips: trips, knownProvinceShortNames: _known);
    await showTravelSharePreview(
      context,
      trips: trips,
      marks: marks,
      knownProvinceShortNames: _known,
    );
  }

  // ---------------------------------------------------------------------------
  // build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final scope = _scope();
    final film = _film(scope);
    final years = _availableYears(scope);
    final idx = film.slides.isEmpty ? 0 : _slideIndex.clamp(0, film.slides.length - 1);
    final slide = film.slides.isEmpty ? null : film.slides[idx];
    final members = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final m in widget.state.familyMembers) {
      final id = (m['id'] ?? '').toString().trim();
      if (id.isEmpty || !seen.add(id)) continue;
      members.add(m);
    }
    final meId = (widget.state.currentMember?['id'] ?? '').toString().trim();

    return Scaffold(
      key: const ValueKey('travel-annual-review-page'),
      appBar: AppBar(
        title: const Text('年度回顾短片'),
        leading: IconButton(
          key: const ValueKey('annual-film-cancel'),
          tooltip: '取消并清理临时文件',
          icon: const Icon(Icons.close_rounded),
          onPressed: () {
            _stopPlay();
            _discardJobSync();
            Navigator.of(context).maybePop();
          },
        ),
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
          children: [
            // 1) 成员范围。
            _sectionTitle(cs, '选择成员'),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  key: const ValueKey('annual-film-scope-all'),
                  label: const Text('全家'),
                  selected: _selection.view == kTripScopeAll,
                  onSelected: (_) => _updateSelection(_selection.copyWith(view: kTripScopeAll, memberIds: const {})),
                ),
                ChoiceChip(
                  key: const ValueKey('annual-film-scope-mine'),
                  label: const Text('我'),
                  selected: _selection.view == kTripScopeMine,
                  onSelected: (_) => _updateSelection(_selection.copyWith(view: kTripScopeMine, memberIds: const {})),
                ),
                for (final m in members)
                  Builder(builder: (_) {
                    final id = (m['id'] ?? '').toString().trim();
                    final selected = _selection.view == kTripScopeMembers && _pickedMembers.contains(id);
                    return FilterChip(
                      key: ValueKey('annual-film-member-$id'),
                      label: Text(memberDisplayName(m)),
                      selected: selected,
                      onSelected: (on) {
                        final next = <String>{..._pickedMembers};
                        if (on) {
                          next.add(id);
                        } else {
                          next.remove(id);
                        }
                        if (next.isEmpty) {
                          _updateSelection(_selection.copyWith(view: kTripScopeAll, memberIds: const {}));
                          _pickedMembers.clear();
                          return;
                        }
                        _updateSelection(_selection.copyWith(view: kTripScopeMembers, memberIds: next));
                        setState(() {
                          _pickedMembers
                            ..clear()
                            ..addAll(next);
                        });
                      },
                    );
                  }),
              ],
            ),
            if (meId.isEmpty && members.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('当前家庭还没有成员资料，先按全家范围生成。', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            const SizedBox(height: kGapItem + 4),

            // 2) 年份。
            _sectionTitle(cs, '年份'),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  key: const ValueKey('annual-film-year-all'),
                  label: const Text('全部年份'),
                  selected: _selection.year == null,
                  onSelected: (_) => _updateSelection(_selection.copyWith(year: null)),
                ),
                for (final y in years)
                  ChoiceChip(
                    key: ValueKey('annual-film-year-$y'),
                    label: Text('$y 年'),
                    selected: _selection.year == y,
                    onSelected: (_) => _updateSelection(_selection.copyWith(year: y)),
                  ),
              ],
            ),
            const SizedBox(height: kGapItem + 4),

            // 3) 素材与画质。
            _sectionTitle(cs, '回顾素材'),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                FilterChip(
                  key: const ValueKey('annual-film-mat-photos'),
                  label: const Text('照片'),
                  selected: _selection.includePhotos,
                  onSelected: (on) => _updateSelection(_selection.copyWith(includePhotos: on)),
                ),
                FilterChip(
                  key: const ValueKey('annual-film-mat-notes'),
                  label: const Text('备注'),
                  selected: _selection.includeNotes,
                  onSelected: (on) => _updateSelection(_selection.copyWith(includeNotes: on)),
                ),
                FilterChip(
                  key: const ValueKey('annual-film-mat-memories'),
                  label: const Text('回忆'),
                  selected: _selection.includeMemories,
                  onSelected: (on) => _updateSelection(_selection.copyWith(includeMemories: on)),
                ),
                FilterChip(
                  key: const ValueKey('annual-film-quality-low'),
                  label: const Text('低清分镜（低配）'),
                  selected: _selection.quality == AnnualFilmQuality.low,
                  onSelected: (on) => _updateSelection(_selection.copyWith(
                    quality: on ? AnnualFilmQuality.low : AnnualFilmQuality.standard,
                  )),
                ),
              ],
            ),
            const SizedBox(height: kGapItem + 4),

            // 4) 分镜预览。
            Row(
              children: [
                Expanded(child: _sectionTitle(cs, '分镜预览')),
                Text(
                  film.slides.isEmpty ? '0/0' : '${idx + 1}/${film.slideCount}',
                  key: const ValueKey('annual-film-slide-index'),
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                ),
              ],
            ),
            AppCard(
              key: const ValueKey('annual-film-preview'),
              padding: const EdgeInsets.all(kGapCard + 2),
              child: slide == null
                  ? Text('暂时没有可预览的分镜', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          slide.title,
                          key: const ValueKey('annual-film-slide-title'),
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, height: 1.25, color: cs.onSurface),
                        ),
                        if (slide.subtitle.isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(
                            slide.subtitle,
                            key: const ValueKey('annual-film-slide-subtitle'),
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.primary),
                          ),
                        ],
                        if (slide.lines.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          for (final line in slide.lines)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                line,
                                key: ValueKey('annual-film-slide-line-${slide.lines.indexOf(line)}'),
                                style: TextStyle(fontSize: 13, height: 1.42, color: cs.onSurface),
                              ),
                            ),
                        ],
                        if (slide.photoUrls.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            '照片 ${slide.photoUrls.length} 张',
                            key: const ValueKey('annual-film-slide-photos'),
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                          ),
                        ],
                      ],
                    ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('annual-film-prev'),
                    onPressed: idx <= 0 ? null : () {
                      _stopPlay();
                      setState(() {
                        _playing = false;
                        _slideIndex = idx - 1;
                      });
                    },
                    icon: const Icon(Icons.chevron_left_rounded, size: 18),
                    label: const Text('上一页'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.tonalIcon(
                    key: const ValueKey('annual-film-play'),
                    onPressed: film.slides.isEmpty ? null : () => _togglePlay(film),
                    icon: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 18),
                    label: Text(_playing ? '暂停播放' : '自动播放'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('annual-film-next'),
                    onPressed: idx >= film.slideCount - 1 ? null : () {
                      _stopPlay();
                      setState(() {
                        _playing = false;
                        _slideIndex = idx + 1;
                      });
                    },
                    icon: const Icon(Icons.chevron_right_rounded, size: 18),
                    label: const Text('下一页'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: kGapItem + 4),

            // 5) 导出 / 保存 / 长图。
            Text(
              '导出格式：${_exporter.formatLabel}',
              key: const ValueKey('annual-film-format'),
              style: TextStyle(fontSize: 11.5, height: 1.4, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    key: const ValueKey('annual-film-export'),
                    onPressed: _exporting ? null : () => _export(film),
                    icon: _exporting
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.movie_creation_outlined, size: 18),
                    label: const Text('导出分镜'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('annual-film-long-image'),
                    onPressed: () => _longImage(scope),
                    icon: const Icon(Icons.image_outlined, size: 18),
                    label: const Text('改用长图'),
                  ),
                ),
              ],
            ),
            if (_job != null) ...[
              const SizedBox(height: 8),
              Container(
                key: const ValueKey('annual-film-export-result'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '已生成 ${_job!.slideCount} 帧（${_job!.width}×${_job!.height}）· ${_job!.formatLabel}',
                      style: TextStyle(fontSize: 12, height: 1.4, fontWeight: FontWeight.w700, color: cs.onSurface),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _job!.jobDir,
                      key: const ValueKey('annual-film-export-path'),
                      style: TextStyle(fontSize: 11, height: 1.35, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton(
                            key: const ValueKey('annual-film-save'),
                            onPressed: _saving ? null : _save,
                            child: _saving
                                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                                : const Text('保存到文档'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          key: const ValueKey('annual-film-discard'),
                          onPressed: () async {
                            await _invalidateJob();
                            if (!mounted) return;
                            setState(() {
                              _job = null;
                              _error = '';
                            });
                          },
                          child: const Text('丢弃'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
            if (_savedPath.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                key: const ValueKey('annual-film-saved'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.tertiary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '已保存到文档，临时文件已清理：$_savedPath',
                  style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurface),
                ),
              ),
            ],
            if (_error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error,
                  key: const ValueKey('annual-film-error'),
                  style: TextStyle(fontSize: 12, color: cs.error),
                ),
              ),
            const SizedBox(height: 10),
            Text(
              '· 短片只包含当前筛选与可见范围内的行程、回忆与照片，不会加入实时位置或未授权的私人行程。\n'
              '· 低性能设备可勾选低清分镜，或直接「改用长图」；本机不内置视频编码，导出的是分镜帧序列（PNG）+ storyboard.json。\n'
              '· 取消、关闭页面或更改选择都会清理未保存的临时导出目录。',
              style: TextStyle(fontSize: 11, height: 1.5, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(ColorScheme cs, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6, top: 2),
      child: Text(text, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: cs.onSurface)),
    );
  }
}
