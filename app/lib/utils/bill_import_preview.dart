// v2.0 账单导入向导纯函数（方案 §4.3 A① / P3-1 账单导入向导）。
//
// 与 server `src/lib/import-csv.ts` 的表头别名、日期归一、金额清洗、收/支方向推断、
// 空行跳过与错误文案尽量保持一致；只做本地预览，不访问网络。
// 额外能力：识别微信 / 支付宝导出文件开头的说明行（元数据），把表头行之后的内容
// 重编码为 `importCsv`，页面确认导入时提交给服务端；无说明行的普通 CSV 原样提交。

library;

enum BillSource { wechat, alipay, bank, generic }

String billSourceLabel(BillSource source) => switch (source) {
      BillSource.wechat => '微信支付',
      BillSource.alipay => '支付宝',
      BillSource.bank => '银行账单',
      BillSource.generic => '通用 CSV',
    };

/// 单行校验错误（row 为原文件记录行号，表头 = 1）。
class BillRowError {
  const BillRowError({required this.row, required this.message});

  final int row;
  final String message;

  @override
  String toString() => '第 $row 行：$message';
}

/// 预览行（仅有效行）。
class BillPreviewRow {
  const BillPreviewRow({
    required this.row,
    required this.occurredAt,
    required this.date,
    required this.amount,
    required this.type,
    required this.category,
    required this.note,
    required this.serial,
    required this.kind,
    required this.neutral,
  });

  final int row;

  /// 归一后的日期：纯日期为 YYYY-MM-DD，日期时间为 UTC ISO。
  final String occurredAt;

  /// 便于展示的日期（YYYY-MM-DD）。
  final String date;
  final double amount;

  /// expense / income
  final String type;
  final String category;
  final String note;
  final String serial;
  final String kind;

  /// 收/支列为「不计收支 / 中性交易」等（不进收支合计）。
  final bool neutral;

  String get typeLabel => neutral
      ? '不计收支'
      : (type == 'income' ? '收入' : '支出');
}

class BillImportPreview {
  const BillImportPreview({
    required this.source,
    required this.sourceLabel,
    required this.headerOk,
    required this.fatal,
    required this.dataRows,
    required this.validRows,
    required this.errorRows,
    required this.expenseTotal,
    required this.incomeTotal,
    required this.previewRows,
    required this.errors,
    required this.duplicateNote,
    required this.importCsv,
    required this.hasDuplicateSerial,
  });

  final BillSource source;
  final String sourceLabel;
  final bool headerOk;

  /// 表头/空文件级别的错误（非空时无法导入）。
  final String? fatal;

  /// 数据行数（不含表头与空行）。
  final int dataRows;
  final int validRows;
  final int errorRows;
  final double expenseTotal;
  final double incomeTotal;

  /// 前 N 条有效行（默认 10）。
  final List<BillPreviewRow> previewRows;

  /// 异常行清单。
  final List<BillRowError> errors;

  /// 去重说明（服务端按单号 / 日期+金额+分类+备注 去重）。
  final String duplicateNote;

  /// 页面「确认导入」应提交给服务端的 CSV（从表头行开始，去掉前置说明行）。
  final String importCsv;

  /// 文件内是否存在重复单号（服务端会自动跳过重复项）。
  final bool hasDuplicateSerial;

  bool get canImport => headerOk && validRows > 0;
}

// ---------------------------------------------------------------------------
// RFC4180 解析 / 重编码
// ---------------------------------------------------------------------------

/// RFC4180 简化解析：支持 BOM、CRLF/LF、引号内逗号与换行、`""` 还原为 `"`。
/// 若输入为 Excel 复制粘贴的 Tab 分隔（TSV），自动按 `\t` 分列。
List<List<String>> parseCsvRecords(String input) {
  var text = input;
  if (text.isNotEmpty && text.codeUnitAt(0) == 0xFEFF) {
    text = text.substring(1);
  }
  final delimiter = _detectDelimiter(text);
  final records = <List<String>>[];
  var record = <String>[];
  var field = '';
  var fieldQuoted = false;
  var inQuotes = false;
  var i = 0;
  final n = text.length;
  void endField() {
    record.add(field);
    field = '';
    fieldQuoted = false;
  }

  void endRecord() {
    endField();
    records.add(record);
    record = <String>[];
  }

  while (i < n) {
    final ch = text[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < n && text[i + 1] == '"') {
          field += '"';
          i += 2;
          continue;
        }
        inQuotes = false;
        i += 1;
        continue;
      }
      field += ch;
      i += 1;
      continue;
    }
    if (ch == '"' && field.isEmpty && !fieldQuoted) {
      inQuotes = true;
      fieldQuoted = true;
      i += 1;
      continue;
    }
    if (ch == delimiter) {
      endField();
      i += 1;
      continue;
    }
    if (ch == '\r' || ch == '\n') {
      endRecord();
      i += (ch == '\r' && i + 1 < n && text[i + 1] == '\n') ? 2 : 1;
      continue;
    }
    field += ch;
    i += 1;
  }
  if (inQuotes || field.isNotEmpty || record.isNotEmpty || fieldQuoted) {
    endRecord();
  }
  return records;
}

String _detectDelimiter(String text) {
  if (!text.contains('\t')) return ',';
  for (final line in text.split(RegExp(r'\r?\n'))) {
    final t = line.trim();
    if (t.isEmpty) continue;
    final tabs = '\t'.allMatches(line).length;
    final commas = ','.allMatches(line).length;
    if (tabs >= 3 && tabs > commas) return '\t';
  }
  return ',';
}

String encodeCsvField(String value) {
  if (value.contains(',') ||
      value.contains('"') ||
      value.contains('\n') ||
      value.contains('\r')) {
    return '"${value.replaceAll('"', '""')}"';
  }
  return value;
}

String encodeCsvRecords(List<List<String>> records) => records
    .map((r) => r.map(encodeCsvField).join(','))
    .join('\n');

// ---------------------------------------------------------------------------
// 表头别名（与 server HEADER_ALIASES 对齐）
// ---------------------------------------------------------------------------

const Map<String, List<String>> _headerAliases = <String, List<String>>{
  'date': <String>[
    'date', 'time', 'occurred_at', '交易时间', '交易日期', '日期', '时间', '付款时间', '交易创建时间',
  ],
  'amount': <String>['amount', '金额', '金额(元)', '金额（元）'],
  'type': <String>['type', '收支', '收支类型', '方向', '收/支'],
  'category': <String>['category', '分类', '交易分类'],
  'note': <String>['note', '备注', '商品说明', '交易对方', '商品', '商品名称'],
  'serial': <String>[
    'serial', 'dedup', '交易单号', '交易流水号', '流水号', '订单号', '交易号', '交易订单号', '商家订单号',
  ],
  'kind': <String>['kind', '场景', '支付场景', '交易场景', '交易类型', '支付类型', '业务类型'],
  'related': <String>[
    'related_txn_no', '相关单号', '原交易单号', '原订单号', '原商户订单号', '原支付单号', '原交易号', '原单号', '原流水号',
  ],
};

final Map<String, String> _headerIndex = () {
  final map = <String, String>{};
  _headerAliases.forEach((field, aliases) {
    for (final alias in aliases) {
      map[alias] = field;
    }
  });
  return map;
}();

String normalizeHeaderCell(String raw) => raw
    .replaceFirst(RegExp(r'^\uFEFF'), '')
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'\s+'), '');

Map<String, int> _mapHeader(List<String> header) {
  final col = <String, int>{};
  for (var i = 0; i < header.length; i++) {
    final field = _headerIndex[normalizeHeaderCell(header[i])];
    if (field != null && !col.containsKey(field)) col[field] = i;
  }
  return col;
}

bool _isEmptyRecord(List<String> rec) => rec.every((c) => c.trim().isEmpty);

// ---------------------------------------------------------------------------
// 来源识别
// ---------------------------------------------------------------------------

/// 依据表头/列名与导出文件特征识别来源：微信支付 / 支付宝 / 银行 / 通用 CSV。
BillSource detectBillSource(String csv) {
  final text = csv.startsWith('\uFEFF') ? csv.substring(1) : csv;
  final lower = text.toLowerCase();
  final records = parseCsvRecords(csv);
  List<String> header = const <String>[];
  for (final rec in records) {
    if (_isEmptyRecord(rec)) continue;
    final col = _mapHeader(rec);
    if (col.containsKey('date') && col.containsKey('amount')) {
      header = rec;
      break;
    }
    header = rec;
    break;
  }
  final names = header.map(normalizeHeaderCell).toSet();

  // 微信支付：导出文件标题/说明行或典型列组合（交易时间 + 交易类型 + 交易单号 + 收/支/当前状态）。
  if (lower.contains('微信支付') ||
      lower.contains('微信账单') ||
      (names.contains('交易单号') &&
          names.contains('交易类型') &&
          (names.contains('收/支') || names.contains('当前状态')))) {
    return BillSource.wechat;
  }
  // 支付宝：导出文件标题或典型列组合（交易号 + 商品名称/交易对方 + 收/支 + 交易创建时间）。
  if (lower.contains('支付宝') ||
      lower.contains('alipay') ||
      (names.contains('交易号') &&
          (names.contains('商品名称') || names.contains('交易对方')) &&
          (names.contains('收/支') || names.contains('交易创建时间')))) {
    return BillSource.alipay;
  }
  // 银行流水：常见银行名/摘要列/借方贷方列。
  if (RegExp(r'(中国银行|工商银行|建设银行|农业银行|招商银行|交通银行|邮储银行|浦发银行|中信银行|民生银行|兴业银行|光大银行|华夏银行|平安银行|广发银行|银行流水|个人账户交易明细|借记卡交易明细)')
          .hasMatch(lower) ||
      names.contains('对方户名') ||
      names.contains('对方账号') ||
      names.contains('借方金额') ||
      names.contains('贷方金额') ||
      names.contains('账户余额') ||
      names.contains('记账日期') ||
      names.contains('摘要')) {
    return BillSource.bank;
  }
  return BillSource.generic;
}

// ---------------------------------------------------------------------------
// 日期 / 金额 / 方向（与 server 对齐）
// ---------------------------------------------------------------------------

bool _validYmd(int y, int m, int d) {
  if (m < 1 || m > 12 || d < 1 || d > 31) return false;
  final dt = DateTime.utc(y, m, d);
  return dt.year == y && dt.month == m && dt.day == d;
}

String _two(int v) => v.toString().padLeft(2, '0');

/// 日期归一：
///  - 纯日期（YYYY-MM-DD / YYYY/MM/DD / YYYYMMDD）→ YYYY-MM-DD；
///  - 无时区日期时间按北京时间（+08:00）→ UTC ISO；
///  - 带时区 ISO → UTC ISO。
String? normalizeImportDate(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return null;
  var m = RegExp(r'^(\d{4})[-/](\d{1,2})[-/](\d{1,2})$').firstMatch(s);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    if (!_validYmd(y, mo, d)) return null;
    return '$y-${_two(mo)}-${_two(d)}';
  }
  m = RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(s);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    if (!_validYmd(y, mo, d)) return null;
    return '$y-${_two(mo)}-${_two(d)}';
  }
  m = RegExp(
    r'^(\d{4})[-/](\d{1,2})[-/](\d{1,2})[ T](\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d{1,3}))?)?$',
  ).firstMatch(s);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    final h = int.parse(m.group(4)!);
    final mi = int.parse(m.group(5)!);
    final sec = m.group(6) != null ? int.parse(m.group(6)!) : 0;
    final ms = m.group(7) != null
        ? int.parse(m.group(7)!.padRight(3, '0'))
        : 0;
    if (!_validYmd(y, mo, d) || h > 23 || mi > 59 || sec > 59) return null;
    final utc = DateTime.utc(y, mo, d, h, mi, sec, ms)
        .subtract(const Duration(hours: 8));
    return utc.toIso8601String();
  }
  m = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?(Z|[+-]\d{2}:?\d{2})$',
    caseSensitive: false,
  ).firstMatch(s);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    final h = int.parse(m.group(4)!);
    final mi = int.parse(m.group(5)!);
    final sec = m.group(6) != null ? int.parse(m.group(6)!) : 0;
    if (!_validYmd(y, mo, d) || h > 23 || mi > 59 || sec > 59) return null;
    final parsed = DateTime.tryParse(s);
    return parsed?.toUtc().toIso8601String();
  }
  return null;
}

class _ParsedAmount {
  const _ParsedAmount(this.abs, this.sign);
  final double abs;
  final int sign;
}

_ParsedAmount? _parseAmount(String raw) {
  final cleaned = raw.replaceAll(RegExp(r'[¥￥,，\s\u3000]'), '');
  if (cleaned.isEmpty) return null;
  if (!RegExp(r'^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$').hasMatch(cleaned)) return null;
  final n = double.tryParse(cleaned);
  if (n == null || !n.isFinite) return null;
  return _ParsedAmount(n.abs(), n < 0 ? -1 : (n > 0 ? 1 : 0));
}

String? _parseType(String raw) {
  final t = raw.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
  if (t.isEmpty) return null;
  if (t == '支出' || t == 'expense' || t == '支') return 'expense';
  if (t == '收入' || t == 'income' || t == '收') return 'income';
  return null;
}

const Set<String> _neutralTypeTokens = <String>{
  '不计收支',
  '中性交易',
  '/',
  'neutral',
  'none',
};

/// 交易场景列 → 支付事件类型（顺序：退款 > 内部划转 > 红包 > 自动扣款 > 转账 > 普通支付）。
String parseImportKind(String raw) {
  final t = raw.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
  if (t.isEmpty) return 'payment';
  const exact = <String, String>{
    'payment': 'payment',
    'transfer': 'transfer',
    'red_packet': 'red_packet',
    'redpacket': 'red_packet',
    'refund': 'refund',
    'auto_debit': 'auto_debit',
    'autodebit': 'auto_debit',
    'internal_move': 'internal_move',
    'internalmove': 'internal_move',
  };
  final hit = exact[t];
  if (hit != null) return hit;
  if (RegExp(r'退款|退回|退还').hasMatch(t)) return 'refund';
  if (RegExp(r'内部划转|内部转账|内部搬移|不计收支|还款|提现|零钱通|余额宝|理财|转入零钱|零钱充值|资金归集')
      .hasMatch(t)) {
    return 'internal_move';
  }
  if (RegExp(r'红包|拼手气').hasMatch(t)) return 'red_packet';
  if (RegExp(r'自动扣款|免密支付|自动续费|代扣|自动缴费').hasMatch(t)) {
    return 'auto_debit';
  }
  if (RegExp(r'转账|aa收款|群收款|aa制').hasMatch(t)) return 'transfer';
  return 'payment';
}

// ---------------------------------------------------------------------------
// 预览
// ---------------------------------------------------------------------------

double _round2(double v) => (v * 100).roundToDouble() / 100;

const String kBillDuplicateNote =
    '服务端按单号或「日期+金额+收支+分类+备注」去重：重复行会自动跳过，不覆盖已有账目。';

/// 构建账单导入预览（不访问网络）。
BillImportPreview buildBillImportPreview(String csv, {int previewLimit = 10}) {
  final source = detectBillSource(csv);
  final label = billSourceLabel(source);
  BillImportPreview fail(String fatal, {int dataRows = 0}) =>
      BillImportPreview(
        source: source,
        sourceLabel: label,
        headerOk: false,
        fatal: fatal,
        dataRows: dataRows,
        validRows: 0,
        errorRows: 0,
        expenseTotal: 0,
        incomeTotal: 0,
        previewRows: const <BillPreviewRow>[],
        errors: const <BillRowError>[],
        duplicateNote: kBillDuplicateNote,
        importCsv: csv,
        hasDuplicateSerial: false,
      );

  final cleaned = csv.startsWith('\uFEFF') ? csv.substring(1) : csv;
  if (csv.trim().isEmpty || cleaned.trim().isEmpty) {
    return fail('CSV 内容为空');
  }
  final records = parseCsvRecords(csv);
  if (records.isEmpty) return fail('CSV 缺少表头');

  // 找到真正的表头行（兼容微信/支付宝导出文件开头的说明行）。
  var headerIndex = -1;
  var col = <String, int>{};
  for (var i = 0; i < records.length; i++) {
    final rec = records[i];
    if (_isEmptyRecord(rec)) continue;
    final mapped = _mapHeader(rec);
    if (mapped.containsKey('date') && mapped.containsKey('amount')) {
      headerIndex = i;
      col = mapped;
      break;
    }
  }
  if (headerIndex < 0) {
    return fail('CSV 表头需包含日期与金额列（日期/交易时间/date/time 与 金额/amount）');
  }

  final dataRecords = <({List<String> rec, int row})>[];
  for (var i = headerIndex + 1; i < records.length; i++) {
    final rec = records[i];
    if (_isEmptyRecord(rec)) continue;
    dataRecords.add((rec: rec, row: i + 1));
  }

  String cell(List<String> rec, String field) {
    final idx = col[field];
    if (idx == null || idx < 0 || idx >= rec.length) return '';
    return rec[idx].trim();
  }

  final headerRow = records[headerIndex];
  final counterpartyIdx = headerRow.indexWhere(
    (h) => normalizeHeaderCell(h) == '交易对方',
  );
  final productIdx = headerRow.indexWhere(
    (h) => const {'商品', '商品说明', '商品名称'}.contains(normalizeHeaderCell(h)),
  );
  final noteIdx = col['note'];

  String mergedNote(List<String> rec) {
    final cp = counterpartyIdx >= 0 && counterpartyIdx < rec.length
        ? rec[counterpartyIdx].trim()
        : '';
    final prod = productIdx >= 0 && productIdx < rec.length
        ? rec[productIdx].trim()
        : '';
    if (cp.isNotEmpty &&
        cp != '/' &&
        prod.isNotEmpty &&
        prod != '/' &&
        prod != cp) {
      return '$cp · $prod';
    }
    if (cp.isNotEmpty && cp != '/') return cp;
    if (prod.isNotEmpty && prod != '/') return prod;
    return cell(rec, 'note');
  }

  final validRows = <BillPreviewRow>[];
  final errors = <BillRowError>[];
  var expenseTotal = 0.0;
  var incomeTotal = 0.0;
  final serials = <String>{};
  var duplicateSerial = 0;

  for (final item in dataRecords) {
    final rec = item.rec;
    final row = item.row;
    final rawDate = cell(rec, 'date');
    final rawAmount = cell(rec, 'amount');
    final rawType = cell(rec, 'type');
    final rawCategory = cell(rec, 'category');
    final rawNote = mergedNote(rec);
    final rawSerial = cell(rec, 'serial');
    final rawKind = cell(rec, 'kind');

    if (rawDate.isEmpty) {
      errors.add(BillRowError(row: row, message: '缺少日期'));
      continue;
    }
    final occurredAt = normalizeImportDate(rawDate);
    if (occurredAt == null) {
      errors.add(BillRowError(row: row, message: '日期格式不正确：$rawDate'));
      continue;
    }
    var kind = parseImportKind(rawKind);
    final rawTypeNorm =
        rawType.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final neutral = _neutralTypeTokens.contains(rawTypeNorm);
    if (neutral) kind = 'internal_move';

    _ParsedAmount? amount;
    if (rawAmount.isEmpty) {
      if (kind != 'red_packet') {
        errors.add(BillRowError(row: row, message: '缺少金额'));
        continue;
      }
    } else {
      amount = _parseAmount(rawAmount);
      if (amount == null) {
        errors.add(BillRowError(row: row, message: '金额格式不正确：$rawAmount'));
        continue;
      }
      if (amount.abs == 0 || amount.sign == 0) {
        errors.add(BillRowError(row: row, message: '金额不能为零'));
        continue;
      }
    }

    String type;
    if (rawType.isEmpty || neutral) {
      if (amount == null) {
        type = kind == 'red_packet' ? 'income' : 'expense';
      } else {
        type = amount.sign < 0 ? 'expense' : 'income';
      }
    } else {
      final parsed = _parseType(rawType);
      if (parsed == null) {
        errors.add(
          BillRowError(
            row: row,
            message: '收支类型无法识别：$rawType（应为 支出/收入/expense/income）',
          ),
        );
        continue;
      }
      type = parsed;
    }

    final amountValue = amount?.abs ?? 0.0;
    final serial = rawSerial.isEmpty ? '' : rawSerial;
    if (serial.isNotEmpty) {
      if (!serials.add(serial)) duplicateSerial += 1;
    }
    if (!neutral) {
      if (type == 'expense') {
        expenseTotal += amountValue;
      } else {
        incomeTotal += amountValue;
      }
    }
    validRows.add(
      BillPreviewRow(
        row: row,
        occurredAt: occurredAt,
        date: occurredAt.length >= 10 ? occurredAt.substring(0, 10) : occurredAt,
        amount: amountValue,
        type: type,
        category: rawCategory,
        note: rawNote,
        serial: serial,
        kind: kind,
        neutral: neutral,
      ),
    );
  }

  final note = duplicateSerial > 0
      ? '$kBillDuplicateNote 文件内另有 $duplicateSerial 条单号重复，导入时同样会跳过。'
      : kBillDuplicateNote;

  // 重编码给服务端时同步把合并后的「交易对方 · 商品」写入 note 列，并自动转为标准逗号 CSV（兼容 TSV 粘贴）。
  final normalizedForImport = <List<String>>[
    headerRow,
    for (var i = headerIndex + 1; i < records.length; i++)
      if (!_isEmptyRecord(records[i]))
        (() {
          final copy = List<String>.from(records[i]);
          if (noteIdx != null && noteIdx >= 0 && noteIdx < copy.length) {
            copy[noteIdx] = mergedNote(records[i]);
          }
          return copy;
        })(),
  ];
  final importCsv = encodeCsvRecords(normalizedForImport);

  return BillImportPreview(
    source: source,
    sourceLabel: label,
    headerOk: true,
    fatal: null,
    dataRows: dataRecords.length,
    validRows: validRows.length,
    errorRows: errors.length,
    expenseTotal: _round2(expenseTotal),
    incomeTotal: _round2(incomeTotal),
    previewRows: validRows.take(previewLimit).toList(growable: false),
    errors: errors,
    duplicateNote: note,
    importCsv: importCsv,
    hasDuplicateSerial: duplicateSerial > 0,
  );
}
