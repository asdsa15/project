import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/leisure_remote_service.dart';
import '../../services/leisure_store.dart';
import '../../services/local_playback.dart';
import '../../services/music_background_service.dart';
import '../../services/music_stream_helper.dart';
import '../../services/native_bridge.dart';
import '../../widgets/leisure/music_atmosphere_background.dart';
import 'music_player_page.dart';

/// 清洗系统分享文本为适合搜歌的短查询（去掉 URL 与空行，取第一行有效文本）。
String extractSongQueryFromShare(String raw) {
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final cleaned = line
        .replaceAll(RegExp(r'https?://\S+'), '')
        .replaceAll('"', '')
        .trim();
    if (cleaned.isNotEmpty) {
      return cleaned.length > 80 ? cleaned.substring(0, 80) : cleaned;
    }
  }
  return '';
}

/// 独立在线搜歌与站内发现页（方案 Phase 4）：
/// - 默认呈现站内热歌榜 / 飙升榜 / 怀旧 / 粤语 / 家庭精选、热门搜索词与轻量场景推荐，不必先去外部 App 找歌；
/// - 服务端配置 ACRCloud 后显示「识曲」按钮（按需录 6 秒，不常驻）；未配置自动隐藏；
/// - 支持 Android「分享文本到 LifeOS 音乐」自动开搜。
class MusicSearchPage extends StatefulWidget {
  const MusicSearchPage({
    super.key,
    required this.state,
    this.onPlayRemoteTrack,
    this.onSaveRemoteTrack,
    this.savedIds = const <String>{},
    this.initialQuery,
  });

  final AppState state;
  final Future<void> Function(
    List<LeisureRemoteTrack> results,
    LeisureRemoteTrack track,
  )? onPlayRemoteTrack;
  final Future<void> Function(LeisureRemoteTrack track)? onSaveRemoteTrack;
  final Set<String> savedIds;
  final String? initialQuery;

  @override
  State<MusicSearchPage> createState() => _MusicSearchPageState();
}

class _MusicSearchPageState extends State<MusicSearchPage> with WidgetsBindingObserver {
  final _ctrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  final _audio = LocalPlayback.instance;
  bool _searching = false;
  bool _loadingMore = false;
  String? _error;
  String _providerLabel = '';
  String _activeQuery = '';
  int _page = 1;
  int _total = 0;
  bool _hasMore = false;
  List<LeisureRemoteTrack> _results = const [];
  late final Set<String> _savedIds = Set<String>.of(widget.savedIds);
  String? _playingRemoteId;
  Color _accent = const Color(0xFF7DD3FC);

  // 站内榜单与推荐
  bool _discoveryLoading = true;
  List<MusicChartGroup> _charts = const [];
  List<String> _hotKeywords = const [
    '周杰伦', '粤语经典', '陈奕迅', '林俊杰', '晴天', '治愈纯音乐', '晚间散步', '王菲', '邓紫棋',
  ];
  int _selectedChartIdx = 0;
  bool _showRecommend = false;
  bool _recommendLoading = false;
  String _recommendTitle = '';
  String _recommendSubtitle = '';
  List<LeisureRemoteTrack> _recommendItems = const [];
  bool _recognitionEnabled = false;
  bool _recognizing = false;
  bool _showDiscoverTab = true;

  String get _scope => leisureScopeOfMember(widget.state.currentMember);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    bindMusicUrlResolver(widget.state.client);
    _audio.addListener(_onAudio);
    MusicCoverCache.instance.addListener(_onAudio);
    _scrollCtrl.addListener(_onScroll);
    if (widget.initialQuery != null && widget.initialQuery!.trim().isNotEmpty) {
      _ctrl.text = widget.initialQuery!.trim();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_doSearch(widget.initialQuery));
      });
    }
    _loadDiscovery();
    _checkMusicShareText();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _audio.removeListener(_onAudio);
    MusicCoverCache.instance.removeListener(_onAudio);
    _scrollCtrl.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkMusicShareText());
    }
  }

  Future<void> _checkMusicShareText() async {
    final text = await NativeBridge.consumeMusicShareText();
    final q = text != null ? extractSongQueryFromShare(text) : '';
    if (q.isEmpty || !mounted) return;
    _ctrl.text = q;
    await _doSearch(q);
  }

  void _onScroll() {
    if (!_hasMore || _loadingMore || _searching) return;
    if (_scrollCtrl.position.pixels >= _scrollCtrl.position.maxScrollExtent - 240) {
      unawaited(_loadMore());
    }
  }

  void _onAudio() {
    if (mounted) setState(() {});
  }

  Future<void> _loadDiscovery() async {
    final remote = LeisureRemoteService(widget.state.client);
    final recognitionFuture = remote.isRecognitionEnabled();
    try {
      final res = await remote.fetchMusicCharts();
      if (mounted) {
        setState(() {
          _charts = res.charts.where((c) => c.items.isNotEmpty).toList(growable: false);
          if (res.hotKeywords.isNotEmpty) _hotKeywords = res.hotKeywords;
          _discoveryLoading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _discoveryLoading = false);
    }
    final enabled = await recognitionFuture;
    if (mounted && enabled != _recognitionEnabled) {
      setState(() => _recognitionEnabled = enabled);
    }
    // 拉取轻量场景推荐（失败静默，不影响榜单浏览）
    try {
      final rec = await remote.fetchRecommendations();
      if (mounted && rec.items.isNotEmpty) {
        setState(() {
          _recommendTitle = rec.title;
          _recommendSubtitle = rec.subtitle;
          _recommendItems = rec.items;
        });
      }
    } catch (_) {}
  }

  Future<void> _doSearch([String? preset]) async {
    final q = (preset ?? _ctrl.text).trim();
    if (q.isEmpty) return;
    if (preset != null) {
      _ctrl.text = q;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _searching = true;
      _loadingMore = false;
      _error = null;
      _activeQuery = q;
      _page = 1;
      _total = 0;
      _hasMore = false;
      _showDiscoverTab = false;
    });
    try {
      final remote = LeisureRemoteService(widget.state.client);
      final res = await remote.searchMusic(q, page: 1, limit: 30);
      if (!mounted) return;
      setState(() {
        _searching = false;
        _results = res.items;
        _providerLabel = res.label;
        _page = res.page;
        _total = res.total;
        _hasMore = res.hasMore;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _loadMore() async {
    if (_activeQuery.isEmpty || !_hasMore || _loadingMore || _searching) return;
    setState(() => _loadingMore = true);
    try {
      final remote = LeisureRemoteService(widget.state.client);
      final nextPage = _page + 1;
      final res = await remote.searchMusic(_activeQuery, page: nextPage, limit: 30);
      if (!mounted) return;
      final seen = _results.map((e) => e.id).toSet();
      final merged = List<LeisureRemoteTrack>.of(_results);
      var added = 0;
      for (final item in res.items) {
        if (seen.add(item.id)) {
          merged.add(item);
          added++;
        }
      }
      setState(() {
        _loadingMore = false;
        _results = merged;
        _page = res.page;
        _total = res.total > 0 ? res.total : _total;
        _hasMore = res.hasMore && added > 0;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingMore = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('加载下一页失败：${e.toString().replaceFirst('Exception: ', '')}')),
      );
    }
  }

  Future<void> _handlePlay(LeisureRemoteTrack t) async {
    setState(() => _playingRemoteId = t.id);
    try {
      final list = _showDiscoverTab && _selectedChartIdx < _charts.length
          ? _charts[_selectedChartIdx].items
          : (_showRecommend ? _recommendItems : _results);
      if (widget.onPlayRemoteTrack != null) {
        await widget.onPlayRemoteTrack!(list.isEmpty ? _results : list, t);
      } else {
        await playRemoteMusicQueue(
          client: widget.state.client,
          tracks: list.isEmpty ? [t] : list,
          start: t,
          memberScope: _scope,
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('播放失败：${e.toString().replaceFirst('Exception: ', '')}')),
        );
      }
    } finally {
      if (mounted) setState(() => _playingRemoteId = null);
    }
  }

  Future<void> _playQueue(List<LeisureRemoteTrack> tracks, LeisureRemoteTrack first) async {
    if (widget.onPlayRemoteTrack != null) {
      await widget.onPlayRemoteTrack!(tracks, first);
      return;
    }
    await playRemoteMusicQueue(
      client: widget.state.client,
      tracks: tracks,
      start: first,
      memberScope: _scope,
    );
  }

  Future<void> _handleSave(LeisureRemoteTrack t) async {
    if (widget.onSaveRemoteTrack != null) {
      await widget.onSaveRemoteTrack!(t);
    } else {
      final item = leisureItemFromRemoteTrack(t, _scope, widget.state.client);
      await LeisureDatabase.instance.upsertItem(item);
    }
    if (!mounted) return;
    setState(() => _savedIds.add('remote-${t.provider}-${t.id}'));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已加入曲库：${t.title}'), duration: const Duration(seconds: 1)),
    );
  }

  Future<void> _runRecognition() async {
    if (_recognizing) return;
    setState(() => _recognizing = true);
    var secondsLeft = 6;
    var recordingCancelled = false;
    Timer? timer;
    try {
      final sampleFuture = NativeBridge.recordAudioSample(durationMs: 6000);
      unawaited(sampleFuture.catchError((Object _) => null));
      if (!mounted) return;
      final b64 = await showDialog<String?>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) {
            timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
              if (secondsLeft > 1) {
                secondsLeft--;
                if (ctx.mounted) setDialog(() {});
              } else {
                timer?.cancel();
              }
            });
            return AlertDialog(
              backgroundColor: const Color(0xFF171C26),
              title: const Text('正在聆听环境音乐…', style: TextStyle(color: Colors.white)),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.graphic_eq_rounded, size: 48, color: Color(0xFF7DD3FC)),
                  const SizedBox(height: 12),
                  Text('$secondsLeft s', style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: Colors.white)),
                  const SizedBox(height: 8),
                  const Text('请让手机靠近声源，仅本次点击录音 6 秒', textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: Color(0xFFB0B8C8))),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    recordingCancelled = true;
                    Navigator.pop(ctx, null);
                  },
                  child: const Text('取消'),
                ),
              ],
            );
          },
        ),
      );
      timer?.cancel();
      if (recordingCancelled || !mounted) return;
      final audioB64 = b64 ?? await sampleFuture;
      if (audioB64 == null || audioB64.isEmpty || !mounted) return;
      setState(() => _recognizing = true);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('正在识别歌曲…'), duration: Duration(seconds: 2)));
      final remote = LeisureRemoteService(widget.state.client);
      final res = await remote.recognizeAudio(audioB64);
      if (!mounted) return;
      if (res.matched && res.title.isNotEmpty) {
        final q = res.artist.isEmpty ? res.title : '${res.title} ${res.artist}';
        _ctrl.text = q;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('识别结果：${res.title}${res.artist.isNotEmpty ? ' - ${res.artist}' : ''}')),
        );
        await _doSearch(q);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('未识别到歌曲，请靠近声源重试或手动输入歌名')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('识曲失败：${e.toString().replaceFirst('Exception: ', '')}')),
        );
      }
    } finally {
      timer?.cancel();
      if (mounted) setState(() => _recognizing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cur = _audio.current;
    final coverUrl = cur != null ? (MusicCoverCache.instance.getCover(cur.id) ?? '') : '';
    final curTracks = _showRecommend
        ? _recommendItems
        : (_showDiscoverTab && _selectedChartIdx < _charts.length
            ? _charts[_selectedChartIdx].items
            : _results);
    final showingDiscovery = _showDiscoverTab && _activeQuery.isEmpty;

    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: const Color(0xFF0A0D14),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        foregroundColor: Colors.white,
        iconTheme: const IconThemeData(color: Colors.white),
        titleSpacing: 0,
        title: Container(
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: TextField(
            key: const ValueKey('music_search_page_input'),
            controller: _ctrl,
            autofocus: widget.initialQuery == null,
            textInputAction: TextInputAction.search,
            style: const TextStyle(color: Colors.white, fontSize: 14),
            onSubmitted: (_) => _doSearch(),
            decoration: InputDecoration(
              hintText: '搜索歌名、歌手，或粘贴歌单',
              hintStyle: const TextStyle(color: Color(0xFF9CA3AF), fontSize: 13),
              border: InputBorder.none,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(vertical: 10),
              suffixIcon: _ctrl.text.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.close_rounded, size: 16, color: Colors.white70),
                      onPressed: () {
                        _ctrl.clear();
                        setState(() {
                          _results = const [];
                          _activeQuery = '';
                          _showDiscoverTab = true;
                        });
                      },
                    )
                  : null,
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
        actions: [
          if (_recognitionEnabled)
            IconButton(
              key: const ValueKey('music_recognize_btn'),
              tooltip: '听歌识曲（按需录音 6 秒）',
              icon: _recognizing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.mic_external_on_rounded, color: Colors.white),
              onPressed: _recognizing ? null : _runRecognition,
            ),
          Padding(
            padding: const EdgeInsets.only(right: 10),
            child: TextButton(
              onPressed: _searching ? null : () => _doSearch(),
              child: const Text('搜索', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
            ),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MusicAtmosphereBackground(
            coverUrl: coverUrl,
            trackKey: cur?.id ?? '',
            sigma: 42,
            overlayAlphaScale: 0.95,
            onAccentChanged: (c) {
              if (mounted && _accent != c) setState(() => _accent = c);
            },
          ),
          SafeArea(
            child: Column(
              children: [
                Expanded(
                  child: _searching
                      ? const Center(child: CircularProgressIndicator(color: Colors.white))
                      : _error != null
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: MusicGlassBox(
                                  padding: const EdgeInsets.all(16),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(_error!, style: const TextStyle(color: Colors.white, fontSize: 13)),
                                      const SizedBox(height: 10),
                                      FilledButton(onPressed: _doSearch, child: const Text('重试')),
                                    ],
                                  ),
                                ),
                              ),
                            )
                          : showingDiscovery
                              ? _buildDiscoveryBody()
                              : _buildResultList(curTracks),
                ),
                if (cur != null && _audio.player != null) _buildMiniPlayer(cur),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDiscoveryBody() {
    return ListView(
      key: const ValueKey('music_discovery_scroll'),
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
      children: [
        // AI / 本地统计场景推荐横幅
        MusicGlassBox(
          padding: const EdgeInsets.all(16),
          backgroundAlpha: 0.13,
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: _accent.withValues(alpha: 0.22),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(Icons.auto_awesome_rounded, color: _accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _recommendTitle.isNotEmpty ? _recommendTitle : '场景推荐 · 无需先去外部找歌',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _recommendSubtitle.isNotEmpty
                          ? '$_recommendSubtitle · ${_recommendItems.length} 首'
                          : '热歌榜 / 飙升榜 / 粤语精选直接站内播',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Color(0xFFB8C0CE), fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              if (_recommendItems.isNotEmpty)
                FilledButton(
                  key: const ValueKey('music_recommend_play_btn'),
                  style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: const Color(0xFF0A0D14)),
                  onPressed: () => _playQueue(_recommendItems, _recommendItems.first),
                  child: const Text('播放', style: TextStyle(fontWeight: FontWeight.w700)),
                )
              else
                TextButton(
                  onPressed: () async {
                    setState(() => _recommendLoading = true);
                    try {
                      final rec = await LeisureRemoteService(widget.state.client).fetchRecommendations(refresh: true);
                      if (mounted) {
                        setState(() {
                          _recommendTitle = rec.title;
                          _recommendItems = rec.items;
                          _recommendSubtitle = rec.subtitle;
                          if (rec.items.isNotEmpty) _showRecommend = true;
                        });
                      }
                    } finally {
                      if (mounted) setState(() => _recommendLoading = false);
                    }
                  },
                  child: Text(_recommendLoading ? '生成中…' : '生成', style: const TextStyle(color: Colors.white)),
                ),
            ],
          ),
        ),
        if (_showRecommend && _recommendItems.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Text('$_recommendTitle（${_recommendItems.length} 首）', style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700)),
              const Spacer(),
              TextButton(onPressed: () => setState(() => _showRecommend = false), child: const Text('返回榜单', style: TextStyle(color: Colors.white70))),
            ],
          ),
          for (var i = 0; i < _recommendItems.length; i++) _trackTile(_recommendItems[i], i),
        ] else ...[
          const SizedBox(height: 16),
          const Text('热门搜索', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final kw in _hotKeywords.take(12))
                ActionChip(
                  key: ValueKey('music_hot_kw_$kw'),
                  backgroundColor: Colors.white.withValues(alpha: 0.1),
                  side: BorderSide(color: Colors.white.withValues(alpha: 0.15)),
                  label: Text(kw, style: const TextStyle(color: Colors.white, fontSize: 12)),
                  onPressed: () => _doSearch(kw),
                ),
            ],
          ),
          const SizedBox(height: 18),
          if (_discoveryLoading)
            const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator(color: Colors.white)))
          else if (_charts.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                children: [
                  const Text('榜单暂未加载出来，可直接上方搜索或重试', style: TextStyle(color: Color(0xFFB8C0CE), fontSize: 12.5)),
                  const SizedBox(height: 8),
                  OutlinedButton(onPressed: _loadDiscovery, child: const Text('刷新榜单')),
                ],
              ),
            )
          else ...[
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < _charts.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        key: ValueKey('music_chart_tab_${_charts[i].id}'),
                        label: Text(_charts[i].title, style: TextStyle(fontSize: 12.5, color: _selectedChartIdx == i ? const Color(0xFF0A0D14) : Colors.white)),
                        selected: _selectedChartIdx == i,
                        selectedColor: _accent,
                        backgroundColor: Colors.white.withValues(alpha: 0.1),
                        showCheckmark: false,
                        onSelected: (_) => setState(() => _selectedChartIdx = i),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${_charts[_selectedChartIdx].title} · ${_charts[_selectedChartIdx].subtitle}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Color(0xFFB8C0CE), fontSize: 12),
                  ),
                ),
                if (_charts[_selectedChartIdx].items.isNotEmpty)
                  TextButton.icon(
                    onPressed: () => _playQueue(_charts[_selectedChartIdx].items, _charts[_selectedChartIdx].items.first),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18, color: Colors.white),
                    label: const Text('播放榜单', style: TextStyle(color: Colors.white, fontSize: 12)),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            MusicGlassBox(
              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
              child: Column(
                children: [
                  for (var i = 0; i < _charts[_selectedChartIdx].items.length; i++)
                    _trackTile(_charts[_selectedChartIdx].items[i], i),
                ],
              ),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildResultList(List<LeisureRemoteTrack> list) {
    if (list.isEmpty) {
      return const Center(child: Text('未找到相关歌曲，换个关键词试试', style: TextStyle(color: Color(0xFFB8C0CE))));
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
          child: Row(
            children: [
              TextButton.icon(
                onPressed: () => setState(() {
                  _showDiscoverTab = true;
                  _activeQuery = '';
                }),
                icon: const Icon(Icons.local_fire_department_rounded, size: 16, color: Colors.white70),
                label: const Text('回站内榜单', style: TextStyle(color: Colors.white70, fontSize: 12)),
              ),
              const Spacer(),
              Expanded(
                child: Text(
                  '$_providerLabel · ${list.length}${_total > list.length ? ' / $_total' : ''} 首',
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11.5, color: Color(0xFFB8C0CE)),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            controller: _scrollCtrl,
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            itemCount: list.length + 1,
            itemBuilder: (_, i) {
              if (i == list.length) {
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Center(
                    child: _loadingMore
                        ? const CircularProgressIndicator(color: Colors.white)
                        : _hasMore
                            ? OutlinedButton(
                                key: const ValueKey('music_search_load_more'),
                                onPressed: _loadMore,
                                style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: BorderSide(color: Colors.white.withValues(alpha: 0.3))),
                                child: Text('加载下一页（第 ${_page + 1} 页）'),
                              )
                            : Text('已加载全部 ${list.length} 首结果', style: const TextStyle(fontSize: 11.5, color: Color(0xFFB8C0CE))),
                  ),
                );
              }
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: MusicGlassBox(
                  padding: EdgeInsets.zero,
                  backgroundAlpha: 0.07,
                  blur: 0,
                  child: _trackTile(list[i], i),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _trackTile(LeisureRemoteTrack t, int index) {
    final itemId = 'remote-${t.provider}-${t.id}';
    final isCurrent = _audio.current?.id == itemId;
    final isSaved = _savedIds.contains(itemId);
    final isBusy = _playingRemoteId == t.id;
    final sub = [if (t.artist.isNotEmpty) t.artist, if (t.album.isNotEmpty) t.album].join(' · ');
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => _handlePlay(t),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        child: Row(
          children: [
            SizedBox(
              width: 34,
              height: 34,
              child: Center(
                child: isBusy
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : isCurrent
                        ? Icon(Icons.graphic_eq_rounded, color: _accent, size: 20)
                        : Text('${index + 1}', style: const TextStyle(color: Colors.white54, fontSize: 13, fontWeight: FontWeight.w600)),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    t.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w600,
                      color: isCurrent ? _accent : Colors.white,
                    ),
                  ),
                  if (sub.isNotEmpty)
                    Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, color: Color(0xFFB8C0CE))),
                ],
              ),
            ),
            IconButton(
              tooltip: isSaved ? '已在曲库' : '加入曲库',
              icon: Icon(isSaved ? Icons.check_circle_rounded : Icons.add_circle_outline_rounded, size: 21, color: isSaved ? _accent : Colors.white70),
              onPressed: isSaved ? null : () => _handleSave(t),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMiniPlayer(LeisureMediaItem cur) {
    final cover = MusicCoverCache.instance.getCover(cur.id) ?? '';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: MusicGlassBox(
        borderRadius: 20,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
        children: [
          InkWell(
            onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => MusicPlayerPage(state: widget.state))),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: cover.isNotEmpty
                      ? Image.network(cover, fit: BoxFit.cover, errorBuilder: (_, _, _) => const Icon(Icons.album_rounded, color: Colors.white, size: 22))
                      : const Icon(Icons.album_rounded, color: Colors.white, size: 22),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: InkWell(
              onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => MusicPlayerPage(state: widget.state))),
              child: Text(cur.displayName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13.5)),
            ),
          ),
          IconButton(
            color: Colors.white,
            onPressed: () => unawaited(_audio.skipPrevious()),
            icon: const Icon(Icons.skip_previous_rounded, size: 24),
          ),
          ValueListenableBuilder<bool>(
            valueListenable: _audio.playingListenable,
            builder: (_, playing, _) => IconButton(
              color: _accent,
              icon: Icon(playing ? Icons.pause_circle_filled_rounded : Icons.play_circle_filled_rounded, size: 34),
              onPressed: _audio.toggle,
            ),
          ),
          IconButton(
            color: Colors.white,
            onPressed: () => unawaited(_audio.skipNext()),
            icon: const Icon(Icons.skip_next_rounded, size: 24),
          ),
        ],
      ),
      ),
    );
  }
}
