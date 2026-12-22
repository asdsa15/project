// LifeOS v2.4 · M8 外部应用交接（漫画 / 本地视频 / 文件互传）。
//
// 约束（方案 §4.3 M8）：
//  - 仅标记为「外部打开」，绝不标记为已内置漫画、视频或跨端传输；
//  - 调起失败时返回明确结果，由界面保留复制路径/地址提示。
import 'dart:io';

import 'package:url_launcher/url_launcher.dart';

enum ExternalOpenCategory {
  comic('漫画', '外部打开'),
  video('本地视频', '外部打开'),
  fileTransfer('文件互传', '外部打开');

  const ExternalOpenCategory(this.label, this.modeTag);
  final String label;
  final String modeTag;
}

class ExternalOpenResult {
  const ExternalOpenResult({
    required this.opened,
    required this.message,
  });

  final bool opened;
  final String message;
}

/// 尝试将本地文件交由系统已安装的应用打开。
Future<ExternalOpenResult> openFileExternally(
  String filePath, {
  required ExternalOpenCategory category,
}) async {
  final path = filePath.trim();
  if (path.isEmpty) {
    return const ExternalOpenResult(opened: false, message: '文件路径为空');
  }
  final exists = await File(path).exists();
  if (!exists) {
    return const ExternalOpenResult(opened: false, message: '找不到原文件，可能已移动或无权限');
  }
  try {
    final uri = Uri.file(path);
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (ok) {
      return ExternalOpenResult(
        opened: true,
        message: '已交给外部应用打开（${category.label} · ${category.modeTag}）',
      );
    }
    return ExternalOpenResult(
      opened: false,
      message: '未找到可打开${category.label}的外部应用，请先安装对应应用或复制路径。',
    );
  } catch (e) {
    return ExternalOpenResult(
      opened: false,
      message: '无法调用外部应用：$e',
    );
  }
}
