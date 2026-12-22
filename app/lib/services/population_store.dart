// v2.3 §10.4 人群功能本机数据存储（课程资料库 / 错题本 / 工作提醒 / 车辆手工违章 / 到期交接）。
//
// - 只保存在本机 SharedPreferences，不写服务器、不新增服务端表；
// - 按「账号分区（AppState.accountScopeId）+ 当前成员 id」隔离：
//   key = `pop_v1_<scopeId|local>_<memberId|local>`，切换成员/账号时自动清空并重载；
// - 每个 collection 是一组 JSON 行（id / created_at / updated_at / owner_id）；
// - 读取失败、坏 JSON 一律回退空数据，不抛异常；
// - 该存储不提供任何联网写入接口，避免把本机手工记录误当授权数据源。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_state.dart';

class PopulationStore extends ChangeNotifier {
  PopulationStore(this.state, {SharedPreferences? prefs, this.listen = true})
      : _prefsOverride = prefs {
    _memberId = memberIdOf(state);
    _scopeId = state.accountScopeId;
    _loadFuture = _load();
    if (listen) state.addListener(_onStateChanged);
  }

  final AppState state;
  final SharedPreferences? _prefsOverride;

  /// 是否随 AppState 成员/账号切换自动隔离并重载（默认 true）。
  final bool listen;

  static const String collectionCourseMaterials = 'course_materials';
  static const String collectionMistakes = 'mistakes';
  static const String collectionWorkReminders = 'work_reminders';
  static const String collectionVehicleViolations = 'vehicle_violations';
  static const String collectionHandoverNotes = 'handover_notes';
  static const String collectionPrefs = 'prefs';

  static const List<String> collections = <String>[
    collectionCourseMaterials,
    collectionMistakes,
    collectionWorkReminders,
    collectionVehicleViolations,
    collectionHandoverNotes,
    collectionPrefs,
  ];

  /// 本机偏好 key：是否允许家人查看自己的班次忙闲（默认关闭）。
  static const String keyBusyFreeShare = 'busy_free_share';

  static const String prefsKeyPrefix = 'pop_v1_';

  String _memberId = '';
  String _scopeId = '';
  bool _loaded = false;
  bool _disposed = false;
  Future<void> _loadFuture = Future<void>.value();
  final Map<String, List<Map<String, dynamic>>> _data =
      <String, List<Map<String, dynamic>>>{};
  int _seq = 0;

  static String memberIdOf(AppState state) =>
      (state.currentMember?['id'] ?? '').toString().trim();

  /// 成员/账号 id 只保留安全字符；空值统一落到 `local`。
  static String sanitizeId(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return cleaned.isEmpty ? 'local' : cleaned;
  }

  static String storageKeyFor({
    required String scopeId,
    required String memberId,
  }) =>
      '$prefsKeyPrefix${sanitizeId(scopeId)}_${sanitizeId(memberId)}';

  String get memberId => _memberId;
  String get scopeId => _scopeId;

  /// 当前作用域对应的 SharedPreferences key。
  String get storageKey => storageKeyFor(scopeId: _scopeId, memberId: _memberId);

  bool get loaded => _loaded;

  Future<void> ensureLoaded() => _loadFuture;

  Future<SharedPreferences?> _prefs() async {
    final override = _prefsOverride;
    if (override != null) return override;
    try {
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  Future<void> _load() async {
    final key = storageKey;
    final prefs = await _prefs();
    final decoded = <String, List<Map<String, dynamic>>>{};
    if (prefs != null) {
      try {
        final raw = prefs.getString(key);
        if (raw != null && raw.isNotEmpty) {
          final parsed = jsonDecode(raw);
          if (parsed is Map) {
            parsed.forEach((k, v) {
              if (v is List) {
                decoded[k.toString()] = v
                    .whereType<Map>()
                    .map((e) => Map<String, dynamic>.from(e))
                    .toList();
              }
            });
          }
        }
      } catch (_) {
        // 坏缓存忽略，回退空数据。
      }
    }
    // 读取期间已切换成员/账号或已销毁：丢弃过期结果。
    if (_disposed || key != storageKey) return;
    _data
      ..clear()
      ..addAll(decoded);
    _loaded = true;
    _notify();
  }

  Future<void> _ready() async {
    await ensureLoaded();
    if (!_loaded && !_disposed) {
      _loadFuture = _load();
      await _loadFuture;
    }
  }

  void _onStateChanged() {
    if (_disposed) return;
    final nextMember = memberIdOf(state);
    final nextScope = state.accountScopeId;
    if (nextMember == _memberId && nextScope == _scopeId) return;
    _memberId = nextMember;
    _scopeId = nextScope;
    _data.clear();
    _loaded = false;
    _notify();
    _loadFuture = _load();
  }

  /// 重新按当前成员/账号读取本机数据（下拉刷新/测试用）。
  Future<void> reload() {
    _memberId = memberIdOf(state);
    _scopeId = state.accountScopeId;
    _data.clear();
    _loaded = false;
    _notify();
    _loadFuture = _load();
    return _loadFuture;
  }

  Future<void> _persist() async {
    final prefs = await _prefs();
    if (prefs == null) return;
    try {
      await prefs.setString(
        storageKey,
        jsonEncode(_data.map((k, v) => MapEntry<String, dynamic>(k, v))),
      );
    } catch (_) {
      // 本机持久化失败不阻断当前会话使用。
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 读取
  // ---------------------------------------------------------------------------

  /// 某个 collection 的只读副本（顺序：新写入在前）。
  List<Map<String, dynamic>> items(String collection) => (_data[collection] ??
          const <Map<String, dynamic>>[])
      .map((e) => Map<String, dynamic>.from(e))
      .toList(growable: false);

  Map<String, dynamic>? byId(String collection, String id) {
    for (final r in _data[collection] ?? const <Map<String, dynamic>>[]) {
      if ((r['id'] ?? '').toString() == id) {
        return Map<String, dynamic>.from(r);
      }
    }
    return null;
  }

  Map<String, dynamic>? pref(String key) => byId(collectionPrefs, key);

  // ---------------------------------------------------------------------------
  // 写入
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> add(
    String collection,
    Map<String, dynamic> row,
  ) async {
    await _ready();
    final doc = Map<String, dynamic>.from(row);
    final now = DateTime.now();
    final iso = now.toIso8601String();
    var id = (doc['id'] ?? '').toString().trim();
    if (id.isEmpty) {
      id = 'pop_${collection}_${now.microsecondsSinceEpoch}_${_seq++}';
      doc['id'] = id;
    }
    if ((doc['created_at'] ?? '').toString().trim().isEmpty) {
      doc['created_at'] = iso;
    }
    doc['updated_at'] = iso;
    if ((doc['owner_id'] ?? '').toString().trim().isEmpty) {
      doc['owner_id'] = _memberId;
    }
    final list = _data.putIfAbsent(collection, () => <Map<String, dynamic>>[]);
    list.removeWhere((e) => (e['id'] ?? '').toString() == id);
    list.insert(0, doc);
    _notify();
    await _persist();
    return Map<String, dynamic>.from(doc);
  }

  Future<void> update(
    String collection,
    String id,
    Map<String, dynamic> patch,
  ) async {
    await _ready();
    final list = _data.putIfAbsent(collection, () => <Map<String, dynamic>>[]);
    final idx = list.indexWhere((e) => (e['id'] ?? '').toString() == id);
    if (idx < 0) return;
    final merged = <String, dynamic>{
      ...list[idx],
      ...patch,
      'id': id,
      'created_at': list[idx]['created_at'],
      'updated_at': DateTime.now().toIso8601String(),
    };
    list[idx] = merged;
    _notify();
    await _persist();
  }

  /// 有 id 且已存在则更新，否则新增。
  Future<void> upsert(String collection, Map<String, dynamic> row) async {
    await _ready();
    final id = (row['id'] ?? '').toString().trim();
    if (id.isNotEmpty && byId(collection, id) != null) {
      await update(collection, id, row);
    } else {
      await add(collection, row);
    }
  }

  Future<void> remove(String collection, String id) async {
    await _ready();
    final list = _data[collection];
    if (list == null) return;
    final before = list.length;
    list.removeWhere((e) => (e['id'] ?? '').toString() == id);
    if (list.length == before) return;
    _notify();
    await _persist();
  }

  Future<void> setPref(String key, Map<String, dynamic> value) async {
    await _ready();
    await upsert(collectionPrefs, <String, dynamic>{
      ...value,
      'id': key,
    });
  }

  @override
  void dispose() {
    _disposed = true;
    if (listen) state.removeListener(_onStateChanged);
    super.dispose();
  }
}
