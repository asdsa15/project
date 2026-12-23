import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/leisure_remote_service.dart';
import '../../services/local_playback.dart';
import 'music_player_page.dart';

/// 独立在线搜歌页面：输入歌名/歌手搜索，结果整页列表呈现，点击直接播放或加入曲库。
class MusicSearchPage extends StatefulWidget {
  const MusicSearchPage({
    super.key,
    required this.state,
    required this.onPlayRemoteTrack,
    required this.onSaveRemoteTrack,
    this.savedIds = const <String>{},
  });

  final AppState state;
  final Future<void> Function(
    List<LeisureRemoteTrack> results,
    LeisureRemoteTrack track,
  ) onPlayRemoteTrack;
  final Future<void> Function(LeisureRemoteTrack track) onSaveRemoteTrack;
  final Set<String> savedIds;

  @override
  State<MusicSearchPage> createState() => _MusicSearchPageState();
}

class _MusicSearchPageState extends State<MusicSearchPage> {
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

  @override
  void initState() {
    super.initState();
    _audio.addListener(_onAudio);
    _scrollCtrl.addListener(_onScroll);
  }

  @override
  void dispose() {
    _audio.removeListener(_onAudio);
    _scrollCtrl.dispose();
    _ctrl.dispose();
    super.dispose();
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
      await widget.onPlayRemoteTrack(_results, t);
    } finally {
      if (mounted) setState(() => _playingRemoteId = null);
    }
  }

  Future<void> _handleSave(LeisureRemoteTrack t) async {
    await widget.onSaveRemoteTrack(t);
    if (!mounted) return;
    setState(() => _savedIds.add('remote-${t.provider}-${t.id}'));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final cur = _audio.current;
    final player = _audio.player;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: TextField(
          key: const ValueKey('music_search_page_input'),
          controller: _ctrl,
          autofocus: true,
          textInputAction: TextInputAction.search,
          onSubmitted: (_) => _doSearch(),
          decoration: InputDecoration(
            hintText: '搜索歌名、歌手或专辑',
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            filled: false,
            contentPadding: const EdgeInsets.symmetric(vertical: 10),
            suffixIcon: _ctrl.text.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () {
                      _ctrl.clear();
                      setState(() {});
                    },
                  )
                : null,
          ),
          onChanged: (_) => setState(() {}),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton(
              onPressed: _searching ? null : () => _doSearch(),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 14),
              ),
              child: const Text('搜索'),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_providerLabel.isNotEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
              child: Text(
                '当前音源：$_providerLabel · 已加载 ${_results.length}${_total > _results.length ? ' / $_total' : ''} 首（点击直接播放）',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
          if (_error != null)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(14, 6, 14, 6),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 12.5, color: cs.onErrorContainer),
              ),
            ),
          Expanded(
            child: _searching
                ? const Center(child: CircularProgressIndicator())
                : _results.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(28),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.travel_explore_rounded,
                                size: 46,
                                color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                              ),
                              const SizedBox(height: 10),
                              Text(
                                _providerLabel.isEmpty
                                    ? '输入歌名或歌手开始搜索'
                                    : '未找到相关歌曲，换个关键词试试',
                                style: TextStyle(
                                  fontSize: 14,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView.separated(
                        controller: _scrollCtrl,
                        padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                        itemCount: _results.length + 1,
                        separatorBuilder: (_, i) => i >= _results.length - 1
                            ? const SizedBox.shrink()
                            : Divider(
                                height: 1,
                                indent: 56,
                                color: cs.outlineVariant.withValues(alpha: 0.3),
                              ),
                        itemBuilder: (_, i) {
                          if (i == _results.length) {
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              child: Center(
                                child: _loadingMore
                                    ? const SizedBox(
                                        width: 22,
                                        height: 22,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      )
                                    : _hasMore
                                        ? OutlinedButton.icon(
                                            key: const ValueKey('music_search_load_more'),
                                            onPressed: _loadMore,
                                            icon: const Icon(Icons.expand_more_rounded, size: 18),
                                            label: Text('加载下一页（第 ${_page + 1} 页）'),
                                          )
                                        : Text(
                                            '已加载全部 ${_results.length} 首结果',
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: cs.onSurfaceVariant,
                                            ),
                                          ),
                              ),
                            );
                          }
                          final t = _results[i];
                          final itemId = 'remote-${t.provider}-${t.id}';
                          final isCurrent = cur?.id == itemId;
                          final isSaved = _savedIds.contains(itemId);
                          final isBusy = _playingRemoteId == t.id;
                          final sub = [
                            if (t.artist.isNotEmpty) t.artist,
                            if (t.album.isNotEmpty) t.album,
                          ].join(' · ');
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            leading: Container(
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: isCurrent
                                    ? cs.primary.withValues(alpha: 0.16)
                                    : cs.surfaceContainerHighest.withValues(alpha: 0.7),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              alignment: Alignment.center,
                              child: isBusy
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : isCurrent
                                      ? Icon(
                                          Icons.graphic_eq_rounded,
                                          color: cs.primary,
                                          size: 20,
                                        )
                                      : Text(
                                          '${i + 1}',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: cs.onSurfaceVariant,
                                          ),
                                        ),
                            ),
                            title: Text(
                              t.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight:
                                    isCurrent ? FontWeight.w700 : FontWeight.w600,
                                color: isCurrent ? cs.primary : cs.onSurface,
                              ),
                            ),
                            subtitle: Text(
                              sub.isEmpty ? '在线曲目' : sub,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                            trailing: IconButton(
                              tooltip: isSaved ? '已在曲库' : '加入曲库',
                              icon: Icon(
                                isSaved
                                    ? Icons.check_circle_rounded
                                    : Icons.add_circle_outline_rounded,
                                color: isSaved ? cs.primary : cs.onSurfaceVariant,
                              ),
                              onPressed: isSaved ? null : () => _handleSave(t),
                            ),
                            onTap: () => _handlePlay(t),
                          );
                        },
                      ),
          ),
          if (cur != null && player != null)
            SafeArea(
              top: false,
              child: InkWell(
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => MusicPlayerPage(state: widget.state),
                  ),
                ),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHigh,
                    border: Border(
                      top: BorderSide(
                        color: cs.outlineVariant.withValues(alpha: 0.35),
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.album_rounded, color: cs.primary),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          cur.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: Icon(
                          player.playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                        ),
                        onPressed: _audio.toggle,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
