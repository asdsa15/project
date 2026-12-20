import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/widgets/math_view.dart';
import 'package:material_ui/material_ui.dart';

// ---------------------------------------------------------------------------
// 辅助工具
// ---------------------------------------------------------------------------

Future<void> _pumpMath(
  WidgetTester tester,
  String tex, {
  bool display = false,
  double fontSize = 15,
  Color? color,
  Widget Function(Widget child)? wrap,
}) async {
  final formula = MathView(tex: tex, display: display, fontSize: fontSize, color: color);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(child: wrap == null ? formula : wrap(formula)),
      ),
    ),
  );
}

/// 当前 MathView 子树内所有 RichText 的叶子文本片段。
List<String> _texts(WidgetTester tester) {
  final out = <String>[];
  for (final rt in tester.widgetList<RichText>(find.descendant(of: find.byType(MathView), matching: find.byType(RichText)))) {
    out.add(rt.text.toPlainText(includePlaceholders: false));
  }
  return out;
}

String _plain(WidgetTester tester) => _texts(tester).join();

/// 精确匹配某个 RichText 的纯文本（去掉首尾空白）。
Finder _rich(String exact) {
  return find.descendant(
    of: find.byType(MathView),
    matching: find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().trim() == exact),
  );
}

/// 遍历 AST 中所有 MathText。
Iterable<MathText> _allText(MathNode node) sync* {
  if (node is MathText) {
    yield node;
  } else if (node is MathRow) {
    for (final c in node.children) {
      yield* _allText(c);
    }
  } else if (node is MathFrac) {
    yield* _allText(node.numerator);
    yield* _allText(node.denominator);
  } else if (node is MathSqrt) {
    yield* _allText(node.body);
    if (node.index != null) yield* _allText(node.index!);
  } else if (node is MathScripts) {
    yield* _allText(node.base);
    if (node.sup != null) yield* _allText(node.sup!);
    if (node.sub != null) yield* _allText(node.sub!);
  } else if (node is MathLimits) {
    if (node.lower != null) yield* _allText(node.lower!);
    if (node.upper != null) yield* _allText(node.upper!);
  } else if (node is MathBoxed) {
    yield* _allText(node.child);
  } else if (node is MathOverline) {
    yield* _allText(node.child);
  } else if (node is MathUnderline) {
    yield* _allText(node.child);
  } else if (node is MathAccent) {
    yield* _allText(node.child);
  } else if (node is MathDelimited) {
    yield* _allText(node.child);
  } else if (node is MathEnvironment) {
    for (final row in node.rows) {
      for (final cell in row) {
        yield* _allText(cell);
      }
    }
  }
}

/// 遍历 AST 中所有指定类型的节点。
Iterable<T> _allNodes<T extends MathNode>(MathNode node) sync* {
  if (node is T) yield node;
  if (node is MathRow) {
    for (final c in node.children) {
      yield* _allNodes<T>(c);
    }
  } else if (node is MathFrac) {
    yield* _allNodes<T>(node.numerator);
    yield* _allNodes<T>(node.denominator);
  } else if (node is MathSqrt) {
    yield* _allNodes<T>(node.body);
    if (node.index != null) yield* _allNodes<T>(node.index!);
  } else if (node is MathScripts) {
    yield* _allNodes<T>(node.base);
    if (node.sup != null) yield* _allNodes<T>(node.sup!);
    if (node.sub != null) yield* _allNodes<T>(node.sub!);
  } else if (node is MathLimits) {
    if (node.lower != null) yield* _allNodes<T>(node.lower!);
    if (node.upper != null) yield* _allNodes<T>(node.upper!);
  } else if (node is MathBoxed) {
    yield* _allNodes<T>(node.child);
  } else if (node is MathOverline) {
    yield* _allNodes<T>(node.child);
  } else if (node is MathUnderline) {
    yield* _allNodes<T>(node.child);
  } else if (node is MathAccent) {
    yield* _allNodes<T>(node.child);
  } else if (node is MathDelimited) {
    yield* _allNodes<T>(node.child);
  } else if (node is MathEnvironment) {
    for (final row in node.rows) {
      for (final cell in row) {
        yield* _allNodes<T>(cell);
      }
    }
  }
}

void main() {
  // -------------------------------------------------------------------------
  // 1. 解析器 / AST 单测
  // -------------------------------------------------------------------------
  group('parseMath AST 映射', () {
    test(r'\frac / \dfrac / \tfrac 解析为分子分母并记录样式', () {
      final ast = parseMath(r'\frac{1}{2}');
      expect(ast, isA<MathRow>());
      final frac = (ast as MathRow).children.first;
      expect(frac, isA<MathFrac>());
      final f = frac as MathFrac;
      expect(mathToPlainText(f.numerator).trim(), '1');
      expect(mathToPlainText(f.denominator).trim(), '2');
      expect(mathToPlainText(ast), isNot(contains('frac')));
      expect(mathToPlainText(ast), isNot(contains(r'\')));

      expect((((parseMath(r'\dfrac{a}{b}')) as MathRow).children.first as MathFrac).style, MathFracStyle.display);
      expect((((parseMath(r'\tfrac{a}{b}')) as MathRow).children.first as MathFrac).style, MathFracStyle.text);
      expect((((parseMath(r'\frac{a}{b}')) as MathRow).children.first as MathFrac).style, MathFracStyle.auto);
    });

    test('嵌套分式保持结构', () {
      final ast = parseMath(r'\frac{\frac{1}{2}}{3}');
      final outer = (ast as MathRow).children.first as MathFrac;
      final inner = _allNodes<MathFrac>(outer.numerator).first;
      expect(mathToPlainText(inner.numerator).trim(), '1');
      expect(mathToPlainText(inner.denominator).trim(), '2');
      expect(mathToPlainText(outer.denominator).trim(), '3');
      expect(_allNodes<MathFrac>(ast).length, 2);
      expect(mathToPlainText(ast), isNot(contains('frac')));
    });

    test(r'\sqrt 与 \sqrt[n] 解析', () {
      final plainSqrt = (parseMath(r'\sqrt{x}') as MathRow).children.first as MathSqrt;
      expect(plainSqrt.index, isNull);
      expect(mathToPlainText(plainSqrt.body).trim(), 'x');

      final nth = (parseMath(r'\sqrt[3]{x+1}') as MathRow).children.first as MathSqrt;
      expect(mathToPlainText(nth.index!).trim(), '3');
      expect(mathToPlainText(nth.body).replaceAll(' ', ''), 'x+1');
      expect((parseMath(r'\sqrt[3]{x+1}') as MathRow).children.first, isA<MathSqrt>());
      expect(mathToPlainText(parseMath(r'\sqrt[3]{x+1}')), isNot(contains('sqrt')));
    });

    test('上下标：^、_{}、同时出现时并排', () {
      MathScripts scriptOf(String tex) => _allNodes<MathScripts>(parseMath(tex)).first;
      final s1 = scriptOf('x^2');
      expect(mathToPlainText(s1.base).trim(), 'x');
      expect(mathToPlainText(s1.sup!).trim(), '2');
      expect(s1.sub, isNull);

      final s2 = scriptOf('x^{n+1}');
      expect(mathToPlainText(s2.sup!).replaceAll(' ', ''), 'n+1');

      final s3 = scriptOf('a_{ij}');
      expect(mathToPlainText(s3.sub!).trim(), 'ij');
      expect(s3.sup, isNull);

      final s4 = scriptOf(r'x_i^2');
      expect(mathToPlainText(s4.base).trim(), 'x');
      expect(mathToPlainText(s4.sup!).trim(), '2');
      expect(mathToPlainText(s4.sub!).trim(), 'i');
    });

    test(r'\sum \prod \int \lim \max \min \sup \inf 的大型运算符解析', () {
      final sum = _allNodes<MathLimits>(parseMath(r'\sum_{i=1}^{n} a_i')).first;
      expect(sum.op, '∑');
      expect(sum.isGlyph, isTrue);
      expect(mathToPlainText(sum.lower!).replaceAll(' ', ''), 'i=1');
      expect(mathToPlainText(sum.upper!).trim(), 'n');

      final prod = _allNodes<MathLimits>(parseMath(r'\prod_{k=1}^{n}')).first;
      expect(prod.op, '∏');
      expect(mathToPlainText(prod.lower!).replaceAll(' ', ''), 'k=1');

      final integral = _allNodes<MathLimits>(parseMath(r'\int_0^1 x^2 dx')).first;
      expect(integral.op, '∫');
      expect(mathToPlainText(integral.lower!).trim(), '0');
      expect(mathToPlainText(integral.upper!).trim(), '1');

      for (final pair in <String, String>{
        'lim': 'lim',
        'max': 'max',
        'min': 'min',
        'sup': 'sup',
        'inf': 'inf',
      }.entries) {
        final node = _allNodes<MathLimits>(parseMath('\\${pair.key}_{x \\to 0}')).first;
        expect(node.op, pair.value);
        expect(node.isGlyph, isFalse);
        expect(mathToPlainText(node.lower!), contains('→'));
      }
      final lim = _allNodes<MathLimits>(parseMath(r'\lim_{x \to 0}')).first;
      expect(mathToPlainText(lim.lower!).replaceAll(' ', ''), 'x→0');
    });

    test(r'\displaystyle \limits \nolimits \textstyle 不显示为源码', () {
      final plain = mathToPlainText(parseMath(r'\displaystyle \sum_{i=1}^{n} \textstyle x \limits y \nolimits'));
      expect(plain, isNot(contains('displaystyle')));
      expect(plain, isNot(contains('textstyle')));
      expect(plain, isNot(contains('limits')));
      expect(plain, contains('x'));
      expect(plain, contains('y'));
    });

    test(r'\boxed \overline \underline 解析', () {
      final boxed = _allNodes<MathBoxed>(parseMath(r'\boxed{E=mc^2}')).first;
      expect(mathToPlainText(boxed.child).replaceAll(' ', ''), contains('E=mc^2'));
      expect(mathToPlainText(parseMath(r'\boxed{E=mc^2}')), isNot(contains('boxed')));

      expect(_allNodes<MathOverline>(parseMath(r'\overline{AB}')).length, 1);
      expect(_allNodes<MathUnderline>(parseMath(r'\underline{xy}')).length, 1);
      expect(mathToPlainText(parseMath(r'\overline{AB}+\underline{xy}')).replaceAll(' ', ''), contains('AB'));
    });

    test(r'\text \mathrm \mathbf \mathit \operatorname 保留内容并设置样式', () {
      final text = _allText(parseMath(r'\text{中文 abc}')).first;
      expect(text.text, contains('中文 abc'));
      expect(text.italic, isFalse);

      final roman = _allText(parseMath(r'\mathrm{d}x')).firstWhere((t) => t.text == 'd');
      expect(roman.italic, isFalse);

      final bold = _allText(parseMath(r'\mathbf{v}')).firstWhere((t) => t.text == 'v');
      expect(bold.bold, isTrue);
      expect(bold.italic, isFalse);

      final it = _allText(parseMath(r'\mathit{x}')).firstWhere((t) => t.text == 'x');
      expect(it.italic, isTrue);

      final op = _allText(parseMath(r'\operatorname{rank}(A)')).firstWhere((t) => t.text == 'rank');
      expect(op.italic, isFalse);
      expect(mathToPlainText(parseMath(r'\operatorname{rank}(A)')), contains('rank'));
      expect(mathToPlainText(parseMath(r'\operatorname{rank}(A)')), isNot(contains('operatorname')));
    });

    test('希腊字母与常用符号映射表完整', () {
      const greek = <String, String>{
        'alpha': 'α', 'beta': 'β', 'gamma': 'γ', 'delta': 'δ', 'epsilon': 'ε',
        'zeta': 'ζ', 'eta': 'η', 'theta': 'θ', 'iota': 'ι', 'kappa': 'κ',
        'lambda': 'λ', 'mu': 'μ', 'nu': 'ν', 'xi': 'ξ', 'pi': 'π',
        'rho': 'ρ', 'sigma': 'σ', 'tau': 'τ', 'upsilon': 'υ', 'phi': 'φ',
        'chi': 'χ', 'psi': 'ψ', 'omega': 'ω',
        'Gamma': 'Γ', 'Delta': 'Δ', 'Theta': 'Θ', 'Lambda': 'Λ', 'Xi': 'Ξ',
        'Pi': 'Π', 'Sigma': 'Σ', 'Phi': 'Φ', 'Psi': 'Ψ', 'Omega': 'Ω',
      };
      greek.forEach((cmd, glyph) {
        expect(mathToPlainText(parseMath('\\$cmd')), glyph, reason: '\\$cmd');
      });

      const symbols = <String, String>{
        'times': '×', 'cdot': '⋅', 'div': '÷', 'pm': '±', 'mp': '∓',
        'le': '≤', 'leq': '≤', 'ge': '≥', 'geq': '≥', 'ne': '≠', 'neq': '≠',
        'approx': '≈', 'equiv': '≡', 'sim': '∼', 'simeq': '≃', 'propto': '∝',
        'to': '→', 'rightarrow': '→', 'leftarrow': '←', 'leftrightarrow': '↔',
        'Rightarrow': '⇒', 'Leftarrow': '⇐', 'Leftrightarrow': '⇔',
        'infty': '∞', 'partial': '∂', 'nabla': '∇', 'forall': '∀', 'exists': '∃',
        'in': '∈', 'notin': '∉', 'subset': '⊂', 'subseteq': '⊆', 'cup': '∪', 'cap': '∩',
        'emptyset': '∅', 'varnothing': '∅',
        'ldots': '…', 'dots': '…', 'cdots': '⋯', 'vdots': '⋮', 'ddots': '⋱',
      };
      symbols.forEach((cmd, glyph) {
        expect(mathToPlainText(parseMath('\\$cmd')), glyph, reason: '\\$cmd');
        expect(mathToPlainText(parseMath('\\$cmd')), isNot(contains('\\')), reason: '\\$cmd 不应残留反斜杠');
      });
    });

    test('函数名为直立字体且保留相邻空格', () {
      const fns = <String>[
        'ln', 'log', 'sin', 'cos', 'tan', 'cot', 'sec', 'csc',
        'arcsin', 'arccos', 'arctan', 'exp', 'deg', 'gcd',
      ];
      for (final fn in fns) {
        final ast = parseMath('\\$fn x');
        final name = _allText(ast).firstWhere((t) => t.text == fn, orElse: () => throw 'missing $fn');
        expect(name.italic, isFalse, reason: fn);
        final plain = mathToPlainText(ast);
        expect(plain.trim(), '$fn x', reason: '\\$fn 后应保留空格');
      }
      // \cos x 与 \cos(x) 都应保留 cos 与 x
      expect(mathToPlainText(parseMath(r'\cos x')), contains('cos x'));
      expect(mathToPlainText(parseMath(r'(\cos x)')), '(cos x)');
    });

    test(r'空格命令、转义字符、忽略尺寸修饰', () {
      expect(mathToPlainText(parseMath(r'\% \& \# \{ \} \_')), contains('%'));
      expect(mathToPlainText(parseMath(r'\% \& \# \{ \} \_')), contains('&'));
      expect(mathToPlainText(parseMath(r'\% \& \# \{ \} \_')), contains('#'));
      expect(mathToPlainText(parseMath(r'\% \& \# \{ \} \_')), contains('{'));
      expect(mathToPlainText(parseMath(r'\% \& \# \{ \} \_')), contains('}'));
      expect(mathToPlainText(parseMath(r'\% \& \# \{ \} \_')), contains('_'));

      expect(mathToPlainText(parseMath(r'a\,b')), 'a b');
      expect(mathToPlainText(parseMath(r'a\;b')), 'a b');
      expect(mathToPlainText(parseMath(r'a\ b')), 'a b');
      expect(_allNodes<MathSpace>(parseMath(r'a\quad b')).first.em, greaterThanOrEqualTo(1.0));
      expect(_allNodes<MathSpace>(parseMath(r'a\qquad b')).first.em, greaterThanOrEqualTo(2.0));
      expect(_allNodes<MathSpace>(parseMath(r'a\,b')).first.em, inInclusiveRange(0.01, 0.5));
      expect(_allNodes<MathSpace>(parseMath(r'a\!b')).first.em, lessThan(0));

      final sized = mathToPlainText(parseMath(r'\big( \Big[ \bigg\{ x \Bigg|'));
      expect(sized, contains('('));
      expect(sized, contains('['));
      expect(sized, contains('{'));
      expect(sized, isNot(contains('big')));
      expect(sized, isNot(contains('Big')));
      expect(_allText(parseMath(r'\big( x \big)')).any((t) => t.text.contains('big')), isFalse);
    });

    test(r'\mathbb 黑板粗体映射为双线大写字母', () {
      final plain = mathToPlainText(parseMath(r'\mathbb{R} \mathbb{N} \mathbb{Z}'));
      expect(plain.replaceAll(' ', ''), contains('ℝℕℤ'));
      expect(plain, isNot(contains('mathbb')));
    });

    test(r'\left...\right 解析为自适应定界符', () {
      final p = _allNodes<MathDelimited>(parseMath(r'\left( \frac{1}{2} \right)')).first;
      expect(p.left, '(');
      expect(p.right, ')');
      // 定界符本身 + 分式自带的括号：((1)/(2))
      expect(mathToPlainText(p).replaceAll(' ', ''), '((1)/(2))');

      final bracket = _allNodes<MathDelimited>(parseMath(r'\left[ x \right]')).first;
      expect(bracket.left, '[');
      expect(bracket.right, ']');

      final brace = _allNodes<MathDelimited>(parseMath(r'\left\{ x \right\}')).first;
      expect(brace.left, '{');
      expect(brace.right, '}');

      final bar = _allNodes<MathDelimited>(parseMath(r'\left| x \right|')).first;
      expect(bar.left, '|');
      expect(bar.right, '|');

      final open = _allNodes<MathDelimited>(parseMath(r'\left. x \right|')).first;
      expect(open.left, '');
      expect(open.right, '|');

      final nested = _allNodes<MathDelimited>(parseMath(r'\left( \left[ x \right] \right)')).length;
      expect(nested, 2);
      expect(mathToPlainText(parseMath(r'\left( x \right)')), isNot(contains('left')));
    });

    test('环境：cases / pmatrix / bmatrix / vmatrix / matrix / 未知环境', () {
      final cases = _allNodes<MathEnvironment>(parseMath(r'\begin{cases} a & b \\ c & d \end{cases}')).first;
      expect(cases.name, 'cases');
      expect(cases.rows.length, 2);
      expect(cases.rows.every((r) => r.length == 2), isTrue);
      final casesPlain = mathToPlainText(cases);
      for (final ch in ['a', 'b', 'c', 'd']) {
        expect(casesPlain, contains(ch));
      }
      expect(casesPlain, isNot(contains('begin')));

      for (final env in ['pmatrix', 'bmatrix', 'vmatrix', 'matrix']) {
        final tex = '\\begin{$env} a & b \\\\ c & d \\end{$env}';
        final node = _allNodes<MathEnvironment>(parseMath(tex)).first;
        expect(node.name, env);
        expect(node.rows.length, 2, reason: env);
        expect(node.rows.every((r) => r.length == 2), isTrue, reason: env);
        final plain = mathToPlainText(node);
        expect(plain, contains('a'), reason: env);
        expect(plain, contains('d'), reason: env);
        expect(plain, isNot(contains('begin')), reason: env);
      }

      // 单列矩阵与带方括号环境名
      final single = _allNodes<MathEnvironment>(parseMath(r'\begin{pmatrix} 1 \\ 2 \\ 3 \end{pmatrix}')).first;
      expect(single.rows.length, 3);
      expect(single.rows.every((r) => r.length == 1), isTrue);

      final bm = _allNodes<MathEnvironment>(parseMath(r'\begin{bmatrix} 1 & 0 \\ 0 & 1 \end{bmatrix}')).first;
      expect(bm.rows.length, 2);
      expect(bm.rows[0].length, 2);

      // 未知环境：不抛异常，内容保留
      final unknown = parseMath(r'\begin{foobar} p & q \\ r & s \end{foobar}');
      final unknownPlain = mathToPlainText(unknown);
      for (final ch in ['p', 'q', 'r', 's']) {
        expect(unknownPlain, contains(ch));
      }
    });

    test(r'& 忽略、\\ 换行', () {
      final plain = mathToPlainText(parseMath(r'a & b'));
      expect(plain, contains('a'));
      expect(plain, contains('b'));
      expect(plain, isNot(contains('&')));

      final ast = parseMath(r'a \\ b');
      expect(_allNodes<MathNewline>(ast).length, 1);
      expect(mathToPlainText(ast), 'a \n b'.replaceAll(' ', ''));
    });

    test('未知命令与畸形输入不抛异常且不吞内容', () {
      final unknown = parseMath(r'\foo + x');
      expect(mathToPlainText(unknown), contains('foo'));
      expect(mathToPlainText(unknown), contains('x'));
      expect(mathToPlainText(unknown), isNot(contains(r'\foo')));

      const weird = <String>[
        '',
        '   ',
        r'\frac',
        r'\frac{1}',
        r'\frac{1}{',
        r'\sqrt[',
        r'\sqrt[3]',
        r'\left( x',
        r'\left( x \right',
        r'\begin{cases} a & b',
        r'\begin{pmatrix} 1 & 2',
        r'\begin',
        r'\end{matrix}',
        r'\boxed{',
        '{{{{{{{{',
        r'x^',
        r'x^{',
        r'x_',
        r'a&b\\c&d',
        r'\right)',
        r'$$',
        r'\\',
        r'\%',
        r'\foo{bar}{',
      ];
      for (final tex in weird) {
        expect(() => parseMath(tex), returnsNormally, reason: tex);
        expect(() => mathToPlainText(parseMath(tex)), returnsNormally, reason: tex);
      }
      // 超深嵌套：不得栈溢出/卡死，内容仍可读
      final deep = '${r'\frac{' * 90}1${'}{2}' * 90}';
      expect(() => parseMath(deep), returnsNormally);
      final deepPlain = mathToPlainText(parseMath(deep));
      expect(deepPlain, contains('1'));
      expect(deepPlain, contains('2'));

      // 未闭合花括号不能吞掉后续内容
      final broken = mathToPlainText(parseMath(r'\frac{1}{2'));
      expect(broken, contains('1'));
      expect(broken, contains('2'));
    });
  });

  // -------------------------------------------------------------------------
  // 2. Widget 渲染
  // -------------------------------------------------------------------------
  group('MathView 组件渲染', () {
    testWidgets(r'\frac{1}{2} 显示 1 与 2、不含 \frac 源码，分子在分母上方', (tester) async {
      await _pumpMath(tester, r'\frac{1}{2}', fontSize: 20);
      expect(tester.takeException(), isNull);
      final plain = _plain(tester);
      expect(plain, contains('1'));
      expect(plain, contains('2'));
      expect(plain, isNot(contains(r'\frac')));
      expect(_texts(tester).every((t) => !t.contains(r'\frac')), isTrue);

      final one = tester.getRect(_rich('1'));
      final two = tester.getRect(_rich('2'));
      expect(one.top, lessThan(two.top), reason: '分子应在分母上方');
      expect((one.center.dx - two.center.dx).abs(), lessThan(2.0), reason: '分子分母应水平居中');
    });

    testWidgets('分数线：Container 高度 >=1 且宽度覆盖分子/分母', (tester) async {
      await _pumpMath(tester, r'\frac{abc}{d}', fontSize: 20);
      expect(tester.takeException(), isNull);
      final numerator = tester.getRect(_rich('abc'));
      final denominator = tester.getRect(_rich('d'));
      final bars = tester.widgetList<Container>(find.descendant(of: find.byType(MathView), matching: find.byType(Container)));
      final bar = bars.where((c) {
        final ht = c.constraints?.minHeight;
        return c.color != null && ht != null && ht >= 1.0 && ht <= 2.0;
      }).toList();
      expect(bar, isNotEmpty, reason: '应存在一条着色的分数线 Container');
      final barRect = tester.getRect(find.byWidget(bar.first));
      // Container 的 height 即分数线粗细；getRect 还包含上下各 2px 的 margin。
      final painted = Rect.fromLTRB(barRect.left, barRect.top + 2, barRect.right, barRect.bottom - 2);
      expect(painted.height, inInclusiveRange(1.0, 2.0));
      expect(painted.top, greaterThanOrEqualTo(numerator.bottom - 0.5));
      expect(painted.bottom, lessThanOrEqualTo(denominator.top + 0.5));
      expect(painted.width, greaterThanOrEqualTo(numerator.width));
    });

    testWidgets('行内分式字号更小，display / dfrac 更大', (tester) async {
      double fontSizeOf(String tag) {
        final rt = tester.widget<RichText>(_rich(tag));
        return rt.text.style?.fontSize ?? 0;
      }

      await _pumpMath(tester, r'\frac{1}{2}', fontSize: 20, display: false);
      final inline = fontSizeOf('1');
      await _pumpMath(tester, r'\frac{1}{2}', fontSize: 20, display: true);
      final display = fontSizeOf('1');
      await _pumpMath(tester, r'\dfrac{1}{2}', fontSize: 20, display: false);
      final dfrac = fontSizeOf('1');
      await _pumpMath(tester, r'\tfrac{1}{2}', fontSize: 20, display: false);
      final tfrac = fontSizeOf('1');

      expect(inline, lessThan(20));
      expect(display, greaterThan(inline));
      expect(dfrac, greaterThan(inline));
      expect(tfrac, lessThan(dfrac));
    });

    testWidgets('嵌套分式 \\frac{\\frac{1}{2}}{3} 正常渲染', (tester) async {
      await _pumpMath(tester, r'\frac{\frac{1}{2}}{3}');
      expect(tester.takeException(), isNull);
      final plain = _plain(tester);
      expect(plain, contains('1'));
      expect(plain, contains('2'));
      expect(plain, contains('3'));
      expect(plain, isNot(contains('frac')));
    });

    testWidgets(r'\sqrt 与 \sqrt[n] 渲染根号、被开方式与次数', (tester) async {
      await _pumpMath(tester, r'\sqrt{x}', fontSize: 20);
      expect(tester.takeException(), isNull);
      expect(_plain(tester), contains('√'));
      expect(_plain(tester), contains('x'));
      expect(_plain(tester), isNot(contains('sqrt')));
      final radical = tester.getRect(_rich('√'));
      final body = tester.getRect(_rich('x'));
      expect(radical.right, lessThanOrEqualTo(body.left + 1.0), reason: '√ 应在被开方式左侧');

      await _pumpMath(tester, r'\sqrt[3]{x}', fontSize: 20);
      expect(tester.takeException(), isNull);
      expect(_plain(tester), contains('3'));
      expect(_plain(tester), contains('x'));
      final index = tester.getRect(_rich('3'));
      final sqrt = tester.getRect(_rich('√'));
      expect(index.right, lessThanOrEqualTo(sqrt.left + 1.0), reason: '根次数应在左上角');
      expect(index.top, lessThan(tester.getRect(_rich('x')).top));
      expect((tester.widget<RichText>(_rich('3')).text.style?.fontSize ?? 0), lessThan(20));
    });

    testWidgets(r'x^2：2 缩小并位于 x 的右上方', (tester) async {
      await _pumpMath(tester, 'x^2', fontSize: 20);
      expect(tester.takeException(), isNull);
      expect(_plain(tester), isNot(contains('^')));
      final x = tester.getRect(_rich('x'));
      final two = tester.getRect(_rich('2'));
      expect(two.left, greaterThanOrEqualTo(x.right - 0.5), reason: '上标应在基座右侧');
      expect(two.top, lessThan(x.top), reason: '上标应抬高');
      expect(tester.widget<RichText>(_rich('2')).text.style?.fontSize ?? 20, lessThan(20));
    });

    testWidgets(r'a_{ij}：下标缩小并位于右下方', (tester) async {
      await _pumpMath(tester, r'a_{ij}', fontSize: 20);
      expect(tester.takeException(), isNull);
      expect(_plain(tester), isNot(contains('_')));
      final a = tester.getRect(_rich('a'));
      final sub = tester.getRect(_rich('ij'));
      expect(sub.left, greaterThanOrEqualTo(a.right - 0.5), reason: '下标应在基座右侧');
      expect(sub.top, greaterThan(a.top), reason: '下标应降低');
      expect(tester.widget<RichText>(_rich('ij')).text.style?.fontSize ?? 20, lessThan(20));
    });

    testWidgets(r'x_i^2：上下标同时存在且右上下叠放', (tester) async {
      await _pumpMath(tester, r'x_i^2', fontSize: 20);
      expect(tester.takeException(), isNull);
      final x = tester.getRect(_rich('x'));
      final sup = tester.getRect(_rich('2'));
      final sub = tester.getRect(_rich('i'));
      expect(sup.left, greaterThanOrEqualTo(x.right - 0.5));
      expect(sub.left, greaterThanOrEqualTo(x.right - 0.5));
      expect(sup.top, lessThan(sub.top), reason: '上标应在上、下标在下');
      expect(sub.bottom, greaterThan(x.bottom - 1.0), reason: '下标应低于基线');
    });

    testWidgets(r'\lim_{x \to 0}：display 模式下标位于正下方', (tester) async {
      await _pumpMath(tester, r'\lim_{x \to 0}', display: true, fontSize: 20);
      expect(tester.takeException(), isNull);
      final lim = tester.getRect(_rich('lim'));
      final arrow = tester.getRect(_rich('→'));
      expect(arrow.top, greaterThanOrEqualTo(lim.bottom - 0.5), reason: 'display 下限应在 lim 正下方');
      expect((arrow.center.dx - lim.center.dx).abs(), lessThan(lim.width), reason: '下限应大致居中');
      expect(_plain(tester), isNot(contains('lim_')));
      expect(_plain(tester), isNot(contains(r'\to')));
      expect(tester.widget<RichText>(_rich('→')).text.style?.fontSize ?? 20, lessThan(20));
      // lim 直立
      final limStyle = tester.widget<RichText>(_rich('lim')).text.style;
      expect(limStyle?.fontStyle, isNot(FontStyle.italic));
    });

    testWidgets(r'\lim_{x \to 0}：inline 模式按上下标处理（在右侧）', (tester) async {
      await _pumpMath(tester, r'\lim_{x \to 0}', display: false, fontSize: 20);
      expect(tester.takeException(), isNull);
      final lim = tester.getRect(_rich('lim'));
      final arrow = tester.getRect(_rich('→'));
      expect(arrow.left, greaterThanOrEqualTo(lim.right - 0.5), reason: 'inline 模式上下标应在右侧');
      expect(tester.widget<RichText>(_rich('→')).text.style?.fontSize ?? 20, lessThan(20));
    });

    testWidgets(r'\sum_{i=1}^{n}：display 上下限在正上/正下方，inline 在右侧', (tester) async {
      await _pumpMath(tester, r'\sum_{i=1}^{n}', display: true, fontSize: 20);
      expect(tester.takeException(), isNull);
      final sum = tester.getRect(_rich('∑'));
      final upper = tester.getRect(_rich('n'));
      final eq = tester.getRect(_rich('='));
      expect(upper.bottom, lessThanOrEqualTo(sum.top + 0.5), reason: '上限应在 ∑ 上方');
      expect(eq.top, greaterThanOrEqualTo(sum.bottom - 0.5), reason: '下限应在 ∑ 下方');
      expect((upper.center.dx - sum.center.dx).abs(), lessThan(sum.width), reason: '上限居中');
      expect((eq.center.dx - sum.center.dx).abs(), lessThan(sum.width), reason: '下限居中');
      expect(tester.widget<RichText>(_rich('∑')).text.style?.fontSize ?? 20, greaterThan(20));

      await _pumpMath(tester, r'\sum_{i=1}^{n}', display: false, fontSize: 20);
      expect(tester.takeException(), isNull);
      final sumInline = tester.getRect(_rich('∑'));
      final eqInline = tester.getRect(_rich('='));
      expect(eqInline.left, greaterThanOrEqualTo(sumInline.right - 0.5), reason: 'inline 模式下限应在右侧');
    });

    testWidgets(r'\int_0^1 x^2 dx：display 上下限位于正上下方', (tester) async {
      await _pumpMath(tester, r'\int_0^1 x^2 dx', display: true, fontSize: 20);
      expect(tester.takeException(), isNull);
      final integral = tester.getRect(_rich('∫'));
      final upper = tester.getRect(_rich('1'));
      final lower = tester.getRect(_rich('0'));
      expect(upper.bottom, lessThanOrEqualTo(integral.top + 0.5));
      expect(lower.top, greaterThanOrEqualTo(integral.bottom - 0.5));
      expect(_plain(tester), contains('x'));
      expect(_plain(tester), contains('d'));
      expect(_plain(tester), isNot(contains('int')));
    });

    testWidgets(r'\boxed{...} 带边框圆角容器', (tester) async {
      await _pumpMath(tester, r'\boxed{E=mc^2}');
      expect(tester.takeException(), isNull);
      final plain = _plain(tester);
      expect(plain, contains('E'));
      expect(plain, contains('m'));
      expect(plain, contains('c'));
      expect(plain, isNot(contains('boxed')));
      final containers = tester.widgetList<Container>(find.descendant(of: find.byType(MathView), matching: find.byType(Container)));
      final bordered = containers.where((c) {
        final d = c.decoration;
        return d is BoxDecoration && d.border != null && d.borderRadius != null;
      });
      expect(bordered, isNotEmpty, reason: r'\boxed 应产生带边框与圆角的容器');
    });

    testWidgets(r'\alpha \times \beta 与符号渲染', (tester) async {
      await _pumpMath(tester, r'\alpha \times \beta');
      expect(tester.takeException(), isNull);
      final plain = _plain(tester);
      expect(plain, contains('α'));
      expect(plain, contains('×'));
      expect(plain, contains('β'));
      expect(plain, isNot(contains('alpha')));
      expect(plain, isNot(contains('beta')));
      expect(plain, isNot(contains('times')));

      await _pumpMath(tester, r'(\cos x) \le 1 \Rightarrow x \in \mathbb{R}');
      expect(tester.takeException(), isNull);
      final plain2 = _plain(tester);
      expect(plain2, startsWith('(cos'));
      expect(plain2, contains('≤'));
      expect(plain2, contains('⇒'));
      expect(plain2, contains('∈'));
      expect(plain2, contains('ℝ'));
      // \cos x：cos 直立，cos 与 x 之间保留可见空隙（MathSpace 渲染为 SizedBox 而非文本空格）
      final cosRect = tester.getRect(_rich('cos'));
      final xRect = tester.getRect(_rich('x').first);
      expect(xRect.left, greaterThan(cosRect.right));
      final cosStyle = tester.widget<RichText>(_rich('cos')).text.style;
      expect(cosStyle?.fontStyle, isNot(FontStyle.italic));
    });

    testWidgets(r'\text{中文} 与字体样式命令', (tester) async {
      await _pumpMath(tester, r'\text{中文} \mathrm{abc} \mathbf{v} \mathit{x} \operatorname{rank}');
      expect(tester.takeException(), isNull);
      final plain = _plain(tester);
      expect(plain, contains('中文'));
      expect(plain, contains('abc'));
      expect(plain, contains('v'));
      expect(plain, contains('x'));
      expect(plain, contains('rank'));
      expect(plain, isNot(contains('text')));
      expect(plain, isNot(contains('mathrm')));
      expect(plain, isNot(contains('mathbf')));
      expect(plain, isNot(contains('operatorname')));

      final chinese = tester.widget<RichText>(_rich('中文')).text.style;
      expect(chinese?.fontStyle, isNot(FontStyle.italic));
      final roman = tester.widget<RichText>(_rich('abc')).text.style;
      expect(roman?.fontStyle, isNot(FontStyle.italic));
      final bold = tester.widget<RichText>(_rich('v')).text.style;
      expect(bold?.fontWeight, FontWeight.bold);
      final italic = tester.widget<RichText>(_rich('x')).text.style;
      expect(italic?.fontStyle, FontStyle.italic);
      final rank = tester.widget<RichText>(_rich('rank')).text.style;
      expect(rank?.fontStyle, isNot(FontStyle.italic));
    });

    testWidgets(r'\left( \frac{1}{2} \right) 等定界符渲染不崩且不显示命令', (tester) async {
      await _pumpMath(tester, r'\left( \frac{1}{2} \right)');
      expect(tester.takeException(), isNull);
      final plain = _plain(tester);
      expect(plain, contains('1'));
      expect(plain, contains('2'));
      expect(plain, isNot(contains('left')));
      expect(plain, isNot(contains('right')));
      expect(plain, isNot(contains(r'\frac')));

      await _pumpMath(tester, r'\left\{ \begin{matrix} a & b \\ c & d \end{matrix} \right\}');
      expect(tester.takeException(), isNull);
      expect(_plain(tester), isNot(contains('begin')));
      expect(_plain(tester), contains('a'));
      expect(_plain(tester), contains('d'));
    });

    testWidgets('cases / pmatrix / bmatrix / vmatrix / matrix 渲染不崩并保留内容', (tester) async {
      const formulas = <String>[
        r'\begin{cases} a & b \\ c & d \end{cases}',
        r'\begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}',
        r'\begin{bmatrix} x & 0 \\ 0 & y \end{bmatrix}',
        r'\begin{vmatrix} a & b \\ c & d \end{vmatrix}',
        r'\begin{matrix} p & q \\ r & s \end{matrix}',
        r'f(x)=\begin{cases} x^2 & x>0 \\ -x & x \le 0 \end{cases}',
        r'\begin{array}{cc} 1 & 2 \\ 3 & 4 \end{array}',
        r'\begin{aligned} a &= b + c \\ d &= e \end{aligned}',
      ];
      for (final tex in formulas) {
        await _pumpMath(tester, tex, fontSize: 16);
        expect(tester.takeException(), isNull, reason: tex);
        final plain = _plain(tester);
        expect(plain, isNot(contains('begin')), reason: tex);
        expect(plain, isNot(contains('end')), reason: tex);
        expect(plain, isNot(contains('&')), reason: tex);
        expect(plain.trim(), isNotEmpty, reason: tex);
      }

      await _pumpMath(tester, r'\begin{cases} a & b \\ c & d \end{cases}');
      expect(find.byType(Table), findsOneWidget, reason: '环境按行列布局为 Table');
      expect(_plain(tester), contains('a'));
      expect(_plain(tester), contains('b'));
      expect(_plain(tester), contains('c'));
      expect(_plain(tester), contains('d'));
      final a = tester.getRect(_rich('a'));
      final b = tester.getRect(_rich('b'));
      final c = tester.getRect(_rich('c'));
      expect(b.left, greaterThan(a.right), reason: '两列并排');
      expect(c.top, greaterThan(a.bottom - 1.0), reason: '两行上下排列');

      await _pumpMath(tester, r'\begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}');
      final one = tester.getRect(_rich('1'));
      final two = tester.getRect(_rich('2'));
      final three = tester.getRect(_rich('3'));
      final four = tester.getRect(_rich('4'));
      expect(two.left, greaterThan(one.right));
      expect(four.left, greaterThan(three.right));
      expect(three.top, greaterThan(one.bottom - 1.0));
    });

    testWidgets('未知命令、畸形输入、超长公式：渲染不抛异常并显示可读内容', (tester) async {
      await _pumpMath(tester, r'\foo + x');
      expect(tester.takeException(), isNull);
      expect(_plain(tester), contains('foo'));
      expect(_plain(tester), contains('x'));
      expect(_plain(tester), isNot(contains(r'\foo')));

      final badInputs = <String>[
        '',
        '   ',
        r'\frac',
        r'\frac{1}',
        r'\sqrt[',
        r'\left( x',
        r'\begin{cases} a & b',
        '{{{{',
        r'$$',
        r'\\',
        r'\right)',
        r'\unknowncmd{u} + 1',
        '${r'\frac{' * 80}1${'}{2}' * 80}',
      ];
      for (final tex in badInputs) {
        await _pumpMath(tester, tex);
        expect(tester.takeException(), isNull, reason: tex);
        if (tex.trim().isNotEmpty) {
          expect(_texts(tester).join().trim(), isNotEmpty, reason: '输入 "$tex" 不应渲染成空白');
        }
      }

      // 最终兜底：即使 renderer 抛错也显示等宽源码而不是崩溃
      await _pumpMath(tester, r'\frac{1}{2}');
      expect(tester.takeException(), isNull);
    });

    testWidgets('超长行间公式在横向滚动容器中不溢出', (tester) async {
      const longTex = r'\frac{a+b+c+d+e+f+g+h+i+j+k+l+m+n+o+p}{1}+\sqrt{x+y+z+w+v+u+t+s+r+q+p+o+n+m}'
          r'+\sum_{i=1}^{n}\frac{1}{i^2}+\prod_{k=1}^{m}\left(1+\frac{x_k}{k}\right)';
      await _pumpMath(
        tester,
        longTex,
        display: true,
        wrap: (child) => SizedBox(
          width: 180,
          child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: child),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(_plain(tester), contains('∑'));
      expect(find.byType(SingleChildScrollView), findsOneWidget);
    });

    testWidgets('颜色继承 DefaultTextStyle，color 参数优先', (tester) async {
      const inheritedColor = Color(0xFF123456);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DefaultTextStyle(
              style: const TextStyle(color: inheritedColor, fontSize: 21),
              child: const Center(child: MathView(tex: r'x+1')),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final rts = tester.widgetList<RichText>(find.descendant(of: find.byType(MathView), matching: find.byType(RichText))).toList();
      expect(rts, isNotEmpty);
      for (final rt in rts) {
        expect(rt.text.style?.color, inheritedColor);
        // 字号由 fontSize 参数控制（默认 15），不继承 DefaultTextStyle 的字号；
        // MarkdownMessageView 会把上下文字号显式传给 MathView。
        expect(rt.text.style?.fontSize, 15);
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DefaultTextStyle(
              style: const TextStyle(color: inheritedColor, fontSize: 21),
              child: const Center(child: MathView(tex: r'x+1', color: Color(0xFFFF0000))),
            ),
          ),
        ),
      );
      final overridden = tester.widgetList<RichText>(find.descendant(of: find.byType(MathView), matching: find.byType(RichText))).toList();
      expect(overridden, isNotEmpty);
      for (final rt in overridden) {
        expect(rt.text.style?.color, const Color(0xFFFF0000));
      }
    });

    testWidgets('fontSize 参数缩放整体字号（含分式与上下标）', (tester) async {
      await _pumpMath(tester, 'x^2', fontSize: 30);
      final big = tester.widget<RichText>(_rich('x')).text.style?.fontSize ?? 0;
      final bigSup = tester.widget<RichText>(_rich('2')).text.style?.fontSize ?? 0;
      await _pumpMath(tester, 'x^2', fontSize: 15);
      final small = tester.widget<RichText>(_rich('x')).text.style?.fontSize ?? 0;
      final smallSup = tester.widget<RichText>(_rich('2')).text.style?.fontSize ?? 0;
      expect(big, 30);
      expect(small, 15);
      expect(bigSup, greaterThan(smallSup * 1.5));
      expect(bigSup, lessThan(big));
      expect(smallSup, lessThan(small));
    });

    testWidgets('字体样式命令在渲染层生效（直立/粗体/斜体）', (tester) async {
      await _pumpMath(tester, r'\sin x + \max(a,b) + \mathbf{v} + \mathrm{d}y + \mathit{z}');
      expect(tester.takeException(), isNull);
      final sinStyle = tester.widget<RichText>(_rich('sin')).text.style;
      expect(sinStyle?.fontStyle, isNot(FontStyle.italic));
      final maxStyle = tester.widget<RichText>(_rich('max')).text.style;
      expect(maxStyle?.fontStyle, isNot(FontStyle.italic));
      final boldStyle = tester.widget<RichText>(_rich('v')).text.style;
      expect(boldStyle?.fontWeight, FontWeight.bold);
      final romanStyle = tester.widget<RichText>(_rich('d')).text.style;
      expect(romanStyle?.fontStyle, isNot(FontStyle.italic));
      final italicStyle = tester.widget<RichText>(_rich('z')).text.style;
      expect(italicStyle?.fontStyle, FontStyle.italic);
    });
  });
}
