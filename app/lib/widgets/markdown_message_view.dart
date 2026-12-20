import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'math_view.dart';

/// 轻量级零依赖 Markdown 渲染组件（面向 AI 流式输出）：
/// 支持标题 (#~######)、加粗 (**)、斜体 (*)、删除线 (~~)、行内代码 (`)、代码块 (```)、
/// 引用块 (>)、无序/有序/任务列表、水平分割线、横向可滚动表格 (| col1 | col2 |)、
/// 以及可点击链接 [文字](url) 与裸链接。长段落自动换行，长表格/代码横向滚动。
///
/// 数学公式（纯 Dart 离线渲染，见 [MathView]）：
/// 独立成段的 `$$ ... $$`（可跨行）与 `\[ ... \]` 渲染为居中的行间公式并支持横向滚动；
/// 段落/标题/列表/引用/表格中的 `$ ... $` 与 `\( ... \)` 渲染为行内公式（字号跟随上下文）。
class MarkdownMessageView extends StatelessWidget {
  final String text;
  final Color textColor;

  const MarkdownMessageView({
    super.key,
    required this.text,
    required this.textColor,
  });

  @override
  Widget build(BuildContext context) {
    final blocks = _parseBlocks(text);
    final cs = Theme.of(context).colorScheme;
    final baseStyle = TextStyle(color: textColor, fontSize: 14.5, height: 1.5);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: blocks.map((b) => _buildBlock(context, b, baseStyle, cs)).toList(),
    );
  }

  Widget _buildBlock(BuildContext context, _MdBlock block, TextStyle baseStyle, ColorScheme cs) {
    switch (block.type) {
      case _BlockType.heading:
        final size = block.level <= 1 ? 18.0 : (block.level == 2 ? 16.5 : (block.level == 3 ? 15.5 : 15.0));
        return Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 4),
          child: Text.rich(
            TextSpan(
              children: _parseInline(
                block.text,
                baseStyle.copyWith(fontSize: size, fontWeight: FontWeight.bold, height: 1.35),
                cs,
              ),
            ),
          ),
        );
      case _BlockType.divider:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Divider(height: 1, color: textColor.withValues(alpha: 0.2)),
        );
      case _BlockType.code:
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: cs.surface.withValues(alpha: 0.75),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Text(
              block.text,
              softWrap: false,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12.5,
                color: cs.onSurface,
                height: 1.4,
              ),
            ),
          ),
        );
      case _BlockType.table:
        return _buildTable(block.rows, baseStyle, cs);
      case _BlockType.quote:
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.only(left: 10, top: 2, bottom: 2),
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: cs.primary.withValues(alpha: 0.55), width: 3)),
          ),
          child: Text.rich(
            TextSpan(
              children: _parseInline(
                block.text,
                baseStyle.copyWith(color: textColor.withValues(alpha: 0.86)),
                cs,
              ),
            ),
          ),
        );
      case _BlockType.bullet:
        return Padding(
          padding: const EdgeInsets.only(top: 2, bottom: 2, left: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 18),
                child: Text(
                  block.prefix.isEmpty ? '•' : block.prefix,
                  style: baseStyle.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(child: Text.rich(TextSpan(children: _parseInline(block.text, baseStyle, cs)))),
            ],
          ),
        );
      case _BlockType.paragraph:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Text.rich(TextSpan(children: _parseInline(block.text, baseStyle, cs))),
        );
      case _BlockType.math:
        return _buildMathBlock(block.text);
    }
  }

  /// 行间公式：居中显示；内容超宽时横向滚动而不溢出。
  Widget _buildMathBlock(String tex) {
    final formula = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: MathView(
        tex: tex,
        display: true,
        fontSize: 16.5,
        color: textColor,
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final maxWidth = constraints.maxWidth;
          if (!maxWidth.isFinite) {
            return SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: formula,
            );
          }
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: maxWidth),
              child: Align(
                alignment: Alignment.center,
                widthFactor: 1,
                child: formula,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildTable(List<List<String>> rows, TextStyle baseStyle, ColorScheme cs) {
    if (rows.isEmpty) return const SizedBox.shrink();
    final colCount = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    if (colCount == 0) return const SizedBox.shrink();

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: cs.surface.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.symmetric(
            inside: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6), width: 0.8),
          ),
          children: [
            for (int r = 0; r < rows.length; r++)
              TableRow(
                decoration: r == 0
                    ? BoxDecoration(color: cs.primaryContainer.withValues(alpha: 0.45))
                    : null,
                children: [
                  for (int c = 0; c < colCount; c++)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      child: Text.rich(
                        TextSpan(
                          children: _parseInline(
                            c < rows[r].length ? rows[r][c] : '',
                            baseStyle.copyWith(
                              fontSize: 13,
                              height: 1.35,
                              fontWeight: r == 0 ? FontWeight.bold : FontWeight.normal,
                            ),
                            cs,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  bool _isSpecialLine(String line) {
    final t = line.trim();
    if (t.isEmpty) return true;
    if (t.startsWith('```')) return true;
    if (RegExp(r'^#{1,6}\s+').hasMatch(t)) return true;
    if (RegExp(r'^(-{3,}|\*{3,}|_{3,})$').hasMatch(t)) return true;
    if (RegExp(r'^[-*•]\s+').hasMatch(t)) return true;
    if (RegExp(r'^\d+[.、)]\s+').hasMatch(t)) return true;
    if (t.startsWith('>')) return true;
    if (t.startsWith('|')) return true;
    if (t.startsWith(r'$$') || t.startsWith(r'\[')) return true;
    return false;
  }

  List<_MdBlock> _parseBlocks(String raw) {
    final lines = List<String>.of(raw.replaceAll('\r\n', '\n').split('\n'));
    final blocks = <_MdBlock>[];
    int i = 0;

    while (i < lines.length) {
      final trimmed = lines[i].trim();

      if (trimmed.isEmpty) {
        i++;
        continue;
      }

      // 代码块 ```
      if (trimmed.startsWith('```')) {
        final buf = <String>[];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith('```')) {
          buf.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        blocks.add(_MdBlock(_BlockType.code, text: buf.join('\n')));
        continue;
      }

      // 独立数学公式块：$$ ... $$ 或 \[ ... \]（允许多行）
      final displayMath = _matchDisplayMathBlock(lines, i);
      if (displayMath != null) {
        blocks.add(_MdBlock(_BlockType.math, text: displayMath.tex.trim()));
        final remainder = displayMath.remainder;
        if (remainder.trim().isNotEmpty) {
          lines[i] = remainder;
          if (displayMath.nextLine > i + 1) {
            lines.removeRange(i + 1, displayMath.nextLine);
          }
          // 不推进 i：继续处理闭定界符后同一行剩余的内容。
        } else {
          i = displayMath.nextLine;
        }
        continue;
      }

      // 标题 # ~ ######
      final headingMatch = RegExp(r'^(#{1,6})\s+(.+)$').firstMatch(trimmed);
      if (headingMatch != null) {
        blocks.add(_MdBlock(_BlockType.heading, level: headingMatch.group(1)!.length, text: headingMatch.group(2)!.trim()));
        i++;
        continue;
      }

      // 分割线
      if (RegExp(r'^(-{3,}|\*{3,}|_{3,})$').hasMatch(trimmed)) {
        blocks.add(_MdBlock(_BlockType.divider));
        i++;
        continue;
      }

      // Markdown 表格（当前行含 | 且下一行是 |---| 分隔行）
      if (trimmed.contains('|') &&
          i + 1 < lines.length &&
          RegExp(r'^\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?$').hasMatch(lines[i + 1].trim())) {
        final tableRows = <List<String>>[];
        tableRows.add(_splitTableRow(trimmed));
        i += 2; // 跳过表头和分隔行
        while (i < lines.length && lines[i].trim().contains('|')) {
          tableRows.add(_splitTableRow(lines[i].trim()));
          i++;
        }
        blocks.add(_MdBlock(_BlockType.table, rows: tableRows));
        continue;
      }

      // 引用块 >
      if (trimmed.startsWith('>')) {
        final buf = <String>[];
        while (i < lines.length && lines[i].trim().startsWith('>')) {
          var s = lines[i].trim();
          s = s.substring(1);
          if (s.startsWith(' ')) s = s.substring(1);
          buf.add(s);
          i++;
        }
        blocks.add(_MdBlock(_BlockType.quote, text: buf.join('\n').trim()));
        continue;
      }

      // 无序任务列表 - [ ] / - [x]
      final taskMatch = RegExp(r'^[-*•]\s+\[([ xX])\]\s+(.+)$').firstMatch(trimmed);
      if (taskMatch != null) {
        final checked = taskMatch.group(1)!.toLowerCase() == 'x';
        var text = taskMatch.group(2)!;
        i++;
        while (i < lines.length && lines[i].startsWith('  ') && lines[i].trim().isNotEmpty && !_isSpecialLine(lines[i])) {
          text = '$text ${lines[i].trim()}';
          i++;
        }
        blocks.add(_MdBlock(_BlockType.bullet, prefix: checked ? '☑' : '☐', text: text));
        continue;
      }

      // 无序列表 - / * / •
      final ulMatch = RegExp(r'^[-*•]\s+(.+)$').firstMatch(trimmed);
      if (ulMatch != null) {
        var text = ulMatch.group(1)!;
        i++;
        // 缩进的续行并入当前列表项
        while (i < lines.length && lines[i].startsWith('  ') && lines[i].trim().isNotEmpty && !_isSpecialLine(lines[i])) {
          text = '$text ${lines[i].trim()}';
          i++;
        }
        blocks.add(_MdBlock(_BlockType.bullet, prefix: '•', text: text));
        continue;
      }

      // 有序列表 1. / 1) / 1、
      final olMatch = RegExp(r'^(\d+)[.、)]\s+(.+)$').firstMatch(trimmed);
      if (olMatch != null) {
        var text = olMatch.group(2)!;
        i++;
        while (i < lines.length && lines[i].startsWith('  ') && lines[i].trim().isNotEmpty && !_isSpecialLine(lines[i])) {
          text = '$text ${lines[i].trim()}';
          i++;
        }
        blocks.add(_MdBlock(_BlockType.bullet, prefix: '${olMatch.group(1)}.', text: text));
        continue;
      }

      // 普通段落：连续的非特殊行合并为一个段落，保留软换行
      final buf = <String>[trimmed];
      i++;
      while (i < lines.length && !_isSpecialLine(lines[i])) {
        buf.add(lines[i].trim());
        i++;
      }
      blocks.add(_MdBlock(_BlockType.paragraph, text: buf.join('\n')));
    }

    return blocks;
  }

  /// 从第 [start] 行开始匹配独立公式块。起始行必须（忽略缩进后）以 `$$` 或 `\[` 开头。
  /// 未找到闭定界符（例如流式输出尚未结束）时，把已收集内容整体按公式渲染，不吞内容。
  _DisplayMathMatch? _matchDisplayMathBlock(List<String> lines, int start) {
    final first = lines[start];
    final trimmedLeft = first.trimLeft();
    final indent = first.length - trimmedLeft.length;
    final isDollar = trimmedLeft.startsWith(r'$$');
    final isBracket = !isDollar && trimmedLeft.startsWith(r'\[');
    if (!isDollar && !isBracket) return null;
    final close = isDollar ? r'$$' : r'\]';
    final contentStart = indent + 2;

    final sameLineIdx = first.indexOf(close, contentStart);
    if (sameLineIdx >= 0) {
      return _DisplayMathMatch(
        tex: first.substring(contentStart, sameLineIdx),
        nextLine: start + 1,
        remainder: first.substring(sameLineIdx + close.length),
      );
    }

    final buffer = StringBuffer();
    final head = first.substring(contentStart);
    if (head.trim().isNotEmpty) buffer.write(head);
    for (int j = start + 1; j < lines.length; j++) {
      final line = lines[j];
      final idx = line.indexOf(close);
      if (idx >= 0) {
        final before = line.substring(0, idx);
        final after = line.substring(idx + close.length);
        if (before.trim().isNotEmpty) {
          if (buffer.isNotEmpty) buffer.write('\n');
          buffer.write(before);
        }
        return _DisplayMathMatch(tex: buffer.toString(), nextLine: j + 1, remainder: after);
      }
      if (buffer.isNotEmpty) buffer.write('\n');
      buffer.write(line);
    }
    return _DisplayMathMatch(tex: buffer.toString(), nextLine: lines.length, remainder: '');
  }

  List<String> _splitTableRow(String line) {
    var s = line.trim();
    if (s.startsWith('|')) s = s.substring(1);
    if (s.endsWith('|')) s = s.substring(0, s.length - 1);
    // 支持 \| 转义，并保护公式（$...$ / $$...$$ / \(...\)）内的竖线不被误拆。
    // 只有真正符合行内公式边界规则的 $ 才进入保护，$5 / $ 5 之类的货币照常按列拆分。
    final cells = <String>[];
    final cur = StringBuffer();
    var inParenMath = false;
    for (int k = 0; k < s.length; k++) {
      final ch = s[k];
      if (ch == '\\' && k + 1 < s.length) {
        final next = s[k + 1];
        if (next == '|') {
          cur.write('|');
          k++;
          continue;
        }
        if (next == '(') {
          inParenMath = true;
          cur.write(r'\(');
          k++;
          continue;
        }
        if (next == ')') {
          inParenMath = false;
          cur.write(r'\)');
          k++;
          continue;
        }
        if (next == r'$') {
          cur.write(r'\$');
          k++;
          continue;
        }
        cur.write(ch);
        continue;
      }
      if (ch == r'$') {
        // 找到从 k 开始的合法数学公式（与 _parseInline 的 $...$ / $$...$$ 边界规则一致），
        // 则整段原样写入并跳过，内部竖线不会拆列。
        if (k + 1 < s.length && s[k + 1] == r'$') {
          final close = s.indexOf(r'$$', k + 2);
          if (close >= 0) {
            cur.write(s.substring(k, close + 2));
            k = close + 1;
            continue;
          }
        } else {
          final arrow = k + 1 < s.length ? s[k + 1] : '';
          if (arrow.isNotEmpty && arrow.trim().isNotEmpty && arrow != r'$' && !_isDigit(arrow)) {
            int j = k + 2;
            for (; j < s.length; j++) {
              if (s[j] != r'$') continue;
              if (s[j - 1].trim().isEmpty) continue;
              if (j + 1 < s.length && _isDigit(s[j + 1])) continue;
              break;
            }
            if (j < s.length) {
              cur.write(s.substring(k, j + 1));
              k = j;
              continue;
            }
          }
        }
        cur.write(ch);
        continue;
      }
      if (ch == '|' && !inParenMath) {
        cells.add(cur.toString().trim());
        cur.clear();
      } else {
        cur.write(ch);
      }
    }
    cells.add(cur.toString().trim());
    return cells;
  }

  static bool _isDigit(String ch) {
    final unit = ch.codeUnitAt(0);
    return unit >= 0x30 && unit <= 0x39;
  }

  /// 解析行内元素：链接、裸链接、`代码`、数学公式（$$...$$ / \[...\] / \(...\) / $...$）、
  /// **加粗**、~~删除线~~、*斜体*、_斜体_。
  List<InlineSpan> _parseInline(String input, TextStyle style, ColorScheme cs) {
    final spans = <InlineSpan>[];
    final pattern = RegExp(
      r'\[(?<linkLabel>[^\]]+)\]\((?<linkUrl>https?://[^\s)]+)\)'
      r'|(?<bareUrl>https?://[^\s<>()\[\]（）]+)'
      r'|`(?<code>[^`]+)`'
      r'|\$\$(?<blockMathBody>[\s\S]+?)\$\$'
      r'|\\\[(?<bracketMathBody>[\s\S]+?)\\\]'
      r'|\\\((?<parenMathBody>[^\n]+?)\\\)'
      r'|(?<!\\)\$(?![\s\d$])(?<dollarMathBody>[^\n$]*?[^\s$])\$(?!\d)'
      r'|\*\*(?<bold>[^*]+)\*\*'
      r'|~~(?<strike>[^~]+)~~'
      r'|\*(?<italic>[^*\s][^*]*?)\*'
      r'|(?<![A-Za-z0-9_])_(?<underscoreItalic>[^_\n\s](?:[^_\n]*?[^_\n\s])?)_(?![A-Za-z0-9_])',
    );
    int last = 0;

    void addPlain(String t) {
      if (t.isNotEmpty) spans.add(TextSpan(text: t, style: style));
    }

    for (final m in pattern.allMatches(input)) {
      if (m.start > last) {
        addPlain(input.substring(last, m.start));
      }
      final linkLabel = m.namedGroup('linkLabel');
      final bareUrl = m.namedGroup('bareUrl');
      final code = m.namedGroup('code');
      final blockMathBody = m.namedGroup('blockMathBody');
      final bracketMathBody = m.namedGroup('bracketMathBody');
      final parenMathBody = m.namedGroup('parenMathBody');
      final dollarMathBody = m.namedGroup('dollarMathBody');
      final bold = m.namedGroup('bold');
      final strike = m.namedGroup('strike');
      final italic = m.namedGroup('italic');
      final underscoreItalic = m.namedGroup('underscoreItalic');

      if (linkLabel != null) {
        spans.add(_linkSpan(linkLabel, m.namedGroup('linkUrl')!, style, cs));
      } else if (bareUrl != null) {
        // 裸链接：句末标点不算链接
        var url = bareUrl;
        var trail = '';
        final trailMatch = RegExp(r'[.,;:!?。，；：！？]+$').firstMatch(url);
        if (trailMatch != null) {
          trail = trailMatch.group(0)!;
          url = url.substring(0, url.length - trail.length);
        }
        if (url.isNotEmpty) {
          spans.add(_linkSpan(url, url, style, cs));
          addPlain(trail);
        }
      } else if (code != null) {
        spans.add(
          TextSpan(
            text: code,
            style: style.copyWith(
              fontFamily: 'monospace',
              fontSize: (style.fontSize ?? 14) - 1,
              backgroundColor: cs.surface.withValues(alpha: 0.8),
            ),
          ),
        );
      } else if (blockMathBody != null) {
        spans.add(_mathSpan(blockMathBody, style, display: true));
      } else if (bracketMathBody != null) {
        spans.add(_mathSpan(bracketMathBody, style, display: true));
      } else if (parenMathBody != null) {
        spans.add(_mathSpan(parenMathBody, style));
      } else if (dollarMathBody != null) {
        spans.add(_mathSpan(dollarMathBody, style));
      } else if (bold != null) {
        // 递归解析强调内容，使加粗/斜体/删除线内部的公式与行内代码同样生效。
        spans.addAll(_parseInline(bold, style.copyWith(fontWeight: FontWeight.bold), cs));
      } else if (strike != null) {
        spans.addAll(_parseInline(strike, style.copyWith(decoration: TextDecoration.lineThrough), cs));
      } else if (italic != null) {
        spans.addAll(_parseInline(italic, style.copyWith(fontStyle: FontStyle.italic), cs));
      } else if (underscoreItalic != null) {
        spans.addAll(_parseInline(underscoreItalic, style.copyWith(fontStyle: FontStyle.italic), cs));
      }
      last = m.end;
    }

    if (last < input.length) {
      addPlain(input.substring(last));
    }
    return spans;
  }

  /// 把一段 TeX 源码转换为内联 [WidgetSpan]：字号、颜色、字重跟随当前文本样式。
  InlineSpan _mathSpan(String tex, TextStyle style, {bool display = false}) {
    final widget = MathView(
      tex: tex.trim(),
      fontSize: style.fontSize ?? 14.5,
      color: style.color,
      display: display,
      fontWeight: style.fontWeight,
    );
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 0.5),
        child: widget,
      ),
    );
  }

  InlineSpan _linkSpan(String label, String url, TextStyle style, ColorScheme cs) {
    final recognizer = TapGestureRecognizer()
      ..onTap = () {
        final uri = Uri.tryParse(url);
        if (uri == null) return;
        // 打开失败时静默忽略（例如无浏览器环境），不打断阅读
        launchUrl(uri, mode: LaunchMode.externalApplication).catchError((_) => false);
      };
    return TextSpan(
      text: label,
      style: style.copyWith(
        color: cs.primary,
        decoration: TextDecoration.underline,
        decorationColor: cs.primary.withValues(alpha: 0.6),
      ),
      recognizer: recognizer,
    );
  }
}

enum _BlockType { heading, paragraph, bullet, code, table, divider, quote, math }

class _MdBlock {
  final _BlockType type;
  final String text;
  final int level;
  final String prefix;
  final List<List<String>> rows;

  _MdBlock(
    this.type, {
    this.text = '',
    this.level = 1,
    this.prefix = '',
    this.rows = const [],
  });
}

class _DisplayMathMatch {
  final String tex;
  final int nextLine;
  final String remainder;

  const _DisplayMathMatch({required this.tex, required this.nextLine, required this.remainder});
}
