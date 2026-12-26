/// LifeOS §2.2 客户端发送前数据边界检查（设备端第一道防线）。
///
/// 规则与服务端 `ai-boundary.ts` 保持一致：
///  - 健康/用药/病历/体检、证件、含敏感字段的保单与证件号码：发送前在设备端直接拦截，不上传云端；
///  - 识图入口禁止上传 `medication` / `certificate` 类型原图至云端；
///  - 快递短信在送入模型前剥离取件码/取件凭证与手机号。
library;

class AiBoundaryCheckResult {
  const AiBoundaryCheckResult({
    required this.allowed,
    this.reasonCode,
    this.reason,
    this.matchedCategories = const <String>[],
  });

  final bool allowed;
  bool get blocked => !allowed;
  final String? reasonCode;
  final String? reason;
  final List<String> matchedCategories;
}

const Set<String> kForbiddenCloudRecognizeKinds = <String>{
  'medication',
  'certificate',
};

final RegExp _kHealthRe = RegExp(
  r'(病历|处方|用药记录|服药记录|药盒|药品|处方药|非处方药|医嘱|体检报告|化验单|检验报告|血常规|肝功能|肾功能|心电图|核磁共振|CT报告|B超|病理报告|住院记录|出院小结|手术记录|就诊记录|门诊病历|诊断结果|诊断书|确诊|过敏史|医保卡|医保号|血压|血糖|血脂|尿酸|心率|阿莫西林|布洛芬|头孢|胰岛素|降压药|降糖药|二甲双胍|奥美拉唑|吃药|服药|复诊|挂号单|抑郁症|焦虑症|肿瘤|癌症|慢性病|高血压|糖尿病|冠心病)',
  caseSensitive: false,
);

final RegExp _kCertificateRe = RegExp(
  r'(居民身份证|身份证号|身份证件|身份证正面|身份证反面|护照号|中国护照|普通护照|机动车驾驶证|驾驶证号|驾照号|行驶证|户口本|户口簿|结婚证|离婚证|出生医学证明|出生证明|不动产权证|房产证号|社保卡号|社会保障卡|港澳通行证|台湾通行证|签证号|银行卡号|信用卡号|借记卡号|安全码|CVV|准考证号|考生号|营业执照号|统一社会信用代码)',
  caseSensitive: false,
);

final RegExp _kPolicyRe = RegExp(
  r'(保单号|电子保单|保险单号|保险合同|理赔单|理赔记录|交强险保单|商业险保单|重疾险|医疗险|意外险|寿险|投保人|被保险人|受益人|保险金额|保额|承保公司|免赔额|退保现金价值)',
  caseSensitive: false,
);

final RegExp _kCnIdCardRe = RegExp(
  r'(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)',
);

final RegExp _kBankCardRe = RegExp(
  r'(?<!\d)(?:62\d{14,17}|4\d{15}|5[1-5]\d{14})(?!\d)',
);

final RegExp _kPickupCodeRe = RegExp(
  r'(?:取件码|提货码|取货码|凭码|取件凭证|验证码)\s*[:：为是]?\s*[A-Za-z0-9-]{3,16}',
  caseSensitive: false,
);

final RegExp _kPhoneRe = RegExp(r'(?<!\d)1[3-9]\d{9}(?!\d)');

/// 设备端发送前文本检查：拦截健康、证件、敏感保单与证件/银行卡号。
AiBoundaryCheckResult checkClientOutboundBoundary(String text) {
  final s = text.trim();
  if (s.isEmpty) {
    return const AiBoundaryCheckResult(allowed: true);
  }
  final matched = <String>[];
  if (_kHealthRe.hasMatch(s)) matched.add('health');
  if (_kCertificateRe.hasMatch(s)) matched.add('certificate');
  if (_kPolicyRe.hasMatch(s)) matched.add('policy');
  if (_kCnIdCardRe.hasMatch(s) || _kBankCardRe.hasMatch(s)) matched.add('pii_id');

  if (matched.isEmpty) {
    return const AiBoundaryCheckResult(allowed: true);
  }
  const labels = <String, String>{
    'health': '健康/用药信息',
    'certificate': '证件信息',
    'policy': '敏感保单信息',
    'pii_id': '证件/银行卡号码',
  };
  final labelText = matched.map((e) => labels[e] ?? e).join('、');
  return AiBoundaryCheckResult(
    allowed: false,
    reasonCode: 'client_boundary_blocked_${matched.first}',
    reason: '检测到受限内容（$labelText），已在设备端拦截，不会发往云端模型。请改用本地手动录入。',
    matchedCategories: matched,
  );
}

/// 判断识图类型是否允许上传云端（药品与证件在设备端直接关闭云端识图）。
bool isRecognizeKindAllowedForCloud(String kind) {
  return !kForbiddenCloudRecognizeKinds.contains(kind.trim().toLowerCase());
}

/// 快递短信发送前在设备端剥离取件凭证与手机号。
String scrubClientPickupCredentials(String text) {
  return text
      .replaceAll(_kPickupCodeRe, '[取件凭证已本地保留]')
      .replaceAll(_kPhoneRe, '[手机号已脱敏]');
}
