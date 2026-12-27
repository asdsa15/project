// ignore_for_file: deprecated_member_use
// LifeOS · F1/T13「改一处先看影响」共享组件测试（纯模型 + 弹层交互）。
//
// 覆盖：换班/车辆取消预览的权限门（非本人/已结束 → null）、三栏渲染、
// 取消零写入、失败可原地重试、409 重新载入新预览并按新版本再次确认、
// 无法重新载入时禁用确认并提示关闭。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/change_impact/change_impact_builders.dart';
import 'package:lifeos_app/features/change_impact/change_impact_models.dart';
import 'package:lifeos_app/features/change_impact/change_impact_sheet.dart';
import 'package:lifeos_app/features/family_tasks/family_tasks_models.dart';

Map<String, dynamic> _swapJson({
  String id = 's1',
  String status = 'proposed',
  String targetId = 'u_me',
  int version = 7,
}) {
  return <String, dynamic>{
    'id': id,
    'chore_id': 'c1',
    'chore_title': '洗碗',
    'occurrence_date': '2026-12-28',
    'week_start': '2026-12-28',
    'proposer_id': 'u_other',
    'proposer_name': '阿远',
    'from_assignee_id': 'u_other',
    'from_assignee_name': '阿远',
    'target_id': targetId,
    'target_name': '小满',
    'status': status,
    'version': version,
    'occurrence_version': 2,
    'expires_at': status == 'proposed' ? '2026-12-29T10:00:00Z' : null,
    'responded_at': null,
    'created_at': '2026-12-27T09:00:00Z',
    'updated_at': '2026-12-27T09:00:00Z',
  };
}

Map<String, dynamic> _errandJson({
  String id = 'e1',
  String status = 'accepted',
  String ownerId = 'u_me',
  String? assigneeId = 'u_other',
  int version = 3,
  bool hasLinkedExpense = false,
}) {
  return <String, dynamic>{
    'id': id,
    'title': '更换机油',
    'due_date': '2027-01-08',
    'original_due_date': '2027-01-08',
    'note': '周六上午我来',
    'owner_id': ownerId,
    'assignee_id': assigneeId,
    'is_open_pool': status == 'open' && assigneeId == null,
    'status': status,
    'version': version,
    'next_due_date': null,
    'has_linked_expense': hasLinkedExpense,
    'linked_transaction_id': hasLinkedExpense ? 't1' : null,
    'accepted_at': status == 'accepted' ? '2026-12-26T03:00:00Z' : null,
    'completed_by': null,
    'completed_at': null,
    'cancelled_by': null,
    'cancelled_at': null,
    'created_at': '2026-12-20T02:00:00Z',
    'updated_at': '2026-12-26T02:00:00Z',
  };
}

const Map<String, String> _names = <String, String>{
  'u_me': '小满',
  'u_other': '阿远',
  'u_third': '团团',
};

ChangeImpactPreview _preview({int version = 3}) => ChangeImpactPreview(
      title: '测试影响',
      summary: '摘要：只做测试',
      confirmLabel: '确认操作',
      cancelLabel: '先不操作',
      version: version,
      willChange: const <ChangeImpactLine>[
        ChangeImpactLine(key: 'a', title: '会改 A', detail: 'A 的边界'),
      ],
      keep: const <ChangeImpactLine>[
        ChangeImpactLine(key: 'b', title: '保留 B', detail: 'B 不动'),
      ],
      manualCheck: const <ChangeImpactLine>[
        ChangeImpactLine(key: 'c', title: '核对 C', detail: '请自己确认 C'),
      ],
    );

void main() {
  group('影响预览构建：权限门与三栏', () {
    test('换班：只有被邀请的本人且请求仍待回应才可预览', () {
      final mine = FtSwap.fromJson(_swapJson());
      final ok = buildChoreSwapAcceptPreview(swap: mine, myId: 'u_me', names: _names);
      expect(ok, isNotNull);
      expect(ok!.title, '接下这次换班前，先看影响');
      expect(ok.version, 7);
      expect(ok.confirmLabel, '确认接下');
      expect(ok.willChange.any((l) => l.title.contains('仅本轮「洗碗」的负责人改为 小满（你）')), isTrue);
      expect(ok.keep.any((l) => l.title == '后续轮值仍按原顺序进行'), isTrue);
      expect(ok.keep.any((l) => l.detail.contains('不改家务的轮值顺序')), isTrue);
      expect(ok.manualCheck.any((l) => l.title.contains('核对自己本轮的空闲安排')), isTrue);
      // 关键边界：不改后续轮次；其他成员不变；不展示他人排班冲突细节。
      expect(ok.willChange.any((l) => l.detail.contains('其他周')), isFalse);
      expect(ok.willChange.any((l) => l.title.contains('冲突')), isFalse);

      // 不是被邀请人（例如第三人、或发起人自己）不能预览接下。
      expect(buildChoreSwapAcceptPreview(swap: mine, myId: 'u_third', names: _names), isNull);
      expect(buildChoreSwapAcceptPreview(swap: mine, myId: 'u_other', names: _names), isNull);
      expect(buildChoreSwapAcceptPreview(swap: mine, myId: '', names: _names), isNull);
      // 已结束（accepted / declined / withdrawn / expired）的请求不能再预览。
      for (final status in ['accepted', 'declined', 'withdrawn', 'expired']) {
        final ended = FtSwap.fromJson(_swapJson(status: status));
        expect(buildChoreSwapAcceptPreview(swap: ended, myId: 'u_me', names: _names), isNull,
            reason: 'status=$status 不应给出预览');
      }
      // 成员表没有名字时退回接口返回的名字，不编造他人信息。
      final fallback = buildChoreSwapAcceptPreview(swap: mine, myId: 'u_me', names: const <String, String>{});
      expect(fallback, isNotNull);
      expect(fallback!.willChange.first.title, contains('小满'));
    });

    test('车辆取消：只有车主且任务仍待接受/进行中才可预览，保留原到期日', () {
      final accepted = FtErrand.fromJson(_errandJson());
      final ok = buildVehicleCancelPreview(errand: accepted, myId: 'u_me', names: _names);
      expect(ok, isNotNull);
      expect(ok!.title, '取消这个车辆任务？');
      expect(ok.version, 3);
      expect(ok.confirmLabel, '确认取消');
      expect(ok.willChange.any((l) => l.title.contains('改为「已取消」')), isTrue);
      expect(ok.willChange.any((l) => l.title.contains('提醒会取消')), isTrue);
      expect(ok.keep.any((l) => l.title.contains('原到期日 2027-01-08 会保留')), isTrue);
      expect(ok.keep.any((l) => l.title.contains('车辆资料与保养计划中的私人记录不会被删除或改动')), isTrue);
      expect(ok.keep.any((l) => l.title.contains('其他预约任务与它们的费用、提醒不动')), isTrue);
      expect(ok.manualCheck.any((l) => l.title == '这条任务没有关联支出'), isTrue);
      expect(ok.manualCheck.any((l) => l.title.contains('已有人接手') && l.title.contains('阿远')), isTrue);

      // 有关联支出：只提示核对，不会删除/冲销。
      final withExpense = FtErrand.fromJson(_errandJson(hasLinkedExpense: true));
      final exp = buildVehicleCancelPreview(errand: withExpense, myId: 'u_me', names: _names);
      expect(exp, isNotNull);
      expect(exp!.manualCheck.any((l) => l.title.contains('已关联的支出不会删除')), isTrue);
      expect(exp.willChange.any((l) => l.title.contains('删除') || l.title.contains('冲销')), isFalse);
      expect(exp.keep.any((l) => l.detail.contains('不会被改写或清空')), isTrue);

      // 非车主不能预览；已完成/已取消的不能再取消。
      expect(buildVehicleCancelPreview(errand: accepted, myId: 'u_other', names: _names), isNull);
      expect(buildVehicleCancelPreview(errand: accepted, myId: '', names: _names), isNull);
      for (final status in ['completed', 'cancelled']) {
        final ended = FtErrand.fromJson(_errandJson(status: status));
        expect(buildVehicleCancelPreview(errand: ended, myId: 'u_me', names: _names), isNull,
            reason: 'status=$status 不应给出预览');
      }
      // 待接受（open，开放池）也可以由车主取消。
      final open = FtErrand.fromJson(_errandJson(status: 'open', assigneeId: null));
      final openPreview = buildVehicleCancelPreview(errand: open, myId: 'u_me', names: _names);
      expect(openPreview, isNotNull);
      expect(openPreview!.manualCheck.any((l) => l.key == 'assignee'), isFalse);
    });
  });

  group('ChangeImpactSheet：只看不写、确认才写、冲突重载', () {
    testWidgets('三栏固定顺序展示；取消关闭且零写入', (WidgetTester tester) async {
      var calls = 0;
      Object? result;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showChangeImpactSheet<Object?>(
                    context,
                    preview: _preview(),
                    onConfirm: () async {
                      calls++;
                      return const ChangeImpactApplied('ok');
                    },
                  );
                },
                child: const Text('打开预览'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();

      expect(find.text('测试影响'), findsOneWidget);
      expect(find.byKey(const ValueKey('change-impact-section-will_change')), findsOneWidget);
      expect(find.byKey(const ValueKey('change-impact-section-keep')), findsOneWidget);
      expect(find.byKey(const ValueKey('change-impact-section-manual_check')), findsOneWidget);
      expect(find.text('会改 A'), findsOneWidget);
      expect(find.text('保留 B'), findsOneWidget);
      expect(find.text('核对 C'), findsOneWidget);
      // 顺序：本次要改 → 保留不动 → 需要核对。
      final yWill = tester.getTopLeft(find.byKey(const ValueKey('change-impact-section-will_change'))).dy;
      final yKeep = tester.getTopLeft(find.byKey(const ValueKey('change-impact-section-keep'))).dy;
      final yManual = tester.getTopLeft(find.byKey(const ValueKey('change-impact-section-manual_check'))).dy;
      expect(yWill < yKeep && yKeep < yManual, isTrue);
      expect(find.widgetWithText(FilledButton, '确认操作'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '先不操作'), findsOneWidget);

      // 取消：不调用 onConfirm，弹层关闭，返回值 null。
      await tester.tap(find.byKey(const ValueKey('change-impact-cancel')));
      await tester.pumpAndSettle();
      expect(calls, 0);
      expect(find.text('测试影响'), findsNothing);
      expect(result, isNull);
    });

    testWidgets('失败留在弹层可原地重试；成功后关闭并回传结果', (WidgetTester tester) async {
      var calls = 0;
      Object? result;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showChangeImpactSheet<Object?>(
                    context,
                    preview: _preview(),
                    onConfirm: () async {
                      calls++;
                      if (calls == 1) return const ChangeImpactApplyFailed('网络没有连上，未写入。');
                      return const ChangeImpactApplied('done');
                    },
                  );
                },
                child: const Text('打开预览'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('change-impact-confirm')));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(find.text('测试影响'), findsOneWidget);
      expect(find.byKey(const ValueKey('change-impact-error')), findsOneWidget);
      expect(find.textContaining('网络没有连上，未写入。'), findsOneWidget);
      final retry = tester.widget<FilledButton>(find.byKey(const ValueKey('change-impact-confirm')));
      expect(retry.onPressed, isNotNull);

      await tester.tap(find.byKey(const ValueKey('change-impact-confirm')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('测试影响'), findsNothing);
      expect(result, 'done');
    });

    testWidgets('409 版本冲突：重新载入最新预览，核对后按新版本再次确认', (WidgetTester tester) async {
      var calls = 0;
      var reloads = 0;
      var current = _preview(version: 3);
      final seenVersions = <int?>[];
      Object? result;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showChangeImpactSheet<Object?>(
                    context,
                    preview: current,
                    onConfirm: () async {
                      calls++;
                      seenVersions.add(current.version);
                      if (calls == 1) {
                        return const ChangeImpactApplyStale('行程已被别人更新，请重新预览。');
                      }
                      return ChangeImpactApplied('applied-${current.version}');
                    },
                    onReload: () async {
                      reloads++;
                      current = _preview(version: 9).copyWith(
                        keep: const <ChangeImpactLine>[
                          ChangeImpactLine(key: 'b', title: '最新保留 B'),
                        ],
                      );
                      return current;
                    },
                  );
                },
                child: const Text('打开预览'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('change-impact-confirm')));
      await tester.pumpAndSettle();

      expect(calls, 1);
      expect(reloads, 1);
      expect(seenVersions, <int?>[3]);
      expect(find.text('测试影响'), findsOneWidget);
      expect(find.textContaining('行程已被别人更新，请重新预览。'), findsOneWidget);
      expect(find.textContaining('已载入最新影响，请核对后再次确认。'), findsOneWidget);
      // 新预览内容替换旧内容；确认按钮仍可用，等用户再次确认才提交。
      expect(find.text('最新保留 B'), findsOneWidget);
      expect(find.text('保留 B'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('change-impact-confirm')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(seenVersions, <int?>[3, 9]);
      expect(result, 'applied-9');
      expect(find.text('测试影响'), findsNothing);
    });

    testWidgets('409 后无法重新载入（请求已被处理）：禁用确认并提示关闭', (WidgetTester tester) async {
      var calls = 0;
      var reloads = 0;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => showChangeImpactSheet<void>(
                  context,
                  preview: _preview(),
                  onConfirm: () async {
                    calls++;
                    return const ChangeImpactApplyStale('这条请求已结束。');
                  },
                  onReload: () async {
                    reloads++;
                    return null;
                  },
                ),
                child: const Text('打开预览'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('change-impact-confirm')));
      await tester.pumpAndSettle();

      expect(calls, 1);
      expect(reloads, 1);
      expect(find.textContaining('最新状态已无法确认，请关闭后刷新查看。'), findsOneWidget);
      final confirm = tester.widget<FilledButton>(find.byKey(const ValueKey('change-impact-confirm')));
      expect(confirm.onPressed, isNull);
      // 按钮被禁用后，即使点击也不会再发写请求。
      await tester.tap(find.byKey(const ValueKey('change-impact-confirm')), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(calls, 1);
      // 仍可取消关闭。
      await tester.tap(find.byKey(const ValueKey('change-impact-cancel')));
      await tester.pumpAndSettle();
      expect(find.text('测试影响'), findsNothing);
    });
  });
}
