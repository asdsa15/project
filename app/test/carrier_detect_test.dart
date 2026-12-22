// LifeOS v1.8.1 快递单号 / 取件短信智能识别纯函数单测。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/carrier_detect.dart';

void main() {
  group('kPackageCarriers', () {
    test('包含方案要求的快递公司选项', () {
      expect(
        kPackageCarriers,
        containsAll(<String>['顺丰', '中通', '圆通', '申通', '韵达', '极兔', '京东', '邮政 EMS', '德邦', '菜鸟', '其他']),
      );
      expect(kPackageCarriers.last, '其他');
    });
  });

  group('detectCarrierByTrackingNo 单号前缀/号段识别', () {
    test('字母前缀：SF/JD/JDX/JDVA/YT/JT/ST（含大小写与空白）', () {
      expect(detectCarrierByTrackingNo('SF1234567890123'), '顺丰');
      expect(detectCarrierByTrackingNo('sf 1234 5678 9012'), '顺丰');
      expect(detectCarrierByTrackingNo('JD1234567890'), '京东');
      expect(detectCarrierByTrackingNo('JDX12345678901'), '京东');
      expect(detectCarrierByTrackingNo('JDVA12345678901'), '京东');
      expect(detectCarrierByTrackingNo('YT1234567890123'), '圆通');
      expect(detectCarrierByTrackingNo('yt1234567890'), '圆通');
      expect(detectCarrierByTrackingNo('JT1234567890123'), '极兔');
      expect(detectCarrierByTrackingNo('ST1234567890123'), '申通');
    });

    test('数字号段：75/78/73→中通，77→申通，43/46→韵达，10/11/12/98→邮政 EMS', () {
      expect(detectCarrierByTrackingNo('75123456789012'), '中通');
      expect(detectCarrierByTrackingNo('78123456789012'), '中通');
      expect(detectCarrierByTrackingNo('73123456789012'), '中通');
      expect(detectCarrierByTrackingNo('77123456789012'), '申通');
      expect(detectCarrierByTrackingNo('4312345678901'), '韵达');
      expect(detectCarrierByTrackingNo('4612345678901'), '韵达');
      expect(detectCarrierByTrackingNo('1012345678901'), '邮政 EMS');
      expect(detectCarrierByTrackingNo('1112345678901'), '邮政 EMS');
      expect(detectCarrierByTrackingNo('1212345678901'), '邮政 EMS');
      expect(detectCarrierByTrackingNo('9812345678901'), '邮政 EMS');
    });

    test('无法识别/空输入返回 null', () {
      expect(detectCarrierByTrackingNo(''), isNull);
      expect(detectCarrierByTrackingNo('   '), isNull);
      expect(detectCarrierByTrackingNo('999999999999'), isNull);
      expect(detectCarrierByTrackingNo('AB1234567890'), isNull);
    });
  });

  group('looksLikeTrackingNo', () {
    test('合法单号：已知前缀或 6 位以上数字', () {
      expect(looksLikeTrackingNo('SF1234567890'), isTrue);
      expect(looksLikeTrackingNo('773123456789012'), isTrue);
      expect(looksLikeTrackingNo('1234567890123'), isTrue);
      expect(looksLikeTrackingNo(' SF1234567890 '), isTrue);
    });

    test('非法：过短/过长/纯字母/含中文', () {
      expect(looksLikeTrackingNo('12345'), isFalse);
      expect(looksLikeTrackingNo('ABC123'), isFalse);
      expect(looksLikeTrackingNo('ABCDEFGH'), isFalse);
      expect(looksLikeTrackingNo('中文单号123456'), isFalse);
      expect(looksLikeTrackingNo('1' * 31), isFalse);
      expect(looksLikeTrackingNo(''), isFalse);
    });
  });

  group('detectCarrierFromText', () {
    test('关键词识别（含菜鸟驿站短信中的真实快递公司优先）', () {
      expect(detectCarrierFromText('您的顺丰速运包裹已发出'), '顺丰');
      expect(detectCarrierFromText('【菜鸟驿站】您的申通快递已到站'), '申通');
      expect(detectCarrierFromText('中通快递派送中'), '中通');
      expect(detectCarrierFromText('圆通速递'), '圆通');
      expect(detectCarrierFromText('韵达快递'), '韵达');
      expect(detectCarrierFromText('极兔速递'), '极兔');
      expect(detectCarrierFromText('京东物流配送中'), '京东');
      expect(detectCarrierFromText('中国邮政 EMS 已揽收'), '邮政 EMS');
      expect(detectCarrierFromText('ems 派件'), '邮政 EMS');
      expect(detectCarrierFromText('德邦快递'), '德邦');
      expect(detectCarrierFromText('菜鸟裹裹提醒'), '菜鸟');
      expect(detectCarrierFromText('今天天气不错'), isNull);
      expect(detectCarrierFromText(''), isNull);
    });
  });

  group('parsePickupSms 取件短信解析', () {
    test('菜鸟驿站短信：抽取单号/快递公司/取件码/驿站位置', () {
      const sms = '【菜鸟驿站】您的申通快递773123456789012已到站，请凭取件码8-2-1024到幸福路菜鸟驿站取件。';
      final info = parsePickupSms(sms);
      expect(info.trackingNo, '773123456789012');
      expect(info.carrier, '申通');
      expect(info.pickupCode, '8-2-1024');
      expect(info.pickupStation, '幸福路菜鸟驿站');
      expect(info.hasAny, isTrue);
      expect(info.hasPickup, isTrue);
    });

    test('丰巢取件码：冒号+纯数字码与快递柜位置', () {
      const sms = '【丰巢】您的快递已存入丰巢快递柜，取件码：12345678，请及时取件。';
      final info = parsePickupSms(sms);
      expect(info.pickupCode, '12345678');
      expect(info.pickupStation, contains('丰巢'));
      expect(info.trackingNo, isNull);
      expect(info.hasPickup, isTrue);
    });

    test('顺丰短信：已知前缀单号 + 请到 xx 驿站 + 字母数字取件码', () {
      const sms = '您的顺丰快递 SF1234567890123 已到，请到万达广场驿站取件，取件码：A3-1234';
      final info = parsePickupSms(sms);
      expect(info.trackingNo, 'SF1234567890123');
      expect(info.carrier, '顺丰');
      expect(info.pickupCode, 'A3-1234');
      expect(info.pickupStation, '万达广场驿站');
    });

    test('纯单号文本：只识别单号与快递公司', () {
      final info = parsePickupSms('SF1234567890123');
      expect(info.trackingNo, 'SF1234567890123');
      expect(info.carrier, '顺丰');
      expect(info.pickupCode, isNull);
      expect(info.pickupStation, isNull);
      expect(info.hasPickup, isFalse);
    });

    test('手机号不被当成单号；空文本安全返回', () {
      const sms = '联系收件人 13800138000，取件码 5-2-3001';
      final info = parsePickupSms(sms);
      expect(info.trackingNo, isNull);
      expect(info.pickupCode, '5-2-3001');
      expect(parsePickupSms('').hasAny, isFalse);
      expect(parsePickupSms('   ').hasAny, isFalse);
    });

    test('凭码/6-8 位取件码兜底', () {
      final info = parsePickupSms('【兔喜生活】快件已到兔喜快递柜，凭码 654321 取件');
      expect(info.pickupCode, '654321');
      expect(info.pickupStation, contains('快递柜'));
    });
  });
}
