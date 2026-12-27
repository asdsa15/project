// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/family_availability/family_availability_detail_page.dart';
import 'package:lifeos_app/features/family_availability/family_availability_page.dart';
import 'package:lifeos_app/features/family_availability/family_availability_support.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';

Map<String, dynamic> _pollJson() => <String, dynamic>{
  'id': 'p1',
  'creator_id': 'alice',
  'title': '周末散步',
  'date_from': '2030-01-05',
  'date_to': '2030-01-06',
  'duration_minutes': 60,
  'earliest_time': null,
  'latest_time': null,
  'status': 'open',
  'selected_slot_id': null,
  'member_ids': <String>['alice', 'bob'],
  'role': 'creator',
  'participant_count': 2,
  'selected_slot': null,
  'my_invitation': null,
  'created_at': '2030-01-01T00:00:00.000Z',
  'updated_at': '2030-01-01T00:00:00.000Z',
};

Map<String, dynamic> _member({
  required String id,
  required String name,
  String consent = 'pending',
  String availability = 'unknown',
  bool self = false,
}) => <String, dynamic>{
  'member_id': id,
  'name': name,
  'participant': true,
  'consent_status': consent,
  'availability': availability,
  if (self) 'share_courses': true,
  if (self) 'share_events': false,
  if (self && availability == 'known')
    'busy': <Map<String, dynamic>>[
      <String, dynamic>{'date': '2030-01-05', 'start': '09:00', 'end': '10:00'},
    ],
  if (self && availability == 'known')
    'free': <Map<String, dynamic>>[
      <String, dynamic>{'date': '2030-01-05', 'start': '10:00', 'end': '12:00'},
    ],
};

class _FakeClient extends LifeOsApiClient {
  _FakeClient(this.onRequest)
    : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final Future<Map<String, dynamic>> Function(
    String method,
    String path,
    Map<String, dynamic>? body,
  )
  onRequest;
  final List<Map<String, dynamic>> calls = <Map<String, dynamic>>[];

  @override
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) {
    calls.add(<String, dynamic>{'method': method, 'path': path, 'body': body});
    return onRequest(method, path, body);
  }
}

class _FakeAppState extends AppState {
  _FakeAppState(this._client, String myId, String myName) {
    currentMember = <String, dynamic>{'id': myId, 'name': myName};
    familyMembers = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'alice', 'name': '小明'},
      <String, dynamic>{'id': 'bob', 'name': '小红'},
    ];
  }

  final _FakeClient _client;

  @override
  LifeOsApiClient get client => _client;
}

Future<void> _pumpDetail(WidgetTester tester, _FakeAppState state) async {
  tester.view.physicalSize = const Size(800, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: FamilyAvailabilityDetailPage(state: state, pollId: 'p1'),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openCreatePage(WidgetTester tester, _FakeAppState state) async {
  tester.view.physicalSize = const Size(900, 2600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => FamilyAvailabilityCreatePage(state: state),
                ),
              ),
              child: const Text('open-create'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('open-create'));
  await tester.pumpAndSettle();
  expect(find.text('发起空闲约定'), findsOneWidget);
}

void main() {
  group('家庭空闲 E1 · 同意与隐私模型', () {
    test('detail 解析聚合交集、本人共享开关与同意状态', () {
      final detail = FaPollDetail.fromJson(<String, dynamic>{
        'poll': _pollJson(),
        'members': <Map<String, dynamic>>[
          _member(
            id: 'alice',
            name: '小明',
            consent: 'granted',
            availability: 'known',
            self: true,
          ),
          _member(id: 'bob', name: '小红'),
        ],
        'intersection': <String, dynamic>{
          'availability': 'known',
          'known_participant_count': 1,
          'busy': <Map<String, dynamic>>[
            <String, dynamic>{
              'date': '2030-01-05',
              'start': '09:00',
              'end': '10:00',
            },
          ],
          'free': <Map<String, dynamic>>[
            <String, dynamic>{
              'date': '2030-01-05',
              'start': '10:00',
              'end': '12:00',
            },
          ],
        },
        'candidates': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'c1',
            'date': '2030-01-05',
            'start': '10:00',
            'end': '11:00',
            'start_at': '2030-01-05T10:00:00',
            'end_at': '2030-01-05T11:00:00',
            'start_minutes': 600,
            'end_minutes': 660,
            'duration_minutes': 60,
            'participant_count': 1,
            'status': 'candidate',
          },
        ],
        'selected': null,
      });

      expect(detail.poll.isCreator, isTrue);
      expect(detail.members.length, 2);
      final alice = detail.memberById('alice')!;
      expect(alice.consentStatus, 'granted');
      expect(alice.isGranted, isTrue);
      expect(alice.shareCourses, isTrue);
      expect(alice.shareEvents, isFalse);
      expect(alice.busy.single.label, '09:00–10:00');
      expect(alice.free.single.label, '10:00–12:00');

      final bob = detail.memberById('bob')!;
      expect(bob.consentStatus, 'pending');
      expect(bob.isGranted, isFalse);
      expect(bob.isKnown, isFalse);
      expect(bob.busy, isEmpty);
      expect(bob.free, isEmpty);
      expect(bob.shareCourses, isFalse);

      final intersection = detail.intersection!;
      expect(intersection.isKnown, isTrue);
      expect(intersection.knownParticipantCount, 1);
      expect(intersection.free.single.label, '10:00–12:00');
      expect(
        detail.candidates.single.dateTimeLabel,
        '2030-01-05 周六 10:00–11:00',
      );
    });

    test('未同意/已撤回时交集为 null，成员保持 unknown 且无区间', () {
      final detail = FaPollDetail.fromJson(<String, dynamic>{
        'poll': <String, dynamic>{..._pollJson(), 'role': 'participant'},
        'members': <Map<String, dynamic>>[
          _member(id: 'alice', name: '小明', consent: 'revoked'),
          _member(id: 'bob', name: '小红'),
        ],
        'intersection': null,
        'candidates': <Map<String, dynamic>>[],
        'selected': null,
      });

      expect(detail.intersection, isNull);
      expect(detail.poll.isCreator, isFalse);
      for (final member in detail.members) {
        expect(member.consentStatus, isNot('granted'));
        expect(member.isKnown, isFalse);
        expect(member.busy, isEmpty);
        expect(member.free, isEmpty);
      }
    });

    test('候选计算返回未知参与者数量', () {
      final outcome = FaProposeOutcome.fromJson(<String, dynamic>{
        'candidates': <Map<String, dynamic>>[],
        'known_participant_count': 1,
        'unknown_participant_count': 2,
      });
      expect(outcome.candidateCount, 0);
      expect(outcome.knownParticipantCount, 1);
      expect(outcome.unknownParticipantCount, 2);
    });

    test('同意状态文案覆盖全部后端状态', () {
      expect(faConsentStatusLabel('granted'), '已同意参与');
      expect(faConsentStatusLabel('pending'), '待本人同意');
      expect(faConsentStatusLabel('revoked'), '已撤回同意');
      expect(faConsentStatusLabel('inactive'), '账号已停用');
      expect(faConsentStatusLabel('not_participant'), '未参与');
      expect(faConsentStatusLabel('anything_else'), '未同意');
    });
  });

  group('家庭空闲 E1 · 详情页隐私与同意交互', () {
    testWidgets('发起人只看聚合交集与候选，不渲染其他成员的区间', (tester) async {
      final payload = <String, dynamic>{
        'poll': _pollJson(),
        'members': <Map<String, dynamic>>[
          _member(
            id: 'alice',
            name: '小明',
            consent: 'granted',
            availability: 'known',
            self: true,
          ),
          <String, dynamic>{
            ..._member(
              id: 'bob',
              name: '小红',
              consent: 'granted',
              availability: 'known',
            ),
            // 即使响应意外夹带他人的区间，客户端也不得渲染。
            'busy': <Map<String, dynamic>>[
              <String, dynamic>{
                'date': '2030-01-05',
                'start': '07:00',
                'end': '08:00',
              },
            ],
            'free': <Map<String, dynamic>>[],
          },
        ],
        'intersection': <String, dynamic>{
          'availability': 'known',
          'known_participant_count': 2,
          'busy': <Map<String, dynamic>>[],
          'free': <Map<String, dynamic>>[
            <String, dynamic>{
              'date': '2030-01-05',
              'start': '10:00',
              'end': '12:00',
            },
          ],
        },
        'candidates': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'c1',
            'date': '2030-01-05',
            'start': '10:00',
            'end': '11:00',
            'start_at': '2030-01-05T10:00:00',
            'end_at': '2030-01-05T11:00:00',
            'start_minutes': 600,
            'end_minutes': 660,
            'duration_minutes': 60,
            'participant_count': 2,
            'status': 'candidate',
          },
        ],
        'selected': null,
      };
      final client = _FakeClient((method, path, body) async => payload);
      final state = _FakeAppState(client, 'alice', '小明');
      await _pumpDetail(tester, state);

      expect(find.text('周末散步'), findsOneWidget);
      expect(find.text('候选时段'), findsOneWidget);
      expect(find.text('共同空闲'), findsOneWidget);
      expect(find.text('我的参与与共享'), findsOneWidget);
      expect(find.text('已同意 · 忙闲已计入共同空闲'), findsOneWidget);
      expect(find.textContaining('07:00–08:00'), findsNothing);
      expect(find.textContaining('SECRET'), findsNothing);

      // 只有本人展开后才会展示自己的忙闲区间。
      await tester.tap(find.textContaining('我的忙闲'));
      await tester.pumpAndSettle();
      expect(find.textContaining('09:00–10:00'), findsOneWidget);

      // 本人可开启家庭日程占用；共享范围变更走本人同意接口。
      await tester.tap(find.widgetWithText(SwitchListTile, '合并我的家庭日程'));
      await tester.pumpAndSettle();
      final consentCalls = client.calls
          .where(
            (c) =>
                c['method'] == 'POST' &&
                c['path'] == '/api/family-availability/polls/p1/consent',
          )
          .toList(growable: false);
      expect(consentCalls.length, 1);
      expect(consentCalls.single['body'], <String, dynamic>{
        'action': 'grant',
        'share_courses': true,
        'share_events': true,
      });
    });

    testWidgets('未同意的受邀人先看到同意入口，不显示交集或其他人的忙闲', (tester) async {
      int consentPosts = 0;
      final base = <String, dynamic>{
        'poll': <String, dynamic>{..._pollJson(), 'role': 'participant'},
        'members': <Map<String, dynamic>>[
          <String, dynamic>{
            ..._member(
              id: 'alice',
              name: '小明',
              consent: 'granted',
              availability: 'known',
            ),
            'busy': <Map<String, dynamic>>[
              <String, dynamic>{
                'date': '2030-01-05',
                'start': '09:00',
                'end': '10:00',
              },
            ],
          },
          _member(id: 'bob', name: '小红'),
        ],
        'intersection': null,
        'candidates': <Map<String, dynamic>>[],
        'selected': null,
      };
      final client = _FakeClient((method, path, body) async {
        if (method == 'POST' && path.endsWith('/consent')) {
          consentPosts++;
        }
        return base;
      });
      final state = _FakeAppState(client, 'bob', '小红');
      await _pumpDetail(tester, state);

      expect(find.text('我的参与与共享'), findsOneWidget);
      expect(find.text('待本人同意'), findsWidgets);
      expect(find.text('共同空闲'), findsNothing);
      expect(find.textContaining('09:00–10:00'), findsNothing);
      expect(find.text('待本人同意 · 暂不计入共同空闲'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, '同意参与'));
      await tester.pumpAndSettle();
      expect(consentPosts, 1);
      final call = client.calls.lastWhere(
        (c) =>
            c['method'] == 'POST' &&
            c['path'] == '/api/family-availability/polls/p1/consent',
      );
      expect(call['body'], <String, dynamic>{'action': 'grant'});
    });
  });

  group('家庭空闲 E1 · 创建约定表单', () {
    testWidgets('填写标题/时长/参与者并提交，body 字段正确且不误传同意或共享字段', (tester) async {
      final client = _FakeClient((method, path, body) async {
        if (method == 'POST' && path == '/api/family-availability/polls') {
          return <String, dynamic>{
            'poll': <String, dynamic>{
              'id': 'p1',
              'creator_id': 'alice',
              'title': '周末散步',
              'date_from': faYmd(faDateOnly(DateTime.now())),
              'date_to': faYmd(
                faDateOnly(DateTime.now()).add(const Duration(days: 7)),
              ),
              'duration_minutes': 90,
              'status': 'open',
              'member_ids': <String>['alice', 'bob'],
              'role': 'creator',
            },
          };
        }
        return <String, dynamic>{};
      });
      final state = _FakeAppState(client, 'alice', '小明');
      await _openCreatePage(tester, state);

      expect(find.byType(TextFormField), findsNWidgets(2));
      final aliceChipFinder = find.widgetWithText(FilterChip, '小明（我）');
      final bobChipFinder = find.widgetWithText(FilterChip, '小红');
      expect(tester.widget<FilterChip>(aliceChipFinder).selected, isTrue);
      expect(tester.widget<FilterChip>(bobChipFinder).selected, isFalse);

      await tester.enterText(find.byType(TextFormField).at(0), '周末散步');
      await tester.enterText(find.byType(TextFormField).at(1), '90');
      await tester.tap(bobChipFinder);
      await tester.pumpAndSettle();
      expect(tester.widget<FilterChip>(bobChipFinder).selected, isTrue);
      expect(find.text('已选 2 位'), findsOneWidget);

      final today = faDateOnly(DateTime.now());
      await tester.tap(find.widgetWithText(FilledButton, '发起并收集空闲'));
      await tester.pumpAndSettle();

      // 成功后返回上一页。
      expect(find.text('open-create'), findsOneWidget);
      final createCalls = client.calls
          .where(
            (c) =>
                c['method'] == 'POST' &&
                c['path'] == '/api/family-availability/polls',
          )
          .toList(growable: false);
      expect(createCalls.length, 1);
      expect(createCalls.single['body'], <String, dynamic>{
        'title': '周末散步',
        'member_ids': <String>['alice', 'bob'],
        'date_from': faYmd(today),
        'date_to': faYmd(today.add(const Duration(days: 7))),
        'duration_minutes': 90,
      });
    });

    testWidgets('未选参与者或时长非法时不发请求并提示', (tester) async {
      final client = _FakeClient((method, path, body) async {
        return <String, dynamic>{};
      });
      final state = _FakeAppState(client, 'alice', '小明');
      await _openCreatePage(tester, state);

      // 默认选中自己；取消后没有任何参与者。
      final aliceChipFinder = find.widgetWithText(FilterChip, '小明（我）');
      await tester.tap(aliceChipFinder);
      await tester.pumpAndSettle();
      expect(find.text('已选 0 位'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '发起并收集空闲'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('请至少选择一位参与成员'), findsOneWidget);
      expect(client.calls, isEmpty);

      // 重新选自己，但时长低于 15 分钟。
      await tester.tap(aliceChipFinder);
      await tester.enterText(find.byType(TextFormField).at(1), '5');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '发起并收集空闲'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('所需时长需为 15–720 分钟'), findsOneWidget);
      expect(client.calls, isEmpty);
    });
  });
}
