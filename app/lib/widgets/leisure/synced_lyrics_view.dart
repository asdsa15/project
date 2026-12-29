import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// 解析后的单行 LRC 同步歌词。
class LrcLine {
  const LrcLine(this.time, this.text);
  final Duration time;
  final String text;
}

/// 解析标准 LRC 歌词文本（支持多时间标签与 1~3 位毫秒）。
List<LrcLine> parseLrcLines(String raw) {
  final out = <LrcLine>[];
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
      out.add(LrcLine(Duration(minutes: min, seconds: sec, milliseconds: ms), text));
    }
  }
  out.sort((a, b) => a.time.compareTo(b.time));
  return out;
}

/// 二分查找当前播放进度对应的歌词行索引。
int findActiveLrcLine(List<LrcLine> lines, Duration pos) {
  if (lines.isEmpty) return -1;
  var lo = 0;
  var hi = lines.length - 1;
  var ans = -1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    if (lines[mid].time <= pos) {
      ans = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return ans;
}

/// v2.5.15 沉浸式同步歌词视图：
/// 1. 区分用户手动滚动与程序自动滚动，手滑后暂停自动跟随，绝不被下一句拉回；
/// 2. 暂停期间显示「回到当前歌词」悬浮按钮，点击平滑回位并恢复跟随（附静置自动恢复）；
/// 3. 基于每行真实布局高度（`Scrollable.ensureVisible`）定位，长折行歌词绝不累积漂移；
/// 4. 无边框卡片、上下边缘柔和渐隐，字色按背景明暗自动切换。
class SyncedLyricsView extends StatefulWidget {
  const SyncedLyricsView({
    super.key,
    required this.lines,
    required this.position,
    required this.isDarkBackground,
    this.plainLyrics = '',
    this.loading = false,
    this.onSeek,
    this.onRetryMatch,
    this.controller,
    this.autoResumeDelay = const Duration(seconds: 8),
    this.activeFontSize = 17.5,
  });

  /// 当前行高亮字号（沉浸播放页传 20，默认 17.5 保持既有调用一致）。
  final double activeFontSize;

  final List<LrcLine> lines;
  final Duration position;
  final bool isDarkBackground;
  final String plainLyrics;
  final bool loading;
  final ValueChanged<Duration>? onSeek;
  final VoidCallback? onRetryMatch;
  final ScrollController? controller;
  final Duration? autoResumeDelay;

  @override
  State<SyncedLyricsView> createState() => _SyncedLyricsViewState();
}

class _SyncedLyricsViewState extends State<SyncedLyricsView> {
  late ScrollController _scrollController;
  bool _ownsController = false;

  List<GlobalKey> _lineKeys = const <GlobalKey>[];
  int _lastActiveIndex = -1;
  bool _userScrolling = false;
  bool _programmaticScroll = false;
  Timer? _autoResumeTimer;

  @override
  void initState() {
    super.initState();
    if (widget.controller != null) {
      _scrollController = widget.controller!;
    } else {
      _scrollController = ScrollController();
      _ownsController = true;
    }
    _rebuildLineKeys();
  }

  @override
  void didUpdateWidget(covariant SyncedLyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (_ownsController) _scrollController.dispose();
      if (widget.controller != null) {
        _scrollController = widget.controller!;
        _ownsController = false;
      } else {
        _scrollController = ScrollController();
        _ownsController = true;
      }
    }
    if (!identical(oldWidget.lines, widget.lines) ||
        oldWidget.lines.length != widget.lines.length) {
      _rebuildLineKeys();
      _lastActiveIndex = -1;
      _userScrolling = false;
      _autoResumeTimer?.cancel();
    }
    _maybeFollowActiveLine();
  }

  @override
  void dispose() {
    _autoResumeTimer?.cancel();
    if (_ownsController) _scrollController.dispose();
    super.dispose();
  }

  void _rebuildLineKeys() {
    _lineKeys = List<GlobalKey>.generate(
      widget.lines.length,
      (_) => GlobalKey(),
      growable: false,
    );
  }

  void _maybeFollowActiveLine() {
    if (widget.lines.isEmpty) return;
    final activeIdx = findActiveLrcLine(widget.lines, widget.position);
    if (activeIdx < 0 || activeIdx == _lastActiveIndex) return;
    _lastActiveIndex = activeIdx;
    if (_userScrolling) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userScrolling) return;
      _scrollToLineIndex(activeIdx, animate: true);
    });
  }

  Future<void> _scrollToLineIndex(int idx, {bool animate = true}) async {
    if (idx < 0 || idx >= _lineKeys.length) return;
    final ctx = _lineKeys[idx].currentContext;
    if (ctx == null || !mounted) return;
    _programmaticScroll = true;
    try {
      await Scrollable.ensureVisible(
        ctx,
        alignment: 0.38,
        duration: animate ? const Duration(milliseconds: 280) : Duration.zero,
        curve: Curves.easeOutCubic,
      );
    } finally {
      if (mounted) {
        _programmaticScroll = false;
      }
    }
  }

  void _pauseFollowByUser() {
    if (!_userScrolling) {
      setState(() => _userScrolling = true);
    }
    _restartAutoResumeTimer();
  }

  void _restartAutoResumeTimer() {
    _autoResumeTimer?.cancel();
    final delay = widget.autoResumeDelay;
    if (delay == null) return;
    _autoResumeTimer = Timer(delay, () {
      if (!mounted || !_userScrolling) return;
      _resumeFollow();
    });
  }

  void _resumeFollow() {
    _autoResumeTimer?.cancel();
    setState(() => _userScrolling = false);
    final activeIdx = findActiveLrcLine(widget.lines, widget.position);
    if (activeIdx >= 0) {
      _lastActiveIndex = activeIdx;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrollToLineIndex(activeIdx, animate: true);
      });
    }
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (_programmaticScroll) return false;
    if (notification is ScrollStartNotification && notification.dragDetails != null) {
      _pauseFollowByUser();
    } else if (notification is ScrollUpdateNotification && notification.dragDetails != null) {
      _pauseFollowByUser();
    } else if (notification is UserScrollNotification &&
        notification.direction != ScrollDirection.idle) {
      _pauseFollowByUser();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final primaryText = widget.isDarkBackground ? Colors.white : const Color(0xFF1A1E24);
    final secondaryText = widget.isDarkBackground
        ? Colors.white.withValues(alpha: 0.56)
        : const Color(0xFF1A1E24).withValues(alpha: 0.54);

    if (widget.loading) {
      return Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            strokeWidth: 2.2,
            color: primaryText.withValues(alpha: 0.75),
          ),
        ),
      );
    }

    if (widget.lines.isEmpty && widget.plainLyrics.isNotEmpty) {
      return ShaderMask(
        shaderCallback: (bounds) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            Colors.transparent,
            Colors.black,
            Colors.black,
            Colors.transparent,
          ],
          stops: <double>[0.0, 0.08, 0.90, 1.0],
        ).createShader(bounds),
        blendMode: BlendMode.dstIn,
        child: SingleChildScrollView(
          controller: _scrollController,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 32),
          child: Text(
            widget.plainLyrics,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 15,
              height: 1.85,
              color: primaryText.withValues(alpha: 0.88),
            ),
          ),
        ),
      );
    }

    if (widget.lines.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.lyrics_outlined,
              size: 36,
              color: secondaryText,
            ),
            const SizedBox(height: 10),
            Text(
              '暂无同步歌词',
              style: TextStyle(fontSize: 14, color: secondaryText),
            ),
            if (widget.onRetryMatch != null) ...[
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: widget.onRetryMatch,
                style: TextButton.styleFrom(foregroundColor: primaryText),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('重新匹配歌词', style: TextStyle(fontSize: 12.5)),
              ),
            ],
          ],
        ),
      );
    }

    final activeIdx = findActiveLrcLine(widget.lines, widget.position);
    if (activeIdx >= 0 && activeIdx != _lastActiveIndex) {
      _lastActiveIndex = activeIdx;
      if (!_userScrolling) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_userScrolling) {
            _scrollToLineIndex(activeIdx, animate: true);
          }
        });
      }
    }

    return Stack(
      children: [
        ShaderMask(
          shaderCallback: (bounds) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              Colors.transparent,
              Colors.black,
              Colors.black,
              Colors.transparent,
            ],
            stops: <double>[0.0, 0.10, 0.88, 1.0],
          ).createShader(bounds),
          blendMode: BlendMode.dstIn,
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: SingleChildScrollView(
              key: const ValueKey('synced_lyrics_scroll'),
              controller: _scrollController,
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 72),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < widget.lines.length; i++)
                    InkWell(
                      key: _lineKeys[i],
                      borderRadius: BorderRadius.circular(10),
                      onTap: () {
                        widget.onSeek?.call(widget.lines[i].time);
                        _resumeFollow();
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 9,
                        ),
                        child: AnimatedDefaultTextStyle(
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOut,
                          style: TextStyle(
                            fontSize: i == activeIdx ? widget.activeFontSize : 14.5,
                            fontWeight:
                                i == activeIdx ? FontWeight.w700 : FontWeight.w400,
                            color: i == activeIdx ? primaryText : secondaryText,
                            height: 1.5,
                          ),
                          child: Text(
                            widget.lines[i].text,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (_userScrolling)
          Positioned(
            right: 12,
            bottom: 12,
            child: Material(
              color: widget.isDarkBackground
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(20),
              child: InkWell(
                key: const ValueKey('lyrics_resume_follow_btn'),
                borderRadius: BorderRadius.circular(20),
                onTap: _resumeFollow,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.my_location_rounded,
                        size: 15,
                        color: Colors.white,
                      ),
                      const SizedBox(width: 5),
                      const Text(
                        '回到当前歌词',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
