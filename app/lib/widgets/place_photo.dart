// 足迹照片组件：网络图片占位/降级、联网代表图卡片、全屏看图。

import 'package:flutter/material.dart';

import '../services/api_client.dart';
import 'place_services.dart';

const _kTeal = Color(0xFF0F766E);
const _kTealLight = Color(0xFF14B8A6);

/// 带渐变占位与错误兜底的网络图片。
/// 上传图若为相对路径会先拼成绝对 URL 并带 X-API-Key；外链不带认证头。
class PlaceImage extends StatelessWidget {
  final String url;
  final LifeOsApiClient client;
  final BoxFit fit;
  final double? width;
  final double? height;
  final BorderRadius? borderRadius;
  final Widget? fallbackIcon;
  final bool showErrorIcon;

  const PlaceImage({
    super.key,
    required this.url,
    required this.client,
    this.fit = BoxFit.cover,
    this.width,
    this.height,
    this.borderRadius,
    this.fallbackIcon,
    this.showErrorIcon = true,
  });

  @override
  Widget build(BuildContext context) {
    final resolved = resolvePlaceImageUrl(client, url);
    final radius = borderRadius ?? BorderRadius.zero;
    Widget placeholder({bool failed = false}) {
      return Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          borderRadius: radius,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: failed
                ? const [Color(0xFFE2E8F0), Color(0xFFCBD5E1)]
                : const [Color(0xFFCCFBF1), Color(0xFFE0F2FE)],
          ),
        ),
        alignment: Alignment.center,
        child: showErrorIcon
            ? Icon(
                failed ? Icons.image_not_supported_outlined : Icons.photo_outlined,
                size: 26,
                color: failed ? const Color(0xFF64748B) : _kTealLight,
              )
            : null,
      );
    }

    if (resolved.isEmpty) {
      return ClipRRect(borderRadius: radius, child: placeholder(failed: true));
    }
    final image = Image.network(
      resolved,
      fit: fit,
      width: width,
      height: height,
      headers: placeImageHeaders(client, resolved),
      gaplessPlayback: true,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded || frame != null) return child;
        return placeholder();
      },
      errorBuilder: (context, error, stackTrace) => placeholder(failed: true),
    );
    return radius == BorderRadius.zero ? image : ClipRRect(borderRadius: radius, child: image);
  }
}

/// 联网代表图片卡片：加载中骨架 → 图片 + 来源标注；无图/失败时优雅占位并可重试。
class PlacePhotoCard extends StatefulWidget {
  final LifeOsApiClient client;
  final String name;
  final String province;
  final double height;
  final bool rounded;

  const PlacePhotoCard({
    super.key,
    required this.client,
    required this.name,
    this.province = '',
    this.height = 178,
    this.rounded = true,
  });

  @override
  State<PlacePhotoCard> createState() => _PlacePhotoCardState();
}

class _PlacePhotoCardState extends State<PlacePhotoCard> {
  PlaceApi? _api;
  PlacePhotoResult? _result;
  bool _loading = true;
  int _requestSeq = 0;

  @override
  void initState() {
    super.initState();
    _api = PlaceApi(widget.client);
    _load();
  }

  @override
  void didUpdateWidget(covariant PlacePhotoCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.name != widget.name || oldWidget.province != widget.province) {
      _load();
    }
  }

  Future<void> _load() async {
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _result = null;
    });
    final result = await _api!.placePhoto(widget.name, province: widget.province);
    if (!mounted || seq != _requestSeq) return;
    setState(() {
      _loading = false;
      _result = result;
    });
  }

  @override
  void dispose() {
    _requestSeq++;
    _api?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final radius = widget.rounded ? BorderRadius.circular(14) : BorderRadius.zero;
    final photo = _result?.photo;
    Widget body;
    if (_loading) {
      body = Container(
        height: widget.height,
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFCCFBF1), Color(0xFFE0F2FE)],
          ),
          borderRadius: radius,
        ),
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: const [
            SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.2, color: _kTeal)),
            SizedBox(height: 8),
            Text('正在联网寻找城市代表图…', style: TextStyle(fontSize: 12, color: Color(0xFF0F766E))),
          ],
        ),
      );
    } else if (photo != null) {
      body = ClipRRect(
        borderRadius: radius,
        child: SizedBox(
          height: widget.height,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: [
              PlaceImage(url: photo.imageUrl, client: widget.client),
              // 底部渐变遮罩 + 来源标注（版权提示：图片来源为公开站点搜索结果，仅作旅行氛围展示）。
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 18, 8, 7),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Color(0xAA0F172A)],
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.photo_camera_back_outlined, size: 13, color: Colors.white70),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '图源：${photo.attribution}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.w500),
                        ),
                      ),
                      Tooltip(
                        message: '图片来自公开站点搜索结果，版权归原作者及来源站点所有，仅作城市氛围展示',
                        child: Icon(Icons.info_outline_rounded, size: 14, color: Colors.white.withValues(alpha: 0.8)),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      final msg = _result?.error ?? '暂未找到「${widget.name}」的代表图片';
      body = Container(
        height: widget.height,
        width: double.infinity,
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFE0F2FE), Color(0xFFF0FDFA)],
          ),
          borderRadius: radius,
          border: Border.all(color: const Color(0xFFBAE6FD), width: 1),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.landscape_outlined, size: 34, color: Color(0xFF38BDF8)),
            const SizedBox(height: 6),
            Text(
              msg,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: Color(0xFF475569)),
            ),
            const SizedBox(height: 4),
            TextButton.icon(
              onPressed: _load,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: _kTeal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const Text('重试联网搜图', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      );
    }
    return body;
  }
}

/// 全屏看图：左右滑动切换、双指缩放、计数器与关闭按钮。
Future<void> showTripPhotoViewer(
  BuildContext context, {
  required List<String> urls,
  required LifeOsApiClient client,
  int initialIndex = 0,
  String? title,
}) {
  final clean = urls.where((e) => e.trim().isNotEmpty).toList(growable: false);
  if (clean.isEmpty) return Future.value();
  final start = initialIndex.clamp(0, clean.length - 1);
  return Navigator.of(context).push(
    PageRouteBuilder<void>(
      opaque: true,
      barrierColor: Colors.black,
      transitionDuration: const Duration(milliseconds: 180),
      reverseTransitionDuration: const Duration(milliseconds: 150),
      pageBuilder: (ctx, animation, secondaryAnimation) {
        return _TripPhotoViewer(urls: clean, client: client, initialIndex: start, title: title);
      },
      transitionsBuilder: (ctx, animation, secondaryAnimation, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}

class _TripPhotoViewer extends StatefulWidget {
  final List<String> urls;
  final LifeOsApiClient client;
  final int initialIndex;
  final String? title;

  const _TripPhotoViewer({
    required this.urls,
    required this.client,
    required this.initialIndex,
    this.title,
  });

  @override
  State<_TripPhotoViewer> createState() => _TripPhotoViewerState();
}

class _TripPhotoViewerState extends State<_TripPhotoViewer> {
  late final PageController _controller;
  late int _index;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex;
    _controller = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final topPad = MediaQuery.of(context).padding.top;
    return Scaffold(
      backgroundColor: const Color(0xFF0B1220),
      body: Stack(
        children: [
          PageView.builder(
            controller: _controller,
            itemCount: widget.urls.length,
            onPageChanged: (i) => setState(() => _index = i),
            itemBuilder: (context, i) {
              return Center(
                child: InteractiveViewer(
                  minScale: 1,
                  maxScale: 4,
                  child: PlaceImage(
                    url: widget.urls[i],
                    client: widget.client,
                    fit: BoxFit.contain,
                    showErrorIcon: true,
                    fallbackIcon: const Icon(Icons.broken_image_outlined, color: Colors.white54, size: 48),
                  ),
                ),
              );
            },
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Padding(
              padding: EdgeInsets.only(top: topPad + 6, left: 6, right: 6),
              child: Row(
                children: [
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                  ),
                  Expanded(
                    child: Text(
                      widget.urls.length > 1
                          ? '${widget.title ?? '旅行照片'} · ${_index + 1}/${widget.urls.length}'
                          : (widget.title ?? '旅行照片'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (widget.urls.length > 1)
            Positioned(
              bottom: 22,
              left: 0,
              right: 0,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < widget.urls.length; i++)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      width: i == _index ? 18 : 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: i == _index ? Colors.white : Colors.white38,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
