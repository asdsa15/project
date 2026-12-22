import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/chat_delta.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('AccountScope', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    test('scopeKey 区分地址、实例与成员，缺失实例用独立占位', () {
      final a = AccountScope.scopeKeyFor(
        serverUrl: 'http://Host:3000/',
        memberId: 'm1',
        instanceId: 'inst-a',
      );
      final b = AccountScope.scopeKeyFor(
        serverUrl: 'http://host:3000',
        memberId: 'm1',
        instanceId: 'inst-b',
      );
      final noInst = AccountScope.scopeKeyFor(
        serverUrl: 'http://host:3000',
        memberId: 'm1',
      );
      final otherMember = AccountScope.scopeKeyFor(
        serverUrl: 'http://host:3000',
        memberId: 'm2',
        instanceId: 'inst-a',
      );
      expect(a, 'http://host:3000|inst-a|m1');
      expect(a, isNot(b));
      expect(noInst, 'http://host:3000|noinstance|m1');
      expect(a, isNot(otherMember));
      expect(
        () => AccountScope.scopeKeyFor(serverUrl: 'http://x', memberId: ' '),
        throwsArgumentError,
      );
    });

    test('scopedKey 与 baseKeyOf 互逆且 scopeId 稳定', () {
      const scopeKey = 'http://host:3000|inst-a|m1';
      final id = AccountScope.scopeIdOf(scopeKey);
      expect(id, AccountScope.scopeIdOf(scopeKey));
      expect(id, matches(RegExp(r'^[0-9a-f]{8}$')));
      final key = AccountScope.scopedKey('cache_todos', id);
      expect(AccountScope.baseKeyOf(key), 'cache_todos');
      expect(AccountScope.isScopedKey(key), isTrue);
      expect(AccountScope.baseKeyOf('cache_todos'), isNull);
    });

    test('旧缓存归属明确时迁入当前分区，不残留全局 key', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'cache_todos': '[{"id":"t1"}]',
        'sync_cursor_v1': '{"todos":3}',
        'outbox_v1': '[]',
        'unrelated_key': 'keep',
      });
      final prefs = await SharedPreferences.getInstance();
      const scopeKey = 'http://host:3000|inst-a|m1';
      final scopeId = AccountScope.scopeIdOf(scopeKey);
      final result = await AccountScope.adoptLegacyKeys(
        prefs,
        scopeKey: scopeKey,
        baseKeys: AccountScope.discoverLegacyAccountKeys(prefs),
      );
      expect(result.migratedKeys, 3);
      expect(result.sealedKeys, 0);
      expect(prefs.getString('cache_todos'), isNull);
      expect(
        prefs.getString(AccountScope.scopedKey('cache_todos', scopeId)),
        '[{"id":"t1"}]',
      );
      expect(
        prefs.getString(AccountScope.scopedKey('sync_cursor_v1', scopeId)),
        '{"todos":3}',
      );
      expect(prefs.getString('unrelated_key'), 'keep');
    });

    test('归属不明或目标分区已有数据时封存旧 key，并可恢复', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'cache_todos': '[{"id":"old"}]',
        'cache_goals': '[{"id":"g"}]',
      });
      final prefs = await SharedPreferences.getInstance();
      const scopeKey = 'http://host:3000|inst-b|m2';
      final scopeId = AccountScope.scopeIdOf(scopeKey);
      await prefs.setString(
        AccountScope.scopedKey('cache_todos', scopeId),
        '[{"id":"new"}]',
      );
      final result = await AccountScope.adoptLegacyKeys(
        prefs,
        scopeKey: scopeKey,
        baseKeys: AccountScope.discoverLegacyAccountKeys(prefs),
      );
      expect(result.migratedKeys, 0);
      expect(result.sealedKeys, 2);
      expect(prefs.getString('cache_todos'), isNull);
      expect(prefs.getString('cache_goals'), isNull);
      // 目标分区原值不被旧数据覆盖。
      expect(
        prefs.getString(AccountScope.scopedKey('cache_todos', scopeId)),
        '[{"id":"new"}]',
      );
      expect(AccountScope.sealedIndex(prefs).length, 2);
      final restored = await AccountScope.restoreSealedKey(
        prefs,
        'cache_goals',
      );
      expect(restored, isTrue);
      expect(prefs.getString('cache_goals'), '[{"id":"g"}]');
      expect(AccountScope.sealedIndex(prefs).length, 1);
    });

    test('已确认身份按入口记录，不同实例互相冲突', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final id = await AccountScope.rememberConfirmed(
        prefs,
        serverUrl: 'http://Host:3000/',
        memberId: 'm1',
        instanceId: 'inst-a',
      );
      expect(id.baseUrl, 'http://host:3000');
      final last = AccountScope.lastConfirmedFor(prefs, 'http://host:3000');
      expect(last?.memberId, 'm1');
      expect(last?.instanceId, 'inst-a');
      expect(
        AccountScope.hasConflictingConfirmedFor(
          prefs,
          'http://host:3000',
          'http://host:3000|inst-b|m1',
        ),
        isTrue,
      );
      expect(
        AccountScope.hasConflictingConfirmedFor(
          prefs,
          'http://host:3000',
          last!.scopeKey,
        ),
        isFalse,
      );
      await AccountScope.forgetConfirmedFor(prefs, 'http://host:3000');
      expect(AccountScope.lastConfirmedFor(prefs, 'http://host:3000'), isNull);
    });

    test('不同成员分区互不读取', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      const scopeA = 'http://host:3000|inst-a|m1';
      const scopeB = 'http://host:3000|inst-a|m2';
      final idA = AccountScope.scopeIdOf(scopeA);
      final idB = AccountScope.scopeIdOf(scopeB);
      await prefs.setString(
        AccountScope.scopedKey('cache_todos', idA),
        '[{"id":"a"}]',
      );
      expect(
        prefs.getString(AccountScope.scopedKey('cache_todos', idB)),
        isNull,
      );
      // A → B → A：返回 A 后数据仍在。
      expect(
        prefs.getString(AccountScope.scopedKey('cache_todos', idA)),
        '[{"id":"a"}]',
      );
    });
  });

  group('SyncToggles', () {
    test('默认全开，可离线关闭并持久化', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final toggles = SyncToggles(prefs: prefs);
      await toggles.load(prefs);
      expect(toggles.allOnForTest, isNot(contains(false)));
      expect(toggles.networkPolicy, isTrue);
      expect(toggles.batchPull, isTrue);

      await toggles.set(SyncToggleKeys.batchPull, false);
      expect(toggles.batchPull, isFalse);
      expect(prefs.getBool(SyncToggleKeys.batchPull), isFalse);

      final reloaded = SyncToggles(prefs: prefs);
      await reloaded.load(prefs);
      expect(reloaded.batchPull, isFalse);
      expect(reloaded.chatIncremental, isTrue);
      expect(
        () => reloaded.set('unknown', false),
        throwsArgumentError,
      );
    });
  });

  group('applyMessageDelta', () {
    Map<String, dynamic> msg(
      String id,
      int seq, {
      String content = 'hi',
      String? deletedAt,
      bool pinned = false,
    }) => <String, dynamic>{
      'id': id,
      'seq': seq,
      'change_seq': seq,
      'content': content,
      'deleted_at': deletedAt,
      'is_pinned': pinned ? 1 : 0,
      'created_at': '2026-12-21T10:00:${seq.toString().padLeft(2, '0')}Z',
    };

    test('空增量不改变，不触发写入', () {
      final current = [msg('a', 1), msg('b', 2)];
      final out = applyMessageDelta(current: current, deltaRows: const []);
      expect(out.changed, isFalse);
      expect(out.rows.length, 2);
      expect(out.maxSeq, isNull);
    });

    test('新增、编辑、置顶与同版本幂等回包', () {
      final current = [msg('a', 1)];
      final out = applyMessageDelta(
        current: current,
        deltaRows: [
          msg('a', 1), // 同版本同内容：无变化
        ],
      );
      expect(out.changed, isFalse);

      final edited = applyMessageDelta(
        current: current,
        deltaRows: [
          msg('a', 5, content: 'edited', pinned: true),
          msg('b', 6),
        ],
      );
      expect(edited.changed, isTrue);
      expect(edited.updatedIds, {'a'});
      expect(edited.addedIds, {'b'});
      expect(edited.rows.first['content'], 'edited');
      expect(edited.rows.first['is_pinned'], 1);
      expect(edited.rows.length, 2);
      expect(edited.maxSeq, 6);
    });

    test('旧回包不覆盖新版本', () {
      final current = [msg('a', 10, content: 'new')];
      final out = applyMessageDelta(
        current: current,
        deltaRows: [msg('a', 3, content: 'old')],
      );
      expect(out.changed, isFalse);
      expect(out.rows.first['content'], 'new');
    });

    test('软删除移除行并记录墓碑，旧活跃回包不复活', () {
      final current = [msg('a', 1), msg('b', 2)];
      final deleted = applyMessageDelta(
        current: current,
        deltaRows: [msg('a', 3, deletedAt: '2026-12-21T11:00:00Z')],
      );
      expect(deleted.changed, isTrue);
      expect(deleted.removedIds, {'a'});
      expect(deleted.rows.map((r) => r['id']), ['b']);
      expect(deleted.tombstones.single['id'], 'a');

      final staleActive = applyMessageDelta(
        current: deleted.rows,
        deltaRows: [msg('a', 2, content: 'old')],
        existingTombstones: {'a': deleted.tombstones.single},
      );
      expect(staleActive.changed, isFalse);
      expect(staleActive.rows.map((r) => r['id']), ['b']);

      // 更晚的恢复行（版本高于墓碑）允许重新出现。
      final restored = applyMessageDelta(
        current: deleted.rows,
        deltaRows: [msg('a', 4, content: 'restored')],
        existingTombstones: {'a': deleted.tombstones.single},
      );
      expect(restored.changed, isTrue);
      expect(restored.rows.map((r) => r['id']).contains('a'), isTrue);
    });

    test('本地待发气泡受保护：不被删除或覆盖内容', () {
      final localPending = <String, dynamic>{
        'id': 'local-1',
        'content': '待发送',
        '_local_pending': true,
      };
      final out = applyMessageDelta(
        current: [localPending],
        deltaRows: [msg('local-1', 1, content: 'server旧行')],
        protectedIds: {'local-1'},
      );
      expect(out.removedIds, isEmpty);
      expect(out.rows.single['content'], '待发送');
      expect(out.rows.single['_local_pending'], isTrue);

      final deletedPending = applyMessageDelta(
        current: [localPending],
        deltaRows: [msg('local-1', 2, deletedAt: '2026-12-21T11:00:00Z')],
        protectedIds: {'local-1'},
      );
      expect(deletedPending.removedIds, isEmpty);
      expect(deletedPending.rows.single['id'], 'local-1');
    });
  });
}

extension on SyncToggles {
  Iterable<bool> get allOnForTest => toJson().values.cast<bool>();
}
