// LifeOS · F1/T13「改一处先看影响」共享模型。
//
// 复用范围：换班确认、车辆预约取消（以及后续接入的其它单步写操作）。
// 与售后 AfterSalesImpactSheet 保持同一套阅读顺序与措辞：
//   本次要改 → 保留不动 → 需要核对。
// 本文件不依赖任何具体 feature 的模型，方便跨模块复用与纯 Dart 单测。

import 'package:flutter/foundation.dart';

/// 三栏的稳定 id（测试与无障碍标签都依赖它们，不随文案变化）。
const String kImpactWillChange = 'will_change';
const String kImpactKeep = 'keep';
const String kImpactManualCheck = 'manual_check';

/// 影响清单里的一行：标题说「会发生什么」，detail 说明边界（哪里不会变）。
@immutable
class ChangeImpactLine {
  const ChangeImpactLine({required this.key, required this.title, this.detail = ''});

  final String key;
  final String title;
  final String detail;
}

/// 一次写操作前的影响预览（客户端 dry-run 由服务端现有数据推导，不额外发写请求）。
@immutable
class ChangeImpactPreview {
  const ChangeImpactPreview({
    required this.title,
    required this.summary,
    required this.willChange,
    required this.keep,
    required this.manualCheck,
    this.confirmLabel = '确认',
    this.cancelLabel = '先不操作',
    this.version,
  });

  /// 弹层标题，例如「接下这次换班前，先看影响」。
  final String title;

  /// 一行对象摘要，例如「洗碗 · 本周轮值」。
  final String summary;

  final List<ChangeImpactLine> willChange;
  final List<ChangeImpactLine> keep;
  final List<ChangeImpactLine> manualCheck;
  final String confirmLabel;
  final String cancelLabel;

  /// 预览所依据的版本（换班请求 version / 车辆任务 version / 行程 rev）。
  /// 确认时原样提交给服务端复查；null 表示该流程由服务端 preview 自带版本。
  final int? version;

  List<ChangeImpactLine> section(String id) {
    switch (id) {
      case kImpactWillChange:
        return willChange;
      case kImpactKeep:
        return keep;
      case kImpactManualCheck:
        return manualCheck;
      default:
        return const <ChangeImpactLine>[];
    }
  }

  ChangeImpactPreview copyWith({
    String? title,
    String? summary,
    List<ChangeImpactLine>? willChange,
    List<ChangeImpactLine>? keep,
    List<ChangeImpactLine>? manualCheck,
    String? confirmLabel,
    String? cancelLabel,
    int? version,
  }) {
    return ChangeImpactPreview(
      title: title ?? this.title,
      summary: summary ?? this.summary,
      willChange: willChange ?? this.willChange,
      keep: keep ?? this.keep,
      manualCheck: manualCheck ?? this.manualCheck,
      confirmLabel: confirmLabel ?? this.confirmLabel,
      cancelLabel: cancelLabel ?? this.cancelLabel,
      version: version ?? this.version,
    );
  }
}

/// 确认按钮提交后的结果（由各流程把现有 API 的异常翻译成这三种之一）。
@immutable
sealed class ChangeImpactApplyResult {
  const ChangeImpactApplyResult();
}

/// 写入已成功，弹层关闭；可带一个回传值。
class ChangeImpactApplied extends ChangeImpactApplyResult {
  const ChangeImpactApplied([this.value]);

  final Object? value;
}

/// 失败但可原地重试（网络/5xx 等）。弹层保留当前预览与错误提示。
class ChangeImpactApplyFailed extends ChangeImpactApplyResult {
  const ChangeImpactApplyFailed(this.message);

  final String message;
}

/// 版本已变化等冲突（409）。弹层会调用 [ChangeImpactSheet.onReload] 取最新预览与版本，
/// 让用户核对新影响后再确认；重取不到（例如请求已被别人处理）时禁用确认并提示关闭。
class ChangeImpactApplyStale extends ChangeImpactApplyResult {
  const ChangeImpactApplyStale(this.message);

  final String message;
}
