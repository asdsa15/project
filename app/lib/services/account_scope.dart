import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 一个已验证归属的账号分区身份：服务端入口 + 实例标识 + 成员。
class ConfirmedIdentity {
  const ConfirmedIdentity({
    required this.baseUrl,
    required this.memberId,
    required this.instanceId,
  });

  /// 归一化后的服务端入口。
  final String baseUrl;

  /// 成员 ID（服务端认证确定）。
  final String memberId;

  /// 服务端实例标识；旧服务端未提供时为空字符串。
  final String instanceId;

  String get scopeKey => AccountScope.scopeKeyFor(
    serverUrl: baseUrl,
    memberId: memberId,
    instanceId: instanceId,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'base_url': baseUrl,
    'member_id': memberId,
    'instance_id': instanceId,
  };

  static ConfirmedIdentity? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final base = AccountScope.normalizeServerUrl(
      (raw['base_url'] ?? '').toString(),
    );
    final memberId = (raw['member_id'] ?? '').toString().trim();
    if (base.isEmpty || memberId.isEmpty) return null;
    return ConfirmedIdentity(
      baseUrl: base,
      memberId: memberId,
      instanceId: (raw['instance_id'] ?? '').toString().trim(),
    );
  }
}

/// 旧数据迁移/封存的结果。
class ScopeAdoptResult {
  const ScopeAdoptResult({
    required this.migratedKeys,
    required this.sealedKeys,
    required this.skipped,
  });

  /// 已复制到当前账号分区的旧 key 数量。
  final int migratedKeys;

  /// 因归属不明或目标分区已有数据而被封存的旧 key 数量。
  final int sealedKeys;

  /// 未处理的 key 数量（不存在/不入管）。
  final int skipped;

  bool get isEmpty => migratedKeys == 0 && sealedKeys == 0;
}

/// 账号本地数据作用域（P0-A §3.2.3）。
///
/// 本地偏好缓存、同步游标与发件箱按「已验证实例 + 成员」隔离：
/// - 作用域键 = `归一化入口|实例标识|成员ID`，实例缺失时用 [unverifiedInstance]
///   占位，按独立配置隔离，不按同名成员猜测；
/// - SharedPreferences 里的数据使用 `acct_<scopeId>::<原 key>` 存放；
/// - 旧版本未分区的全局 key 在迁移有歧义时封存（改名保留值 + 索引登记），
///   提供恢复入口，不直接删除。
class AccountScope {
  AccountScope._();

  /// 最近一次已确认身份（按服务端入口记录），供离线首启只读上次归属分区。
  static const String identityPrefsKey = 'account_identity_v1';

  /// 作用域键 → scopeId 的索引（诊断用，不含密钥）。
  static const String indexPrefsKey = 'account_scope_index_v1';

  /// 被封存的旧 key 索引。
  static const String sealedIndexPrefsKey = 'sealed_legacy_index_v1';

  /// 旧缓存迁移记录（scopeId → 已迁入的 key 列表）。
  static const String legacyAdoptedPrefsKey = 'legacy_adopted_v1';

  /// 服务端未提供实例标识时的占位值。
  static const String unverifiedInstance = 'noinstance';

  static const String _scopedPrefix = 'acct_';
  static const String _scopedSeparator = '::';
  static const String _sealedPrefix = 'sealed_legacy_';

  /// 与现有聊天队列保持一致的入口归一化（去首尾空白、去尾斜杠、小写）。
  static String normalizeServerUrl(String raw) {
    var u = raw.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    return u.toLowerCase();
  }

  /// 作用域键：`入口|实例|成员`。成员为空时抛 [ArgumentError]。
  static String scopeKeyFor({
    required String serverUrl,
    required String memberId,
    String? instanceId,
  }) {
    final base = normalizeServerUrl(serverUrl);
    final member = memberId.trim();
    if (member.isEmpty) {
      throw ArgumentError('memberId 不能为空');
    }
    final inst = (instanceId ?? '').trim();
    return '$base|${inst.isEmpty ? unverifiedInstance : inst}|$member';
  }

  /// 稳定的短 scopeId（32 位 FNV-1a 十六进制），用于 prefs key 前缀与本地库 scope 字段。
  static String scopeIdOf(String scopeKey) {
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(scopeKey)) {
      hash = ((hash ^ byte) * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  /// 当前账号分区在 prefs 中使用的 key。
  static String scopedKey(String baseKey, String scopeId) =>
      '$_scopedPrefix$scopeId$_scopedSeparator$baseKey';

  /// 从 scoped key 还原原始 key；不是 scoped key 返回 null。
  static String? baseKeyOf(String key) {
    if (!key.startsWith(_scopedPrefix)) return null;
    final idx = key.indexOf(_scopedSeparator);
    if (idx < 0) return null;
    return key.substring(idx + _scopedSeparator.length);
  }

  static bool isScopedKey(String key) => baseKeyOf(key) != null;

  // ---------------------------------------------------------------------------
  // 已确认身份
  // ---------------------------------------------------------------------------

  static Map<String, dynamic> _readMap(
    SharedPreferences prefs,
    String key,
  ) {
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
    } catch (_) {}
    return <String, dynamic>{};
  }

  /// 某入口最近一次确认的账号身份；没有则 null。
  static ConfirmedIdentity? lastConfirmedFor(
    SharedPreferences prefs,
    String serverUrl,
  ) {
    final base = normalizeServerUrl(serverUrl);
    if (base.isEmpty) return null;
    final map = _readMap(prefs, identityPrefsKey);
    return ConfirmedIdentity.tryParse(map[base]);
  }

  /// 记录一次已确认身份（`/api/me` 成功后调用）。
  static Future<ConfirmedIdentity> rememberConfirmed(
    SharedPreferences prefs, {
    required String serverUrl,
    required String memberId,
    String? instanceId,
  }) async {
    final identity = ConfirmedIdentity(
      baseUrl: normalizeServerUrl(serverUrl),
      memberId: memberId.trim(),
      instanceId: (instanceId ?? '').trim(),
    );
    final map = _readMap(prefs, identityPrefsKey);
    map[identity.baseUrl] = identity.toJson();
    await prefs.setString(identityPrefsKey, jsonEncode(map));

    final index = _readMap(prefs, indexPrefsKey);
    final scopeKey = identity.scopeKey;
    index[scopeIdOf(scopeKey)] = <String, dynamic>{
      'scope': scopeKey,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };
    await prefs.setString(indexPrefsKey, jsonEncode(index));
    return identity;
  }

  /// 退出/清空账号后去掉「最近确认」记录（分区数据本身保留，可找回）。
  static Future<void> forgetConfirmedFor(
    SharedPreferences prefs,
    String serverUrl,
  ) async {
    final base = normalizeServerUrl(serverUrl);
    final map = _readMap(prefs, identityPrefsKey);
    if (map.remove(base) != null) {
      await prefs.setString(identityPrefsKey, jsonEncode(map));
    }
  }

  /// 该入口是否存在与目标作用域不同的已确认身份（用于判断旧数据归属是否有歧义）。
  static bool hasConflictingConfirmedFor(
    SharedPreferences prefs,
    String serverUrl,
    String targetScopeKey,
  ) {
    final last = lastConfirmedFor(prefs, serverUrl);
    if (last != null && last.scopeKey != targetScopeKey) return true;
    return false;
  }

  // ---------------------------------------------------------------------------
  // 旧全局 key 的发现、迁移与封存
  // ---------------------------------------------------------------------------

  /// 旧版本未分区的账号业务缓存 key（不包含密钥类 key）。
  static List<String> discoverLegacyAccountKeys(SharedPreferences prefs) {
    final keys = prefs
        .getKeys()
        .where(
          (k) =>
              k.startsWith('cache_') ||
              k.startsWith('ai_last_') ||
              k.startsWith('insight_') ||
              k == 'last_sync_time' ||
              k == 'outbox_v1' ||
              k == 'sync_cursor_v1' ||
              k == 'offline_bill_import_queue_v1',
        )
        .toList()
      ..sort();
    return keys;
  }

  /// 把旧 key 复制到当前账号分区；目标分区为空且归属明确时才迁移，否则封存。
  ///
  /// - [allowAdopt] 由调用方判断「旧数据归属明确」（例如首次接入分区、
  ///   没有其他已确认身份、当前分区尚无数据）。为 false 时全部封存。
  /// - 旧 key 的值按原类型复制，复制完成后才移除旧 key。
  static Future<ScopeAdoptResult> adoptLegacyKeys(
    SharedPreferences prefs, {
    required String scopeKey,
    required Iterable<String> baseKeys,
    bool allowAdopt = true,
  }) async {
    final scopeId = scopeIdOf(scopeKey);
    final existing = baseKeys.where(prefs.containsKey).toList();
    if (existing.isEmpty) {
      return const ScopeAdoptResult(migratedKeys: 0, sealedKeys: 0, skipped: 0);
    }
    final targetHasData = existing.any(
      (k) => prefs.containsKey(scopedKey(k, scopeId)),
    );
    if (!allowAdopt || targetHasData) {
      final sealed = await sealLegacyKeys(
        prefs,
        baseKeys: existing,
        reason: allowAdopt ? 'target_has_data' : 'ambiguous_owner',
        scopeKey: scopeKey,
      );
      return ScopeAdoptResult(
        migratedKeys: 0,
        sealedKeys: sealed.length,
        skipped: baseKeys.length - existing.length,
      );
    }
    var migrated = 0;
    for (final baseKey in existing) {
      final value = prefs.get(baseKey);
      if (value == null) continue;
      final dest = scopedKey(baseKey, scopeId);
      await _writeTyped(prefs, dest, value);
      await prefs.remove(baseKey);
      migrated++;
    }
    final adopted = _readMap(prefs, legacyAdoptedPrefsKey);
    adopted[scopeId] = <String, dynamic>{
      'scope': scopeKey,
      'keys': existing,
      'adopted_at': DateTime.now().toUtc().toIso8601String(),
    };
    await prefs.setString(legacyAdoptedPrefsKey, jsonEncode(adopted));
    return ScopeAdoptResult(
      migratedKeys: migrated,
      sealedKeys: 0,
      skipped: baseKeys.length - existing.length,
    );
  }

  /// 封存旧 key：原值按类型另存为 `sealed_legacy_<...>`，移除旧 key 并登记索引。
  /// 返回 `原 key → 封存 key` 映射，便于恢复。
  static Future<Map<String, String>> sealLegacyKeys(
    SharedPreferences prefs, {
    required Iterable<String> baseKeys,
    required String reason,
    String scopeKey = '',
  }) async {
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    final index = _readSealedIndex(prefs);
    final sealed = <String, String>{};
    for (final baseKey in baseKeys) {
      if (!prefs.containsKey(baseKey)) continue;
      final value = prefs.get(baseKey);
      if (value == null) continue;
      final sealedKey = '$_sealedPrefix${stamp}_${sealed.length}_$baseKey';
      await _writeTyped(prefs, sealedKey, value);
      await prefs.remove(baseKey);
      index.add(<String, dynamic>{
        'original': baseKey,
        'sealed': sealedKey,
        'reason': reason,
        'scope': scopeKey,
        'sealed_at': DateTime.now().toUtc().toIso8601String(),
      });
      sealed[baseKey] = sealedKey;
    }
    if (sealed.isNotEmpty) {
      await prefs.setString(sealedIndexPrefsKey, jsonEncode(index));
    }
    return sealed;
  }

  static List<Map<String, dynamic>> _readSealedIndex(
    SharedPreferences prefs,
  ) {
    final raw = prefs.getString(sealedIndexPrefsKey);
    if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => Map.from(e).map((k, v) => MapEntry(k.toString(), v)))
            .toList();
      }
    } catch (_) {}
    return <Map<String, dynamic>>[];
  }

  /// 封存索引（供诊断页/恢复入口展示）。
  static List<Map<String, dynamic>> sealedIndex(SharedPreferences prefs) =>
      List<Map<String, dynamic>>.unmodifiable(_readSealedIndex(prefs));

  /// 恢复最近一次封存的旧 key：原 key 不存在（或 [overwrite]）时写回原值。
  static Future<bool> restoreSealedKey(
    SharedPreferences prefs,
    String original, {
    bool overwrite = false,
  }) async {
    final index = _readSealedIndex(prefs);
    var found = -1;
    for (var i = index.length - 1; i >= 0; i--) {
      if (index[i]['original'] == original) {
        found = i;
        break;
      }
    }
    if (found < 0) return false;
    final entry = index[found];
    final sealedKey = entry['sealed']?.toString() ?? '';
    final value = prefs.get(sealedKey);
    if (sealedKey.isEmpty || value == null) return false;
    if (!overwrite && prefs.containsKey(original)) return false;
    await _writeTyped(prefs, original, value);
    await prefs.remove(sealedKey);
    index.removeAt(found);
    await prefs.setString(sealedIndexPrefsKey, jsonEncode(index));
    return true;
  }

  static Future<void> _writeTyped(
    SharedPreferences prefs,
    String key,
    Object value,
  ) async {
    if (value is String) {
      await prefs.setString(key, value);
    } else if (value is bool) {
      await prefs.setBool(key, value);
    } else if (value is int) {
      await prefs.setInt(key, value);
    } else if (value is double) {
      await prefs.setDouble(key, value);
    } else if (value is List) {
      await prefs.setStringList(key, value.map((e) => e.toString()).toList());
    } else {
      await prefs.setString(key, jsonEncode(value));
    }
  }
}

/// 按当前账号分区读写 SharedPreferences 的轻量视图。
///
/// [scopeId] 为空（尚未确认归属/旧版测试环境）时直接使用原始 key，保持旧行为。
class ScopedPrefs {
  const ScopedPrefs(this.prefs, this.scopeId);

  final SharedPreferences prefs;
  final String scopeId;

  String key(String baseKey) =>
      scopeId.isEmpty ? baseKey : AccountScope.scopedKey(baseKey, scopeId);

  String? getString(String baseKey) => prefs.getString(key(baseKey));

  List<String>? getStringList(String baseKey) =>
      prefs.getStringList(key(baseKey));

  bool? getBool(String baseKey) => prefs.getBool(key(baseKey));

  int? getInt(String baseKey) => prefs.getInt(key(baseKey));

  double? getDouble(String baseKey) => prefs.getDouble(key(baseKey));

  bool containsKey(String baseKey) => prefs.containsKey(key(baseKey));

  Future<bool> setString(String baseKey, String value) =>
      prefs.setString(key(baseKey), value);

  Future<bool> setStringList(String baseKey, List<String> value) =>
      prefs.setStringList(key(baseKey), value);

  Future<bool> setBool(String baseKey, bool value) =>
      prefs.setBool(key(baseKey), value);

  Future<bool> setInt(String baseKey, int value) =>
      prefs.setInt(key(baseKey), value);

  Future<bool> setDouble(String baseKey, double value) =>
      prefs.setDouble(key(baseKey), value);

  Future<bool> remove(String baseKey) => prefs.remove(key(baseKey));
}
