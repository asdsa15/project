// v1.8 识图 2.0：端侧预检（压缩 + 可选 OCR）
//
// 设计目标（方案 §3.3 / T18）：
//  - 上传前把图片迭代压缩到 ≤400KB（FlutterImageCompress.compressWithList，
//    逐级降质量 + 缩尺寸；记录 originalBytes / compressedBytes / quality）；
//  - 压缩插件缺失 / 平台通道异常时捕获并返回原图 + degraded=true（不阻塞识图）；
//  - 可选端侧 OCR（google_mlkit_text_recognition）：无 GMS / 无引擎 / 超时一律
//    优雅降级为 ocrHint=null，仍有云端 VLM 兜底；
//  - 构造器可注入 compressFn / ocrFn，单测不依赖真实插件。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path_provider/path_provider.dart';

/// 识图上传的体积上限：400KB。
const int kVisionMaxBytes = 400 * 1024;

/// 注入服务端 `ocr_hint` 的最大字符数（与 server `recognize.ts` 的 zod 上限一致）。
const int kVisionOcrHintMaxChars = 20000;

/// 端侧 OCR 的超时时间：无 GMS 设备上首次初始化引擎可能长时间无响应。
const Duration kVisionOcrTimeout = Duration(seconds: 12);

/// 压缩步骤：`quality` 为 0-100 的 JPEG 质量；`maxDimension` 作为
/// `minWidth/minHeight` 传给 [FlutterImageCompress.compressWithList]（插件按比例缩小，不放大）。
class VisionCompressStep {
  final int quality;
  final int maxDimension;

  const VisionCompressStep(this.quality, {required this.maxDimension});

  @override
  String toString() => 'VisionCompressStep(quality: $quality, maxDimension: $maxDimension)';
}

/// 默认压缩阶梯：先保画质（质量 85 / 长边 2048），逐步降质量与尺寸直到 ≤400KB。
/// 实际在 1-3 步内即可达标；后续档位用于弱网/大图兜底。
const List<VisionCompressStep> kDefaultVisionCompressSteps = <VisionCompressStep>[
  VisionCompressStep(85, maxDimension: 2048),
  VisionCompressStep(75, maxDimension: 1600),
  VisionCompressStep(65, maxDimension: 1440),
  VisionCompressStep(55, maxDimension: 1280),
  VisionCompressStep(45, maxDimension: 1080),
  VisionCompressStep(35, maxDimension: 960),
  VisionCompressStep(28, maxDimension: 800),
  VisionCompressStep(20, maxDimension: 640),
  VisionCompressStep(15, maxDimension: 480),
];

/// 可注入的压缩实现：返回压缩后的字节（null / 空表示该档位失败）。
typedef VisionCompressFn = Future<Uint8List?> Function(
  Uint8List bytes, {
  required int minWidth,
  required int minHeight,
  required int quality,
});

/// 可注入的端侧 OCR 实现：[filePath] 是原图路径提示（可能为空），失败返回 null 或抛异常。
typedef VisionOcrFn = Future<String?> Function(Uint8List bytes, String? filePath);

/// 读取图片字节失败（选图文件被系统回收等），不是压缩降级。
class VisionPreprocessException implements Exception {
  final String message;
  const VisionPreprocessException(this.message);

  @override
  String toString() => message;
}

/// 端侧预处理结果。
class VisionPreprocessResult {
  /// 最终用于上传的字节（JPEG；降级时为原图）。
  final Uint8List bytes;

  /// 原图路径提示（XFile.fromData 可能为空）。
  final String? filePath;

  /// 最终字节的 MIME。
  final String mimeType;

  /// 原图大小（字节）。
  final int originalBytes;

  /// 最终字节大小（字节）。
  final int compressedBytes;

  /// 最终采用的质量档（原图直传 / 降级时为 100）。
  final int quality;

  /// 是否发生降级（压缩插件异常 / 插件缺失 / 所有档位仍超限）。
  final bool degraded;

  /// 降级原因（degraded=true 时给出可读说明）。
  final String? degradedReason;

  /// 端侧 OCR 文本；无 GMS / 无引擎 / 超时 / 空文本时为 null。
  final String? ocrHint;

  /// OCR 失败的简短原因（不视为降级，云端 VLM 仍可用）。
  final String? ocrError;

  /// 实际尝试的压缩档位数。
  final int attempts;

  const VisionPreprocessResult({
    required this.bytes,
    required this.filePath,
    required this.mimeType,
    required this.originalBytes,
    required this.compressedBytes,
    required this.quality,
    required this.degraded,
    required this.degradedReason,
    required this.ocrHint,
    required this.ocrError,
    required this.attempts,
  });

  /// 压缩后体积是否 ≤ 上限。
  bool get withinLimit => compressedBytes <= kVisionMaxBytes;

  /// 是否有 OCR 文本。
  bool get hasOcrHint => ocrHint != null && ocrHint!.trim().isNotEmpty;

  /// 压缩比（压缩后 / 原图；原图为空时为 1）。
  double get ratio => originalBytes <= 0 ? 1 : compressedBytes / originalBytes;
}

/// 按文件名 / MIME 推断图片 MIME（仅在降级直传原图时使用）。
String resolveVisionMime({String? name, String? mimeType}) {
  final m = (mimeType ?? '').trim().toLowerCase();
  if (m.startsWith('image/')) return m;
  final n = (name ?? '').trim().toLowerCase();
  if (n.endsWith('.png')) return 'image/png';
  if (n.endsWith('.webp')) return 'image/webp';
  if (n.endsWith('.heic') || n.endsWith('.heif')) return 'image/heic';
  if (n.endsWith('.gif')) return 'image/gif';
  if (n.endsWith('.bmp')) return 'image/bmp';
  return 'image/jpeg';
}

String _shortError(Object e) {
  var s = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (s.length > 120) s = '${s.substring(0, 120)}…';
  return s;
}

Future<Uint8List?> _defaultVisionCompress(
  Uint8List bytes, {
  required int minWidth,
  required int minHeight,
  required int quality,
}) async {
  final out = await FlutterImageCompress.compressWithList(
    bytes,
    minWidth: minWidth,
    minHeight: minHeight,
    quality: quality,
    format: CompressFormat.jpeg,
  );
  return out;
}

/// 默认端侧 OCR：ML Kit 中文文本识别（chinese 脚本同时支持中英文与数字）。
/// 任何异常（无 GMS / 引擎未下载 / 平台通道缺失）都返回 null。
Future<String?> _defaultVisionOcr(Uint8List bytes, String? filePath) async {
  TextRecognizer? recognizer;
  File? tempFile;
  try {
    final path = (filePath ?? '').trim();
    InputImage input;
    if (path.isNotEmpty && File(path).existsSync()) {
      input = InputImage.fromFilePath(path);
    } else {
      // XFile.fromData（或 path 不可读）时落临时文件，ML Kit 的 fromFilePath 兼容性最好。
      final dir = await getTemporaryDirectory();
      tempFile = File('${dir.path}/lifeos_ocr_${DateTime.now().microsecondsSinceEpoch}.jpg');
      await tempFile.writeAsBytes(bytes, flush: true);
      input = InputImage.fromFilePath(tempFile.path);
    }
    recognizer = TextRecognizer(script: TextRecognitionScript.chinese);
    final recognized = await recognizer.processImage(input);
    final text = recognized.text.trim();
    return text.isEmpty ? null : text;
  } catch (_) {
    return null;
  } finally {
    try {
      await recognizer?.close();
    } catch (_) {
      // 忽略关闭异常
    }
    try {
      if (tempFile != null && tempFile.existsSync()) await tempFile.delete();
    } catch (_) {
      // 忽略临时文件清理异常
    }
  }
}

/// 端侧图片预处理服务（无状态，可复用；每次 [process] 独立）。
class VisionPreprocessService {
  final VisionCompressFn _compressFn;
  final VisionOcrFn? _ocrFn;

  /// 目标体积上限，默认 [kVisionMaxBytes]（400KB）。
  final int maxBytes;

  /// 是否启用端侧 OCR（默认启用；关闭后不调用 ocrFn，ocrHint 恒为 null）。
  final bool enableOcr;

  /// 压缩阶梯。
  final List<VisionCompressStep> steps;

  /// OCR 超时时间。
  final Duration ocrTimeout;

  VisionPreprocessService({
    VisionCompressFn? compressFn,
    VisionOcrFn? ocrFn,
    this.maxBytes = kVisionMaxBytes,
    this.enableOcr = true,
    List<VisionCompressStep>? steps,
    this.ocrTimeout = kVisionOcrTimeout,
  })  : assert(maxBytes > 0),
        _compressFn = compressFn ?? _defaultVisionCompress,
        _ocrFn = ocrFn ?? _defaultVisionOcr,
        steps = List<VisionCompressStep>.unmodifiable(steps ?? kDefaultVisionCompressSteps);

  /// 读取 [file] 并预处理。
  ///
  /// 仅当无法读取文件字节时抛 [VisionPreprocessException]；压缩 / OCR 的平台异常
  /// 均被捕获并体现在返回值（degraded / ocrHint=null）中。
  Future<VisionPreprocessResult> process(XFile file, {bool? ocr}) async {
    Uint8List bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (e) {
      throw VisionPreprocessException('读取图片失败：${_shortError(e)}');
    }
    return processBytes(
      bytes,
      name: file.name,
      mimeType: file.mimeType,
      filePath: file.path,
      ocr: ocr,
    );
  }

  /// 直接处理内存字节（单测 / 相册返回内存数据时使用）。
  ///
  /// [ocr] 为空时跟随 [enableOcr]；显式 false 可跳过端侧 OCR。
  Future<VisionPreprocessResult> processBytes(
    Uint8List bytes, {
    String? name,
    String? mimeType,
    String? filePath,
    bool? ocr,
  }) async {
    final originalBytes = bytes.length;
    if (originalBytes == 0) {
      throw const VisionPreprocessException('图片内容为空，无法识别');
    }
    final originalMime = resolveVisionMime(name: name, mimeType: mimeType);
    final doOcr = ocr ?? enableOcr;

    // 已达标：原图直传，不做无谓重编码（避免画质损失与额外耗时）。
    if (originalBytes <= maxBytes) {
      return _finish(
        bytes: bytes,
        mimeType: originalMime,
        originalBytes: originalBytes,
        quality: 100,
        attempts: 0,
        degraded: false,
        degradedReason: null,
        filePath: filePath,
        doOcr: doOcr,
      );
    }

    Uint8List? best;
    var bestQuality = 100;
    var tried = 0;
    Object? lastError;
    for (final step in steps) {
      tried++;
      try {
        final out = await _compressFn(
          bytes,
          minWidth: step.maxDimension,
          minHeight: step.maxDimension,
          quality: step.quality,
        );
        if (out == null || out.isEmpty) {
          lastError = StateError('压缩插件返回空数据');
          continue;
        }
        if (best == null || out.length < best.length) {
          best = out;
          bestQuality = step.quality;
        }
        if (out.length <= maxBytes) {
          return await _finish(
            bytes: out,
            mimeType: 'image/jpeg',
            originalBytes: originalBytes,
            quality: step.quality,
            attempts: tried,
            degraded: false,
            degradedReason: null,
            filePath: filePath,
            doOcr: doOcr,
          );
        }
      } catch (e) {
        // 插件缺失（MissingPluginException）/ 平台通道异常：记录后尝试下一档；全失败则降级。
        lastError = e;
      }
    }

    if (best == null) {
      return _finish(
        bytes: bytes,
        mimeType: originalMime,
        originalBytes: originalBytes,
        quality: 100,
        attempts: tried,
        degraded: true,
        degradedReason: '端侧压缩不可用，已改用原图上传（${_shortError(lastError ?? '未知错误')}）',
        filePath: filePath,
        doOcr: doOcr,
      );
    }

    // 所有档位都压不到上限内：上传尝试过的最小结果，并标记降级便于 UI 提示。
    final bestBytes = best;
    final tooLarge = bestBytes.length > maxBytes;
    return _finish(
      bytes: bestBytes,
      mimeType: 'image/jpeg',
      originalBytes: originalBytes,
      quality: bestQuality,
      attempts: tried,
      degraded: tooLarge,
      degradedReason: tooLarge
          ? '已尝试 $tried 档压缩仍大于 ${(maxBytes / 1024).round()}KB，已上传最小结果 ${formatVisionKb(bestBytes.length)}'
          : null,
      filePath: filePath,
      doOcr: doOcr,
    );
  }

  Future<VisionPreprocessResult> _finish({
    required Uint8List bytes,
    required String mimeType,
    required int originalBytes,
    required int quality,
    required int attempts,
    required bool degraded,
    required String? degradedReason,
    required String? filePath,
    required bool doOcr,
  }) async {
    String? hint;
    String? ocrError;
    final ocrFn = _ocrFn;
    if (doOcr && ocrFn != null) {
      try {
        final raw = await ocrFn(bytes, filePath).timeout(ocrTimeout);
        final text = raw?.trim() ?? '';
        if (text.isNotEmpty) {
          hint = text.length > kVisionOcrHintMaxChars ? text.substring(0, kVisionOcrHintMaxChars) : text;
        }
      } catch (e) {
        // 无 GMS / 引擎未下载 / 超时：优雅降级，不视为失败。
        ocrError = _shortError(e);
      }
    }
    return VisionPreprocessResult(
      bytes: bytes,
      filePath: filePath,
      mimeType: mimeType,
      originalBytes: originalBytes,
      compressedBytes: bytes.length,
      quality: quality,
      degraded: degraded,
      degradedReason: degradedReason,
      ocrHint: hint,
      ocrError: ocrError,
      attempts: attempts,
    );
  }
}

/// 人类可读的 KB 文本（≥100KB 取整，否则保留 1 位小数），用于拍一拍页预览与降级提示。
String formatVisionKb(int bytes) {
  final kb = bytes / 1024;
  if (kb >= 100) return '${kb.round()}KB';
  return '${kb.toStringAsFixed(1)}KB';
}
