import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/asset_insights.dart';

// 黄金样例与服务端 server/scripts/check-asset-insights.mts 同源同数值。
void expectScheduleInvariants(DepreciationResult r, String label) {
  final life = r.usefulLifeMonths;
  expect(r.schedule.length, life, reason: '$label: 计划长度应等于寿命月数');
  var acc = 0.0;
  var prevClosing = r.purchasePrice;
  for (final m in r.schedule) {
    expect(m.depreciation, greaterThanOrEqualTo(0), reason: '$label: m${m.month} 折旧非负');
    expect(m.closingValue, lessThanOrEqualTo(roundAssetMoney(prevClosing)), reason: '$label: m${m.month} 账面不增');
    expect(m.closingValue, greaterThanOrEqualTo(r.salvageValue), reason: '$label: m${m.month} 不低于残值');
    expect(roundAssetMoney(prevClosing - m.depreciation), m.closingValue, reason: '$label: m${m.month} 期初-折旧=期末');
    acc = roundAssetMoney(acc + m.depreciation);
    expect(m.accumulatedDepreciation, acc, reason: '$label: m${m.month} 累计一致');
    prevClosing = m.closingValue;
  }
  if (life > 0) {
    expect(acc, r.totalDepreciable, reason: '$label: 累计折旧总额=可折旧额');
    expect(r.schedule.last.closingValue, r.salvageValue, reason: '$label: 期末账面=残值');
    expect(r.schedule.first.openingValue, r.purchasePrice);
  }
  for (var i = 1; i < r.schedule.length; i++) {
    expect(r.schedule[i].month, i + 1);
  }
}

void main() {
  group('工具函数', () {
    test('normalizeAssetYmd 校验真实日期与 ISO 前缀', () {
      expect(normalizeAssetYmd('2026-12-20'), '2026-12-20');
      expect(normalizeAssetYmd(' 2026-01-01T00:00:00Z '), '2026-01-01');
      expect(normalizeAssetYmd('2026-02-30'), isNull);
      expect(normalizeAssetYmd('2026-13-01'), isNull);
      expect(normalizeAssetYmd('2026-00-10'), isNull);
      expect(normalizeAssetYmd('abc'), isNull);
      expect(normalizeAssetYmd(''), isNull);
      expect(normalizeAssetYmd(null), isNull);
      expect(normalizeAssetYmd(20261220), isNull);
      expect(normalizeAssetYmd('2028-02-29'), '2028-02-29');
      expect(normalizeAssetYmd('2027-02-29'), isNull);
      expect(normalizeAssetYmd('1899-12-31'), isNull);
    });

    test('resolveAssetTodayYmd：合法 today 优先；非法 today 回退 now；now 缺省用本地日期', () {
      expect(resolveAssetTodayYmd(today: '2026-12-20', now: DateTime(2020, 1, 1)), '2026-12-20');
      expect(resolveAssetTodayYmd(today: '2027-01-01', now: DateTime(2026, 12, 20)), '2027-01-01');
      expect(resolveAssetTodayYmd(today: '2026-12-20T10:00:00Z', now: DateTime(2026, 12, 21)), '2026-12-21');
      expect(resolveAssetTodayYmd(today: '2026-02-30', now: DateTime(2026, 12, 21)), '2026-12-21');
      expect(resolveAssetTodayYmd(now: DateTime(2026, 12, 20, 23, 59)), '2026-12-20');
      final now = DateTime.now();
      final expected = '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      expect(resolveAssetTodayYmd(), expected);
    });

    test('normalizeWarrantyRemindDays：空/非数→30，负数→0，小数向下取整，数字字符串可用', () {
      expect(normalizeWarrantyRemindDays(null), 30);
      expect(normalizeWarrantyRemindDays(''), 30);
      expect(normalizeWarrantyRemindDays('abc'), 30);
      expect(normalizeWarrantyRemindDays(double.nan), 30);
      expect(normalizeWarrantyRemindDays(-5), 0);
      expect(normalizeWarrantyRemindDays(7.9), 7);
      expect(normalizeWarrantyRemindDays('15'), 15);
      expect(normalizeWarrantyRemindDays(0), 0);
    });

    test('标签常量与默认值', () {
      expect(kDepreciationMethodLabels['straight_line'], '直线法');
      expect(kDepreciationMethodLabels['double_declining'], '双倍余额递减法');
      expect(kDepreciationMethodLabels['sum_of_years'], '年数总和法');
      expect(kWarrantyStatusLabels, {'upcoming': '即将到期', 'expired': '已过期', 'ok': '保修中', 'none': '无保修'});
      expect(kDefaultDepreciationMethod, 'straight_line');
      expect(kDefaultWarrantyRemindDays, 30);
    });
  });

  group('直线法 straight_line', () {
    final r = computeAssetDepreciation(
      purchasePrice: 12000,
      salvageValue: 1000,
      usefulLifeMonths: 36,
      purchaseDate: '2026-01-01',
      depreciationMethod: 'straight_line',
      today: '2026-12-20',
    );

    test('36 个月计划：每月 305.56，末月吸收尾差 305.40，期末账面 1000', () {
      expectScheduleInvariants(r, '直线法');
      expect(r.schedule.length, 36);
      expect(r.schedule[0].depreciation, 305.56);
      expect(r.schedule[0].openingValue, 12000);
      expect(r.schedule[0].closingValue, 11694.44);
      expect(r.schedule[0].period, '2026-01');
      for (var i = 0; i < 35; i++) {
        expect(r.schedule[i].depreciation, 305.56);
      }
      expect(r.schedule[35].depreciation, 305.40);
      expect(r.schedule[35].accumulatedDepreciation, 11000);
      expect(r.schedule[35].closingValue, 1000);
      expect(r.schedule[35].period, '2028-12');
    });

    test('2026-12-20：已折旧 11 个月，累计 3361.16，账面 8638.84，本月 305.56，剩余 25 月', () {
      expect(r.asOf, '2026-12-20');
      expect(r.method, 'straight_line');
      expect(r.methodFallback, isFalse);
      expect(r.started, isTrue);
      expect(r.monthsElapsed, 11);
      expect(r.monthsRemaining, 25);
      expect(r.accumulatedDepreciation, 3361.16);
      expect(r.currentBookValue, 8638.84);
      expect(r.thisMonthDepreciation, 305.56);
      expect(r.totalDepreciable, 11000);
      expect(r.progress, 0.30556);
      expect(r.daysUsed, 353);
      expect(r.dailyCost, 31.16);
      expect(r.warnings, isEmpty);
    });

    test('购入当月：已折旧 0、账面=原价、本月折旧=首月计划额', () {
      final first = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-12-01',
        today: '2026-12-20',
      );
      expect(first.started, isTrue);
      expect(first.monthsElapsed, 0);
      expect(first.accumulatedDepreciation, 0);
      expect(first.currentBookValue, 12000);
      expect(first.thisMonthDepreciation, 305.56);
      expect(first.monthsRemaining, 36);
      expect(first.progress, 0);
    });

    test('寿命到期后：累计=可折旧额、账面=残值、本月折旧=0、剩余 0、进度 1', () {
      final done = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        today: '2029-06-15',
      );
      expect(done.started, isTrue);
      expect(done.monthsElapsed, 36);
      expect(done.monthsRemaining, 0);
      expect(done.accumulatedDepreciation, 11000);
      expect(done.currentBookValue, 1000);
      expect(done.thisMonthDepreciation, 0);
      expect(done.progress, 1);
    });

    test('跨年月份标签：2026-11 购入，第 3 月为 2027-01', () {
      final r2 = computeAssetDepreciation(
        purchasePrice: 3600,
        salvageValue: 0,
        usefulLifeMonths: 24,
        purchaseDate: '2026-11-15',
        today: '2026-11-20',
      );
      expect(r2.schedule[0].period, '2026-11');
      expect(r2.schedule[1].period, '2026-12');
      expect(r2.schedule[2].period, '2027-01');
      expect(r2.schedule[13].period, '2027-12');
      expect(r2.schedule[23].period, '2028-10');
    });

    test('旧数据黄金样例（3000 / 残值 100 / 24 月 / 2025-06-01，评估日 2026-12-20）', () {
      final old = computeAssetDepreciation(
        purchasePrice: 3000,
        salvageValue: 100,
        usefulLifeMonths: 24,
        purchaseDate: '2025-06-01',
        today: '2026-12-20',
      );
      expectScheduleInvariants(old, '旧数据');
      expect(old.method, 'straight_line');
      expect(old.totalDepreciable, 2900);
      expect(old.schedule[0].depreciation, 120.83);
      expect(old.monthsElapsed, 18);
      expect(old.accumulatedDepreciation, 2174.94);
      expect(old.currentBookValue, 825.06);
      expect(old.thisMonthDepreciation, 120.83);
      expect(old.daysUsed, 567);
      expect(old.dailyCost, 5.11);
      expect(old.salvageValue, 100);
      expect(old.warnings, isEmpty);
    });
  });

  group('双倍余额递减法 double_declining', () {
    final r = computeAssetDepreciation(
      purchasePrice: 12000,
      salvageValue: 1000,
      usefulLifeMonths: 36,
      purchaseDate: '2026-01-01',
      depreciationMethod: 'double_declining',
      today: '2026-12-20',
    );

    test('前期快于直线法：首月 666.67（12000×2/36）', () {
      expectScheduleInvariants(r, '双倍余额');
      expect(r.method, 'double_declining');
      expect(r.schedule[0].depreciation, 666.67);
      expect(r.schedule[0].closingValue, 11333.33);
      expect(r.schedule[1].depreciation, 629.63);
      expect(r.schedule[11].depreciation, roundAssetMoney(r.schedule[11].openingValue * (2 / 36)));
      expect(r.schedule[11].depreciation, 355.51);
      expect(r.thisMonthDepreciation, r.schedule[11].depreciation);
      expect(r.monthsElapsed, 11);
      expect(r.accumulatedDepreciation, roundAssetMoney(r.schedule[10].accumulatedDepreciation));
      expect(r.currentBookValue, roundAssetMoney(12000 - r.accumulatedDepreciation));
      expect(r.schedule[35].depreciation, roundAssetMoney(r.schedule[35].openingValue - 1000));
      expect(r.schedule[35].closingValue, 1000);
      expect(r.schedule[35].accumulatedDepreciation, 11000);
    });

    test('后期切换为直线摊销：存在月份直线额高于双倍余额额，非末月=剩余可折旧额/剩余月数', () {
      final switched = r.schedule.where((m) => m.depreciation > roundAssetMoney(m.openingValue * (2 / 36)) + 0.001).toList();
      expect(switched, isNotEmpty);
      for (final m in switched) {
        if (m.month < 36) {
          final remaining = 36 - m.month + 1;
          expect(m.depreciation, roundAssetMoney((m.openingValue - 1000) / remaining), reason: '第 ${m.month} 月');
        }
      }
    });

    test('5 个月精准样例（1000 / 残值 100 / 寿命 5）：[400, 240, 144, 86.4, 29.6]，期末 100', () {
      final s = computeAssetDepreciation(
        purchasePrice: 1000,
        salvageValue: 100,
        usefulLifeMonths: 5,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'double_declining',
        today: '2026-01-01',
      );
      expectScheduleInvariants(s, '双倍余额 5 月');
      expect(s.schedule.map((m) => m.depreciation).toList(), [400.0, 240.0, 144.0, 86.4, 29.6]);
      expect(s.schedule.map((m) => m.closingValue).toList(), [600.0, 360.0, 216.0, 129.6, 100.0]);
    });

    test('残值为 0 的双倍余额：期末账面恰为 0，累计 = 原价', () {
      final z = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 0,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'double_declining',
        today: '2026-12-20',
      );
      expectScheduleInvariants(z, '双倍余额 残值 0');
      expect(z.totalDepreciable, 12000);
      expect(z.schedule[0].depreciation, 666.67);
      expect(z.schedule[35].closingValue, 0);
      expect(z.schedule[35].accumulatedDepreciation, 12000);
    });

    test('残值接近原价：可折旧额极小也能提完；残值=原价时全为 0', () {
      final tiny = computeAssetDepreciation(
        purchasePrice: 1000,
        salvageValue: 999.99,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'double_declining',
        today: '2026-01-01',
      );
      expectScheduleInvariants(tiny, '双倍余额 残值接近原价');
      expect(tiny.schedule.last.closingValue, 999.99);
      expect(tiny.accumulatedDepreciation, 0);

      final zero = computeAssetDepreciation(
        purchasePrice: 1000,
        salvageValue: 1000,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'double_declining',
        today: '2026-01-01',
      );
      expectScheduleInvariants(zero, '双倍余额 残值=原价');
      expect(zero.schedule.every((m) => m.depreciation == 0), isTrue);
      expect(zero.currentBookValue, 1000);
    });
  });

  group('年数总和法 sum_of_years', () {
    final r = computeAssetDepreciation(
      purchasePrice: 6000,
      salvageValue: 600,
      usefulLifeMonths: 60,
      purchaseDate: '2025-11-20',
      depreciationMethod: 'sum_of_years',
      today: '2026-12-20',
    );

    test('5 年样例（6000 / 残值 600 / 60 月）：年权重 5:4:3:2:1，各年每月 150/120/90/60/30', () {
      expectScheduleInvariants(r, '年数总和');
      expect(r.method, 'sum_of_years');
      for (final m in r.schedule.sublist(0, 12)) {
        expect(m.depreciation, 150);
      }
      for (final m in r.schedule.sublist(12, 24)) {
        expect(m.depreciation, 120);
      }
      for (final m in r.schedule.sublist(24, 36)) {
        expect(m.depreciation, 90);
      }
      for (final m in r.schedule.sublist(36, 48)) {
        expect(m.depreciation, 60);
      }
      for (final m in r.schedule.sublist(48, 60)) {
        expect(m.depreciation, 30);
      }
      expect(r.schedule.last.closingValue, 600);
      expect(r.schedule.last.accumulatedDepreciation, 5400);
    });

    test('2026-12-20：已折旧 13 个月 → 累计 1920、账面 4080、本月 120', () {
      expect(r.asOf, '2026-12-20');
      expect(r.monthsElapsed, 13);
      expect(r.monthsRemaining, 47);
      expect(r.accumulatedDepreciation, 1920);
      expect(r.currentBookValue, 4080);
      expect(r.thisMonthDepreciation, 120);
      expect(r.daysUsed, 395);
      expect(r.dailyCost, 13.67);
      expect(r.progress, roundAssetMoney(1920 / 5400 * 10000) / 10000);
      expect(r.warnings, isEmpty);
    });

    test('36 个月样例（12000 / 残值 1000）：权重 3:2:1，各年每月 500 / 333.33 / 166.67 量级', () {
      final y3 = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'sum_of_years',
        today: '2026-12-20',
      );
      expectScheduleInvariants(y3, '年数总和 36 月');
      expect(y3.schedule[0].depreciation, 458.33);
      expect(y3.schedule[0].closingValue, 11541.67);
      // 首年 12 个月均分权重 3/6 → 11000 × 0.5 / 12 = 458.33（12 × 458.33 = 5499.96，尾差由最后一个月吸收）
      expect(y3.schedule[11].accumulatedDepreciation, 5499.96);
      // 第二年每月 = 11000 × 2/6 / 12 = 305.56
      expect(y3.schedule[12].depreciation, 305.56);
      expect(y3.schedule[24].depreciation, 152.78);
      // 第三年每月 ≈ 152.78，尾月收尾到残值
      expect(y3.schedule[35].closingValue, 1000);
      expect(y3.schedule[35].accumulatedDepreciation, 11000);
      // 首月排序：双倍余额 666.67 > 年数总和 458.33 > 直线法 305.56
      final line = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'straight_line',
        today: '2026-12-20',
      );
      expect(line.schedule[0].depreciation, 305.56);
      expect(y3.schedule[0].depreciation, greaterThan(line.schedule[0].depreciation));
    });

    test('不足整年：30 个月（2.5 年）权重 2.5:1.5:0.5，最后 6 个月均摊剩余权重', () {
      final partial = computeAssetDepreciation(
        purchasePrice: 1000,
        salvageValue: 0,
        usefulLifeMonths: 30,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'sum_of_years',
        today: '2026-01-01',
      );
      expectScheduleInvariants(partial, '年数总和 30 月');
      expect(partial.schedule[0].depreciation, 46.30);
      expect(partial.schedule[11].depreciation, 46.30);
      expect(partial.schedule[12].depreciation, 27.78);
      expect(partial.schedule[23].depreciation, 27.78);
      // 最后 6 个月：总权重 0.5，每月 = 1000 × (0.5/6) / 4.5 = 18.518… → 18.52（首月）
      expect(partial.schedule[24].depreciation, 18.52);
      expect(partial.schedule[29].closingValue, 0);
      expect(partial.schedule[29].accumulatedDepreciation, 1000);
    });

    test('整 1 年（12 月）与不足 1 年（6 月）均按权重均分', () {
      final oneYear = computeAssetDepreciation(
        purchasePrice: 1200,
        salvageValue: 0,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'sum_of_years',
        today: '2026-01-01',
      );
      expectScheduleInvariants(oneYear, '年数总和 12 月');
      expect(oneYear.schedule.every((m) => m.depreciation == 100), isTrue);

      final halfYear = computeAssetDepreciation(
        purchasePrice: 600,
        salvageValue: 0,
        usefulLifeMonths: 6,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'sum_of_years',
        today: '2026-01-01',
      );
      expectScheduleInvariants(halfYear, '年数总和 6 月');
      expect(halfYear.schedule.every((m) => m.depreciation == 100), isTrue);
    });
  });

  group('三方法通用不变量', () {
    test('life ∈ {1,5,12,24,36,60} × 残值 {0, 10%, 原价} × 三方法：不变量全成立', () {
      for (final method in kDepreciationMethods) {
        for (final life in [1, 5, 12, 24, 36, 60]) {
          for (final salvage in [0.0, 1200.0, 12000.0]) {
            final r = computeAssetDepreciation(
              purchasePrice: 12000,
              salvageValue: salvage,
              usefulLifeMonths: life,
              purchaseDate: '2026-01-01',
              depreciationMethod: method,
              today: '2026-12-20',
            );
            expectScheduleInvariants(r, '$method/$life/$salvage');
            expect(r.usefulLifeMonths, life);
            expect(r.salvageValue, salvage);
            expect(r.currentBookValue + r.accumulatedDepreciation, closeTo(12000, 0.005));
            expect(r.currentBookValue, greaterThanOrEqualTo(salvage));
          }
        }
      }
    });

    test('除不尽的金额（如 100.05 / 残值 0.01 / 7 月）三方法期末都恰好等于残值', () {
      for (final method in kDepreciationMethods) {
        final r = computeAssetDepreciation(
          purchasePrice: 100.05,
          salvageValue: 0.01,
          usefulLifeMonths: 7,
          purchaseDate: '2026-03-31',
          depreciationMethod: method,
          today: '2026-03-31',
        );
        expectScheduleInvariants(r, '$method 除不尽');
        expect(r.schedule.last.closingValue, 0.01);
        expect(r.schedule.last.accumulatedDepreciation, 100.04);
      }
    });

    test('同输入确定：两次计算结果一致；方法缺失规格化不影响数值', () {
      final a = computeAssetDepreciation(
        purchasePrice: 5000,
        salvageValue: 500,
        usefulLifeMonths: 24,
        purchaseDate: '2026-06-01',
        depreciationMethod: 'double_declining',
        today: '2026-12-20',
      );
      final b = computeAssetDepreciation(
        purchasePrice: 5000,
        salvageValue: 500,
        usefulLifeMonths: 24,
        purchaseDate: '2026-06-01',
        depreciationMethod: 'double_declining',
        today: '2026-12-20',
      );
      expect(a.schedule.map((m) => m.toJson()).toList(), b.schedule.map((m) => m.toJson()).toList());
      expect(a.currentBookValue, b.currentBookValue);
    });
  });

  group('边界：零/负寿命、残值越界、日期超前、非法方法/日期、非法价格', () {
    test('寿命 0 / 负数 / 空 → 无计划、不计提、账面=原价，带警告', () {
      for (final life in [0, -6]) {
        final r = computeAssetDepreciation(
          purchasePrice: 5000,
          salvageValue: 500,
          usefulLifeMonths: life,
          purchaseDate: '2026-01-01',
          today: '2026-12-20',
        );
        expect(r.schedule, isEmpty);
        expect(r.usefulLifeMonths, 0);
        expect(r.monthsElapsed, 0);
        expect(r.monthsRemaining, 0);
        expect(r.accumulatedDepreciation, 0);
        expect(r.currentBookValue, 5000);
        expect(r.thisMonthDepreciation, 0);
        expect(r.progress, 0);
        expect(r.warnings, contains('invalid_life'));
        expect(r.dailyCost, roundAssetMoney(4500 / r.daysUsed));
      }
      final missing = computeAssetDepreciation(
        purchasePrice: 5000,
        salvageValue: 500,
        purchaseDate: '2026-01-01',
        today: '2026-12-20',
      );
      expect(missing.schedule, isEmpty);
      expect(missing.currentBookValue, 5000);
      expect(missing.warnings, contains('missing_life'));
      expect(missing.method, 'straight_line');
      expect(missing.methodFallback, isFalse);
    });

    test('非整数寿命向下取整；寿命字符串可用', () {
      final r = computeAssetDepreciation(
        purchasePrice: 1200,
        salvageValue: 0,
        usefulLifeMonths: '12.9',
        purchaseDate: '2026-01-01',
        today: '2026-01-01',
      );
      expect(r.usefulLifeMonths, 12);
      expect(r.schedule.length, 12);
      expect(r.schedule[0].depreciation, 100);
    });

    test('残值为负 → 夹取 0；残值 > 原价 → 夹取原价（可折旧 0，计划全 0）', () {
      final neg = computeAssetDepreciation(
        purchasePrice: 1200,
        salvageValue: -100,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        today: '2026-01-01',
      );
      expect(neg.salvageValue, 0);
      expect(neg.warnings, contains('salvage_clamped'));
      expect(neg.totalDepreciable, 1200);
      expectScheduleInvariants(neg, '负残值');
      expect(neg.schedule[11].closingValue, 0);

      final high = computeAssetDepreciation(
        purchasePrice: 1200,
        salvageValue: 2000,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        today: '2026-01-01',
      );
      expect(high.salvageValue, 1200);
      expect(high.totalDepreciable, 0);
      expect(high.warnings, contains('salvage_clamped'));
      expect(high.schedule.every((m) => m.depreciation == 0), isTrue);
      expect(high.currentBookValue, 1200);
      expect(high.dailyCost, 0);
    });

    test('购入日期超前 → 未开始：账面=原价、累计 0、本月 0，计划仍按购入月起算', () {
      final r = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2027-01-01',
        depreciationMethod: 'sum_of_years',
        today: '2026-12-20',
      );
      expect(r.started, isFalse);
      expect(r.monthsElapsed, 0);
      expect(r.monthsRemaining, 36);
      expect(r.accumulatedDepreciation, 0);
      expect(r.currentBookValue, 12000);
      expect(r.thisMonthDepreciation, 0);
      expect(r.daysUsed, 1);
      expect(r.schedule.length, 36);
      expect(r.schedule[0].period, '2027-01');
      expect(r.warnings, contains('future_purchase_date'));
      // 同月内但日期未到也算未开始
      final laterThisMonth = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-12-25',
        today: '2026-12-20',
      );
      expect(laterThisMonth.started, isFalse);
      expect(laterThisMonth.thisMonthDepreciation, 0);
      expect(laterThisMonth.accumulatedDepreciation, 0);
      expect(laterThisMonth.currentBookValue, 12000);
      expect(laterThisMonth.warnings, contains('future_purchase_date'));
      // 到了购入日：开始计提，已折旧 0 月，本月=首月计划
      final onDay = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-12-25',
        today: '2026-12-25',
      );
      expect(onDay.started, isTrue);
      expect(onDay.monthsElapsed, 0);
      expect(onDay.thisMonthDepreciation, 305.56);
      expect(onDay.currentBookValue, 12000);
    });

    test('非法/缺失折旧方法 → 回退直线法并标警告；缺失不标警告；大小写/空白不容错', () {
      final bad = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'macrs',
        today: '2026-12-20',
      );
      expect(bad.method, 'straight_line');
      expect(bad.requestedMethod, 'macrs');
      expect(bad.methodFallback, isTrue);
      expect(bad.warnings, contains('invalid_method'));
      expect(bad.currentBookValue, 8638.84);
      expect(bad.schedule[0].depreciation, 305.56);

      final missing = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        today: '2026-12-20',
      );
      expect(missing.method, 'straight_line');
      expect(missing.requestedMethod, '');
      expect(missing.methodFallback, isFalse);
      expect(missing.warnings, isEmpty);

      final weird = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        depreciationMethod: 'Straight_Line',
        today: '2026-12-20',
      );
      expect(weird.methodFallback, isTrue);
      expect(weird.warnings, contains('invalid_method'));
    });

    test('日期非法/缺失 → 计划为空、未开始、账面=原价，带警告；ISO 时间后缀可用', () {
      for (final badDate in <Object?>['2026-02-30', 'abc', '', null, '2026-13-01']) {
        final r = computeAssetDepreciation(
          purchasePrice: 5000,
          salvageValue: 500,
          usefulLifeMonths: 24,
          purchaseDate: badDate,
          today: '2026-12-20',
        );
        expect(r.schedule, isEmpty, reason: '日期 $badDate');
        expect(r.started, isFalse);
        expect(r.purchaseDate, '');
        expect(r.monthsElapsed, 0);
        expect(r.monthsRemaining, 24);
        expect(r.accumulatedDepreciation, 0);
        expect(r.currentBookValue, 5000);
        expect(r.thisMonthDepreciation, 0);
        expect(r.warnings, contains('invalid_purchase_date'));
      }
      final iso = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01T00:00:00.000Z',
        today: '2026-12-20',
      );
      expect(iso.purchaseDate, '2026-01-01');
      expect(iso.currentBookValue, 8638.84);
      expect(iso.warnings, isEmpty);
    });

    test('非法价格（负/非数）→ 视为 0 并带警告；价格 0 也能安全返回', () {
      final neg = computeAssetDepreciation(
        purchasePrice: -100,
        salvageValue: 50,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        today: '2026-01-01',
      );
      expect(neg.purchasePrice, 0);
      expect(neg.salvageValue, 0);
      expect(neg.currentBookValue, 0);
      expect(neg.schedule.every((m) => m.depreciation == 0), isTrue);
      expect(neg.warnings, containsAll(['invalid_price', 'salvage_clamped']));

      final nan = computeAssetDepreciation(
        purchasePrice: 'abc',
        salvageValue: 0,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        today: '2026-01-01',
      );
      expect(nan.purchasePrice, 0);
      expect(nan.warnings, contains('invalid_price'));

      final zero = computeAssetDepreciation(
        purchasePrice: 0,
        salvageValue: 0,
        usefulLifeMonths: 12,
        purchaseDate: '2026-01-01',
        today: '2026-01-01',
      );
      expect(zero.warnings, isEmpty);
      expect(zero.schedule.length, 12);
      expect(zero.currentBookValue, 0);
      expect(zero.progress, 0);
    });

    test('评估日非法字符串回退到 now；now 缺省时使用当前日期', () {
      final r = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
        today: 'not-a-date',
        now: DateTime(2026, 12, 20, 8, 30),
      );
      expect(r.asOf, '2026-12-20');
      expect(r.monthsElapsed, 11);
      expect(r.currentBookValue, 8638.84);

      final live = computeAssetDepreciation(
        purchasePrice: 12000,
        salvageValue: 1000,
        usefulLifeMonths: 36,
        purchaseDate: '2026-01-01',
      );
      expect(live.asOf, resolveAssetTodayYmd());
    });

    test('金额字符串/数字字符串混入（服务端旧数据）也能计算', () {
      final r = computeAssetDepreciation(
        purchasePrice: '12000',
        salvageValue: '1000',
        usefulLifeMonths: '36',
        purchaseDate: '2026-01-01',
        today: '2026-12-20',
      );
      expect(r.purchasePrice, 12000);
      expect(r.salvageValue, 1000);
      expect(r.usefulLifeMonths, 36);
      expect(r.currentBookValue, 8638.84);
    });
  });

  group('保修状态', () {
    WarrantyResult w(Object? expiry, Object? remind, {String today = '2026-12-20'}) {
      return computeWarrantyStatus(warrantyExpiry: expiry, warrantyRemindDays: remind, today: today);
    }

    test('none：未填/空/非法日期 → 无保修，天数 null，默认提醒 30 天', () {
      for (final bad in <Object?>[null, '', '   ', 'abc', '2026-02-30', '2026-13-01', 20261220]) {
        final r = w(bad, null);
        expect(r.status, 'none', reason: '到期日 $bad');
        expect(r.label, '无保修');
        expect(r.expiry, isNull);
        expect(r.daysRemaining, isNull);
        expect(r.daysOverdue, isNull);
        expect(r.remindDays, 30);
        expect(r.hasWarranty, isFalse);
      }
    });

    test('ok：到期日 > 今天 + N 天（默认 N=30 → 2027-01-20 起为 ok）', () {
      final r = w('2027-01-20', null);
      expect(r.status, 'ok');
      expect(r.label, '保修中');
      expect(r.expiry, '2027-01-20');
      expect(r.daysRemaining, 31);
      expect(r.daysOverdue, 0);
      expect(r.remindDays, 30);
      expect(r.hasWarranty, isTrue);
      expect(w('2028-01-01', 30).status, 'ok');
    });

    test('upcoming：0 ≤ 剩余天数 ≤ N（含到期当日剩 0 天是 upcoming）', () {
      final r30 = w('2027-01-19', 30);
      expect(r30.status, 'upcoming');
      expect(r30.label, '即将到期');
      expect(r30.daysRemaining, 30);
      expect(r30.daysOverdue, 0);
      expect(w('2027-01-19', 29).status, 'ok');

      final someday = w('2026-12-21', 30);
      expect(someday.status, 'upcoming');
      expect(someday.daysRemaining, 1);

      final dueToday = w('2026-12-20', 30);
      expect(dueToday.status, 'upcoming');
      expect(dueToday.daysRemaining, 0);
      expect(dueToday.daysOverdue, 0);
      expect(dueToday.label, '即将到期');
    });

    test('expired：到期日 < 今天，daysRemaining 为负、daysOverdue 为正', () {
      final r = w('2026-12-19', 30);
      expect(r.status, 'expired');
      expect(r.label, '已过期');
      expect(r.daysRemaining, -1);
      expect(r.daysOverdue, 1);

      final old = w('2026-12-01', null);
      expect(old.status, 'expired');
      expect(old.daysRemaining, -19);
      expect(old.daysOverdue, 19);

      final noRemind = w('2026-12-19', -5);
      expect(noRemind.status, 'expired');
      expect(noRemind.daysRemaining, -1);
      expect(noRemind.remindDays, 0);
    });

    test('提前提醒天数规整：负数/0 → 0；小数向下取整；数字字符串可用；缺失 → 30', () {
      expect(w('2026-12-21', -5).status, 'ok');
      expect(w('2026-12-21', -5).remindDays, 0);
      expect(w('2026-12-20', -5).status, 'upcoming');
      expect(w('2026-12-21', 0).status, 'ok');
      expect(w('2026-12-20', 0).status, 'upcoming');
      expect(w('2027-01-20', '15').status, 'ok');
      expect(w('2027-01-20', 30).status, 'ok');
      expect(w('2027-01-20', 31).status, 'upcoming');
      expect(w('2027-01-10', 21.9).remindDays, 21);
      expect(w('2027-01-10', 21.9).status, 'upcoming');
      expect(w('2027-01-10', 20.9).status, 'ok');
      expect(w('2027-01-10', '21').status, 'upcoming');
      expect(w('2027-01-10', 'abc').remindDays, 30);
      // 非数回退默认 30 天：距到期 21 天 → upcoming
      expect(w('2027-01-10', 'abc').status, 'upcoming');
    });

    test('跨年/闰年天数：12-31→01-01 剩 1；2028-02-28→02-29 剩 1；2028-02-29→03-01 剩 1；2027-02-28→03-01 非闰年剩 1', () {
      final d1 = computeWarrantyStatus(warrantyExpiry: '2027-01-01', warrantyRemindDays: 30, today: '2026-12-31');
      expect(d1.daysRemaining, 1);
      expect(d1.status, 'upcoming');
      final d2 = computeWarrantyStatus(warrantyExpiry: '2028-02-29', warrantyRemindDays: 30, today: '2028-02-28');
      expect(d2.daysRemaining, 1);
      expect(d2.status, 'upcoming');
      final d3 = computeWarrantyStatus(warrantyExpiry: '2028-03-01', warrantyRemindDays: 30, today: '2028-02-29');
      expect(d3.daysRemaining, 1);
      expect(d3.status, 'upcoming');
      final d4 = computeWarrantyStatus(warrantyExpiry: '2027-03-01', warrantyRemindDays: 30, today: '2027-02-28');
      expect(d4.daysRemaining, 1);
      expect(d4.status, 'upcoming');
      final d5 = computeWarrantyStatus(warrantyExpiry: '2028-03-01', warrantyRemindDays: 30, today: '2028-02-28');
      expect(d5.daysRemaining, 2);
    });

    test('到期日 ISO 时间后缀被接受并规范化；now 回退当本地日期', () {
      final iso = w('2027-01-10T00:00:00Z', 30);
      expect(iso.expiry, '2027-01-10');
      expect(iso.status, 'upcoming');
      expect(iso.daysRemaining, 21);

      final viaNow = computeWarrantyStatus(warrantyExpiry: '2026-12-21', warrantyRemindDays: 30, now: DateTime(2026, 12, 20, 23, 59));
      expect(viaNow.status, 'upcoming');
      expect(viaNow.daysRemaining, 1);
    });
  });

  group('组合：computeAssetInsight / computeAssetInsightFromRow', () {
    test('新字段行：方法、保修、备注 trim、提醒天数透传', () {
      final insight = computeAssetInsightFromRow({
        'id': 'a1',
        'name': 'MacBook',
        'purchase_price': 12000,
        'purchase_date': '2026-01-01',
        'useful_life_months': 36,
        'salvage_value': 1000,
        'status': 'active',
        'depreciation_method': 'straight_line',
        'warranty_expiry': '2027-01-10',
        'warranty_remind_days': 30,
        'warranty_notes': '  AppleCare+ 延长保修  ',
      }, today: '2026-12-20');
      expect(insight.depreciation.currentBookValue, 8638.84);
      expect(insight.depreciation.accumulatedDepreciation, 3361.16);
      expect(insight.warranty.status, 'upcoming');
      expect(insight.warranty.daysRemaining, 21);
      expect(insight.warrantyNotes, 'AppleCare+ 延长保修');
    });

    test('旧行（无新列）：默认直线法、无保修、默认提醒 30、备注 null', () {
      final insight = computeAssetInsightFromRow({
        'id': 'old',
        'name': '旧相机',
        'purchase_price': 3000,
        'purchase_date': '2025-06-01',
        'useful_life_months': 24,
        'salvage_value': 100,
        'status': 'active',
      }, today: '2026-12-20');
      expect(insight.depreciation.method, 'straight_line');
      expect(insight.depreciation.methodFallback, isFalse);
      expect(insight.depreciation.warnings, isEmpty);
      expect(insight.depreciation.accumulatedDepreciation, 2174.94);
      expect(insight.depreciation.currentBookValue, 825.06);
      expect(insight.warranty.status, 'none');
      expect(insight.warranty.remindDays, 30);
      expect(insight.warrantyNotes, isNull);
    });

    test('新列有值：double_declining + 已过期保修 + 备注空白→null', () {
      final insight = computeAssetInsightFromRow({
        'purchase_price': 5000,
        'purchase_date': '2026-06-01',
        'useful_life_months': 24,
        'salvage_value': 500,
        'depreciation_method': 'double_declining',
        'warranty_expiry': '2026-12-01',
        'warranty_remind_days': 15,
        'warranty_notes': '   ',
      }, today: '2026-12-20');
      expect(insight.depreciation.method, 'double_declining');
      expect(insight.depreciation.monthsElapsed, 6);
      expect(insight.warranty.status, 'expired');
      expect(insight.warranty.daysOverdue, 19);
      expect(insight.warranty.remindDays, 15);
      expect(insight.warrantyNotes, isNull);
    });

    test('computeAssetInsight 直接传参：非法日期文本保修 → none/expiry null；today 缺省用 now', () {
      final insight = computeAssetInsight(
        purchasePrice: 5000,
        purchaseDate: '2026-06-01',
        usefulLifeMonths: 96,
        salvageValue: 500,
        depreciationMethod: 'straight_line',
        warrantyExpiry: '明年三月',
        warrantyRemindDays: 30,
        warrantyNotes: '整机延保',
        now: DateTime(2026, 12, 20, 12),
      );
      expect(insight.depreciation.asOf, '2026-12-20');
      expect(insight.depreciation.monthsElapsed, 6);
      expect(insight.depreciation.currentBookValue, 4718.72);
      expect(insight.depreciation.accumulatedDepreciation, 281.28);
      expect(insight.depreciation.thisMonthDepreciation, 46.88);
      expect(insight.warranty.status, 'none');
      expect(insight.warranty.expiry, isNull);
      expect(insight.warrantyNotes, '整机延保');
    });
  });
}
