// LifeOS v2.0 · 管理员公告客户端服务（方案 §4.5.7 D）
//
// 端点：
//  - GET  /api/announcements                       当前生效且命中当前成员的公告（含已读/已关闭状态）
//  - POST /api/announcements/:id/read              标记已读 / 关闭（body.dismissed）
//  - GET  /api/admin/announcements                 管理端列表（管理员专属，?include_deleted=1）
//  - POST /api/admin/announcements                 新建公告（管理员）
//  - PATCH /api/admin/announcements/:id            更新公告（管理员）
//  - DELETE /api/admin/announcements/:id           软删公告（管理员）
//
// 设计：
//  - 只依赖 http + shared_preferences，不引入新包；
//  - 服务器地址 / 访问密钥复用 SharedPreferences（server_url / api_key），测试可注入 baseUrl / apiKey / http.Client；
//  - 本地缓存最近的重要 / 维护公告（announcement_cache_v1）：离线或请求失败时仍可展示维护公告；
//  - 字段解析全程容错（缺字段 / 类型不对 / 坏 JSON 一律回退默认值）。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 公告接口错误（message 为可展示的中文文案）。
class AnnouncementApiException implements Exception {
  AnnouncementApiException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() => message;
}

typedef AnnouncementConfig = ({String baseUrl, String apiKey});
typedef AnnouncementConfigLoader = Future<AnnouncementConfig?> Function();

AnnouncementConfigLoader _fixedAnnouncementConfigLoader(String baseUrl, String apiKey) {
  final normalized = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  final key = apiKey.trim();
  return () async => (baseUrl: normalized, apiKey: key);
}

Future<AnnouncementConfig?> _loadAnnouncementConfigFromPrefs() async {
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

String _str(dynamic v, [String fallback = '']) {
  if (v == null) return fallback;
  final s = v.toString().trim();
  return s.isEmpty ? fallback : s;
}

String? _strOrNull(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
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

int _asInt(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

List<String> _stringList(dynamic raw) {
  dynamic decoded = raw;
  if (raw is String) {
    if (raw.trim().isEmpty) return const <String>[];
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return const <String>[];
    }
  }
  if (decoded is! List) return const <String>[];
  final out = <String>[];
  for (final e in decoded) {
    final s = _str(e);
    if (s.isNotEmpty && !out.contains(s)) out.add(s);
  }
  return out;
}

/// 公告模型（兼容服务端 / 本地缓存的字段容错解析）。
class Announcement {
  const Announcement({
    required this.id,
    required this.title,
    this.body = '',
    this.kind = 'info',
    this.startsAt,
    this.endsAt,
    this.targetScope = 'all',
    this.targetRoles = const <String>[],
    this.targetMemberIds = const <String>[],
    this.displayMode = 'banner',
    this.dismissible = true,
    this.pinned = false,
    this.createdBy,
    this.createdAt = '',
    this.updatedAt = '',
    this.readAt,
    this.dismissedAt,
    this.isRead = false,
    this.isDismissed = false,
    this.readCount = 0,
  });

  final String id;
  final String title;
  final String body;

  /// info / maintenance / important。
  final String kind;
  final String? startsAt;
  final String? endsAt;

  /// all / role / members。
  final String targetScope;
  final List<String> targetRoles;
  final List<String> targetMemberIds;

  /// banner / popup / message。
  final String displayMode;
  final bool dismissible;
  final bool pinned;
  final String? createdBy;
  final String createdAt;
  final String updatedAt;
  final String? readAt;
  final String? dismissedAt;
  final bool isRead;
  final bool isDismissed;
  final int readCount;

  bool get isMaintenance => kind == 'maintenance';
  bool get isImportant => kind == 'important';

  String get kindLabel {
    switch (kind) {
      case 'maintenance':
        return '维护';
      case 'important':
        return '重要';
      case 'info':
      default:
        return '信息';
    }
  }

  String get displayModeLabel {
    switch (displayMode) {
      case 'popup':
        return '弹窗';
      case 'message':
        return '仅消息中心';
      case 'banner':
      default:
        return '顶部横幅';
    }
  }

  String get targetScopeLabel {
    switch (targetScope) {
      case 'role':
        return '指定角色';
      case 'members':
        return '指定成员';
      case 'all':
      default:
        return '全体成员';
    }
  }

  /// 是否处于生效时间窗（starts_at 为空或 <= now；ends_at 为空或 >= now）。
  bool isActiveAt(DateTime now) {
    final start = startsAt == null ? null : DateTime.tryParse(startsAt!);
    if (start != null && start.isAfter(now)) return false;
    final end = endsAt == null ? null : DateTime.tryParse(endsAt!);
    if (end != null && end.isBefore(now)) return false;
    return true;
  }

  Announcement copyWith({
    bool? isRead,
    bool? isDismissed,
    String? readAt,
    String? dismissedAt,
    bool clearDismissed = false,
  }) {
    return Announcement(
      id: id,
      title: title,
      body: body,
      kind: kind,
      startsAt: startsAt,
      endsAt: endsAt,
      targetScope: targetScope,
      targetRoles: targetRoles,
      targetMemberIds: targetMemberIds,
      displayMode: displayMode,
      dismissible: dismissible,
      pinned: pinned,
      createdBy: createdBy,
      createdAt: createdAt,
      updatedAt: updatedAt,
      readAt: readAt ?? this.readAt,
      dismissedAt: clearDismissed ? null : (dismissedAt ?? this.dismissedAt),
      isRead: isRead ?? this.isRead,
      isDismissed: clearDismissed ? false : (isDismissed ?? this.isDismissed),
      readCount: readCount,
    );
  }

  factory Announcement.fromJson(Map<String, dynamic> json) {
    final rawKind = _str(json['kind'], 'info');
    final kind = const {'info', 'maintenance', 'important'}.contains(rawKind) ? rawKind : 'info';
    final rawDisplay = _str(json['display_mode'], 'banner');
    final displayMode = const {'banner', 'popup', 'message'}.contains(rawDisplay) ? rawDisplay : 'banner';
    final rawScope = _str(json['target_scope'], 'all');
    final targetScope = const {'all', 'role', 'members'}.contains(rawScope) ? rawScope : 'all';
    final roles =
        json['target_roles'] != null ? _stringList(json['target_roles']) : _stringList(json['target_roles_json']);
    final members = json['target_member_ids'] != null
        ? _stringList(json['target_member_ids'])
        : _stringList(json['target_member_ids_json']);
    final readAt = _strOrNull(json['read_at']);
    final dismissedAt = _strOrNull(json['dismissed_at']);
    final isRead = _asBool(json['is_read'], readAt != null);
    final isDismissed = _asBool(json['is_dismissed'], dismissedAt != null);
    return Announcement(
      id: _str(json['id'] ?? json['announcement_id']),
      title: _str(json['title'], '未命名公告'),
      body: (json['body'] ?? '').toString(),
      kind: kind,
      startsAt: _strOrNull(json['starts_at']),
      endsAt: _strOrNull(json['ends_at']),
      targetScope: targetScope,
      targetRoles: roles,
      targetMemberIds: members,
      displayMode: displayMode,
      dismissible: _asBool(json['dismissible'], true),
      pinned: _asBool(json['pinned'], false),
      createdBy: _strOrNull(json['created_by']),
      createdAt: _str(json['created_at']),
      updatedAt: _str(json['updated_at']),
      readAt: readAt,
      dismissedAt: dismissedAt,
      isRead: isRead,
      isDismissed: isDismissed,
      readCount: _asInt(json['read_count']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'title': title,
        'body': body,
        'kind': kind,
        'starts_at': startsAt,
        'ends_at': endsAt,
        'target_scope': targetScope,
        'target_roles_json': jsonEncode(targetRoles),
        'target_member_ids_json': jsonEncode(targetMemberIds),
        'display_mode': displayMode,
        'dismissible': dismissible ? 1 : 0,
        'pinned': pinned ? 1 : 0,
        'created_by': createdBy,
        'created_at': createdAt,
        'updated_at': updatedAt,
        'read_at': readAt,
        'dismissed_at': dismissedAt,
        'is_read': isRead,
        'is_dismissed': isDismissed,
        'read_count': readCount,
      };
}

/// 新建 / 编辑公告的草稿载荷。
class AnnouncementDraft {
  const AnnouncementDraft({
    required this.title,
    this.body = '',
    this.kind = 'info',
    this.startsAt,
    this.endsAt,
    this.targetScope = 'all',
    this.targetRoles = const <String>[],
    this.targetMemberIds = const <String>[],
    this.displayMode = 'banner',
    this.dismissible = true,
    this.pinned = false,
  });

  final String title;
  final String body;
  final String kind;
  final String? startsAt;
  final String? endsAt;
  final String targetScope;
  final List<String> targetRoles;
  final List<String> targetMemberIds;
  final String displayMode;
  final bool dismissible;
  final bool pinned;

  factory AnnouncementDraft.fromAnnouncement(Announcement a) => AnnouncementDraft(
        title: a.title,
        body: a.body,
        kind: a.kind,
        startsAt: a.startsAt,
        endsAt: a.endsAt,
        targetScope: a.targetScope,
        targetRoles: a.targetRoles,
        targetMemberIds: a.targetMemberIds,
        displayMode: a.displayMode,
        dismissible: a.dismissible,
        pinned: a.pinned,
      );

  AnnouncementDraft copyWith({
    String? title,
    String? body,
    String? kind,
    String? startsAt,
    String? endsAt,
    bool clearStartsAt = false,
    bool clearEndsAt = false,
    String? targetScope,
    List<String>? targetRoles,
    List<String>? targetMemberIds,
    String? displayMode,
    bool? dismissible,
    bool? pinned,
  }) {
    return AnnouncementDraft(
      title: title ?? this.title,
      body: body ?? this.body,
      kind: kind ?? this.kind,
      startsAt: clearStartsAt ? null : (startsAt ?? this.startsAt),
      endsAt: clearEndsAt ? null : (endsAt ?? this.endsAt),
      targetScope: targetScope ?? this.targetScope,
      targetRoles: targetRoles ?? this.targetRoles,
      targetMemberIds: targetMemberIds ?? this.targetMemberIds,
      displayMode: displayMode ?? this.displayMode,
      dismissible: dismissible ?? this.dismissible,
      pinned: pinned ?? this.pinned,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'title': title.trim(),
        'body': body,
        'kind': kind,
        'starts_at': startsAt == null || startsAt!.trim().isEmpty ? null : startsAt!.trim(),
        'ends_at': endsAt == null || endsAt!.trim().isEmpty ? null : endsAt!.trim(),
        'target_scope': targetScope,
        'target_roles_json': jsonEncode(targetRoles),
        'target_member_ids_json': jsonEncode(targetMemberIds),
        'display_mode': displayMode,
        'dismissible': dismissible,
        'pinned': pinned,
      };
}

/// 公告服务（客户端 + 管理端 + 本地离线缓存）。
class AnnouncementService {
  AnnouncementService({
    http.Client? client,
    AnnouncementConfigLoader? configLoader,
    String? baseUrl,
    String? apiKey,
    this.timeout = const Duration(seconds: 12),
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _configLoader = baseUrl != null
            ? _fixedAnnouncementConfigLoader(baseUrl, apiKey ?? '')
            : (configLoader ?? _loadAnnouncementConfigFromPrefs);

  static AnnouncementService instance = AnnouncementService();

  /// 本地离线缓存 key：最近的重要 / 维护公告（JSON 列表）。
  static const String cachePrefsKey = 'announcement_cache_v1';

  /// 弹窗公告已弹记录 key（避免重复弹窗）。
  static const String popupShownPrefsKey = 'announcement_popup_shown_v1';

  final http.Client _client;
  final bool _ownsClient;
  final AnnouncementConfigLoader _configLoader;
  final Duration timeout;

  void close() {
    if (_ownsClient) _client.close();
  }

  // -------------------------------------------------------------------------
  // HTTP
  // -------------------------------------------------------------------------

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) {
      throw AnnouncementApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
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
        case 'PATCH':
          res = await _client
              .patch(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{}))
              .timeout(timeout);
          break;
        case 'DELETE':
          res = await _client.delete(uri, headers: headers).timeout(timeout);
          break;
        default:
          throw AnnouncementApiException(0, '不支持的请求方式');
      }
    } on TimeoutException {
      throw AnnouncementApiException(0, '请求超时，请检查服务器连接后重试');
    } on SocketException {
      throw AnnouncementApiException(0, '无法连接服务器，请检查网络后重试');
    } on http.ClientException {
      throw AnnouncementApiException(0, '网络请求失败，请检查服务器连接后重试');
    }
    Map<String, dynamic> decoded = const <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        final raw = jsonDecode(utf8.decode(res.bodyBytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (_) {}
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = _str(decoded['message'] ?? decoded['error']);
      throw AnnouncementApiException(
        res.statusCode,
        msg.isNotEmpty ? msg : '请求失败（HTTP ${res.statusCode}）',
      );
    }
    return decoded;
  }

  List<Announcement> _parseList(Map<String, dynamic> res) {
    final raw = res['announcements'];
    if (raw is! List) return const <Announcement>[];
    return raw
        .whereType<Map>()
        .map((e) => Announcement.fromJson(Map<String, dynamic>.from(e)))
        .where((a) => a.id.isNotEmpty)
        .toList();
  }

  // -------------------------------------------------------------------------
  // 客户端
  // -------------------------------------------------------------------------

  /// 拉取当前生效公告；失败或未连接时回退本地缓存（离线仍可见最近的维护 / 重要公告）。
  Future<List<Announcement>> fetchActive() async {
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) return _cachedActive();
    try {
      final res = await _request('GET', '/api/announcements');
      final list = _parseList(res);
      await _saveCache(
        list.where((a) => a.isMaintenance || a.isImportant).toList(growable: false),
      );
      return list;
    } catch (_) {
      return _cachedActive();
    }
  }

  /// 标记已读（本地缓存同步更新；网络失败静默）。
  Future<void> markRead(String id) => _touchRead(id, null);

  /// 关闭公告（等价 read + dismissed=true；本地缓存同步更新；网络失败静默）。
  Future<void> dismiss(String id) => _touchRead(id, true);

  Future<void> _touchRead(String id, bool? dismissed) async {
    final now = DateTime.now().toUtc().toIso8601String();
    await _mutateCache(id, readAt: now, dismissed: dismissed);
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) return;
    try {
      await _request(
        'POST',
        '/api/announcements/${Uri.encodeComponent(id)}/read',
        body: <String, dynamic>{if (dismissed != null) 'dismissed': dismissed},
      );
    } catch (_) {
      // 离线场景：本地已更新，服务端下次同步即可。
    }
  }

  // -------------------------------------------------------------------------
  // 管理端
  // -------------------------------------------------------------------------

  Future<List<Announcement>> listAdmin({bool includeDeleted = false}) async {
    final res = await _request(
      'GET',
      '/api/admin/announcements${includeDeleted ? '?include_deleted=1' : ''}',
    );
    return _parseList(res);
  }

  Future<Announcement> createAnnouncement(AnnouncementDraft draft) async {
    if (draft.title.trim().isEmpty) {
      throw AnnouncementApiException(400, '请填写公告标题');
    }
    final res = await _request('POST', '/api/admin/announcements', body: draft.toJson());
    final raw = res['announcement'];
    if (raw is Map) return Announcement.fromJson(Map<String, dynamic>.from(raw));
    throw AnnouncementApiException(0, '服务器未返回公告信息');
  }

  Future<Announcement> updateAnnouncement(String id, AnnouncementDraft draft) async {
    if (draft.title.trim().isEmpty) {
      throw AnnouncementApiException(400, '请填写公告标题');
    }
    final res = await _request(
      'PATCH',
      '/api/admin/announcements/${Uri.encodeComponent(id)}',
      body: draft.toJson(),
    );
    final raw = res['announcement'];
    if (raw is Map) return Announcement.fromJson(Map<String, dynamic>.from(raw));
    throw AnnouncementApiException(0, '服务器未返回公告信息');
  }

  Future<void> deleteAnnouncement(String id) async {
    await _request('DELETE', '/api/admin/announcements/${Uri.encodeComponent(id)}');
  }

  // -------------------------------------------------------------------------
  // 本地缓存
  // -------------------------------------------------------------------------

  Future<List<Announcement>> loadCachedAnnouncements() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(cachePrefsKey);
      if (raw == null || raw.trim().isEmpty) return const <Announcement>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <Announcement>[];
      return decoded
          .whereType<Map>()
          .map((e) => Announcement.fromJson(Map<String, dynamic>.from(e)))
          .where((a) => a.id.isNotEmpty)
          .toList();
    } catch (_) {
      return const <Announcement>[];
    }
  }

  Future<void> _saveCache(List<Announcement> list) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (list.isEmpty) {
        await prefs.remove(cachePrefsKey);
        return;
      }
      await prefs.setString(
        cachePrefsKey,
        jsonEncode(list.map((a) => a.toJson()).toList(growable: false)),
      );
    } catch (_) {}
  }

  Future<List<Announcement>> _cachedActive() async {
    final cached = await loadCachedAnnouncements();
    final now = DateTime.now();
    return cached.where((a) => a.isActiveAt(now)).toList();
  }

  Future<void> _mutateCache(String id, {required String readAt, bool? dismissed}) async {
    final cached = await loadCachedAnnouncements();
    if (cached.isEmpty) return;
    var changed = false;
    final next = <Announcement>[];
    for (final a in cached) {
      if (a.id == id) {
        changed = true;
        if (dismissed == true) {
          next.add(a.copyWith(isRead: true, readAt: readAt, isDismissed: true, dismissedAt: readAt));
        } else if (dismissed == false) {
          next.add(a.copyWith(isRead: true, readAt: readAt, clearDismissed: true));
        } else {
          next.add(a.copyWith(isRead: true, readAt: readAt));
        }
      } else {
        next.add(a);
      }
    }
    if (changed) await _saveCache(next);
  }

  /// 弹窗公告是否已经弹过（本地记住，避免重复打扰）。
  Future<bool> wasPopupShown(String id) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(popupShownPrefsKey) ?? const <String>[];
      return list.contains(id);
    } catch (_) {
      return false;
    }
  }

  Future<void> markPopupShown(String id) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(popupShownPrefsKey) ?? const <String>[];
      if (!list.contains(id)) {
        await prefs.setStringList(popupShownPrefsKey, <String>[...list, id]);
      }
    } catch (_) {}
  }
}
