// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

import '../../services/leisure_store.dart';
import 'home_template_headers.dart';

/// 首页「随听随读」模板的最近听读卡片。
///
/// 负责读取当前成员的最近一条听读记录并区分 读取中 / 读取失败 / 空态：
/// - 读取中显示「正在读取最近听读…」，不再误显示成「还没有内容」；
/// - 读取失败显示可重试的失败提示（重试按钮由 [LeisureContinueCard.onRetry] 渲染）；
/// - 本地媒体库变化（[LeisureDatabase.revision]）或切换成员时自动重新读取。
///
/// [loadLatest] 与 [revision] 仅用于测试注入，默认走 [LeisureDatabase.instance]。
class HomeLeisureContinue extends StatefulWidget {
  const HomeLeisureContinue({
    super.key,
    required this.memberScope,
    required this.backgroundColor,
    required this.borderColor,
    required this.accentColor,
    required this.inkColor,
    required this.secondaryInkColor,
    required this.onOpenReader,
    required this.onOpenMusic,
    this.onSwitchToDaily,
    this.loadLatest,
    this.revision,
  });

  final String memberScope;
  final Color backgroundColor;
  final Color borderColor;
  final Color accentColor;
  final Color inkColor;
  final Color secondaryInkColor;

  /// 打开本地阅读器；参数为当前最近条目（可能为 null，表示读取中或失败）。
  final ValueChanged<LeisureMediaItem?> onOpenReader;

  /// 打开本地音乐；参数为当前最近条目（可能为 null）。
  final ValueChanged<LeisureMediaItem?> onOpenMusic;

  final VoidCallback? onSwitchToDaily;
  final Future<LeisureMediaItem?> Function(String memberScope)? loadLatest;
  final Listenable? revision;

  @override
  State<HomeLeisureContinue> createState() => _HomeLeisureContinueState();
}

class _HomeLeisureContinueState extends State<HomeLeisureContinue> {
  LeisureMediaItem? _item;
  Object? _error;
  bool _loading = true;
  Future<LeisureMediaItem?>? _pending;
  Listenable? _listening;

  Future<LeisureMediaItem?> _fetchLatest(String scope) {
    final loader = widget.loadLatest;
    if (loader != null) return loader(scope);
    return LeisureDatabase.instance.latestItem(scope);
  }

  Listenable _revisionListenable() =>
      widget.revision ?? LeisureDatabase.instance.revision;

  @override
  void initState() {
    super.initState();
    _listening = _revisionListenable();
    _listening!.addListener(_handleLibraryChanged);
    _load();
  }

  @override
  void didUpdateWidget(covariant HomeLeisureContinue oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextRevision = _revisionListenable();
    if (!identical(nextRevision, _listening)) {
      _listening?.removeListener(_handleLibraryChanged);
      _listening = nextRevision;
      _listening!.addListener(_handleLibraryChanged);
    }
    if (oldWidget.memberScope != widget.memberScope ||
        oldWidget.loadLatest != widget.loadLatest) {
      _load();
    }
  }

  @override
  void dispose() {
    _listening?.removeListener(_handleLibraryChanged);
    super.dispose();
  }

  void _handleLibraryChanged() {
    if (!mounted) return;
    setState(_load);
  }

  void _retry() {
    setState(_load);
  }

  /// 发起一次读取；只认最后一次请求的结果，避免旧请求覆盖新状态。
  void _load() {
    final future = _fetchLatest(widget.memberScope);
    _pending = future;
    _loading = true;
    _error = null;
    _item = null;
    future.then(
      (LeisureMediaItem? item) {
        if (!mounted || !identical(_pending, future)) return;
        setState(() {
          _loading = false;
          _item = item;
        });
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!mounted || !identical(_pending, future)) return;
        setState(() {
          _loading = false;
          _error = error;
        });
      },
    );
  }

  String _subtitleFor(LeisureMediaItem item) {
    if (item.mediaType == 'music') {
      final minutes = item.positionMs ~/ 60000;
      final seconds = (item.positionMs ~/ 1000 % 60).toString().padLeft(2, '0');
      return '音乐 · $minutes:$seconds';
    }
    return '阅读 · 第 ${item.chapterIndex + 1} 章';
  }

  @override
  Widget build(BuildContext context) {
    final item = _loading ? null : _item;
    final hasError = !_loading && _error != null;
    return LeisureContinueCard(
      title: item?.displayName,
      music: item?.mediaType == 'music',
      subtitle: item == null ? null : _subtitleFor(item),
      isLoading: _loading,
      errorText: hasError ? '本地内容暂时读不出来，请点重试' : null,
      onRetry: hasError ? _retry : null,
      backgroundColor: widget.backgroundColor,
      borderColor: widget.borderColor,
      accentColor: widget.accentColor,
      inkColor: widget.inkColor,
      secondaryInkColor: widget.secondaryInkColor,
      onOpenReader: () => widget.onOpenReader(item),
      onOpenMusic: () => widget.onOpenMusic(item),
      onSwitchToDaily: widget.onSwitchToDaily,
    );
  }
}
