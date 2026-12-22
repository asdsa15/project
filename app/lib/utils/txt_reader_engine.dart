// LifeOS v2.4 · 本地 TXT 编码检测与章节索引（在独立 isolate 解码与分章）。
//
// 方案 §4.2 M2：
//  - 检测 BOM（UTF-8 / UTF-16LE）与 UTF-8 合法性；
//  - UTF-8 校验失败后用 GBK 解码并提示；
//  - 正则识别「第X章/回/节/卷」建立章节偏移，无章节时按段落分块；
//  - 按章懒加载，避免 10MB+ 中文 TXT 一次性全量解析卡顿。
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:charset/charset.dart' show gbk;

class TxtChapter {
  const TxtChapter({
    required this.index,
    required this.title,
    required this.startOffset,
    required this.endOffset,
  });

  final int index;
  final String title;
  final int startOffset;
  final int endOffset;
}

class TxtIndexResult {
  const TxtIndexResult({
    required this.encoding,
    required this.utf8Valid,
    required this.chapters,
    required this.totalLength,
  });

  final String encoding;
  final bool utf8Valid;
  final List<TxtChapter> chapters;
  final int totalLength;
}

/// 常见中文章节标题正则。
final RegExp _kChapterPattern = RegExp(
  r'^\s*(第[零一二三四五六七八九十百千万两0-9]+[章节回卷部篇][^\n\r]{0,36})',
  multiLine: true,
);

/// 判断前导字节是否存在 BOM 或 UTF-8 解码错误。
(String detectedEncoding, bool utf8Valid) detectTxtEncoding(List<int> bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    return ('utf-8-bom', true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return ('utf-16le', true);
  }
  try {
    utf8.decode(bytes, allowMalformed: false);
    return ('utf-8', true);
  } on FormatException {
    return ('gbk-suggested', false);
  }
}

/// 对纯文本建立章节索引；无明确章节标题时每 [fallbackCharsPerChunk] 字切一块。
TxtIndexResult buildTxtChapterIndex(
  String text, {
  String encoding = 'utf-8',
  bool utf8Valid = true,
  int fallbackCharsPerChunk = 4000,
}) {
  final matches = _kChapterPattern.allMatches(text).toList(growable: false);
  final chapters = <TxtChapter>[];
  if (matches.isNotEmpty) {
    if (matches.first.start > 0 &&
        text.substring(0, matches.first.start).trim().isNotEmpty) {
      chapters.add(
        TxtChapter(
          index: 0,
          title: '楔子 / 序',
          startOffset: 0,
          endOffset: matches.first.start,
        ),
      );
    }
    for (var i = 0; i < matches.length; i++) {
      final start = matches[i].start;
      final end = i + 1 < matches.length ? matches[i + 1].start : text.length;
      chapters.add(
        TxtChapter(
          index: chapters.length,
          title: matches[i].group(1)!.trim(),
          startOffset: start,
          endOffset: end,
        ),
      );
    }
  } else {
    var cursor = 0;
    var chunkIdx = 1;
    while (cursor < text.length) {
      var nextEnd = cursor + fallbackCharsPerChunk;
      if (nextEnd < text.length) {
        final newline = text.indexOf('\n', nextEnd);
        if (newline != -1 && newline - nextEnd < 500) {
          nextEnd = newline + 1;
        }
      } else {
        nextEnd = text.length;
      }
      chapters.add(
        TxtChapter(
          index: chunkIdx - 1,
          title: '第 $chunkIdx 段',
          startOffset: cursor,
          endOffset: nextEnd,
        ),
      );
      cursor = nextEnd;
      chunkIdx++;
    }
    if (chapters.isEmpty) {
      chapters.add(
        const TxtChapter(index: 0, title: '全文', startOffset: 0, endOffset: 0),
      );
    }
  }

  return TxtIndexResult(
    encoding: encoding,
    utf8Valid: utf8Valid,
    chapters: chapters,
    totalLength: text.length,
  );
}

/// 从文件路径读取文本并构建章节索引。
Future<(String content, TxtIndexResult index)> loadTxtFileWithIndex(
  String filePath,
) async {
  final file = File(filePath);
  final bytes = await file.readAsBytes();
  return Isolate.run(() {
    final (enc, valid) = detectTxtEncoding(bytes);
    String content;
    if (enc == 'utf-8-bom' && bytes.length >= 3) {
      content = utf8.decode(bytes.sublist(3), allowMalformed: true);
    } else if (enc == 'utf-16le' && bytes.length >= 2) {
      final codeUnits = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        codeUnits.add(bytes[i] | (bytes[i + 1] << 8));
      }
      content = String.fromCharCodes(codeUnits);
    } else if (!valid) {
      content = gbk.decode(bytes, allowMalformed: true);
    } else {
      content = utf8.decode(bytes);
    }
    final idx = buildTxtChapterIndex(
      content,
      encoding: valid ? enc : "gbk",
      utf8Valid: valid,
    );
    return (content, idx);
  });
}

/// 按自然数字顺序排序文件名/分集名（解决「第 2 集」排在「第 10 集」前面的问题，M4）。
int compareNaturalStrings(String a, String b) {
  final re = RegExp(r'(\d+)|(\D+)');
  final ma = re.allMatches(a).toList(growable: false);
  final mb = re.allMatches(b).toList(growable: false);
  final len = ma.length < mb.length ? ma.length : mb.length;
  for (var i = 0; i < len; i++) {
    final pa = ma[i].group(0)!;
    final pb = mb[i].group(0)!;
    final na = int.tryParse(pa);
    final nb = int.tryParse(pb);
    if (na != null && nb != null) {
      final diff = na.compareTo(nb);
      if (diff != 0) return diff;
    } else {
      final diff = pa.toLowerCase().compareTo(pb.toLowerCase());
      if (diff != 0) return diff;
    }
  }
  return ma.length.compareTo(mb.length);
}
