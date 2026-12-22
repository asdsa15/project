// v2.0 行程文本解析纯函数测试：12306 / 航班 / 日期格式 / 多块 / 告警。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/trip_text_parse.dart';

void main() {
  final now = DateTime(2026, 12, 21, 9);

  test('空文本返回提示且无候选', () {
    final res = parseTripText('   ', now: now);
    expect(res.candidates, isEmpty);
    expect(res.warnings.single, contains('请先粘贴'));
  });

  test('12306 车次文本：识别出发/到达城市、车次与日期', () {
    final res = parseTripText(
      '【铁路12306】您已成功购买 12月25日 G1234 次 北京南站 上海虹桥站 08:00 开',
      now: now,
    );
    expect(res.candidates, hasLength(1));
    final c = res.candidates.single;
    expect(c.fromCity, '北京');
    expect(c.toCity, '上海');
    expect(c.cityName, '上海');
    expect(c.province, isNotNull);
    expect(c.startDate, '2026-12-25');
    expect(c.transportMode, 'train');
    expect(c.visitType, 'travel');
    expect(c.title, contains('北京 → 上海'));
    expect(c.title, contains('G1234'));
    expect(c.notes, contains('车次 G1234'));
    expect(c.warnings, isEmpty);
  });

  test('航班文本：识别航班号/城市/出差与 ISO 日期', () {
    final res = parseTripText(
      'CA1501 北京飞往上海 2026-12-28 09:30 出差',
      now: now,
    );
    final c = res.candidates.single;
    expect(c.transportMode, 'plane');
    expect(c.visitType, 'business');
    expect(c.cityName, '上海');
    expect(c.startDate, '2026-12-28');
    expect(c.title, contains('航班 CA1501'));
    expect(c.notes, contains('航班 CA1501'));
  });

  test('多段文本按空行拆成多个候选；缺失日期给默认值并告警', () {
    final res = parseTripText(
      'G1 北京南站 上海虹桥站 2026-12-25\n\nD2 广州南站 深圳北站',
      now: now,
    );
    expect(res.candidates, hasLength(2));
    expect(res.candidates[0].cityName, '上海');
    expect(res.candidates[1].cityName, '深圳');
    expect(res.candidates[1].startDate, '2026-12-21');
    expect(res.candidates[1].warnings.any((w) => w.contains('未识别到日期')), isTrue);
  });

  test('中文年月日与当年月日；无法识别城市给出 未知城市 与告警', () {
    final a = parseTripText('2026年12月25日 北京 → 上海', now: now).candidates.single;
    expect(a.startDate, '2026-12-25');
    expect(a.transportMode, 'other');
    final b = parseTripText('12月25日 去一个没有名字的地方', now: now).candidates.single;
    expect(b.cityName, '未知城市');
    expect(b.warnings.any((w) => w.contains('未识别到出发/到达城市')), isTrue);
  });

  test('完全无法识别时返回汇总告警', () {
    final res = parseTripText('今天天气不错，出去走走', now: now);
    expect(res.candidates, isEmpty);
    expect(res.warnings.any((w) => w.contains('未能从文本中识别')), isTrue);
  });
}
