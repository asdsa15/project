/// LifeOS §2.2 客户端发送前数据边界检查（设备端第一道防线）。
///
/// 规则与服务端 `ai-boundary.ts` 保持一致：
///  - 健康/用药/病历/体检、证件、含敏感字段的保单与证件号码：发送前在设备端直接拦截，不上传云端；
///  - 识图入口禁止上传 `medication` / `certificate` 类型原图至云端；
///  - 图片必须先通过本机 OCR 文本判定，OCR 不可用 / 失败 / 无文字时按「无法判定」拦截；
///  - 快递短信在送入模型前剥离取件码/取件凭证与手机号。
library;

import 'dart:typed_data';

import 'vision_preprocess_service.dart';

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

const Map<String, String> _kBoundaryCategoryLabels = <String, String>{
  'health': '健康/用药信息',
  'certificate': '证件信息',
  'policy': '敏感保单信息',
  'pii_id': '证件/银行卡号码',
};

String _boundaryLabelText(List<String> categories) =>
    categories.map((e) => _kBoundaryCategoryLabels[e] ?? e).join('、');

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
  r'(?:取件码|取件密码|取件凭证|取货码|取货号|取货密码|提货码|提货号|提货密码|凭码|验证码)[\s:：为是叫-]{0,8}[A-Za-z0-9-]{3,16}',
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
  if (_kCnIdCardRe.hasMatch(s) || _kBankCardRe.hasMatch(s))
    matched.add('pii_id');

  if (matched.isEmpty) {
    return const AiBoundaryCheckResult(allowed: true);
  }
  final labelText = _boundaryLabelText(matched);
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

/// 图片送云端模型前的端侧判定（fail-closed）。
///
/// 云端多模态模型只能拿到本机允许上传的图片。本机 OCR 不可用、失败或未识别到
/// 任何文字时，无法确认图片是否含健康/用药、证件或敏感保单内容，因此一律不上传。
/// [ocrText] 为本机 OCR 原文，[kind] 为明确的识图类型（auto 场景传 null 或 'auto'）。
AiBoundaryCheckResult checkClientImageForCloud({
  required String? ocrText,
  String? kind,
  String? localOcrError,
}) {
  final k = (kind ?? '').trim().toLowerCase();
  if (k.isNotEmpty && !isRecognizeKindAllowedForCloud(k)) {
    return const AiBoundaryCheckResult(
      allowed: false,
      reasonCode: 'client_boundary_blocked_recognize_kind',
      reason: '药品/证件图片只在本机处理，不会上传云端模型。请改用「图片取字」在本机查看文字后手动录入。',
      matchedCategories: <String>['medication_or_certificate'],
    );
  }
  final text = (ocrText ?? '').trim();
  if (text.isEmpty) {
    final err = (localOcrError ?? '').trim();
    return AiBoundaryCheckResult(
      allowed: false,
      reasonCode: 'client_boundary_blocked_image_undecidable',
      reason: err.isEmpty
          ? '本机未识别到图片文字，无法确认是否含健康、用药、证件或敏感保单信息。为保护隐私，图片不会上传云端；请换一张更清晰的图片，或用「图片取字」在本机取字后手动录入。'
          : '本机文字识别暂不可用（$err），无法确认图片是否含敏感信息。为保护隐私，图片不会上传云端；请稍后重试，或用「图片取字」在本机取字后手动录入。',
    );
  }
  final textCheck = checkClientOutboundBoundary(text);
  if (textCheck.blocked) {
    return AiBoundaryCheckResult(
      allowed: false,
      reasonCode:
          'client_boundary_blocked_image_${textCheck.matchedCategories.isEmpty ? 'sensitive' : textCheck.matchedCategories.first}',
      reason:
          '图片文字包含受限内容（${_boundaryLabelText(textCheck.matchedCategories)}），已在设备端拦截，不会上传云端模型。请改用「图片取字」在本机查看文字后手动录入。',
      matchedCategories: textCheck.matchedCategories,
    );
  }
  return const AiBoundaryCheckResult(allowed: true);
}

/// 云端模型请求体中不按文本检查的字段：图片/音频二进制、MIME 与密钥等。
/// 说明：服务端返回的资源 URL 只作为引用发送；当前受保护的图片资源本身不承载文字。
const Set<String> kCloudPayloadOpaqueKeys = <String>{
  'image_base64',
  'imageBase64',
  'images_base64',
  'imagesBase64',
  'file_base64',
  'audio_base64',
  'base64',
  'image',
  'images',
  'audio',
  'mime',
  'mime_type',
  'mimeType',
  'url',
  'urls',
  'api_key',
  'apiKey',
};

/// 会携带用户内容送往云端模型（含服务端代调的模型）的接口路径。
///
/// 只覆盖模型/摘要/识图类接口；会话标题保存、模型设置等不调用模型的写入不在此列。
bool isCloudModelOutboundPath(String path) {
  final p = path.split('?').first.trim();
  if (p.isEmpty) return false;
  for (final prefix in const <String>[
    '/api/ai/chat',
    '/api/ai/plan',
    '/api/ai/extract',
    '/api/ai/summarize',
    '/api/reports/',
    '/api/briefings/',
    '/api/recognize-image',
    '/api/transactions/recognize-image',
    '/api/courses/recognize-image',
    '/api/prices/recognize',
    '/api/health/recognize',
    '/api/payment-events/parse-text',
    '/api/admin/diagnostics/ask',
    '/api/summarize',
  ]) {
    if (p.startsWith(prefix)) return true;
  }
  return false;
}

/// 递归检查请求体中所有文本字段，任何受限文本都必须在上传前拦截。
AiBoundaryCheckResult checkClientCloudPayload(dynamic payload) {
  if (payload is String) return checkClientOutboundBoundary(payload);
  if (payload is Map) {
    for (final entry in payload.entries) {
      if (kCloudPayloadOpaqueKeys.contains(entry.key.toString())) continue;
      final r = checkClientCloudPayload(entry.value);
      if (r.blocked) return r;
    }
    return const AiBoundaryCheckResult(allowed: true);
  }
  if (payload is Iterable) {
    for (final item in payload) {
      final r = checkClientCloudPayload(item);
      if (r.blocked) return r;
    }
  }
  return const AiBoundaryCheckResult(allowed: true);
}

/// 递归剥离请求体中文本字段的取件凭证/手机号（不触碰图片等不透明字段）。
dynamic scrubClientCloudPayload(dynamic payload) {
  if (payload is String) return scrubClientPickupCredentials(payload);
  if (payload is Map) {
    final out = <String, dynamic>{};
    payload.forEach((key, value) {
      final k = key.toString();
      out[k] = kCloudPayloadOpaqueKeys.contains(k)
          ? value
          : scrubClientCloudPayload(value);
    });
    return out;
  }
  if (payload is Iterable) {
    return payload.map(scrubClientCloudPayload).toList();
  }
  return payload;
}

/// 用户图片的端侧预检结果：仅当 [allowed] 为 true 时才允许上传云端。
class AiImagePrecheckResult {
  const AiImagePrecheckResult({
    required this.preprocess,
    required this.boundary,
  });

  /// 端侧预处理结果（压缩后字节 + 本机 OCR 原文）；图片无法读取时为 null。
  final VisionPreprocessResult? preprocess;

  /// 内容边界判定结果。
  final AiBoundaryCheckResult boundary;

  bool get allowed => boundary.allowed;
  String? get reason => boundary.reason;
}

/// 用户图片送云端 OCR/视觉模型前的统一端侧预检（fail-closed）。
///
/// 先在本机压缩并做端侧 OCR，再按 [checkClientImageForCloud] 判定：
///  - 明确的药品/证件类型直接拦截；
///  - 本机 OCR 不可用、失败、未识别到文字，或文字命中受限内容时拦截；
///  - 只有判定通过才返回可上传的 [AiImagePrecheckResult.preprocess]。
Future<AiImagePrecheckResult> precheckClientImageForCloud(
  VisionPreprocessService preprocess,
  Uint8List bytes, {
  String? kind,
  String? name,
  String? mimeType,
  String? filePath,
}) async {
  if (!isRecognizeKindAllowedForCloud(kind ?? '')) {
    return AiImagePrecheckResult(
      preprocess: null,
      boundary: checkClientImageForCloud(ocrText: null, kind: kind),
    );
  }
  try {
    final result = await preprocess.processBytes(
      bytes,
      name: name,
      mimeType: mimeType,
      filePath: filePath,
      ocr: true,
    );
    return AiImagePrecheckResult(
      preprocess: result,
      boundary: checkClientImageForCloud(
        ocrText: result.ocrHint,
        kind: kind,
        localOcrError: result.ocrError,
      ),
    );
  } catch (e) {
    final msg = e
        .toString()
        .replaceFirst(RegExp(r'^Exception:\s*'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final brief = msg.length > 80 ? '${msg.substring(0, 80)}…' : msg;
    return AiImagePrecheckResult(
      preprocess: null,
      boundary: AiBoundaryCheckResult(
        allowed: false,
        reasonCode: 'client_boundary_blocked_image_unreadable',
        reason:
            '图片无法在本机完成预处理${brief.isEmpty ? '' : '（$brief）'}，不会上传云端模型。请换一张图片重试，或手动录入。',
        matchedCategories: const <String>['image_unreadable'],
      ),
    );
  }
}
