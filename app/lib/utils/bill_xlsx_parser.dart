// 本地 Excel (.xlsx) 与加密压缩包 (.zip) 账单解析器（微信/支付宝/银行/通用表格）。
//
// 基于已内置的 archive + xml 直接读取 OOXML，零额外重依赖，且不会因为微信导出的
// 非标准样式表（styles.xml）崩溃。解析后输出标准 RFC4180 CSV，复用现有
// buildBillImportPreview 与服务端导入去重链路。

library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import 'bill_import_preview.dart';

/// ZIP 需要解压密码（或密码错误）时抛出。
class ZipPasswordRequiredException implements Exception {
  const ZipPasswordRequiredException({this.wrongPassword = false});

  final bool wrongPassword;

  @override
  String toString() =>
      wrongPassword ? '压缩包解压密码错误，请重试' : '压缩包已加密，请输入解压密码';
}

/// 从 ZIP 中提取出的账单文件。
class ExtractedZipBill {
  const ExtractedZipBill({
    required this.fileName,
    required this.bytes,
  });

  final String fileName;
  final Uint8List bytes;
}

/// XLSX 解析结果。
class ParsedXlsxBill {
  const ParsedXlsxBill({
    required this.csv,
    required this.sheetName,
    required this.rowCount,
  });

  final String csv;
  final String sheetName;
  final int rowCount;
}

/// 大账单分批提交的单个批次。
class CsvImportBatch {
  const CsvImportBatch({
    required this.csv,
    required this.dataRowCount,
    required this.startRowOffset,
  });

  final String csv;
  final int dataRowCount;

  /// 该批首条数据在原 CSV 中的行号偏移（0 表示无偏移，第 2 行仍是第 2 行）。
  final int startRowOffset;
}

/// 从微信/支付宝导出的 ZIP（支持带 6 位密码加密）中提取账单文件（优先 .xlsx -> .csv -> .pdf -> .txt）。
ExtractedZipBill extractBillFromZipBytes(Uint8List bytes, {String? password}) {
  Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(
      bytes,
      password: (password == null || password.isEmpty) ? null : password,
    );
  } catch (e) {
    final msg = e.toString().toLowerCase();
    if (msg.contains('password') ||
        msg.contains('encrypt') ||
        msg.contains('crc') ||
        msg.contains('invalid') ||
        msg.contains('corrupt') ||
        msg.contains('zlib') ||
        msg.contains('inflate')) {
      throw ZipPasswordRequiredException(
        wrongPassword: password != null && password.isNotEmpty,
      );
    }
    rethrow;
  }

  final candidates = <ArchiveFile>[];
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final lower = file.name.toLowerCase();
    if (lower.startsWith('__macosx/') || lower.contains('/._')) continue;
    if (lower.endsWith('.xlsx') ||
        lower.endsWith('.csv') ||
        lower.endsWith('.pdf') ||
        lower.endsWith('.txt')) {
      candidates.add(file);
    }
  }
  if (candidates.isEmpty) {
    throw const FormatException('压缩包内未找到 .xlsx / .csv / .pdf / .txt 账单文件');
  }

  int priority(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.xlsx')) return 0;
    if (lower.endsWith('.csv')) return 1;
    if (lower.endsWith('.pdf')) return 2;
    return 3;
  }

  candidates.sort((a, b) => priority(a.name).compareTo(priority(b.name)));
  final target = candidates.first;

  Uint8List outBytes;
  try {
    outBytes = Uint8List.fromList(target.content);
  } catch (e) {
    final msg = e.toString().toLowerCase();
    if (msg.contains('password') ||
        msg.contains('encrypt') ||
        msg.contains('crc') ||
        msg.contains('inflate') ||
        msg.contains('zlib')) {
      throw ZipPasswordRequiredException(
        wrongPassword: password != null && password.isNotEmpty,
      );
    }
    rethrow;
  }
  // 校验解压后魔数，防止密码错误但解密出垃圾字节（ZipCrypto 偶发通过 CRC）
  final lowerName = target.name.toLowerCase();
  if (lowerName.endsWith('.xlsx') &&
      (outBytes.length < 4 || outBytes[0] != 0x50 || outBytes[1] != 0x4B)) {
    throw ZipPasswordRequiredException(
      wrongPassword: password != null && password.isNotEmpty,
    );
  }
  if (lowerName.endsWith('.pdf') &&
      (outBytes.length < 4 ||
          outBytes[0] != 0x25 ||
          outBytes[1] != 0x50 ||
          outBytes[2] != 0x44 ||
          outBytes[3] != 0x46)) {
    throw ZipPasswordRequiredException(
      wrongPassword: password != null && password.isNotEmpty,
    );
  }

  final baseName = target.name.split('/').last.split('\\').last;
  return ExtractedZipBill(fileName: baseName, bytes: outBytes);
}

/// 解析 Excel (.xlsx) 字节并输出标准 CSV。
ParsedXlsxBill parseBillXlsxBytes(Uint8List bytes) {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    throw const FormatException('无法解析 .xlsx 文件，请确认未损坏且未设置打开密码');
  }

  final files = <String, ArchiveFile>{};
  for (final f in archive.files) {
    if (!f.isFile) continue;
    final key = f.name.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '');
    files[key] = f;
  }

  String? readText(String path) {
    final f = files[path];
    if (f == null) return null;
    return utf8.decode(f.content, allowMalformed: true);
  }

  // 1. 解析 sharedStrings.xml
  final sharedStrings = <String>[];
  final sstXml = readText('xl/sharedStrings.xml');
  if (sstXml != null && sstXml.isNotEmpty) {
    try {
      final doc = XmlDocument.parse(sstXml);
      for (final si in doc.findAllElements('si')) {
        final buf = StringBuffer();
        for (final t in si.findAllElements('t')) {
          buf.write(t.innerText);
        }
        sharedStrings.add(buf.toString());
      }
    } catch (_) {
      // 忽略损坏的 sharedStrings，后续按内联字符串继续
    }
  }

  // 2. 解析 styles.xml 中的日期样式索引
  final dateStyleIndexes = _parseDateStyleIndexes(readText('xl/styles.xml'));

  // 3. 获取所有工作表路径（按 workbook.xml 顺序，失败时回退扫描 xl/worksheets/sheet*.xml）
  final sheetEntries = _resolveSheetEntries(
    workbookXml: readText('xl/workbook.xml'),
    relsXml: readText('xl/_rels/workbook.xml.rels'),
    allPaths: files.keys,
  );
  if (sheetEntries.isEmpty) {
    throw const FormatException('Excel 文件中未找到任何工作表');
  }

  ParsedXlsxBill? best;
  int bestScore = -1;

  for (final entry in sheetEntries) {
    final sheetXml = readText(entry.path);
    if (sheetXml == null || sheetXml.isEmpty) continue;
    final rows = _parseWorksheetRows(
      sheetXml,
      sharedStrings: sharedStrings,
      dateStyleIndexes: dateStyleIndexes,
    );
    if (rows.isEmpty) continue;
    final csv = encodeCsvRecords(rows);
    final preview = buildBillImportPreview(csv);
    final score = preview.canImport
        ? 100000 + preview.validRows
        : (preview.headerOk ? 1000 : rows.length);
    if (score > bestScore) {
      bestScore = score;
      best = ParsedXlsxBill(
        csv: csv,
        sheetName: entry.name,
        rowCount: preview.canImport ? preview.validRows : rows.length,
      );
    }
  }

  if (best == null) {
    throw const FormatException('Excel 工作表为空，未读取到任何数据行');
  }
  return best;
}

class _SheetEntry {
  const _SheetEntry({required this.name, required this.path});

  final String name;
  final String path;
}

List<_SheetEntry> _resolveSheetEntries({
  required String? workbookXml,
  required String? relsXml,
  required Iterable<String> allPaths,
}) {
  final result = <_SheetEntry>[];
  if (workbookXml != null && relsXml != null) {
    try {
      final relMap = <String, String>{};
      final relDoc = XmlDocument.parse(relsXml);
      for (final rel in relDoc.findAllElements('Relationship')) {
        final id = rel.getAttribute('Id');
        final target = rel.getAttribute('Target');
        if (id != null && target != null) {
          var normalized = target.replaceAll('\\', '/');
          if (normalized.startsWith('/')) {
            normalized = normalized.substring(1);
          } else if (!normalized.startsWith('xl/')) {
            normalized = 'xl/$normalized';
          }
          relMap[id] = normalized;
        }
      }
      final wbDoc = XmlDocument.parse(workbookXml);
      for (final sheet in wbDoc.findAllElements('sheet')) {
        final name = sheet.getAttribute('name') ?? 'Sheet';
        String? rId;
        for (final attr in sheet.attributes) {
          if (attr.name.local == 'id') {
            rId = attr.value;
            break;
          }
        }
        final target = rId != null ? relMap[rId] : null;
        if (target != null && target.isNotEmpty) {
          result.add(_SheetEntry(name: name, path: target));
        }
      }
    } catch (_) {}
  }

  if (result.isEmpty) {
    final fallback = allPaths
        .where((p) => RegExp(r'^xl/worksheets/sheet\d+\.xml$').hasMatch(p))
        .toList()
      ..sort();
    for (var i = 0; i < fallback.length; i++) {
      result.add(_SheetEntry(name: 'Sheet${i + 1}', path: fallback[i]));
    }
  }
  return result;
}

Set<int> _parseDateStyleIndexes(String? stylesXml) {
  final result = <int>{};
  if (stylesXml == null || stylesXml.isEmpty) return result;
  try {
    final doc = XmlDocument.parse(stylesXml);
    final customDateFmtIds = <int>{};
    for (final nf in doc.findAllElements('numFmt')) {
      final id = int.tryParse(nf.getAttribute('numFmtId') ?? '');
      final code = (nf.getAttribute('formatCode') ?? '').toLowerCase();
      if (id == null) continue;
      // 去掉引号里的字面量，再检查是否包含日期格式符
      final cleaned = code.replaceAll(RegExp(r'"[^"]*"'), '').replaceAll(RegExp(r'\[[^\]]*\]'), '');
      if (RegExp(r'[ymd]|h{1,2}:m{2}').hasMatch(cleaned)) {
        customDateFmtIds.add(id);
      }
    }
    const builtinDateFmtIds = <int>{
      14, 15, 16, 17, 18, 19, 20, 21, 22, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 45, 46, 47, 50, 51, 52, 53, 54, 55, 56, 57, 58,
    };
    final cellXfs = doc.findAllElements('cellXfs').firstOrNull;
    if (cellXfs != null) {
      var idx = 0;
      for (final xf in cellXfs.findElements('xf')) {
        final numFmtId = int.tryParse(xf.getAttribute('numFmtId') ?? '');
        if (numFmtId != null &&
            (builtinDateFmtIds.contains(numFmtId) ||
                customDateFmtIds.contains(numFmtId))) {
          result.add(idx);
        }
        idx += 1;
      }
    }
  } catch (_) {}
  return result;
}

int _columnIndexFromRef(String cellRef) {
  var col = 0;
  for (var i = 0; i < cellRef.length; i++) {
    final code = cellRef.codeUnitAt(i);
    if (code >= 65 && code <= 90) {
      col = col * 26 + (code - 64);
    } else if (code >= 97 && code <= 122) {
      col = col * 26 + (code - 96);
    } else {
      break;
    }
  }
  return col > 0 ? col - 1 : -1;
}

String _formatExcelSerialDate(double serial) {
  // Excel 1900 日期系统（含 1900-02-29 闰年偏移：基准为 1899-12-30）
  final wholeDays = serial.floor();
  final frac = serial - wholeDays;
  final totalSeconds = (frac * 86400).round();
  final base = DateTime.utc(1899, 12, 30).add(Duration(days: wholeDays, seconds: totalSeconds));
  String p2(int n) => n.toString().padLeft(2, '0');
  final datePart = '${base.year}-${p2(base.month)}-${p2(base.day)}';
  if (totalSeconds == 0) return datePart;
  return '$datePart ${p2(base.hour)}:${p2(base.minute)}:${p2(base.second)}';
}

List<List<String>> _parseWorksheetRows(
  String sheetXml, {
  required List<String> sharedStrings,
  required Set<int> dateStyleIndexes,
}) {
  final doc = XmlDocument.parse(sheetXml);
  final rows = <List<String>>[];

  for (final rowEl in doc.findAllElements('row')) {
    final cells = <String>[];
    var fallbackCol = 0;

    for (final c in rowEl.findElements('c')) {
      final ref = c.getAttribute('r') ?? '';
      final colIdx = ref.isNotEmpty ? _columnIndexFromRef(ref) : fallbackCol;
      final targetIdx = colIdx >= 0 ? colIdx : fallbackCol;
      while (cells.length <= targetIdx) {
        cells.add('');
      }
      fallbackCol = targetIdx + 1;

      final type = c.getAttribute('t') ?? '';
      final styleIdx = int.tryParse(c.getAttribute('s') ?? '');
      String value = '';

      if (type == 's') {
        final vText = c.getElement('v')?.innerText.trim() ?? '';
        final idx = int.tryParse(vText);
        if (idx != null && idx >= 0 && idx < sharedStrings.length) {
          value = sharedStrings[idx];
        }
      } else if (type == 'inlineStr') {
        final isEl = c.getElement('is');
        if (isEl != null) {
          final buf = StringBuffer();
          for (final t in isEl.findAllElements('t')) {
            buf.write(t.innerText);
          }
          value = buf.toString();
        }
      } else if (type == 'b') {
        final vText = c.getElement('v')?.innerText.trim() ?? '';
        value = vText == '1' ? 'TRUE' : 'FALSE';
      } else if (type == 'str' || type == 'e') {
        value = c.getElement('v')?.innerText ?? '';
      } else {
        final rawV = c.getElement('v')?.innerText.trim() ?? '';
        if (rawV.isNotEmpty) {
          final numVal = double.tryParse(rawV);
          if (numVal != null &&
              styleIdx != null &&
              dateStyleIndexes.contains(styleIdx) &&
              numVal >= 20000 &&
              numVal <= 90000) {
            value = _formatExcelSerialDate(numVal);
          } else {
            value = rawV;
          }
        }
      }

      cells[targetIdx] = value.trim();
    }

    // 去掉行尾空单元格
    while (cells.isNotEmpty && cells.last.isEmpty) {
      cells.removeLast();
    }
    if (cells.isNotEmpty) {
      rows.add(cells);
    }
  }
  return rows;
}

/// 把标准导入 CSV（首行为表头）拆分为多个批次，避免超过单次请求 2000 行 / 4MB 上限。
/// 例如一年 3600 条流水按 800 行/批拆成 5 批，支持任意体量（数千至数万条）账单一次导入。
List<CsvImportBatch> splitImportCsvBatches(
  String importCsv, {
  int batchSize = 800,
}) {
  final records = parseCsvRecords(importCsv);
  if (records.length <= 1) {
    return <CsvImportBatch>[
      CsvImportBatch(csv: importCsv, dataRowCount: 0, startRowOffset: 0),
    ];
  }
  final header = records.first;
  final dataRows = <List<String>>[];
  for (var i = 1; i < records.length; i++) {
    final rec = records[i];
    if (rec.every((c) => c.trim().isEmpty)) continue;
    dataRows.add(rec);
  }
  if (dataRows.length <= batchSize) {
    return <CsvImportBatch>[
      CsvImportBatch(
        csv: importCsv,
        dataRowCount: dataRows.length,
        startRowOffset: 0,
      ),
    ];
  }

  final batches = <CsvImportBatch>[];
  for (var start = 0; start < dataRows.length; start += batchSize) {
    final end = (start + batchSize > dataRows.length)
        ? dataRows.length
        : start + batchSize;
    final slice = <List<String>>[header, ...dataRows.sublist(start, end)];
    batches.add(
      CsvImportBatch(
        csv: encodeCsvRecords(slice),
        dataRowCount: end - start,
        startRowOffset: start,
      ),
    );
  }
  return batches;
}
