// v2.5.9：客户端本地微信/支付宝 PDF 账单解析器（基于 syncfusion_flutter_pdf，支持 6 位密码解密与中文 CJK 字体）。
// 解析结果转换为标准 CSV，直接复用 BillImportPage 的本地预览、查重与服务端入库流程。
import 'dart:typed_data';
import 'package:syncfusion_flutter_pdf/pdf.dart';

class PdfPasswordRequiredException implements Exception {
  const PdfPasswordRequiredException({required this.wrongPassword});
  final bool wrongPassword;

  @override
  String toString() =>
      wrongPassword ? 'PDF 密码不正确，请核对微信/支付宝发送的 6 位打开密码' : '该 PDF 账单已加密，请输入打开密码';
}

class ParsedPdfBill {
  const ParsedPdfBill({
    required this.csv,
    required this.rowCount,
    required this.sourceLabel,
  });

  final String csv;
  final int rowCount;
  final String sourceLabel;
}

String _csvEscape(String s) {
  final cleaned = s.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
  if (cleaned.contains(',') || cleaned.contains('"')) {
    return '"${cleaned.replaceAll('"', '""')}"';
  }
  return cleaned;
}

/// 从 PDF 字节提取全文（支持密码解密）；若是加密 PDF 且未给/给错密码，抛出 [PdfPasswordRequiredException]。
String extractPdfRawText(Uint8List bytes, {String? password}) {
  PdfDocument? doc;
  try {
    doc = PdfDocument(
      inputBytes: bytes,
      password: (password == null || password.isEmpty) ? null : password,
    );
    final extractor = PdfTextExtractor(doc);
    final sb = StringBuffer();
    for (var i = 0; i < doc.pages.count; i++) {
      final pageText = extractor.extractText(startPageIndex: i, endPageIndex: i);
      if (pageText.trim().isNotEmpty) {
        sb.writeln(pageText);
      }
    }
    return sb.toString();
  } catch (e) {
    final msg = e.toString().toLowerCase();
    if (msg.contains('password') || msg.contains('encrypt') || msg.contains('security')) {
      throw PdfPasswordRequiredException(
        wrongPassword: password != null && password.isNotEmpty,
      );
    }
    rethrow;
  } finally {
    doc?.dispose();
  }
}

/// 将微信支付/支付宝 PDF 账单全文解析为标准 CSV（兼容跨行拆分的交易单号、日期时间与商户名）。
ParsedPdfBill parseBillPdfBytes(Uint8List bytes, {String? password}) {
  final rawText = extractPdfRawText(bytes, password: password);
  return parseBillPdfText(rawText);
}

/// 纯文本解析入口（便于单元测试）。
ParsedPdfBill parseBillPdfText(String rawText) {
  final isAlipay = rawText.contains('支付宝') && !rawText.contains('微信支付交易明细');
  final sourceLabel = isAlipay ? '支付宝 PDF 流水' : '微信支付 PDF 流水';

  // 按行清洗并过滤明显页眉页脚
  final rawLines = rawText
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .where((l) => !RegExp(r'^第\s*\d+\s*页\s*/?\s*共\s*\d+\s*页$').hasMatch(l))
      .where((l) => !l.startsWith('微信支付交易明细证明'))
      .where((l) => !l.startsWith('特别提示'))
      .toList();

  // 把日期和时间跨行拆开的情况合并（如 "2026-12-23" 后紧跟 "08:31:05"）
  final mergedLines = <String>[];
  final dateOnlyRe = RegExp(r'^\d{4}[-/]\d{1,2}[-/]\d{1,2}$');
  final timeOnlyRe = RegExp(r'^\d{1,2}:\d{2}:\d{2}$');
  for (var i = 0; i < rawLines.length; i++) {
    final cur = rawLines[i];
    if (dateOnlyRe.hasMatch(cur) && i + 1 < rawLines.length && timeOnlyRe.hasMatch(rawLines[i + 1])) {
      mergedLines.add('$cur ${rawLines[i + 1]}');
      i++;
    } else {
      mergedLines.add(cur);
    }
  }

  // 把全文拼成带换行缓冲的 token 流，按时间戳 YYYY-MM-DD HH:mm:ss 切分每笔交易块
  final fullText = mergedLines.join('\n');
  final dtRe = RegExp(r'(\d{4}[-/]\d{1,2}[-/]\d{1,2}\s+\d{1,2}:\d{2}(?::\d{2})?)');
  final matches = dtRe.allMatches(fullText).toList();

  final rows = <List<String>>[];
  final serialRe = RegExp(r'\b([14]\d{20,33}|\d{16,34})\b');
  final dirRe = RegExp(r'(支出|收入|不计收支|其他|中性交易)');
  final amtRe = RegExp(r'(?:¥|￥)?\s*(\d{1,3}(?:,\d{3})*\.\d{2}|\d+\.\d{2})');

  for (var i = 0; i < matches.length; i++) {
    final m = matches[i];
    final dtStr = m.group(1)!.replaceAll('/', '-').trim();
    // 跳过表头里的起始/截止统计时间（如 "2026-12-01 00:00:00 至 2026-12-23 23:59:59"）
    final beforeStart = (m.start - 48).clamp(0, fullText.length);
    final beforeCtx = fullText.substring(beforeStart, m.start);
    if (beforeCtx.contains('起始时间') || beforeCtx.contains('交易时间段') || beforeCtx.contains('至') && i == 1) {
      continue;
    }

    final nextStart = i + 1 < matches.length ? matches[i + 1].start : fullText.length;
    // 取本时间戳前后合理窗口：前 45 字符可能含交易单号，后到下一笔前含类型/收支/方式/金额/对方
    final serialLookback = fullText.substring((m.start - 45).clamp(0, m.start), m.start);
    var segment = fullText.substring(m.end, nextStart);
    // 如果下一笔前面带有自己的长交易单号，去掉尾巴上的下一笔单号
    if (i + 1 < matches.length) {
      final tailSerial = RegExp(r'\n[14]\d{15,33}\s*$').firstMatch(segment);
      if (tailSerial != null) {
        segment = segment.substring(0, tailSerial.start);
      }
    }

    final dirMatch = dirRe.firstMatch(segment);
    final amtMatch = amtRe.firstMatch(segment);
    if (amtMatch == null) continue;

    final rawAmt = amtMatch.group(1)!.replaceAll(',', '');
    final parsedAmt = double.tryParse(rawAmt);
    if (parsedAmt == null || parsedAmt <= 0) continue;

    final rawDir = dirMatch?.group(1) ?? '支出';
    final normalizedDir = rawDir == '收入' ? '收入' : (rawDir == '支出' ? '支出' : '其他');

    // 提取单号
    final serial = serialRe.firstMatch(serialLookback)?.group(1) ??
        serialRe.firstMatch(segment)?.group(1) ??
        '';

    // 清理出交易类型与交易对方/备注
    var desc = segment
        .replaceAll(amtMatch.group(0)!, ' ')
        .replaceAll(dirMatch?.group(0) ?? '', ' ')
        .replaceAll(serialRe, ' ')
        .replaceAll(RegExp(r'(零钱通|零钱|余额宝|花呗|银行卡|储蓄卡|信用卡|微信支付|支付宝|\(\d{4}\)|（\d{4}）|/)'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (desc.length > 60) desc = desc.substring(0, 60).trim();

    final kindLabel = desc.contains('转账')
        ? '转账'
        : desc.contains('红包')
            ? '微信红包'
            : desc.contains('退款')
                ? '退款'
                : '商户消费';
    final counterparty = desc.isEmpty ? sourceLabel : desc;

    rows.add([
      dtStr,
      kindLabel,
      counterparty,
      counterparty,
      normalizedDir,
      parsedAmt.toStringAsFixed(2),
      serial,
    ]);
  }

  final csvBuf = StringBuffer()
    ..writeln('交易时间,交易类型,交易对方,商品说明,收/支,金额(元),交易单号');
  for (final r in rows) {
    csvBuf.writeln(r.map(_csvEscape).join(','));
  }
  return ParsedPdfBill(
    csv: csvBuf.toString(),
    rowCount: rows.length,
    sourceLabel: sourceLabel,
  );
}
