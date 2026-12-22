// LifeOS v1.6 敏感证件/保单客户端服务。
//
// 风格与 lib/services/payment_inbox_service.dart / api_client.dart 对齐：
//  - 依赖注入 http.Client 便于测试；baseUrl + X-API-Key 来自 AppState（设置页保存的连接）；
//  - 抽象 [SensitiveDocsApi] 供页面与测试替换为 fake；
//  - 错误统一抛 [SensitiveDocsApiException]，message 可直接展示，不回显密钥/请求头/明文；
//  - 列表只解析脱敏字段（*_masked / has_*），服务端没有明文字段可解析；
//  - 明文只在 reveal 后由页面短暂持有，30 秒自动清除（见 sensitive_docs_page.dart）。
//
// 注意：pubspec 未引入 local_auth，系统生物识别/设备凭证尚未接入；查看明文前使用页面内二次确认。

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;

/// 与服务端 SENSITIVE_DOC_TYPES 对齐。
const List<String> kSensitiveDocTypes = ['id_card', 'passport', 'insurance_policy', 'other'];

/// 到期提醒可选天数（默认 30）。
const List<int> kSensitiveDocRemindDays = [30, 60, 90];

/// 明文查看后自动隐藏秒数（与服务端 auto_hide_seconds 一致）。
const int kSensitiveDocAutoHideSeconds = 30;

/// 页面内二次确认文案（未接系统生物识别时使用）。
const String kSensitiveDocRevealConfirmText = '我确认在私密环境查看';

/// 未接系统生物识别的如实说明（页面固定展示）。
const String kSensitiveDocBiometricNotice = '系统生物识别尚未接入：查看明文前需在本页完成二次确认，确认后仍会留下访问审计。';

String sensitiveDocTypeLabel(dynamic type) {
  switch (type?.toString().trim()) {
    case 'id_card':
      return '身份证';
    case 'passport':
      return '护照';
    case 'insurance_policy':
      return '保险保单';
    case 'other':
    default:
      return '其他证件';
  }
}

String sensitiveDocExpiryLabel(String status, int? days) {
  switch (status) {
    case 'expired':
      return days == null ? '已过期' : '已过期 ${days.abs()} 天';
    case 'expiring':
      return days == null ? '即将到期' : (days == 0 ? '今天到期' : '$days 天后到期');
    case 'ok':
      return days == null ? '有效' : '还有 $days 天';
    case 'none':
    default:
      return '未设置到期日';
  }
}

String sensitiveDocAuditActionLabel(dynamic action) {
  switch (action?.toString().trim()) {
    case 'reveal':
      return '查看明文';
    default:
      return action?.toString().trim().isEmpty ?? true ? '未知操作' : action.toString().trim();
  }
}

String _str(dynamic v) => v == null ? '' : v.toString().trim();
String? _nullableStr(dynamic v) {
  final s = _str(v);
  return s.isEmpty ? null : s;
}

bool _bool(dynamic v) => v == true || v == 1 || v == '1' || v == 'true';
int? _intOrNull(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

/// 附件仅元数据（文件名/mime/大小/本机引用）；不含第三方 URL。
class SensitiveAttachment {
  const SensitiveAttachment({required this.name, this.mime = '', this.size = 0, this.localRef = ''});

  final String name;
  final String mime;
  final int size;
  final String localRef;

  static SensitiveAttachment? tryFromJson(dynamic raw) {
    if (raw is! Map) return null;
    final name = _str(raw['name']);
    if (name.isEmpty) return null;
    return SensitiveAttachment(
      name: name,
      mime: _str(raw['mime']),
      size: _intOrNull(raw['size']) ?? 0,
      localRef: _str(raw['local_ref']),
    );
  }
}

/// 单条证件/保单的脱敏视图。字段全部做宽松解析，缺 id 时 [tryFromJson] 返回 null。
class SensitiveDocItem {
  const SensitiveDocItem({
    required this.id,
    required this.title,
    required this.docType,
    this.docNoMasked = '',
    this.hasDocNo = false,
    this.policyNoMasked = '',
    this.hasPolicyNo = false,
    this.hasNote = false,
    this.holder = '',
    this.issuer = '',
    this.issuedAt,
    this.expiryDate,
    this.attachments = const [],
    this.remindDays = 30,
    this.expiryStatus = 'none',
    this.daysToExpiry,
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;
  final String title;
  final String docType;
  final String docNoMasked;
  final bool hasDocNo;
  final String policyNoMasked;
  final bool hasPolicyNo;
  final bool hasNote;
  final String holder;
  final String issuer;
  final String? issuedAt;
  final String? expiryDate;
  final List<SensitiveAttachment> attachments;
  final int remindDays;

  /// none / ok / expiring / expired
  final String expiryStatus;
  final int? daysToExpiry;
  final String createdAt;
  final String updatedAt;

  bool get isExpired => expiryStatus == 'expired';
  bool get isExpiring => expiryStatus == 'expiring';
  bool get isUrgent => isExpired || isExpiring;
  String get typeLabel => sensitiveDocTypeLabel(docType);
  String get expiryLabel => sensitiveDocExpiryLabel(expiryStatus, daysToExpiry);
  String get maskedDocNo => docNoMasked.isEmpty ? (hasDocNo ? '已加密保存' : '未填写') : docNoMasked;
  String get maskedPolicyNo => policyNoMasked.isEmpty ? (hasPolicyNo ? '已加密保存' : '未填写') : policyNoMasked;

  static SensitiveDocItem? tryFromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = _str(raw['id']);
    if (id.isEmpty) return null;
    final attsRaw = raw['attachments'];
    final atts = <SensitiveAttachment>[];
    if (attsRaw is List) {
      for (final a in attsRaw) {
        final parsed = SensitiveAttachment.tryFromJson(a);
        if (parsed != null) atts.add(parsed);
      }
    }
    return SensitiveDocItem(
      id: id,
      title: _str(raw['title']).isEmpty ? '未命名证件' : _str(raw['title']),
      docType: kSensitiveDocTypes.contains(_str(raw['doc_type'])) ? _str(raw['doc_type']) : 'other',
      docNoMasked: _str(raw['doc_no_masked']),
      hasDocNo: _bool(raw['has_doc_no']),
      policyNoMasked: _str(raw['policy_no_masked']),
      hasPolicyNo: _bool(raw['has_policy_no']),
      hasNote: _bool(raw['has_note']),
      holder: _str(raw['holder']),
      issuer: _str(raw['issuer']),
      issuedAt: _nullableStr(raw['issued_at']),
      expiryDate: _nullableStr(raw['expiry_date']),
      attachments: atts,
      remindDays: _intOrNull(raw['remind_days']) ?? 30,
      expiryStatus: _str(raw['expiry_status']).isEmpty ? 'none' : _str(raw['expiry_status']),
      daysToExpiry: _intOrNull(raw['days_to_expiry']),
      createdAt: _str(raw['created_at']),
      updatedAt: _str(raw['updated_at']),
    );
  }

  factory SensitiveDocItem.fromJson(Map<String, dynamic> json) => tryFromJson(json) ?? const SensitiveDocItem(id: '', title: '未命名证件', docType: 'other');
}

/// 解析 `{items:[...]}` 或直接数组；非法条目跳过，不抛异常。
List<SensitiveDocItem> parseSensitiveDocsResponse(dynamic decoded) {
  final List<dynamic> raw;
  if (decoded is Map) {
    final items = decoded['items'] ?? decoded['docs'];
    raw = items is List ? items : const [];
  } else if (decoded is List) {
    raw = decoded;
  } else {
    raw = const [];
  }
  final out = <SensitiveDocItem>[];
  for (final e in raw) {
    final item = SensitiveDocItem.tryFromJson(e);
    if (item != null) out.add(item);
  }
  return out;
}

/// reveal 返回的单条明文。只在内存里短暂存在，由页面 30 秒后自动清除。
class SensitiveDocReveal {
  const SensitiveDocReveal({
    required this.id,
    required this.docNo,
    this.policyNo,
    this.note,
    this.revealedAt = '',
    this.autoHideSeconds = kSensitiveDocAutoHideSeconds,
    this.auditId = '',
  });

  final String id;
  final String docNo;
  final String? policyNo;
  final String? note;
  final String revealedAt;
  final int autoHideSeconds;
  final String auditId;

  static SensitiveDocReveal? tryFromJson(dynamic raw) {
    if (raw is! Map) return null;
    final r = raw['reveal'] is Map ? raw['reveal'] as Map : raw;
    final id = _str(r['id']);
    if (id.isEmpty) return null;
    return SensitiveDocReveal(
      id: id,
      docNo: r['doc_no'] == null ? '' : r['doc_no'].toString(),
      policyNo: r['policy_no']?.toString(),
      note: r['note']?.toString(),
      revealedAt: _str(r['revealed_at']),
      autoHideSeconds: _intOrNull(r['auto_hide_seconds']) ?? kSensitiveDocAutoHideSeconds,
      auditId: _str(r['audit_id']),
    );
  }
}

/// 审计条目（仅动作元数据，不含明文）。
class SensitiveDocAuditItem {
  const SensitiveDocAuditItem({required this.id, required this.actorId, required this.actorName, required this.action, required this.purpose, required this.at});
  final String id;
  final String actorId;
  final String actorName;
  final String action;
  final String purpose;
  final String at;

  String get actionLabel => sensitiveDocAuditActionLabel(action);

  static SensitiveDocAuditItem? tryFromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = _str(raw['id']);
    if (id.isEmpty) return null;
    return SensitiveDocAuditItem(
      id: id,
      actorId: _str(raw['actor_id']),
      actorName: _str(raw['actor_name']),
      action: _str(raw['action']),
      purpose: _str(raw['purpose']),
      at: _str(raw['at']),
    );
  }
}

List<SensitiveDocAuditItem> parseSensitiveDocAuditResponse(dynamic decoded) {
  final List<dynamic> raw;
  if (decoded is Map && decoded['items'] is List) {
    raw = decoded['items'] as List;
  } else if (decoded is List) {
    raw = decoded;
  } else {
    raw = const [];
  }
  final out = <SensitiveDocAuditItem>[];
  for (final e in raw) {
    final item = SensitiveDocAuditItem.tryFromJson(e);
    if (item != null) out.add(item);
  }
  return out;
}

/// 服务端加密可用状态（GET /api/sensitive-docs/status）。
class SensitiveVaultStatus {
  const SensitiveVaultStatus({required this.available, this.keyId});
  final bool available;
  final String? keyId;

  static SensitiveVaultStatus fromJson(dynamic decoded) {
    if (decoded is Map && decoded['vault'] is Map) {
      final v = decoded['vault'] as Map;
      return SensitiveVaultStatus(available: _bool(v['available']), keyId: _nullableStr(v['key_id']));
    }
    return const SensitiveVaultStatus(available: false);
  }
}

/// 新建/编辑表单数据。编辑时留空的敏感字段不会提交（服务端保持原值），因此无法通过留空清除。
class SensitiveDocDraft {
  const SensitiveDocDraft({
    this.title = '',
    this.docType = 'id_card',
    this.docNo = '',
    this.policyNo = '',
    this.holder = '',
    this.issuer = '',
    this.issuedAt = '',
    this.expiryDate = '',
    this.note = '',
    this.remindDays = 30,
  });

  final String title;
  final String docType;
  final String docNo;
  final String policyNo;
  final String holder;
  final String issuer;
  final String issuedAt;
  final String expiryDate;
  final String note;
  final int remindDays;

  SensitiveDocDraft copyWith({
    String? title,
    String? docType,
    String? docNo,
    String? policyNo,
    String? holder,
    String? issuer,
    String? issuedAt,
    String? expiryDate,
    String? note,
    int? remindDays,
  }) =>
      SensitiveDocDraft(
        title: title ?? this.title,
        docType: docType ?? this.docType,
        docNo: docNo ?? this.docNo,
        policyNo: policyNo ?? this.policyNo,
        holder: holder ?? this.holder,
        issuer: issuer ?? this.issuer,
        issuedAt: issuedAt ?? this.issuedAt,
        expiryDate: expiryDate ?? this.expiryDate,
        note: note ?? this.note,
        remindDays: remindDays ?? this.remindDays,
      );

  /// [isCreate] 为 true 时 doc_no 必须由调用方校验非空；为空则不发送该键。
  Map<String, dynamic> toJson({required bool isCreate}) {
    final body = <String, dynamic>{
      'title': title.trim(),
      'doc_type': docType,
      'holder': holder.trim(),
      'issuer': issuer.trim(),
      'issued_at': issuedAt.trim().isEmpty ? null : issuedAt.trim(),
      'expiry_date': expiryDate.trim().isEmpty ? null : expiryDate.trim(),
      'remind_days': remindDays,
    };
    if (docNo.trim().isNotEmpty) body['doc_no'] = docNo.trim();
    if (policyNo.trim().isNotEmpty) body['policy_no'] = policyNo.trim();
    if (note.trim().isNotEmpty) body['note'] = note.trim();
    return body;
  }
}

bool _isValidDate(String s) {
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s)) return false;
  final y = int.parse(s.substring(0, 4));
  final m = int.parse(s.substring(5, 7));
  final d = int.parse(s.substring(8, 10));
  if (y < 1900 || y > 2200) return false;
  final dt = DateTime.utc(y, m, d);
  return dt.year == y && dt.month == m && dt.day == d;
}

/// 表单校验：返回 字段名 → 错误文案；空 Map 表示通过。与服务端校验规则保持一致。
Map<String, String> validateSensitiveDocDraft(SensitiveDocDraft d, {required bool isCreate}) {
  final errors = <String, String>{};
  final title = d.title.trim();
  if (title.isEmpty) {
    errors['title'] = '请填写标题';
  } else if (title.length > 100) {
    errors['title'] = '标题不能超过 100 字';
  }
  if (!kSensitiveDocTypes.contains(d.docType)) {
    errors['docType'] = '证件类型无效';
  }
  final docNo = d.docNo.trim();
  if (isCreate && docNo.isEmpty) {
    errors['docNo'] = '请填写证件号/保单号';
  } else if (docNo.length > 80) {
    errors['docNo'] = '证件号不能超过 80 个字符';
  }
  if (d.policyNo.trim().length > 80) errors['policyNo'] = '保单号不能超过 80 个字符';
  if (d.holder.trim().length > 100) errors['holder'] = '持有人不能超过 100 字';
  if (d.issuer.trim().length > 120) errors['issuer'] = '签发机构不能超过 120 字';
  if (d.note.trim().length > 5000) errors['note'] = '安全备注不能超过 5000 字';
  if (!kSensitiveDocRemindDays.contains(d.remindDays)) errors['remindDays'] = '提醒天数只能是 30 / 60 / 90';
  final issued = d.issuedAt.trim();
  final expiry = d.expiryDate.trim();
  if (issued.isNotEmpty && !_isValidDate(issued)) errors['issuedAt'] = '签发日期格式应为 YYYY-MM-DD 且日期有效';
  if (expiry.isNotEmpty && !_isValidDate(expiry)) errors['expiryDate'] = '到期日期格式应为 YYYY-MM-DD 且日期有效';
  if (!errors.containsKey('issuedAt') && !errors.containsKey('expiryDate') && issued.isNotEmpty && expiry.isNotEmpty && expiry.compareTo(issued) < 0) {
    errors['expiryDate'] = '到期日期不能早于签发日期';
  }
  return errors;
}

/// 错误类型：message 永远是可展示文案，不携带请求头/密钥/明文。
class SensitiveDocsApiException implements Exception {
  SensitiveDocsApiException(this.statusCode, this.message, {this.code});
  final int statusCode;
  final String message;
  final String? code;

  bool get isVaultUnavailable => statusCode == 503;

  @override
  String toString() => message;
}

/// 页面依赖的抽象接口，测试可注入 fake（无需真实 API）。
abstract class SensitiveDocsApi {
  Future<SensitiveVaultStatus> getStatus();
  Future<List<SensitiveDocItem>> listDocs({String? docType, String? query});
  Future<SensitiveDocItem> createDoc(SensitiveDocDraft draft);
  Future<SensitiveDocItem> updateDoc(String id, SensitiveDocDraft draft);
  Future<void> deleteDoc(String id);
  Future<SensitiveDocReveal> revealDoc(String id, {String purpose = '本人在私密环境查看'});
  Future<List<SensitiveDocAuditItem>> listAudit(String id);
}

/// 证件/保单 API 客户端（复用 AppState 的 serverUrl + apiKey）。
class SensitiveDocsService implements SensitiveDocsApi {
  SensitiveDocsService({
    required String baseUrl,
    required String apiKey,
    http.Client? client,
    this.timeout = const Duration(seconds: 15),
  })  : _baseUrl = baseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
        _apiKey = apiKey.trim(),
        _client = client ?? http.Client();

  final String _baseUrl;
  final String _apiKey;
  final http.Client _client;
  final Duration timeout;

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
  }) async {
    if (_baseUrl.isEmpty) {
      throw SensitiveDocsApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
    }
    var uri = Uri.parse('$_baseUrl$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: {...uri.queryParameters, ...query});
    }
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (_apiKey.isNotEmpty) 'X-API-Key': _apiKey,
    };
    http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await _client.get(uri, headers: headers).timeout(timeout);
          break;
        case 'POST':
          res = await _client.post(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{})).timeout(timeout);
          break;
        case 'PUT':
          res = await _client.put(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{})).timeout(timeout);
          break;
        case 'DELETE':
          res = await _client.delete(uri, headers: headers).timeout(timeout);
          break;
        default:
          throw SensitiveDocsApiException(0, '不支持的请求方式');
      }
    } on TimeoutException {
      throw SensitiveDocsApiException(0, '请求超时，请检查服务器连接后重试');
    } on SocketException {
      throw SensitiveDocsApiException(0, '无法连接服务器，请检查网络后重试');
    } on http.ClientException {
      throw SensitiveDocsApiException(0, '网络请求失败，请检查服务器连接后重试');
    }
    Map<String, dynamic> decoded = const <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        final raw = jsonDecode(utf8.decode(res.bodyBytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (_) {
        // 非 JSON 响应：下面按状态码给出通用错误
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = (decoded['message'] ?? decoded['error'] ?? '').toString().trim();
      final code = decoded['code']?.toString();
      throw SensitiveDocsApiException(res.statusCode, msg.isNotEmpty ? msg : _defaultErrorForStatus(res.statusCode), code: code);
    }
    return decoded;
  }

  String _defaultErrorForStatus(int status) {
    if (status == 401) return '未授权：访问密钥缺失或无效，请在设置中重新连接服务器';
    if (status == 403) return '没有权限执行该操作';
    if (status == 404) return '记录不存在或已被删除';
    if (status == 503) return '服务端未启用证件加密（LIFEOS_VAULT_KEY），该操作不可用';
    if (status >= 500) return '服务器暂时不可用，请稍后重试';
    return '请求失败（HTTP $status）';
  }

  @override
  Future<SensitiveVaultStatus> getStatus() async {
    final res = await _request('GET', '/api/sensitive-docs/status');
    return SensitiveVaultStatus.fromJson(res);
  }

  @override
  Future<List<SensitiveDocItem>> listDocs({String? docType, String? query}) async {
    final q = <String, String>{
      if (docType != null && docType.isNotEmpty) 'doc_type': docType,
      if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
      'limit': '200',
    };
    final res = await _request('GET', '/api/sensitive-docs', query: q);
    return parseSensitiveDocsResponse(res);
  }

  @override
  Future<SensitiveDocItem> createDoc(SensitiveDocDraft draft) async {
    final res = await _request('POST', '/api/sensitive-docs', body: draft.toJson(isCreate: true));
    final doc = SensitiveDocItem.tryFromJson(res['doc']);
    if (doc == null) throw SensitiveDocsApiException(502, '服务器返回的证件数据无法解析');
    return doc;
  }

  @override
  Future<SensitiveDocItem> updateDoc(String id, SensitiveDocDraft draft) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) throw SensitiveDocsApiException(400, '缺少证件记录编号');
    final res = await _request('PUT', '/api/sensitive-docs/${Uri.encodeComponent(cleanId)}', body: draft.toJson(isCreate: false));
    final doc = SensitiveDocItem.tryFromJson(res['doc']);
    if (doc == null) throw SensitiveDocsApiException(502, '服务器返回的证件数据无法解析');
    return doc;
  }

  @override
  Future<void> deleteDoc(String id) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) throw SensitiveDocsApiException(400, '缺少证件记录编号');
    final res = await _request('DELETE', '/api/sensitive-docs/${Uri.encodeComponent(cleanId)}');
    if (res['deleted'] != true) throw SensitiveDocsApiException(502, '删除结果无法确认');
  }

  @override
  Future<SensitiveDocReveal> revealDoc(String id, {String purpose = '本人在私密环境查看'}) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) throw SensitiveDocsApiException(400, '缺少证件记录编号');
    final res = await _request('POST', '/api/sensitive-docs/${Uri.encodeComponent(cleanId)}/reveal', body: {'purpose': purpose});
    final reveal = SensitiveDocReveal.tryFromJson(res);
    if (reveal == null) throw SensitiveDocsApiException(502, '服务器返回的明文数据无法解析');
    return reveal;
  }

  @override
  Future<List<SensitiveDocAuditItem>> listAudit(String id) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) throw SensitiveDocsApiException(400, '缺少证件记录编号');
    final res = await _request('GET', '/api/sensitive-docs/${Uri.encodeComponent(cleanId)}/audit', query: {'limit': '100'});
    return parseSensitiveDocAuditResponse(res);
  }
}
