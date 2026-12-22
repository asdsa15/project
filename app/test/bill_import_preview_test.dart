// v2.0 账单导入预览纯函数测试：来源识别、RFC4180、日期/金额/方向归一、异常行、去重说明。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/bill_import_preview.dart';

void main() {
  group('CSV 解析与编码', () {
    test('引号内逗号/换行与双引号还原，BOM 剥离', () {
      const csv = '\uFEFFdate,amount,note\r\n2026-12-01,12.5,"午餐,加饮料"\r\n2026-12-02,30,"第一行\n第二行"\r\n2026-12-03,8,"他说""好"""';
      final records = parseCsvRecords(csv);
      expect(records, hasLength(4));
      expect(records[1][2], '午餐,加饮料');
      expect(records[2][2], '第一行\n第二行');
      expect(records[3][2], '他说"好"');
      expect(encodeCsvField('a,b'), '"a,b"');
      expect(encodeCsvField('a"b'), '"a""b"');
      final re = parseCsvRecords(encodeCsvRecords(records));
      expect(re, records);
    });

    test('日期归一：纯日期/无时区北京时间/带时区', () {
      expect(normalizeImportDate('2026-12-01'), '2026-12-01');
      expect(normalizeImportDate('2026/1/2'), '2026-01-02');
      expect(normalizeImportDate('20261203'), '2026-12-03');
      expect(normalizeImportDate('2026-12-01 12:00:00'), '2026-12-01T04:00:00.000Z');
      expect(normalizeImportDate('2026-12-01T12:00:00+08:00'), '2026-12-01T04:00:00.000Z');
      expect(normalizeImportDate('2026-02-30'), isNull);
      expect(normalizeImportDate('not-a-date'), isNull);
      expect(normalizeImportDate(''), isNull);
    });

    test('场景词 → 支付事件类型', () {
      expect(parseImportKind('退款'), 'refund');
      expect(parseImportKind('零钱通转入'), 'internal_move');
      expect(parseImportKind('微信红包'), 'red_packet');
      expect(parseImportKind('免密支付'), 'auto_debit');
      expect(parseImportKind('转账'), 'transfer');
      expect(parseImportKind('商户消费'), 'payment');
      expect(parseImportKind(''), 'payment');
    });
  });

  group('来源识别与预览', () {
    test('微信账单：跳过开头说明行，统计有效/异常/收支合计（不计收支不进合计）', () {
      const csv = '''微信支付账单明细,,,,,,,,
微信昵称：[测试],,,,,,,,
交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
2026-12-01 12:00:00,商户消费,某餐厅,午餐,支出,¥25.00,零钱,支付成功,4200001,1001,/
2026-12-02 09:00:00,转账,张三,转账,收入,100.00,零钱,已收钱,4200002,1002,/
2026-12-03 09:00:00,零钱通,零钱通,转入零钱通,不计收支,50.00,零钱,支付成功,4200003,1003,/
2026-12-04 09:00:00,商户消费,便利店,,支出,0,零钱,支付成功,4200004,1004,/
bad-date,商户消费,便利店,,支出,12.00,零钱,支付成功,4200005,1005,/
2026-12-05 09:00:00,商户消费,便利店,,支出,abc,零钱,支付成功,4200006,1006,/''';
      final preview = buildBillImportPreview(csv);
      expect(preview.source, BillSource.wechat);
      expect(preview.sourceLabel, '微信支付');
      expect(preview.headerOk, isTrue);
      expect(preview.fatal, isNull);
      expect(preview.canImport, isTrue);
      expect(preview.dataRows, 6);
      expect(preview.validRows, 3);
      expect(preview.errorRows, 3);
      expect(preview.expenseTotal, 25.0);
      expect(preview.incomeTotal, 100.0);
      expect(preview.previewRows, hasLength(3));
      expect(preview.previewRows[2].neutral, isTrue);
      expect(preview.previewRows[2].typeLabel, '不计收支');
      expect(preview.errors.map((e) => e.row).toList(), containsAll(<int>[7, 8, 9]));
      expect(preview.errors.any((e) => e.message.contains('金额不能为零')), isTrue);
      expect(preview.errors.any((e) => e.message.contains('日期格式不正确')), isTrue);
      expect(preview.errors.any((e) => e.message.contains('金额格式不正确')), isTrue);
      // importCsv 从真正表头开始，去掉前置说明行。
      expect(preview.importCsv.startsWith('交易时间,'), isTrue);
      expect(preview.importCsv.contains('微信支付账单明细'), isFalse);
      expect(preview.duplicateNote, contains('去重'));
    });

    test('支付宝/银行/通用来源识别与重复单号提示', () {
      const alipay = '''支付宝交易记录明细查询
账号:[test]
交易号,商户订单号,交易创建时间,交易对方,商品名称,金额（元）,收/支,交易状态
202612011200001,1001,2026-12-01 12:00:00,某店,午餐,25.00,支出,交易成功''';
      final ap = buildBillImportPreview(alipay);
      expect(ap.source, BillSource.alipay);
      expect(ap.validRows, 1);
      expect(ap.expenseTotal, 25);

      const bank = '''记账日期,摘要,借方金额,贷方金额,余额
2026-12-01,工资,,10000.00,10000.00''';
      final bp = buildBillImportPreview(bank);
      expect(bp.source, BillSource.bank);

      const generic = '''date,amount,type,category,note,serial
2026-12-01,20,支出,餐饮,午饭,S1
2026-12-02,30,expense,交通,地铁,S1''';
      final gp = buildBillImportPreview(generic);
      expect(gp.source, BillSource.generic);
      expect(gp.validRows, 2);
      expect(gp.hasDuplicateSerial, isTrue);
      expect(gp.duplicateNote, contains('1 条单号重复'));
      expect(gp.expenseTotal, 50);
    });

    test('预览限制前 N 条与 fatal 错误', () {
      final rows = <String>[
        'date,amount,type',
        for (var i = 1; i <= 15; i++) '2026-12-${i.toString().padLeft(2, '0')},$i,支出',
      ].join('\n');
      final preview = buildBillImportPreview(rows, previewLimit: 10);
      expect(preview.validRows, 15);
      expect(preview.previewRows, hasLength(10));
      expect(buildBillImportPreview('   ').fatal, 'CSV 内容为空');
      expect(buildBillImportPreview('foo,bar\n1,2').fatal, contains('表头'));
      expect(buildBillImportPreview('date,amount\n2026-12-01,abc').canImport, isFalse);
    });
  });
}
