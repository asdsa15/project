// 足迹 F4 年度短片导出器（能力边界如实标注）：
//
// - 项目当前没有任何视频编码依赖 / 原生 MediaCodec 封装，本轮不新增 pub 依赖、
//   不改 Kotlin，因此 **不产出 MP4**。年度短片先落地为「分镜帧序列（PNG）+
//   storyboard.json」：可直接查看 / 后续交给外部工具合成视频，长图导出照旧保留。
// - [AnnualFilmExporter] 是导出接口；[AnnualFilmStoryboardExporter] 是可用实现。
//   真实渲染默认用 dart:ui 把每个分镜画成 PNG；测试 / 低配可注入 renderer。
// - 临时文件：导出先写入应用临时目录下 `lifeos_annual_film_<时间戳>/`；
//   取消或关闭预览时调用 [discardAnnualFilmExport] 删除；用户点「保存」时
//   [saveAnnualFilmExport] 复制到文档目录后再删除临时目录；
//   [cleanupAnnualFilmTempRoot] 清理历史残留的临时目录（保留已保存的输出）。

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/travel_film.dart';

/// 临时导出目录前缀（历史清理只认这个前缀）。
const String kAnnualFilmTempPrefix = 'lifeos_annual_film_';

/// 单帧渲染函数：slide 内容 + 像素尺寸 + 序号 → PNG 字节。
typedef AnnualFilmFrameRenderer = Future<Uint8List> Function(
  AnnualFilmSlide slide,
  int width,
  int height,
  int index,
);

class AnnualFilmExportResult {
  AnnualFilmExportResult({
    required this.jobDir,
    required this.framePaths,
    required this.manifestPath,
    required this.formatLabel,
    required this.producesVideo,
    required this.width,
    required this.height,
    required this.slideCount,
  });

  /// 导出所在目录（默认是临时作业目录，保存后由 savedPath 指向文档目录）。
  final String jobDir;
  final List<String> framePaths;
  final String manifestPath;

  /// 如实说明格式：如「分镜帧序列（PNG）+ storyboard.json（非 MP4）」。
  final String formatLabel;

  /// 是否真正的视频编码输出（当前实现恒为 false）。
  final bool producesVideo;
  final int width;
  final int height;
  final int slideCount;

  /// 是否已另存到文档目录（true 时删除临时目录不影响输出）。
  bool get saved => savedPath != null && savedPath!.isNotEmpty;
  String? savedPath;
}

/// 年度短片导出接口。
abstract class AnnualFilmExporter {
  String get id;
  String get label;

  /// 输出格式说明（必须如实写明是否视频）。
  String get formatLabel;

  /// 是否产出可播放视频文件（当前无视频编码器 → false）。
  bool get producesVideo;

  Future<AnnualFilmExportResult> export(
    AnnualFilm film, {
    AnnualFilmQuality? quality,
    Directory? rootDir,
    AnnualFilmFrameRenderer? renderer,
    String? jobName,
  });
}

/// 默认实现：分镜帧序列（PNG）+ storyboard.json。不是 MP4。
class AnnualFilmStoryboardExporter implements AnnualFilmExporter {
  const AnnualFilmStoryboardExporter();

  @override
  String get id => 'storyboard_png_frames';

  @override
  String get label => '分镜帧序列';

  @override
  String get formatLabel => '分镜帧序列（PNG）+ storyboard.json（非 MP4，未接入视频编码）';

  @override
  bool get producesVideo => false;

  @override
  Future<AnnualFilmExportResult> export(
    AnnualFilm film, {
    AnnualFilmQuality? quality,
    Directory? rootDir,
    AnnualFilmFrameRenderer? renderer,
    String? jobName,
  }) async {
    final q = quality ?? film.selection.quality;
    final size = annualFilmFrameSize(q);
    final root = rootDir ?? await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final name = (jobName != null && jobName.trim().isNotEmpty)
        ? '${kAnnualFilmTempPrefix}${jobName.trim()}'
        : '${kAnnualFilmTempPrefix}$stamp';
    final jobDir = Directory('${root.path}${Platform.pathSeparator}$name');
    if (await jobDir.exists()) {
      await deleteAnnualFilmDirectory(jobDir);
    }
    await jobDir.create(recursive: true);
    final render = renderer ?? renderAnnualFilmSlidePng;
    final frames = <String>[];
    final manifestSlides = <Map<String, dynamic>>[];
    try {
      for (var i = 0; i < film.slides.length; i++) {
        final slide = film.slides[i];
        final bytes = await render(slide, size.w, size.h, i);
        final file = File('${jobDir.path}${Platform.pathSeparator}frame_${i.toString().padLeft(2, '0')}.png');
        await file.writeAsBytes(bytes, flush: true);
        frames.add(file.path);
        manifestSlides.add(<String, dynamic>{
          'index': i,
          'id': slide.id,
          'kind': slide.kind,
          'title': slide.title,
          'subtitle': slide.subtitle,
          'lines': slide.lines,
          'photoCount': slide.photoUrls.length,
          'durationMs': slide.durationMs,
          'frame': file.uri.pathSegments.last,
        });
      }
      final manifest = <String, dynamic>{
        'schema': 1,
        'format': 'png_frame_sequence',
        'video': false,
        'note': formatLabel,
        'generatedAt': DateTime.now().toIso8601String(),
        'year': film.year,
        'scope': film.scopeLabel,
        'selection': <String, dynamic>{
          'view': film.selection.view,
          'year': film.selection.year,
          'includePhotos': film.selection.includePhotos,
          'includeNotes': film.selection.includeNotes,
          'includeMemories': film.selection.includeMemories,
          'quality': film.selection.quality.name,
        },
        'stats': <String, dynamic>{
          'tripCount': film.tripCount,
          'cityCount': film.stats.cityCount,
          'provinceCount': film.stats.provinceCount,
          'countryCount': film.stats.countryCount,
          'stayDays': film.stats.totalStayDays,
          'mileageKm': film.stats.totalMileageKm,
          'mileageEstimated': film.estimatedMileage,
          'streakDays': film.stats.longestStreakDays,
        },
        'width': size.w,
        'height': size.h,
        'totalDurationMs': film.totalDurationMs,
        'slides': manifestSlides,
      };
      final manifestFile = File('${jobDir.path}${Platform.pathSeparator}storyboard.json');
      await manifestFile.writeAsString(const JsonEncoder.withIndent('  ').convert(manifest), flush: true);
      return AnnualFilmExportResult(
        jobDir: jobDir.path,
        framePaths: List<String>.unmodifiable(frames),
        manifestPath: manifestFile.path,
        formatLabel: formatLabel,
        producesVideo: false,
        width: size.w,
        height: size.h,
        slideCount: film.slides.length,
      );
    } catch (_) {
      // 导出中途失败：清理半成品，避免留下孤儿临时目录。
      await deleteAnnualFilmDirectory(jobDir);
      rethrow;
    }
  }
}

/// 工厂：默认导出器（分镜帧序列）。后续若接入原生视频编码，只需在此替换实现。
AnnualFilmExporter defaultAnnualFilmExporter() => const AnnualFilmStoryboardExporter();

/// 递归删除临时作业目录；不存在时忽略。
Future<void> deleteAnnualFilmDirectory(Directory dir) async {
  try {
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {
    // 清理失败不阻断取消 / 关闭流程。
  }
}

/// 取消或关闭预览：删除尚未保存的临时作业目录。
Future<void> discardAnnualFilmExport(AnnualFilmExportResult? result) async {
  if (result == null) return;
  // 已保存时输出在文档目录（savedPath），这里只删临时作业目录；未保存则全部丢弃。
  await deleteAnnualFilmDirectory(Directory(result.jobDir));
}

/// 保存到文档目录：复制整个作业目录，成功后删除临时目录并记录 savedPath。
Future<String> saveAnnualFilmExport(
  AnnualFilmExportResult result, {
  Directory? documentsDir,
}) async {
  final docs = documentsDir ?? await getApplicationDocumentsDirectory();
  final source = Directory(result.jobDir);
  if (!await source.exists()) return result.savedPath ?? '';
  final baseName = source.uri.pathSegments.where((s) => s.isNotEmpty).last;
  final target = Directory('${docs.path}${Platform.pathSeparator}$baseName');
  if (await target.exists()) await deleteAnnualFilmDirectory(target);
  await target.create(recursive: true);
  await for (final entity in source.list(recursive: false, followLinks: false)) {
    if (entity is File) {
      final fileName = entity.uri.pathSegments.last;
      await entity.copy('${target.path}${Platform.pathSeparator}$fileName');
    }
  }
  await deleteAnnualFilmDirectory(source);
  result.savedPath = target.path;
  return target.path;
}

/// 清理临时根目录下遗留的 `lifeos_annual_film_*` 目录（keep 列表里的保留）。
Future<int> cleanupAnnualFilmTempRoot(
  Directory root, {
  Set<String> keep = const <String>{},
}) async {
  var removed = 0;
  try {
    if (!await root.exists()) return 0;
    await for (final entity in root.list(recursive: false, followLinks: false)) {
      if (entity is! Directory) continue;
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!name.startsWith(kAnnualFilmTempPrefix)) continue;
      if (keep.any((k) => entity.path == k || name == k)) continue;
      try {
        await entity.delete(recursive: true);
        removed++;
      } catch (_) {
        // 单个目录清理失败不影响其他。
      }
    }
  } catch (_) {
    // 目录不可读时视为没有残留。
  }
  return removed;
}

/// 默认帧渲染：用 dart:ui 把分镜画成 PNG（不加载网络图片，照片用占位块 + 数量）。
Future<Uint8List> renderAnnualFilmSlidePng(
  AnnualFilmSlide slide,
  int width,
  int height,
  int index,
) async {
  final w = width.toDouble();
  final h = height.toDouble();
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, w, h));
  canvas.drawRect(
    Rect.fromLTWH(0, 0, w, h),
    Paint()
      ..shader = ui.Gradient.linear(
        Offset.zero,
        Offset(w, h),
        const <Color>[Color(0xFF0F172A), Color(0xFF1E293B)],
      ),
  );
  // 装饰光晕 + 底部强调条。
  canvas.drawCircle(Offset(w * 0.86, h * 0.14), w * 0.24, Paint()..color = const Color(0x22F59E0B));
  canvas.drawCircle(Offset(w * 0.1, h * 0.88), w * 0.2, Paint()..color = const Color(0x1F38BDF8));

  var y = h * 0.1;
  void paintText(
    String text, {
    required double size,
    required Color color,
    FontWeight weight = FontWeight.w600,
    int maxLines = 3,
  }) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(fontSize: size, fontWeight: weight, color: color, height: 1.32),
      ),
      textDirection: TextDirection.ltr,
      maxLines: maxLines,
      ellipsis: '…',
    )..layout(maxWidth: w * 0.84);
    tp.paint(canvas, Offset(w * 0.08, y));
    y += tp.height + h * 0.016;
  }

  paintText(slide.title, size: w * 0.085, color: const Color(0xFFFFFFFF), weight: FontWeight.w900, maxLines: 2);
  if (slide.subtitle.isNotEmpty) {
    paintText(slide.subtitle, size: w * 0.045, color: const Color(0xFFFBBF24), weight: FontWeight.w800, maxLines: 2);
  }
  y += h * 0.01;
  for (final line in slide.lines) {
    if (y > h * 0.78) break;
    paintText(line, size: w * 0.041, color: const Color(0xFFE2E8F0), maxLines: 3);
  }
  if (slide.photoUrls.isNotEmpty && y < h * 0.8) {
    final count = slide.photoUrls.length;
    final boxW = w * 0.24;
    final boxH = boxW * 1.15;
    final top = (h * 0.82 - boxH).clamp(h * 0.55, h * 0.82);
    for (var i = 0; i < count && i < 3; i++) {
      final left = w * 0.08 + i * (boxW + w * 0.04);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(left, top, boxW, boxH),
        Radius.circular(w * 0.03),
      );
      canvas.drawRRect(rect, Paint()..color = const Color(0x33FFFFFF));
      canvas.drawCircle(Offset(left + boxW / 2, top + boxH / 2), boxW * 0.16, Paint()..color = const Color(0x66F59E0B));
    }
  }
  final footer = TextPainter(
    text: TextSpan(
      text: 'LifeOS 年度回顾 · ${index + 1}/${slide.id}',
      style: TextStyle(fontSize: w * 0.03, color: const Color(0x99CBD5E1), fontWeight: FontWeight.w600),
    ),
    textDirection: TextDirection.ltr,
    maxLines: 1,
    ellipsis: '…',
  )..layout(maxWidth: w * 0.84);
  footer.paint(canvas, Offset(w * 0.08, h * 0.94));

  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List() ?? Uint8List(0);
  } finally {
    image.dispose();
    picture.dispose();
  }
}
