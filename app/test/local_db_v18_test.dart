// LifeOS v2.0 · Drift 本地离线库 + 旧 SharedPreferences 缓存迁移测试。
//
// 使用真实 SQLite（`NativeDatabase.memory()`，Windows 上由 sqlite3_flutter_libs /
// sqlite3 动态库提供），不依赖 path_provider 与平台通道。
//
// 运行：flutter test --no-pub test/local_db_v18_test.dart
import 'dart:convert';

import 'package:drift/drift.dart' show QueryExecutor, driftRuntimeOptions;
import 'package:drift/native.dart' show NativeDatabase;
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/local_db.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 固定时钟，保证软删时间戳可断言。
final DateTime _at = DateTime.utc(2026, 12, 20, 12, 0);

Future<LocalDatabase> _openDb() async {
  final db = await LocalDatabase.open(executor: NativeDatabase.memory());
  addTearDown(() async {
    await db.close();
  });
  return db;
}

Future<SharedPreferences> _prefs([Map<String, Object> values = const {}]) async {
  SharedPreferences.setMockInitialValues(values);
  return SharedPreferences.getInstance();
}

Map<String, Object> _legacyPrefs() => <String, Object>{
  'cache_transactions': jsonEncode(<Map<String, dynamic>>[
    <String, dynamic>{
      'id': 't1',
      'owner_id': 'u1',
      'amount': 125.5,
      'type': 'expense',
      'category': '餐饮',
      'note': '午餐',
      'occurred_at': '2026-12-20T12:00:00',
      'created_at': '2026-12-20T12:01:00',
      'updated_at': '2026-12-20T12:01:00',
    },
    <String, dynamic>{
      // 金额为数字字符串、is_shared 为 bool：规范化后应为 88.8 / 1。
      'id': 't2',
      'owner_id': 'u1',
      'amount': '88.80',
      'type': 'income',
      'category': '工资',
      'note': '报销',
      'is_shared': true,
      'occurred_at': '2026-12-19T09:00:00',
    },
    <String, dynamic>{
      'id': 't3',
      'owner_id': 'u2',
      'amount': 12,
      'type': 'expense',
      'category': '交通',
      'deleted_at': '2026-12-18T00:00:00',
      'occurred_at': '2026-12-17T08:00:00',
    },
  ]),
  'cache_messages': jsonEncode(<Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'm1',
      'owner_id': 'u1',
      'author_name': '妈妈',
      'content': '回家吃饭',
      'seq': 3,
      'is_pinned': 1,
      'mentions_json': <String>['u1'],
      'created_at': '2026-12-20T10:00:00',
    },
    <String, dynamic>{
      'id': 'm2',
      'owner_id': 'u2',
      'author_name': '爸爸',
      'content': '好',
      'seq': '5',
      'created_at': '2026-12-20T10:01:00',
    },
  ]),
  'cache_trips': jsonEncode(<Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'p1',
      'owner_id': 'u1',
      'city_name': '杭州',
      'province': '浙江',
      'start_date': '2026-10-01',
      'end_date': '2026-10-03',
      'notes': '西湖',
      'lat': 30.25,
      'lng': 120.16,
      'photo_urls': <String>['a.jpg'],
      'rev': 2,
    },
    <String, dynamic>{
      // 旧缓存只有 title 时回填到 city_name；缺省 rev=1、photo_urls_json='[]'。
      'id': 'p2',
      'owner_id': 'u1',
      'title': '旧标题城市',
      'start_date': '2026-05-01',
      'end_date': null,
    },
  ]),
};

Map<String, Map<String, dynamic>> _byId(List<Map<String, dynamic>> rows) =>
    <String, Map<String, dynamic>>{
      for (final row in rows) row['id'] as String: row,
    };

/// 允许在 verify 前注入 SQL（模拟写入后被篡改/丢行，走真实的 verifyMigration 对比）。
class _HookDb extends LocalDatabase {
  _HookDb(super.executor, {this.onVerify});

  final Future<void> Function(LocalDatabase db)? onVerify;

  @override
  Future<MigrationVerification> verifyMigration(LegacySnapshot snapshot) async {
    await onVerify?.call(this);
    return super.verifyMigration(snapshot);
  }
}

/// 直接让校验返回失败（模拟行数不一致）。
class _FailingVerifyDb extends LocalDatabase {
  _FailingVerifyDb(super.executor);

  @override
  Future<MigrationVerification> verifyMigration(LegacySnapshot snapshot) async {
    return const MigrationVerification(
      ok: false,
      issues: <String>['simulated row-count mismatch'],
      checkedFields: 0,
    );
  }
}

Map<String, dynamic> _txnRow(
  String id, {
  double amount = 10,
  String note = '咖啡',
  String occurredAt = '2026-12-20T09:00:00',
  String category = '餐饮',
}) => <String, dynamic>{
  'id': id,
  'owner_id': 'u1',
  'amount': amount,
  'type': 'expense',
  'category': category,
  'note': note,
  'occurred_at': occurredAt,
  'created_at': occurredAt,
  'updated_at': occurredAt,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 测试里会顺序打开多个内存库（各自独立 executor），关闭 drift 的调试期重复提示。
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('旧缓存 → drift 首次迁移', () {
    test('成功：三表行数与关键字段一致，旧缓存保留，写成功标记', () async {
      final db = await _openDb();
      final values = _legacyPrefs();
      final prefs = await _prefs(values);

      final result = await LocalDatabase.migrateFromLegacy(
        prefs,
        database: db,
      );

      expect(result.ok, isTrue);
      expect(result.skipped, isFalse);
      expect(result.fallback, isNull);
      expect(result.degraded, isFalse);
      expect(result.migratedTransactions, 3);
      expect(result.migratedFamilyMessages, 2);
      expect(result.migratedTrips, 2);
      expect(
        result.counts,
        const LocalCounts(
          transactions: 3,
          activeTransactions: 2,
          familyMessages: 2,
          activeFamilyMessages: 2,
          trips: 2,
          activeTrips: 2,
        ),
      );
      expect(await db.counts(), result.counts);

      // SharedPreferences 标记。
      expect(prefs.getBool(kLegacyMigratedFlagKey), isTrue);
      expect(prefs.getString(kLegacyMigrationVersionKey), '1');
      expect(prefs.getBool(kLegacyDegradedFlagKey), isNull);
      expect(prefs.getString(kLegacyDegradedReasonKey), isNull);
      // 库内标记。
      expect(await db.readMeta('legacy_migrated_v1'), '1');

      // transactions：金额/类型/布尔/软删/原始 JSON 保留。
      final txns = _byId(await db.readAll('transactions'));
      expect(txns.keys, unorderedEquals(<String>['t1', 't2', 't3']));
      expect(txns['t1']!['amount'], 125.5);
      expect(txns['t1']!['owner_id'], 'u1');
      expect(txns['t1']!['type'], 'expense');
      expect(txns['t1']!['category'], '餐饮');
      expect(txns['t1']!['note'], '午餐');
      expect(txns['t1']!['occurred_at'], '2026-12-20T12:00:00');
      expect(txns['t1']!['created_at'], '2026-12-20T12:01:00');
      expect(txns['t1']!['confirm_status'], 'confirmed');
      expect(txns['t1']!['source'], 'manual');
      expect(txns['t1']!['deleted_at'], isNull);

      expect(txns['t2']!['amount'], 88.8);
      expect(txns['t2']!['type'], 'income');
      expect(txns['t2']!['is_shared'], 1);
      expect(txns['t2']!['category'], '工资');
      expect(txns['t2']!['created_at'], '');
      // raw_json 保留原始行（未规范化的 '88.80' 仍在）。
      final rawT2 = jsonDecode(txns['t2']!['raw_json'] as String) as Map;
      expect(rawT2['amount'], '88.80');
      expect(rawT2['is_shared'], true);

      expect(txns['t3']!['deleted_at'], '2026-12-18T00:00:00');
      expect(txns['t3']!['owner_id'], 'u2');

      // family_messages：seq/is_pinned/mentions_json。
      final msgs = _byId(await db.readAll('family_messages'));
      expect(msgs.keys, unorderedEquals(<String>['m1', 'm2']));
      expect(msgs['m1']!['author_name'], '妈妈');
      expect(msgs['m1']!['content'], '回家吃饭');
      expect(msgs['m1']!['seq'], 3);
      expect(msgs['m1']!['is_pinned'], 1);
      expect(msgs['m1']!['mentions_json'], jsonEncode(<String>['u1']));
      expect(msgs['m1']!['owner_id'], 'u1');
      expect(msgs['m2']!['seq'], 5);
      expect(msgs['m2']!['is_pinned'], 0);
      expect(msgs['m2']!['mentions_json'], '[]');

      // trips：city_name 对齐 AppState 真实字段；title 回填；默认值。
      final trips = _byId(await db.readAll('trips'));
      expect(trips.keys, unorderedEquals(<String>['p1', 'p2']));
      expect(trips['p1']!['city_name'], '杭州');
      expect(trips['p1']!['province'], '浙江');
      expect(trips['p1']!['start_date'], '2026-10-01');
      expect(trips['p1']!['end_date'], '2026-10-03');
      expect(trips['p1']!['lat'], 30.25);
      expect(trips['p1']!['lng'], 120.16);
      expect(trips['p1']!['rev'], 2);
      expect(trips['p1']!['visibility'], 'family');
      expect(
        jsonDecode(trips['p1']!['photo_urls_json'] as String),
        <String>['a.jpg'],
      );
      expect(trips['p2']!['city_name'], '旧标题城市');
      expect(trips['p2']!['end_date'], isNull);
      expect(trips['p2']!['rev'], 1);
      expect(trips['p2']!['photo_urls_json'], '[]');
      expect(trips['p2']!['companion_ids_json'], '[]');

      // 旧缓存一个字节都不动。
      expect(prefs.getString('cache_transactions'), values['cache_transactions']);
      expect(prefs.getString('cache_messages'), values['cache_messages']);
      expect(prefs.getString('cache_trips'), values['cache_trips']);
    });

    test('幂等：第二次调用直接 skipped，不重复写行', () async {
      final db = await _openDb();
      final prefs = await _prefs(_legacyPrefs());

      final first = await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(first.ok, isTrue);
      expect(first.skipped, isFalse);

      final second = await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(second.ok, isTrue);
      expect(second.skipped, isTrue);
      expect(second.fallback, isNull);
      expect(second.migratedTransactions, 0);
      expect(second.migratedFamilyMessages, 0);
      expect(second.migratedTrips, 0);
      expect(second.counts, first.counts);
      expect(await db.counts(), first.counts);
      expect((await db.readAll('transactions')), hasLength(3));
      expect((await db.readAll('family_messages')), hasLength(2));
      expect((await db.readAll('trips')), hasLength(2));
    });

    test('幂等失效兜底：prefs 标记在但库被清空 → 重新迁移而非误跳过', () async {
      final db = await _openDb();
      final prefs = await _prefs(_legacyPrefs());
      await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(prefs.getBool(kLegacyMigratedFlagKey), isTrue);

      // 模拟库文件被清 / 换库：清空三表与库内标记。
      for (final table in <String>['transactions', 'family_messages', 'trips']) {
        await db.customStatement('DELETE FROM $table');
      }
      await db.customStatement("DELETE FROM local_meta WHERE key = 'legacy_migrated_v1'");

      final again = await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(again.ok, isTrue);
      expect(again.skipped, isFalse);
      expect(again.migratedTransactions, 3);
      expect((await db.counts()).total, 7);
    });

    test('force=true：重跑迁移按 id upsert，不产生重复行、更新生效', () async {
      final db = await _openDb();
      final values = _legacyPrefs();
      final prefs = await _prefs(values);
      await LocalDatabase.migrateFromLegacy(prefs, database: db);

      // 修改旧缓存中 t1 的备注后再 force。
      final rows = (jsonDecode(values['cache_transactions']! as String) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      rows.firstWhere((e) => e['id'] == 't1')['note'] = '午餐（已改）';
      await prefs.setString('cache_transactions', jsonEncode(rows));

      final forced = await LocalDatabase.migrateFromLegacy(
        prefs,
        database: db,
        force: true,
      );
      expect(forced.ok, isTrue);
      expect(forced.skipped, isFalse);
      expect(forced.migratedTransactions, 3);
      expect(await db.counts(), forced.counts);
      expect((await db.readAll('transactions')).length, 3);
      final txns = _byId(await db.readAll('transactions'));
      expect(txns['t1']!['note'], '午餐（已改）');
    });

    test('兼容 lifeos_* 别名 key（cache_* 不存在时）', () async {
      final db = await _openDb();
      final prefs = await _prefs(<String, Object>{
        'lifeos_transactions': jsonEncode(<Map<String, dynamic>>[
          _txnRow('l1', amount: 33.3, note: '别名交易'),
        ]),
        'lifeos_family_messages': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'lm1',
            'owner_id': 'u1',
            'content': '别名消息',
            'seq': 9,
            'created_at': '2026-12-20T10:00:00',
          },
        ]),
        'lifeos_trips': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'lp1',
            'owner_id': 'u1',
            'city_name': '成都',
            'start_date': '2026-04-01',
          },
        ]),
      });

      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(result.ok, isTrue);
      expect(result.counts.transactions, 1);
      expect(result.counts.familyMessages, 1);
      expect(result.counts.trips, 1);
      expect((await db.readAll('trips')).single['city_name'], '成都');
      expect((await db.readAll('family_messages')).single['seq'], 9);
    });

    test('重复 id 的旧数据：后者覆盖前者，只落一行', () async {
      final db = await _openDb();
      final prefs = await _prefs(<String, Object>{
        'cache_transactions': jsonEncode(<Map<String, dynamic>>[
          _txnRow('dup', amount: 10, note: '旧'),
          _txnRow('dup', amount: 20, note: '新'),
        ]),
      });
      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(result.ok, isTrue);
      expect(result.migratedTransactions, 1);
      final row = (await db.readAll('transactions')).single;
      expect(row['amount'], 20);
      expect(row['note'], '新');
    });

    test('旧缓存全空 / 缺 key：成功迁移 0 行并写标记', () async {
      final db = await _openDb();
      final prefs = await _prefs();
      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(result.ok, isTrue);
      expect(result.skipped, isFalse);
      expect(result.counts.total, 0);
      expect(prefs.getBool(kLegacyMigratedFlagKey), isTrue);
      expect(prefs.getBool(kLegacyDegradedFlagKey), isNull);
    });

    test('executor 注入模式：内部创建临时库、结束即关闭并释放资源', () async {
      final prefs = await _prefs(_legacyPrefs());
      final result = await LocalDatabase.migrateFromLegacy(
        prefs,
        executor: NativeDatabase.memory(),
      );
      expect(result.ok, isTrue);
      expect(result.counts.total, 7);
      expect(result.toJson()['fallback'], isNull);
      expect((result.toJson()['counts']! as Map)['transactions'], 3);
    });
  });

  group('迁移失败 → 回退 SharedPreferences（不丢旧缓存）', () {
    test('校验失败（模拟）：整体回滚、三表 0 行、降级标记写入、旧缓存保留', () async {
      final db = _FailingVerifyDb(NativeDatabase.memory());
      addTearDown(db.close);
      final values = _legacyPrefs();
      final prefs = await _prefs(values);

      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);

      expect(result.ok, isFalse);
      expect(result.skipped, isFalse);
      expect(result.degraded, isTrue);
      expect(result.fallback, 'shared_preferences');
      expect(result.fallback, kLegacyFallback);
      expect(result.reason, contains('迁移校验失败'));
      expect(result.reason, contains('simulated row-count mismatch'));
      expect(result.migratedTransactions, 0);
      expect(result.counts.total, 0);

      // 事务回滚：没有半写入的数据，也没有库内成功标记。
      expect(await db.readAll('transactions'), isEmpty);
      expect(await db.readAll('family_messages'), isEmpty);
      expect(await db.readAll('trips'), isEmpty);
      expect(await db.readMeta('legacy_migrated_v1'), isNull);
      expect(await db.counts(), const LocalCounts.zero());

      // prefs：未写成功标记、写了降级标记与原因；旧缓存原样保留。
      expect(prefs.getBool(kLegacyMigratedFlagKey), isNull);
      expect(prefs.getBool(kLegacyDegradedFlagKey), isTrue);
      expect(prefs.getString(kLegacyDegradedReasonKey), contains('校验失败'));
      expect(prefs.getString('cache_transactions'), values['cache_transactions']);
      expect(prefs.getString('cache_messages'), values['cache_messages']);
      expect(prefs.getString('cache_trips'), values['cache_trips']);
    });

    test('真实 verify：写入后金额被篡改 → 报出字段不一致并回滚', () async {
      final db = _HookDb(
        NativeDatabase.memory(),
        onVerify: (d) async {
          await d.customStatement(
            "UPDATE transactions SET amount = 999 WHERE id = 't1'",
          );
        },
      );
      addTearDown(db.close);
      final prefs = await _prefs(_legacyPrefs());

      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);

      expect(result.ok, isFalse);
      expect(result.fallback, kLegacyFallback);
      expect(result.reason, contains('transactions[t1].amount 不一致'));
      expect(result.reason, contains('期望 125.5'));
      expect(result.reason, contains('实际 999.0'));
      expect(await db.counts(), const LocalCounts.zero());
      expect(prefs.getBool(kLegacyDegradedFlagKey), isTrue);
      expect(prefs.getBool(kLegacyMigratedFlagKey), isNull);
    });

    test('真实 verify：写入后丢行 → 报出缺少行 id 与行数不足并回滚', () async {
      final db = _HookDb(
        NativeDatabase.memory(),
        onVerify: (d) async {
          await d.customStatement("DELETE FROM family_messages WHERE id = 'm2'");
        },
      );
      addTearDown(db.close);
      final prefs = await _prefs(_legacyPrefs());

      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);

      expect(result.ok, isFalse);
      expect(result.reason, contains('family_messages: 缺少行 id=m2'));
      expect(result.reason, contains('family_messages: 行数不足（期望至少 2，实际 1）'));
      expect(await db.readAll('transactions'), isEmpty);
      expect(await db.readAll('trips'), isEmpty);
    });

    test('真实 verify：owner_id / seq 不一致也会被抓到', () async {
      final db = _HookDb(
        NativeDatabase.memory(),
        onVerify: (d) async {
          await d.customStatement(
            "UPDATE family_messages SET owner_id = 'hacker', seq = 99 WHERE id = 'm1'",
          );
        },
      );
      addTearDown(db.close);
      final prefs = await _prefs(_legacyPrefs());

      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);

      expect(result.ok, isFalse);
      expect(result.reason, contains('family_messages[m1].owner_id 不一致'));
    });

    test('损坏 JSON：cache_transactions 非法 → 回退、旧缓存保留、库为空', () async {
      final db = await _openDb();
      final values = <String, Object>{
        'cache_transactions': '{bad json',
        'cache_messages': _legacyPrefs()['cache_messages']!,
      };
      final prefs = await _prefs(values);

      final result = await LocalDatabase.migrateFromLegacy(prefs, database: db);

      expect(result.ok, isFalse);
      expect(result.fallback, kLegacyFallback);
      expect(result.reason, contains('cache_transactions'));
      expect(result.reason, contains('不是合法 JSON'));
      expect(await db.counts(), const LocalCounts.zero());
      expect(prefs.getBool(kLegacyDegradedFlagKey), isTrue);
      expect(prefs.getBool(kLegacyMigratedFlagKey), isNull);
      expect(prefs.getString('cache_transactions'), '{bad json');
      expect(prefs.getString('cache_messages'), values['cache_messages']);
    });

    test('JSON 结构非法：非数组 / 元素非对象 → 回退', () async {
      final db = await _openDb();

      final p1 = await _prefs(<String, Object>{
        'cache_messages': '{"not":"a list"}',
      });
      final r1 = await LocalDatabase.migrateFromLegacy(p1, database: db);
      expect(r1.ok, isFalse);
      expect(r1.reason, contains('cache_messages 应为 JSON 数组'));
      expect(p1.getBool(kLegacyDegradedFlagKey), isTrue);
      expect(p1.getString('cache_messages'), '{"not":"a list"}');

      final p2 = await _prefs(<String, Object>{
        'cache_trips': '[1, 2, "x"]',
      });
      final r2 = await LocalDatabase.migrateFromLegacy(p2, database: db);
      expect(r2.ok, isFalse);
      expect(r2.reason, contains('cache_trips[0] 不是 JSON 对象'));
      expect(p2.getString('cache_trips'), '[1, 2, "x"]');
      expect(await db.counts(), const LocalCounts.zero());
    });

    test('非法金额：非数字字符串 / NaN / Infinity → 回退且不写半截数据', () async {
      final db = await _openDb();

      for (final bad in <Object>['abc', 'NaN', 'Infinity', '-inf']) {
        final raw = jsonEncode(<Map<String, dynamic>>[
          _txnRow('ok1', amount: 10),
          <String, dynamic>{'id': 'bad1', 'owner_id': 'u1', 'amount': bad},
        ]);
        final prefs = await _prefs(<String, Object>{'cache_transactions': raw});
        final result = await LocalDatabase.migrateFromLegacy(
          prefs,
          database: db,
        );
        expect(result.ok, isFalse, reason: 'amount=$bad');
        expect(result.fallback, kLegacyFallback);
        expect(result.reason, contains('amount 非法'));
        expect(prefs.getBool(kLegacyDegradedFlagKey), isTrue);
        expect(prefs.getString('cache_transactions'), raw);
        expect(await db.counts(), const LocalCounts.zero());
      }
    });

    test('非法行：缺 id / 空 id / 非字符串列表字段容错', () async {
      final db = await _openDb();

      final p1 = await _prefs(<String, Object>{
        'cache_transactions': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{'owner_id': 'u1', 'amount': 10},
        ]),
      });
      final r1 = await LocalDatabase.migrateFromLegacy(p1, database: db);
      expect(r1.ok, isFalse);
      expect(r1.reason, contains('transactions[0] 缺少 id'));
      expect(p1.getBool(kLegacyDegradedFlagKey), isTrue);
      expect(p1.getString('cache_transactions'), isNotNull);

      final p2 = await _prefs(<String, Object>{
        'cache_family_messages': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{'id': '  ', 'content': '空白 id'},
        ]),
      });
      final r2 = await LocalDatabase.migrateFromLegacy(p2, database: db);
      expect(r2.ok, isFalse);
      expect(r2.reason, contains('family_messages[0] 缺少 id'));
      expect(await db.counts(), const LocalCounts.zero());

      // 合法的「奇怪但可容错」值：amount 缺省/空串→0，seq 非法→null，mentions 字符串保留。
      final p3 = await _prefs(<String, Object>{
        'cache_transactions': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{'id': 'z1', 'owner_id': 'u1', 'amount': ''},
        ]),
        'cache_messages': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'zm1',
            'content': 'x',
            'seq': 'not-a-number',
            'mentions_json': '["u9"]',
          },
        ]),
        'cache_trips': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{'id': 'zp1', 'city_name': '厦门', 'lat': 'bad'},
        ]),
      });
      final r3 = await LocalDatabase.migrateFromLegacy(p3, database: db);
      expect(r3.ok, isTrue);
      final txn = (await db.readAll('transactions')).single;
      expect(txn['amount'], 0.0);
      // 缺省列走 SQL DEFAULT / 规范化默认值。
      expect(txn['type'], 'expense');
      expect(txn['confirm_status'], 'confirmed');
      final msg = (await db.readAll('family_messages')).single;
      expect(msg['seq'], isNull);
      expect(msg['mentions_json'], '["u9"]');
      final trip = (await db.readAll('trips')).single;
      expect(trip['lat'], isNull);
      expect(trip['city_name'], '厦门');
    });

    test('失败后修复数据可再次迁移成功，并清除降级标记', () async {
      final db = await _openDb();
      final prefs = await _prefs(<String, Object>{'cache_transactions': '{oops'});

      final failed = await LocalDatabase.migrateFromLegacy(prefs, database: db);
      expect(failed.ok, isFalse);
      expect(prefs.getBool(kLegacyDegradedFlagKey), isTrue);
      expect(prefs.getString(kLegacyDegradedReasonKey), isNotNull);

      // 修复旧缓存后重试（无需 force：成功标记尚未写入）。
      final fixed = jsonEncode(<Map<String, dynamic>>[_txnRow('f1', amount: 66)]);
      await prefs.setString('cache_transactions', fixed);
      final ok = await LocalDatabase.migrateFromLegacy(prefs, database: db);

      expect(ok.ok, isTrue);
      expect(ok.skipped, isFalse);
      expect(ok.counts.transactions, 1);
      expect((await db.readAll('transactions')).single['amount'], 66.0);
      expect(prefs.getBool(kLegacyMigratedFlagKey), isTrue);
      expect(prefs.getBool(kLegacyDegradedFlagKey), isNull);
      expect(prefs.getString(kLegacyDegradedReasonKey), isNull);
      expect(prefs.getString('cache_transactions'), fixed);
    });
  });

  group('增量 upsert / diff / 软删 / 查询', () {
    test('upsertTransactions：按 id 幂等，重复写不增行，更新字段生效', () async {
      final db = await _openDb();

      await db.upsertTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '咖啡'),
        _txnRow('t2', amount: 20, note: '午餐'),
      ]);
      expect((await db.counts()).transactions, 2);

      // 原样再写一次：仍 2 行。
      await db.upsertTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '咖啡'),
        _txnRow('t2', amount: 20, note: '午餐'),
      ]);
      expect((await db.counts()).transactions, 2);

      // 更新 t1、新增 t3：3 行，t1 为新值。
      await db.upsertTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 12.5, note: '咖啡+蛋糕', category: '下午茶'),
        _txnRow('t3', amount: 30, note: '打车'),
      ]);
      final counts = await db.counts();
      expect(counts.transactions, 3);
      expect(counts.activeTransactions, 3);
      final txns = _byId(await db.readAll('transactions'));
      expect(txns['t1']!['amount'], 12.5);
      expect(txns['t1']!['note'], '咖啡+蛋糕');
      expect(txns['t1']!['category'], '下午茶');
      expect(txns['t2']!['note'], '午餐');
      expect(txns['t3']!['amount'], 30.0);

      // 空列表直接 no-op。
      await db.upsertTransactions(<Map<String, dynamic>>[]);
      expect((await db.counts()).transactions, 3);
    });

    test('upsertFamilyMessages / upsertTrips：幂等 + 更新', () async {
      final db = await _openDb();

      await db.upsertFamilyMessages(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'm1',
          'owner_id': 'u1',
          'author_name': '妈妈',
          'content': '第一条',
          'seq': 1,
          'created_at': '2026-12-20T10:00:00',
        },
      ]);
      await db.upsertFamilyMessages(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'm1',
          'owner_id': 'u1',
          'author_name': '妈妈',
          'content': '已编辑',
          'seq': 1,
          'is_pinned': true,
          'edited_at': '2026-12-20T10:05:00',
          'created_at': '2026-12-20T10:00:00',
        },
      ]);
      final msgs = await db.readAll('family_messages');
      expect(msgs, hasLength(1));
      expect(msgs.single['content'], '已编辑');
      expect(msgs.single['is_pinned'], 1);
      expect(msgs.single['edited_at'], '2026-12-20T10:05:00');

      await db.upsertTrips(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'p1',
          'owner_id': 'u1',
          'city_name': '杭州',
          'start_date': '2026-10-01',
          'end_date': '2026-10-02',
          'rev': 1,
        },
      ]);
      await db.upsertTrips(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'p1',
          'owner_id': 'u1',
          'city_name': '杭州',
          'start_date': '2026-10-01',
          'end_date': '2026-10-04',
          'rev': 2,
        },
        <String, dynamic>{
          'id': 'p2',
          'owner_id': 'u1',
          'city_name': '苏州',
          'start_date': '2026-11-01',
        },
      ]);
      final trips = _byId(await db.readAll('trips'));
      expect(trips.keys, unorderedEquals(<String>['p1', 'p2']));
      expect(trips['p1']!['end_date'], '2026-10-04');
      expect(trips['p1']!['rev'], 2);
      expect(trips['p2']!['city_name'], '苏州');

      // 非法数据抛 LocalDataException，且不会写入任何一行（规范化在写库前完成）。
      await expectLater(
        db.upsertTransactions(<Map<String, dynamic>>[
          _txnRow('good'),
          <String, dynamic>{'id': 'bad', 'amount': 'oops'},
        ]),
        throwsA(isA<LocalDataException>()),
      );
      expect(_byId(await db.readAll('transactions')).containsKey('good'), isFalse);
      expect(_byId(await db.readAll('transactions')).containsKey('bad'), isFalse);
    });

    test('diff / sync：inserted/updated/unchanged 判定正确', () async {
      final db = await _openDb();
      await db.upsertTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '咖啡'),
        _txnRow('t2', amount: 20, note: '午餐'),
      ]);

      final diff = await db.diffTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '咖啡'), // 不变
        _txnRow('t2', amount: 25, note: '午餐+饮料'), // 金额/备注变化
        _txnRow('t3', amount: 30, note: '打车'), // 新增
      ]);
      expect(diff.inserted, <String>['t3']);
      expect(diff.updated, <String>['t2']);
      expect(diff.unchanged, <String>['t1']);
      expect(diff.missing, isEmpty);
      expect(diff.hasChanges, isTrue);

      // diff 只读，不写库。
      expect((await db.counts()).transactions, 2);

      final applied = await db.syncTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '咖啡'),
        _txnRow('t2', amount: 25, note: '午餐+饮料'),
        _txnRow('t3', amount: 30, note: '打车'),
      ]);
      expect(applied.toJson()['inserted'], <String>['t3']);
      expect(applied.toJson()['updated'], <String>['t2']);
      expect(applied.toJson()['unchanged'], <String>['t1']);
      final txns = _byId(await db.readAll('transactions'));
      expect(txns.keys, unorderedEquals(<String>['t1', 't2', 't3']));
      expect(txns['t2']!['amount'], 25.0);
      expect(txns['t2']!['note'], '午餐+饮料');

      // 无变化再次 diff → hasChanges=false。
      final stable = await db.diffTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: '咖啡'),
        _txnRow('t2', amount: 25, note: '午餐+饮料'),
        _txnRow('t3', amount: 30, note: '打车'),
      ]);
      expect(stable.hasChanges, isFalse);
      expect(stable.unchanged, hasLength(3));
    });

    test('sync(softDeleteMissing: true)：列表里消失的行被软删，不物理删除', () async {
      final db = await _openDb();
      await db.upsertTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10),
        _txnRow('t2', amount: 20),
        _txnRow('t3', amount: 30),
      ]);

      final removed = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t1', amount: 10), _txnRow('t3', amount: 30)],
        softDeleteMissing: true,
        at: _at,
      );
      expect(removed.missing, <String>['t2']);
      expect(removed.inserted, isEmpty);
      expect(removed.updated, isEmpty);

      var counts = await db.counts();
      expect(counts.transactions, 3); // 仍在库里
      expect(counts.activeTransactions, 2); // 但不计入活跃
      final t2 = _byId(await db.readAll('transactions'))['t2']!;
      expect(t2['deleted_at'], _at.toIso8601String());
      expect(t2['updated_at'], _at.toIso8601String());

      // 幂等：再次同步同一列表，不再把已软删的 t2 当作 missing，也不改 deleted_at。
      final again = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t1', amount: 10), _txnRow('t3', amount: 30)],
        softDeleteMissing: true,
        at: DateTime.utc(2026, 12, 21),
      );
      expect(again.hasChanges, isFalse);
      expect(again.missing, isEmpty);
      expect(
        _byId(await db.readAll('transactions'))['t2']!['deleted_at'],
        _at.toIso8601String(),
      );
      counts = await db.counts();
      expect(counts.activeTransactions, 2);

      // 不带 softDeleteMissing：只报 missing，不写 deleted_at。
      final reportOnly = await db.syncTransactions(
        <Map<String, dynamic>>[_txnRow('t1', amount: 10)],
        at: _at,
      );
      expect(reportOnly.missing, <String>['t3']);
      expect(reportOnly.updated, isEmpty);
      expect(
        _byId(await db.readAll('transactions'))['t3']!['deleted_at'],
        isNull,
      );

      // 重新出现（本地恢复）：incoming 的 deleted_at 为 null 覆盖软删状态。
      final restored = await db.syncTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10),
        _txnRow('t2', amount: 20),
        _txnRow('t3', amount: 30),
      ]);
      expect(restored.updated, <String>['t2']);
      expect((await db.counts()).activeTransactions, 3);
      expect(_byId(await db.readAll('transactions'))['t2']!['deleted_at'], isNull);
    });

    test('syncFamilyMessages / syncTrips + softDelete* 幂等', () async {
      final db = await _openDb();
      await db.syncFamilyMessages(<Map<String, dynamic>>[
        <String, dynamic>{'id': 'm1', 'owner_id': 'u1', 'content': 'a', 'seq': 1},
        <String, dynamic>{'id': 'm2', 'owner_id': 'u1', 'content': 'b', 'seq': 2},
      ]);
      await db.syncTrips(<Map<String, dynamic>>[
        <String, dynamic>{'id': 'p1', 'owner_id': 'u1', 'city_name': '杭州'},
        <String, dynamic>{'id': 'p2', 'owner_id': 'u1', 'city_name': '苏州'},
      ]);

      expect(await db.softDeleteFamilyMessages(<String>['m1', 'missing', ' ']), 1);
      expect(await db.softDeleteFamilyMessages(<String>['m1']), 0);
      expect(await db.softDeleteTrips(<String>['p2'], at: _at), 1);
      expect(await db.softDeleteTrips(<String>['p2']), 0);
      expect(await db.softDeleteTrips(<String>[]), 0);
      expect(await db.softDeleteTransactions(<String>['nope']), 0);

      final counts = await db.counts();
      expect(counts.familyMessages, 2);
      expect(counts.activeFamilyMessages, 1);
      expect(counts.trips, 2);
      expect(counts.activeTrips, 1);
      expect(
        _byId(await db.readAll('trips'))['p2']!['deleted_at'],
        _at.toIso8601String(),
      );

      // upsert 一张被软删的同 id 新行（deleted_at 为空）会恢复。
      await db.upsertFamilyMessages(<Map<String, dynamic>>[
        <String, dynamic>{'id': 'm1', 'owner_id': 'u1', 'content': 'a2', 'seq': 1},
      ]);
      expect((await db.counts()).activeFamilyMessages, 2);
    });

    test('searchTransactions：未软删 + 关键字（note/category/counterparty，忽略大小写）', () async {
      final db = await _openDb();
      await db.upsertTransactions(<Map<String, dynamic>>[
        _txnRow('t1', amount: 10, note: 'Starbucks 咖啡', category: '餐饮', occurredAt: '2026-12-20T09:00:00'),
        _txnRow('t2', amount: 20, note: '打车', category: '交通', occurredAt: '2026-12-20T10:00:00'),
        <String, dynamic>{
          'id': 't3',
          'owner_id': 'u1',
          'amount': 30,
          'note': '转账',
          'category': '人情',
          'counterparty': 'Alice',
          'occurred_at': '2026-12-19T10:00:00',
        },
        <String, dynamic>{
          'id': 't4',
          'owner_id': 'u1',
          'amount': 40,
          'note': 'coffee 已删除',
          'deleted_at': '2026-12-18T00:00:00',
          'occurred_at': '2026-12-18T10:00:00',
        },
      ]);

      final coffee = await db.searchTransactions('咖啡');
      expect(coffee.map((e) => e['id']), <String>['t1']);
      final starbucks = await db.searchTransactions('STARBUCKS');
      expect(starbucks.map((e) => e['id']), <String>['t1']);
      final alice = await db.searchTransactions('alice');
      expect(alice.map((e) => e['id']), <String>['t3']);
      final category = await db.searchTransactions('交通');
      expect(category.map((e) => e['id']), <String>['t2']);
      // 已软删的 t4（note 含 coffee）不出现 → 搜索 coffee 无结果。
      expect(await db.searchTransactions('coffee'), isEmpty);
      expect(await db.searchTransactions('不存在'), isEmpty);

      // 空关键字 = 所有活跃交易，按 occurred_at 倒序；limit 生效。
      final all = await db.searchTransactions('   ');
      expect(all.map((e) => e['id']), <String>['t2', 't1', 't3']);
      final limited = await db.searchTransactions('', limit: 2);
      expect(limited.map((e) => e['id']), <String>['t2', 't1']);
    });

    test('readAll：未知表名抛 LocalDataException；counts 按活跃/总行数区分', () async {
      final db = await _openDb();
      expect(() => db.readAll('not_a_table'), throwsA(isA<LocalDataException>()));
      await db.softDeleteTransactions(<String>['ghost']);
      expect(await db.counts(), const LocalCounts.zero());
      expect(await db.readMeta('nope'), isNull);
    });
  });

  group('生命周期', () {
    test('open(executor:) 每次独立实例；close 幂等；dispose 别名', () async {
      final a = await LocalDatabase.open(executor: NativeDatabase.memory());
      final b = await LocalDatabase.open(executor: NativeDatabase.memory());
      expect(identical(a, b), isFalse);
      expect(LocalDatabase.instance, isNull); // 注入 executor 不占用默认单例

      await a.upsertTransactions(<Map<String, dynamic>>[_txnRow('only-a')]);
      expect((await a.counts()).transactions, 1);
      expect((await b.counts()).transactions, 0);

      await a.close();
      await a.close(); // 幂等，不抛
      await b.dispose(); // dispose = close 别名
      await b.close();
    });

    test('ensureSchema 可重复调用（幂等建表）', () async {
      final db = await _openDb();
      await db.ensureSchema();
      await db.ensureSchema();
      await db.upsertTransactions(<Map<String, dynamic>>[_txnRow('x1')]);
      expect((await db.counts()).transactions, 1);
      await LocalDatabase.closeInstance();
      expect(LocalDatabase.instance, isNull);
    });

    test('只读解析：readLegacySnapshot 不碰数据库', () async {
      final prefs = await _prefs(_legacyPrefs());
      final snapshot = LocalDatabase.readLegacySnapshot(prefs);
      expect(snapshot.transactions, hasLength(3));
      expect(snapshot.familyMessages, hasLength(2));
      expect(snapshot.trips, hasLength(2));
      expect(snapshot.totalRows, 7);
      expect(snapshot.isEmpty, isFalse);
      expect(const LegacySnapshot.empty().isEmpty, isTrue);

      final empty = await _prefs(<String, Object>{'cache_transactions': '  ', 'cache_trips': 'null'});
      expect(LocalDatabase.readLegacySnapshot(empty).isEmpty, isTrue);
    });

    test('QueryExecutor 注入类型可自定义（证明 drift 2.36 接口可替换）', () async {
      final QueryExecutor executor = NativeDatabase.memory();
      final db = await LocalDatabase.open(executor: executor);
      addTearDown(db.close);
      await db.ensureSchema();
      expect(await db.counts(), const LocalCounts.zero());
    });

    test('v1.8.1 readCanonicalRows：优先 raw_json 还原完整字段、过滤软删、按业务顺序返回', () async {
      final db = await _openDb();
      final a = <String, dynamic>{
        ..._txnRow('t1', amount: 12.5, note: '午餐', occurredAt: '2026-12-19T12:00:00'),
        'split_json': '[{"name":"我","amount":12.5}]',
        'extra_business_field': 'preserved',
      };
      final b = _txnRow('t2', amount: 20, note: '晚餐', occurredAt: '2026-12-20T19:00:00');
      final c = <String, dynamic>{
        ..._txnRow('t3', amount: 30, note: '已删', occurredAt: '2026-12-21T09:00:00'),
        'deleted_at': '2026-12-21T10:00:00',
      };
      await db.syncTransactions(<Map<String, dynamic>>[a, b, c], softDeleteMissing: false);
      final rows = await db.readCanonicalRows('transactions');
      expect(rows.map((e) => e['id']).toList(), ['t2', 't1'],
          reason: '过滤软删 + 按 occurred_at 倒序');
      final t1 = rows.firstWhere((e) => e['id'] == 't1');
      expect(t1['split_json'], '[{"name":"我","amount":12.5}]');
      expect(t1['extra_business_field'], 'preserved');
      expect(t1.containsKey('raw_json'), isFalse);
      expect(await db.readCanonicalRows('trips'), isEmpty);
      await expectLater(
        db.readCanonicalRows('unknown_table'),
        throwsA(isA<LocalDataException>()),
      );
    });
  });
}
