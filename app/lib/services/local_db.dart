// LifeOS v2.0 · Drift 本地离线库（渐进迁移，方案 §5.3 / §6 T22 / §7 Batch 7）。
//
// 设计要点：
//  - 不依赖 build_runner / drift_dev：直接用 drift 2.36 的运行时 SQL
//    （`customStatement` / `customSelect` + `NativeDatabase`），表结构手写 DDL；
//  - 三张表 `transactions` / `family_messages` / `trips` 的列与 AppState 现有
//    JSON 字段、服务端 `schema.sql` 对齐，并保留 `raw_json` 原始行防止丢字段；
//  - 首次启动从旧 SharedPreferences 缓存（`cache_transactions` / `cache_messages`
//    / `cache_trips`）做一次性迁移：先全量解析/规范化 → 单事务写入 → 行数 +
//    关键字段校验 → 成功后写 `local_db_migrated_v1=true`；任一步失败则整体回滚、
//    保留旧缓存、写降级标记 `local_db_degraded_v1=true`，App 继续用旧缓存；
//  - 幂等：迁移成功后再次调用直接跳过；upsert 按 id `ON CONFLICT DO UPDATE`；
//  - 测试：`LocalDatabase.open(executor: NativeDatabase.memory())` 用真实 SQLite，
//    不依赖 path_provider / 平台通道。
//
// v2.1（P1-B §8 B）：三张业务表新增 `account_scope` 分区列 + 复合主键
// `(account_scope, id)`；新增 `resource_sync_state`（已提交水位/版本）与
// `local_tombstones`（显式墓碑）。`applyResourceDelta` 在单事务内完成
// upsert + 墓碑 + 水位提交；`sync*` 旧镜像受 `delta_managed` 标记与
// `observedCommitVersion` 守卫，禁止旧镜像晚到覆盖新事务。
// v1 旧库文件在 `ensureSchema` 中原地升级（数据保留、旧行 scope=`''`）。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart'
    show
        GeneratedDatabase,
        MigrationStrategy,
        QueryExecutor,
        QueryRow,
        Table,
        TableInfo,
        Variable;
import 'package:drift/native.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 旧缓存（SharedPreferences）→ drift 迁移失败时返回的降级目标。
const String kLegacyFallback = 'shared_preferences';

/// 迁移成功标记（bool）。
const String kLegacyMigratedFlagKey = 'local_db_migrated_v1';

/// 迁移版本号（string，当前为 `'1'`）。
const String kLegacyMigrationVersionKey = 'local_db_migration_version';

/// 迁移失败降级标记（bool）：true 时 App 应继续读旧缓存。
const String kLegacyDegradedFlagKey = 'local_db_degraded_v1';

/// 最近一次迁移失败原因（string，供诊断/设置页展示）。
const String kLegacyDegradedReasonKey = 'local_db_degraded_reason_v1';

/// 当前迁移版本。
const String kLegacyMigrationVersion = '1';

/// drift 库内元数据键：已完成的旧缓存迁移版本。
const String _kMetaLegacyMigrated = 'legacy_migrated_v1';

/// 三张业务表的表名（同时也是 `applyResourceDelta` 的 resource 取值）。
const List<String> _kCanonicalTables = <String>[
  'transactions',
  'family_messages',
  'trips',
];

/// 旧镜像关闭标记（`local_meta` 键前缀）：某个 `(scope, resource)` 一旦由
/// [LocalDatabase.applyResourceDelta] 写入过，就置位并持久化，此后旧镜像
/// `sync*` 对该 `(scope, resource)` 不再写入（除非 `resetResourceState`
/// 显式 `clearDeltaManaged: true`）。
const String _kDeltaManagedPrefix = 'delta_managed';
const String _kDeltaManagedOn = '1';

String _deltaManagedKey(String scope, String resource) =>
    '$_kDeltaManagedPrefix:$resource:$scope';

/// 本地数据非法（缺 id、金额非法、JSON 损坏等）——迁移会回退到旧缓存。
class LocalDataException implements Exception {
  const LocalDataException(this.message);

  final String message;

  @override
  String toString() => 'LocalDataException: $message';
}

// -----------------------------------------------------------------------------
// 列定义（顺序 = INSERT 占位符顺序；与 DDL 保持一致）
// -----------------------------------------------------------------------------

const List<String> _kTransactionColumns = <String>[
  'id',
  'owner_id',
  'amount',
  'type',
  'category',
  'trip_id',
  'source',
  'dedup_hash',
  'confirm_status',
  'note',
  'split_json',
  'kind',
  'counterparty',
  'related_txn_no',
  'is_shared',
  'occurred_at',
  'created_at',
  'updated_at',
  'deleted_at',
  'raw_json',
];

const List<String> _kMessageColumns = <String>[
  'id',
  'owner_id',
  'author_name',
  'content',
  'image_url',
  'is_pinned',
  'seq',
  'pinned_by',
  'pinned_at',
  'edited_at',
  'reply_to_id',
  'mentions_json',
  'linked_entity_type',
  'linked_entity_id',
  'created_at',
  'updated_at',
  'deleted_at',
  'raw_json',
];

const List<String> _kTripColumns = <String>[
  'id',
  'owner_id',
  'city_name',
  'province',
  'country',
  'lat',
  'lng',
  'start_date',
  'end_date',
  'notes',
  'photo_urls_json',
  'visibility',
  'rev',
  'companion_ids_json',
  'created_at',
  'updated_at',
  'deleted_at',
  'raw_json',
];

const List<String> _kTransactionLegacyKeys = <String>[
  'cache_transactions',
  'lifeos_transactions',
];

const List<String> _kMessageLegacyKeys = <String>[
  'cache_messages',
  'cache_family_messages',
  'lifeos_family_messages',
  'lifeos_messages',
];

const List<String> _kTripLegacyKeys = <String>['cache_trips', 'lifeos_trips'];

/// v2.1：三张业务表新增 `account_scope TEXT NOT NULL DEFAULT ''`，主键改为
/// 复合主键 `(account_scope, id)`，使同一服务端 id 可以在不同账号范围各自
/// 存在一份（不同 scope 互不可见）。旧库（v1，单列 `id` 主键、无 scope 列）
/// 在 [LocalDatabase.ensureSchema] 中通过建新表 → 拷数据（scope 记 `''`）→
/// 换名的方式原地升级，不丢数据。
String _createTransactionsTableSql(String name) => '''
CREATE TABLE IF NOT EXISTS $name (
  id TEXT NOT NULL,
  owner_id TEXT NOT NULL DEFAULT '',
  amount REAL NOT NULL DEFAULT 0,
  type TEXT NOT NULL DEFAULT 'expense',
  category TEXT NOT NULL DEFAULT '',
  trip_id TEXT,
  source TEXT NOT NULL DEFAULT 'manual',
  dedup_hash TEXT,
  confirm_status TEXT NOT NULL DEFAULT 'confirmed',
  note TEXT NOT NULL DEFAULT '',
  split_json TEXT,
  kind TEXT NOT NULL DEFAULT 'payment',
  counterparty TEXT,
  related_txn_no TEXT,
  is_shared INTEGER NOT NULL DEFAULT 0,
  occurred_at TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL DEFAULT '',
  deleted_at TEXT,
  raw_json TEXT NOT NULL DEFAULT '{}',
  account_scope TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (account_scope, id)
)''';

String _createFamilyMessagesTableSql(String name) => '''
CREATE TABLE IF NOT EXISTS $name (
  id TEXT NOT NULL,
  owner_id TEXT NOT NULL DEFAULT '',
  author_name TEXT NOT NULL DEFAULT '',
  content TEXT NOT NULL DEFAULT '',
  image_url TEXT,
  is_pinned INTEGER NOT NULL DEFAULT 0,
  seq INTEGER,
  pinned_by TEXT,
  pinned_at TEXT,
  edited_at TEXT,
  reply_to_id TEXT,
  mentions_json TEXT NOT NULL DEFAULT '[]',
  linked_entity_type TEXT,
  linked_entity_id TEXT,
  created_at TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL DEFAULT '',
  deleted_at TEXT,
  raw_json TEXT NOT NULL DEFAULT '{}',
  account_scope TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (account_scope, id)
)''';

String _createTripsTableSql(String name) => '''
CREATE TABLE IF NOT EXISTS $name (
  id TEXT NOT NULL,
  owner_id TEXT NOT NULL DEFAULT '',
  city_name TEXT NOT NULL DEFAULT '',
  province TEXT NOT NULL DEFAULT '',
  country TEXT NOT NULL DEFAULT '',
  lat REAL,
  lng REAL,
  start_date TEXT NOT NULL DEFAULT '',
  end_date TEXT,
  notes TEXT NOT NULL DEFAULT '',
  photo_urls_json TEXT NOT NULL DEFAULT '[]',
  visibility TEXT NOT NULL DEFAULT 'family',
  rev INTEGER NOT NULL DEFAULT 1,
  companion_ids_json TEXT NOT NULL DEFAULT '[]',
  created_at TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL DEFAULT '',
  deleted_at TEXT,
  raw_json TEXT NOT NULL DEFAULT '{}',
  account_scope TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (account_scope, id)
)''';

const Map<String, String Function(String)> _kCreateCanonicalSql =
    <String, String Function(String)>{
      'transactions': _createTransactionsTableSql,
      'family_messages': _createFamilyMessagesTableSql,
      'trips': _createTripsTableSql,
    };

/// 非业务表（键值元数据、资源同步水位/版本、显式墓碑）。
const List<String> _kAuxTableStatements = <String>[
  '''
CREATE TABLE IF NOT EXISTS local_meta (
  key TEXT PRIMARY KEY NOT NULL,
  value TEXT NOT NULL
)''',
  '''
CREATE TABLE IF NOT EXISTS resource_sync_state (
  scope TEXT NOT NULL,
  resource TEXT NOT NULL,
  after_seq INTEGER,
  next_cursor TEXT,
  upper_bound INTEGER,
  perm_version INTEGER,
  commit_version INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (scope, resource)
)''',
  '''
CREATE TABLE IF NOT EXISTS local_tombstones (
  scope TEXT NOT NULL,
  resource TEXT NOT NULL,
  row_key TEXT NOT NULL,
  deleted_at TEXT,
  version INTEGER,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (scope, resource, row_key)
)''',
];

const List<String> _kIndexStatements = <String>[
  'CREATE INDEX IF NOT EXISTS idx_transactions_owner_occurred '
      'ON transactions (owner_id, occurred_at)',
  'CREATE INDEX IF NOT EXISTS idx_transactions_deleted '
      'ON transactions (deleted_at)',
  'CREATE INDEX IF NOT EXISTS idx_family_messages_created '
      'ON family_messages (created_at)',
  'CREATE INDEX IF NOT EXISTS idx_trips_owner_start '
      'ON trips (owner_id, start_date)',
  'CREATE INDEX IF NOT EXISTS ix_transactions_scope '
      'ON transactions (account_scope)',
  'CREATE INDEX IF NOT EXISTS ix_family_messages_scope '
      'ON family_messages (account_scope)',
  'CREATE INDEX IF NOT EXISTS ix_trips_scope ON trips (account_scope)',
  'CREATE INDEX IF NOT EXISTS ix_local_tombstones_scope_resource '
      'ON local_tombstones (scope, resource)',
];

String _upsertSql(String table, List<String> columns) {
  final placeholders = List<String>.filled(columns.length, '?').join(', ');
  final assignments = columns
      .where((c) => c != 'id' && c != 'account_scope')
      .map((c) => '$c = excluded.$c')
      .join(', ');
  return 'INSERT INTO $table (${columns.join(', ')}) VALUES ($placeholders) '
      'ON CONFLICT(account_scope, id) DO UPDATE SET $assignments';
}

final Map<String, List<String>> _kCanonicalColumns = <String, List<String>>{
  'transactions': _kTransactionColumns,
  'family_messages': _kMessageColumns,
  'trips': _kTripColumns,
};

final Map<String, String> _kUpsertSql = <String, String>{
  for (final entry in _kCanonicalColumns.entries)
    entry.key: _upsertSql(entry.key, <String>[...entry.value, 'account_scope']),
};

// -----------------------------------------------------------------------------
// 对外数据类
// -----------------------------------------------------------------------------

/// 旧 SharedPreferences 缓存里读出的三张原始表（尚未规范化）。
class LegacySnapshot {
  const LegacySnapshot({
    required this.transactions,
    required this.familyMessages,
    required this.trips,
  });

  const LegacySnapshot.empty()
    : transactions = const [],
      familyMessages = const [],
      trips = const [];

  final List<Map<String, dynamic>> transactions;
  final List<Map<String, dynamic>> familyMessages;
  final List<Map<String, dynamic>> trips;

  bool get isEmpty =>
      transactions.isEmpty && familyMessages.isEmpty && trips.isEmpty;

  int get totalRows =>
      transactions.length + familyMessages.length + trips.length;
}

/// 各表行数（含软删行）；`active*` 为 `deleted_at IS NULL` 的行数。
class LocalCounts {
  const LocalCounts({
    required this.transactions,
    required this.activeTransactions,
    required this.familyMessages,
    required this.activeFamilyMessages,
    required this.trips,
    required this.activeTrips,
  });

  const LocalCounts.zero()
    : transactions = 0,
      activeTransactions = 0,
      familyMessages = 0,
      activeFamilyMessages = 0,
      trips = 0,
      activeTrips = 0;

  final int transactions;
  final int activeTransactions;
  final int familyMessages;
  final int activeFamilyMessages;
  final int trips;
  final int activeTrips;

  int get total => transactions + familyMessages + trips;

  Map<String, int> toJson() => <String, int>{
    'transactions': transactions,
    'activeTransactions': activeTransactions,
    'familyMessages': familyMessages,
    'activeFamilyMessages': activeFamilyMessages,
    'trips': trips,
    'activeTrips': activeTrips,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LocalCounts &&
          other.transactions == transactions &&
          other.activeTransactions == activeTransactions &&
          other.familyMessages == familyMessages &&
          other.activeFamilyMessages == activeFamilyMessages &&
          other.trips == trips &&
          other.activeTrips == activeTrips;

  @override
  int get hashCode => Object.hash(
    transactions,
    activeTransactions,
    familyMessages,
    activeFamilyMessages,
    trips,
    activeTrips,
  );

  @override
  String toString() =>
      'LocalCounts(transactions: $transactions/$activeTransactions active, '
      'familyMessages: $familyMessages/$activeFamilyMessages active, '
      'trips: $trips/$activeTrips active)';
}

/// 一次 [LocalDatabase.diff*] / `sync*` 的差异结果（均为 id 列表）。
class LocalDiff {
  const LocalDiff({
    required this.inserted,
    required this.updated,
    required this.unchanged,
    required this.missing,
  });

  const LocalDiff.empty()
    : inserted = const [],
      updated = const [],
      unchanged = const [],
      missing = const [];

  /// 库中不存在、需要插入的 id。
  final List<String> inserted;

  /// 已存在且关键列有变化、需要覆盖的 id。
  final List<String> updated;

  /// 已存在且完全一致的 id。
  final List<String> unchanged;

  /// 库中存在、但本次列表中已不存在的 id（未自动删除；`sync*(softDeleteMissing: true)` 会软删）。
  final List<String> missing;

  bool get hasChanges => inserted.isNotEmpty || updated.isNotEmpty || missing.isNotEmpty;

  Map<String, List<String>> toJson() => <String, List<String>>{
    'inserted': inserted,
    'updated': updated,
    'unchanged': unchanged,
    'missing': missing,
  };

  @override
  String toString() =>
      'LocalDiff(inserted: $inserted, updated: $updated, '
      'unchanged: ${unchanged.length}, missing: $missing)';
}

/// `(scope, resource)` 已提交的同步水位 / 版本（`resource_sync_state` 一行）。
///
/// 只在完整且已核验的提交（[LocalDatabase.applyResourceDelta] 事务提交成功）
/// 之后写入；部分分页不会写水位。
class ResourceSyncState {
  const ResourceSyncState({
    required this.scope,
    required this.resource,
    required this.afterSeq,
    required this.nextCursor,
    required this.upperBound,
    required this.permVersion,
    required this.commitVersion,
    required this.updatedAt,
  });

  final String scope;
  final String resource;
  final int? afterSeq;
  final String? nextCursor;
  final int? upperBound;
  final int? permVersion;
  final int commitVersion;
  final String updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'scope': scope,
    'resource': resource,
    'afterSeq': afterSeq,
    'nextCursor': nextCursor,
    'upperBound': upperBound,
    'permVersion': permVersion,
    'commitVersion': commitVersion,
    'updatedAt': updatedAt,
  };

  @override
  String toString() =>
      'ResourceSyncState($scope/$resource afterSeq=$afterSeq '
      'nextCursor=$nextCursor upperBound=$upperBound '
      'permVersion=$permVersion commitVersion=$commitVersion)';
}

/// 一次 `applyResourceDelta` / 旧镜像 `sync*` 的提交结果。
class LocalCommitResult {
  const LocalCommitResult({
    required this.applied,
    this.upserted = 0,
    this.deleted = 0,
    this.tombstones = 0,
    this.commitVersion = 0,
    this.skipReason,
  });

  /// 是否真正写入；旧镜像被守卫跳过时为 false。
  final bool applied;

  /// 本次写入为活跃（`deleted_at` 为空）的入参行数。
  final int upserted;

  /// 本次被软删的行数（入参自带 `deleted_at` 的行 + `replace` 快照缺失的行）。
  final int deleted;

  /// 本次插入/更新的墓碑条数。
  final int tombstones;

  /// 提交后的 `commit_version`；被跳过时为当前（未变化的）版本。
  final int commitVersion;

  /// 跳过原因（`'delta_managed'` / `'superseded_by_delta'`），写入时为 null。
  final String? skipReason;

  Map<String, Object?> toJson() => <String, Object?>{
    'applied': applied,
    'upserted': upserted,
    'deleted': deleted,
    'tombstones': tombstones,
    'commitVersion': commitVersion,
    'skipReason': skipReason,
  };

  @override
  String toString() =>
      'LocalCommitResult(applied: $applied, upserted: $upserted, '
      'deleted: $deleted, tombstones: $tombstones, '
      'commitVersion: $commitVersion, skipReason: $skipReason)';
}

/// [LocalDatabase.verifyMigration] 的结果。
class MigrationVerification {
  const MigrationVerification({
    required this.ok,
    this.issues = const <String>[],
    this.checkedFields = 0,
  });

  final bool ok;
  final List<String> issues;

  /// 实际比对的字段数（行数 × 列数）。
  final int checkedFields;
}

/// [LocalDatabase.migrateFromLegacy] 的结果。
///
/// 成功：`{ok: true, fallback: null, counts: {...}}`；
/// 幂等跳过：`{ok: true, skipped: true, ...}`；
/// 失败：`{ok: false, fallback: 'shared_preferences', reason: '...'}`。
class MigrationResult {
  const MigrationResult({
    required this.ok,
    this.skipped = false,
    this.fallback,
    this.reason,
    this.counts = const LocalCounts.zero(),
    this.migratedTransactions = 0,
    this.migratedFamilyMessages = 0,
    this.migratedTrips = 0,
  });

  const MigrationResult.skipped({required this.counts})
    : ok = true,
      skipped = true,
      fallback = null,
      reason = null,
      migratedTransactions = 0,
      migratedFamilyMessages = 0,
      migratedTrips = 0;

  const MigrationResult.failed({
    required this.reason,
    this.counts = const LocalCounts.zero(),
  }) : ok = false,
       skipped = false,
       fallback = kLegacyFallback,
       migratedTransactions = 0,
       migratedFamilyMessages = 0,
       migratedTrips = 0;

  final bool ok;
  final bool skipped;

  /// 失败时为 `'shared_preferences'`；成功/跳过时为 null。
  final String? fallback;

  final String? reason;
  final LocalCounts counts;

  /// 本次实际写入（规范化去重后）的行数。
  final int migratedTransactions;
  final int migratedFamilyMessages;
  final int migratedTrips;

  bool get degraded => !ok;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'skipped': skipped,
    'fallback': fallback,
    'reason': reason,
    'migratedTransactions': migratedTransactions,
    'migratedFamilyMessages': migratedFamilyMessages,
    'migratedTrips': migratedTrips,
    'counts': counts.toJson(),
  };

  @override
  String toString() =>
      'MigrationResult(ok: $ok, skipped: $skipped, fallback: $fallback, '
      'reason: $reason, counts: $counts)';
}

// -----------------------------------------------------------------------------
// 值规范化（容错：数值字符串/布尔/JSON 字符串/列表均可接受；非法金额与缺 id 抛错）
// -----------------------------------------------------------------------------

String _text(Object? v, {String fallback = ''}) {
  if (v == null) return fallback;
  if (v is String) return v;
  if (v is num || v is bool) return v.toString();
  try {
    return jsonEncode(v);
  } catch (_) {
    return v.toString();
  }
}

String _textOr(Object? v, String fallback) {
  final s = _text(v).trim();
  return s.isEmpty ? fallback : s;
}

String? _optionalText(Object? v) {
  if (v == null) return null;
  final s = _text(v);
  return s.trim().isEmpty ? null : s;
}

double _amount(Object? v, String context) {
  if (v == null) return 0;
  if (v is num) {
    if (!v.isFinite) {
      throw LocalDataException('$context 的 amount 非法: $v');
    }
    return v.toDouble();
  }
  if (v is String) {
    final t = v.trim();
    if (t.isEmpty) return 0;
    final d = double.tryParse(t);
    if (d == null || !d.isFinite) {
      throw LocalDataException('$context 的 amount 非法: "$v"');
    }
    return d;
  }
  throw LocalDataException('$context 的 amount 非法: ${v.runtimeType}');
}

double? _optionalDouble(Object? v) {
  if (v == null) return null;
  if (v is num) return v.isFinite ? v.toDouble() : null;
  if (v is String) {
    final t = v.trim();
    if (t.isEmpty) return null;
    final d = double.tryParse(t);
    return (d != null && d.isFinite) ? d : null;
  }
  return null;
}

int? _optionalInt(Object? v) {
  if (v == null) return null;
  if (v is bool) return v ? 1 : 0;
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.toInt() : null;
  if (v is String) {
    final t = v.trim();
    if (t.isEmpty) return null;
    final i = int.tryParse(t);
    if (i != null) return i;
    final d = double.tryParse(t);
    return (d != null && d.isFinite) ? d.toInt() : null;
  }
  return null;
}

int _intOr(Object? v, int fallback) => _optionalInt(v) ?? fallback;

int _boolInt(Object? v) {
  if (v == null) return 0;
  if (v is bool) return v ? 1 : 0;
  if (v is num) return (v.isFinite && v != 0) ? 1 : 0;
  final s = v.toString().trim().toLowerCase();
  return (s == 'true' || s == '1' || s == 'yes' || s == 'on' || s == '是')
      ? 1
      : 0;
}

String _jsonArray(Object? v) {
  if (v == null) return '[]';
  if (v is String) {
    final t = v.trim();
    return t.isEmpty ? '[]' : t;
  }
  if (v is List || v is Map) {
    try {
      return jsonEncode(v);
    } catch (_) {
      return '[]';
    }
  }
  final s = _text(v).trim();
  return s.isEmpty ? '[]' : s;
}

String? _optionalJson(Object? v) {
  if (v == null) return null;
  if (v is String) {
    final t = v.trim();
    return t.isEmpty ? null : v;
  }
  if (v is List || v is Map) {
    try {
      return jsonEncode(v);
    } catch (_) {
      return null;
    }
  }
  return null;
}

String _rawJson(Map<String, dynamic> row) {
  try {
    return jsonEncode(row);
  } catch (_) {
    return '{}';
  }
}

Map<String, Object?> _normalizeTransaction(Map<String, dynamic> raw, int index) {
  final id = _text(raw['id']).trim();
  if (id.isEmpty) {
    throw LocalDataException('transactions[$index] 缺少 id');
  }
  return <String, Object?>{
    'id': id,
    'owner_id': _text(raw['owner_id']).trim(),
    'amount': _amount(raw['amount'], 'transactions[$id]'),
    'type': _textOr(raw['type'], 'expense').toLowerCase(),
    'category': _text(raw['category']).trim(),
    'trip_id': _optionalText(raw['trip_id']),
    'source': _textOr(raw['source'], 'manual').toLowerCase(),
    'dedup_hash': _optionalText(raw['dedup_hash']),
    'confirm_status': _textOr(raw['confirm_status'], 'confirmed').toLowerCase(),
    'note': _text(raw['note']),
    'split_json': _optionalJson(raw['split_json']),
    'kind': _textOr(raw['kind'], 'payment').toLowerCase(),
    'counterparty': _optionalText(raw['counterparty']),
    'related_txn_no': _optionalText(raw['related_txn_no']),
    'is_shared': _boolInt(raw['is_shared']),
    'occurred_at': _text(raw['occurred_at'] ?? raw['occurred_date']),
    'created_at': _text(raw['created_at']),
    'updated_at': _text(raw['updated_at']),
    'deleted_at': _optionalText(raw['deleted_at']),
    'raw_json': _rawJson(raw),
  };
}

Map<String, Object?> _normalizeMessage(Map<String, dynamic> raw, int index) {
  final id = _text(raw['id']).trim();
  if (id.isEmpty) {
    throw LocalDataException('family_messages[$index] 缺少 id');
  }
  return <String, Object?>{
    'id': id,
    'owner_id': _text(raw['owner_id']).trim(),
    'author_name': _text(raw['author_name']),
    'content': _text(raw['content']),
    'image_url': _optionalText(raw['image_url']),
    'is_pinned': _boolInt(raw['is_pinned']),
    'seq': _optionalInt(raw['seq']),
    'pinned_by': _optionalText(raw['pinned_by']),
    'pinned_at': _optionalText(raw['pinned_at']),
    'edited_at': _optionalText(raw['edited_at']),
    'reply_to_id': _optionalText(raw['reply_to_id']),
    'mentions_json': _jsonArray(raw['mentions_json']),
    'linked_entity_type': _optionalText(raw['linked_entity_type']),
    'linked_entity_id': _optionalText(raw['linked_entity_id']),
    'created_at': _text(raw['created_at']),
    'updated_at': _text(raw['updated_at']),
    'deleted_at': _optionalText(raw['deleted_at']),
    'raw_json': _rawJson(raw),
  };
}

Map<String, Object?> _normalizeTrip(Map<String, dynamic> raw, int index) {
  final id = _text(raw['id']).trim();
  if (id.isEmpty) {
    throw LocalDataException('trips[$index] 缺少 id');
  }
  // 服务端/AppState 的真实字段是 city_name；同时兼容旧缓存里的 title/name。
  var city = _text(raw['city_name']).trim();
  if (city.isEmpty) city = _text(raw['title'] ?? raw['name']).trim();
  if (city.isEmpty) city = _text(raw['city']).trim();
  return <String, Object?>{
    'id': id,
    'owner_id': _text(raw['owner_id']).trim(),
    'city_name': city,
    'province': _text(raw['province']).trim(),
    'country': _text(raw['country']).trim(),
    'lat': _optionalDouble(raw['lat']),
    'lng': _optionalDouble(raw['lng']),
    'start_date': _text(raw['start_date']),
    'end_date': _optionalText(raw['end_date']),
    'notes': _text(raw['notes']),
    'photo_urls_json': _jsonArray(raw['photo_urls_json'] ?? raw['photo_urls']),
    'visibility': _textOr(raw['visibility'], 'family').toLowerCase(),
    'rev': _intOr(raw['rev'], 1),
    'companion_ids_json': _jsonArray(raw['companion_ids_json']),
    'created_at': _text(raw['created_at']),
    'updated_at': _text(raw['updated_at']),
    'deleted_at': _optionalText(raw['deleted_at']),
    'raw_json': _rawJson(raw),
  };
}

List<Map<String, Object?>> _dedupeById(List<Map<String, Object?>> rows) {
  final byId = <String, Map<String, Object?>>{};
  for (final row in rows) {
    byId[row['id']! as String] = row;
  }
  return byId.values.toList(growable: false);
}

List<Map<String, Object?>> _normalizeTransactions(
  List<Map<String, dynamic>> rows,
) {
  final out = <Map<String, Object?>>[];
  for (var i = 0; i < rows.length; i++) {
    out.add(_normalizeTransaction(rows[i], i));
  }
  return _dedupeById(out);
}

List<Map<String, Object?>> _normalizeMessages(List<Map<String, dynamic>> rows) {
  final out = <Map<String, Object?>>[];
  for (var i = 0; i < rows.length; i++) {
    out.add(_normalizeMessage(rows[i], i));
  }
  return _dedupeById(out);
}

List<Map<String, Object?>> _normalizeTrips(List<Map<String, dynamic>> rows) {
  final out = <Map<String, Object?>>[];
  for (var i = 0; i < rows.length; i++) {
    out.add(_normalizeTrip(rows[i], i));
  }
  return _dedupeById(out);
}

class _NormalizedTables {
  const _NormalizedTables({
    required this.transactions,
    required this.familyMessages,
    required this.trips,
  });

  final List<Map<String, Object?>> transactions;
  final List<Map<String, Object?>> familyMessages;
  final List<Map<String, Object?>> trips;
}

_NormalizedTables _normalizeLegacy(LegacySnapshot snapshot) {
  return _NormalizedTables(
    transactions: _normalizeTransactions(snapshot.transactions),
    familyMessages: _normalizeMessages(snapshot.familyMessages),
    trips: _normalizeTrips(snapshot.trips),
  );
}

bool _valuesEqual(Object? a, Object? b) {
  if (a == null || b == null) return a == b;
  if (a is num && b is num) {
    final x = a.toDouble();
    final y = b.toDouble();
    if (!x.isFinite || !y.isFinite) return x == y;
    return (x - y).abs() < 1e-9;
  }
  return a == b;
}

String _formatValue(Object? v) {
  if (v == null) return 'null';
  final s = v.toString();
  return s.length > 60 ? '${s.substring(0, 57)}...' : s;
}

String _describeError(Object e) {
  final s = e is LocalDataException ? e.message : e.toString();
  return s.length > 500 ? s.substring(0, 500) : s;
}

// -----------------------------------------------------------------------------
// LocalDatabase
// -----------------------------------------------------------------------------

/// LifeOS 本地离线库（drift 2.36 `GeneratedDatabase` + 运行时 SQL）。
///
/// 生产：`await LocalDatabase.open()`（懒加载单例，`ApplicationDocuments/lifeos_local.sqlite`）。
/// 测试：`LocalDatabase.open(executor: NativeDatabase.memory())` 每次返回独立实例。
class LocalDatabase extends GeneratedDatabase {
  LocalDatabase(super.executor, {this.path});

  /// 默认库文件名（位于 `getApplicationDocumentsDirectory()` 下）。
  static const String defaultFileName = 'lifeos_local.sqlite';

  /// 当前已打开的默认单例（测试/诊断用；未打开时为 null）。
  static LocalDatabase? get instance => _instance;
  static LocalDatabase? _instance;
  static Future<LocalDatabase>? _opening;

  /// 数据库文件路径（内存库为 null）。
  final String? path;

  bool _closed = false;

  @override
  int get schemaVersion => 2;

  @override
  Iterable<TableInfo<Table, dynamic>> get allTables =>
      const <TableInfo<Table, dynamic>>[];

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await ensureSchema();
    },
    onUpgrade: (m, from, to) async {
      // v1 → v2：ensureSchema 内部按 PRAGMA table_info 判断列是否存在并原地
      // 重建三张业务表（保留数据、旧行落 `account_scope=''`），同时补建新表/索引。
      await ensureSchema();
    },
    beforeOpen: (details) async {
      // 兜底：旧库文件存在但从未建表（user_version 异常）时补建。
      await ensureSchema();
    },
  );

  // ---------------------------------------------------------------------------
  // 打开 / 关闭
  // ---------------------------------------------------------------------------

  /// 打开本地库。
  ///
  /// - 传入 [executor]（如 `NativeDatabase.memory()`）→ 创建并打开一个独立实例，
  ///   不占用默认单例（测试用；调用方负责 `close()`）。
  /// - 不传 [executor] → 进程级懒加载单例；[path] 缺省为
  ///   `ApplicationDocuments/lifeos_local.sqlite`（`NativeDatabase.createInBackground`）。
  static Future<LocalDatabase> open({String? path, QueryExecutor? executor}) async {
    if (executor != null) {
      final db = LocalDatabase(executor, path: path);
      await db.ensureSchema();
      return db;
    }
    final existing = _instance;
    if (existing != null && !existing._closed) return existing;
    final pending = _opening;
    if (pending != null) return pending;
    final future = _openDefault(path);
    _opening = future;
    try {
      return await future;
    } finally {
      _opening = null;
    }
  }

  static Future<LocalDatabase> _openDefault(String? path) async {
    final resolved = path ?? await defaultPath();
    if (path != null) {
      final file = File(path);
      if (!await file.parent.exists()) {
        await file.parent.create(recursive: true);
      }
      final db = LocalDatabase(NativeDatabase.createInBackground(file), path: resolved);
      await db.ensureSchema();
      _instance = db;
      return db;
    }
    // v1.8.1 O6：改用官方推荐的 drift_flutter 入口，由它负责解析文档目录并在
    // 后台 isolate 打开 `lifeos_local.sqlite`（与 [defaultFileName] 对齐）。
    final connection = driftDatabase(
      name: 'lifeos_local',
      native: const DriftNativeOptions(shareAcrossIsolates: true),
    );
    final db = LocalDatabase(connection, path: resolved);
    await db.ensureSchema();
    _instance = db;
    return db;
  }

  /// 默认数据库文件的绝对路径。
  static Future<String> defaultPath() async {
    final dir = await getApplicationDocumentsDirectory();
    return p.join(dir.path, defaultFileName);
  }

  /// 关闭默认单例（或指定实例），释放 drift / sqlite 连接。
  static Future<void> closeInstance() async {
    final db = _instance;
    _instance = null;
    if (db != null) await db.close();
  }

  /// 释放当前实例；对默认单例同时清空缓存引用。
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (identical(_instance, this)) _instance = null;
    await super.close();
  }

  /// [close] 的别名。
  Future<void> dispose() => close();

  /// 以幂等方式建表/建索引（也能在 `NativeDatabase.memory()` 上安全执行）。
  ///
  /// v2.1 起同时承担 v1 → v2 的原地升级：旧表缺 `account_scope` 列时按
  /// 「建临时表 → 拷数据（scope 记 `''`）→ 删旧表 → 改名」重建为复合主键
  /// `(account_scope, id)`，数据不丢；重复调用无副作用。
  Future<void> ensureSchema() async {
    for (final statement in _kAuxTableStatements) {
      await customStatement(statement);
    }
    for (final table in _kCanonicalTables) {
      await _ensureCanonicalTable(
        table,
        _kCreateCanonicalSql[table]!,
        _kCanonicalColumns[table]!,
      );
    }
    for (final statement in _kIndexStatements) {
      await customStatement(statement);
    }
  }

  Future<bool> _tableExists(String table) async {
    final rows = await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      variables: <Variable<Object>>[Variable<String>(table)],
    ).get();
    return rows.isNotEmpty;
  }

  Future<bool> _tableHasColumn(String table, String column) async {
    // table 名只来自内部白名单（_kCanonicalTables），不存在注入面。
    final rows = await customSelect('PRAGMA table_info("$table")').get();
    for (final row in rows) {
      if (row.data['name'] == column) return true;
    }
    return false;
  }

  Future<void> _ensureCanonicalTable(
    String table,
    String Function(String name) createSql,
    List<String> canonicalColumns,
  ) async {
    final tmp = '${table}__v2';
    if (!await _tableExists(table)) {
      if (await _tableExists(tmp)) {
        // 上次重建在「删旧表」与「改名」之间中断：直接改名，保住已拷贝的数据。
        await customStatement('ALTER TABLE $tmp RENAME TO $table');
      } else {
        await customStatement(createSql(table));
        return;
      }
    }
    if (await _tableHasColumn(table, 'account_scope')) return;
    // v1 形态（单列 id 主键、无 scope）：原地重建并保留数据。
    await customStatement('DROP TABLE IF EXISTS $tmp');
    await customStatement(createSql(tmp));
    final cols = canonicalColumns.join(', ');
    await customStatement(
      'INSERT INTO $tmp ($cols, account_scope) SELECT $cols, \'\' FROM $table',
    );
    await customStatement('DROP TABLE $table');
    await customStatement('ALTER TABLE $tmp RENAME TO $table');
  }

  // ---------------------------------------------------------------------------
  // 旧缓存读取（纯解析，不触碰数据库）
  // ---------------------------------------------------------------------------

  /// 从 SharedPreferences 读取旧缓存（`cache_transactions` / `cache_messages` /
  /// `cache_trips`，以及 `lifeos_*` 别名）。损坏时抛 [LocalDataException]。
  static LegacySnapshot readLegacySnapshot(SharedPreferences prefs) {
    return LegacySnapshot(
      transactions: _readLegacyList(prefs, _kTransactionLegacyKeys),
      familyMessages: _readLegacyList(prefs, _kMessageLegacyKeys),
      trips: _readLegacyList(prefs, _kTripLegacyKeys),
    );
  }

  static List<Map<String, dynamic>> _readLegacyList(
    SharedPreferences prefs,
    List<String> keys,
  ) {
    String? raw;
    String? usedKey;
    for (final key in keys) {
      final value = prefs.getString(key);
      if (value != null) {
        raw = value;
        usedKey = key;
        break;
      }
    }
    if (raw == null || raw.trim().isEmpty) return const [];
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) {
      throw LocalDataException('$usedKey 不是合法 JSON: $e');
    }
    if (decoded == null) return const [];
    if (decoded is! List) {
      throw LocalDataException('$usedKey 应为 JSON 数组，实际为 ${decoded.runtimeType}');
    }
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < decoded.length; i++) {
      final element = decoded[i];
      if (element is! Map) {
        throw LocalDataException('$usedKey[$i] 不是 JSON 对象（${element.runtimeType}）');
      }
      try {
        out.add(Map<String, dynamic>.from(element));
      } catch (e) {
        throw LocalDataException('$usedKey[$i] 无法转换为对象: $e');
      }
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 旧缓存 → drift 一次性迁移
  // ---------------------------------------------------------------------------

  /// 把旧 SharedPreferences 缓存迁移到 drift。
  ///
  /// [database] 为空时使用 [open]（默认单例）；传 [executor] 时内部创建临时库并在
  /// 结束时关闭（需要继续查询该库请传 [database]）。
  ///
  /// 幂等：`local_db_migrated_v1=true` 且库内元数据标记存在时直接返回 skipped。
  /// [force] 可强制重跑（按 id upsert，不产生重复行）。失败**不会**删除旧缓存。
  static Future<MigrationResult> migrateFromLegacy(
    SharedPreferences prefs, {
    LocalDatabase? database,
    QueryExecutor? executor,
    bool force = false,
  }) async {
    LocalDatabase? owned;
    final LocalDatabase db;
    if (database != null) {
      db = database;
    } else if (executor != null) {
      owned = LocalDatabase(executor);
      db = owned;
    } else {
      db = await open();
    }

    var lastCounts = const LocalCounts.zero();
    try {
      // 1) 幂等短路：prefs 标记 + 库内标记同时成立才算已迁移。
      if (!force && prefs.getBool(kLegacyMigratedFlagKey) == true) {
        try {
          final marker = await db.readMeta(_kMetaLegacyMigrated);
          if (marker == kLegacyMigrationVersion) {
            lastCounts = await db.counts();
            return MigrationResult.skipped(counts: lastCounts);
          }
        } catch (_) {
          // 库内标记读不到（例如库文件被清）→ 继续走完整迁移（写入本身幂等）。
        }
      }

      // 2) 解析 + 规范化（全量、纯内存；失败不触碰数据库）。
      final legacy = readLegacySnapshot(prefs);
      final normalized = _normalizeLegacy(legacy);

      // 3) 单事务：写入 → 校验 → 写库内标记；任一步异常整体回滚。
      await db.transaction(() async {
        await db._writeRows(
          'transactions',
          _kTransactionColumns,
          normalized.transactions,
        );
        await db._writeRows(
          'family_messages',
          _kMessageColumns,
          normalized.familyMessages,
        );
        await db._writeRows('trips', _kTripColumns, normalized.trips);
        final verification = await db.verifyMigration(legacy);
        if (!verification.ok) {
          final detail = verification.issues.take(5).join('; ');
          throw LocalDataException('迁移校验失败: $detail');
        }
        await db._writeMeta(_kMetaLegacyMigrated, kLegacyMigrationVersion);
      });

      // 4) 成功：写 SharedPreferences 标记、清降级状态；旧缓存保持不动。
      await prefs.setBool(kLegacyMigratedFlagKey, true);
      await prefs.setString(kLegacyMigrationVersionKey, kLegacyMigrationVersion);
      await prefs.remove(kLegacyDegradedFlagKey);
      await prefs.remove(kLegacyDegradedReasonKey);
      lastCounts = await db.counts();
      return MigrationResult(
        ok: true,
        counts: lastCounts,
        migratedTransactions: normalized.transactions.length,
        migratedFamilyMessages: normalized.familyMessages.length,
        migratedTrips: normalized.trips.length,
      );
    } catch (e) {
      final reason = _describeError(e);
      // 失败：保留旧缓存；写降级标记，App 继续读 SharedPreferences。
      try {
        await prefs.setBool(kLegacyDegradedFlagKey, true);
        await prefs.setString(kLegacyDegradedReasonKey, reason);
      } catch (_) {
        // prefs 本身不可写时忽略（结果里仍带 fallback）。
      }
      try {
        lastCounts = await db.counts();
      } catch (_) {
        lastCounts = const LocalCounts.zero();
      }
      return MigrationResult.failed(reason: reason, counts: lastCounts);
    } finally {
      if (owned != null) {
        try {
          await owned.close();
        } catch (_) {
          // 关闭临时库失败不影响迁移结果。
        }
      }
    }
  }

  /// 校验旧缓存中的每一行都已写入 drift，且列值与规范化结果一致。
  ///
  /// - 每个期望 id 必须能查到；每个列都要相等（REAL 允许 1e-9 误差）；
  /// - 行数：表内实际行数不得少于期望的去重 id 数。
  Future<MigrationVerification> verifyMigration(LegacySnapshot snapshot) async {
    final issues = <String>[];
    _NormalizedTables expected;
    try {
      expected = _normalizeLegacy(snapshot);
    } on LocalDataException catch (e) {
      return MigrationVerification(ok: false, issues: <String>[e.message]);
    }
    var checked = 0;

    Future<void> verifyTable(
      String table,
      List<String> columns,
      List<Map<String, Object?>> expectedRows,
    ) async {
      final actual = await _selectAll(table);
      final expectedIds = <String>{};
      for (final row in expectedRows) {
        final id = row['id']! as String;
        expectedIds.add(id);
        final stored = actual[id];
        if (stored == null) {
          issues.add('$table: 缺少行 id=$id');
          continue;
        }
        for (final column in columns) {
          checked++;
          if (!_valuesEqual(stored[column], row[column])) {
            issues.add(
              '$table[$id].$column 不一致: 期望 ${_formatValue(row[column])} '
              '实际 ${_formatValue(stored[column])}',
            );
            break;
          }
        }
      }
      if (actual.length < expectedIds.length) {
        issues.add(
          '$table: 行数不足（期望至少 ${expectedIds.length}，实际 ${actual.length}）',
        );
      }
    }

    await verifyTable(
      'transactions',
      _kTransactionColumns,
      expected.transactions,
    );
    await verifyTable(
      'family_messages',
      _kMessageColumns,
      expected.familyMessages,
    );
    await verifyTable('trips', _kTripColumns, expected.trips);

    return MigrationVerification(
      ok: issues.isEmpty,
      issues: issues,
      checkedFields: checked,
    );
  }

  // ---------------------------------------------------------------------------
  // 增量 upsert / diff / 软删 / 查询
  // ---------------------------------------------------------------------------

  /// 按 id 幂等 upsert 交易（全量校验通过后单事务写入；空列表直接返回）。
  Future<void> upsertTransactions(List<Map<String, dynamic>> rows) async {
    final normalized = _normalizeTransactions(rows);
    if (normalized.isEmpty) return;
    await transaction(() async {
      await _writeRows('transactions', _kTransactionColumns, normalized);
    });
  }

  /// 按 id 幂等 upsert 家庭消息。
  Future<void> upsertFamilyMessages(List<Map<String, dynamic>> rows) async {
    final normalized = _normalizeMessages(rows);
    if (normalized.isEmpty) return;
    await transaction(() async {
      await _writeRows('family_messages', _kMessageColumns, normalized);
    });
  }

  /// 按 id 幂等 upsert 行程。
  Future<void> upsertTrips(List<Map<String, dynamic>> rows) async {
    final normalized = _normalizeTrips(rows);
    if (normalized.isEmpty) return;
    await transaction(() async {
      await _writeRows('trips', _kTripColumns, normalized);
    });
  }

  /// 对比交易列表与库内现状（不写库；默认只比较 `scope=''` 的旧/未分区数据）。
  /// [LocalDiff.missing] 为库里有、列表里没有的 id。
  Future<LocalDiff> diffTransactions(
    List<Map<String, dynamic>> rows, {
    String scope = '',
  }) => _diff(
    'transactions',
    _kTransactionColumns,
    _normalizeTransactions(rows),
    scope: scope,
  );

  Future<LocalDiff> diffFamilyMessages(
    List<Map<String, dynamic>> rows, {
    String scope = '',
  }) => _diff(
    'family_messages',
    _kMessageColumns,
    _normalizeMessages(rows),
    scope: scope,
  );

  Future<LocalDiff> diffTrips(
    List<Map<String, dynamic>> rows, {
    String scope = '',
  }) => _diff('trips', _kTripColumns, _normalizeTrips(rows), scope: scope);

  /// 增量应用交易列表：upsert 全部行；[softDeleteMissing] 为 true 时把库里有、
  /// 列表里没有的行写 `deleted_at` 软删（不物理删除，便于回传/恢复）。
  /// 先算 diff（写入前），返回的 [LocalDiff] 即本次实际应用的变更。
  ///
  /// v2.1 旧镜像守卫（同一事务内、写入前检查，代价是旧镜像不再覆盖新事务）：
  /// - [scope] 默认为 `''`（旧/未分区数据）；[scope] 对应 `resource` 在
  ///   `local_meta` 中有 `delta_managed` 标记（任何 [applyResourceDelta] 成功后
  ///   置位）时，本次调用直接跳过、不写任何行，返回 `const LocalDiff.empty()`，
  ///   并通过 [onCommitResult] 回传 `applied=false, skipReason='delta_managed'`。
  /// - 当 [observedCommitVersion] 非空且与 `resource_sync_state` 当前
  ///   `commit_version`（无该行按 0）不一致时，说明镜像快照准备期间已有 delta
  ///   提交，本次调用同样跳过，回传 `skipReason='superseded_by_delta'`。
  /// - 未被跳过时行为与原实现一致（diff / upsert / `softDeleteMissing` 软删）。
  Future<LocalDiff> syncTransactions(
    List<Map<String, dynamic>> rows, {
    bool softDeleteMissing = false,
    DateTime? at,
    String scope = '',
    int? observedCommitVersion,
    void Function(LocalCommitResult result)? onCommitResult,
  }) => _sync(
    'transactions',
    _kTransactionColumns,
    _normalizeTransactions(rows),
    softDeleteMissing: softDeleteMissing,
    at: at,
    scope: scope,
    observedCommitVersion: observedCommitVersion,
    onCommitResult: onCommitResult,
  );

  /// 见 [syncTransactions]（旧镜像守卫语义相同）。
  Future<LocalDiff> syncFamilyMessages(
    List<Map<String, dynamic>> rows, {
    bool softDeleteMissing = false,
    DateTime? at,
    String scope = '',
    int? observedCommitVersion,
    void Function(LocalCommitResult result)? onCommitResult,
  }) => _sync(
    'family_messages',
    _kMessageColumns,
    _normalizeMessages(rows),
    softDeleteMissing: softDeleteMissing,
    at: at,
    scope: scope,
    observedCommitVersion: observedCommitVersion,
    onCommitResult: onCommitResult,
  );

  /// 见 [syncTransactions]（旧镜像守卫语义相同）。
  Future<LocalDiff> syncTrips(
    List<Map<String, dynamic>> rows, {
    bool softDeleteMissing = false,
    DateTime? at,
    String scope = '',
    int? observedCommitVersion,
    void Function(LocalCommitResult result)? onCommitResult,
  }) => _sync(
    'trips',
    _kTripColumns,
    _normalizeTrips(rows),
    softDeleteMissing: softDeleteMissing,
    at: at,
    scope: scope,
    observedCommitVersion: observedCommitVersion,
    onCommitResult: onCommitResult,
  );

  /// 软删交易（写 `deleted_at`/`updated_at`），返回本次新软删的行数（幂等）。
  /// 默认只作用于 `scope=''` 的旧/未分区数据。
  Future<int> softDeleteTransactions(
    List<String> ids, {
    DateTime? at,
    String scope = '',
  }) => _softDelete('transactions', ids, at: at, scope: scope);

  Future<int> softDeleteFamilyMessages(
    List<String> ids, {
    DateTime? at,
    String scope = '',
  }) => _softDelete('family_messages', ids, at: at, scope: scope);

  Future<int> softDeleteTrips(
    List<String> ids, {
    DateTime? at,
    String scope = '',
  }) => _softDelete('trips', ids, at: at, scope: scope);

  /// 三张表的行数统计（含软删）。
  Future<LocalCounts> counts() async {
    final row = await customSelect(
      'SELECT '
      '(SELECT COUNT(*) FROM transactions) AS t_total, '
      '(SELECT COUNT(*) FROM transactions WHERE deleted_at IS NULL) AS t_active, '
      '(SELECT COUNT(*) FROM family_messages) AS m_total, '
      '(SELECT COUNT(*) FROM family_messages WHERE deleted_at IS NULL) AS m_active, '
      '(SELECT COUNT(*) FROM trips) AS p_total, '
      '(SELECT COUNT(*) FROM trips WHERE deleted_at IS NULL) AS p_active',
    ).getSingle();
    return LocalCounts(
      transactions: row.read<int>('t_total'),
      activeTransactions: row.read<int>('t_active'),
      familyMessages: row.read<int>('m_total'),
      activeFamilyMessages: row.read<int>('m_active'),
      trips: row.read<int>('p_total'),
      activeTrips: row.read<int>('p_active'),
    );
  }

  /// 读取元数据表的值（不存在返回 null）。
  Future<String?> readMeta(String key) async {
    final rows = await customSelect('SELECT key, value FROM local_meta').get();
    for (final row in rows) {
      if (row.data['key'] == key) return row.data['value'] as String?;
    }
    return null;
  }

  /// 关键字搜索交易（未软删；匹配 note/category/counterparty，忽略大小写）。
  Future<List<Map<String, dynamic>>> searchTransactions(
    String keyword, {
    int limit = 50,
  }) async {
    final kw = keyword.trim().toLowerCase();
    final rows = await customSelect(
      'SELECT * FROM transactions WHERE deleted_at IS NULL '
      'ORDER BY occurred_at DESC, id ASC',
    ).get();
    final out = <Map<String, dynamic>>[];
    for (final row in rows) {
      if (out.length >= limit) break;
      final data = Map<String, dynamic>.from(row.data);
      if (kw.isEmpty) {
        out.add(data);
        continue;
      }
      final haystack = <String?>[
        data['note'] as String?,
        data['category'] as String?,
        data['counterparty'] as String?,
      ].whereType<String>().join('\n').toLowerCase();
      if (haystack.contains(kw)) out.add(data);
    }
    return out;
  }

  /// 读取整张表（测试/诊断用）。
  Future<List<Map<String, dynamic>>> readAll(String table) async {
    if (table != 'transactions' &&
        table != 'family_messages' &&
        table != 'trips') {
      throw LocalDataException('未知本地表: $table');
    }
    final rows = await customSelect('SELECT * FROM $table ORDER BY id ASC').get();
    return rows.map((r) => Map<String, dynamic>.from(r.data)).toList();
  }

  /// v1.8.1：冷启动直读本地库 —— 还原业务原始行（优先解析 raw_json 保留全部字段），
  /// 过滤软删行并按业务顺序返回，供首屏在联网前直接使用。
  ///
  /// v2.1：[scope] 默认 `''`（旧镜像/迁移写入的未分区数据），只返回该 scope
  /// 的行；其他账号范围的数据不会混入。未知表名抛 [LocalDataException]。
  Future<List<Map<String, dynamic>>> readCanonicalRows(
    String table, {
    String scope = '',
  }) async {
    final String orderBy;
    switch (table) {
      case 'transactions':
        orderBy = 'occurred_at DESC, id ASC';
        break;
      case 'family_messages':
        orderBy = 'created_at ASC, id ASC';
        break;
      case 'trips':
        orderBy = 'start_date DESC, id ASC';
        break;
      default:
        throw LocalDataException('未知本地表: $table');
    }
    final rows = await customSelect(
      'SELECT * FROM $table WHERE account_scope = ? ORDER BY $orderBy',
      variables: <Variable<Object>>[Variable<String>(scope)],
    ).get();
    final out = <Map<String, dynamic>>[];
    for (final row in rows) {
      final data = Map<String, dynamic>.from(row.data);
      final deleted = data['deleted_at']?.toString().trim() ?? '';
      if (deleted.isNotEmpty) continue;
      final raw = data['raw_json']?.toString() ?? '';
      if (raw.isNotEmpty && raw != '{}') {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            out.add(Map<String, dynamic>.from(decoded));
            continue;
          }
        } catch (_) {
          // raw_json 损坏时回退到列值。
        }
      }
      data.remove('raw_json');
      out.add(data);
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // v2.1 分区 / 事务 / 增量提交 / 水位 / 墓碑（P1-B §8 B）
  // ---------------------------------------------------------------------------

  /// 在真正的 SQLite 事务中执行 [action]；嵌套调用自动加入外层事务
  /// （drift zone 机制）。[action] 抛异常时整体回滚并把异常原样抛出。
  Future<T> runInTransaction<T>(Future<T> Function() action) {
    return transaction(action);
  }

  /// 读取 `(scope, resource)` 已提交的水位/版本；从未提交过返回 null。
  Future<ResourceSyncState?> readSyncState(String scope, String resource) =>
      _readSyncStateRow(scope, resource);

  /// 列出所有非空 scope：三张业务表里出现过的 `account_scope` 与
  /// `resource_sync_state.scope` 的并集（去重、升序）。
  Future<List<String>> listScopes() async {
    final rows = await customSelect(
      "SELECT account_scope AS s FROM transactions WHERE account_scope <> '' "
      "UNION SELECT account_scope FROM family_messages WHERE account_scope <> '' "
      "UNION SELECT account_scope FROM trips WHERE account_scope <> '' "
      "UNION SELECT scope FROM resource_sync_state WHERE scope <> '' "
      'ORDER BY s ASC',
    ).get();
    return rows
        .map((r) => r.data['s'])
        .whereType<String>()
        .toList(growable: false);
  }

  /// 该 `(scope, resource)` 是否已被增量/快照路径接管（旧镜像写入关闭）。
  Future<bool> isDeltaManaged(String scope, String resource) =>
      _isDeltaManaged(scope, resource);

  /// 读取某 `(scope, resource)` 的显式墓碑（诊断/测试用，按 `row_key` 升序）。
  Future<List<Map<String, dynamic>>> readTombstones({
    required String scope,
    required String resource,
  }) async {
    _validateScopeAndResource(scope, resource);
    final rows = await customSelect(
      'SELECT * FROM local_tombstones WHERE scope = ? AND resource = ? '
      'ORDER BY row_key ASC',
      variables: <Variable<Object>>[
        Variable<String>(scope),
        Variable<String>(resource),
      ],
    ).get();
    return rows.map((r) => Map<String, dynamic>.from(r.data)).toList();
  }

  /// 原子应用一批服务端数据（增量 delta 或完整已核验快照）。
  ///
  /// 语义（全部在**同一个事务**内完成，任一步失败整体回滚：旧行、旧墓碑、
  /// 旧水位与 `commit_version` 均保持提交前状态）：
  /// 1. 读取当前 `resource_sync_state`；新 `commit_version = 旧值 + 1`。
  /// 2. 按入参顺序规范化并 upsert 每一行（规范化规则与既有 canonical 写入
  ///    完全一致），每行都写入 `account_scope = scope`。
  ///    - `deleted_at` 非空：行按软删存储，并记入 `local_tombstones`；
  ///    - `deleted_at` 为空：行恢复为活跃，并清除该 key 的墓碑；
  ///    - 同一批中同 id 出现多次时按给定顺序最后写入者生效（last-writer-wins）。
  /// 3. [replace] 为 `true`（完整且同范围的已核验快照）：同 scope 中不在快照
  ///    里的行被软删（写 `deleted_at`/`updated_at`）并记墓碑；**其他 scope
  ///    的行不受影响**。[replace] 为 `false`（增量 delta）：**绝不**因行缺失
  ///    而删除任何本地行。
  /// 4. 写入水位 `after_seq` / `next_cursor` / `upper_bound` / `perm_version`
  ///    （入参为 null 就存 null，不做合并）与 `commit_version`、`updated_at`。
  /// 5. 置位 `local_meta` 的 `delta_managed` 标记：此后该 `(scope, resource)`
  ///    的旧镜像 `sync*` 写入被跳过。
  ///
  /// 返回的 [LocalCommitResult] 计数含义见字段文档。
  /// [scope] 为空或 [resource] 不在 {transactions, family_messages, trips}
  /// 时抛 [ArgumentError]；行数据非法抛 [LocalDataException]。
  Future<LocalCommitResult> applyResourceDelta({
    required String scope,
    required String resource,
    required List<Map<String, dynamic>> rows,
    required bool replace,
    int? afterSeq,
    String? nextCursor,
    int? upperBound,
    int? permVersion,
    DateTime? now,
  }) async {
    _validateScopeAndResource(scope, resource);
    final table = resource;
    final columns = _kCanonicalColumns[table]!;
    return runInTransaction(() async {
      final stamp = (now ?? DateTime.now()).toUtc().toIso8601String();
      final state = await _readSyncStateRow(scope, resource);
      final previousVersion = state?.commitVersion ?? 0;
      var upserted = 0;
      var deleted = 0;
      var tombstones = 0;
      final snapshotIds = <String>{};

      for (var i = 0; i < rows.length; i++) {
        final raw = rows[i];
        final row = _normalizeRow(table, raw, i);
        final id = row['id']! as String;
        snapshotIds.add(id);
        final deletedAt = row['deleted_at'] as String?;
        await _writeRows(table, columns, <Map<String, Object?>>[row], scope: scope);
        final rowUpdated = (row['updated_at'] as String?) ?? '';
        final tombstoneUpdatedAt = rowUpdated.trim().isEmpty ? stamp : rowUpdated;
        if (deletedAt != null && deletedAt.trim().isNotEmpty) {
          deleted++;
          await _upsertTombstone(
            scope,
            resource,
            id,
            deletedAt: deletedAt,
            version: _extractVersion(raw),
            updatedAt: tombstoneUpdatedAt,
          );
          tombstones++;
        } else {
          upserted++;
          await _clearTombstone(scope, resource, id);
        }
      }

      if (replace) {
        // 完整同范围快照：仅在本 scope 内按缺失软删并记墓碑；跨 scope 不触碰。
        final existing = await customSelect(
          'SELECT * FROM $table WHERE account_scope = ?',
          variables: <Variable<Object>>[Variable<String>(scope)],
        ).get();
        for (final resultRow in existing) {
          final data = Map<String, dynamic>.from(resultRow.data);
          final id = data['id'];
          if (id is! String || snapshotIds.contains(id)) continue;
          final alreadyDeleted = _isDeletedValue(data['deleted_at']);
          if (!alreadyDeleted) {
            await customStatement(
              'UPDATE $table SET deleted_at = ?, updated_at = ? '
              'WHERE account_scope = ? AND id = ? AND deleted_at IS NULL',
              <Object?>[stamp, stamp, scope, id],
            );
            deleted++;
          }
          final version = table == 'trips' ? _optionalInt(data['rev']) : null;
          await _upsertTombstone(
            scope,
            resource,
            id,
            deletedAt: alreadyDeleted ? data['deleted_at']?.toString() : stamp,
            version: version,
            updatedAt: stamp,
          );
          tombstones++;
        }
      }

      final commitVersion = previousVersion + 1;
      await customStatement(
        'INSERT INTO resource_sync_state '
        '(scope, resource, after_seq, next_cursor, upper_bound, perm_version, '
        'commit_version, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(scope, resource) DO UPDATE SET '
        'after_seq = excluded.after_seq, next_cursor = excluded.next_cursor, '
        'upper_bound = excluded.upper_bound, '
        'perm_version = excluded.perm_version, '
        'commit_version = excluded.commit_version, '
        'updated_at = excluded.updated_at',
        <Object?>[
          scope,
          resource,
          afterSeq,
          nextCursor,
          upperBound,
          permVersion,
          commitVersion,
          stamp,
        ],
      );
      await _writeMeta(_deltaManagedKey(scope, resource), _kDeltaManagedOn);
      return LocalCommitResult(
        applied: true,
        upserted: upserted,
        deleted: deleted,
        tombstones: tombstones,
        commitVersion: commitVersion,
      );
    });
  }

  /// 清空 `(scope, resource)` 的同步水位/版本（`resource_sync_state` 一行），
  /// 但**不清业务行**：客户端继续展示旧数据，直到新的完整快照提交成功；
  /// 绝不把「没有水位」当成空列表。
  ///
  /// - [deleteRows] 默认 `false`；为 `true` 时额外物理删除该 scope 的业务行
  ///   与该 resource 的墓碑（仅在明确要重建时使用）。
  /// - `delta_managed` 标记默认保留（旧镜像仍关闭）；[clearDeltaManaged] 为
  ///   `true` 时才移除，使旧镜像可再次写入该 scope。
  Future<void> resetResourceState(
    String scope,
    String resource, {
    bool deleteRows = false,
    bool clearDeltaManaged = false,
  }) async {
    _validateScopeAndResource(scope, resource);
    await runInTransaction(() async {
      await customStatement(
        'DELETE FROM resource_sync_state WHERE scope = ? AND resource = ?',
        <Object?>[scope, resource],
      );
      if (deleteRows) {
        await customStatement(
          'DELETE FROM $resource WHERE account_scope = ?',
          <Object?>[scope],
        );
        await customStatement(
          'DELETE FROM local_tombstones WHERE scope = ? AND resource = ?',
          <Object?>[scope, resource],
        );
      }
      if (clearDeltaManaged) {
        await customStatement(
          'DELETE FROM local_meta WHERE key = ?',
          <Object?>[_deltaManagedKey(scope, resource)],
        );
      }
    });
  }

  /// 按 scope 读取规范化列行（诊断/同步用）：只看 `account_scope = scope`
  /// 的行，默认过滤软删行（[includeDeleted] 为 true 时包含）；按 id 升序。
  /// 未知表名抛 [LocalDataException]。
  Future<List<Map<String, dynamic>>> readScopedRows(
    String table, {
    String scope = '',
    bool includeDeleted = false,
  }) async {
    if (!_kCanonicalTables.contains(table)) {
      throw LocalDataException('未知本地表: $table');
    }
    final where = includeDeleted
        ? 'account_scope = ?'
        : "account_scope = ? AND (deleted_at IS NULL OR TRIM(deleted_at) = '')";
    final rows = await customSelect(
      'SELECT * FROM $table WHERE $where ORDER BY id ASC',
      variables: <Variable<Object>>[Variable<String>(scope)],
    ).get();
    return rows.map((r) => Map<String, dynamic>.from(r.data)).toList();
  }

  // ---------------------------------------------------------------------------
  // 内部实现
  // ---------------------------------------------------------------------------

  Future<void> _writeMeta(String key, String value) async {
    await customStatement(
      'INSERT INTO local_meta (key, value) VALUES (?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      <Object?>[key, value],
    );
  }

  Future<String?> _readMetaValue(String key) async {
    final rows = await customSelect(
      'SELECT value FROM local_meta WHERE key = ?',
      variables: <Variable<Object>>[Variable<String>(key)],
    ).get();
    if (rows.isEmpty) return null;
    return rows.first.data['value'] as String?;
  }

  void _validateScopeAndResource(String scope, String resource) {
    if (scope.trim().isEmpty) {
      throw ArgumentError.value(scope, 'scope', 'scope 不能为空');
    }
    if (!_kCanonicalTables.contains(resource)) {
      throw ArgumentError.value(
        resource,
        'resource',
        'resource 必须是 transactions / family_messages / trips 之一',
      );
    }
  }

  Map<String, Object?> _normalizeRow(
    String table,
    Map<String, dynamic> raw,
    int index,
  ) {
    switch (table) {
      case 'transactions':
        return _normalizeTransaction(raw, index);
      case 'family_messages':
        return _normalizeMessage(raw, index);
      case 'trips':
        return _normalizeTrip(raw, index);
      default:
        throw LocalDataException('未知本地表: $table');
    }
  }

  bool _isDeletedValue(Object? v) =>
      v != null && v.toString().trim().isNotEmpty;

  int? _extractVersion(Map<String, dynamic> raw) {
    for (final key in const <String>['version', 'change_seq', 'rev', 'seq']) {
      final v = _optionalInt(raw[key]);
      if (v != null) return v;
    }
    return null;
  }

  Future<ResourceSyncState?> _readSyncStateRow(
    String scope,
    String resource,
  ) async {
    final rows = await customSelect(
      'SELECT * FROM resource_sync_state WHERE scope = ? AND resource = ?',
      variables: <Variable<Object>>[
        Variable<String>(scope),
        Variable<String>(resource),
      ],
    ).get();
    if (rows.isEmpty) return null;
    final data = rows.first.data;
    return ResourceSyncState(
      scope: data['scope'] as String? ?? scope,
      resource: data['resource'] as String? ?? resource,
      afterSeq: _optionalInt(data['after_seq']),
      nextCursor: data['next_cursor'] as String?,
      upperBound: _optionalInt(data['upper_bound']),
      permVersion: _optionalInt(data['perm_version']),
      commitVersion: _optionalInt(data['commit_version']) ?? 0,
      updatedAt: data['updated_at'] as String? ?? '',
    );
  }

  Future<bool> _isDeltaManaged(String scope, String resource) async {
    final value = await _readMetaValue(_deltaManagedKey(scope, resource));
    return value == _kDeltaManagedOn;
  }

  Future<void> _upsertTombstone(
    String scope,
    String resource,
    String rowKey, {
    required String? deletedAt,
    int? version,
    required String updatedAt,
  }) async {
    await customStatement(
      'INSERT INTO local_tombstones '
      '(scope, resource, row_key, deleted_at, version, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(scope, resource, row_key) DO UPDATE SET '
      'deleted_at = excluded.deleted_at, version = excluded.version, '
      'updated_at = excluded.updated_at',
      <Object?>[scope, resource, rowKey, deletedAt, version, updatedAt],
    );
  }

  Future<void> _clearTombstone(
    String scope,
    String resource,
    String rowKey,
  ) async {
    await customStatement(
      'DELETE FROM local_tombstones '
      'WHERE scope = ? AND resource = ? AND row_key = ?',
      <Object?>[scope, resource, rowKey],
    );
  }

  Future<void> _writeRows(
    String table,
    List<String> columns,
    List<Map<String, Object?>> rows, {
    String scope = '',
  }) async {
    if (rows.isEmpty) return;
    final sql = _kUpsertSql[table]!;
    for (final row in rows) {
      await customStatement(sql, <Object?>[
        for (final column in columns) row[column],
        scope,
      ]);
    }
  }

  Future<Map<String, Map<String, dynamic>>> _selectAll(
    String table, {
    String? scope,
  }) async {
    final List<QueryRow> rows;
    if (scope == null) {
      rows = await customSelect('SELECT * FROM $table').get();
    } else {
      rows = await customSelect(
        'SELECT * FROM $table WHERE account_scope = ?',
        variables: <Variable<Object>>[Variable<String>(scope)],
      ).get();
    }
    final out = <String, Map<String, dynamic>>{};
    for (final QueryRow row in rows) {
      final data = Map<String, dynamic>.from(row.data);
      final id = data['id'];
      if (id is String) out[id] = data;
    }
    return out;
  }

  Future<LocalDiff> _diff(
    String table,
    List<String> columns,
    List<Map<String, Object?>> rows, {
    String scope = '',
  }) async {
    final actual = await _selectAll(table, scope: scope);
    final inserted = <String>[];
    final updated = <String>[];
    final unchanged = <String>[];
    final incomingIds = <String>{};
    for (final row in rows) {
      final id = row['id']! as String;
      incomingIds.add(id);
      final stored = actual[id];
      if (stored == null) {
        inserted.add(id);
        continue;
      }
      var same = true;
      for (final column in columns) {
        if (!_valuesEqual(stored[column], row[column])) {
          same = false;
          break;
        }
      }
      if (same) {
        unchanged.add(id);
      } else {
        updated.add(id);
      }
    }
    // 已软删的行不算「列表里缺失」——否则每次同步都会重复软删同一批 id。
    final missing = actual.entries
        .where(
          (e) => e.value['deleted_at'] == null && !incomingIds.contains(e.key),
        )
        .map((e) => e.key)
        .toList(growable: false);
    return LocalDiff(
      inserted: inserted,
      updated: updated,
      unchanged: unchanged,
      missing: missing,
    );
  }

  Future<LocalDiff> _sync(
    String table,
    List<String> columns,
    List<Map<String, Object?>> rows, {
    required bool softDeleteMissing,
    DateTime? at,
    String scope = '',
    int? observedCommitVersion,
    void Function(LocalCommitResult result)? onCommitResult,
  }) async {
    return transaction(() async {
      final resource = table;
      final state = await _readSyncStateRow(scope, resource);
      final currentVersion = state?.commitVersion ?? 0;
      if (await _isDeltaManaged(scope, resource)) {
        // 新表（增量/快照）已成为该 scope+resource 的主来源：旧镜像写入关闭。
        onCommitResult?.call(
          LocalCommitResult(
            applied: false,
            commitVersion: currentVersion,
            skipReason: 'delta_managed',
          ),
        );
        return const LocalDiff.empty();
      }
      if (observedCommitVersion != null &&
          observedCommitVersion != currentVersion) {
        // 镜像快照准备期间已有新的 delta 提交：丢弃晚到的旧镜像，避免覆盖新事务。
        onCommitResult?.call(
          LocalCommitResult(
            applied: false,
            commitVersion: currentVersion,
            skipReason: 'superseded_by_delta',
          ),
        );
        return const LocalDiff.empty();
      }
      final diff = await _diff(table, columns, rows, scope: scope);
      if (!diff.hasChanges) return diff;
      final stamp = (at ?? DateTime.now()).toUtc().toIso8601String();
      await _writeRows(table, columns, rows, scope: scope);
      if (softDeleteMissing) {
        for (final id in diff.missing) {
          await customStatement(
            'UPDATE $table SET deleted_at = ?, updated_at = ? '
            'WHERE id = ? AND account_scope = ? AND deleted_at IS NULL',
            <Object?>[stamp, stamp, id, scope],
          );
        }
      }
      return diff;
    });
  }

  Future<int> _softDelete(
    String table,
    List<String> ids, {
    DateTime? at,
    String scope = '',
  }) async {
    final wanted = ids
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    if (wanted.isEmpty) return 0;
    final stamp = (at ?? DateTime.now()).toUtc().toIso8601String();
    return transaction(() async {
      final rows = await customSelect(
        'SELECT id, deleted_at FROM $table WHERE account_scope = ?',
        variables: <Variable<Object>>[Variable<String>(scope)],
      ).get();
      final active = <String>[];
      for (final row in rows) {
        final id = row.data['id'];
        if (id is String && wanted.contains(id) && row.data['deleted_at'] == null) {
          active.add(id);
        }
      }
      for (final id in active) {
        await customStatement(
          'UPDATE $table SET deleted_at = ?, updated_at = ? '
          'WHERE id = ? AND account_scope = ? AND deleted_at IS NULL',
          <Object?>[stamp, stamp, id, scope],
        );
      }
      return active.length;
    });
  }
}
