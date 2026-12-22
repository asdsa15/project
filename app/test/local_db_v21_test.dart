// LifeOS v2.1 · 本地库分区 / 事务 / 增量提交 / 水位 / 墓碑 / 旧镜像守卫测试。
//
// 使用真实 SQLite（`NativeDatabase.memory()` 与临时文件库），不依赖
// path_provider 与平台通道。
//
// 运行：flutter test --no-pub test/local_db_v18_test.dart test/local_db_v21_test.dart
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart' show NativeDatabase;
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/local_db.dart';
import 'package:path/path.dart' as p;

/// 固定时钟，保证水位/软删时间戳可断言。
final DateTime _at = DateTime.utc(2026, 12, 21, 8, 0);
final String _stamp = _at.toUtc().toIso8601String();

const String _scopeA = 'srv1|inst1|memberA';
const String _scopeB = 'srv1|inst1|memberB';

Future<LocalDatabase> _openDb() async {
  final db = await LocalDatabase.open(executor: NativeDatabase.memory());
  addTearDown(() async {
    await db.close();
  });
  return db;
}

Map<String, dynamic> _txnRow(
  String id, {
  double amount = 10,
  String note = '咖啡',
  String occurredAt = '2026-12-20T09:00:00',
  String category = '餐饮',
  String? deletedAt,
  String? updatedAt,
}) => <String, dynamic>{
  'id': id,
  'owner_id': 'u1',
  'amount': amount,
  'type': 'expense',
  'category': category,
  'note': note,
  'occurred_at': occurredAt,
  'created_at': occurredAt,
  'updated_at': updatedAt ?? occurredAt,
  'deleted_at': ?deletedAt,
};

Map<String, Map<String, dynamic>> _byId(List<Map<String, dynamic>> rows) =>
    <String, Map<String, dynamic>>{
      for (final row in rows) row['id'] as String: row,
    };

/// v1 旧表 DDL（无 account_scope、单列 id 主键），用于模拟旧库文件。
const Map<String, String> _kV1Body = <String, String>{
  'transactions': '''
CREATE TABLE transactions (
  id TEXT PRIMARY KEY NOT NULL,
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
  raw_json TEXT NOT NULL DEFAULT '{}'
)''',
  'family_messages': '''
CREATE TABLE family_messages (
  id TEXT PRIMARY KEY NOT NULL,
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
  raw_json TEXT NOT NULL DEFAULT '{}'
)''',
  'trips': '''
CREATE TABLE trips (
  id TEXT PRIMARY KEY NOT NULL,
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
  raw_json TEXT NOT NULL DEFAULT '{}'
)''',
};

const Map<String, List<String>> _kV1Columns = <String, List<String>>{
  'transactions': <String>[
    'id', 'owner_id', 'amount', 'type', 'category', 'trip_id', 'source',
    'dedup_hash', 'confirm_status', 'note', 'split_json', 'kind',
    'counterparty', 'related_txn_no', 'is_shared', 'occurred_at',
    'created_at', 'updated_at', 'deleted_at', 'raw_json',
  ],
  'family_messages': <String>[
    'id', 'owner_id', 'author_name', 'content', 'image_url', 'is_pinned',
    'seq', 'pinned_by', 'pinned_at', 'edited_at', 'reply_to_id',
    'mentions_json', 'linked_entity_type', 'linked_entity_id', 'created_at',
    'updated_at', 'deleted_at', 'raw_json',
  ],
  'trips': <String>[
    'id', 'owner_id', 'city_name', 'province', 'country', 'lat', 'lng',
    'start_date', 'end_date', 'notes', 'photo_urls_json', 'visibility', 'rev',
    'companion_ids_json', 'created_at', 'updated_at', 'deleted_at', 'raw_json',
  ],
};

/// 把当前库的三张业务表改造成 v1 形态（无 account_scope、单列 id 主键），
/// 删除 v2 辅助表并设 `user_version = 1`，模拟旧版本留下的库文件。
Future<void> _downgradeToV1Shape(LocalDatabase db) async {
  for (final table in _kV1Columns.keys) {
    final cols = _kV1Columns[table]!.join(', ');
    final tmp = '${table}__v1_src';
    await db.customStatement('ALTER TABLE $table RENAME TO $tmp');
    await db.customStatement(_kV1Body[table]!);
    await db.customStatement(
      'INSERT INTO $table ($cols) SELECT $cols FROM $tmp',
    );
    await db.customStatement('DROP TABLE $tmp');
  }
  await db.customStatement('DROP TABLE IF EXISTS resource_sync_state');
  await db.customStatement('DROP TABLE IF EXISTS local_tombstones');
  await db.customStatement('PRAGMA user_version = 1');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('模式升级与幂等', () {
    test('v1 库文件原地升级：旧数据保留、补列/新表、复合主键允许同 id 多 scope', () async {
      final dir = await Directory.systemTemp.createTemp('lifeos_local_db_v21_');
      final file = p.join(dir.path, 'legacy_v1.sqlite');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {
          // 清理失败不影响断言。
        }
      });

      // 1) 先写入旧镜像数据（scope=''）。
      final first = await LocalDatabase.open(path: file);
      await first.syncTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '旧镜像'),
      ]);
      await first.syncFamilyMessages(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'm1',
          'owner_id': 'u1',
          'content': '旧消息',
          'seq': 3,
          'created_at': '2026-12-20T10:00:00',
        },
      ]);
      await first.syncTrips(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'p1',
          'owner_id': 'u1',
          'city_name': '杭州',
          'start_date': '2026-10-01',
        },
      ]);
      // 2) 改造为 v1 形态并设置 user_version=1，关闭。
      await _downgradeToV1Shape(first);
      await first.close();

      // 3) 重新打开：onUpgrade(1→2) 触发 ensureSchema 原地重建。
      final db = await LocalDatabase.open(path: file);
      addTearDown(db.close);

      for (final table in _kV1Columns.keys) {
        final cols = await db.customSelect('PRAGMA table_info("$table")').get();
        expect(
          cols.map((r) => r.data['name']),
          contains('account_scope'),
          reason: '$table 应补上 account_scope 列',
        );
      }
      final trace = await db.readScopedRows('transactions', includeDeleted: true);
      expect(trace.single['id'], 't1');
      expect(trace.single['amount'], 10.0);
      expect(trace.single['note'], '旧镜像');
      expect(trace.single['account_scope'], '');
      final msgs = await db.readScopedRows('family_messages');
      expect(msgs.single['id'], 'm1');
      expect(msgs.single['seq'], 3);
      final trips = await db.readScopedRows('trips');
      expect(trips.single['city_name'], '杭州');

      // 旧数据在默认 scope '' 下读得到。
      expect((await db.readCanonicalRows('transactions')).single['id'], 't1');

      // 复合主键：同一 id 可在新 scope 下并存且内容不同。
      await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[_txnRow('t1', amount: 99, note: '新表')],
        replace: false,
        afterSeq: 1,
        now: _at,
      );
      final scoped = await db.readScopedRows('transactions', scope: _scopeA);
      expect(scoped.single['amount'], 99.0);
      expect(scoped.single['note'], '新表');
      final legacy = await db.readCanonicalRows('transactions');
      expect(legacy.single['amount'], 10.0);
      expect(legacy.single['note'], '旧镜像');

      // 辅助表已补建：水位/版本可读。
      final state = await db.readSyncState(_scopeA, 'transactions');
      expect(state, isNotNull);
      expect(state!.commitVersion, 1);

      // ensureSchema 可重复调用（幂等），不再改动数据。
      await db.ensureSchema();
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA)).length,
        1,
      );
      expect(
        (await db.readScopedRows('transactions', scope: '', includeDeleted: true))
            .length,
        1,
      );

      // 升级后的库旧镜像（scope=''、非 delta-managed）仍可正常 sync。
      final diff = await db.syncTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '旧镜像'),
        _txnRow('t2', amount: 20, note: '新增'),
      ], softDeleteMissing: true);
      expect(diff.inserted, <String>['t2']);
      expect((await db.readScopedRows('transactions')).length, 2);
    });

    test('新库 ensureSchema 幂等；旧缓存迁移仍写 scope=""', () async {
      final db = await _openDb();
      await db.ensureSchema();
      await db.ensureSchema();
      await db.upsertTransactions(<Map<String, dynamic>>[_txnRow('u1')]);
      final rows = await db.readScopedRows('transactions', includeDeleted: true);
      expect(rows.single['account_scope'], '');
      expect(await db.listScopes(), isEmpty);
    });
  });

  group('applyResourceDelta：增量提交', () {
    test('增量 upsert/编辑/删除 + 缺失不删 + 水位与 commit_version 原子落盘', () async {
      final db = await _openDb();

      final r1 = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 10, note: '咖啡'),
          _txnRow('t2', amount: 20, note: '午餐'),
          _txnRow('t3', amount: 30, note: '打车'),
        ],
        replace: false,
        afterSeq: 5,
        nextCursor: 'cursor-5',
        upperBound: 10,
        permVersion: 2,
        now: _at,
      );
      expect(r1.applied, isTrue);
      expect(r1.upserted, 3);
      expect(r1.deleted, 0);
      expect(r1.tombstones, 0);
      expect(r1.commitVersion, 1);
      expect(r1.skipReason, isNull);

      final s1 = await db.readSyncState(_scopeA, 'transactions');
      expect(s1, isNotNull);
      expect(s1!.scope, _scopeA);
      expect(s1.resource, 'transactions');
      expect(s1.afterSeq, 5);
      expect(s1.nextCursor, 'cursor-5');
      expect(s1.upperBound, 10);
      expect(s1.permVersion, 2);
      expect(s1.commitVersion, 1);
      expect(s1.updatedAt, _stamp);
      expect(
        (await db.listScopes()),
        contains(_scopeA),
      );

      // 增量：编辑 t1（金额变化）、软删 t2（显式 deleted_at）；t3 不在本批 → 不删。
      final at2 = DateTime.utc(2026, 12, 21, 9, 0);
      final r2 = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 12.5, note: '咖啡+蛋糕'),
          _txnRow('t2', amount: 20, note: '午餐', deletedAt: '2026-12-21T08:30:00'),
        ],
        replace: false,
        afterSeq: 8,
        now: at2,
      );
      expect(r2.applied, isTrue);
      expect(r2.upserted, 1);
      expect(r2.deleted, 1);
      expect(r2.tombstones, 1);
      expect(r2.commitVersion, 2);

      final active = await db.readScopedRows('transactions', scope: _scopeA);
      expect(active.map((e) => e['id']), <String>['t1', 't3']);
      final t1 = active.firstWhere((e) => e['id'] == 't1');
      expect(t1['amount'], 12.5);
      expect(t1['note'], '咖啡+蛋糕');

      final all = await db.readScopedRows(
        'transactions',
        scope: _scopeA,
        includeDeleted: true,
      );
      expect(all.map((e) => e['id']), <String>['t1', 't2', 't3']);
      final t2 = all.firstWhere((e) => e['id'] == 't2');
      expect(t2['deleted_at'], '2026-12-21T08:30:00');

      // 墓碑已记录；被删行不出现在活跃读里。
      final tombs = await db.readTombstones(scope: _scopeA, resource: 'transactions');
      expect(tombs.single['row_key'], 't2');
      expect(tombs.single['deleted_at'], '2026-12-21T08:30:00');
      expect(tombs.single['updated_at'], '2026-12-20T09:00:00');

      // 水位更新；未传的字段存 null（不做合并）。
      final s2 = await db.readSyncState(_scopeA, 'transactions');
      expect(s2!.afterSeq, 8);
      expect(s2.nextCursor, isNull);
      expect(s2.upperBound, isNull);
      expect(s2.permVersion, isNull);
      expect(s2.commitVersion, 2);
      expect(s2.updatedAt, at2.toIso8601String());

      // 空增量：不删任何行，只推进版本。
      final r3 = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: const <Map<String, dynamic>>[],
        replace: false,
        afterSeq: 9,
        now: at2,
      );
      expect(r3.applied, isTrue);
      expect(r3.upserted, 0);
      expect(r3.deleted, 0);
      expect(r3.commitVersion, 3);
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA)).length,
        2,
      );

      // 其他 resource 同样可用（family_messages / trips）。
      final rm = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'family_messages',
        rows: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'm1',
            'owner_id': 'u1',
            'author_name': '妈妈',
            'content': '回家吃饭',
            'seq': 3,
            'created_at': '2026-12-20T10:00:00',
          },
          <String, dynamic>{
            'id': 'm2',
            'owner_id': 'u1',
            'author_name': '爸爸',
            'content': '好',
            'seq': 4,
            'created_at': '2026-12-20T10:01:00',
          },
        ],
        replace: false,
        afterSeq: 1,
        now: _at,
      );
      expect(rm.upserted, 2);
      expect(
        (await db.readScopedRows('family_messages', scope: _scopeA)).length,
        2,
      );
      final rt = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'trips',
        rows: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'p1',
            'owner_id': 'u1',
            'city_name': '杭州',
            'start_date': '2026-10-01',
            'rev': 4,
          },
        ],
        replace: false,
        now: _at,
      );
      expect(rt.upserted, 1);
      expect(
        (await db.readScopedRows('trips', scope: _scopeA)).single['city_name'],
        '杭州',
      );
      expect(await db.readSyncState(_scopeA, 'trips'), isNotNull);
    });

    test('非法参数：空 scope / 未知 resource 抛 ArgumentError，行非法抛 LocalDataException', () async {
      final db = await _openDb();
      await expectLater(
        db.applyResourceDelta(
          scope: '  ',
          resource: 'transactions',
          rows: const <Map<String, dynamic>>[],
          replace: false,
        ),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        db.applyResourceDelta(
          scope: _scopeA,
          resource: 'not_a_resource',
          rows: const <Map<String, dynamic>>[],
          replace: false,
        ),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        db.applyResourceDelta(
          scope: _scopeA,
          resource: 'transactions',
          rows: <Map<String, dynamic>>[
            <String, dynamic>{'owner_id': 'u1', 'amount': 1},
          ],
          replace: false,
        ),
        throwsA(isA<LocalDataException>()),
      );
      expect(await db.readSyncState(_scopeA, 'transactions'), isNull);
      expect(await db.isDeltaManaged(_scopeA, 'transactions'), isFalse);
    });

    test('replace=true 完整快照：同 scope 缺失行软删 + 墓碑；其他 scope 不受影响', () async {
      final db = await _openDb();

      await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 10),
          _txnRow('t2', amount: 20),
          _txnRow('t3', amount: 30),
        ],
        replace: false,
        afterSeq: 3,
        now: _at,
      );
      await db.applyResourceDelta(
        scope: _scopeB,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 100),
          _txnRow('t2', amount: 200),
          _txnRow('t3', amount: 300),
        ],
        replace: false,
        afterSeq: 3,
        now: _at,
      );

      // A 的完整快照只剩 t2（且被编辑）；t1/t3 缺失 → 软删 + 墓碑。
      final res = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[_txnRow('t2', amount: 25)],
        replace: true,
        afterSeq: 4,
        upperBound: 4,
        now: _at,
      );
      expect(res.applied, isTrue);
      expect(res.upserted, 1);
      expect(res.deleted, 2);
      expect(res.tombstones, 2);
      expect(res.commitVersion, 2);

      final aActive = await db.readScopedRows('transactions', scope: _scopeA);
      expect(aActive.map((e) => e['id']), <String>['t2']);
      expect(aActive.single['amount'], 25.0);
      final aAll = await db.readScopedRows(
        'transactions',
        scope: _scopeA,
        includeDeleted: true,
      );
      expect(aAll, hasLength(3));
      for (final id in <String>['t1', 't3']) {
        final row = aAll.firstWhere((e) => e['id'] == id);
        expect(row['deleted_at'], _stamp);
        expect(row['updated_at'], _stamp);
      }
      final tombsA = await db.readTombstones(
        scope: _scopeA,
        resource: 'transactions',
      );
      expect(tombsA.map((e) => e['row_key']), <String>['t1', 't3']);
      expect(tombsA.every((e) => e['deleted_at'] == _stamp), isTrue);

      // B 原封不动（活跃 3 行、无墓碑、水位没变）。
      final bActive = await db.readScopedRows('transactions', scope: _scopeB);
      expect(bActive.map((e) => e['id']), <String>['t1', 't2', 't3']);
      expect(
        _byId(bActive)['t1']!['amount'],
        100.0,
      );
      expect(
        await db.readTombstones(scope: _scopeB, resource: 'transactions'),
        isEmpty,
      );
      expect(
        (await db.readSyncState(_scopeB, 'transactions'))!.afterSeq,
        3,
      );

      // A 再提交一次相同快照：已软删的缺失行不重复计 deleted；t2 保持活跃。
      final again = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[_txnRow('t2', amount: 25)],
        replace: true,
        afterSeq: 5,
        now: _at,
      );
      expect(again.deleted, 0);
      expect(again.upserted, 1);
      expect(again.tombstones, 2);
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA)).length,
        1,
      );
    });

    test('回滚：批内非法行 / 外层事务抛错 → 旧行、墓碑、水位与 commit_version 不变', () async {
      final db = await _openDb();

      // 先提交一份基线（t1 活跃、t2 已删、水位 afterSeq=2）。
      final base = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 10, note: '基线'),
          _txnRow('t2', amount: 20, deletedAt: '2026-12-20T00:00:00'),
        ],
        replace: false,
        afterSeq: 2,
        nextCursor: 'c2',
        upperBound: 2,
        permVersion: 7,
        now: _at,
      );
      expect(base.commitVersion, 1);

      Future<void> expectBaselineIntact() async {
        final active = await db.readScopedRows('transactions', scope: _scopeA);
        expect(active.single['id'], 't1');
        expect(active.single['note'], '基线');
        expect(active.single['amount'], 10.0);
        final all = await db.readScopedRows(
          'transactions',
          scope: _scopeA,
          includeDeleted: true,
        );
        expect(all, hasLength(2));
        expect(_byId(all)['t2']!['deleted_at'], '2026-12-20T00:00:00');
        final tombs = await db.readTombstones(
          scope: _scopeA,
          resource: 'transactions',
        );
        expect(tombs.single['row_key'], 't2');
        final state = await db.readSyncState(_scopeA, 'transactions');
        expect(state!.afterSeq, 2);
        expect(state.nextCursor, 'c2');
        expect(state.upperBound, 2);
        expect(state.permVersion, 7);
        expect(state.commitVersion, 1);
        expect(state.updatedAt, _stamp);
      }

      // (a) 批内第 2 行非法：整批回滚，连第 1 行也不落库。
      await expectLater(
        db.applyResourceDelta(
          scope: _scopeA,
          resource: 'transactions',
          rows: <Map<String, dynamic>>[
            _txnRow('t1', amount: 999, note: '不该写入'),
            <String, dynamic>{'id': 'bad', 'amount': 'oops'},
          ],
          replace: true,
          afterSeq: 99,
          now: DateTime.utc(2026, 12, 22),
        ),
        throwsA(isA<LocalDataException>()),
      );
      await expectBaselineIntact();

      // (b) 外层事务在 delta 写入后抛错：嵌套加入外层 → 全部回滚
      //     （含 t3 插入、t1 软删墓碑、replace 缺失行软删、水位与版本）。
      await expectLater(
        db.runInTransaction(() async {
          final inner = await db.applyResourceDelta(
            scope: _scopeA,
            resource: 'transactions',
            rows: <Map<String, dynamic>>[
              _txnRow('t3', amount: 30),
              _txnRow('t1', amount: 10, deletedAt: '2026-12-22T00:00:00'),
            ],
            replace: true,
            afterSeq: 100,
            now: DateTime.utc(2026, 12, 22),
          );
          expect(inner.commitVersion, 2);
          // 事务内可见，外层抛错后应消失。
          expect(
            (await db.readScopedRows('transactions', scope: _scopeA)).single['id'],
            't3',
          );
          throw StateError('boom');
        }),
        throwsA(isA<StateError>()),
      );
      await expectBaselineIntact();
      expect(await db.readScopedRows('transactions', scope: _scopeA, includeDeleted: true), hasLength(2));

      // (c) 之后仍可正常提交（版本从 1 → 2，不是 3）。
      final after = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[_txnRow('t1', amount: 11, note: '恢复提交')],
        replace: false,
        afterSeq: 3,
        now: _at,
      );
      expect(after.commitVersion, 2);
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA)).single['note'],
        '恢复提交',
      );
    });

    test('runInTransaction：嵌套调用加入外层，提交后一起生效', () async {
      final db = await _openDb();
      final value = await db.runInTransaction(() async {
        await db.applyResourceDelta(
          scope: _scopeA,
          resource: 'transactions',
          rows: <Map<String, dynamic>>[_txnRow('t1', amount: 10)],
          replace: false,
          afterSeq: 1,
          now: _at,
        );
        return db.runInTransaction(() async {
          await db.applyResourceDelta(
            scope: _scopeB,
            resource: 'transactions',
            rows: <Map<String, dynamic>>[_txnRow('t1', amount: 20)],
            replace: false,
            afterSeq: 1,
            now: _at,
          );
          return 'ok';
        });
      });
      expect(value, 'ok');
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA)).single['amount'],
        10.0,
      );
      expect(
        (await db.readScopedRows('transactions', scope: _scopeB)).single['amount'],
        20.0,
      );
      expect((await db.readSyncState(_scopeA, 'transactions'))!.commitVersion, 1);
      expect((await db.readSyncState(_scopeB, 'transactions'))!.commitVersion, 1);
    });
  });

  group('scope 隔离', () {
    test('A 的记录不出现在 B；readCanonicalRows/readScopedRows/listScopes', () async {
      final db = await _openDb();

      await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('same-id', amount: 10, note: 'A 的记录', occurredAt: '2026-12-20T08:00:00'),
        ],
        replace: false,
        afterSeq: 1,
        now: _at,
      );
      await db.applyResourceDelta(
        scope: _scopeB,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('same-id', amount: 99, note: 'B 的记录', occurredAt: '2026-12-20T09:00:00'),
        ],
        replace: false,
        afterSeq: 1,
        now: _at,
      );
      // 只有 sync_state / 空快照的 scope 也应出现在 listScopes。
      await db.applyResourceDelta(
        scope: 'srv1|inst1|memberC',
        resource: 'trips',
        rows: const <Map<String, dynamic>>[],
        replace: true,
        afterSeq: 0,
        now: _at,
      );
      // 旧/未分区数据（legacy）仍保留在 scope=''。
      await db.syncTransactions(<Map<String, dynamic>>[
        _txnRow('legacy-id', amount: 1, note: '旧镜像'),
      ]);

      // 同一 id 在两个 scope 各自存在、内容不同。
      final scopedA = await db.readScopedRows('transactions', scope: _scopeA);
      final scopedB = await db.readScopedRows('transactions', scope: _scopeB);
      expect(scopedA.single['id'], 'same-id');
      expect(scopedA.single['amount'], 10.0);
      expect(scopedA.single['note'], 'A 的记录');
      expect(scopedA.single['account_scope'], _scopeA);
      expect(scopedB.single['id'], 'same-id');
      expect(scopedB.single['amount'], 99.0);
      expect(scopedB.single['note'], 'B 的记录');
      expect(scopedB.single['account_scope'], _scopeB);

      // readCanonicalRows 按 scope 过滤：A 看不到 B，也看不到 legacy。
      final canonA = await db.readCanonicalRows('transactions', scope: _scopeA);
      expect(canonA.single['note'], 'A 的记录');
      final canonB = await db.readCanonicalRows('transactions', scope: _scopeB);
      expect(canonB.single['note'], 'B 的记录');
      final canonDefault = await db.readCanonicalRows('transactions');
      expect(canonDefault.single['id'], 'legacy-id');
      expect(await db.readCanonicalRows('trips', scope: _scopeA), isEmpty);

      // 没有 row 数据的 scope 不出现在 listScopes；'' 永远不出现。
      final scopes = await db.listScopes();
      expect(scopes, containsAll(<String>[
        _scopeA,
        _scopeB,
        'srv1|inst1|memberC',
      ]));
      expect(scopes, isNot(contains('')));
      expect(scopes.where((s) => s == _scopeA).length, 1);

      // 未知表名。
      await expectLater(
        db.readScopedRows('not_a_table'),
        throwsA(isA<LocalDataException>()),
      );
    });
  });

  group('旧镜像守卫', () {
    test('delta-managed 后 syncTransactions(softDeleteMissing:true) 是 no-op', () async {
      final db = await _openDb();
      await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 10, note: 'delta 写入'),
          _txnRow('t2', amount: 20, note: 'delta 写入'),
        ],
        replace: false,
        afterSeq: 4,
        now: _at,
      );
      expect(await db.isDeltaManaged(_scopeA, 'transactions'), isTrue);

      LocalCommitResult? observed;
      final diff = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t3', amount: 30, note: '旧镜像')],
        softDeleteMissing: true,
        scope: _scopeA,
        at: _at,
        onCommitResult: (r) => observed = r,
      );
      expect(diff.hasChanges, isFalse);
      expect(diff.inserted, isEmpty);
      expect(diff.updated, isEmpty);
      expect(diff.missing, isEmpty);
      expect(observed, isNotNull);
      expect(observed!.applied, isFalse);
      expect(observed!.skipReason, 'delta_managed');
      expect(observed!.commitVersion, 1);

      // delta 数据未被覆盖、未被软删，旧镜像行也没写进来。
      final rows = await db.readScopedRows('transactions', scope: _scopeA);
      expect(rows.map((e) => e['id']), <String>['t1', 't2']);
      expect(rows.every((e) => e['note'] == 'delta 写入'), isTrue);
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA, includeDeleted: true))
            .length,
        2,
      );

      // 其他表的同 scope 未被标记：旧镜像仍可用。
      final msgDiff = await db.syncFamilyMessages(
        <Map<String, dynamic>>[
          <String, dynamic>{'id': 'm1', 'owner_id': 'u1', 'content': '旧镜像消息'},
        ],
        scope: _scopeA,
      );
      expect(msgDiff.inserted, <String>['m1']);
    });

    test('observedCommitVersion：不匹配跳过、匹配才写（非 delta-managed scope）', () async {
      final db = await _openDb();
      // 手动写入一条 sync_state（commit_version=3），不置 delta_managed：
      // 模拟该 scope 已有新事务提交但旧镜像尚未被标记关闭的场景。
      await db.customStatement(
        'INSERT INTO resource_sync_state '
        '(scope, resource, after_seq, next_cursor, upper_bound, perm_version, '
        'commit_version, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        <Object?>[_scopeA, 'transactions', 3, null, 3, 1, 3, _stamp],
      );
      expect(await db.isDeltaManaged(_scopeA, 'transactions'), isFalse);

      // 旧镜像拿着旧版本（2 != 3）晚到 → 跳过，不覆盖任何行。
      LocalCommitResult? stale;
      final skipped = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t_old', amount: 1)],
        softDeleteMissing: true,
        scope: _scopeA,
        observedCommitVersion: 2,
        onCommitResult: (r) => stale = r,
      );
      expect(skipped.hasChanges, isFalse);
      expect(stale!.applied, isFalse);
      expect(stale!.skipReason, 'superseded_by_delta');
      expect(stale!.commitVersion, 3);
      expect(await db.readScopedRows('transactions', scope: _scopeA), isEmpty);

      // 版本一致（3 == 3）→ 正常写入。
      LocalCommitResult? ok;
      final applied = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t_ok', amount: 2)],
        softDeleteMissing: true,
        scope: _scopeA,
        observedCommitVersion: 3,
        onCommitResult: (r) => ok = r,
      );
      expect(applied.inserted, <String>['t_ok']);
      expect(ok, isNull); // 未跳过不回调

      // 未提供 observedCommitVersion 时保持旧行为（不做版本比对）。
      final plain = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t_ok', amount: 2), _txnRow('t2', amount: 5)],
        scope: _scopeA,
      );
      expect(plain.inserted, <String>['t2']);
    });
  });

  group('墓碑与恢复', () {
    test('删除压过先到的活跃行；后续活跃行恢复并清墓碑（按给定顺序 LWW）', () async {
      final db = await _openDb();

      // 起步：t1 活跃。
      final r0 = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[_txnRow('t1', amount: 10, note: 'v1')],
        replace: false,
        afterSeq: 1,
        now: _at,
      );
      expect(r0.upserted, 1);
      expect(
        await db.readTombstones(scope: _scopeA, resource: 'transactions'),
        isEmpty,
      );

      // 同一批里先活跃（旧）后删除（新）：按顺序后者生效。
      final r1 = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 10, note: '旧活跃行', updatedAt: '2026-12-20T09:00:00'),
          _txnRow(
            't1',
            amount: 10,
            note: '已删除',
            deletedAt: '2026-12-21T00:00:00',
            updatedAt: '2026-12-21T00:00:00',
          ),
        ],
        replace: false,
        afterSeq: 2,
        now: _at,
      );
      expect(r1.upserted, 1);
      expect(r1.deleted, 1);
      expect(r1.tombstones, 1);
      expect(await db.readScopedRows('transactions', scope: _scopeA), isEmpty);
      final stored = await db.readScopedRows(
        'transactions',
        scope: _scopeA,
        includeDeleted: true,
      );
      expect(stored.single['deleted_at'], '2026-12-21T00:00:00');
      final tombs = await db.readTombstones(
        scope: _scopeA,
        resource: 'transactions',
      );
      expect(tombs.single['row_key'], 't1');
      expect(tombs.single['deleted_at'], '2026-12-21T00:00:00');
      expect(tombs.single['updated_at'], '2026-12-21T00:00:00');

      // 之后的增量再带活跃行（服务端恢复）：重新活跃并清除墓碑。
      final r2 = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 10, note: '已恢复', updatedAt: '2026-12-22T00:00:00'),
        ],
        replace: false,
        afterSeq: 3,
        now: _at,
      );
      expect(r2.upserted, 1);
      expect(r2.deleted, 0);
      final restored = await db.readScopedRows('transactions', scope: _scopeA);
      expect(restored.single['id'], 't1');
      expect(restored.single['note'], '已恢复');
      expect(restored.single['deleted_at'], isNull);
      expect(
        await db.readTombstones(scope: _scopeA, resource: 'transactions'),
        isEmpty,
      );

      // 同批先删后恢复：最后写入者（活跃）生效，且不应留下墓碑。
      final r3 = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', deletedAt: '2026-12-23T00:00:00'),
          _txnRow('t1', amount: 10, note: '同批恢复', updatedAt: '2026-12-23T01:00:00'),
        ],
        replace: false,
        afterSeq: 4,
        now: _at,
      );
      expect(r3.deleted, 1);
      expect(r3.upserted, 1);
      expect(r3.tombstones, 1);
      expect(
        await db.readTombstones(scope: _scopeA, resource: 'transactions'),
        isEmpty,
      );
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA)).single['note'],
        '同批恢复',
      );
    });
  });

  group('resetResourceState', () {
    test('只清水位/版本，不清业务行与墓碑；之后可从零重新提交', () async {
      final db = await _openDb();
      await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[
          _txnRow('t1', amount: 10),
          _txnRow('t2', amount: 20, deletedAt: '2026-12-20T00:00:00'),
        ],
        replace: false,
        afterSeq: 4,
        nextCursor: 'c4',
        upperBound: 4,
        permVersion: 2,
        now: _at,
      );
      expect((await db.readSyncState(_scopeA, 'transactions'))!.commitVersion, 1);

      await db.resetResourceState(_scopeA, 'transactions');
      expect(await db.readSyncState(_scopeA, 'transactions'), isNull);
      // 不清业务行：客户端继续展示旧数据，不把缺失水位当空列表。
      final active = await db.readScopedRows('transactions', scope: _scopeA);
      expect(active.map((e) => e['id']), <String>['t1']);
      final all = await db.readScopedRows(
        'transactions',
        scope: _scopeA,
        includeDeleted: true,
      );
      expect(all, hasLength(2));
      // 墓碑与 delta-managed 标记同样保留。
      expect(
        (await db.readTombstones(scope: _scopeA, resource: 'transactions'))
            .single['row_key'],
        't2',
      );
      expect(await db.isDeltaManaged(_scopeA, 'transactions'), isTrue);

      // 从零重新提交：commit_version 回到 1，水位按新入参落盘。
      final again = await db.applyResourceDelta(
        scope: _scopeA,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[_txnRow('t1', amount: 12)],
        replace: true,
        afterSeq: 1,
        now: _at,
      );
      expect(again.applied, isTrue);
      expect(again.commitVersion, 1);
      expect(again.deleted, 0); // t2 早已软删
      final state = await db.readSyncState(_scopeA, 'transactions');
      expect(state!.afterSeq, 1);
      expect(state.nextCursor, isNull);
      expect(state.upperBound, isNull);
      expect(state.permVersion, isNull);
      expect(
        (await db.readScopedRows('transactions', scope: _scopeA)).single['amount'],
        12.0,
      );

      // reset 后旧镜像仍被 delta_managed 关闭。
      LocalCommitResult? guarded;
      final diff = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t_mirror', amount: 1)],
        scope: _scopeA,
        onCommitResult: (r) => guarded = r,
      );
      expect(diff.hasChanges, isFalse);
      expect(guarded!.skipReason, 'delta_managed');

      // clearDeltaManaged: true 才重新允许旧镜像写入。
      await db.resetResourceState(
        _scopeA,
        'transactions',
        clearDeltaManaged: true,
      );
      expect(await db.isDeltaManaged(_scopeA, 'transactions'), isFalse);
      expect(await db.readSyncState(_scopeA, 'transactions'), isNull);
      final mirror = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t1', amount: 12), _txnRow('t_mirror', amount: 1)],
        scope: _scopeA,
      );
      expect(mirror.inserted, <String>['t_mirror']);

      // deleteRows: true 物理删除该 scope 业务行与墓碑（其他 scope 不受影响）。
      await db.applyResourceDelta(
        scope: _scopeB,
        resource: 'transactions',
        rows: <Map<String, dynamic>>[_txnRow('t1', amount: 5)],
        replace: false,
        afterSeq: 1,
        now: _at,
      );
      await db.resetResourceState(
        _scopeA,
        'transactions',
        deleteRows: true,
      );
      expect(
        await db.readScopedRows(
          'transactions',
          scope: _scopeA,
          includeDeleted: true,
        ),
        isEmpty,
      );
      expect(
        await db.readTombstones(scope: _scopeA, resource: 'transactions'),
        isEmpty,
      );
      expect(
        (await db.readScopedRows('transactions', scope: _scopeB)).single['amount'],
        5.0,
      );
    });

    test('非法参数校验', () async {
      final db = await _openDb();
      await expectLater(
        db.resetResourceState('', 'transactions'),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        db.resetResourceState(_scopeA, 'bad'),
        throwsA(isA<ArgumentError>()),
      );
      expect(await db.listScopes(), isEmpty);
    });
  });
}
