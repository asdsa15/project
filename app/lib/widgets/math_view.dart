import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// 纯 Dart 实现的 TeX 数学公式渲染组件（零第三方依赖、完全离线）。
///
/// 支持：分式（`\frac` / `\dfrac` / `\tfrac`，可嵌套）、根式（`\sqrt` / `\sqrt[n]`）、
/// 上下标、大型运算符（`\sum` `\prod` `\int` `\lim` `\max` `\min` `\sup` `\inf` 等）
/// 的上下限、`\boxed`、文本与字体命令（`\text` `\mathrm` `\mathbf` `\mathit` `\operatorname`
/// `\mathbb` 等）、希腊字母与常用数学符号、`\left...\right` 自适应定界符、
/// `cases` / `pmatrix` / `bmatrix` / `vmatrix` / `matrix` 等环境。
///
/// 解析失败或非法输入不会抛异常：未知命令显示为可读文本，极端情况下整段降级为等宽源码。
class MathView extends StatelessWidget {
  /// 纯 TeX 源码（不包含外层 `$` / `$$` / `\[` / `\]`）。
  final String tex;
  final double fontSize;

  /// 优先于 [DefaultTextStyle] 的颜色；为空时继承 `DefaultTextStyle`。
  final Color? color;

  /// 是否为行间（display）公式：为 true 时大型运算符的上下限位于正上/正下方，分式字号更大。
  final bool display;

  /// 可选字重（例如标题内的公式跟随标题加粗）。
  final FontWeight? fontWeight;

  const MathView({
    super.key,
    required this.tex,
    this.fontSize = 15,
    this.color,
    this.display = false,
    this.fontWeight,
  });

  @override
  Widget build(BuildContext context) {
    final inherited = DefaultTextStyle.of(context).style;
    final resolvedColor = color ?? inherited.color ?? const Color(0xFF000000);
    try {
      final node = parseMath(tex, display: display);
      final renderer = _MathRenderer(
        color: resolvedColor,
        baseWeight: fontWeight ?? inherited.fontWeight ?? FontWeight.normal,
        fontFamily: inherited.fontFamily,
      );
      return renderer.render(node, _MathCtx(fontSize: fontSize, display: display));
    } catch (_) {
      // 最终兜底：任何意外都退化为等宽源码，绝不崩溃、不吞内容。
      return Text(
        tex,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: fontSize,
          color: resolvedColor,
          height: 1.35,
        ),
      );
    }
  }
}

// ---------------------------------------------------------------------------
// AST
// ---------------------------------------------------------------------------

/// 数学公式 AST 节点的基类。
abstract class MathNode {
  const MathNode();
}

/// 顺序排列的一行（或一组）节点。
class MathRow extends MathNode {
  final List<MathNode> children;
  const MathRow(this.children);
}

/// 数学符号 / 文本片段在行内的排版间距类别。
enum MathSpacing { none, binary, relation, punctuation }

/// 一段字面文本（符号、字母、数字、`\text{}` 内容等）。
class MathText extends MathNode {
  final String text;
  final bool italic;
  final bool bold;
  final bool monospace;
  final MathSpacing spacing;
  final double? scale;

  const MathText(
    this.text, {
    this.italic = false,
    this.bold = false,
    this.monospace = false,
    this.spacing = MathSpacing.none,
    this.scale,
  });
}

/// 空白间距，单位为 em（相对于当前字号）。负值（如 `\!`）按 0 处理。
class MathSpace extends MathNode {
  final double em;
  const MathSpace(this.em);
}

/// `\\` 换行。
class MathNewline extends MathNode {
  const MathNewline();
}

enum MathFracStyle { auto, display, text }

/// 分式：分子在上、分母在下，中间为分数线。
class MathFrac extends MathNode {
  final MathNode numerator;
  final MathNode denominator;
  final MathFracStyle style;

  const MathFrac(this.numerator, this.denominator, {this.style = MathFracStyle.auto});
}

/// 根式：`index` 为可选的根次数（`\sqrt[n]{x}`）。
class MathSqrt extends MathNode {
  final MathNode body;
  final MathNode? index;
  const MathSqrt(this.body, {this.index});
}

/// 上下标：支持只有上标、只有下标、以及同时出现的 `x_i^2`。
class MathScripts extends MathNode {
  final MathNode base;
  final MathNode? sup;
  final MathNode? sub;
  const MathScripts(this.base, {this.sup, this.sub});
}

/// 大型运算符及其上下限。`limits == null` 时由 [MathView.display] 决定位置。
class MathLimits extends MathNode {
  /// 运算符字形（∑、∏、∫ 等）或名称（lim、max 等）。
  final String op;
  final MathNode? lower;
  final MathNode? upper;
  final bool? limits;

  /// 是否为大型字形运算符（在 display 模式下会放大）。
  final bool isGlyph;

  const MathLimits(this.op, {this.lower, this.upper, this.limits, this.isGlyph = false});
}

/// `\boxed{...}`：带边框圆角容器。
class MathBoxed extends MathNode {
  final MathNode child;
  const MathBoxed(this.child);
}

/// `\overline{...}`。
class MathOverline extends MathNode {
  final MathNode child;
  const MathOverline(this.child);
}

/// `\underline{...}`。
class MathUnderline extends MathNode {
  final MathNode child;
  const MathUnderline(this.child);
}

/// 重音类命令（`\vec` `\hat` `\bar` 等），`accent` 为放在内容上方的小标记。
class MathAccent extends MathNode {
  final MathNode child;
  final String accent;
  const MathAccent(this.child, this.accent);
}

/// `\left ... \right` 包裹的表达式；空字符串表示不可见定界符（`.`）。
class MathDelimited extends MathNode {
  final String left;
  final String right;
  final MathNode child;
  const MathDelimited({required this.left, required this.right, required this.child});
}

/// 环境（cases / matrix / pmatrix / bmatrix / vmatrix / aligned 等）。
/// `rows` 的每个元素是一行，行内每个元素是一个单元格节点。
class MathEnvironment extends MathNode {
  final String name;
  final List<List<MathNode>> rows;
  const MathEnvironment(this.name, this.rows);
}

/// 解析失败时的等宽源码兜底节点。
class MathRaw extends MathNode {
  final String text;
  const MathRaw(this.text);
}

/// 将 AST 投影为可读的纯文本（用于测试与调试），不包含布局信息。
String mathToPlainText(MathNode node) {
  final buffer = StringBuffer();
  void walk(MathNode n) {
    switch (n) {
      case MathRow():
        for (final child in n.children) {
          walk(child);
        }
      case MathText():
        buffer.write(n.text);
      case MathSpace():
        if (n.em > 0) buffer.write(' ');
      case MathNewline():
        buffer.write('\n');
      case MathFrac():
        buffer.write('(');
        walk(n.numerator);
        buffer.write(')/(');
        walk(n.denominator);
        buffer.write(')');
      case MathSqrt():
        buffer.write('√');
        if (n.index != null) {
          buffer.write('[');
          walk(n.index!);
          buffer.write(']');
        }
        buffer.write('(');
        walk(n.body);
        buffer.write(')');
      case MathScripts():
        walk(n.base);
        if (n.sub != null) {
          buffer.write('_');
          walk(n.sub!);
        }
        if (n.sup != null) {
          buffer.write('^');
          walk(n.sup!);
        }
      case MathLimits():
        buffer.write(n.op);
        if (n.lower != null) {
          buffer.write('_');
          walk(n.lower!);
        }
        if (n.upper != null) {
          buffer.write('^');
          walk(n.upper!);
        }
      case MathBoxed():
        walk(n.child);
      case MathOverline():
        walk(n.child);
      case MathUnderline():
        walk(n.child);
      case MathAccent():
        walk(n.child);
      case MathDelimited():
        buffer.write(n.left);
        walk(n.child);
        buffer.write(n.right);
      case MathEnvironment():
        for (var r = 0; r < n.rows.length; r++) {
          if (r > 0) buffer.write(' \\ ');
          final cells = n.rows[r];
          for (var c = 0; c < cells.length; c++) {
            if (c > 0) buffer.write(' & ');
            walk(cells[c]);
          }
        }
      case MathRaw():
        buffer.write(n.text);
      default:
        break;
    }
  }

  walk(node);
  return buffer.toString();
}

// ---------------------------------------------------------------------------
// 符号表
// ---------------------------------------------------------------------------

const Map<String, String> _symbolMap = {
  // 希腊字母（小写）
  'alpha': 'α',
  'beta': 'β',
  'gamma': 'γ',
  'delta': 'δ',
  'epsilon': 'ε',
  'varepsilon': 'ε',
  'zeta': 'ζ',
  'eta': 'η',
  'theta': 'θ',
  'vartheta': 'ϑ',
  'iota': 'ι',
  'kappa': 'κ',
  'varkappa': 'ϰ',
  'lambda': 'λ',
  'mu': 'μ',
  'nu': 'ν',
  'xi': 'ξ',
  'omicron': 'ο',
  'pi': 'π',
  'varpi': 'ϖ',
  'rho': 'ρ',
  'varrho': 'ϱ',
  'sigma': 'σ',
  'varsigma': 'ς',
  'tau': 'τ',
  'upsilon': 'υ',
  'phi': 'φ',
  'varphi': 'φ',
  'chi': 'χ',
  'psi': 'ψ',
  'omega': 'ω',
  // 希腊字母（大写）
  'Gamma': 'Γ',
  'Delta': 'Δ',
  'Theta': 'Θ',
  'Lambda': 'Λ',
  'Xi': 'Ξ',
  'Pi': 'Π',
  'Sigma': 'Σ',
  'Upsilon': 'Υ',
  'Phi': 'Φ',
  'Psi': 'Ψ',
  'Omega': 'Ω',
  'varGamma': 'Γ',
  'varDelta': 'Δ',
  'varTheta': 'Θ',
  'varLambda': 'Λ',
  'varXi': 'Ξ',
  'varPi': 'Π',
  'varSigma': 'Σ',
  'varUpsilon': 'Υ',
  'varPhi': 'Φ',
  'varPsi': 'Ψ',
  'varOmega': 'Ω',
  // 运算与关系符号
  'times': '×',
  'cdot': '⋅',
  'cdotp': '·',
  'div': '÷',
  'pm': '±',
  'mp': '∓',
  'ast': '∗',
  'star': '⋆',
  'circ': '∘',
  'bullet': '∙',
  'oplus': '⊕',
  'ominus': '⊖',
  'otimes': '⊗',
  'oslash': '⊘',
  'odot': '⊙',
  'cup': '∪',
  'cap': '∩',
  'uplus': '⊎',
  'sqcap': '⊓',
  'sqcup': '⊔',
  'vee': '∨',
  'wedge': '∧',
  'setminus': '∖',
  'smallsetminus': '∖',
  'wr': '≀',
  'amalg': '⨿',
  'diamond': '⋄',
  'bigcirc': '◯',
  'triangleleft': '◁',
  'triangleright': '▷',
  'le': '≤',
  'leq': '≤',
  'ge': '≥',
  'geq': '≥',
  'neq': '≠',
  'ne': '≠',
  'approx': '≈',
  'equiv': '≡',
  'sim': '∼',
  'simeq': '≃',
  'cong': '≅',
  'propto': '∝',
  'to': '→',
  'rightarrow': '→',
  'leftarrow': '←',
  'gets': '←',
  'leftrightarrow': '↔',
  'Rightarrow': '⇒',
  'Leftarrow': '⇐',
  'Leftrightarrow': '⇔',
  'implies': '⟹',
  'impliedby': '⟸',
  'iff': '⟺',
  'longrightarrow': '⟶',
  'longleftarrow': '⟵',
  'longleftrightarrow': '⟷',
  'Longrightarrow': '⟹',
  'Longleftarrow': '⟸',
  'Longleftrightarrow': '⟺',
  'mapsto': '↦',
  'longmapsto': '⟼',
  'uparrow': '↑',
  'downarrow': '↓',
  'updownarrow': '↕',
  'Uparrow': '⇑',
  'Downarrow': '⇓',
  'Updownarrow': '⇕',
  'nearrow': '↗',
  'searrow': '↘',
  'swarrow': '↙',
  'nwarrow': '↖',
  'll': '≪',
  'gg': '≫',
  'prec': '≺',
  'succ': '≻',
  'preceq': '⪯',
  'succeq': '⪰',
  'in': '∈',
  'notin': '∉',
  'ni': '∋',
  'owns': '∋',
  'subset': '⊂',
  'subseteq': '⊆',
  'supset': '⊃',
  'supseteq': '⊇',
  'subsetneq': '⊊',
  'supsetneq': '⊋',
  'nsubseteq': '⊈',
  'nsupseteq': '⊉',
  'perp': '⊥',
  'parallel': '∥',
  'mid': '∣',
  'nmid': '∤',
  'vdash': '⊢',
  'dashv': '⊣',
  'models': '⊨',
  'vDash': '⊨',
  'Vdash': '⊩',
  'Vvdash': '⊪',
  'nvdash': '⊬',
  'nvDash': '⊭',
  'doteq': '≐',
  'asymp': '≍',
  'triangleq': '≜',
  'lesssim': '≲',
  'gtrsim': '≳',
  'leqslant': '⩽',
  'geqslant': '⩾',
  'lt': '<',
  'gt': '>',
  'nless': '≮',
  'ngtr': '≯',
  'nle': '≰',
  'nge': '≱',
  'nleq': '≰',
  'ngeq': '≱',
  'coloneqq': '≔',
  'eqqcolon': '≕',
  'rightleftharpoons': '⇌',
  'leftrightharpoons': '⇋',
  'hookrightarrow': '↪',
  'hookleftarrow': '↩',
  'twoheadrightarrow': '↠',
  'rightsquigarrow': '⇝',
  'leadsto': '⇝',
  'bowtie': '⋈',
  'Join': '⋈',
  'smile': '⌣',
  'frown': '⌢',
  // 普通符号
  'infty': '∞',
  'partial': '∂',
  'nabla': '∇',
  'forall': '∀',
  'exists': '∃',
  'nexists': '∄',
  'emptyset': '∅',
  'varnothing': '∅',
  'aleph': 'ℵ',
  'beth': 'ℶ',
  'gimel': 'ℷ',
  'daleth': 'ℸ',
  'hbar': 'ℏ',
  'hslash': 'ℏ',
  'ell': 'ℓ',
  'Re': 'ℜ',
  'Im': 'ℑ',
  'wp': '℘',
  'angle': '∠',
  'measuredangle': '∡',
  'sphericalangle': '∢',
  'triangle': '△',
  'bigtriangleup': '△',
  'triangledown': '▽',
  'bigtriangledown': '▽',
  'square': '□',
  'Box': '□',
  'blacksquare': '■',
  'lozenge': '◊',
  'blacklozenge': '⧫',
  'checkmark': '✓',
  'dagger': '†',
  'ddagger': '‡',
  'top': '⊤',
  'bot': '⊥',
  'flat': '♭',
  'natural': '♮',
  'sharp': '♯',
  'clubsuit': '♣',
  'diamondsuit': '♢',
  'heartsuit': '♡',
  'spadesuit': '♠',
  'prime': '′',
  'backprime': '‵',
  'backslash': '∖',
  'imath': 'ı',
  'jmath': 'ȷ',
  'ldots': '…',
  'dots': '…',
  'dotsc': '…',
  'dotsb': '⋯',
  'dotsm': '⋯',
  'dotsi': '⋯',
  'dotso': '…',
  'cdots': '⋯',
  'vdots': '⋮',
  'ddots': '⋱',
  'therefore': '∴',
  'because': '∵',
  'colon': ':',
  'langle': '⟨',
  'rangle': '⟩',
  'lfloor': '⌊',
  'rfloor': '⌋',
  'lceil': '⌈',
  'rceil': '⌉',
  'lvert': '|',
  'rvert': '|',
  'lVert': '‖',
  'rVert': '‖',
  'vert': '|',
  'Vert': '‖',
  'lbrace': '{',
  'rbrace': '}',
  'lbrack': '[',
  'rbrack': ']',
  'lgroup': '⟮',
  'rgroup': '⟯',
  'lmoustache': '⎰',
  'rmoustache': '⎱',
  'degree': '°',
  'pounds': '£',
  'yen': '¥',
  'euro': '€',
  'copyright': '©',
  'S': '§',
  'P': '¶',
  'male': '♂',
  'female': '♀',
  'clubsuitopen': '♧',
  'spadesuitopen': '♤',
  'heartsuitopen': '♡',
  'diamondsuitopen': '♢',
};

const Set<String> _binarySymbols = {
  'times', 'cdot', 'cdotp', 'div', 'pm', 'mp', 'ast', 'star', 'circ', 'bullet',
  'oplus', 'ominus', 'otimes', 'oslash', 'odot', 'cup', 'cap', 'uplus', 'sqcap',
  'sqcup', 'vee', 'wedge', 'setminus', 'smallsetminus', 'wr', 'amalg', 'diamond',
  'triangleleft', 'triangleright', 'bigtriangleup', 'bigtriangledown', 'bowtie',
  'Join',
};

const Set<String> _relationSymbols = {
  'le', 'leq', 'ge', 'geq', 'neq', 'ne', 'approx', 'equiv', 'sim', 'simeq', 'cong',
  'propto', 'to', 'rightarrow', 'leftarrow', 'gets', 'leftrightarrow', 'Rightarrow',
  'Leftarrow', 'Leftrightarrow', 'implies', 'impliedby', 'iff', 'longrightarrow',
  'longleftarrow', 'longleftrightarrow', 'Longrightarrow', 'Longleftarrow',
  'Longleftrightarrow', 'mapsto', 'longmapsto', 'uparrow', 'downarrow', 'updownarrow',
  'Uparrow', 'Downarrow', 'Updownarrow', 'nearrow', 'searrow', 'swarrow', 'nwarrow',
  'll', 'gg', 'prec', 'succ', 'preceq', 'succeq', 'in', 'notin', 'ni', 'owns',
  'subset', 'subseteq', 'supset', 'supseteq', 'subsetneq', 'supsetneq', 'nsubseteq',
  'nsupseteq', 'perp', 'parallel', 'mid', 'nmid', 'vdash', 'dashv', 'models', 'vDash',
  'Vdash', 'Vvdash', 'nvdash', 'nvDash', 'doteq', 'asymp', 'triangleq', 'lesssim',
  'gtrsim', 'leqslant', 'geqslant', 'lt', 'gt', 'nless', 'ngtr', 'nle', 'nge',
  'nleq', 'ngeq', 'coloneqq', 'eqqcolon', 'rightleftharpoons', 'leftrightharpoons',
  'hookrightarrow', 'hookleftarrow', 'twoheadrightarrow', 'rightsquigarrow', 'leadsto',
};

const Set<String> _lowercaseGreek = {
  'alpha', 'beta', 'gamma', 'delta', 'epsilon', 'varepsilon', 'zeta', 'eta', 'theta',
  'vartheta', 'iota', 'kappa', 'varkappa', 'lambda', 'mu', 'nu', 'xi', 'omicron', 'pi',
  'varpi', 'rho', 'varrho', 'sigma', 'varsigma', 'tau', 'upsilon', 'phi', 'varphi',
  'chi', 'psi', 'omega',
};

/// 大型字形运算符 → 字形。
const Map<String, String> _largeGlyphOps = {
  'sum': '∑',
  'prod': '∏',
  'coprod': '∐',
  'int': '∫',
  'iint': '∬',
  'iiint': '∭',
  'iiiint': '⨌',
  'oint': '∮',
  'oiint': '∯',
  'oiiint': '∰',
  'bigcup': '⋃',
  'bigcap': '⋂',
  'bigvee': '⋁',
  'bigwedge': '⋀',
  'bigoplus': '⨁',
  'bigotimes': '⨂',
  'bigodot': '⨀',
  'biguplus': '⨄',
  'bigsqcup': '⨆',
};

/// 大型名称运算符 → 显示文本。
const Map<String, String> _largeNameOps = {
  'lim': 'lim',
  'limsup': 'lim sup',
  'liminf': 'lim inf',
  'max': 'max',
  'min': 'min',
  'sup': 'sup',
  'inf': 'inf',
  'argmax': 'arg max',
  'argmin': 'arg min',
  'injlim': 'inj lim',
  'projlim': 'proj lim',
};

const Map<String, String> _delimiterMap = {
  '{': '{',
  '}': '}',
  '|': '‖',
  'lbrace': '{',
  'rbrace': '}',
  'lbrack': '[',
  'rbrack': ']',
  'langle': '⟨',
  'rangle': '⟩',
  'lfloor': '⌊',
  'rfloor': '⌋',
  'lceil': '⌈',
  'rceil': '⌉',
  'lvert': '|',
  'rvert': '|',
  'vert': '|',
  'lVert': '‖',
  'rVert': '‖',
  'Vert': '‖',
  'backslash': '∖',
  'uparrow': '↑',
  'downarrow': '↓',
  'updownarrow': '↕',
  'Uparrow': '⇑',
  'Downarrow': '⇓',
  'Updownarrow': '⇕',
  'lgroup': '⟮',
  'rgroup': '⟯',
  'lmoustache': '⎰',
  'rmoustache': '⎱',
  '.': '',
};

const Map<String, String> _doubleStruckUpper = {
  'A': '𝔸', 'B': '𝔹', 'C': 'ℂ', 'D': '𝔻', 'E': '𝔼', 'F': '𝔽', 'G': '𝔾',
  'H': 'ℍ', 'I': '𝕀', 'J': '𝕁', 'K': '𝕂', 'L': '𝕃', 'M': '𝕄', 'N': 'ℕ',
  'O': '𝕆', 'P': 'ℙ', 'Q': 'ℚ', 'R': 'ℝ', 'S': '𝕊', 'T': '𝕋', 'U': '𝕌',
  'V': '𝕍', 'W': '𝕎', 'X': '𝕏', 'Y': '𝕐', 'Z': 'ℤ',
};

const Map<String, String> _negationMap = {
  '=': '≠',
  '<': '≮',
  '>': '≯',
  '∈': '∉',
  '∋': '∌',
  '⊂': '⊄',
  '⊆': '⊈',
  '⊃': '⊅',
  '⊇': '⊉',
  '≡': '≢',
  '∼': '≁',
  '≈': '≉',
  '≃': '≄',
  '∥': '∦',
  '∣': '∤',
  '⊢': '⊬',
  '⊨': '⊭',
  '→': '↛',
  '←': '↚',
  '≺': '⊀',
  '≻': '⊁',
};

bool _isLetterCode(int c) => (c >= 65 && c <= 90) || (c >= 97 && c <= 122);

bool _isLetter(String ch) => ch.length == 1 && _isLetterCode(ch.codeUnitAt(0));

bool _isWhitespaceCode(int c) => c == 32 || c == 9 || c == 10 || c == 13 || c == 0xA0;

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

/// 解析纯 TeX 源码为数学 AST。永不抛出异常：无法解析时返回 [MathRaw] 等宽兜底。
MathNode parseMath(String tex, {bool display = false}) {
  try {
    final parser = _MathParser(tex, display: display);
    final node = parser.parse();
    // 非空输入被解析成空白（如只有未闭合的分组 `{{{{`、孤立的间距命令）：保留源码，
    // 宁可显示可读文本也绝不吞掉内容。
    if (tex.trim().isNotEmpty && mathToPlainText(node).trim().isEmpty) {
      return MathRaw(tex.trim());
    }
    return node;
  } catch (_) {
    return MathRow([MathRaw(tex)]);
  }
}

class _StyleHint {
  /// null 表示自动（拉丁/希腊小写字母斜体，其余直立）。
  final bool? italic;
  final bool bold;
  final bool doubleStruck;
  final bool monospace;

  const _StyleHint({
    this.italic,
    this.bold = false,
    this.doubleStruck = false,
    this.monospace = false,
  });
}

class _MathParser {
  static const int _maxDepth = 60;

  final String src;
  final bool display;
  int pos = 0;
  int depth;
  _StyleHint _style;
  bool? displayOverride;

  _MathParser(
    this.src, {
    required this.display,
    _StyleHint? style,
    this.displayOverride,
    this.depth = 0,
  }) : _style = style ?? const _StyleHint();

  MathNode parse() => _parseSequence(stopAtBrace: false, stopAtRight: false);

  void _skipSpaces() {
    while (pos < src.length && _isWhitespaceCode(src.codeUnitAt(pos))) {
      pos++;
    }
  }

  String _peekCommand() {
    if (pos + 1 >= src.length || src[pos] != '\\') return '';
    if (!_isLetter(src[pos + 1])) return '';
    var p = pos + 1;
    while (p < src.length && _isLetter(src[p])) {
      p++;
    }
    return src.substring(pos + 1, p);
  }

  bool _isCommandBoundary(int p) => p >= src.length || !_isLetter(src[p]);

  bool _isStoppedByChar(String ch) => ch == '}' || ch == '&' || ch == '_' || ch == '^';

  MathRow _parseSequence({required bool stopAtBrace, required bool stopAtRight}) {
    final nodes = <MathNode>[];
    while (pos < src.length) {
      _skipSpaces();
      if (pos >= src.length) break;
      final ch = src[pos];
      if (ch == '}' && stopAtBrace) break;
      if (ch == '&') {
        pos++;
        nodes.add(const MathSpace(0.28));
        continue;
      }
      if (ch == '^' || ch == '_') {
        // 没有底数的上下标（例如 ^{14}C）：以空底数处理。
        nodes.add(_parsePostfix(const MathRow([])));
        continue;
      }
      if (ch == "'") {
        pos++;
        nodes.add(const MathText('′'));
        continue;
      }
      if (ch == '\\' && pos + 1 < src.length) {
        if (stopAtRight && _peekCommand() == 'right') break;
        if (src[pos + 1] == '\\') {
          pos += 2;
          _skipBracketSpacing();
          nodes.add(const MathNewline());
          continue;
        }
      }
      final atom = _parseAtom();
      nodes.add(_parsePostfix(atom));
    }
    return MathRow(nodes);
  }

  /// 跳过 `\\[2pt]` 或 `\\*[2pt]` 中的可选参数。
  void _skipBracketSpacing() {
    if (pos < src.length && src[pos] == '*') pos++;
    if (pos < src.length && src[pos] == '[') {
      final end = src.indexOf(']', pos + 1);
      if (end > pos) pos = end + 1;
    }
  }

  MathNode _parseAtom() {
    if (pos >= src.length) return const MathRow([]);
    final ch = src[pos];
    if (ch == '{') return _parseGroup();
    if (ch == '\\') return _parseCommandToken();
    if (ch == '}') {
      // 多余的右括号：作为普通字符显示，避免死循环。
      pos++;
      return const MathText('}');
    }
    final start = pos;
    final cu = src.codeUnitAt(pos);
    if (cu >= 0xD800 && cu <= 0xDBFF && pos + 1 < src.length) {
      pos += 2;
    } else {
      pos += 1;
    }
    return _plainCharNode(src.substring(start, pos));
  }

  MathNode _parseGroup({_StyleHint? hint}) {
    // 当前位置是 '{'
    if (pos >= src.length || src[pos] != '{') return _parseAtom();
    pos++;
    if (depth >= _maxDepth) {
      return MathRaw(_consumeBalancedInner());
    }
    depth++;
    final savedStyle = _style;
    final savedDisplay = displayOverride;
    if (hint != null) _style = hint;
    try {
      final row = _parseSequence(stopAtBrace: true, stopAtRight: false);
      if (pos < src.length && src[pos] == '}') pos++;
      return row;
    } finally {
      depth--;
      _style = savedStyle;
      displayOverride = savedDisplay;
    }
  }

  /// 当前位置在刚消费的 `{` 之后；消费到与之匹配的 `}`，返回内部原始文本。
  String _consumeBalancedInner() {
    final start = pos;
    var level = 1;
    while (pos < src.length) {
      final c = src[pos];
      if (c == '\\' && pos + 1 < src.length) {
        pos += 2;
        continue;
      }
      if (c == '{') {
        level++;
      } else if (c == '}') {
        level--;
        if (level == 0) {
          final out = src.substring(start, pos);
          pos++;
          return out;
        }
      }
      pos++;
    }
    return src.substring(start);
  }

  MathNode _parsePostfix(MathNode baseNode) {
    var base = baseNode;
    MathNode? sup;
    MathNode? sub;
    while (true) {
      final save = pos;
      _skipSpaces();
      if (pos >= src.length) {
        pos = save;
        break;
      }
      final ch = src[pos];
      if (ch == '^' || ch == '_') {
        pos++;
        final arg = _parseArgument();
        if (ch == '^') {
          if (sup == null) {
            sup = arg;
          } else {
            base = MathScripts(base, sup: sup, sub: sub);
            sup = arg;
            sub = null;
          }
        } else {
          if (sub == null) {
            sub = arg;
          } else {
            base = MathScripts(base, sup: sup, sub: sub);
            sub = arg;
            sup = null;
          }
        }
        continue;
      }
      if (ch == "'") {
        var count = 0;
        while (pos < src.length && src[pos] == "'") {
          pos++;
          count++;
        }
        final primes = switch (count) {
          1 => '′',
          2 => '″',
          3 => '‴',
          _ => List<String>.filled(count, '′').join(),
        };
        final primeNode = MathText(primes);
        sup = sup == null ? primeNode : MathRow([sup, primeNode]);
        continue;
      }
      pos = save;
      break;
    }
    if (sup == null && sub == null) return base;
    return MathScripts(base, sup: sup, sub: sub);
  }

  MathNode _parseArgument({_StyleHint? hint}) {
    _skipSpaces();
    if (pos >= src.length) return const MathRow([]);
    final savedStyle = _style;
    final savedDisplay = displayOverride;
    if (hint != null) _style = hint;
    try {
      final ch = src[pos];
      if (ch == '{') return _parseGroup();
      if (ch == '}') return const MathRow([]);
      if (ch == '\\') return _parseAtom();
      if (_isStoppedByChar(ch)) return const MathRow([]);
      pos++;
      return _plainCharNode(ch);
    } finally {
      _style = savedStyle;
      displayOverride = savedDisplay;
    }
  }

  /// 当前位置（跳过空白后）是否还存在可以作为命令参数的记号。
  bool _hasArgumentAhead() {
    _skipSpaces();
    return pos < src.length && src[pos] != '}';
  }

  /// 命令缺少必需参数时的可读兜底（例如流式输出中途的 `\frac`），避免整段变成空白。
  MathNode _commandNameFallback(String name) {
    return MathText(name, italic: false, bold: _style.bold, monospace: _style.monospace);
  }

  /// 需要参数的命令集合：参数缺失时保留命令名而不吞掉内容。
  static const Set<String> _requiresArgument = <String>{
    'sqrt', 'binom', 'dbinom', 'tbinom',
    'text', 'textrm', 'textnormal', 'textsf', 'mbox', 'hbox',
    'texttt', 'textbf', 'textit', 'emph', 'operatorname',
    'mathrm', 'mathbf', 'mathit', 'mathbb', 'Bbb', 'mathcal', 'mathscr', 'mathsf', 'mathtt',
    'boldsymbol', 'bm', 'pmb',
    'boxed', 'overline', 'underline',
    'vec', 'overrightarrow', 'overleftarrow',
    'hat', 'widehat', 'tilde', 'widetilde', 'bar', 'dot', 'ddot', 'check', 'acute', 'grave', 'breve',
    'pmod', 'tag', 'textcolor', 'color', 'label',
    'begin', 'end', 'left',
  };

  MathNode _parseFracCommand(String name, MathFracStyle style) {
    if (!_hasArgumentAhead()) return _commandNameFallback(name);
    final numerator = _parseArgument();
    _skipSpaces();
    if (!_hasArgumentAhead()) {
      // 只有分子（流式输出未结束）：显示「命令名 + 已收到的分子」，不吞掉已有内容。
      return MathRow([_commandNameFallback(name), const MathSpace(0.2), numerator]);
    }
    final denominator = _parseArgument();
    return MathFrac(numerator, denominator, style: style);
  }

  MathNode _parseCommandToken() {
    // 当前位置是 '\\'
    if (pos + 1 >= src.length) {
      pos++;
      return const MathText('\\');
    }
    final next = src[pos + 1];
    if (_isLetter(next)) {
      final start = pos + 1;
      var p = start;
      while (p < src.length && _isLetter(src[p])) {
        p++;
      }
      final name = src.substring(start, p);
      pos = p;
      return _parseCommand(name);
    }
    pos += 2;
    if (next == '\\') {
      _skipBracketSpacing();
      return const MathNewline();
    }
    return _controlSymbol(next);
  }

  MathNode _controlSymbol(String c) {
    switch (c) {
      case ',':
        return const MathSpace(3 / 18);
      case ':':
      case '>':
        return const MathSpace(4 / 18);
      case ';':
        return const MathSpace(5 / 18);
      case '!':
        return const MathSpace(-3 / 18);
      case ' ':
      case '\t':
      case '\n':
        return const MathSpace(0.25);
      case '%':
        return const MathText('%');
      case '&':
        return const MathText('&');
      case '#':
        return const MathText('#');
      case r'$':
        return const MathText(r'$');
      case '_':
        return const MathText('_');
      case '{':
        return const MathText('{');
      case '}':
        return const MathText('}');
      case '|':
        return const MathText('‖');
      case '[':
        return const MathText('[');
      case ']':
        return const MathText(']');
      case '(':
      case ')':
        return MathText(c);
      case "'":
        return const MathText('′');
      case '-':
      case '~':
        return const MathRow([]);
      default:
        return MathText(c);
    }
  }

  /// 一个命令名之后的处理（`pos` 已位于命令名末尾）。
  MathNode _parseCommand(String name) {
    if (_requiresArgument.contains(name) && !_hasArgumentAhead()) {
      return _commandNameFallback(name);
    }
    switch (name) {
      // ---- 分式 ----
      case 'frac':
        return _parseFracCommand(name, MathFracStyle.auto);
      case 'dfrac':
      case 'cfrac':
        return _parseFracCommand(name, MathFracStyle.display);
      case 'tfrac':
        return _parseFracCommand(name, MathFracStyle.text);

      // ---- 根式 ----
      case 'sqrt':
        return _parseSqrt();

      // ---- 二项式 ----
      case 'binom':
      case 'dbinom':
      case 'tbinom':
        return _parseBinom(name);

      // ---- 文本与字体 ----
      case 'text':
      case 'textrm':
      case 'textnormal':
      case 'textsf':
      case 'mbox':
      case 'hbox':
        return _parseTextCommand(bold: false, italic: false);
      case 'texttt':
        return _parseTextCommand(bold: false, italic: false, monospace: true);
      case 'textbf':
        return _parseTextCommand(bold: true, italic: false);
      case 'textit':
      case 'emph':
        return _parseTextCommand(bold: false, italic: true);
      case 'operatorname':
        _consumeStar();
        return MathText(
          _readRawArgumentText(),
          italic: _style.italic ?? false,
          bold: _style.bold,
          monospace: _style.monospace,
        );
      case 'mathrm':
        return _parseArgument(hint: _StyleHint(italic: false, bold: _style.bold, monospace: _style.monospace));
      case 'mathbf':
        return _parseArgument(hint: _StyleHint(italic: false, bold: true, monospace: _style.monospace));
      case 'mathit':
        return _parseArgument(hint: _StyleHint(italic: true, bold: _style.bold, monospace: _style.monospace));
      case 'mathbb':
      case 'Bbb':
        return _parseArgument(
          hint: _StyleHint(italic: false, bold: _style.bold, doubleStruck: true, monospace: _style.monospace),
        );
      case 'mathcal':
      case 'mathscr':
        return _parseArgument(hint: _StyleHint(italic: true, bold: _style.bold, monospace: _style.monospace));
      case 'mathsf':
        return _parseArgument(hint: _StyleHint(italic: false, bold: _style.bold, monospace: _style.monospace));
      case 'mathtt':
        return _parseArgument(hint: _StyleHint(italic: false, bold: _style.bold, monospace: true));
      case 'boldsymbol':
      case 'bm':
      case 'pmb':
        return _parseArgument(hint: _StyleHint(italic: true, bold: true, monospace: _style.monospace));

      // ---- 装饰/框 ----
      case 'boxed':
        return MathBoxed(_parseArgument());
      case 'overline':
        return MathOverline(_parseArgument());
      case 'underline':
        return MathUnderline(_parseArgument());
      case 'vec':
        return MathAccent(_parseArgument(), '→');
      case 'overrightarrow':
        return MathAccent(_parseArgument(), '⟶');
      case 'overleftarrow':
        return MathAccent(_parseArgument(), '⟵');
      case 'hat':
      case 'widehat':
        return MathAccent(_parseArgument(), '^');
      case 'tilde':
      case 'widetilde':
        return MathAccent(_parseArgument(), '~');
      case 'bar':
        return MathAccent(_parseArgument(), '‾');
      case 'dot':
        return MathAccent(_parseArgument(), '·');
      case 'ddot':
        return MathAccent(_parseArgument(), '··');
      case 'check':
        return MathAccent(_parseArgument(), 'ˇ');
      case 'acute':
        return MathAccent(_parseArgument(), '´');
      case 'grave':
        return MathAccent(_parseArgument(), '`');
      case 'breve':
        return MathAccent(_parseArgument(), '˘');

      // ---- 定界符 ----
      case 'left':
        return _parseLeftRight();
      case 'right':
        _readDelimiter();
        return const MathRow([]);
      case 'middle':
        final d = _readDelimiter();
        return d.isEmpty ? const MathRow([]) : MathText(d);
      case 'big':
      case 'Big':
      case 'bigg':
      case 'Bigg':
      case 'bigl':
      case 'bigr':
      case 'bigm':
      case 'Bigl':
      case 'Bigr':
      case 'Bigm':
      case 'biggl':
      case 'biggr':
      case 'biggm':
      case 'Biggl':
      case 'Biggr':
      case 'Biggm':
        return const MathRow([]);

      // ---- 样式/限制开关（不显示源码）----
      case 'displaystyle':
        displayOverride = true;
        return const MathRow([]);
      case 'textstyle':
      case 'scriptstyle':
      case 'scriptscriptstyle':
        displayOverride = false;
        return const MathRow([]);
      case 'limits':
      case 'nolimits':
        return const MathRow([]);
      case 'nonumber':
      case 'notag':
      case 'noalign':
      case 'hline':
      case 'hdashline':
        return const MathRow([]);

      // ---- 空白 ----
      case 'quad':
        return const MathSpace(1.0);
      case 'qquad':
        return const MathSpace(2.0);
      case 'enspace':
        return const MathSpace(0.5);
      case 'thinspace':
        return const MathSpace(3 / 18);
      case 'medspace':
        return const MathSpace(4 / 18);
      case 'thickspace':
        return const MathSpace(5 / 18);
      case 'negthinspace':
        return const MathSpace(-3 / 18);

      // ---- 环境 ----
      case 'begin':
        return _parseEnvironment();
      case 'end':
        _readBraceRaw();
        return const MathRow([]);
      case 'cr':
        return const MathNewline();

      // ---- 标签/颜色（参数不显示源码，内容继续正常解析）----
      case 'label':
        _readBraceRaw();
        return const MathRow([]);
      case 'tag':
        _consumeStar();
        final tag = _parseArgument();
        return MathRow([const MathSpace(1.0), tag]);
      case 'color':
        _readBraceRaw();
        return const MathRow([]);
      case 'textcolor':
        _readBraceRaw();
        return _parseArgument();

      // ---- 大型运算符 ----
      case 'sum':
      case 'prod':
      case 'coprod':
      case 'int':
      case 'iint':
      case 'iiint':
      case 'iiiint':
      case 'oint':
      case 'oiint':
      case 'oiiint':
      case 'bigcup':
      case 'bigcap':
      case 'bigvee':
      case 'bigwedge':
      case 'bigoplus':
      case 'bigotimes':
      case 'bigodot':
      case 'biguplus':
      case 'bigsqcup':
        return _parseLimits(_largeGlyphOps[name]!, isGlyph: true);
      case 'lim':
      case 'limsup':
      case 'liminf':
      case 'max':
      case 'min':
      case 'sup':
      case 'inf':
      case 'argmax':
      case 'argmin':
      case 'injlim':
      case 'projlim':
        return _parseLimits(_largeNameOps[name]!, isGlyph: false);

      // ---- 函数名 ----
      case 'ln':
      case 'log':
      case 'lg':
      case 'sin':
      case 'cos':
      case 'tan':
      case 'cot':
      case 'sec':
      case 'csc':
      case 'arcsin':
      case 'arccos':
      case 'arctan':
      case 'arccot':
      case 'arcsec':
      case 'arccsc':
      case 'sinh':
      case 'cosh':
      case 'tanh':
      case 'coth':
      case 'sech':
      case 'csch':
      case 'exp':
      case 'deg':
      case 'gcd':
      case 'det':
      case 'dim':
      case 'ker':
      case 'hom':
      case 'arg':
      case 'Pr':
      case 'mod':
        return _parseFunctionName(name);
      case 'bmod':
        _skipSpaces();
        return const MathText('mod', spacing: MathSpacing.binary);
      case 'pmod':
        final arg = _parseArgument();
        return MathRow([
          const MathSpace(0.35),
          const MathText('('),
          const MathText('mod'),
          const MathSpace(0.2),
          arg,
          const MathText(')'),
        ]);

      // ---- 逻辑取反（\not=、\not\in 等）----
      case 'not':
        return _parseNot();

      default:
        final glyph = _symbolMap[name];
        if (glyph != null) {
          final spacing = _binarySymbols.contains(name)
              ? MathSpacing.binary
              : (_relationSymbols.contains(name) ? MathSpacing.relation : MathSpacing.none);
          final italic = _lowercaseGreek.contains(name) ? (_style.italic ?? true) : (_style.italic ?? false);
          return MathText(
            glyph,
            italic: italic,
            bold: _style.bold,
            monospace: _style.monospace,
            spacing: spacing,
          );
        }
        return _parseUnknownCommand(name);
    }
  }

  MathNode _parseSqrt() {
    _skipSpaces();
    MathNode? index;
    if (pos < src.length && src[pos] == '[') {
      final end = _findClosingBracket(pos);
      if (end > pos) {
        final rawIndex = src.substring(pos + 1, end);
        index = _parseCell(rawIndex);
        pos = end + 1;
      }
    }
    final body = _parseArgument();
    return MathSqrt(body, index: index);
  }

  int _findClosingBracket(int openPos) {
    var level = 0;
    for (var p = openPos + 1; p < src.length; p++) {
      final c = src[p];
      if (c == '[') {
        level++;
      } else if (c == ']') {
        if (level == 0) return p;
        level--;
      }
    }
    return -1;
  }

  MathNode _parseBinom(String name) {
    final n = _parseArgument();
    final k = _parseArgument();
    final style = name == 'dbinom'
        ? MathFracStyle.display
        : (name == 'tbinom' ? MathFracStyle.text : MathFracStyle.auto);
    return MathDelimited(
      left: '(',
      right: ')',
      child: MathFrac(
        MathRow([const MathText('('), n, const MathText(')')]),
        MathRow([const MathText('('), k, const MathText(')')]),
        style: style,
      ),
    );
  }

  void _consumeStar() {
    _skipSpaces();
    if (pos < src.length && src[pos] == '*') pos++;
  }

  MathNode _parseTextCommand({required bool bold, required bool italic, bool monospace = false}) {
    final raw = _readRawArgumentText();
    if (raw.isEmpty) return const MathRow([]);
    return MathText(raw, italic: italic, bold: bold || _style.bold, monospace: monospace || _style.monospace);
  }

  /// 读取字面参数（用于 `\text{}` / `\operatorname{}`），保留空白并还原常见转义。
  String _readRawArgumentText() {
    _skipSpaces();
    if (pos >= src.length) return '';
    if (src[pos] != '{') {
      if (src[pos] == '\\' && pos + 1 < src.length) {
        final next = src[pos + 1];
        if (_isLetter(next)) {
          pos++;
          final start = pos;
          while (pos < src.length && _isLetter(src[pos])) {
            pos++;
          }
          return src.substring(start, pos);
        }
        pos += 2;
        return next;
      }
      return src[pos++];
    }
    pos++; // '{'
    final buffer = StringBuffer();
    var level = 1;
    while (pos < src.length) {
      final c = src[pos];
      if (c == '\\' && pos + 1 < src.length) {
        final n = src[pos + 1];
        if (n == '{' || n == '}' || n == '%' || n == r'$' || n == '&' || n == '#' || n == '_') {
          buffer.write(n);
          pos += 2;
          continue;
        }
        if (n == ' ') {
          buffer.write(' ');
          pos += 2;
          continue;
        }
        buffer.write(c);
        pos++;
        continue;
      }
      if (c == '{') {
        level++;
        buffer.write(c);
        pos++;
        continue;
      }
      if (c == '}') {
        level--;
        if (level == 0) {
          pos++;
          break;
        }
        buffer.write(c);
        pos++;
        continue;
      }
      buffer.write(c);
      pos++;
    }
    return buffer.toString();
  }

  /// 读取一个原始 `{...}` 参数（不还原转义、不解析内容）。没有花括号时读取单个记号。
  String _readBraceRaw() {
    _skipSpaces();
    if (pos >= src.length) return '';
    if (src[pos] != '{') {
      if (src[pos] == '\\' && pos + 1 < src.length) {
        final next = src[pos + 1];
        if (_isLetter(next)) {
          pos++;
          final start = pos;
          while (pos < src.length && _isLetter(src[pos])) {
            pos++;
          }
          return src.substring(start, pos);
        }
        pos += 2;
        return next;
      }
      return src[pos++];
    }
    pos++; // '{'
    final start = pos;
    var level = 1;
    while (pos < src.length) {
      final c = src[pos];
      if (c == '\\' && pos + 1 < src.length) {
        pos += 2;
        continue;
      }
      if (c == '{') {
        level++;
      } else if (c == '}') {
        level--;
        if (level == 0) {
          final out = src.substring(start, pos);
          pos++;
          return out;
        }
      }
      pos++;
    }
    return src.substring(start);
  }

  MathNode _parseFunctionName(String name) {
    final hadSpace = pos < src.length && _isWhitespaceCode(src.codeUnitAt(pos));
    _skipSpaces();
    final node = MathText(
      name,
      italic: false,
      bold: _style.bold,
      monospace: _style.monospace,
    );
    if (hadSpace && pos < src.length && _nextLooksLikeArgument()) {
      return MathRow([node, const MathSpace(0.2)]);
    }
    return node;
  }

  bool _nextLooksLikeArgument() {
    if (pos >= src.length) return false;
    final c = src[pos];
    if (c == '}' || c == '&' || c == '^' || c == '_' || c == ')' || c == ',' || c == ';') {
      return false;
    }
    if (c == '=' || c == '<' || c == '>' || c == '+' || c == '-') return false;
    if (c == '\\') {
      if (pos + 1 < src.length) {
        final n = src[pos + 1];
        if (n == '\\' || n == ')' || n == ']' || n == '}') return false;
      }
      final cmd = _peekCommand();
      if (cmd == 'right' || cmd == 'end' || cmd == 'le' || cmd == 'ge' || cmd == 'ne' || cmd == 'neqq') {
        return false;
      }
      if (cmd == 'leq' || cmd == 'geq' || cmd == 'neq' || cmd == 'approx' || cmd == 'equiv' || cmd == 'in' || cmd == 'to') {
        return false;
      }
      if (cmd == 'times' || cmd == 'cdot' || cmd == 'pm' || cmd == 'mp' || cmd == 'div') return false;
      return true;
    }
    return true;
  }

  MathNode _parseLimits(String op, {required bool isGlyph}) {
    bool? explicitLimits;
    while (true) {
      _skipSpaces();
      if (src.startsWith(r'\limits', pos) && _isCommandBoundary(pos + 7)) {
        explicitLimits = true;
        pos += 7;
        _consumeStar();
        continue;
      }
      if (src.startsWith(r'\nolimits', pos) && _isCommandBoundary(pos + 9)) {
        explicitLimits = false;
        pos += 9;
        continue;
      }
      break;
    }
    MathNode? lower;
    MathNode? upper;
    while (true) {
      _skipSpaces();
      if (pos >= src.length) break;
      final c = src[pos];
      if (c == '_' || c == '^') {
        pos++;
        final arg = _parseArgument();
        if (c == '_') {
          lower ??= arg;
        } else {
          upper ??= arg;
        }
        continue;
      }
      if (c == "'") {
        var count = 0;
        while (pos < src.length && src[pos] == "'") {
          pos++;
          count++;
        }
        final primes = MathText(count == 1 ? '′' : (count == 2 ? '″' : '‴'));
        upper = upper == null ? primes : MathRow([upper, primes]);
        continue;
      }
      break;
    }
    return MathLimits(
      op,
      lower: lower,
      upper: upper,
      limits: explicitLimits ?? displayOverride,
      isGlyph: isGlyph,
    );
  }

  MathNode _parseLeftRight() {
    final left = _readDelimiter();
    final body = _parseSequence(stopAtBrace: true, stopAtRight: true);
    var right = '';
    if (pos < src.length && _peekCommand() == 'right') {
      pos += 6; // '\right'
      right = _readDelimiter();
    }
    return MathDelimited(left: left, right: right, child: body);
  }

  String _readDelimiter() {
    _skipSpaces();
    if (pos >= src.length) return '';
    final c = src[pos];
    if (c == '\\') {
      if (pos + 1 >= src.length) {
        pos++;
        return '';
      }
      final n = src[pos + 1];
      if (_isLetter(n)) {
        var p = pos + 1;
        while (p < src.length && _isLetter(src[p])) {
          p++;
        }
        final cmd = src.substring(pos + 1, p);
        pos = p;
        return _delimiterMap[cmd] ?? '';
      }
      pos += 2;
      return _delimiterMap[n] ?? '';
    }
    pos++;
    return c == '.' ? '' : c;
  }

  MathNode _parseNot() {
    final arg = _parseArgument();
    final glyph = mathToPlainText(arg).trim();
    final negated = _negationMap[glyph];
    if (negated != null) {
      return MathText(negated, spacing: MathSpacing.relation, bold: _style.bold);
    }
    return MathRow([const MathText('¬'), arg]);
  }

  MathNode _parseUnknownCommand(String name) {
    if (name.isEmpty) return const MathRow([]);
    // 未知命令：去掉反斜杠保留可读形式，绝不吞掉内容。
    return MathText(name, italic: false, bold: _style.bold, monospace: _style.monospace);
  }

  bool _needsColumnSpec(String envName) {
    switch (envName) {
      case 'array':
      case 'subarray':
      case 'alignat':
      case 'alignat*':
      case 'alignedat':
      case 'alignedat*':
      case 'tabular':
        return true;
      default:
        return false;
    }
  }

  MathNode _parseEnvironment() {
    final name = _readBraceRaw().trim();
    if (_needsColumnSpec(name)) {
      final save = pos;
      _skipSpaces();
      if (pos < src.length && src[pos] == '{') {
        _readBraceRaw();
      } else {
        pos = save;
      }
    }
    // 扫描到与之匹配的 \end{...}，保留嵌套环境原文。
    final buffer = StringBuffer();
    var envDepth = 1;
    while (pos < src.length) {
      final c = src[pos];
      if (c == '\\' && pos + 1 < src.length) {
        final next = src[pos + 1];
        if (next == '\\') {
          buffer.write(r'\\');
          pos += 2;
          continue;
        }
        if (_isLetter(next)) {
          var p = pos + 1;
          while (p < src.length && _isLetter(src[p])) {
            p++;
          }
          final cmd = src.substring(pos + 1, p);
          if (cmd == 'begin' || cmd == 'end') {
            var q = p;
            while (q < src.length && _isWhitespaceCode(src.codeUnitAt(q))) {
              q++;
            }
            if (q < src.length && src[q] == '{') {
              final endIdx = src.indexOf('}', q);
              if (endIdx > q) {
                if (cmd == 'begin') {
                  envDepth++;
                } else {
                  envDepth--;
                  if (envDepth == 0) {
                    pos = endIdx + 1;
                    break;
                  }
                }
                buffer.write(src.substring(pos, endIdx + 1));
                pos = endIdx + 1;
                continue;
              }
            }
          }
        }
      }
      buffer.write(c);
      pos++;
    }
    final rows = _splitEnvRows(buffer.toString());
    return MathEnvironment(name, rows);
  }

  List<List<MathNode>> _splitEnvRows(String body) {
    final rawRows = <List<String>>[];
    var cells = <String>[];
    final cur = StringBuffer();
    var braceDepth = 0;
    var envDepth = 0;
    var i = 0;

    void endCell() {
      cells.add(cur.toString());
      cur.clear();
    }

    void endRow() {
      endCell();
      rawRows.add(cells);
      cells = <String>[];
    }

    while (i < body.length) {
      final c = body[i];
      if (c == '\\' && i + 1 < body.length) {
        final n = body[i + 1];
        if (n == '\\') {
          if (braceDepth == 0 && envDepth == 0) {
            endRow();
            i += 2;
            if (i < body.length && body[i] == '*') i++;
            var j = i;
            while (j < body.length && _isWhitespaceCode(body.codeUnitAt(j))) {
              j++;
            }
            if (j < body.length && body[j] == '[') {
              final e = body.indexOf(']', j);
              if (e > j) i = e + 1;
            }
            continue;
          }
          cur.write(r'\\');
          i += 2;
          continue;
        }
        if (_isLetter(n)) {
          var p = i + 1;
          while (p < body.length && _isLetter(body[p])) {
            p++;
          }
          final cmd = body.substring(i + 1, p);
          if (cmd == 'begin' || cmd == 'end') {
            var q = p;
            while (q < body.length && _isWhitespaceCode(body.codeUnitAt(q))) {
              q++;
            }
            if (q < body.length && body[q] == '{') {
              final e = body.indexOf('}', q);
              if (e > q) {
                if (cmd == 'begin') {
                  envDepth++;
                } else if (envDepth > 0) {
                  envDepth--;
                }
                cur.write(body.substring(i, e + 1));
                i = e + 1;
                continue;
              }
            }
          }
          if (cmd == 'cr' && braceDepth == 0 && envDepth == 0) {
            endRow();
            i = p;
            continue;
          }
          cur.write(body.substring(i, p));
          i = p;
          continue;
        }
        // 控制符号（含 \{ \} \& \\ 之外）：原样写入，且不影响括号深度。
        cur.write(body.substring(i, i + 2));
        i += 2;
        continue;
      }
      if (c == '{') {
        braceDepth++;
        cur.write(c);
        i++;
        continue;
      }
      if (c == '}') {
        if (braceDepth > 0) braceDepth--;
        cur.write(c);
        i++;
        continue;
      }
      if (c == '&' && braceDepth == 0 && envDepth == 0) {
        endCell();
        i++;
        continue;
      }
      cur.write(c);
      i++;
    }
    endCell();
    rawRows.add(cells);

    while (rawRows.length > 1 && rawRows.last.every((s) => s.trim().isEmpty)) {
      rawRows.removeLast();
    }
    final rows = <List<MathNode>>[];
    for (final row in rawRows) {
      if (row.length == 1 && row.first.trim().isEmpty) continue;
      rows.add(row.map((cell) => _parseCell(cell.trim())).toList());
    }
    return rows;
  }

  MathNode _parseCell(String cell) {
    if (cell.isEmpty) return const MathRow([]);
    if (depth >= _maxDepth) return MathRaw(cell);
    final sub = _MathParser(
      cell,
      display: display,
      style: _style,
      displayOverride: displayOverride,
      depth: depth + 1,
    );
    return sub.parse();
  }

  MathNode _plainCharNode(String ch) {
    final bold = _style.bold;
    final mono = _style.monospace;
    final italicHint = _style.italic;
    if (ch == '~') return const MathSpace(0.25);
    if (ch == '+') return MathText('+', spacing: MathSpacing.binary, bold: bold, monospace: mono);
    if (ch == '-') return MathText('−', spacing: MathSpacing.binary, bold: bold, monospace: mono);
    if (ch == '*') return MathText('∗', spacing: MathSpacing.binary, bold: bold, monospace: mono);
    if (ch == '=') return MathText('=', spacing: MathSpacing.relation, bold: bold, monospace: mono);
    if (ch == '<' || ch == '>') return MathText(ch, spacing: MathSpacing.relation, bold: bold, monospace: mono);
    if (ch == ':') return MathText(':', spacing: MathSpacing.relation, bold: bold, monospace: mono);
    if (ch == ',') return MathText(',', spacing: MathSpacing.punctuation, bold: bold, monospace: mono);
    if (ch == ';') return MathText(';', spacing: MathSpacing.punctuation, bold: bold, monospace: mono);

    final isAsciiLetter = ch.length == 1 && _isLetter(ch);
    final isAsciiDigit = ch.length == 1 && ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57;
    if (isAsciiLetter && _style.doubleStruck) {
      final mapped = _doubleStruckUpper[ch];
      if (mapped != null) {
        return MathText(mapped, italic: italicHint ?? false, bold: bold, monospace: mono);
      }
    }
    final italic = italicHint ?? (isAsciiLetter || _isUnicodeGreekLower(ch));
    if (isAsciiDigit || isAsciiLetter) {
      return MathText(ch, italic: italic, bold: bold, monospace: mono);
    }
    // 其他字符（标点、Unicode 符号、中文、代理对等）一律直立显示，避免丢失内容。
    return MathText(ch, italic: italicHint ?? _isUnicodeGreekLower(ch), bold: bold, monospace: mono);
  }

  bool _isUnicodeGreekLower(String ch) {
    if (ch.length != 1) return false;
    final c = ch.codeUnitAt(0);
    return c >= 0x03B1 && c <= 0x03C9;
  }
}

// ---------------------------------------------------------------------------
// Renderer
// ---------------------------------------------------------------------------

class _MathCtx {
  final double fontSize;
  final bool display;

  const _MathCtx({required this.fontSize, required this.display});

  _MathCtx copyWith({double? fontSize, bool? display}) =>
      _MathCtx(fontSize: fontSize ?? this.fontSize, display: display ?? this.display);
}

class _MathRenderer {
  final Color color;
  final FontWeight baseWeight;
  final String? fontFamily;

  const _MathRenderer({
    required this.color,
    required this.baseWeight,
    required this.fontFamily,
  });

  Widget render(MathNode node, _MathCtx ctx) {
    switch (node) {
      case MathRow():
        return _renderRow(node, ctx);
      case MathText():
        return _renderText(node, ctx);
      case MathSpace():
        return SizedBox(width: math.max(0, node.em) * ctx.fontSize);
      case MathNewline():
        return const SizedBox.shrink();
      case MathFrac():
        return _renderFrac(node, ctx);
      case MathSqrt():
        return _renderSqrt(node, ctx);
      case MathScripts():
        return _scriptsRow(render(node.base, ctx), node.sup, node.sub, ctx);
      case MathLimits():
        return _renderLimits(node, ctx);
      case MathBoxed():
        return _renderBoxed(node, ctx);
      case MathOverline():
        return _renderRule(node.child, ctx, top: true);
      case MathUnderline():
        return _renderRule(node.child, ctx, top: false);
      case MathAccent():
        return _renderAccent(node, ctx);
      case MathDelimited():
        return _withDelimiters(node.left, node.right, render(node.child, ctx), ctx);
      case MathEnvironment():
        return _renderEnvironment(node, ctx);
      case MathRaw():
        return _rawText(node.text, ctx.fontSize);
      default:
        return const SizedBox.shrink();
    }
  }

  TextStyle _textStyle(
    double fontSize, {
    bool italic = false,
    bool bold = false,
    bool monospace = false,
    double? height,
  }) {
    return TextStyle(
      color: color,
      fontSize: fontSize,
      fontWeight: bold ? FontWeight.w700 : baseWeight,
      fontStyle: italic ? FontStyle.italic : FontStyle.normal,
      fontFamily: monospace ? 'monospace' : fontFamily,
      height: height ?? 1.18,
      letterSpacing: 0,
    );
  }

  Widget _txt(
    String text,
    double fontSize, {
    bool italic = false,
    bool bold = false,
    bool monospace = false,
    double? height,
  }) {
    return Text(
      text,
      softWrap: false,
      style: _textStyle(fontSize, italic: italic, bold: bold, monospace: monospace, height: height),
    );
  }

  Widget _rawText(String text, double fontSize) {
    return Text(
      text,
      softWrap: false,
      style: TextStyle(
        color: color,
        fontSize: fontSize,
        fontFamily: 'monospace',
        height: 1.3,
      ),
    );
  }

  Widget _renderText(MathText node, _MathCtx ctx) {
    if (node.text.isEmpty) return const SizedBox.shrink();
    return _txt(
      node.text,
      ctx.fontSize * (node.scale ?? 1.0),
      italic: node.italic,
      bold: node.bold,
      monospace: node.monospace,
    );
  }

  Widget _renderRow(MathRow row, _MathCtx ctx) {
    final hasNewline = row.children.any((c) => c is MathNewline);
    if (!hasNewline) return _renderLine(row.children, ctx);
    final lines = <List<MathNode>>[<MathNode>[]];
    for (final child in row.children) {
      if (child is MathNewline) {
        lines.add(<MathNode>[]);
      } else {
        lines.last.add(child);
      }
    }
    while (lines.length > 1 && lines.last.isEmpty) {
      lines.removeLast();
    }
    final rendered = <Widget>[];
    for (final line in lines) {
      if (line.isEmpty) {
        rendered.add(SizedBox(height: ctx.fontSize * 0.5));
      } else {
        rendered.add(_renderLine(line, ctx));
      }
    }
    if (rendered.isEmpty) return const SizedBox.shrink();
    if (rendered.length == 1) return rendered.first;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: ctx.display ? CrossAxisAlignment.center : CrossAxisAlignment.start,
      children: rendered,
    );
  }

  EdgeInsets? _spacingPadding(MathSpacing spacing, _MathCtx ctx, {required bool isFirst, required bool isLast}) {
    final em = ctx.fontSize;
    switch (spacing) {
      case MathSpacing.none:
        return null;
      case MathSpacing.binary:
        if (isFirst && isLast) return null;
        return EdgeInsets.only(left: isFirst ? 0 : em * 0.2, right: isLast ? 0 : em * 0.2);
      case MathSpacing.relation:
        return EdgeInsets.only(left: isFirst ? 0 : em * 0.24, right: isLast ? 0 : em * 0.24);
      case MathSpacing.punctuation:
        return EdgeInsets.only(right: isLast ? 0 : em * 0.18);
    }
  }

  Widget _renderLine(List<MathNode> nodes, _MathCtx ctx) {
    final children = <Widget>[];
    final buffer = StringBuffer();
    var hasBuffer = false;
    var bufItalic = false;
    var bufBold = false;
    var bufMono = false;

    void flush() {
      if (!hasBuffer) return;
      children.add(_txt(
        buffer.toString(),
        ctx.fontSize,
        italic: bufItalic,
        bold: bufBold,
        monospace: bufMono,
      ));
      buffer.clear();
      hasBuffer = false;
    }

    for (var i = 0; i < nodes.length; i++) {
      final node = nodes[i];
      if (node is MathText) {
        final padding = _spacingPadding(
          node.spacing,
          ctx,
          isFirst: i == 0,
          isLast: i == nodes.length - 1,
        );
        if (padding == null && node.scale == null) {
          if (hasBuffer && (bufItalic != node.italic || bufBold != node.bold || bufMono != node.monospace)) {
            flush();
          }
          bufItalic = node.italic;
          bufBold = node.bold;
          bufMono = node.monospace;
          hasBuffer = true;
          buffer.write(node.text);
        } else {
          flush();
          Widget widget = _renderText(node, ctx);
          if (padding != null) widget = Padding(padding: padding, child: widget);
          children.add(widget);
        }
      } else if (node is MathSpace) {
        flush();
        final width = math.max(0.0, node.em) * ctx.fontSize;
        if (width > 0) children.add(SizedBox(width: width));
      } else if (node is MathNewline) {
        // 顶层换行已在 _renderRow 中拆分；这里忽略。
      } else {
        flush();
        children.add(render(node, ctx));
      }
    }
    flush();
    if (children.isEmpty) return const SizedBox.shrink();
    if (children.length == 1) return children.first;
    return _hRow(children: children);
  }

  /// 原子横排容器：渲染成一行 Row 的数学行不应因外部紧约束与自然宽度之间的浮点误差
  /// 触发 RenderFlex 溢出告警（WidgetSpan 的自动缩放包装 / 表格 intrinsic 宽度会按
  /// 计算宽度给出紧约束，可能比子项实际宽度之和小 1e-6 量级）。
  /// 这里用自绘的轻量横排 RenderBox（[_MathRowBox]）代替 Row：子项始终按自然宽度
  /// 单行排列，不参与换行也不上报 overflow；尺寸仍按外部约束收紧。
  Widget _hRow({
    required List<Widget> children,
    CrossAxisAlignment crossAxisAlignment = CrossAxisAlignment.center,
  }) {
    return _MathRowBox(
      crossAxisAlignment: crossAxisAlignment,
      children: children,
    );
  }

  Widget _renderFrac(MathFrac node, _MathCtx ctx) {
    final double factor;
    switch (node.style) {
      case MathFracStyle.display:
        factor = 0.96;
      case MathFracStyle.text:
        factor = 0.78;
      case MathFracStyle.auto:
        factor = ctx.display ? 0.94 : 0.8;
    }
    final childCtx = ctx.copyWith(fontSize: ctx.fontSize * factor, display: false);
    final numerator = render(node.numerator, childCtx);
    final denominator = render(node.denominator, childCtx);
    final barThickness = math.max(1.0, ctx.fontSize * 0.075);
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: ctx.fontSize * 0.55),
      child: IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Center(child: numerator),
            ),
            Container(
              height: barThickness,
              margin: const EdgeInsets.symmetric(vertical: 2),
              color: color,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Center(child: denominator),
            ),
          ],
        ),
      ),
    );
  }

  Widget _renderSqrt(MathSqrt node, _MathCtx ctx) {
    final body = render(node.body, ctx);
    final bodyBox = Container(
      padding: const EdgeInsets.only(top: 1.5, left: 2, right: 3, bottom: 1),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: color, width: math.max(1.0, ctx.fontSize * 0.075)),
        ),
      ),
      child: body,
    );
    final glyph = Transform.translate(
      offset: Offset(0, ctx.fontSize * 0.03),
      child: _txt('√', ctx.fontSize * 1.28, height: 1.0),
    );
    final radical = _hRow(children: [glyph, bodyBox]);
    if (node.index == null) return radical;
    final index = Transform.translate(
      offset: Offset(ctx.fontSize * 0.04, ctx.fontSize * 0.1),
      child: render(node.index!, ctx.copyWith(fontSize: ctx.fontSize * 0.5, display: false)),
    );
    return _hRow(crossAxisAlignment: CrossAxisAlignment.start, children: [index, radical]);
  }

  Widget _scriptsRow(Widget base, MathNode? sup, MathNode? sub, _MathCtx ctx) {
    if (sup == null && sub == null) return base;
    final scriptCtx = ctx.copyWith(fontSize: ctx.fontSize * 0.68, display: false);
    final supWidget = sup == null ? null : render(sup, scriptCtx);
    final subWidget = sub == null ? null : render(sub, scriptCtx);
    Widget scripts;
    if (supWidget != null && subWidget != null) {
      scripts = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Transform.translate(offset: Offset(0, ctx.fontSize * 0.06), child: supWidget),
          Transform.translate(offset: Offset(0, ctx.fontSize * 0.06), child: subWidget),
        ],
      );
    } else if (supWidget != null) {
      scripts = Transform.translate(offset: Offset(0, -ctx.fontSize * 0.36), child: supWidget);
    } else {
      scripts = Transform.translate(offset: Offset(0, ctx.fontSize * 0.32), child: subWidget!);
    }
    return _hRow(children: [base, scripts]);
  }

  Widget _renderLimits(MathLimits node, _MathCtx ctx) {
    final useLimits = node.limits ?? ctx.display;
    if (!useLimits) {
      final opSize = ctx.fontSize * (node.isGlyph ? 1.18 : 1.0);
      final opWidget = _txt(
        node.op,
        opSize,
        italic: false,
        height: node.isGlyph ? 1.0 : null,
      );
      return _scriptsRow(opWidget, node.upper, node.lower, ctx);
    }
    final opSize = ctx.fontSize * (node.isGlyph ? 1.55 : 1.0);
    final opWidget = _txt(
      node.op,
      opSize,
      italic: false,
      height: node.isGlyph ? 1.0 : null,
    );
    final children = <Widget>[];
    final limCtx = ctx.copyWith(fontSize: ctx.fontSize * 0.68, display: false);
    if (node.upper != null) {
      children.add(Padding(padding: const EdgeInsets.only(bottom: 1), child: render(node.upper!, limCtx)));
    }
    children.add(opWidget);
    if (node.lower != null) {
      children.add(Padding(padding: const EdgeInsets.only(top: 1), child: render(node.lower!, limCtx)));
    }
    if (children.length == 1) return opWidget;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: children,
    );
  }

  Widget _renderBoxed(MathBoxed node, _MathCtx ctx) {
    return Container(
      margin: const EdgeInsets.all(1),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
      decoration: BoxDecoration(
        border: Border.all(color: color, width: 1.1),
        borderRadius: BorderRadius.circular(5),
      ),
      child: render(node.child, ctx),
    );
  }

  Widget _renderRule(MathNode child, _MathCtx ctx, {required bool top}) {
    final side = BorderSide(color: color, width: math.max(1.0, ctx.fontSize * 0.07));
    return Container(
      padding: EdgeInsets.only(top: top ? 2 : 0, bottom: top ? 0 : 2),
      decoration: BoxDecoration(
        border: top ? Border(top: side) : Border(bottom: side),
      ),
      child: render(child, ctx),
    );
  }

  Widget _renderAccent(MathAccent node, _MathCtx ctx) {
    final mark = _txt(node.accent, ctx.fontSize * 0.62, height: 0.85);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        mark,
        Transform.translate(offset: Offset(0, -ctx.fontSize * 0.06), child: render(node.child, ctx)),
      ],
    );
  }

  Widget _withDelimiters(String left, String right, Widget child, _MathCtx ctx) {
    if (left.isEmpty && right.isEmpty) return child;
    final leftWidget = left.isEmpty ? null : _delimiterWidget(left, ctx);
    final rightWidget = right.isEmpty ? null : _delimiterWidget(right, ctx);
    return IntrinsicHeight(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ?leftWidget,
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Center(child: child),
          ),
          ?rightWidget,
        ],
      ),
    );
  }

  Widget _delimiterWidget(String delimiter, _MathCtx ctx) {
    const drawable = {'(', ')', '[', ']', '{', '}', '|', '‖', '⟨', '⟩', '⌊', '⌋', '⌈', '⌉'};
    if (!drawable.contains(delimiter)) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1),
        child: _txt(delimiter, ctx.fontSize * 1.15),
      );
    }
    final factor = switch (delimiter) {
      '(' || ')' => 0.38,
      '[' || ']' => 0.34,
      '{' || '}' => 0.5,
      '|' => 0.22,
      '‖' => 0.36,
      '⟨' || '⟩' => 0.4,
      '⌊' || '⌋' || '⌈' || '⌉' => 0.36,
      _ => 0.38,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 0.5),
      child: SizedBox(
        width: ctx.fontSize * factor,
        child: CustomPaint(
          painter: _DelimiterPainter(
            delimiter: delimiter,
            color: color,
            strokeWidth: math.max(1.0, ctx.fontSize * 0.075),
          ),
        ),
      ),
    );
  }

  Widget _renderEnvironment(MathEnvironment node, _MathCtx ctx) {
    final rows = node.rows;
    if (rows.isEmpty) return const SizedBox.shrink();
    final name = node.name;
    var left = '';
    var right = '';
    var leftAlign = false;
    var firstColRight = false;

    switch (name) {
      case 'pmatrix':
        left = '(';
        right = ')';
      case 'bmatrix':
        left = '[';
        right = ']';
      case 'Bmatrix':
        left = '{';
        right = '}';
      case 'vmatrix':
        left = '|';
        right = '|';
      case 'Vmatrix':
        left = '‖';
        right = '‖';
      case 'cases':
      case 'dcases':
        left = '{';
        leftAlign = true;
      case 'rcases':
        right = '}';
        leftAlign = true;
      case 'aligned':
      case 'align':
      case 'align*':
      case 'alignedat':
      case 'alignedat*':
      case 'alignat':
      case 'alignat*':
      case 'flalign':
      case 'flalign*':
      case 'eqnarray':
      case 'eqnarray*':
      case 'split':
        leftAlign = true;
        firstColRight = true;
      case 'gather':
      case 'gather*':
      case 'gathered':
        break;
      case 'array':
      case 'subarray':
        leftAlign = true;
      default:
        break;
    }

    final isTight = name == 'aligned' || name == 'align' || name == 'align*' || name == 'alignedat' ||
        name == 'alignedat*' || name == 'alignat' || name == 'alignat*' || name == 'split';
    final cellSize = ctx.fontSize * (name == 'smallmatrix' ? 0.8 : 1.0);
    final cellCtx = ctx.copyWith(fontSize: cellSize);
    final colCount = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    if (colCount == 0) return const SizedBox.shrink();

    final tableRows = <TableRow>[];
    for (final cells in rows) {
      final renderedCells = <Widget>[];
      for (var c = 0; c < colCount; c++) {
        final Widget cellWidget = c < cells.length ? render(cells[c], cellCtx) : const SizedBox.shrink();
        final Widget aligned;
        if (leftAlign) {
          aligned = Align(
            alignment: (firstColRight && c == 0) ? Alignment.centerRight : Alignment.centerLeft,
            child: cellWidget,
          );
        } else {
          aligned = Center(child: cellWidget);
        }
        renderedCells.add(Padding(
          padding: EdgeInsets.symmetric(
            horizontal: isTight ? 3 : ctx.fontSize * 0.3,
            vertical: ctx.fontSize * 0.14,
          ),
          child: aligned,
        ));
      }
      tableRows.add(TableRow(children: renderedCells));
    }

    final Widget grid = Table(
      defaultColumnWidth: const IntrinsicColumnWidth(),
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: tableRows,
    );

    if (left.isEmpty && right.isEmpty) return grid;
    return _withDelimiters(left, right, grid, ctx);
  }
}

class _DelimiterPainter extends CustomPainter {
  final String delimiter;
  final Color color;
  final double strokeWidth;

  const _DelimiterPainter({
    required this.delimiter,
    required this.color,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final s = strokeWidth / 2 + 0.3;

    switch (delimiter) {
      case '(':
        _drawParen(canvas, w, h, s, paint, left: true);
      case ')':
        _drawParen(canvas, w, h, s, paint, left: false);
      case '[':
        _drawBracket(canvas, w, h, s, paint, left: true);
      case ']':
        _drawBracket(canvas, w, h, s, paint, left: false);
      case '{':
        _drawBrace(canvas, w, h, s, paint, left: true);
      case '}':
        _drawBrace(canvas, w, h, s, paint, left: false);
      case '|':
        canvas.drawLine(Offset(w / 2, 0), Offset(w / 2, h), paint);
      case '‖':
        canvas.drawLine(Offset(w * 0.28, 0), Offset(w * 0.28, h), paint);
        canvas.drawLine(Offset(w * 0.72, 0), Offset(w * 0.72, h), paint);
      case '⟨':
        _drawAngle(canvas, w, h, s, paint, left: true);
      case '⟩':
        _drawAngle(canvas, w, h, s, paint, left: false);
      case '⌊':
        _drawCorner(canvas, w, h, s, paint, bottom: true, left: true);
      case '⌋':
        _drawCorner(canvas, w, h, s, paint, bottom: true, left: false);
      case '⌈':
        _drawCorner(canvas, w, h, s, paint, bottom: false, left: true);
      case '⌉':
        _drawCorner(canvas, w, h, s, paint, bottom: false, left: false);
      default:
        break;
    }
  }

  double _mirror(double x, double w, bool left) => left ? x : w - x;

  void _drawParen(Canvas canvas, double w, double h, double s, Paint paint, {required bool left}) {
    final xEdge = _mirror(w - s, w, left);
    final xCtrl = _mirror(s + w * 0.06, w, left);
    final xMid = _mirror(s + w * 0.24, w, left);
    final path = Path()
      ..moveTo(xEdge, s)
      ..cubicTo(xCtrl, h * 0.2, xCtrl, h * 0.34, xMid, h * 0.5)
      ..cubicTo(xCtrl, h * 0.66, xCtrl, h * 0.8, xEdge, h - s);
    canvas.drawPath(path, paint);
  }

  void _drawBracket(Canvas canvas, double w, double h, double s, Paint paint, {required bool left}) {
    final xOuter = _mirror(s, w, left);
    final xInner = _mirror(w - s, w, left);
    final path = Path()
      ..moveTo(xInner, s)
      ..lineTo(xOuter, s)
      ..lineTo(xOuter, h - s)
      ..lineTo(xInner, h - s);
    canvas.drawPath(path, paint);
  }

  void _drawBrace(Canvas canvas, double w, double h, double s, Paint paint, {required bool left}) {
    final mid = h * 0.5;
    final xRemote = _mirror(w - s, w, left);
    final xStem = _mirror(w * 0.64, w, left);
    final r = math.min(w * 0.56, h * 0.24);
    final tip = _mirror(math.max(s, w * 0.64 - r), w, left);
    final path = Path()
      ..moveTo(xRemote, s)
      ..quadraticBezierTo(xStem, s, xStem, s + r * 0.65)
      ..lineTo(xStem, math.max(s + r * 0.65, mid - r))
      ..quadraticBezierTo(xStem, mid, tip, mid)
      ..quadraticBezierTo(xStem, mid, xStem, math.min(h - s - r * 0.65, mid + r))
      ..lineTo(xStem, h - s - r * 0.65)
      ..quadraticBezierTo(xStem, h - s, xRemote, h - s);
    canvas.drawPath(path, paint);
  }

  void _drawAngle(Canvas canvas, double w, double h, double s, Paint paint, {required bool left}) {
    final xOuter = _mirror(w - s, w, left);
    final xTip = _mirror(s, w, left);
    final path = Path()
      ..moveTo(xOuter, s)
      ..lineTo(xTip, h * 0.5)
      ..lineTo(xOuter, h - s);
    canvas.drawPath(path, paint);
  }

  void _drawCorner(Canvas canvas, double w, double h, double s, Paint paint, {required bool bottom, required bool left}) {
    final xOuter = _mirror(s, w, left);
    final xInner = _mirror(w - s, w, left);
    final y = bottom ? h - s : s;
    final path = Path()
      ..moveTo(xOuter, bottom ? s : h - s)
      ..lineTo(xOuter, y)
      ..lineTo(xInner, y);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _DelimiterPainter oldDelegate) {
    return oldDelegate.delimiter != delimiter ||
        oldDelegate.color != color ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}

/// 单行横排的数学原子容器（内部实现，替代 Row）：
/// - 子项总是以无界宽度按自然尺寸布局并依次左对齐（不换行、不弹性挤压）；
/// - 自身尺寸由外部约束收紧（tight 到 intrinsics 宽度时允许亚像素级视觉溢出，但不上报
///   RenderFlex overflow，避免 WidgetSpan 自动缩放或表格 IntrinsicColumnWidth 的浮点误差
///   触发异常）；
/// - 提供完整的 min/max 内在尺寸委托，供 RenderParagraph / Table 计算布局。
class _MathRowBox extends MultiChildRenderObjectWidget {
  const _MathRowBox({
    super.children,
    this.crossAxisAlignment = CrossAxisAlignment.center,
  });

  final CrossAxisAlignment crossAxisAlignment;

  @override
  _RenderMathRowBox createRenderObject(BuildContext context) => _RenderMathRowBox(crossAxisAlignment);

  @override
  void updateRenderObject(BuildContext context, _RenderMathRowBox renderObject) {
    renderObject.crossAxisAlignment = crossAxisAlignment;
  }
}

class _MathRowParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderMathRowBox extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _MathRowParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _MathRowParentData> {
  _RenderMathRowBox(this._crossAxisAlignment);

  CrossAxisAlignment _crossAxisAlignment;

  set crossAxisAlignment(CrossAxisAlignment value) {
    if (_crossAxisAlignment == value) return;
    _crossAxisAlignment = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _MathRowParentData) {
      child.parentData = _MathRowParentData();
    }
  }

  @override
  void performLayout() {
    double totalWidth = 0;
    double maxHeight = 0;
    RenderBox? child = firstChild;
    while (child != null) {
      child.layout(const BoxConstraints(), parentUsesSize: true);
      final data = child.parentData! as _MathRowParentData;
      data.offset = Offset(totalWidth, 0);
      totalWidth += child.size.width;
      if (child.size.height > maxHeight) maxHeight = child.size.height;
      child = data.nextSibling;
    }
    size = constraints.constrain(Size(totalWidth, maxHeight));

    // 纵向对齐：center 居中（默认）；start 顶部对齐；其余按顶部处理。
    child = firstChild;
    while (child != null) {
      final data = child.parentData! as _MathRowParentData;
      final double dy = _crossAxisAlignment == CrossAxisAlignment.center
          ? (size.height - child.size.height) / 2
          : 0.0;
      data.offset = Offset(data.offset.dx, dy);
      child = data.nextSibling;
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    double total = 0;
    RenderBox? child = firstChild;
    while (child != null) {
      total += child.getMinIntrinsicWidth(height);
      child = childAfter(child);
    }
    return total;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    double total = 0;
    RenderBox? child = firstChild;
    while (child != null) {
      total += child.getMaxIntrinsicWidth(height);
      child = childAfter(child);
    }
    return total;
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    double maxHeight = 0;
    RenderBox? child = firstChild;
    while (child != null) {
      final double h = child.getMinIntrinsicHeight(double.infinity);
      if (h > maxHeight) maxHeight = h;
      child = childAfter(child);
    }
    return maxHeight;
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    double maxHeight = 0;
    RenderBox? child = firstChild;
    while (child != null) {
      final double h = child.getMaxIntrinsicHeight(double.infinity);
      if (h > maxHeight) maxHeight = h;
      child = childAfter(child);
    }
    return maxHeight;
  }
}
