// v2.3 §13.2 / §13.5：反馈与报障测试。
//
// 覆盖：分类与意见箱四分类映射、脱敏（密钥/URL/长数字串）、白名单元数据、
// 故障单模板（含五分钟分诊）、离线导出 JSON、网络提示推断、反馈页交互。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/settings/feedback_page.dart';
import 'package:lifeos_app/services/api_metrics.dart';
import 'package:lifeos_app/services/api_request_policy.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/error_log_store.dart';
import 'package:lifeos_app/services/feedback_service.dart';
import 'package:lifeos_app/services/operation_trace.dart';
import 'package:lifeos_app/utils/app_version.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ApiMetrics.instance.clear();
    OperationTraceStore.instance.resetForTest();
    ErrorLogStore.instance.resetForTest();
  });

  group('FeedbackCategories', () {
    test('覆盖 §13.2 与 §13.5 全部分类并映射到意见箱四分类', () {
      expect(FeedbackCategories.all.length, 11);
      expect(
        FeedbackCategories.all,
        containsAll(<String>[
          '无响应',
          '慢',
          '结果不对',
          '重复',
          '丢失',
          '异常退出',
          '建议',
          '故障',
          '想法',
          '好用',
          '希望更方便',
        ]),
      );
      for (final c in const ['故障', '无响应', '慢', '结果不对', '重复', '丢失', '异常退出']) {
        expect(FeedbackCategories.groupOf(c), '故障', reason: c);
        expect(FeedbackCategories.isFault(c), isTrue);
      }
      expect(FeedbackCategories.groupOf('想法'), '想法');
      expect(FeedbackCategories.groupOf('建议'), '想法');
      expect(FeedbackCategories.groupOf('好用'), '好用');
      expect(FeedbackCategories.groupOf('希望更方便'), '希望更方便');
      expect(FeedbackCategories.isFault('好用'), isFalse);
    });
  });

  group('redactSensitiveText', () {
    test('脱敏密钥/URL 查询/本地令牌/长数字串', () {
      final input =
          '报错 X-API-Key: topsecret123，请求 https://example.com/api/me?token=abc&x=1 失败，'
          '令牌 lof_abcd1234efgh，手机 13800138000，token=zzz999';
      final out = redactSensitiveText(input);
      expect(out, isNot(contains('topsecret123')));
      expect(out, isNot(contains('token=abc')));
      expect(out, isNot(contains('x=1')));
      expect(out, isNot(contains('lof_abcd1234efgh')));
      expect(out, isNot(contains('13800138000')));
      expect(out, isNot(contains('zzz999')));
      expect(out, contains('X-API-Key=<已脱敏>'));
      expect(out, contains('<url>'));
      expect(out, contains('lof_<已脱敏>'));
      expect(out, contains('<数字已脱敏>'));
      expect(redactSensitiveText('abcdef', maxLength: 3), 'abc…');
    });
  });

  group('buildFaultMarkdown', () {
    test('包含全部故障单字段与五分钟分诊清单；空值给出待补充占位', () {
      final md = buildFaultMarkdown(
        title: '账本同步失败但消息正常',
        severity: '高',
        scope: '账本同步',
        firstVersion: '2.2.0',
        repro: '弱网下修改账本条目',
        cause: '单资源 503',
        fixVersion: '2.2.1',
        testCase: '模拟账本 503 且消息成功',
        rollback: '关闭批量拉取开关',
        evidence: 'op-1 请求 r-1 503',
      );
      for (final token in const [
        '# 故障单：账本同步失败但消息正常',
        '影响范围：账本同步',
        '严重度：高',
        '首次版本：2.2.0',
        '修复版本：2.2.1',
        '复现条件',
        '弱网下修改账本条目',
        '原因',
        '单资源 503',
        '回归用例',
        '模拟账本 503 且消息成功',
        '回退方式',
        '关闭批量拉取开关',
        '证据（脱敏）',
        'op-1 请求 r-1 503',
        '五分钟分诊',
        '- [ ] 手机',
        '- [ ] 网络',
        '- [ ] 服务端',
        '- [ ] 同步',
        '- [ ] 外部调用',
        '- [ ] 未知',
      ]) {
        expect(md, contains(token), reason: '缺少：$token');
      }
      final empty = buildFaultMarkdown();
      expect(empty, contains('（待补充）'));
      expect(empty, contains('五分钟分诊'));
    });
  });

  group('FeedbackService 自动填充与导出', () {
    test('networkHintFromMetrics 由最近请求结果推断，无记录为 unknown', () {
      expect(FeedbackService.networkHintFromMetrics(), 'unknown');
      ApiMetrics.instance.record(
        const ApiMetricEntry(
          requestId: 'r-a',
          method: 'GET',
          pathTemplate: '/api/me',
          kind: ApiRequestKind.read,
          durationMs: 10,
          outcome: 'ok',
          statusCode: 200,
        ),
      );
      expect(FeedbackService.networkHintFromMetrics(), 'ok');
      ApiMetrics.instance.record(
        const ApiMetricEntry(
          requestId: 'r-b',
          method: 'GET',
          pathTemplate: '/api/me',
          kind: ApiRequestKind.read,
          durationMs: 3000,
          outcome: 'timeout',
        ),
      );
      expect(FeedbackService.networkHintFromMetrics(), 'timeout');
    });

    test('buildEnvelope：白名单元数据、正文脱敏、故障单模板与最近操作/请求号', () async {
      final op = OperationTraceStore.instance.begin('sync_all');
      op.mark('http');
      op.finish(status: 'ok');
      ApiMetrics.instance.record(
        const ApiMetricEntry(
          requestId: 'r-1',
          method: 'GET',
          pathTemplate: '/api/me',
          kind: ApiRequestKind.read,
          durationMs: 120,
          outcome: 'ok',
          statusCode: 200,
          operationId: 'op-x',
        ),
      );
      await ErrorLogStore.instance.capture(
        StateError('hidden'),
        StackTrace.fromString('#0      A.b (package:lifeos_app/a.dart:1:1)'),
        source: 'flutter',
      );

      final fixedNow = DateTime.utc(2026, 12, 21, 10, 0, 0);
      final env = FeedbackService.buildEnvelope(
        category: '慢',
        text: '点开页面很久才出来 X-API-Key: leakme https://x.test/a?token=leak token',
        page: '记账页',
        action: '保存',
        includeErrorContext: true,
        connectionState: 'configured',
        lastSyncAt: '2026-12-21 09:55:00',
        failedResources: ['goals'],
        pendingOutbox: 1,
        failedOutbox: 0,
        chatPending: 2,
        serverVersion: '2.2.0',
        extraMetadata: {'custom_note': 'token=abc 连接'},
        now: fixedNow,
      );
      expect(env.category, '慢');
      expect(env.group, '故障');
      expect(env.text, isNot(contains('leakme')));
      expect(env.text, isNot(contains('token=leak')));
      final meta = env.metadata;
      // 白名单字段。
      for (final key in const [
        'time',
        'app_version',
        'app_build',
        'platform',
        'os_version',
        'page',
        'action',
        'network_hint',
        'connection_state',
        'last_sync_at',
        'failed_resources',
        'pending_outbox',
        'failed_outbox',
        'chat_pending',
        'recent_operation_ids',
        'recent_operations',
        'recent_request_ids',
        'recent_errors',
        'screenshot_attached',
        'uploaded',
      ]) {
        expect(meta.containsKey(key), isTrue, reason: '缺字段 $key');
      }
      // 排除项：不得出现密钥/成员名/聊天正文/原始 URL。
      final encoded = jsonEncode(env.toJson());
      expect(encoded, isNot(contains('leakme')));
      expect(encoded, isNot(contains('token=leak')));
      expect(encoded, isNot(contains('token=abc')));
      expect(meta['app_version'], kAppVersion);
      expect(meta['app_build'], kAppBuildTag);
      expect(meta['uploaded'], isFalse);
      expect(meta['screenshot_attached'], isFalse);
      expect(meta['network_hint'], 'ok');
      expect(meta['recent_operation_ids'], contains(op.opId));
      expect(meta['recent_request_ids'], contains('r-1'));
      expect(meta['recent_errors'], isA<List>());
      expect((meta['recent_errors'] as List).length, 1);
      // 故障模板含证据（分类/构建/最近操作号）。
      expect(env.faultTemplate, contains('五分钟分诊'));
      expect(env.faultTemplate, contains(kAppVersion));
      expect(env.faultTemplate, contains(op.opId));
      expect(env.toPrettyJson(), contains('"format": "lifeos_feedback"'));
    });

    test('exportFeedbackFile 写入 LifeOSFeedback/feedback-*.json 并可解析', () async {
      final dir = Directory.systemTemp.createTempSync('lifeos_feedback_test_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final env = FeedbackService.buildEnvelope(
        category: '想法',
        text: '希望首页更快',
        now: DateTime(2026, 12, 21, 11, 22, 33),
      );
      final file = await FeedbackService.exportFeedbackFile(
        env,
        directory: dir.path,
        now: DateTime(2026, 12, 21, 11, 22, 33),
      );
      expect(file.existsSync(), isTrue);
      expect(file.uri.pathSegments.last, 'feedback-20261221_112233.json');
      final decoded =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(decoded['format'], 'lifeos_feedback');
      expect(decoded['format_version'], 1);
      expect(decoded['category'], '想法');
      expect(decoded['feedback_group'], '想法');
      expect(decoded['text'], '希望首页更快');
      expect(decoded['metadata'], isA<Map>());
      expect(decoded['fault_template'], contains('五分钟分诊'));
    });
  });

  group('FeedbackPage（Widget）', () {
    testWidgets('分类切换、离线预览、导出文件、预填脱敏', (tester) async {
      tester.view.physicalSize = const Size(500, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final dir = Directory.systemTemp.createTempSync('lifeos_feedback_page_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final state = AppState();
      addTearDown(state.dispose);
      final fixedNow = DateTime.utc(2026, 12, 21, 9, 0, 0);

      await tester.pumpWidget(
        MaterialApp(
          home: FeedbackPage(
            state: state,
            initialCategory: '异常退出',
            pageLabel: '系统健康',
            actionLabel: 'open_feedback',
            prefillText: '崩溃前 X-API-Key: prefillsecret 13800138000',
            exportDirectory: dir.path,
            now: fixedNow,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('意见反馈与报障'), findsOneWidget);
      // 预填文本已脱敏。
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('feedback_v23_text_field')),
      );
      expect(field.controller!.text, isNot(contains('prefillsecret')));
      expect(field.controller!.text, isNot(contains('13800138000')));
      expect(field.controller!.text, contains('X-API-Key=<已脱敏>'));
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('feedback_v23_group_label')))
            .data,
        contains('意见箱分组：故障'),
      );
      // 预览含 JSON 与故障单模板。
      final preview = tester.widget<SelectableText>(
        find.descendant(
          of: find.byKey(const ValueKey('feedback_v23_preview')),
          matching: find.byType(SelectableText),
        ),
      );
      expect(preview.data, contains('"category": "异常退出"'));
      expect(preview.data, contains('"format": "lifeos_feedback"'));
      final faultPreview = tester.widget<SelectableText>(
        find.descendant(
          of: find.byKey(const ValueKey('feedback_v23_fault_preview')),
          matching: find.byType(SelectableText),
        ),
      );
      expect(faultPreview.data, contains('五分钟分诊'));

      // 切换分类到「希望更方便」→ 分组更新；输入描述进入预览。
      await tester.tap(
        find.byKey(const ValueKey('feedback_v23_category_希望更方便')),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('feedback_v23_group_label')))
            .data,
        contains('意见箱分组：希望更方便'),
      );
      await tester.enterText(
        find.byKey(const ValueKey('feedback_v23_text_field')),
        '希望一键导出',
      );
      await tester.pumpAndSettle();
      final preview2 = tester.widget<SelectableText>(
        find.descendant(
          of: find.byKey(const ValueKey('feedback_v23_preview')),
          matching: find.byType(SelectableText),
        ),
      );
      expect(preview2.data, contains('希望一键导出'));
      expect(preview2.data, contains('"feedback_group": "希望更方便"'));

      // 导出到注入目录。
      final exportBtn = find.byKey(const ValueKey('feedback_v23_export'));
      await tester.ensureVisible(exportBtn);
      await tester.tap(exportBtn);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('feedback_v23_export_path')),
        findsOneWidget,
      );
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList();
      expect(files.length, 1);
      final decoded =
          jsonDecode(files.first.readAsStringSync()) as Map<String, dynamic>;
      expect(decoded['category'], '希望更方便');
      expect(decoded['metadata']['page'], '系统健康');
      expect(decoded['metadata']['uploaded'], isFalse);

      // 复制按钮不抛异常（离线，未上传）。
      final copyBtn = find.byKey(const ValueKey('feedback_v23_copy'));
      await tester.ensureVisible(copyBtn);
      await tester.tap(copyBtn);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
