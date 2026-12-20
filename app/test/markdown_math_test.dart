// MarkdownMessageView × MathView 集成测试：
// 块级/行内公式识别、货币误判防护、上下文字号继承，以及旧 Markdown 能力的回归。
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:lifeos_app/widgets/markdown_message_view.dart';
import 'package:lifeos_app/widgets/math_view.dart';

const Color _textColor = Color(0xFF222222);

Future<void> _pumpMd(WidgetTester tester, String text, {double width = 420}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: SizedBox(
            width: width,
            child: MarkdownMessageView(text: text, textColor: _textColor),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

/// MarkdownMessageView 子树内全部 RichText（含 Text / Text.rich / MathView 叶子）。
Iterable<RichText> _richTexts(WidgetTester tester) {
  return tester.widgetList<RichText>(
    find.descendant(of: find.byType(MarkdownMessageView), matching: find.byType(RichText)),
  );
}

/// 整个 Markdown 消息渲染出的纯文本（各 RichText 顺序拼接）。
String _allText(WidgetTester tester) => _richTexts(tester).map((rt) => rt.text.toPlainText()).join();

/// 所有 RichText 下的 TextSpan 叶子（保留文字与样式）。
List<TextSpan> _leafSpans(WidgetTester tester) {
  final out = <TextSpan>[];
  for (final rt in _richTexts(tester)) {
    rt.text.visitChildren((InlineSpan span) {
      if (span is TextSpan && span.text != null && span.text!.isNotEmpty) {
        out.add(span);
      }
      return true;
    });
  }
  return out;
}

Iterable<MathView> _mathViews(WidgetTester tester) => tester.widgetList<MathView>(find.byType(MathView));

Map<String, List<MathView>> _mathByTex(WidgetTester tester) {
  final map = <String, List<MathView>>{};
  for (final mv in _mathViews(tester)) {
    map.putIfAbsent(mv.tex, () => <MathView>[]).add(mv);
  }
  return map;
}

void main() {
  group('Markdown × 数学公式', () {
    testWidgets(r'独立 $$...$$ 块公式渲染为居中的 display MathView，源码不再出现', (tester) async {
      const formula = r'\frac{a}{b} + \sum_{i=1}^{n} i = \frac{n(n+1)}{2}';
      await _pumpMd(tester, '前文\n\n\$\$$formula\$\$\n\n后文');
      expect(tester.takeException(), isNull);

      final mvs = _mathViews(tester).toList();
      expect(mvs, hasLength(1), reason: '只应有一个行间 MathView');
      expect(mvs.single.display, isTrue);
      expect(mvs.single.tex, formula);
      expect(mvs.single.fontSize, 16.5);
      expect(mvs.single.color, _textColor);

      final plain = _allText(tester);
      expect(plain, contains('前文'));
      expect(plain, contains('后文'));
      expect(plain, contains('∑'));
      expect(plain, isNot(contains(r'\frac')));
      expect(plain, isNot(contains(r'\sum')));
      expect(plain, isNot(contains(r'\$')));

      // 居中：MathView 外层由 Align(center) 包裹。
      final align = tester.widget<Align>(
        find.ancestor(of: find.byType(MathView), matching: find.byType(Align)).first,
      );
      expect(align.alignment, Alignment.center);
    });

    testWidgets(r'多行 $$、裸 \[ \] 块、闭定界符后的同行文字都正确', (tester) async {
      const md = r'''计算如下：
$$
\frac{1}{2} +
\sqrt{x}
$$
结束
\[
\begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}
\]
\[ E = mc^2 \] 后接文字''';
      await _pumpMd(tester, md);
      expect(tester.takeException(), isNull);

      final mvs = _mathViews(tester).toList();
      expect(mvs, hasLength(3));
      expect(mvs.every((m) => m.display), isTrue);
      expect(mvs[0].tex, contains(r'\frac{1}{2}'));
      expect(mvs[0].tex, contains(r'\sqrt{x}'));
      expect(mvs[0].tex, isNot(contains(r'$$')));
      expect(mvs[1].tex, contains(r'\begin{pmatrix}'));
      expect(mvs[1].tex, isNot(contains(r'\[')));
      expect(mvs[2].tex, 'E = mc^2');

      final plain = _allText(tester);
      expect(plain, contains('计算如下：'));
      expect(plain, contains('结束'));
      expect(plain, contains('后接文字'));
      expect(plain, isNot(contains(r'\frac')));
      expect(plain, isNot(contains(r'\begin')));
      expect(plain, isNot(contains(r'pmatrix')));
      expect(plain, isNot(contains(r'\[')));
      expect(plain, isNot(contains(r'\]')));
      // 矩阵内容按行列渲染，不崩、不丢。
      expect(plain, contains('1'));
      expect(plain, contains('4'));
    });

    testWidgets(r'行内 $...$ 与 \(...\) 在标题/段落/列表/任务/引用/表格中生效并继承上下文字号', (tester) async {
      const md = r'''# 标题 $a^2+b^2=c^2$

段落里有 $x^2$ 和 \(y = \frac{1}{2}\) 两种写法。

- 项目一 $\alpha \times \beta$
- [x] 已完成 $\sum_{i=1}^{n} i$
- [ ] 未完成 $\int_0^1 x^2\,dx$

1. 第一步 $\lim_{x \to 0} \frac{\sin x}{x}=1$

> 引用 $e^{i\pi}+1=0$

| 公式 | 说明 |
| --- | --- |
| $\frac{a}{b}$ | 分数 |
| $\left|x\right|$ | 绝对值 |
| \(E=mc^2\) | 勾股 |
''';
      await _pumpMd(tester, md, width: 460);
      expect(tester.takeException(), isNull);

      final all = _mathViews(tester).toList();
      expect(all, hasLength(11), reason: '标题1 + 段落2 + 列表3 + 有序1 + 引用1 + 表格3');
      expect(all.every((m) => !m.display), isTrue, reason: '行内公式都应是 display:false');

      final byTex = _mathByTex(tester);
      expect(byTex.keys.toSet(), <String>{
        'a^2+b^2=c^2',
        'x^2',
        r'y = \frac{1}{2}',
        r'\alpha \times \beta',
        r'\sum_{i=1}^{n} i',
        r'\int_0^1 x^2\,dx',
        r'\lim_{x \to 0} \frac{\sin x}{x}=1',
        r'e^{i\pi}+1=0',
        r'\frac{a}{b}',
        r'\left|x\right|',
        'E=mc^2',
      });

      // 字号跟随当前文本样式
      expect(byTex['a^2+b^2=c^2']!.single.fontSize, 18.0, reason: '一级标题');
      expect(byTex['a^2+b^2=c^2']!.single.fontWeight, FontWeight.bold, reason: '标题加粗传递到公式');
      expect(byTex['x^2']!.single.fontSize, 14.5);
      expect(byTex[r'y = \frac{1}{2}']!.single.fontSize, 14.5, reason: r'\(...\) 与段落同字号');
      expect(byTex[r'y = \frac{1}{2}']!.single.color, _textColor);
      expect(byTex[r'\alpha \times \beta']!.single.fontSize, 14.5);
      expect(byTex[r'\sum_{i=1}^{n} i']!.single.fontSize, 14.5);
      expect(byTex[r'\int_0^1 x^2\,dx']!.single.fontSize, 14.5);
      expect(byTex[r'\lim_{x \to 0} \frac{\sin x}{x}=1']!.single.fontSize, 14.5, reason: '有序列表');
      expect(byTex[r'e^{i\pi}+1=0']!.single.fontSize, 14.5, reason: '引用');
      expect(byTex[r'e^{i\pi}+1=0']!.single.color, _textColor.withValues(alpha: 0.86));
      expect(byTex[r'\frac{a}{b}']!.single.fontSize, 13.0, reason: '表格单元格');
      expect(byTex[r'\left|x\right|']!.single.fontSize, 13.0);
      expect(byTex['E=mc^2']!.single.fontSize, 13.0);

      // 表格内公式不破坏列结构
      final tableFinder = find.byType(Table);
      expect(tableFinder, findsOneWidget);
      final table = tester.widget<Table>(tableFinder);
      expect(table.children.length, 4, reason: '表头 + 3 行数据');
      for (final row in table.children) {
        expect(row.children.length, 2, reason: r'$\left|x\right|$ 里的竖线不应拆列');
      }

      final plain = _allText(tester);
      for (final expected in <String>[
        '标题', '段落里有', '两种写法', '项目一', '已完成', '未完成', '第一步', '引用',
        '分数', '绝对值', '勾股', '☑', '☐', '•', '1.',
      ]) {
        expect(plain, contains(expected), reason: '缺少文本 "$expected"');
      }
      for (final cmd in <String>[r'\frac', r'\sum', r'\lim', r'\int', r'\alpha', r'\left', r'\begin']) {
        expect(plain, isNot(contains(cmd)), reason: '不应再出现公式源码 $cmd');
      }
      expect(plain, isNot(contains('x^2')));
      expect(plain, isNot(contains('^')));
    });

    testWidgets(r'货币 $5、$ 5、¥、$5 到 $10、\$x\$ 等不被误判为公式', (tester) async {
      await _pumpMd(
        tester,
        r'价格 $5，折扣 $ 5，人民币 ¥ 500，区间 $5 到 $10，还有 $x $ 和 $x$2 都不是公式，'
        r'转义 \$y\$ 不是公式，总计 $12.50，单独的 $ 符号也不是公式。',
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(MathView), findsNothing, reason: r'以上都不满足 $...$ 的边界规则');

      final plain = _allText(tester);
      for (final raw in <String>[
        r'$5',
        r'$ 5',
        '¥ 500',
        r'$5 到 $10',
        r'$x $',
        r'$x$2',
        r'\$y\$',
        r'$12.50',
        r'单独的 $ 符号',
      ]) {
        expect(plain, contains(raw), reason: '货币/普通文本 "$raw" 应原样显示');
      }
    });

    testWidgets(r'表格中的货币 $5 照常拆列，公式内的竖线不拆列', (tester) async {
      const md = r'''
| 项目 | 价格 | 公式 |
| --- | --- | --- |
| 苹果 | $5 | $\left|x\right|$ |
| 香蕉 | $ 3 | $a|b$ |
''';
      await _pumpMd(tester, md, width: 460);
      expect(tester.takeException(), isNull);

      final table = tester.widget<Table>(find.byType(Table));
      expect(table.children.length, 3, reason: '表头 + 2 行数据');
      expect(table.children.every((r) => r.children.length == 3), isTrue, reason: r'货币 $5 与公式内竖线都不应影响拆列');
      final mvs = _mathViews(tester).toList();
      expect(mvs.map((m) => m.tex).toList(), <String>[r'\left|x\right|', 'a|b']);
      final plain = _allText(tester);
      for (final raw in <String>[r'$5', r'$ 3', '苹果', '香蕉', '价格']) {
        expect(plain, contains(raw));
      }
    });

    testWidgets(r'中文标点紧邻 $a$、$b$ 时仍能识别为行内公式', (tester) async {
      await _pumpMd(tester, r'设 $a$、$b$ 为实数，且 $x<y$。');
      expect(tester.takeException(), isNull);
      final mvs = _mathViews(tester).toList();
      expect(mvs.map((m) => m.tex).toList(), <String>['a', 'b', 'x<y']);
      expect(mvs.every((m) => !m.display), isTrue);
      final plain = _allText(tester);
      expect(plain, isNot(contains(r'$')));
      expect(plain, contains('为实数'));
      expect(plain, contains('。'));
    });

    testWidgets(r'$...$ 内容不能跨行，孤立的 $ 保持原样', (tester) async {
      const md = '第一行 ' r'$x' '\n第二行 y' r'$ 与 $z$ 以及单独的 $ 符号';
      await _pumpMd(tester, md);
      expect(tester.takeException(), isNull);

      final mvs = _mathViews(tester).toList();
      expect(mvs, hasLength(1), reason: r'只有同行的 $z$ 是公式');
      expect(mvs.single.tex, 'z');
      final plain = _allText(tester);
      expect(plain, contains(r'第一行 $x'));
      expect(plain, contains(r'第二行 y$ 与 '));
      expect(plain, contains(r'单独的 $ 符号'));
    });

    testWidgets(r'代码块与行内代码中的 \frac、$...$ 保持原始文本', (tester) async {
      const md = r'''行内代码 `$\frac{1}{2}$` 与 `$x$` 不应渲染。

```latex
$$\frac{a}{b}$$
$$x^2$$
```
''';
      await _pumpMd(tester, md);
      expect(tester.takeException(), isNull);
      expect(find.byType(MathView), findsNothing);

      final plain = _allText(tester);
      // 行内代码反引号被去掉、内容保留；代码块保留 $$ 与 \frac 原文。
      expect(plain, contains(r'$\frac{1}{2}$'));
      expect(plain, contains(r'$x$'));
      expect(plain, contains(r'$$\frac{a}{b}$$'));
      expect(plain, contains(r'$$x^2$$'));
      expect(plain, contains('不应渲染'));
      expect(plain, isNot(contains('```')));
    });

    testWidgets(r'加粗段落内的公式照常渲染并继承粗体字重', (tester) async {
      await _pumpMd(tester, r'**公式 $\frac{1}{2}$ 加粗** 与普通 $x$');
      expect(tester.takeException(), isNull);

      final mvs = _mathViews(tester).toList();
      expect(mvs, hasLength(2));
      expect(mvs[0].tex, r'\frac{1}{2}');
      expect(mvs[0].fontWeight, FontWeight.bold);
      expect(mvs[0].display, isFalse);
      expect(mvs[1].tex, 'x');
      expect(mvs[1].fontWeight, isNull);

      final spans = _leafSpans(tester);
      final boldTail = spans.where((s) => (s.text ?? '').contains('加粗')).toList();
      expect(boldTail, isNotEmpty);
      expect(boldTail.first.style?.fontWeight, FontWeight.bold);
      final plain = _allText(tester);
      expect(plain, contains('公式'));
      expect(plain, contains('与普通'));
      expect(plain, isNot(contains(r'\frac')));
      expect(plain, isNot(contains('**')));
    });

    testWidgets(r'*斜体* 与 _斜体_ 生效，snake_case 变量名不被误伤', (tester) async {
      await _pumpMd(tester, r'变量 my_long_name 与函数 foo_bar_baz 保持原样；_斜体_ 与 *星号斜体* 生效。');
      expect(tester.takeException(), isNull);

      final plain = _allText(tester);
      expect(plain, contains('my_long_name'));
      expect(plain, contains('foo_bar_baz'));
      expect(plain, isNot(contains('_斜体_')));
      expect(plain, isNot(contains('*星号斜体*')));
      expect(plain, contains('斜体'));
      expect(plain, contains('星号斜体'));

      final spans = _leafSpans(tester);
      final snake = spans.where((s) => (s.text ?? '').contains('my_long_name')).toList();
      expect(snake, isNotEmpty);
      expect(snake.first.style?.fontStyle, isNot(FontStyle.italic), reason: '变量下划线不应变成斜体');
      final snake2 = spans.where((s) => (s.text ?? '').contains('foo_bar_baz')).toList();
      expect(snake2, isNotEmpty);
      expect(snake2.first.style?.fontStyle, isNot(FontStyle.italic));

      expect(spans.any((s) => s.text == '斜体' && s.style?.fontStyle == FontStyle.italic), isTrue,
          reason: '_斜体_ 应渲染为斜体');
      expect(spans.any((s) => s.text == '星号斜体' && s.style?.fontStyle == FontStyle.italic), isTrue,
          reason: '*星号斜体* 应渲染为斜体');
    });

    testWidgets('旧 Markdown 能力不回退：标题/粗体/斜体/删除线/行内代码/链接/列表/任务/表格/引用/代码块/分割线', (tester) async {
      const md = r'''# 一级标题
## 二级标题

这是**粗体**、*斜体*、_下划线斜体_、~~删除线~~与 `inline code`，还有 [链接](https://example.com)。

- 无序项 A
- 无序项 B

1. 有序一
2. 有序二

- [x] 勾选任务
- [ ] 未勾选任务

> 引用内容第一行
> 引用第二行

| 列一 | 列二 |
| --- | --- |
| 值1 | 值2 |

```dart
final x = 1;
```

---
''';
      await _pumpMd(tester, md, width: 520);
      expect(tester.takeException(), isNull);
      expect(find.byType(MathView), findsNothing, reason: '纯 Markdown 不应产生公式');

      final spans = _leafSpans(tester);
      TextSpan leaf(String text) {
        return spans.firstWhere(
          (s) => s.text == text,
          orElse: () => throw TestFailure('未找到文本片段 "$text"；实际片段：${spans.map((s) => s.text).toList()}'),
        );
      }

      // 标题
      expect(leaf('一级标题').style?.fontSize, 18.0);
      expect(leaf('一级标题').style?.fontWeight, FontWeight.bold);
      expect(leaf('二级标题').style?.fontSize, 16.5);
      expect(leaf('二级标题').style?.fontWeight, FontWeight.bold);

      // 行内样式
      expect(leaf('粗体').style?.fontWeight, FontWeight.bold);
      expect(leaf('斜体').style?.fontStyle, FontStyle.italic);
      expect(leaf('下划线斜体').style?.fontStyle, FontStyle.italic);
      expect(leaf('删除线').style?.decoration, TextDecoration.lineThrough);
      expect(leaf('inline code').style?.fontFamily, 'monospace');
      final link = leaf('链接');
      expect(link.recognizer, isA<TapGestureRecognizer>());
      expect(link.style?.decoration, TextDecoration.underline);

      // 列表 / 有序 / 任务
      final plain = _allText(tester);
      expect(plain, contains('•'));
      expect(leaf('无序项 A').text, '无序项 A');
      expect(leaf('无序项 B').text, '无序项 B');
      expect(spans.any((s) => s.text == '1.'), isTrue, reason: '有序列表编号 1.');
      expect(spans.any((s) => s.text == '2.'), isTrue, reason: '有序列表编号 2.');
      expect(leaf('有序一').text, '有序一');
      expect(leaf('有序二').text, '有序二');
      expect(spans.any((s) => s.text == '☑'), isTrue, reason: '已完成任务标记');
      expect(spans.any((s) => s.text == '☐'), isTrue, reason: '未完成任务标记');
      expect(plain, contains('勾选任务'));
      expect(plain, contains('未勾选任务'));

      // 引用
      expect(plain, contains('引用内容第一行'));
      expect(plain, contains('引用第二行'));

      // 表格
      final tableFinder = find.byType(Table);
      expect(tableFinder, findsOneWidget);
      final table = tester.widget<Table>(tableFinder);
      expect(table.children.length, 2, reason: '表头 + 1 行数据');
      expect(table.children.every((r) => r.children.length == 2), isTrue);
      expect(plain, contains('列一'));
      expect(plain, contains('列二'));
      expect(plain, contains('值1'));
      expect(plain, contains('值2'));

      // 代码块
      expect(plain, contains('final x = 1;'));
      expect(plain, isNot(contains('```')));

      // 分割线
      expect(find.byType(Divider), findsWidgets);
    });

    testWidgets('窄屏下超宽行间公式由横向 SingleChildScrollView 包住，不溢出', (tester) async {
      const md = r'''$$
\sum_{i=1}^{n}\frac{1}{i^2}+\prod_{k=1}^{m}\left(1+\frac{x_k}{k}\right)+\int_0^1 x^2\,dx
$$''';
      await _pumpMd(tester, md, width: 180);
      expect(tester.takeException(), isNull, reason: '不应出现 RenderFlex overflow');

      final mvs = _mathViews(tester).toList();
      expect(mvs, hasLength(1));
      expect(mvs.single.display, isTrue);

      final horizontal = find.ancestor(
        of: find.byType(MathView),
        matching: find.byWidgetPredicate(
          (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
        ),
      );
      expect(horizontal, findsOneWidget, reason: '行间公式外层应有横向滚动容器');

      final scrollable = find.descendant(of: horizontal, matching: find.byType(Scrollable));
      expect(scrollable, findsOneWidget);
      final position = tester.state<ScrollableState>(scrollable).position;
      expect(position.maxScrollExtent, greaterThan(0), reason: '公式比 180px 视口宽，应可横向滚动');
      expect(tester.getSize(find.byType(MathView)).width, greaterThan(180));
    });

    testWidgets(r'流式未闭合的 $$、缺少参数的 \frac 与未知命令不跳出异常且不吞内容', (tester) async {
      await _pumpMd(
        tester,
        r'''前面的话

$$
\frac{1}{2}''',
      );
      expect(tester.takeException(), isNull);
      var mvs = _mathViews(tester).toList();
      expect(mvs, hasLength(1));
      expect(mvs.single.display, isTrue);
      expect(mvs.single.tex, r'\frac{1}{2}');
      var plain = _allText(tester);
      expect(plain, contains('前面的话'));
      expect(plain, contains('1'));
      expect(plain, contains('2'));
      expect(plain, isNot(contains(r'\frac')));
      expect(plain, isNot(contains(r'$$')));

      // 行内公式里只有不完整的 \frac：显示可读命令名，不吞内容
      await _pumpMd(tester, r'残缺 $\frac$ 结束');
      expect(tester.takeException(), isNull);
      mvs = _mathViews(tester).toList();
      expect(mvs, hasLength(1));
      expect(mvs.single.tex, r'\frac');
      plain = _allText(tester);
      expect(plain, contains('残缺'));
      expect(plain, contains('frac'));
      expect(plain, contains('结束'));
      expect(plain, isNot(contains(r'\frac')));

      // 未知命令：保留可读文本，不显示反斜杠源码
      await _pumpMd(tester, r'未知 $\foo{x} + y$ 结束');
      expect(tester.takeException(), isNull);
      plain = _allText(tester);
      expect(plain, contains('未知'));
      expect(plain, contains('foo'));
      expect(plain, contains('x'));
      expect(plain, contains('y'));
      expect(plain, contains('结束'));
      expect(plain, isNot(contains(r'\foo')));
    });
  });
}
