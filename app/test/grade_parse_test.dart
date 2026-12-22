// v2.0 成绩粘贴导入纯函数测试：逗号/中文逗号/制表符/空格、表头跳过、异常行汇总。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/grade_parse.dart';

void main() {
  test('逗号分隔多行 + 表头跳过 + 学期保留', () {
    final res = parseGradeText('''课程,分数,学分,学期
高等数学,92,4,2026秋
大学英语,85,2,2026秋
''');
    expect(res.skipped, 0);
    expect(res.errors, isEmpty);
    expect(res.rows, hasLength(2));
    expect(res.rows[0].courseName, '高等数学');
    expect(res.rows[0].score, 92);
    expect(res.rows[0].credit, 4);
    expect(res.rows[0].semester, '2026秋');
    expect(res.rows[1].courseName, '大学英语');
    expect(res.rows[1].score, 85);
    expect(res.rows[1].credit, 2);
  });

  test('制表符与中文逗号/三列缺学期使用 fallbackSemester', () {
    final res = parseGradeText(
      '线性代数\t78\t3\t2026春\n概率论，88，2.5\n物理 75 2',
      fallbackSemester: '2026秋',
    );
    expect(res.rows, hasLength(3));
    expect(res.rows[0].courseName, '线性代数');
    expect(res.rows[0].semester, '2026春');
    expect(res.rows[1].courseName, '概率论');
    expect(res.rows[1].score, 88);
    expect(res.rows[1].credit, 2.5);
    expect(res.rows[1].semester, '2026秋');
    expect(res.rows[2].courseName, '物理');
    expect(res.rows[2].score, 75);
    expect(res.rows[2].credit, 2);
  });

  test('自动识别「课程,学分,分数」列顺序', () {
    final res = parseGradeText('体育,1,90,2026秋');
    expect(res.rows.single.courseName, '体育');
    expect(res.rows.single.score, 90);
    expect(res.rows.single.credit, 1);
  });

  test('非法行计入 skipped/errors 且不影响其它行', () {
    final res = parseGradeText('''课程,分数,学分
高数,92,4
只有课程
英语,120,2
化学,80,0
线代,abc,2
语文,86,3''');
    expect(res.rows.map((r) => r.courseName).toList(), ['高数', '语文']);
    expect(res.skipped, 4);
    expect(res.errors, hasLength(4));
    expect(res.errors.any((e) => e.contains('至少需要')), isTrue);
    expect(res.errors.any((e) => e.contains('无法识别')), isTrue);
  });

  test('空文本返回空结果', () {
    final res = parseGradeText('   \n\n');
    expect(res.rows, isEmpty);
    expect(res.skipped, 0);
    expect(res.errors, isEmpty);
  });
}
