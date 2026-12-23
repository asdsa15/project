import 'dart:async';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

import '../../services/app_state.dart';
import '../../services/leisure_remote_service.dart';
import '../../services/leisure_store.dart';
import '../../services/local_playback.dart';

/// 解析后的单行 LRC 同步歌词。
class _LrcLine {
  const _LrcLine(this.time, this.text);
  final Duration time;
  final String text;
}

List<_LrcLine> _parseLrc(String raw) {
  final out = <_LrcLine>[];
  final tagRe = RegExp(r'\[(\d{1,3}):(\d{2})(?:\.(\d{1,3}))?\]');
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final matches = tagRe.allMatches(line).toList();
    if (matches.isEmpty) continue;
    final text = line.replaceAll(tagRe, '').trim();
    if (text.isEmpty) continue;
    for (final m in matches) {
      final min = int.tryParse(m.group(1) ?? '0') ?? 0;
      final sec = int.tryParse(m.group(2) ?? '0') ?? 0;
      final fracStr = m.group(3) ?? '0';
      final ms = fracStr.length == 1
          ? (int.tryParse(fracStr) ?? 0) * 100
          : fracStr.length == 2
              ? (int.tryParse(fracStr) ?? 0) * 10
              : int.tryParse(fracStr.substring(0, 3)) ?? 0;
      out.add(_LrcLine(Duration(minutes: min, seconds: sec, milliseconds: ms), text));
    }
  }
  out.sort((a, b) => a.time.compareTo(b.time));
  return out;
}

String _formatDuration(Duration d) {
  final totalSec = d.inSeconds < 0 ? 0 : d.inSeconds;
  final m = totalSec ~/ 60;
  final s = totalSec % 60;
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

({String title, String artist}) _splitTitleArtist(String displayName) {
  final raw = displayName.trim();
  for (final sep in const [' · ', ' - ', ' — ']) {
    final idx = raw.indexOf(sep);
    if (idx > 0 && idx + sep.length < raw.length) {
      return (
        title: raw.substring(0, idx).trim(),
        artist: raw.substring(idx + sep.length).trim(),
      );
    }
  }
  return (title: raw.isEmpty ? '未命名曲目' : raw, artist: '');
}

String? _kugouHashOf(LeisureMediaItem track) {
  if (track.id.startsWith('remote-kugou-kugou:')) {
    return track.id.substring('remote-kugou-kugou:'.length);
  }
  if (track.id.startsWith('remote-kugou-')) {
    return track.id.substring('remote-kugou-'.length);
  }
  final m = RegExp(r'kugou(?::|%3A)([A-Za-z0-9]+)', caseSensitive: false)
      .firstMatch(track.uri);
  return m?.group(1);
}

/// 全屏正在播放页：支持可拖动进度条、实时滚动歌词、点击歌词跳转、播放模式与播放队列。
class MusicPlayerPage extends StatefulWidget {
  const MusicPlayerPage({
    super.key,
    required this.state,
    this.onToggleFavorite,
    this.onSelectQueueTrack,
  });

  final AppState state;
  final Future<void> Function(LeisureMediaItem track)? onToggleFavorite;
  final Future<void> Function(List<LeisureMediaItem> queue, LeisureMediaItem track)?
      onSelectQueueTrack;

  @override
  State<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends State<MusicPlayerPage> {
  final _audio = LocalPlayback.instance;
  final _lyricScroll = ScrollController();

  String? _loadedTrackId;
  bool _loadingLyrics = false;
  String _lyricSource = 'none';
  List<_LrcLine> _lrcLines = const [];
  String _plainLyrics = '';
  double? _draggingMs;
  int _lastActiveLine = -1;

  @override
  void initState() {
    super.initState();
    _audio.addListener(_onAudioChanged);
    _fetchLyricsForCurrent();
  }

  @override
  void dispose() {
    _audio.removeListener(_onAudioChanged);
    _lyricScroll.dispose();
    super.dispose();
  }

  void _onAudioChanged() {
    if (!mounted) return;
    final cur = _audio.current;
    if (cur?.id != _loadedTrackId) {
      _fetchLyricsForCurrent();
    }
    setState(() {});
  }

  Future<void> _fetchLyricsForCurrent({bool force = false}) async {
    final track = _audio.current;
    if (track == null) return;
    if (!force && _loadedTrackId == track.id) return;
    _loadedTrackId = track.id;
    _lastActiveLine = -1;

    if (!widget.state.isConfigured) {
      if (mounted) {
        setState(() {
          _loadingLyrics = false;
          _lyricSource = 'none';
          _lrcLines = const [];
          _plainLyrics = '';
        });
      }
      return;
    }

    if (mounted) {
      setState(() {
        _loadingLyrics = true;
        _lrcLines = const [];
        _plainLyrics = '';
      });
    }
    try {
      final parts = _splitTitleArtist(track.displayName);
      final remote = LeisureRemoteService(widget.state.client);
      final res = await remote.fetchMusicLyrics(
        hash: _kugouHashOf(track),
        title: parts.title,
        artist: parts.artist,
        durationMs: _audio.player?.duration?.inMilliseconds ?? track.durationMs,
      );
      if (!mounted || _audio.current?.id != track.id) return;
      final parsed = res.lrc.isNotEmpty ? _parseLrc(res.lrc) : const <_LrcLine>[];
      setState(() {
        _loadingLyrics = false;
        _lyricSource = res.source;
        _lrcLines = parsed;
        _plainLyrics = res.plain;
      });
    } catch (_) {
      if (!mounted || _audio.current?.id != track.id) return;
      setState(() {
        _loadingLyrics = false;
        _lyricSource = 'none';
        _lrcLines = const [];
        _plainLyrics = '';
      });
    }
  }

  int _findActiveLine(Duration pos) {
    if (_lrcLines.isEmpty) return -1;
    var lo = 0;
    var hi = _lrcLines.length - 1;
    var ans = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (_lrcLines[mid].time <= pos) {
        ans = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return ans;
  }

  void _scrollToLine(int idx) {
    if (idx < 0 || idx == _lastActiveLine || !_lyricScroll.hasClients) return;
    _lastActiveLine = idx;
    const itemHeight = 40.0;
    final target = (idx * itemHeight - 96).clamp(
      0.0,
      _lyricScroll.position.maxScrollExtent,
    );
    _lyricScroll.animateTo(
      target,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  void _showSleepSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('定时停止播放', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
            for (final mins in const [15, 30, 45, 60])
              ListTile(
                leading: const Icon(Icons.bedtime_outlined),
                title: Text('$mins 分钟后停止'),
                onTap: () {
                  _audio.sleepAfter(mins);
                  Navigator.pop(ctx);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('已设置 $mins 分钟后自动暂停')),
                  );
                },
              ),
            if (_audio.timerActive)
              ListTile(
                leading: const Icon(Icons.cancel_outlined),
                title: const Text('取消定时'),
                onTap: () {
                  _audio.sleepAfter(null);
                  Navigator.pop(ctx);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _showQueueSheet() {
    final queue = _audio.queue;
    final cs = Theme.of(context).colorScheme;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.65,
          ),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Row(
                  children: [
                    Text(
                      '当前播放列表 (${queue.length})',
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.builder(
                  itemCount: queue.length,
                  itemBuilder: (_, i) {
                    final item = queue[i];
                    final active = item.id == _audio.current?.id;
                    final parts = _splitTitleArtist(item.displayName);
                    return ListTile(
                      dense: true,
                      leading: active
                          ? Icon(Icons.graphic_eq_rounded, color: cs.primary)
                          : Text(
                              '${i + 1}',
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                      title: Text(
                        parts.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                          color: active ? cs.primary : cs.onSurface,
                        ),
                      ),
                      subtitle: parts.artist.isEmpty
                          ? null
                          : Text(
                              parts.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                      onTap: () {
                        Navigator.pop(ctx);
                        if (widget.onSelectQueueTrack != null) {
                          unawaited(widget.onSelectQueueTrack!(queue, item));
                        } else {
                          unawaited(_audio.player?.seek(Duration.zero, index: i));
                          unawaited(_audio.player?.play());
                        }
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final track = _audio.current;
    final player = _audio.player;
    if (track == null || player == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('正在播放')),
        body: const Center(child: Text('当前没有正在播放的曲目')),
      );
    }
    final parts = _splitTitleArtist(track.displayName);
    final isRepeatOne = player.loopMode == LoopMode.one;
    final isShuffle = player.shuffleModeEnabled;

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 28),
          onPressed: () => Navigator.pop(context),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              parts.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            if (parts.artist.isNotEmpty)
              Text(
                parts.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '定时关闭',
            icon: Icon(
              _audio.timerActive ? Icons.bedtime_rounded : Icons.bedtime_outlined,
              color: _audio.timerActive ? cs.primary : null,
            ),
            onPressed: _showSleepSheet,
          ),
          if (widget.onToggleFavorite != null)
            IconButton(
              tooltip: '喜欢',
              icon: Icon(
                track.favorite
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
                color: track.favorite ? cs.error : null,
              ),
              onPressed: () async {
                await widget.onToggleFavorite!(track);
                if (mounted) setState(() {});
              },
            ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: Column(
            children: [
              // 顶部唱片头饰 + 歌词来源标签
              Row(
                children: [
                  Container(
                    width: 52,
                    height: 52,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          cs.primary.withValues(alpha: 0.85),
                          cs.primaryContainer,
                        ],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Icon(Icons.album_rounded, color: cs.onPrimary, size: 28),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          parts.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _lyricSource == 'kugou'
                              ? '同步歌词 · 酷狗音乐'
                              : _lyricSource == 'lrclib'
                                  ? '同步歌词 · LRCLIB 自动匹配'
                                  : (_loadingLyrics ? '正在匹配歌词…' : '暂无同步歌词'),
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _loadingLyrics
                        ? null
                        : () => _fetchLyricsForCurrent(force: true),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('匹配歌词', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // 中央歌词展示区（支持同步滚动 + 点击任意行跳转进度）
              Expanded(
                child: Container(
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.3),
                    ),
                  ),
                  child: StreamBuilder<Duration>(
                    stream: player.positionStream,
                    builder: (context, posSnap) {
                      final pos = posSnap.data ?? player.position;
                      if (_loadingLyrics) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      if (_lrcLines.isNotEmpty) {
                        final activeIdx = _findActiveLine(pos);
                        if (activeIdx >= 0 && activeIdx != _lastActiveLine) {
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) _scrollToLine(activeIdx);
                          });
                        }
                        return ListView.builder(
                          controller: _lyricScroll,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 48,
                          ),
                          itemCount: _lrcLines.length,
                          itemBuilder: (_, i) {
                            final line = _lrcLines[i];
                            final active = i == activeIdx;
                            return InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: () => _audio.seek(line.time),
                              child: Container(
                                constraints: const BoxConstraints(minHeight: 40),
                                alignment: Alignment.center,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 6,
                                ),
                                child: Text(
                                  line.text,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: active ? 16.5 : 14,
                                    fontWeight:
                                        active ? FontWeight.w700 : FontWeight.w400,
                                    color: active
                                        ? cs.primary
                                        : cs.onSurfaceVariant.withValues(alpha: 0.78),
                                    height: 1.45,
                                  ),
                                ),
                              ),
                            );
                          },
                        );
                      }
                      if (_plainLyrics.isNotEmpty) {
                        return SingleChildScrollView(
                          padding: const EdgeInsets.all(20),
                          child: Text(
                            _plainLyrics,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 14.5,
                              height: 1.75,
                              color: cs.onSurface,
                            ),
                          ),
                        );
                      }
                      return Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.lyrics_outlined,
                              size: 44,
                              color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                            ),
                            const SizedBox(height: 10),
                            Text(
                              '暂未匹配到歌词',
                              style: TextStyle(
                                fontSize: 14,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '支持点击上方「匹配歌词」重试',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(height: 16),
              // 可拖动进度条（彻底支持任意拖动 seek）
              StreamBuilder<Duration?>(
                stream: player.durationStream,
                builder: (context, durSnap) {
                  final total = durSnap.data ??
                      player.duration ??
                      Duration(milliseconds: track.durationMs > 0 ? track.durationMs : 0);
                  final maxMs = total.inMilliseconds > 0
                      ? total.inMilliseconds.toDouble()
                      : 1.0;
                  return StreamBuilder<Duration>(
                    stream: player.positionStream,
                    builder: (context, posSnap) {
                      final rawPos = posSnap.data ?? player.position;
                      final currentMs = (_draggingMs ?? rawPos.inMilliseconds.toDouble())
                          .clamp(0.0, maxMs);
                      return Column(
                        children: [
                          SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 4,
                              thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 7,
                              ),
                              overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 16,
                              ),
                            ),
                            child: Slider(
                              key: const ValueKey('music_player_seek_slider'),
                              value: currentMs,
                              min: 0,
                              max: maxMs,
                              onChanged: total.inMilliseconds > 0
                                  ? (v) => setState(() => _draggingMs = v)
                                  : null,
                              onChangeEnd: total.inMilliseconds > 0
                                  ? (v) async {
                                      setState(() => _draggingMs = null);
                                      await _audio.seek(
                                        Duration(milliseconds: v.round()),
                                      );
                                    }
                                  : null,
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  _formatDuration(
                                    Duration(milliseconds: currentMs.round()),
                                  ),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                                Text(
                                  _formatDuration(total),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
              const SizedBox(height: 8),
              // 底部核心控制栏
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  IconButton(
                    tooltip: isShuffle
                        ? '随机播放'
                        : (isRepeatOne ? '单曲循环' : '列表循环'),
                    icon: Icon(
                      isShuffle
                          ? Icons.shuffle_rounded
                          : (isRepeatOne
                              ? Icons.repeat_one_rounded
                              : Icons.repeat_rounded),
                      color: (isShuffle || isRepeatOne)
                          ? cs.primary
                          : cs.onSurfaceVariant,
                    ),
                    onPressed: () async {
                      if (!isRepeatOne && !isShuffle) {
                        await player.setLoopMode(LoopMode.one);
                      } else if (isRepeatOne) {
                        await player.setLoopMode(LoopMode.all);
                        await player.setShuffleModeEnabled(true);
                      } else {
                        await player.setShuffleModeEnabled(false);
                        await player.setLoopMode(LoopMode.all);
                      }
                      if (mounted) setState(() {});
                    },
                  ),
                  IconButton(
                    tooltip: '上一首',
                    iconSize: 30,
                    onPressed: player.hasPrevious ? player.seekToPrevious : null,
                    icon: const Icon(Icons.skip_previous_rounded),
                  ),
                  FilledButton(
                    onPressed: _audio.toggle,
                    style: FilledButton.styleFrom(
                      shape: const CircleBorder(),
                      padding: const EdgeInsets.all(16),
                    ),
                    child: Icon(
                      player.playing
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      size: 32,
                    ),
                  ),
                  IconButton(
                    tooltip: '下一首',
                    iconSize: 30,
                    onPressed: player.hasNext ? player.seekToNext : null,
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                  IconButton(
                    tooltip: '播放列表',
                    icon: const Icon(Icons.queue_music_rounded),
                    onPressed: _showQueueSheet,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
