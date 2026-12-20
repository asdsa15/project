import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/home_layout.dart';

/// 各区块高度 + 间隙 + 上下留白之和（它们就是整屏真实占用的高度）。
double _sumOfBlocks(HomeLayoutSpec s) {
  final blocks = s.topBarHeight +
      s.askHeight +
      s.nextHeight +
      s.quickHeight +
      s.focusHeight +
      s.summaryHeight +
      s.oilHeight +
      s.briefingHeight +
      s.allAskHeight;
  double gaps;
  if (s.emergencyOnly) {
    // nextHeight 已按 H - 56 - 8 计算，间距固定 8，不随 gap 字段变化。
    gaps = 8;
  } else if (s.twoColumn) {
    // 左列 1 个间距（顶栏—下一件事），右列 2 个间距（快捷—摘要—全部与查询）。
    gaps = s.gap * 3;
  } else {
    var visible = 0;
    if (s.topBarHeight > 0) visible++;
    if (s.askHeight > 0) visible++;
    if (s.nextHeight > 0) visible++;
    if (s.quickHeight > 0) visible++;
    if (s.showFocus && s.focusHeight > 0) visible++;
    if (s.summaryHeight > 0) visible++;
    if (s.showOil && s.oilHeight > 0) visible++;
    if (s.showBriefingRow && s.briefingHeight > 0) visible++;
    if (s.allAskHeight > 0) visible++;
    gaps = s.gap * (visible - 1);
  }
  return blocks + s.outerVerticalPadding * 2 + gaps;
}

void main() {
  group('档位判定', () {
    test('H ≥ 620 且字体倍率 ≤ 1.3 → normal', () {
      expect(computeHomeLayout(availableHeight: 620).mode, HomeLayoutMode.normal);
      expect(computeHomeLayout(availableHeight: 700).mode, HomeLayoutMode.normal);
      expect(
        computeHomeLayout(availableHeight: 620, textScale: 1.3).mode,
        HomeLayoutMode.normal,
      );
      expect(
        computeHomeLayout(availableHeight: 620.5, textScale: 1.0).mode,
        HomeLayoutMode.normal,
      );
    });

    test('500 ≤ H < 620 → compact', () {
      expect(computeHomeLayout(availableHeight: 500).mode, HomeLayoutMode.compact);
      expect(computeHomeLayout(availableHeight: 560).mode, HomeLayoutMode.compact);
      expect(computeHomeLayout(availableHeight: 619.9).mode, HomeLayoutMode.compact);
      expect(
        computeHomeLayout(availableHeight: 560, textScale: 1.15).mode,
        HomeLayoutMode.compact,
      );
    });

    test('H < 500 或大字放不下 → minimal', () {
      expect(computeHomeLayout(availableHeight: 499.9).mode, HomeLayoutMode.minimal);
      expect(computeHomeLayout(availableHeight: 499).mode, HomeLayoutMode.minimal);
      expect(computeHomeLayout(availableHeight: 450).mode, HomeLayoutMode.minimal);
      expect(computeHomeLayout(availableHeight: 400).mode, HomeLayoutMode.minimal);
      expect(computeHomeLayout(availableHeight: 384).mode, HomeLayoutMode.minimal);
      // 正常档放不下的大字 → 先退紧凑，再退极简。
      expect(
        computeHomeLayout(availableHeight: 560, textScale: 1.16).mode,
        HomeLayoutMode.minimal,
      );
      expect(
        computeHomeLayout(availableHeight: 620, textScale: 1.31).mode,
        HomeLayoutMode.minimal,
      );
      expect(
        computeHomeLayout(availableHeight: 900, textScale: 1.4).mode,
        HomeLayoutMode.minimal,
      );
    });

    test('384 ≤ H < 500 的极简档仍是单列，不转两列', () {
      for (final h in [384.0, 400.0, 450.0, 499.0]) {
        final s = computeHomeLayout(availableHeight: h);
        expect(s.mode, HomeLayoutMode.minimal);
        expect(s.twoColumn, isFalse, reason: 'H=$h');
        expect(s.emergencyOnly, isFalse, reason: 'H=$h');
        expect(s.isMinimal, isTrue, reason: 'H=$h');
      }
    });
  });

  group('normal 正常档（H ≥ 620）', () {
    test('H = 620 时的基准高度与方案一致，合计恰好 620', () {
      final s = computeHomeLayout(availableHeight: 620);
      expect(s.topBarHeight, 52);
      expect(s.askHeight, 48);
      expect(s.nextHeight, 96);
      expect(s.quickHeight, 64);
      expect(s.focusHeight, 128);
      expect(s.summaryHeight, 104);
      expect(s.oilHeight, 48);
      expect(s.briefingHeight, 48);
      expect(s.allAskHeight, 0);
      expect(s.gap, 2);
      expect(s.outerVerticalPadding, 9);
      expect(s.focusCount, 2);
      expect(s.summaryRows, 2);
      expect(s.quickColumns, 4);
      expect(s.showFocus, isTrue);
      expect(s.showOil, isTrue);
      expect(s.showBriefingRow, isTrue);
      expect(s.briefingInAskBar, isFalse);
      expect(s.twoColumn, isFalse);
      expect(s.emergencyOnly, isFalse);
      expect(s.fitsWithoutScroll, isTrue);
      expect(s.totalHeight, 620);
      expect(s.contentHeight, closeTo(588, 1e-9));
      expect(_sumOfBlocks(s), closeTo(620, 1e-9));
    });

    test('基准块高度之和 588 + 7 个间距 × 2 + 上下 9 × 2 = 620', () {
      final s = computeHomeLayout(availableHeight: 620);
      final blocks = s.topBarHeight +
          s.askHeight +
          s.nextHeight +
          s.quickHeight +
          s.focusHeight +
          s.summaryHeight +
          s.oilHeight +
          s.briefingHeight;
      expect(blocks, 588);
      expect(blocks + s.gap * 7 + s.outerVerticalPadding * 2, 620);
    });

    test('多余高度按比例分给主卡 / 重点 / 摘要，总高仍恰好等于 H', () {
      for (final h in [620.5, 621.0, 668.0, 700.0, 812.25, 1000.0]) {
        final s = computeHomeLayout(availableHeight: h);
        expect(s.mode, HomeLayoutMode.normal, reason: 'H=$h');
        expect(s.totalHeight, h, reason: 'H=$h');
        expect(
          _sumOfBlocks(s),
          closeTo(h, 1e-9),
          reason: 'H=$h 区块之和应等于可用高度',
        );
        final extra = h - 620;
        expect(s.nextHeight, closeTo(96 + extra * 0.5, 1e-9));
        expect(s.focusHeight, closeTo(128 + extra * 0.25, 1e-9));
        expect(s.summaryHeight, closeTo(104 + extra * 0.25, 1e-9));
        // 固定块不随多余高度漂移。
        expect(s.topBarHeight, 52);
        expect(s.askHeight, 48);
        expect(s.quickHeight, 64);
        expect(s.oilHeight, 48);
        expect(s.briefingHeight, 48);
        expect(s.summaryRowHeight, greaterThanOrEqualTo(48));
      }
    });

    test('H = 620 时摘要每行 52，扣掉上下内边距 4 后每行 48 可点', () {
      final s = computeHomeLayout(availableHeight: 620);
      expect(s.summaryRowHeight, 52);
    });
  });

  group('compact 紧凑档（500 ≤ H < 620）', () {
    test('H = 500 时在紧凑基准 480 上多出 20，按比例分配后合计恰好 500', () {
      final s = computeHomeLayout(availableHeight: 500);
      expect(s.mode, HomeLayoutMode.compact);
      expect(s.topBarHeight, 48);
      expect(s.askHeight, 48);
      expect(s.nextHeight, closeTo(76 + 20 * 0.4, 1e-9));
      expect(s.quickHeight, 52);
      expect(s.focusHeight, closeTo(80 + 20 * 0.3, 1e-9));
      expect(s.summaryHeight, closeTo(96 + 20 * 0.3, 1e-9));
      expect(s.oilHeight, 48);
      expect(s.briefingHeight, 0);
      expect(s.allAskHeight, 0);
      expect(s.gap, 2);
      expect(s.outerVerticalPadding, 10);
      expect(s.focusCount, 1);
      expect(s.summaryRows, 2);
      expect(s.quickColumns, 4);
      expect(s.showFocus, isTrue);
      expect(s.showOil, isTrue);
      expect(s.showBriefingRow, isFalse);
      expect(s.briefingInAskBar, isTrue, reason: '简报入口并入查询框右侧，不可丢');
      expect(s.twoColumn, isFalse);
      expect(s.fitsWithoutScroll, isTrue);
      expect(_sumOfBlocks(s), closeTo(500, 1e-9));
      expect(s.summaryRowHeight, closeTo(51, 1e-9));
    });

    test('紧凑档设计基准 448 + 6 个间距 × 2 + 上下 10 × 2 = 480；H = 560 时多出 80 按比例分', () {
      final s = computeHomeLayout(availableHeight: 480);
      // 480 低于紧凑档下限，应落回极简，而不是强行紧凑。
      expect(s.mode, HomeLayoutMode.minimal);

      final c = computeHomeLayout(availableHeight: 560);
      final blocks = c.topBarHeight +
          c.askHeight +
          c.nextHeight +
          c.quickHeight +
          c.focusHeight +
          c.summaryHeight +
          c.oilHeight;
      expect(blocks, closeTo(448 + 80, 1e-9));
      expect(blocks + c.gap * 6 + c.outerVerticalPadding * 2, 560);
      expect(c.nextHeight, closeTo(76 + 80 * 0.4, 1e-9));
      expect(c.focusHeight, closeTo(80 + 80 * 0.3, 1e-9));
      expect(c.summaryHeight, closeTo(96 + 80 * 0.3, 1e-9));
    });

    test('多余高度按比例分配，总高仍恰好等于 H', () {
      for (final h in [500.5, 520.0, 560.0, 600.0, 619.5, 619.99]) {
        final s = computeHomeLayout(availableHeight: h);
        expect(s.mode, HomeLayoutMode.compact, reason: 'H=$h');
        expect(s.totalHeight, h, reason: 'H=$h');
        expect(_sumOfBlocks(s), closeTo(h, 1e-9), reason: 'H=$h');
        final extra = h - 480;
        expect(s.nextHeight, closeTo(76 + extra * 0.4, 1e-9));
        expect(s.focusHeight, closeTo(80 + extra * 0.3, 1e-9));
        expect(s.summaryHeight, closeTo(96 + extra * 0.3, 1e-9));
        expect(s.summaryRowHeight, greaterThanOrEqualTo(48));
        expect(s.briefingInAskBar, isTrue);
      }
    });
  });

  group('minimal 极简档（H < 500 或大字）', () {
    test('H = 384 单列极简：48 / 88 / 56 / 112 / 56，留白 16 + 间距 8', () {
      final s = computeHomeLayout(availableHeight: 384);
      expect(s.mode, HomeLayoutMode.minimal);
      expect(s.topBarHeight, 48);
      expect(s.askHeight, 0);
      expect(s.nextHeight, 88);
      expect(s.quickHeight, 56);
      expect(s.focusHeight, 0);
      expect(s.summaryHeight, 112);
      expect(s.oilHeight, 0);
      expect(s.briefingHeight, 0);
      expect(s.allAskHeight, 56);
      expect(s.gap, 2);
      expect(s.outerVerticalPadding, 8);
      expect(s.quickColumns, 2);
      expect(s.summaryRows, 2);
      expect(s.focusCount, 0);
      expect(s.showFocus, isFalse);
      expect(s.showOil, isFalse);
      expect(s.showBriefingRow, isFalse);
      expect(s.briefingInAskBar, isFalse);
      expect(s.twoColumn, isFalse);
      expect(s.emergencyOnly, isFalse);
      expect(s.fitsWithoutScroll, isTrue);
      expect(_sumOfBlocks(s), closeTo(384, 1e-9));
      expect(s.summaryRowHeight, 56);
    });

    test('单列极简的基准块 360 + 4 个间距 × 2 + 上下 8 × 2 = 384', () {
      final s = computeHomeLayout(availableHeight: 384);
      final blocks = s.topBarHeight +
          s.nextHeight +
          s.quickHeight +
          s.summaryHeight +
          s.allAskHeight;
      expect(blocks, 360);
      expect(blocks + s.gap * 4 + s.outerVerticalPadding * 2, 384);
    });

    test('H 在 384–499 的多余高度按比例分配，总高仍等于 H', () {
      for (final h in [384.5, 400.0, 430.0, 470.0, 480.0, 499.0, 499.9]) {
        final s = computeHomeLayout(availableHeight: h);
        expect(s.mode, HomeLayoutMode.minimal, reason: 'H=$h');
        expect(s.twoColumn, isFalse, reason: 'H=$h');
        expect(s.totalHeight, h, reason: 'H=$h');
        expect(_sumOfBlocks(s), closeTo(h, 1e-9), reason: 'H=$h');
        final extra = h - 384;
        expect(s.nextHeight, closeTo(88 + extra * 0.4, 1e-9));
        expect(s.quickHeight, closeTo(56 + extra * 0.2, 1e-9));
        expect(s.summaryHeight, closeTo(112 + extra * 0.4, 1e-9));
        expect(s.allAskHeight, 56);
        expect(s.summaryRowHeight, greaterThanOrEqualTo(56));
      }
    });

    test('大字（1.31 以上）在 H = 620 时进入极简单列，不硬塞正常档', () {
      for (final ts in [1.31, 1.4, 1.6]) {
        final s = computeHomeLayout(availableHeight: 620, textScale: ts);
        expect(s.mode, HomeLayoutMode.minimal, reason: 'ts=$ts');
        expect(s.twoColumn, isFalse, reason: 'ts=$ts');
        expect(s.showFocus, isFalse, reason: 'ts=$ts');
        expect(s.briefingInAskBar, isFalse, reason: 'ts=$ts');
        expect(s.allAskHeight, 56, reason: 'ts=$ts');
        expect(_sumOfBlocks(s), closeTo(620, 1e-9), reason: 'ts=$ts');
      }
      // 1.16：620 仍可正常档；560 时正常档不够高、紧凑档又超 1.15，只能极简。
      expect(
        computeHomeLayout(availableHeight: 620, textScale: 1.16).mode,
        HomeLayoutMode.normal,
      );
      expect(
        computeHomeLayout(availableHeight: 560, textScale: 1.16).mode,
        HomeLayoutMode.minimal,
      );
    });
  });

  group('两列 / 仅紧急提醒的极端降级', () {
    test('字体倍率 ≥ 2.0 时转两列：顶栏 / 下一件事 | 快捷 / 摘要 / 全部与查询', () {
      final s = computeHomeLayout(availableHeight: 640, textScale: 2.0);
      expect(s.mode, HomeLayoutMode.minimal);
      expect(s.twoColumn, isTrue);
      expect(s.emergencyOnly, isFalse);
      expect(s.topBarHeight, 48);
      expect(s.askHeight, 0);
      expect(s.nextHeight, 640 - 48 - 8);
      expect(s.quickHeight, 56);
      expect(s.focusHeight, 0);
      expect(s.summaryHeight, 640 - 56 - 48 - 16);
      expect(s.oilHeight, 0);
      expect(s.briefingHeight, 0);
      expect(s.allAskHeight, 48);
      expect(s.quickColumns, 2);
      expect(s.gap, 8);
      expect(s.outerVerticalPadding, 0);
      expect(s.focusCount, 0);
      expect(s.showFocus, isFalse);
      expect(s.showOil, isFalse);
      expect(s.showBriefingRow, isFalse);
      expect(s.briefingInAskBar, isFalse);
      expect(s.fitsWithoutScroll, isTrue);
      // 左列：顶栏 + 间距 + 下一件事 = H
      expect(s.topBarHeight + s.gap + s.nextHeight, closeTo(640, 1e-9));
      // 右列：快捷 + 间距 + 摘要 + 间距 + 全部与查询 = H
      expect(
        s.quickHeight + s.gap + s.summaryHeight + s.gap + s.allAskHeight,
        closeTo(640, 1e-9),
      );
      expect(s.summaryRowHeight, (640 - 120) / 2);
    });

    test('240 ≤ H < 384：即使字体不大也转两列，摘要每行仍 ≥ 48', () {
      for (final h in [240.0, 300.0, 360.0, 383.9]) {
        final s = computeHomeLayout(availableHeight: h, textScale: 1.0);
        expect(s.mode, HomeLayoutMode.minimal, reason: 'H=$h');
        expect(s.twoColumn, isTrue, reason: 'H=$h');
        expect(s.emergencyOnly, isFalse, reason: 'H=$h');
        expect(s.nextHeight, h - 56, reason: 'H=$h');
        expect(s.summaryHeight, h - 120, reason: 'H=$h');
        expect(s.topBarHeight + s.gap + s.nextHeight, closeTo(h, 1e-9));
        expect(
          s.quickHeight + s.gap + s.summaryHeight + s.gap + s.allAskHeight,
          closeTo(h, 1e-9),
        );
        expect(s.summaryRowHeight, greaterThanOrEqualTo(60), reason: 'H=$h');
      }
    });

    test('H < 240：只保留下一件事（撑满）+ 8 间距 + 全部功能和查询 56', () {
      for (final h in [239.0, 200.0, 120.0, 64.0]) {
        final s = computeHomeLayout(availableHeight: h);
        expect(s.mode, HomeLayoutMode.minimal, reason: 'H=$h');
        expect(s.emergencyOnly, isTrue, reason: 'H=$h');
        expect(s.twoColumn, isFalse, reason: 'H=$h');
        expect(s.topBarHeight, 0, reason: 'H=$h');
        expect(s.quickHeight, 0, reason: 'H=$h');
        expect(s.summaryHeight, 0, reason: 'H=$h');
        expect(s.focusHeight, 0, reason: 'H=$h');
        expect(s.oilHeight, 0, reason: 'H=$h');
        expect(s.briefingHeight, 0, reason: 'H=$h');
        expect(s.allAskHeight, 56, reason: 'H=$h');
        // 间距 8 已包含在 nextHeight = H - 56 - 8 里，gap 字段为 0。
        expect(s.gap, 0, reason: 'H=$h');
        expect(s.nextHeight, h - 64, reason: 'H=$h');
        expect(s.nextHeight + 8 + s.allAskHeight, closeTo(h, 1e-9));
        expect(s.briefingInAskBar, isFalse);
        expect(s.fitsWithoutScroll, isTrue);
        expect(s.summaryRows, 0);
        expect(s.summaryRowHeight, 0);
        expect(s.totalHeight, h);
      }
    });
  });

  group('健壮性与连续性', () {
    test('非法 / 极端输入不抛异常，返回有限且自洽的规格', () {
      for (final h in [0.0, -10.0, double.nan, double.negativeInfinity]) {
        final s = computeHomeLayout(availableHeight: h);
        expect(s.mode, HomeLayoutMode.minimal, reason: 'H=$h');
        expect(s.emergencyOnly, isTrue, reason: 'H=$h');
        expect(s.totalHeight, 0, reason: 'H=$h');
        expect(s.nextHeight, 0, reason: 'H=$h');
        expect(s.allAskHeight, 56, reason: 'H=$h');
        expect(s.availableHeight.isFinite, isTrue);
      }
      for (final ts in [0.0, -1.0, double.nan, double.infinity]) {
        final sNormal = computeHomeLayout(availableHeight: 700, textScale: ts);
        expect(sNormal.mode, HomeLayoutMode.normal, reason: 'ts=$ts');
        expect(sNormal.textScale, 1.0, reason: 'ts=$ts');
        final sCompact = computeHomeLayout(availableHeight: 560, textScale: ts);
        expect(sCompact.mode, HomeLayoutMode.compact, reason: 'ts=$ts');
        expect(sCompact.textScale, 1.0, reason: 'ts=$ts');
      }
      final inf = computeHomeLayout(availableHeight: double.infinity);
      expect(inf.availableHeight, 0);
      expect(inf.totalHeight, 0);
    });

    test('每个中间档位：区块高度之和恒等于可用高度（不滚动、不留缝）', () {
      for (var h = 384.0; h <= 1400.0; h += 0.5) {
        final s = computeHomeLayout(availableHeight: h);
        expect(_sumOfBlocks(s), closeTo(h, 1e-6), reason: 'H=$h');
        expect(s.totalHeight, h, reason: 'H=$h');
        expect(s.fitsWithoutScroll, isTrue, reason: 'H=$h');
      }
    });

    test('紧凑档所有高度下摘要两行每行都 ≥ 48（可点）', () {
      for (var h = 500.0; h < 620.0; h += 1.0) {
        final s = computeHomeLayout(availableHeight: h);
        expect(s.mode, HomeLayoutMode.compact, reason: 'H=$h');
        expect(s.summaryRowHeight, greaterThanOrEqualTo(48), reason: 'H=$h');
      }
    });
  });

  group('homeLineFits', () {
    test('按倍率缩放后仍放得下才返回 true', () {
      expect(
        homeLineFits(fontSize: 16, textScale: 1.0, maxHeight: 20.001),
        isTrue,
      );
      expect(
        homeLineFits(fontSize: 16, textScale: 1.0, maxHeight: 19.9),
        isFalse,
      );
      expect(
        homeLineFits(fontSize: 16, textScale: 1.3, maxHeight: 26.01),
        isTrue,
      );
      expect(
        homeLineFits(fontSize: 16, textScale: 1.3, maxHeight: 25.9),
        isFalse,
      );
      expect(
        homeLineFits(
          fontSize: 12,
          textScale: 2.0,
          maxHeight: 31.21,
          lineHeight: 1.3,
        ),
        isTrue,
      );
    });

    test('非正高度 / 非正字号 / 非法倍率的安全行为', () {
      expect(homeLineFits(fontSize: 16, textScale: 1.0, maxHeight: 0), isFalse);
      expect(homeLineFits(fontSize: 16, textScale: 1.0, maxHeight: -1), isFalse);
      expect(homeLineFits(fontSize: 0, textScale: 1.0, maxHeight: 100), isFalse);
      expect(homeLineFits(fontSize: -4, textScale: 1.0, maxHeight: 100), isFalse);
      expect(
        homeLineFits(fontSize: 16, textScale: double.nan, maxHeight: 20),
        isTrue,
      );
      expect(
        homeLineFits(fontSize: 16, textScale: 0, maxHeight: 20),
        isTrue,
      );
    });
  });
}
