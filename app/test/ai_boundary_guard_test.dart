import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/ai_boundary_guard.dart';

void main() {
  group('AI 客户端发送前数据边界检查 (§2.2)', () {
    test('拦截健康、用药、证件、敏感保单与证件号', () {
      expect(checkClientOutboundBoundary('帮我看一下这份体检报告血压 150').blocked, isTrue);
      expect(checkClientOutboundBoundary('阿莫西林胶囊每次吃两粒').blocked, isTrue);
      expect(
        checkClientOutboundBoundary('我的居民身份证号是 110101199001011234').blocked,
        isTrue,
      );
      expect(
        checkClientOutboundBoundary('交强险保单号 8812345678 投保人张三').blocked,
        isTrue,
      );
    });

    test('放行正常日常消费、待办与买菜问题', () {
      expect(checkClientOutboundBoundary('本月买菜花了多少？').allowed, isTrue);
      expect(checkClientOutboundBoundary('帮我把西红柿和鸡蛋加入购物清单').allowed, isTrue);
    });

    test('设备端关闭药品与证件云端识图', () {
      expect(isRecognizeKindAllowedForCloud('medication'), isFalse);
      expect(isRecognizeKindAllowedForCloud('certificate'), isFalse);
      expect(isRecognizeKindAllowedForCloud('receipt'), isTrue);
      expect(isRecognizeKindAllowedForCloud('pantry'), isTrue);
    });

    test('快递短信剥离取件凭证与手机号', () {
      final cleaned = scrubClientPickupCredentials(
        '顺丰快递已到菜鸟驿站，取件码 3-2-1008，联系 13800138000',
      );
      expect(cleaned.contains('3-2-1008'), isFalse);
      expect(cleaned.contains('13800138000'), isFalse);
      expect(cleaned.contains('[取件凭证已本地保留]'), isTrue);
    });

    test('取件密码、取货号与“取件码为：”等变体同样剥离', () {
      for (final text in <String>[
        '菜鸟驿站取件密码：A1-9527，到了告诉我',
        '快递柜取货号: 883311',
        '请凭 取件码为：66-2-1708 到东门取件',
        '提货号为 X123456',
        '取件码是 9-3-2077',
        '取货码叫B2048',
      ]) {
        final cleaned = scrubClientPickupCredentials(text);
        expect(cleaned, contains('[取件凭证已本地保留]'), reason: text);
        expect(
          RegExp(r'A1-9527|883311|66-2-1708|X123456|9-3-2077|B2048')
              .hasMatch(cleaned),
          isFalse,
          reason: '$text => $cleaned',
        );
      }
    });
  });
}
