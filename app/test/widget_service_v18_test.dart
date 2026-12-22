// LifeOS v2.0 · 桌面小组件快照/推送测试（无需平台通道、无需真实桌面）。
//
// 运行：flutter test --no-pub test/widget_service_v18_test.dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/widget_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 与 AppState 同形的只读 fake（HomeDashboardData.fromState 读取的字段）。
class _FakeState {
  _FakeState({
    this.currentMember,
    List<Map<String, dynamic>>? transactions,
    List<Map<String, dynamic>>? budgets,
    List<Map<String, dynamic>>? courses,
    List<Map<String, dynamic>>? todos,
    List<Map<String, dynamic>>? exams,
    List<Map<String, dynamic>>? homework,
    List<Map<String, dynamic>>? packages,
    List<Map<String, dynamic>>? taskHandoffs,
    List<Map<String, dynamic>>? subscriptions,
    List<Map<String, dynamic>>? messages,
    List<Map<String, dynamic>>? shopping,
    List<Map<String, dynamic>>? familyPhotos,
    List<Map<String, dynamic>>? tripMemories,
    this.sceneMode,
    this.termStartDate = '2026-09-07',
  }) : transactions = transactions ?? <Map<String, dynamic>>[],
       budgets = budgets ?? <Map<String, dynamic>>[],
       courses = courses ?? <Map<String, dynamic>>[],
       todos = todos ?? <Map<String, dynamic>>[],
       exams = exams ?? <Map<String, dynamic>>[],
       homework = homework ?? <Map<String, dynamic>>[],
       packages = packages ?? <Map<String, dynamic>>[],
       taskHandoffs = taskHandoffs ?? <Map<String, dynamic>>[],
       subscriptions = subscriptions ?? <Map<String, dynamic>>[],
       messages = messages ?? <Map<String, dynamic>>[],
       shopping = shopping ?? <Map<String, dynamic>>[],
       familyPhotos = familyPhotos ?? <Map<String, dynamic>>[],
       tripMemories = tripMemories ?? <Map<String, dynamic>>[];

  Map<String, dynamic>? currentMember;
  final List<Map<String, dynamic>> transactions;
  final List<Map<String, dynamic>> budgets;
  final List<Map<String, dynamic>> courses;
  final List<Map<String, dynamic>> todos;
  final List<Map<String, dynamic>> exams;
  final List<Map<String, dynamic>> homework;
  final List<Map<String, dynamic>> packages;
  final List<Map<String, dynamic>> taskHandoffs;
  final List<Map<String, dynamic>> subscriptions;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> shopping;
  final List<Map<String, dynamic>> familyPhotos;
  final List<Map<String, dynamic>> tripMemories;
  final String? sceneMode;
  final String termStartDate;

  /// AppState 未把偏好/出箱计数注入桌面快照时的默认值。
  Map<String, dynamic>? get memberSettings => null;

  int get pendingOutboxCount => 0;

  int get failedOutboxCount => 0;
}

/// 记录所有平台调用的 fake bridge；可模拟平台异常。
class _RecordingBridge implements WidgetBridge {
  _RecordingBridge({this.failOnSaveIndex = -1, this.failOnUpdate = false});

  /// 第 N 次（0 起）saveWidgetData 抛异常；-1 表示不抛。
  final int failOnSaveIndex;
  final bool failOnUpdate;

  final Map<String, Object?> data = <String, Object?>{};
  final List<String> savedKeys = <String>[];
  final List<Map<String, String?>> updates = <Map<String, String?>>[];

  @override
  Future<void> saveWidgetData(String key, Object? value) async {
    if (failOnSaveIndex >= 0 && savedKeys.length >= failOnSaveIndex) {
      throw StateError('simulated platform failure at save #${savedKeys.length}');
    }
    data[key] = value;
    savedKeys.add(key);
  }

  @override
  Future<void> updateWidget({
    String? name,
    String? androidName,
    String? qualifiedAndroidName,
  }) async {
    if (failOnUpdate) {
      throw StateError('simulated updateWidget failure');
    }
    updates.add(<String, String?>{
      'name': name,
      'androidName': androidName,
      'qualifiedAndroidName': qualifiedAndroidName,
    });
  }
}

Map<String, dynamic> _txn({
  required String id,
  required double amount,
  String owner = 'u1',
  String type = 'expense',
  String status = 'confirmed',
  required String occurredAt,
  String note = '',
  String category = '餐饮',
}) => <String, dynamic>{
  'id': id,
  'owner_id': owner,
  'amount': amount,
  'type': type,
  'category': category,
  'confirm_status': status,
  'occurred_at': occurredAt,
  'note': note,
  'created_at': occurredAt,
  'updated_at': occurredAt,
};

/// 2026-12-20（周日）10:00 本地时间，作为全部快照测试的固定「现在」。
final DateTime _now = DateTime(2026, 12, 20, 10, 0);
const String _monthKey = '2026-12';
const String _longTitle = '这是一个非常非常非常非常非常长的待办事项标题需要被截断';

_FakeState _richState() => _FakeState(
  currentMember: <String, dynamic>{'id': 'u1', 'name': '小满'},
  sceneMode: null,
  termStartDate: '2026-09-07',
  budgets: <Map<String, dynamic>>[
    <String, dynamic>{'month': _monthKey, 'category': '总预算', 'amount': 3000},
    <String, dynamic>{'month': '2026-11', 'category': '总预算', 'amount': 9999},
  ],
  transactions: <Map<String, dynamic>>[
    // 本月已确认支出：900（12-05）+ 150（今天）= 1050；预算 3000 → 35%。
    _txn(id: 't1', amount: 900, occurredAt: '2026-12-05T12:00:00'),
    _txn(id: 't2', amount: 150, occurredAt: '2026-12-20T09:05:00', note: '早餐'),
    // 待核对（pending）：本月 2 笔属于 u1；其它成员/其它月份的 pending 不计入。
    _txn(
      id: 't3',
      amount: 50,
      status: 'pending',
      occurredAt: '2026-12-20T08:30:00',
      note: '拍小票',
    ),
    _txn(
      id: 't4',
      amount: 20,
      status: 'pending',
      occurredAt: '2026-12-02T08:30:00',
      note: '拍小票',
    ),
    _txn(
      id: 't5',
      amount: 5,
      owner: 'u2',
      status: 'pending',
      occurredAt: '2026-12-20T08:30:00',
      note: '别人的',
    ),
    _txn(
      id: 't6',
      amount: 77,
      status: 'pending',
      occurredAt: '2026-11-28T08:30:00',
      note: '上个月',
    ),
  ],
  todos: <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'a',
      'title': '写周报\n并同步进度',
      'due_date': '2026-12-20',
      'due_time': '10:30',
      'is_completed': 0,
    },
    <String, dynamic>{
      'id': 'b',
      'title': _longTitle,
      'due_date': '2026-12-20',
      'due_time': '09:15',
      'is_completed': 0,
    },
    <String, dynamic>{
      'id': 'c',
      'title': '第二条',
      'due_date': '2026-12-20',
      'due_time': '11:00',
      'is_completed': 0,
    },
    <String, dynamic>{
      'id': 'd',
      'title': '已完成的待办',
      'due_date': '2026-12-20',
      'due_time': '07:00',
      'is_completed': 1,
    },
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WidgetService.buildSnapshot 快照构建', () {
    test('只取今日前 2 条安排；长标题按 14 个码点截断并以 … 结尾；单行化', () {
      final snap = WidgetService.buildSnapshot(_richState(), now: _now);

      expect(snap.todaySchedules, hasLength(kWidgetMaxSchedules));
      expect(snap.todaySchedules, hasLength(2));

      // 第二条被丢弃（11:00「第二条」）。
      expect(snap.todaySchedules.map((e) => e.title), isNot(contains('第二条')));

      final first = snap.todaySchedules[0];
      final second = snap.todaySchedules[1];
      // 按时间排序：09:15 的长标题待办在前，10:30 的「写周报」在后。
      expect(first.time, '09:15');
      expect(second.time, '10:30');

      // 长标题：14 runes，前 13 runes 为原标题前缀，末尾是省略号。
      expect(first.title.runes.length, kWidgetMaxTitleRunes);
      expect(first.title.endsWith('…'), isTrue);
      final prefix = first.title.substring(0, first.title.length - 1);
      expect(_longTitle.startsWith(prefix), isTrue);
      expect(prefix.runes.length, kWidgetMaxTitleRunes - 1);

      // 第二条含换行：被折叠为空格，短标题不截断。
      expect(second.title, '写周报 并同步进度');
      expect(second.title.contains('\n'), isFalse);

      // 已完成的待办不进入安排。
      expect(snap.todaySchedules.map((e) => e.title).join('|'), isNot(contains('已完成')));
    });

    test('本月预算：剩余/总额/已用比例/百分比（仅当前成员、仅已确认支出）', () {
      final snap = WidgetService.buildSnapshot(_richState(), now: _now);
      final b = snap.budgetProgress;

      expect(b.hasBudget, isTrue);
      expect(b.total, 3000);
      expect(b.remaining, 1950); // 3000 - (900 + 150)
      expect(b.usedRatio, closeTo(0.35, 1e-9));
      expect(b.usedPercent, 35);
      expect(b.overBudget, isFalse);
      expect(b.progressPercent, 35);
      expect(b.remainingText, '¥1,950.00');
      expect(b.totalText, '¥3,000.00');
      expect(b.percentText, '35%');
    });

    test('待核对角标：pending 且属于当前成员（跨月累计）；0 时为「已清」', () {
      final snap = WidgetService.buildSnapshot(_richState(), now: _now);
      expect(snap.reconcileBadge, 3); // t3 + t4 + t6（t5 属于 u2）
      expect(snap.reconcileText, '3 笔待核对');

      final cleared = WidgetService.buildSnapshot(
        _FakeState(
          currentMember: <String, dynamic>{'id': 'u1'},
          todos: <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'a',
              'title': '晨会',
              'due_date': '2026-12-20',
              'due_time': '09:00',
              'is_completed': 0,
            },
          ],
        ),
        now: _now,
      );
      expect(cleared.reconcileBadge, 0);
      expect(cleared.reconcileText, '已清');
      expect(cleared.hasData, isTrue);
    });

    test('超支：usedRatio 夹在 1.0，usedPercent 可超过 100，剩余为负', () {
      final state = _FakeState(
        currentMember: <String, dynamic>{'id': 'u1'},
        budgets: <Map<String, dynamic>>[
          <String, dynamic>{'month': _monthKey, 'category': '总预算', 'amount': 100},
        ],
        transactions: <Map<String, dynamic>>[
          _txn(id: 'x1', amount: 120, occurredAt: '2026-12-18T12:00:00'),
        ],
      );
      final b = WidgetService.buildSnapshot(state, now: _now).budgetProgress;
      expect(b.hasBudget, isTrue);
      expect(b.overBudget, isTrue);
      expect(b.usedRatio, 1.0);
      expect(b.usedPercent, 120);
      expect(b.progressPercent, 100);
      expect(b.remaining, -20);
      expect(b.remainingText, '¥-20.00');
    });

    test('未设预算：hasBudget=false、进度 0、不崩溃', () {
      final b = WidgetService.buildSnapshot(
        _FakeState(currentMember: <String, dynamic>{'id': 'u1'}),
        now: _now,
      ).budgetProgress;
      expect(b.hasBudget, isFalse);
      expect(b.usedRatio, 0);
      expect(b.usedPercent, 0);
      expect(b.progressPercent, 0);
      expect(b.remainingText, '');
      expect(b.totalText, '');
      expect(b.percentText, '');
    });

    test('空数据：无安排/无预算/无待核对 → hasData=false', () {
      final snap = WidgetService.buildSnapshot(_FakeState(), now: _now);
      expect(snap.todaySchedules, isEmpty);
      expect(snap.budgetProgress.hasBudget, isFalse);
      expect(snap.reconcileBadge, 0);
      expect(snap.hasData, isFalse);
      expect(snap.ownerId, '');
      final data = snap.toWidgetData();
      expect(data[WidgetKeys.hasData], isFalse);
      expect(data[WidgetKeys.scheduleCount], 0);
      expect(data[WidgetKeys.schedule1Time], '');
      expect(data[WidgetKeys.schedule1Title], '');
      expect(data[WidgetKeys.reconcileBadge], 0);
      expect(data[WidgetKeys.reconcileText], '已清');
      expect(data[WidgetKeys.budgetAvailable], isFalse);
    });

    test('也可直接读取真实 AppState（空状态不抛异常）', () {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final state = AppState();
      final snap = WidgetService.buildSnapshot(state, now: _now);
      expect(snap.todaySchedules, isEmpty);
      expect(snap.hasData, isFalse);
    });

    test('updatedAt / updatedAtLabel 使用传入的 now', () {
      final snap = WidgetService.buildSnapshot(_FakeState(), now: _now);
      expect(snap.updatedAt, _now);
      expect(snap.updatedAtLabel, '10:00');
      expect(snap.toWidgetData()[WidgetKeys.updatedAt], _now.toIso8601String());
      expect(snap.toWidgetData()[WidgetKeys.updatedAtLabel], '10:00');
    });
  });

  group('WidgetService.syncFromState 推送到 home_widget', () {
    test('saveWidgetData 的 key/value 与 updateWidget 参数正确', () async {
      final bridge = _RecordingBridge();
      final service = WidgetService(bridge: bridge, clock: () => _now);
      final state = _richState();

      final result = await service.syncFromState(state, now: _now);

      expect(result.ok, isTrue);
      expect(result.degraded, isFalse);
      expect(result.reason, isNull);
      expect(bridge.updates, hasLength(1));
      expect(result.savedKeys, bridge.savedKeys.length);

      final expected = WidgetService.buildSnapshot(state, now: _now).toWidgetData();
      expect(bridge.savedKeys, expected.keys.toList());
      for (final entry in expected.entries) {
        expect(bridge.data[entry.key], entry.value, reason: 'key=${entry.key}');
      }

      // 关键 value 逐项断言（与原生 LifeOsWidgetProvider.kt 的读取约定一致）。
      expect(bridge.data[WidgetKeys.hasData], isTrue);
      expect(bridge.data[WidgetKeys.scheduleCount], 2);
      expect(bridge.data[WidgetKeys.schedule1Time], '09:15');
      expect((bridge.data[WidgetKeys.schedule1Title]! as String).endsWith('…'), isTrue);
      expect(bridge.data[WidgetKeys.schedule2Time], '10:30');
      expect(bridge.data[WidgetKeys.schedule2Title], '写周报 并同步进度');
      expect(bridge.data[WidgetKeys.budgetAvailable], true);
      expect(bridge.data[WidgetKeys.budgetRemaining], '¥1,950.00');
      expect(bridge.data[WidgetKeys.budgetTotal], '¥3,000.00');
      expect(bridge.data[WidgetKeys.budgetProgress], 35);
      expect(bridge.data[WidgetKeys.budgetUsedPercent], 35);
      expect(bridge.data[WidgetKeys.budgetOver], false);
      expect(bridge.data[WidgetKeys.reconcileBadge], 3);
      expect(bridge.data[WidgetKeys.reconcileText], '3 笔待核对');
      expect(bridge.data[WidgetKeys.updatedAt], _now.toIso8601String());
      expect(bridge.data[WidgetKeys.updatedAtLabel], '10:00');
      expect(bridge.data[WidgetKeys.ownerId], 'u1');

      expect(bridge.updates.single, <String, String?>{
        'name': 'LifeOsWidgetProvider',
        'androidName': 'LifeOsWidgetProvider',
        'qualifiedAndroidName': 'com.lifeos.lifeos_app.LifeOsWidgetProvider',
      });
    });

    test('saveWidgetData 中途抛异常：返回 ok=false、不抛异常、不调用 updateWidget', () async {
      final bridge = _RecordingBridge(failOnSaveIndex: 3);
      final service = WidgetService(bridge: bridge, clock: () => _now);

      final result = await service.syncFromState(_richState(), now: _now);

      expect(result.ok, isFalse);
      expect(result.degraded, isTrue);
      expect(result.savedKeys, 3);
      expect(result.reason, contains('simulated platform failure'));
      expect(bridge.updates, isEmpty);
    });

    test('updateWidget 抛异常：返回 ok=false，已保存 key 数保留', () async {
      final bridge = _RecordingBridge(failOnUpdate: true);
      final service = WidgetService(bridge: bridge, clock: () => _now);
      final expectedKeys = WidgetService.buildSnapshot(
        _richState(),
        now: _now,
      ).toWidgetData().keys.length;

      final result = await service.syncFromState(_richState(), now: _now);

      expect(result.ok, isFalse);
      expect(result.savedKeys, expectedKeys);
      expect(result.reason, contains('updateWidget'));
    });

    test('快照构建失败（非法 state）也不抛异常', () async {
      final bridge = _RecordingBridge();
      final service = WidgetService(bridge: bridge, clock: () => _now);

      final result = await service.syncFromState(<String, Object?>{}, now: _now);

      expect(result.ok, isFalse);
      expect(result.reason, startsWith('build_failed'));
      expect(bridge.savedKeys, isEmpty);
    });

    test('真实 HomeWidgetBridge 在无平台通道的测试环境下优雅降级', () async {
      final service = WidgetService(clock: () => _now);

      final result = await service.syncFromState(_richState(), now: _now);
      expect(result.ok, isFalse);
      expect(result.reason, isNotNull);

      // 以下调用在无平台时也必须是「返回降级值」而不是抛异常。
      expect(await service.handleInitialLaunch(), WidgetLaunchAction.none);
      expect(await service.registerBackgroundRefresh(), isFalse);
    });
  });

  group('后台刷新：从 SharedPreferences 旧缓存重建快照', () {
    test('buildSnapshotFromCache 读取 cache_* 并复用同一口径', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'scene_mode': 'worker',
        'term_start_date': '2026-09-07',
        'cache_budgets': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{'month': _monthKey, 'category': '总预算', 'amount': 3000},
        ]),
        'cache_transactions': jsonEncode(<Map<String, dynamic>>[
          _txn(id: 't1', amount: 900, occurredAt: '2026-12-05T12:00:00'),
          _txn(
            id: 't3',
            amount: 50,
            status: 'pending',
            occurredAt: '2026-12-20T08:30:00',
          ),
          _txn(
            id: 't5',
            amount: 5,
            owner: 'u2',
            status: 'pending',
            occurredAt: '2026-12-20T08:30:00',
          ),
        ]),
        'cache_todos': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'a',
            'title': '晨会',
            'due_date': '2026-12-20',
            'due_time': '09:00',
            'is_completed': 0,
          },
        ]),
        'cache_messages': '{not json', // 单个缓存损坏 → 按空列表容错
      });
      final prefs = await SharedPreferences.getInstance();

      final snap = WidgetService.buildSnapshotFromCache(
        prefs,
        ownerId: 'u1',
        now: _now,
      );

      expect(snap.ownerId, 'u1');
      expect(snap.todaySchedules, hasLength(1));
      expect(snap.todaySchedules.single.time, '09:00');
      expect(snap.todaySchedules.single.title, '晨会');
      expect(snap.budgetProgress.hasBudget, isTrue);
      expect(snap.budgetProgress.remaining, 2100); // 3000 - 900
      expect(snap.reconcileBadge, 1); // u1 的 pending 才计入
      expect(snap.hasData, isTrue);
    });

    test('空 prefs：无数据快照，不抛异常', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final snap = WidgetService.buildSnapshotFromCache(prefs, now: _now);
      expect(snap.hasData, isFalse);
      expect(snap.ownerId, '');
      expect(snap.budgetProgress.hasBudget, isFalse);
    });
  });

  group('深链解析 actionFromUri', () {
    test('add_transaction 各种写法', () {
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos://add_transaction')),
        WidgetLaunchAction.addTransaction,
      );
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos://add-transaction')),
        WidgetLaunchAction.addTransaction,
      );
      expect(
        WidgetService.actionFromUri(
          Uri.parse('lifeos://widget?action=add_transaction'),
        ),
        WidgetLaunchAction.addTransaction,
      );
      expect(
        WidgetService.actionFromUri(
          Uri.parse('lifeos://add_transaction?lifeos_widget_action=add_transaction'),
        ),
        WidgetLaunchAction.addTransaction,
      );
    });

    test('universal_scan 各种写法', () {
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos://universal_scan')),
        WidgetLaunchAction.universalScan,
      );
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos:///universal_scan')),
        WidgetLaunchAction.universalScan,
      );
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos://universal-scan')),
        WidgetLaunchAction.universalScan,
      );
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos://widget?action=scan')),
        WidgetLaunchAction.universalScan,
      );
    });

    test('null / 其它 scheme / 未知 action → none', () {
      expect(WidgetService.actionFromUri(null), WidgetLaunchAction.none);
      expect(
        WidgetService.actionFromUri(Uri.parse('https://example.com/add_transaction')),
        WidgetLaunchAction.none,
      );
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos://unknown')),
        WidgetLaunchAction.none,
      );
      expect(
        WidgetService.actionFromUri(Uri.parse('lifeos://widget?action=open_settings')),
        WidgetLaunchAction.none,
      );
    });

    test('WidgetKeys 与原生约定一致（前缀 lifeos_widget_）', () {
      for (final key in WidgetService.buildSnapshot(_FakeState(), now: _now)
          .toWidgetData()
          .keys) {
        expect(key.startsWith('lifeos_widget_'), isTrue, reason: key);
      }
      expect(WidgetDeepLinks.addTransaction, 'lifeos://add_transaction');
      expect(WidgetDeepLinks.universalScan, 'lifeos://universal_scan');
    });
  });
}
