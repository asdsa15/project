import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/bill_import_preview.dart';
import 'package:lifeos_app/utils/bill_xlsx_parser.dart';

Uint8List _buildMinimalXlsx({
  required List<String> sharedStrings,
  required String sheetXml,
  String? stylesXml,
  String sheetName = '微信支付账单明细',
}) {
  final archive = Archive();
  void addStr(String path, String content) {
    final data = utf8.encode(content);
    archive.addFile(ArchiveFile(path, data.length, data));
  }

  addStr(
    'xl/workbook.xml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets><sheet name="$sheetName" sheetId="1" r:id="rId1"/></sheets>
</workbook>''',
  );
  addStr(
    'xl/_rels/workbook.xml.rels',
    '''<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
</Relationships>''',
  );

  final sstItems = sharedStrings
      .map((s) => '<si><t>${s.replaceAll('&', '&amp;').replaceAll('<', '&lt;')}</t></si>')
      .join();
  addStr(
    'xl/sharedStrings.xml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="${sharedStrings.length}" uniqueCount="${sharedStrings.length}">$sstItems</sst>''',
  );

  if (stylesXml != null) {
    addStr('xl/styles.xml', stylesXml);
  }
  addStr('xl/worksheets/sheet1.xml', sheetXml);

  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  test('parses WeChat style .xlsx with metadata header, sharedStrings and Excel serial dates', () {
    final sst = <String>[
      '微信支付账单明细',
      '交易时间',
      '交易类型',
      '交易对方',
      '商品',
      '收/支',
      '金额(元)',
      '交易单号',
      '商户消费',
      '瑞幸咖啡',
      '生椰拿铁',
      '支出',
      '¥18.50',
      '420000202612240001',
      '转账',
      '家人',
      '买菜报销',
      '收入',
      '¥120.00',
      '420000202612240002',
    ];
    // 46380.5 = 2026-12-24 12:00:00 (Excel 1900 serial date)
    const stylesXml = '''<?xml version="1.0" encoding="UTF-8"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <cellXfs count="2">
    <xf numFmtId="0"/>
    <xf numFmtId="22"/>
  </cellXfs>
</styleSheet>''';
    const sheetXml = '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetData>
    <row r="1"><c r="A1" t="s"><v>0</v></c></row>
    <row r="3">
      <c r="A3" t="s"><v>1</v></c>
      <c r="B3" t="s"><v>2</v></c>
      <c r="C3" t="s"><v>3</v></c>
      <c r="D3" t="s"><v>4</v></c>
      <c r="E3" t="s"><v>5</v></c>
      <c r="F3" t="s"><v>6</v></c>
      <c r="G3" t="s"><v>7</v></c>
    </row>
    <row r="4">
      <c r="A4" s="1"><v>46380.5</v></c>
      <c r="B4" t="s"><v>8</v></c>
      <c r="C4" t="s"><v>9</v></c>
      <c r="D4" t="s"><v>10</v></c>
      <c r="E4" t="s"><v>11</v></c>
      <c r="F4" t="s"><v>12</v></c>
      <c r="G4" t="s"><v>13</v></c>
    </row>
    <row r="5">
      <c r="A5" t="inlineStr"><is><t>2026-12-24 18:30:00</t></is></c>
      <c r="B5" t="s"><v>14</v></c>
      <c r="C5" t="s"><v>15</v></c>
      <c r="D5" t="s"><v>16</v></c>
      <c r="E5" t="s"><v>17</v></c>
      <c r="F5" t="s"><v>18</v></c>
      <c r="G5" t="s"><v>19</v></c>
    </row>
  </sheetData>
</worksheet>''';

    final xlsxBytes = _buildMinimalXlsx(
      sharedStrings: sst,
      sheetXml: sheetXml,
      stylesXml: stylesXml,
    );
    final parsed = parseBillXlsxBytes(xlsxBytes);
    expect(parsed.sheetName, '微信支付账单明细');
    expect(parsed.rowCount, 2);

    final preview = buildBillImportPreview(parsed.csv);
    expect(preview.canImport, isTrue);
    expect(preview.source, BillSource.wechat);
    expect(preview.validRows, 2);
    expect(preview.expenseTotal, closeTo(18.5, 0.001));
    expect(preview.incomeTotal, closeTo(120.0, 0.001));
    expect(preview.previewRows.first.date, '2026-12-24');
  });

  test('extracts .xlsx from .zip bundle and prioritizes xlsx over txt', () {
    final xlsxBytes = _buildMinimalXlsx(
      sharedStrings: ['日期', '金额', '备注'],
      sheetXml: '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetData>
    <row r="1">
      <c r="A1" t="s"><v>0</v></c>
      <c r="B1" t="s"><v>1</v></c>
      <c r="C1" t="s"><v>2</v></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t>2026-12-20</t></is></c>
      <c r="B2"><v>-45.8</v></c>
      <c r="C2" t="inlineStr"><is><t>超市采购</t></is></c>
    </row>
  </sheetData>
</worksheet>''',
      sheetName: '账单',
    );
    final zip = Archive()
      ..addFile(ArchiveFile('readme.txt', 4, utf8.encode('note')))
      ..addFile(ArchiveFile('微信支付账单(2026).xlsx', xlsxBytes.length, xlsxBytes));
    final zipBytes = Uint8List.fromList(ZipEncoder().encode(zip));

    final extracted = extractBillFromZipBytes(zipBytes);
    expect(extracted.fileName, '微信支付账单(2026).xlsx');
    final parsed = parseBillXlsxBytes(extracted.bytes);
    final preview = buildBillImportPreview(parsed.csv);
    expect(preview.canImport, isTrue);
    expect(preview.validRows, 1);
    expect(preview.expenseTotal, closeTo(45.8, 0.001));
  });

  test('splits 2500-row annual CSV into 800-row batches with headers and offsets', () {
    final buf = StringBuffer('交易时间,金额(元),收/支,备注\n');
    for (var i = 1; i <= 2500; i++) {
      buf.writeln('2026-06-01 10:00:00,12.50,支出,第$i笔');
    }
    final batches = splitImportCsvBatches(buf.toString(), batchSize: 800);
    expect(batches.length, 4);
    expect(batches[0].dataRowCount, 800);
    expect(batches[0].startRowOffset, 0);
    expect(batches[1].dataRowCount, 800);
    expect(batches[1].startRowOffset, 800);
    expect(batches[2].dataRowCount, 800);
    expect(batches[2].startRowOffset, 1600);
    expect(batches[3].dataRowCount, 100);
    expect(batches[3].startRowOffset, 2400);

    // 验证最后一批自带表头且可独立被 preview 解析
    final lastPreview = buildBillImportPreview(batches.last.csv);
    expect(lastPreview.canImport, isTrue);
    expect(lastPreview.validRows, 100);
  });

  test('parses pasted WeChat Excel TSV sample and merges counterparty + product into note', () {
    const sample = '''微信支付账单明细
微信昵称：[雨]
起始时间：[2025-12-31 00:00:00] 终止时间：[2026-12-24 11:22:55]

----------------------微信支付账单明细列表--------------------
交易时间\t交易类型\t交易对方\t商品\t收/支\t金额(元)\t支付方式\t当前状态\t交易单号\t商户单号\t备注
2026-12-24 11:19:00\t商户消费\t美团\t幸云菌·云南鲜菌炒饭(天府五街店)\t支出\t¥16.00\t零钱通\t支付成功\t4500000635202612249999017761\t20261224111850\t/
2026-12-24 07:25:16\t商户消费\t面拳师手作冰糖馒头\t面拳师手作冰糖馒头\t支出\t¥5.00\t零钱通\t支付成功\t4500000235202612247642331301\t7895087901957387\t/
2026-12-23 12:20:16\t商户消费\t谭记面馆\t/\t支出\t¥10.00\t零钱通\t支付成功\t4500000650202612235320851039\t1029635680391797\t/''';

    final preview = buildBillImportPreview(sample);
    expect(preview.canImport, isTrue);
    expect(preview.source, BillSource.wechat);
    expect(preview.validRows, 3);
    expect(preview.expenseTotal, closeTo(31.0, 0.001));
    expect(preview.previewRows[0].note, '美团 · 幸云菌·云南鲜菌炒饭(天府五街店)');
    expect(preview.previewRows[1].note, '面拳师手作冰糖馒头');
    expect(preview.previewRows[2].note, '谭记面馆');
    expect(preview.importCsv, contains('美团 · 幸云菌·云南鲜菌炒饭(天府五街店)'));
  });
}
