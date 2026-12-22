// v2.0 生活规划通用资源服务（方案 §4.5.3 / P3-3）。
//
// 管理 7 个新增的通用资源：social-insurance / campus-cards / rental-contracts /
// loans / vehicles / insurance-policies / gift-records。
//  - 独立于 AppState（不改 app_state.dart），每个资源一份内存列表 + SharedPreferences 缓存；
//  - 在线：通过 LifeOsApiClient 的 listResource / upsertResource / deleteResource 读写；
//  - 离线（未配置服务器或网络失败）：优先本地缓存，允许本地增删改并持久化，不向 UI 抛异常；
//  - 写操作乐观更新 + 失败回滚并抛出可读的 [LifePlannerException]，由页面 SnackBar 提示；
//  - 静态 debug 钩子供单测注入假服务端（用后记得 resetDebugHooks），避免真实网络。

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart';
import 'app_state.dart';
import '../utils/population_utils.dart';
import '../utils/proactive_hints.dart';

/// 生活规划资源写失败的可读错误（页面可直接展示 message）。
class LifePlannerException implements Exception {
  LifePlannerException(this.message);

  final String message;

  @override
  String toString() => message;
}

class LifePlannerService extends ChangeNotifier {
  LifePlannerService(this.state, {this.prefsLoader}) {
    for (final path in kLifePlannerResources) {
      _items[path] = <Map<String, dynamic>>[];
    }
  }

  final AppState state;

  /// 可选注入 SharedPreferences 加载器（单测可替换）；默认 `SharedPreferences.getInstance`。
  final Future<SharedPreferences?> Function()? prefsLoader;

  /// 本服务管理的全部通用资源 path。
  static const List<String> kLifePlannerResources = <String>[
    'social-insurance',
    'campus-cards',
    'rental-contracts',
    'loans',
    'vehicles',
    'insurance-policies',
    'gift-records',
  ];

  // --- 单测可注入的假服务端钩子（设置后优先于 state.client / 离线判断） ---
  static Future<List<Map<String, dynamic>>> Function(String path)? debugList;
  static Future<Map<String, dynamic>> Function(
    String path,
    Map<String, dynamic> row,
  )? debugUpsert;
  static Future<void> Function(String path, String id)? debugDelete;

  static void resetDebugHooks() {
    debugList = null;
    debugUpsert = null;
    debugDelete = null;
  }

  /// 生活规划顶部「需要留意」统一入口（v2.3 §10.4）：
  /// 既有 buildProactiveHints（预算/待核对/快递/证件/保单/用药/订阅/租房）
  /// + 人群功能提醒（错题复习/发薪日/信用卡/余额/通勤/限行/到期交接/手工违章）。
  /// 仅本机汇总，不改变原有优先级与快捷固定/最近使用/功能地图入口。
  static List<ProactiveHint> proactiveHints({
    required DateTime now,
    String? monthKey,
    List<Map<String, dynamic>> budgets = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> transactions = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> packages = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> certificates = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> medications = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> subscriptions = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> rentalContracts = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> insurancePolicies =
        const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> vehicles = const <Map<String, dynamic>>[],
    Map<String, String> vehiclePresetOverrides = const <String, String>{},
    int pendingTxnCount = 0,
    int localReviewCount = 0,
    List<Map<String, dynamic>> mistakes = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> workReminders = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> handoverNotes = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> vehicleViolations =
        const <Map<String, dynamic>>[],
  }) {
    final base = buildProactiveHints(
      now: now,
      monthKey: monthKey,
      budgets: budgets,
      transactions: transactions,
      packages: packages,
      certificates: certificates,
      medications: medications,
      subscriptions: subscriptions,
      rentalContracts: rentalContracts,
      insurancePolicies: insurancePolicies,
      vehicles: vehicles,
      vehiclePresetOverrides: vehiclePresetOverrides,
      pendingTxnCount: pendingTxnCount,
      localReviewCount: localReviewCount,
    );
    final extra = buildPopulationHints(
      now: now,
      mistakes: mistakes,
      workReminders: workReminders,
      handoverNotes: handoverNotes,
      vehicleViolations: vehicleViolations,
    );
    return mergeProactiveHints(base, extra);
  }

  final Map<String, List<Map<String, dynamic>>> _items =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, Set<String>> _pendingUpserts = <String, Set<String>>{};
  final Map<String, Set<String>> _pendingDeletes = <String, Set<String>>{};
  final Map<String, String?> _lastError = <String, String?>{};
  final Set<String> _loaded = <String>{};
  bool _disposed = false;
  int _idSeq = 0;

  // ---------------------------------------------------------------------------
  // 缓存 key
  // ---------------------------------------------------------------------------

  static String cacheKeyFor(String path) => 'lp_cache_${_safe(path)}_v1';
  static String pendingUpsertKeyFor(String path) =>
      'lp_pending_${_safe(path)}_v1';
  static String pendingDeleteKeyFor(String path) =>
      'lp_deleted_${_safe(path)}_v1';

  static String _safe(String path) => path.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<SharedPreferences?> _prefs() async {
    try {
      final loader = prefsLoader;
      if (loader != null) return await loader();
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 读取
  // ---------------------------------------------------------------------------

  String? lastErrorOf(String path) => _lastError[path];

  bool isPendingSync(String path, String id) =>
      _pendingUpserts[path]?.contains(id) ?? false;

  bool isPendingDelete(String path, String id) =>
      _pendingDeletes[path]?.contains(id) ?? false;

  /// 未软删的行（按 updated_at / created_at 倒序，其次按 id 倒序）。
  List<Map<String, dynamic>> items(String path) {
    final list = (_items[path] ?? const <Map<String, dynamic>>[])
        .where((r) => !_isDeleted(r))
        .map((r) => Map<String, dynamic>.from(r))
        .toList();
    list.sort((a, b) {
      final at = (a['updated_at'] ?? a['created_at'] ?? '').toString();
      final bt = (b['updated_at'] ?? b['created_at'] ?? '').toString();
      final c = bt.compareTo(at);
      return c != 0 ? c : _idOf(b).compareTo(_idOf(a));
    });
    return list;
  }

  Map<String, dynamic>? byId(String path, String id) {
    for (final r in _items[path] ?? const <Map<String, dynamic>>[]) {
      if (_idOf(r) == id) return Map<String, dynamic>.from(r);
    }
    return null;
  }

  /// 加载指定资源（默认全部 7 个）：先读本地缓存，再在线拉取；失败保留缓存并记录 lastError。
  Future<void> load({bool force = false, Iterable<String>? paths}) async {
    final wanted = paths == null
        ? kLifePlannerResources
        : paths.where(kLifePlannerResources.contains).toList();
    final targets = wanted.where((p) => force || !_loaded.contains(p)).toList();
    if (targets.isEmpty) return;
    final prefs = await _prefs();
    for (final path in targets) {
      if (!_loaded.contains(path)) {
        _restoreCacheSync(path, prefs);
      }
    }
    _notify();
    for (final path in targets) {
      if (debugList == null && !state.isConfigured) {
        // 离线优先：仅使用本地缓存，不报错、不标 lastError。
        _lastError[path] = null;
        _loaded.add(path);
        continue;
      }
      try {
        final fetched = debugList != null
            ? await debugList!(path)
            : await state.client.listResource(path);
        _mergeFetched(path, fetched);
        _lastError[path] = null;
        _loaded.add(path);
        await _persist(path, prefs);
        _notify();
      } catch (e) {
        _lastError[path] = _readable(e);
        _loaded.add(path);
        _notify();
      }
    }
  }

  void _restoreCacheSync(String path, SharedPreferences? prefs) {
    if (prefs == null) return;
    try {
      final raw = prefs.getString(cacheKeyFor(path));
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _items[path] = decoded
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
      }
      _pendingUpserts[path] =
          (prefs.getStringList(pendingUpsertKeyFor(path)) ?? const <String>[])
              .toSet();
      _pendingDeletes[path] =
          (prefs.getStringList(pendingDeleteKeyFor(path)) ?? const <String>[])
              .toSet();
    } catch (_) {
      // 坏缓存忽略，保持空列表。
    }
  }

  void _mergeFetched(String path, List<Map<String, dynamic>> fetched) {
    final pendingU = _pendingUpserts[path] ?? <String>{};
    final pendingD = _pendingDeletes[path] ?? <String>{};
    final byId = <String, Map<String, dynamic>>{};
    for (final row in fetched) {
      final id = _idOf(row);
      if (id.isEmpty) continue;
      if (pendingD.contains(id) || pendingU.contains(id)) continue;
      if (_isDeleted(row)) continue;
      byId[id] = Map<String, dynamic>.from(row);
    }
    // 本地尚未同步成功的离线写优先保留（离线优先）。
    for (final row in _items[path] ?? const <Map<String, dynamic>>[]) {
      final id = _idOf(row);
      if (id.isNotEmpty && pendingU.contains(id)) byId[id] = row;
    }
    _items[path] = byId.values.toList();
  }

  // ---------------------------------------------------------------------------
  // 写入
  // ---------------------------------------------------------------------------

  /// 新建/编辑一行：乐观写入本地+缓存 → 在线写服务端（离线时仅本地并标记 pendingSync）。
  /// 在线写失败会回滚本地并抛出 [LifePlannerException]。
  Future<Map<String, dynamic>> save(
    String path,
    Map<String, dynamic> row,
  ) async {
    final doc = Map<String, dynamic>.from(row);
    var id = (doc['id'] ?? '').toString().trim();
    if (id.isEmpty) {
      id = 'lp-$path-${DateTime.now().microsecondsSinceEpoch}-${_idSeq++}';
      doc['id'] = id;
    }
    if ((doc['owner_id'] ?? '').toString().trim().isEmpty) {
      final me = (state.currentMember?['id'] ?? '').toString().trim();
      if (me.isNotEmpty) doc['owner_id'] = me;
    }
    final list = _items.putIfAbsent(path, () => <Map<String, dynamic>>[]);
    final oldIndex = list.indexWhere((e) => _idOf(e) == id);
    final snapshot =
        oldIndex >= 0 ? Map<String, dynamic>.from(list[oldIndex]) : null;
    if (oldIndex >= 0) {
      list[oldIndex] = doc;
    } else {
      list.insert(0, doc);
    }
    _pendingDeletes[path]?.remove(id);
    _notify();
    final prefs = await _prefs();
    await _persist(path, prefs);

    try {
      Map<String, dynamic>? saved;
      if (debugUpsert != null) {
        saved = await debugUpsert!(path, Map<String, dynamic>.from(doc));
      } else if (state.isConfigured) {
        saved = await state.client.upsertResource(
          path,
          Map<String, dynamic>.from(doc),
        );
      } else {
        // 离线：保留本地并标记待同步。
        _pendingUpserts.putIfAbsent(path, () => <String>{}).add(id);
        await _persistPending(path, prefs);
        _notify();
        return Map<String, dynamic>.from(doc);
      }
      var result = Map<String, dynamic>.from(doc);
      final merged = _extractSavedRow(saved);
      if (merged != null) {
        result = <String, dynamic>{...doc, ...merged, 'id': id};
        final idx = list.indexWhere((e) => _idOf(e) == id);
        if (idx >= 0) {
          list[idx] = result;
        } else {
          list.insert(0, result);
        }
      }
      _pendingUpserts[path]?.remove(id);
      _lastError[path] = null;
      await _persist(path, prefs);
      await _persistPending(path, prefs);
      _notify();
      return Map<String, dynamic>.from(result);
    } catch (e) {
      // 回滚本地乐观值。
      final idx = list.indexWhere((el) => _idOf(el) == id);
      if (snapshot != null) {
        if (idx >= 0) {
          list[idx] = snapshot;
        } else {
          final at = oldIndex < 0
              ? 0
              : (oldIndex > list.length ? list.length : oldIndex);
          list.insert(at, snapshot);
        }
      } else if (idx >= 0) {
        list.removeAt(idx);
      }
      _lastError[path] = _readable(e);
      await _persist(path, prefs);
      _notify();
      throw LifePlannerException(_readable(e));
    }
  }

  /// 删除一行：乐观移除 → 在线删除（离线时仅本地并记录待删除）。失败回滚并抛错。
  Future<void> delete(String path, String id) async {
    final list = _items.putIfAbsent(path, () => <Map<String, dynamic>>[]);
    final oldIndex = list.indexWhere((e) => _idOf(e) == id);
    final snapshot =
        oldIndex >= 0 ? Map<String, dynamic>.from(list[oldIndex]) : null;
    if (oldIndex >= 0) list.removeAt(oldIndex);
    _notify();
    final prefs = await _prefs();
    await _persist(path, prefs);

    try {
      if (debugDelete != null) {
        await debugDelete!(path, id);
      } else if (state.isConfigured) {
        await state.client.deleteResource(path, id);
      } else {
        _pendingUpserts[path]?.remove(id);
        _pendingDeletes.putIfAbsent(path, () => <String>{}).add(id);
        await _persistPending(path, prefs);
        _notify();
        return;
      }
      _pendingUpserts[path]?.remove(id);
      _pendingDeletes[path]?.remove(id);
      _lastError[path] = null;
      await _persist(path, prefs);
      await _persistPending(path, prefs);
      _notify();
    } catch (e) {
      if (snapshot != null) {
        final at = oldIndex < 0
            ? 0
            : (oldIndex > list.length ? list.length : oldIndex);
        list.insert(at, snapshot);
      }
      _lastError[path] = _readable(e);
      await _persist(path, prefs);
      _notify();
      throw LifePlannerException(_readable(e));
    }
  }

  // ---------------------------------------------------------------------------
  // 持久化 / 辅助
  // ---------------------------------------------------------------------------

  Future<void> _persist(String path, SharedPreferences? prefs) async {
    if (prefs == null) return;
    try {
      await prefs.setString(
        cacheKeyFor(path),
        jsonEncode(_items[path] ?? const <Map<String, dynamic>>[]),
      );
    } catch (_) {}
  }

  Future<void> _persistPending(String path, SharedPreferences? prefs) async {
    if (prefs == null) return;
    try {
      await prefs.setStringList(
        pendingUpsertKeyFor(path),
        (_pendingUpserts[path] ?? const <String>{}).toList(),
      );
      await prefs.setStringList(
        pendingDeleteKeyFor(path),
        (_pendingDeletes[path] ?? const <String>{}).toList(),
      );
    } catch (_) {}
  }

  static String _idOf(Map<String, dynamic> row) =>
      (row['id'] ?? '').toString().trim();

  static bool _isDeleted(Map<String, dynamic> row) {
    final d = (row['deleted_at'] ?? '').toString().trim();
    return d.isNotEmpty && d != 'null' && d != '0';
  }

  static Map<String, dynamic>? _extractSavedRow(
    Map<String, dynamic>? response,
  ) {
    if (response == null) return null;
    final row = response['row'];
    if (row is Map) return Map<String, dynamic>.from(row);
    if ((response['id'] ?? '').toString().trim().isNotEmpty) {
      return Map<String, dynamic>.from(response);
    }
    return null;
  }

  static String _readable(Object e) {
    if (e is LifePlannerException) return e.message;
    if (e is ApiException) {
      final m = e.message.trim();
      return m.isEmpty ? '操作失败（HTTP ${e.statusCode}）' : m;
    }
    if (e is SocketException || e is TimeoutException) {
      return '网络不可用，请稍后重试';
    }
    final raw = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '').trim();
    if (raw.toLowerCase().contains('timeout') ||
        raw.toLowerCase().contains('socket')) {
      return '网络不可用，请稍后重试';
    }
    return raw.isEmpty ? '操作失败，请稍后重试' : raw;
  }
}
