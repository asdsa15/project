/// 通用「AI 识图填表」的纯数据解析与校验（不依赖 Flutter，便于单测）。
library;

import 'dart:convert';

/// 单次识图结果。
class RecognizeOutcome {
  /// 表单字段（服务端已归一为字符串，未识别到为 ''）。
  final Map<String, String> fields;

  /// 仅成绩识别（grade）会有的多门课程明细，保持服务端返回顺序。
  final List<Map<String, String>> items;

  /// 服务端提示（药品安全提示、等级制/超量/缺少到期日等），原样展示给用户。
  final List<String> warnings;

  const RecognizeOutcome({
    this.fields = const {},
    this.items = const [],
    this.warnings = const [],
  });

  /// 容错解析服务端响应：字段缺失或类型异常都不抛异常。
  factory RecognizeOutcome.fromResponse(Map<String, dynamic> res) {
    final fields = <String, String>{};
    final rawFields = res['fields'];
    if (rawFields is Map) {
      rawFields.forEach((key, value) {
        fields[key.toString()] = _asText(value);
      });
    }

    final items = <Map<String, String>>[];
    final rawItems = res['items'];
    if (rawItems is List) {
      for (final row in rawItems) {
        if (row is Map) {
          items.add({
            for (final e in row.entries) e.key.toString(): _asText(e.value),
          });
        }
      }
    }

    final warnings = <String>[];
    final rawWarnings = res['warnings'];
    if (rawWarnings is List) {
      for (final w in rawWarnings) {
        // 约定只展示字符串提示；混入的数字/对象等一律忽略，避免界面出现乱码
        if (w is String) {
          final t = w.trim();
          if (t.isNotEmpty) warnings.add(t);
        }
      }
    }

    // 服务端约定 grade 的 fields = items.first；若 fields 缺失/为空，用第一项兜底补齐。
    if (items.isNotEmpty) {
      items.first.forEach((key, value) {
        if ((fields[key] ?? '').trim().isEmpty && value.trim().isNotEmpty) {
          fields[key] = value;
        }
      });
    }
    return RecognizeOutcome(fields: fields, items: items, warnings: warnings);
  }
}

String _asText(Object? value) {
  if (value == null) return '';
  if (value is String) return value.trim();
  if (value is num || value is bool) return value.toString();
  if (value is Map || value is List) {
    try {
      return jsonEncode(value);
    } catch (_) {
      return '';
    }
  }
  return value.toString();
}

/// 取字段并去掉首尾空白；缺失时返回 ''。
String pickField(Map<String, String> fields, String key) =>
    (fields[key] ?? '').trim();

/// 根据选图文件路径推断 MIME：压缩后通常为 jpg，仅 png/webp 需显式声明。
String mimeForImagePath(String path) {
  final lower = path.toLowerCase().split(RegExp(r'[?#]')).first;
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.webp')) return 'image/webp';
  return 'image/jpeg';
}

/// 解析「每年重复」字段：仅明确的 true/false 才返回，其余返回 null（保留开关当前值）。
bool? parseRepeatYearly(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'true':
      return true;
    case 'false':
      return false;
    default:
      return null;
  }
}

/// 把取件码合并进快递备注：备注为空直接填；已有「取件码」则替换旧码；否则追加。
String mergePickupCode(String notes, String pickupCode) {
  final code = pickupCode.trim();
  if (code.isEmpty) return notes;
  final existing = notes.trim();
  if (existing.isEmpty) return '取件码：$code';
  final pattern = RegExp(r'取件码\s*[:：][^；;]*');
  if (pattern.hasMatch(existing)) {
    return existing.replaceFirst(pattern, '取件码：$code');
  }
  return '$existing；取件码：$code';
}

/// 通过校验的一门成绩（供批量导入使用）。
class GradeDraft {
  final String courseName;
  final double score;
  final double credit;
  final String semester;
  const GradeDraft({
    required this.courseName,
    required this.score,
    required this.credit,
    required this.semester,
  });
}

/// 过滤出可导入的成绩行：课程名非空、分数与学分为合法数字；学期为空时用 [fallbackSemester]。
/// 等级制（score 为空）或缺学分的行会被跳过，合法行保持原顺序。
List<GradeDraft> validGradeRows(
  RecognizeOutcome outcome, {
  required String fallbackSemester,
}) {
  final fallback = fallbackSemester.trim().isEmpty
      ? '2026秋'
      : fallbackSemester.trim();
  final drafts = <GradeDraft>[];
  for (final row in outcome.items) {
    final name = (row['course_name'] ?? '').trim();
    final score = double.tryParse((row['score'] ?? '').trim());
    final credit = double.tryParse((row['credit'] ?? '').trim());
    if (name.isEmpty || score == null || credit == null) continue;
    final sem = (row['semester'] ?? '').trim();
    drafts.add(
      GradeDraft(
        courseName: name,
        score: score,
        credit: credit,
        semester: sem.isEmpty ? fallback : sem,
      ),
    );
  }
  return drafts;
}
