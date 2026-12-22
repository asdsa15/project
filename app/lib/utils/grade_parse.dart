// v2.0 成绩粘贴导入解析（方案 §4.5.3 #3 成绩与绩点 → 增强：成绩导入）。
//
// 支持多行粘贴，每行格式：
//   课程,分数,学分,学期   （英文/中文逗号）
//   课程\t分数\t学分\t学期（制表符，如从 Excel/教务导出复制）
//   课程 分数 学分 学期   （空格分隔，课程名不能含空格）
// 纯函数，逐行校验：非法行进 errors 并跳过，不阻塞其它行。

library;

class GradeTextRow {
  const GradeTextRow({
    required this.courseName,
    required this.score,
    required this.credit,
    required this.semester,
  });

  final String courseName;
  final double score;
  final double credit;
  final String semester;
}

class GradeTextParseResult {
  const GradeTextParseResult({
    required this.rows,
    required this.errors,
    required this.skipped,
  });

  final List<GradeTextRow> rows;

  /// 被跳过的行说明（含行号）。
  final List<String> errors;
  final int skipped;
}

double? _parseScore(String raw) {
  final s = raw.trim().replaceAll(RegExp(r'分$'), '');
  final v = double.tryParse(s);
  if (v == null || !v.isFinite) return null;
  if (v < 0 || v > 100) return null;
  return v;
}

double? _parseCredit(String raw) {
  final s = raw.trim().replaceAll(RegExp(r'学分$'), '');
  final v = double.tryParse(s);
  if (v == null || !v.isFinite) return null;
  if (v <= 0 || v > 50) return null;
  return v;
}

List<String> _splitLine(String line) {
  if (line.contains('\t')) {
    return line.split('\t').map((e) => e.trim()).toList();
  }
  if (line.contains(',') || line.contains('，')) {
    return line
        .split(RegExp(r'[,，]'))
        .map((e) => e.trim())
        .toList();
  }
  return line.trim().split(RegExp(r'\s+'));
}

/// 解析粘贴的成绩文本；[fallbackSemester] 用于省略学期列的行。
GradeTextParseResult parseGradeText(
  String raw, {
  String fallbackSemester = '2026秋',
}) {
  final rows = <GradeTextRow>[];
  final errors = <String>[];
  var skipped = 0;
  final lines = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line.isEmpty) continue;
    // 跳过表头行（如「课程 分数 学分 学期」「课程,成绩,学分,学期」）。
    if (RegExp(r'^(课程|科目|course)', caseSensitive: false).hasMatch(line) &&
        (line.contains('分数') ||
            line.contains('成绩') ||
            line.contains('学分') ||
            line.toLowerCase().contains('score'))) {
      continue;
    }
    final parts = _splitLine(line).where((e) => e.isNotEmpty).toList();
    final rowNo = i + 1;
    if (parts.length < 3) {
      skipped += 1;
      errors.add('第 $rowNo 行：至少需要「课程 分数 学分」三列');
      continue;
    }
    // 课程名 = 前 N-2 或 N-3 列；分数、学分、学期尽量从后往前取。
    // 常见格式：课程,分数,学分[,学期] 或 课程,学分,分数[,学期]；按数字语义自动识别。
    String? course;
    double? score;
    double? credit;
    String? semester;
    if (parts.length >= 4) {
      final maybeSem = parts.last;
      final semIsNumber = double.tryParse(maybeSem) != null;
      final tail = semIsNumber ? parts.sublist(0, parts.length) : parts.sublist(0, parts.length - 1);
      if (!semIsNumber) semester = maybeSem;
      if (tail.length >= 3) {
        course = tail.sublist(0, tail.length - 2).join(' ').trim();
        final a = tail[tail.length - 2];
        final b = tail[tail.length - 1];
        // 末尾两列：优先按「分数,学分」解析；若第一列明显像学分（<=10 且第二列 >10）则交换。
        final aScore = _parseScore(a);
        final bCredit = _parseCredit(b);
        final aCredit = _parseCredit(a);
        final bScore = _parseScore(b);
        if (aScore != null && bCredit != null) {
          // 若 a 也像小学分且 b 明显是百分制分数，则交换解读。
          if (bScore != null && bScore > 10 && aScore <= 10 && aCredit != null) {
            credit = aCredit;
            score = bScore;
          } else {
            score = aScore;
            credit = bCredit;
          }
        } else if (aCredit != null && bScore != null) {
          credit = aCredit;
          score = bScore;
        }
      }
    } else {
      // 三列：课程 分数 学分（或课程 学分 分数）
      course = parts[0];
      final a = parts[1];
      final b = parts[2];
      final aScore = _parseScore(a);
      final bCredit = _parseCredit(b);
      final aCredit = _parseCredit(a);
      final bScore = _parseScore(b);
      if (aScore != null && bCredit != null) {
        if (bScore != null && bScore > 10 && aScore <= 10 && aCredit != null) {
          credit = aCredit;
          score = bScore;
        } else {
          score = aScore;
          credit = bCredit;
        }
      } else if (aCredit != null && bScore != null) {
        credit = aCredit;
        score = bScore;
      }
    }
    if (course == null ||
        course.isEmpty ||
        score == null ||
        credit == null ||
        credit <= 0) {
      skipped += 1;
      errors.add('第 $rowNo 行：无法识别课程/分数/学分（分数需 0–100，学分需大于 0）');
      continue;
    }
    final sem = (semester == null || semester.trim().isEmpty)
        ? fallbackSemester
        : semester.trim();
    rows.add(
      GradeTextRow(
        courseName: course,
        score: score,
        credit: credit,
        semester: sem,
      ),
    );
  }
  return GradeTextParseResult(rows: rows, errors: errors, skipped: skipped);
}
