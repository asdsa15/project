// v2.2 P2 长辈简洁首页：本机开关与紧急联系人存储。
//
// 只保存在本机 SharedPreferences（`elder_mode_enabled_v1` / `elder_emergency_contacts_v1`），
// 不写服务器、不改变任何家人的数据权限；备份导出按 `elder_` 前缀一并导出。
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 紧急联系人（仅本机使用，用于长辈简洁首页一键拨号）。
@immutable
class ElderContact {
  const ElderContact({required this.name, required this.phone});

  final String name;
  final String phone;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'phone': phone,
  };

  /// 宽松解析本地缓存行（非法行返回 null，由调用方跳过）。
  static ElderContact? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final name = ElderModeStore.normalizeName((raw['name'] ?? '').toString());
    final phone = ElderModeStore.normalizePhone((raw['phone'] ?? '').toString());
    if (name == null || phone == null) return null;
    return ElderContact(name: name, phone: phone);
  }

  @override
  bool operator ==(Object other) =>
      other is ElderContact && other.name == name && other.phone == phone;

  @override
  int get hashCode => Object.hash(name, phone);

  @override
  String toString() => 'ElderContact($name, $phone)';
}

/// 长辈简洁首页开关 + 紧急联系人（ChangeNotifier，供首页/设置页监听刷新）。
class ElderModeStore extends ChangeNotifier {
  ElderModeStore._() : _prefsOverride = null;

  /// 测试构造：可传入指定 [prefs] 实例；不传时走 `SharedPreferences.getInstance()`（测试里为 mock）。
  ElderModeStore.forTest([SharedPreferences? prefs]) : _prefsOverride = prefs;

  static const String kEnabledKey = 'elder_mode_enabled_v1';
  static const String kContactsKey = 'elder_emergency_contacts_v1';

  static const int kNameMaxLength = 20;
  static const int kPhoneMinLength = 5;
  static const int kPhoneMaxLength = 20;

  /// 全局单例（首页与设置页共用）。
  static final ElderModeStore instance = ElderModeStore._();

  final SharedPreferences? _prefsOverride;

  bool _enabled = false;
  List<ElderContact> _contacts = <ElderContact>[];
  bool _loaded = false;

  /// 是否开启长辈简洁首页（默认关闭）。
  bool get enabled => _enabled;

  /// 是否已完成至少一次加载。
  bool get loaded => _loaded;

  /// 紧急联系人列表（只读视图）。
  List<ElderContact> get contacts => List<ElderContact>.unmodifiable(_contacts);

  /// 校验并规范化姓名：去首尾空白、合并内部空白；为空或超长返回 null。
  static String? normalizeName(String raw) {
    final name = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (name.isEmpty || name.length > kNameMaxLength) return null;
    return name;
  }

  /// 校验并规范化电话：只允许数字、`+`（仅开头一个）、`-` 与空格；
  /// 去掉空格与 `-` 后长度为 5–20（含国家码时含 `+`）；不合法返回 null。
  static String? normalizePhone(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (!RegExp(r'^[0-9+\-\s]+$').hasMatch(trimmed)) return null;
    final compact = trimmed.replaceAll(RegExp(r'[\s\-]'), '');
    if (!RegExp(r'^\+?[0-9]+$').hasMatch(compact)) return null;
    if (compact.length < kPhoneMinLength || compact.length > kPhoneMaxLength) {
      return null;
    }
    return compact;
  }

  Future<SharedPreferences?> _prefs() async {
    final override = _prefsOverride;
    if (override != null) return override;
    try {
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  /// 从本机读取开关与联系人；无 prefs / 读取异常时保持当前值且不抛错。
  /// 仅当值实际变化时才通知监听者（避免首页无谓重建）。
  Future<void> load([SharedPreferences? prefs]) async {
    SharedPreferences? p = prefs ?? await _prefs();
    if (p == null) {
      _loaded = true;
      return;
    }
    bool nextEnabled;
    List<ElderContact> nextContacts;
    try {
      nextEnabled = p.getBool(kEnabledKey) ?? false;
      nextContacts = _decodeContacts(p.getString(kContactsKey));
    } catch (_) {
      nextEnabled = _enabled;
      nextContacts = _contacts;
    }
    final changed =
        nextEnabled != _enabled || !listEquals(nextContacts, _contacts);
    _enabled = nextEnabled;
    _contacts = nextContacts;
    _loaded = true;
    if (changed) notifyListeners();
  }

  /// 切换长辈简洁首页开关并持久化到本机。
  Future<void> setEnabled(bool value) async {
    if (_enabled != value) {
      _enabled = value;
      notifyListeners();
    }
    final p = await _prefs();
    if (p == null) return;
    try {
      await p.setBool(kEnabledKey, value);
    } catch (_) {
      // 本机持久化失败不阻断当前会话使用。
    }
  }

  /// 添加紧急联系人；姓名/电话不合法返回 null（不修改列表）。
  Future<ElderContact?> addContact({
    required String name,
    required String phone,
  }) async {
    final cleanName = normalizeName(name);
    final cleanPhone = normalizePhone(phone);
    if (cleanName == null || cleanPhone == null) return null;
    final contact = ElderContact(name: cleanName, phone: cleanPhone);
    _contacts = <ElderContact>[..._contacts, contact];
    notifyListeners();
    await _persistContacts();
    return contact;
  }

  /// 按序号移除联系人；越界忽略。
  Future<void> removeContact(int index) async {
    if (index < 0 || index >= _contacts.length) return;
    _contacts = <ElderContact>[..._contacts]..removeAt(index);
    notifyListeners();
    await _persistContacts();
  }

  /// 按序号修改联系人（只传要改的字段）；校验失败或越界返回 false 且不修改。
  Future<bool> updateContact(int index, {String? name, String? phone}) async {
    if (index < 0 || index >= _contacts.length) return false;
    final old = _contacts[index];
    final nextName = name == null ? old.name : normalizeName(name);
    final nextPhone = phone == null ? old.phone : normalizePhone(phone);
    if (nextName == null || nextPhone == null) return false;
    final next = ElderContact(name: nextName, phone: nextPhone);
    if (next == old) return true;
    _contacts = <ElderContact>[..._contacts]..[index] = next;
    notifyListeners();
    await _persistContacts();
    return true;
  }

  Future<void> _persistContacts() async {
    final p = await _prefs();
    if (p == null) return;
    try {
      final raw = jsonEncode(
        _contacts.map((c) => c.toJson()).toList(growable: false),
      );
      await p.setString(kContactsKey, raw);
    } catch (_) {
      // 本机持久化失败不阻断当前会话使用。
    }
  }

  static List<ElderContact> _decodeContacts(String? raw) {
    if (raw == null || raw.trim().isEmpty) return <ElderContact>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <ElderContact>[];
      final out = <ElderContact>[];
      for (final item in decoded) {
        final contact = ElderContact.tryParse(item);
        if (contact != null) out.add(contact);
      }
      return out;
    } catch (_) {
      return <ElderContact>[];
    }
  }
}
