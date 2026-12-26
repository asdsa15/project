// 隐私边界（§6.2）测试共用：本机 OCR 预检替身，不依赖真实 ML Kit / 压缩插件。
//
// 说明：VisionPreprocessService 支持注入 ocrFn/compressFn；测试图片字节都很小
// （≤400KB），不会触发压缩插件，只需注入 OCR 结果即可模拟端侧预检。

import 'package:lifeos_app/services/vision_preprocess_service.dart';

/// 本机 OCR 成功识别出 [ocrText]（允许上传云端的内容，例如小票/账单）。
VisionPreprocessService allowedVisionPreprocess([
  String ocrText = '小票 苹果 12.50 元',
]) => VisionPreprocessService(ocrFn: (_, _) async => ocrText);

/// 本机 OCR 不可用 / 失败（ocrHint 为 null）：按 fail-closed 不得上传云端。
VisionPreprocessService failedVisionPreprocess() => VisionPreprocessService(
  ocrFn: (_, _) async => throw StateError('ML Kit unavailable'),
);

/// 本机 OCR 成功但内容敏感（例如药盒说明、证件号）。
VisionPreprocessService sensitiveVisionPreprocess([
  String ocrText = '阿莫西林胶囊 药品说明书',
]) => VisionPreprocessService(ocrFn: (_, _) async => ocrText);
