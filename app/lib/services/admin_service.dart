// LifeOS v1.8.1 §2.4 管理员控制台 API 客户端。
//
// 端点（与 server/src/routes/admin.ts / app.ts 对齐，管理员专属，非管理员 403）：
//  - GET  /api/admin/overview                    家庭系统总览（成员 / 体积 / Token / 最近备份）
//  - GET  /api/admin/backups                     最近备份记录
//  - POST /api/admin/backup/trigger              一键触发服务端快照备份
//  - GET  /api/members                           成员列表（含 is_active）
//  - GET  /api/family/members                    成员在线状态与最近活跃（所有已认证成员可读）
//  - POST /api/members                           新增成员（明文 Key 仅返回一次）
//  - POST /api/admin/members/:id/toggle          停用 / 恢复成员账号
//  - POST /api/admin/members/:id/rotate-key      重置成员 API Key（旧 Key 立即失效）
//  - PUT  /api/admin/members/:id/quota           按成员设置窗口 Token 限额与 BYOK 开关
//
// 设计：
//  - 只依赖 http + shared_preferences（均已在 pubspec），不引入新包；
//  - 服务器地址与访问密钥复用设置页写入的 SharedPreferences（server_url / api_key），
//    每次请求现读；测试可直接注入 baseUrl/apiKey/http.Client 或 configLoader；
//  - 错误统一抛 [AdminApiException]（message 为可展示给用户的中文文案，不回显密钥/请求头）。

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'announcement_service.dart';

/// 管理员接口错误：message 永远是可展示给用户的中文文案，不携带请求头/密钥。
class AdminApiException implements Exception {
  AdminApiException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() => message;
}

typedef AdminConfig = ({String baseUrl, String apiKey});
typedef AdminConfigLoader = Future<AdminConfig?> Function();

AdminConfigLoader _fixedAdminConfigLoader(String baseUrl, String apiKey) {
  final normalized = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  final key = apiKey.trim();
  return () async => (baseUrl: normalized, apiKey: key);
}

Future<AdminConfig?> _loadAdminConfigFromPrefs() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final url = (prefs.getString('server_url') ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    final key = (prefs.getString('api_key') ?? '').trim();
    if (url.isEmpty) return null;
    return (baseUrl: url, apiKey: key);
  } catch (_) {
    return null;
  }
}

int _asInt(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

num? _asNumOrNull(dynamic v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v.trim());
  return null;
}

bool _asBool(dynamic v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1') return true;
    if (s == 'false' || s == '0') return false;
  }
  return fallback;
}

bool? _asBoolOrNull(dynamic v) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1') return true;
    if (s == 'false' || s == '0') return false;
  }
  return null;
}

String? _asNonEmptyString(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

/// 备份记录（`/api/admin/backups` / `trigger` 返回值）。
class AdminBackup {
  const AdminBackup({
    required this.name,
    required this.createdAt,
    required this.sizeBytes,
    this.verified,
  });

  final String name;
  final String createdAt;
  final int sizeBytes;

  /// null = 服务端未提供校验结果；true = 校验通过；false = 校验未通过。
  final bool? verified;

  DateTime? get createdAtTime => DateTime.tryParse(createdAt);

  factory AdminBackup.fromJson(Map<String, dynamic> json) {
    return AdminBackup(
      name: (json['name'] ?? '').toString(),
      createdAt: (json['created_at'] ?? json['at'] ?? '').toString(),
      sizeBytes: _asInt(json['size_bytes']),
      verified: _asBoolOrNull(json['verified']),
    );
  }
}

/// 家庭系统总览（`GET /api/admin/overview`）。
class AdminOverview {
  const AdminOverview({
    this.membersTotal = 0,
    this.membersActive = 0,
    this.membersOnline = 0,
    this.dbSizeBytes = 0,
    this.uploadsSizeBytes = 0,
    this.aiTokens7d = 0,
    this.lastBackup,
    this.version = '',
  });

  final int membersTotal;
  final int membersActive;
  final int membersOnline;
  final int dbSizeBytes;
  final int uploadsSizeBytes;
  final int aiTokens7d;
  final AdminBackup? lastBackup;
  final String version;

  AdminOverview copyWith({AdminBackup? lastBackup}) {
    return AdminOverview(
      membersTotal: membersTotal,
      membersActive: membersActive,
      membersOnline: membersOnline,
      dbSizeBytes: dbSizeBytes,
      uploadsSizeBytes: uploadsSizeBytes,
      aiTokens7d: aiTokens7d,
      lastBackup: lastBackup ?? this.lastBackup,
      version: version,
    );
  }

  factory AdminOverview.fromJson(Map<String, dynamic> json) {
    final m = json['members'];
    final members = m is Map ? m : const <dynamic, dynamic>{};
    final rawLast = json['last_backup'];
    AdminBackup? last;
    if (rawLast is Map) {
      final map = Map<String, dynamic>.from(rawLast);
      last = AdminBackup(
        name: (map['name'] ?? '').toString(),
        createdAt: (map['at'] ?? map['created_at'] ?? '').toString(),
        sizeBytes: _asInt(map['size_bytes']),
        verified: _asBoolOrNull(map['verified']),
      );
    }
    return AdminOverview(
      membersTotal: _asInt(members['total']),
      membersActive: _asInt(members['active']),
      membersOnline: _asInt(members['online']),
      dbSizeBytes: _asInt(json['db_size_bytes']),
      uploadsSizeBytes: _asInt(json['uploads_size_bytes']),
      aiTokens7d: _asInt(json['ai_tokens_7d']),
      lastBackup: last,
      version: (json['version'] ?? '').toString(),
    );
  }
}

/// 成员（合并 `/api/members` 的账号字段与 `/api/family/members` 的在线字段）。
class AdminMember {
  const AdminMember({
    required this.id,
    required this.name,
    this.role = 'member',
    this.isActive = true,
    this.joinedAt,
    this.updatedAt,
    this.lastSeenAt,
    this.isOnline = false,
    this.windowTokenLimit,
    this.allowByok,
    this.hasQuotaInfo = false,
  });

  final String id;
  final String name;
  final String role;
  final bool isActive;
  final String? joinedAt;
  final String? updatedAt;
  final String? lastSeenAt;
  final bool isOnline;
  final num? windowTokenLimit;
  final bool? allowByok;

  /// 是否已知该成员的配额配置（服务端若在成员/配额响应中带出则记录；否则 UI 使用可编辑默认值）。
  final bool hasQuotaInfo;

  bool get isAdmin => role == 'admin';

  AdminMember copyWith({bool? isActive}) {
    return AdminMember(
      id: id,
      name: name,
      role: role,
      isActive: isActive ?? this.isActive,
      joinedAt: joinedAt,
      updatedAt: updatedAt,
      lastSeenAt: lastSeenAt,
      isOnline: isOnline,
      windowTokenLimit: windowTokenLimit,
      allowByok: allowByok,
      hasQuotaInfo: hasQuotaInfo,
    );
  }

  AdminMember withQuota({num? windowTokenLimit, bool? allowByok}) {
    return AdminMember(
      id: id,
      name: name,
      role: role,
      isActive: isActive,
      joinedAt: joinedAt,
      updatedAt: updatedAt,
      lastSeenAt: lastSeenAt,
      isOnline: isOnline,
      windowTokenLimit: windowTokenLimit,
      allowByok: allowByok,
      hasQuotaInfo: true,
    );
  }

  factory AdminMember.fromJson(Map<String, dynamic> json) {
    final hasQuota = json.containsKey('window_token_limit') || json.containsKey('allow_byok');
    return AdminMember(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      role: (json['role'] ?? 'member').toString(),
      isActive: _asBool(json['is_active'], true),
      joinedAt: _asNonEmptyString(json['joined_at']),
      updatedAt: _asNonEmptyString(json['updated_at']),
      lastSeenAt: _asNonEmptyString(json['last_seen_at']),
      isOnline: _asBool(json['is_online']),
      windowTokenLimit: _asNumOrNull(json['window_token_limit']),
      allowByok: _asBoolOrNull(json['allow_byok']),
      hasQuotaInfo: hasQuota,
    );
  }
}

/// 新增成员结果（明文 API Key 仅返回一次）。
class AdminCreatedMember {
  const AdminCreatedMember({
    required this.id,
    required this.name,
    required this.role,
    required this.apiKey,
    this.warning,
  });

  final String id;
  final String name;
  final String role;
  final String apiKey;
  final String? warning;
}

/// 重置 API Key 结果（旧 Key 立即失效）。
class AdminRotatedKey {
  const AdminRotatedKey({
    required this.id,
    required this.apiKey,
    this.rotatedAt,
    this.warning,
  });

  final String id;
  final String apiKey;
  final String? rotatedAt;
  final String? warning;
}

/// 配额设置保存结果。
class AdminQuota {
  const AdminQuota({
    required this.memberId,
    this.windowTokenLimit,
    this.allowByok = true,
  });

  final String memberId;
  final num? windowTokenLimit;
  final bool allowByok;
}

/// 管理员控制台 API 客户端。
class AdminService {
  AdminService({
    http.Client? client,
    AdminConfigLoader? configLoader,
    String? baseUrl,
    String? apiKey,
    this.timeout = const Duration(seconds: 15),
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _configLoader = baseUrl != null
            ? _fixedAdminConfigLoader(baseUrl, apiKey ?? '')
            : (configLoader ?? _loadAdminConfigFromPrefs);

  static final AdminService instance = AdminService();

  final http.Client _client;
  final bool _ownsClient;
  final AdminConfigLoader _configLoader;
  final Duration timeout;

  void close() {
    if (_ownsClient) _client.close();
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) {
      throw AdminApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
    }
    final uri = Uri.parse('${cfg.baseUrl}$path');
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (cfg.apiKey.isNotEmpty) 'X-API-Key': cfg.apiKey,
    };
    http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await _client.get(uri, headers: headers).timeout(timeout);
          break;
        case 'POST':
          res = await _client
              .post(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{}))
              .timeout(timeout);
          break;
        case 'PUT':
          res = await _client
              .put(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{}))
              .timeout(timeout);
          break;
        case 'PATCH':
          res = await _client
              .patch(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{}))
              .timeout(timeout);
          break;
        case 'DELETE':
          res = await _client.delete(uri, headers: headers).timeout(timeout);
          break;
        default:
          throw AdminApiException(0, '不支持的请求方式');
      }
    } on TimeoutException {
      throw AdminApiException(0, '请求超时，请检查服务器连接后重试');
    } on SocketException {
      throw AdminApiException(0, '无法连接服务器，请检查网络后重试');
    } on http.ClientException {
      throw AdminApiException(0, '网络请求失败，请检查服务器连接后重试');
    }
    Map<String, dynamic> decoded = const <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        final raw = jsonDecode(utf8.decode(res.bodyBytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (_) {
        // 非 JSON 响应（如网关 502 页面）：按状态码给出通用错误
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = (decoded['message'] ?? decoded['error'] ?? '').toString().trim();
      throw AdminApiException(
        res.statusCode,
        msg.isNotEmpty ? msg : _defaultErrorForStatus(res.statusCode),
      );
    }
    return decoded;
  }

  String _defaultErrorForStatus(int status) {
    if (status == 401) return '未授权：访问密钥缺失或无效，请在设置中重新连接服务器';
    if (status == 403) return '仅管理员可执行该操作';
    if (status == 404) return '成员或记录不存在';
    if (status == 429) return '操作过于频繁，请稍后再试';
    if (status >= 500) return '服务器暂时不可用，请稍后重试';
    return '请求失败（HTTP $status）';
  }

  /// 家庭系统总览。
  Future<AdminOverview> getOverview() async {
    final res = await _request('GET', '/api/admin/overview');
    return AdminOverview.fromJson(res);
  }

  /// 成员列表：合并 `/api/members`（账号字段）与 `/api/family/members`（最近活跃/在线）。
  Future<List<AdminMember>> listMembers() async {
    final res = await _request('GET', '/api/members');
    final raw = res['members'];
    if (raw is! List) return const [];

    final presence = <String, Map<String, dynamic>>{};
    try {
      final fam = await _request('GET', '/api/family/members');
      final list = fam['members'];
      if (list is List) {
        for (final e in list.whereType<Map>()) {
          final row = Map<String, dynamic>.from(e);
          final id = (row['id'] ?? '').toString();
          if (id.isNotEmpty) presence[id] = row;
        }
      }
    } on AdminApiException {
      // 在线状态只是增强信息：失败时仍返回成员列表。
    } catch (_) {}

    final out = <AdminMember>[];
    for (final e in raw.whereType<Map>()) {
      final map = Map<String, dynamic>.from(e);
      final id = (map['id'] ?? '').toString();
      final p = presence[id];
      if (p != null) {
        if (p['last_seen_at'] != null) map['last_seen_at'] = p['last_seen_at'];
        if (p['is_online'] != null) map['is_online'] = p['is_online'];
      }
      out.add(AdminMember.fromJson(map));
    }
    return out;
  }

  /// 新增成员（返回明文 API Key，仅此一次）。
  Future<AdminCreatedMember> createMember({required String name, String role = 'member'}) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) throw AdminApiException(400, '请填写成员称呼');
    final cleanRole = role == 'admin' ? 'admin' : 'member';
    final res = await _request('POST', '/api/members', body: {
      'name': cleanName,
      'role': cleanRole,
    });
    return AdminCreatedMember(
      id: (res['id'] ?? '').toString(),
      name: (res['name'] ?? cleanName).toString(),
      role: (res['role'] ?? cleanRole).toString(),
      apiKey: (res['api_key'] ?? '').toString(),
      warning: _asNonEmptyString(res['warning']),
    );
  }

  /// 停用 / 恢复成员账号；[active] 为空时由服务端翻转。返回最新 is_active。
  Future<bool> toggleMember(String id, {bool? active}) async {
    final res = await _request(
      'POST',
      '/api/admin/members/${Uri.encodeComponent(id)}/toggle',
      body: <String, dynamic>{'active': ?active},
    );
    if (res['is_active'] is bool) return res['is_active'] as bool;
    if (res['active'] is bool) return res['active'] as bool;
    if (active != null) return active;
    throw AdminApiException(0, '服务器未返回成员状态');
  }

  /// 重置成员 API Key（旧 Key 立即失效）。
  Future<AdminRotatedKey> rotateKey(String id) async {
    final res = await _request(
      'POST',
      '/api/admin/members/${Uri.encodeComponent(id)}/rotate-key',
    );
    return AdminRotatedKey(
      id: (res['id'] ?? id).toString(),
      apiKey: (res['api_key'] ?? '').toString(),
      rotatedAt: _asNonEmptyString(res['rotated_at']),
      warning: _asNonEmptyString(res['warning']),
    );
  }

  /// 设置成员配额：`window_token_limit`（null=不限，配合 [clearWindowLimit] 显式清空）与 `allow_byok`。
  Future<AdminQuota> setQuota(
    String id, {
    num? windowTokenLimit,
    bool clearWindowLimit = false,
    bool? allowByok,
  }) async {
    final body = <String, dynamic>{
      if (clearWindowLimit) 'window_token_limit': null,
      if (!clearWindowLimit) 'window_token_limit': ?windowTokenLimit,
      'allow_byok': ?allowByok,
    };
    final res = await _request(
      'PUT',
      '/api/admin/members/${Uri.encodeComponent(id)}/quota',
      body: body,
    );
    final limitRaw = res['window_token_limit'];
    final num? limit = limitRaw is num
        ? limitRaw
        : clearWindowLimit
            ? null
            : windowTokenLimit;
    return AdminQuota(
      memberId: (res['member_id'] ?? res['id'] ?? id).toString(),
      windowTokenLimit: limit,
      allowByok: res['allow_byok'] is bool ? res['allow_byok'] as bool : (allowByok ?? true),
    );
  }

  /// 一键触发服务端快照备份。
  Future<AdminBackup> triggerBackup() async {
    final res = await _request('POST', '/api/admin/backup/trigger');
    final raw = res['backup'];
    if (raw is Map) {
      return AdminBackup.fromJson(Map<String, dynamic>.from(raw));
    }
    throw AdminApiException(0, '服务器未返回备份信息');
  }

  /// 最近备份记录列表。
  Future<List<AdminBackup>> listBackups() async {
    final res = await _request('GET', '/api/admin/backups');
    final raw = res['backups'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => AdminBackup.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  // -------------------------------------------------------------------------
  // v2.0 管理员公告（§4.5.7 D）：/api/admin/announcements*
  // -------------------------------------------------------------------------

  /// 管理端公告列表（默认不含已删；[includeDeleted] 为 true 时附带软删公告）。
  Future<List<Announcement>> listAnnouncements({bool includeDeleted = false}) async {
    final res = await _request(
      'GET',
      '/api/admin/announcements${includeDeleted ? '?include_deleted=1' : ''}',
    );
    final raw = res['announcements'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => Announcement.fromJson(Map<String, dynamic>.from(e)))
        .where((a) => a.id.isNotEmpty)
        .toList();
  }

  /// 新建公告。
  Future<Announcement> createAnnouncement(AnnouncementDraft draft) async {
    final cleanTitle = draft.title.trim();
    if (cleanTitle.isEmpty) throw AdminApiException(400, '请填写公告标题');
    final res = await _request(
      'POST',
      '/api/admin/announcements',
      body: draft.toJson(),
    );
    final raw = res['announcement'];
    if (raw is Map) {
      return Announcement.fromJson(Map<String, dynamic>.from(raw));
    }
    throw AdminApiException(0, '服务器未返回公告信息');
  }

  /// 更新公告（PATCH，字段来自草稿）。
  Future<Announcement> updateAnnouncement(String id, AnnouncementDraft draft) async {
    final cleanTitle = draft.title.trim();
    if (cleanTitle.isEmpty) throw AdminApiException(400, '请填写公告标题');
    final res = await _request(
      'PATCH',
      '/api/admin/announcements/${Uri.encodeComponent(id)}',
      body: draft.toJson(),
    );
    final raw = res['announcement'];
    if (raw is Map) {
      return Announcement.fromJson(Map<String, dynamic>.from(raw));
    }
    throw AdminApiException(0, '服务器未返回公告信息');
  }

  /// 软删公告。
  Future<void> deleteAnnouncement(String id) async {
    await _request('DELETE', '/api/admin/announcements/${Uri.encodeComponent(id)}');
  }
}

/// 字节数 → 可读体积（B / KB / MB / GB）。
String formatAdminBytes(int? bytes) {
  if (bytes == null || bytes < 0) return '—';
  final b = bytes.toDouble();
  if (b < 1024) return '$bytes B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// 计数千分位展示：123456 → `123,456`。
String formatAdminCount(num? n) {
  if (n == null) return '—';
  final raw = n.round().toString();
  final negative = raw.startsWith('-');
  final digits = negative ? raw.substring(1) : raw;
  final buf = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
    buf.write(digits[i]);
  }
  return negative ? '-$buf' : buf.toString();
}

/// ISO 时间 → 本地可读文本：同年 `MM-DD HH:mm`，跨年 `YYYY-MM-DD HH:mm`；空值返回 `—`。
String formatAdminTime(dynamic iso, {DateTime? now}) {
  if (iso == null) return '—';
  final s = iso.toString().trim();
  if (s.isEmpty) return '—';
  final dt = DateTime.tryParse(s)?.toLocal();
  if (dt == null) return s;
  String two(int v) => v.toString().padLeft(2, '0');
  final ref = (now ?? DateTime.now()).toLocal();
  final hm = '${two(dt.hour)}:${two(dt.minute)}';
  if (dt.year == ref.year) return '${two(dt.month)}-${two(dt.day)} $hm';
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} $hm';
}
