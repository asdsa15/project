import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/utils/recognize_fields.dart';
import 'package:lifeos_app/widgets/recognize_fill_button.dart';

import 'ai_boundary_test_helpers.dart';

/// 测试用客户端：识别请求全部通过注入的 recognizer 替身完成，不会真正发网络请求。
LifeOsApiClient _dummyClient() =>
    LifeOsApiClient(baseUrl: 'http://127.0.0.1:1', apiKey: 'test');

XFile _fakeImage(List<int> bytes, String path) =>
    XFile.fromData(Uint8List.fromList(bytes), path: path);

void main() {
  group('RecognizeOutcome.fromResponse', () {
    test('正常解析 fields / warnings', () {
      final o = RecognizeOutcome.fromResponse({
        'kind': 'package',
        'fields': {
          'title': '降噪耳机',
          'carrier': '顺丰',
          'tracking_no': 'SF1234567890',
          'pickup_code': '',
        },
        'warnings': ['请核对单号'],
        'model': 'm',
        'usage': {'total_tokens': 10},
      });
      expect(o.fields['title'], '降噪耳机');
      expect(o.fields['tracking_no'], 'SF1234567890');
      expect(o.fields['pickup_code'], '');
      expect(o.items, isEmpty);
      expect(o.warnings, ['请核对单号']);
    });

    test('缺失字段不抛异常，返回空集合', () {
      final empty = RecognizeOutcome.fromResponse({});
      expect(empty.fields, isEmpty);
      expect(empty.items, isEmpty);
      expect(empty.warnings, isEmpty);

      final nulls = RecognizeOutcome.fromResponse({
        'fields': null,
        'items': null,
        'warnings': null,
      });
      expect(nulls.fields, isEmpty);
      expect(nulls.items, isEmpty);
      expect(nulls.warnings, isEmpty);
    });

    test('类型异常容错：非 string 值转 string，非 list/非 map 项被忽略', () {
      final o = RecognizeOutcome.fromResponse({
        'fields': {
          'current_price': 299.5,
          'target_price': 199,
          'flag': true,
          'empty': null,
          'nested': {'a': 1},
          'list': [1, 2],
        },
        'items': 'not-a-list',
        'warnings': [
          '  安全提示  ',
          '',
          null,
          123,
          false,
          {'x': 1},
          '另一条',
        ],
      });
      expect(o.fields['current_price'], '299.5');
      expect(o.fields['target_price'], '199');
      expect(o.fields['flag'], 'true');
      expect(o.fields['empty'], '');
      expect(o.fields['nested'], '{"a":1}');
      expect(o.fields['list'], '[1,2]');
      // items 非 list：忽略，不抛
      expect(o.items, isEmpty);
      // warnings 混入非 string：只保留非空字符串并去掉空白
      expect(o.warnings, ['安全提示', '另一条']);
    });

    test('grade items 保留顺序，fields 缺失时用 items.first 兜底', () {
      final o = RecognizeOutcome.fromResponse({
        'kind': 'grade',
        'items': [
          {
            'course_name': '高等数学',
            'score': '92',
            'credit': '4.0',
            'semester': '2026秋',
          },
          {
            'course_name': '大学英语',
            'score': '85',
            'credit': '2.0',
            'semester': '',
          },
          42, // 非 map 行被忽略
          'bad',
        ],
        'warnings': [],
      });
      expect(o.items.map((e) => e['course_name']).toList(), ['高等数学', '大学英语']);
      expect(o.items[1]['semester'], '');
      // fields 缺省 → 取第一项
      expect(o.fields['course_name'], '高等数学');
      expect(o.fields['score'], '92');
      expect(o.fields['credit'], '4.0');
      expect(o.fields['semester'], '2026秋');
    });

    test('grade fields 只有部分字段时，缺失的用 items.first 补齐', () {
      final o = RecognizeOutcome.fromResponse({
        'fields': {'course_name': '线性代数', 'score': '', 'credit': ''},
        'items': [
          {
            'course_name': '线性代数',
            'score': '88',
            'credit': '3',
            'semester': '2026秋',
          },
          {
            'course_name': '概率论',
            'score': '90',
            'credit': '3',
            'semester': '2026秋',
          },
        ],
      });
      expect(o.fields['course_name'], '线性代数');
      expect(o.fields['score'], '88');
      expect(o.fields['credit'], '3');
      expect(o.fields['semester'], '2026秋');
      expect(o.items.length, 2);
    });
  });

  group('recognize_fields 纯函数', () {
    test('pickField 去空白且缺失返回空串', () {
      expect(pickField({'title': '  耳机  '}, 'title'), '耳机');
      expect(pickField({'title': '耳机'}, 'missing'), '');
      expect(pickField({'title': '   '}, 'title'), '');
    });

    test('mimeForImagePath 按后缀判断', () {
      expect(mimeForImagePath('IMG_001.PNG'), 'image/png');
      expect(mimeForImagePath('/tmp/photo.webp'), 'image/webp');
      expect(mimeForImagePath('photo.jpg'), 'image/jpeg');
      expect(mimeForImagePath('photo.jpeg'), 'image/jpeg');
      expect(mimeForImagePath('IMG_002'), 'image/jpeg');
      expect(mimeForImagePath('photo.png?x=1'), 'image/png');
    });

    test('parseRepeatYearly 只接受明确的 true/false', () {
      expect(parseRepeatYearly('true'), isTrue);
      expect(parseRepeatYearly(' FALSE '), isFalse);
      expect(parseRepeatYearly(''), isNull);
      expect(parseRepeatYearly('maybe'), isNull);
    });

    test('mergePickupCode 仅非空时写入，已有内容追加或替换取件码', () {
      expect(mergePickupCode('', ''), '');
      expect(mergePickupCode('放门口', ''), '放门口');
      expect(mergePickupCode('', '3-2-1004'), '取件码：3-2-1004');
      expect(mergePickupCode('放门口', '3-2-1004'), '放门口；取件码：3-2-1004');
      expect(mergePickupCode('放门口；取件码：旧码；已付费', '新码'), '放门口；取件码：新码；已付费');
      expect(mergePickupCode('取件码:旧码', '新码'), '取件码：新码');
    });

    test('validGradeRows 保持顺序，跳过空课程名/空分数(等级制)/空学分/非数字', () {
      final o = RecognizeOutcome.fromResponse({
        'items': [
          {
            'course_name': '高等数学',
            'score': '92',
            'credit': '4.0',
            'semester': '2026秋',
          },
          {
            'course_name': '体育',
            'score': '优秀',
            'credit': '1',
            'semester': '2026秋',
          }, // 等级制：score 非数字 → 跳过
          {
            'course_name': '大学英语',
            'score': '85',
            'credit': '',
            'semester': '2026秋',
          }, // 缺学分 → 跳过
          {
            'course_name': '  ',
            'score': '90',
            'credit': '2',
            'semester': '2026秋',
          },
          {
            'course_name': '线性代数',
            'score': '88',
            'credit': '3',
            'semester': '',
          }, // 学期为空 → 用 fallback
          {
            'course_name': '大学物理',
            'score': '79.5',
            'credit': '3.5',
            'semester': '2025春',
          },
        ],
      });
      final rows = validGradeRows(o, fallbackSemester: '2026秋');
      expect(rows.map((e) => e.courseName).toList(), ['高等数学', '线性代数', '大学物理']);
      expect(rows[0].score, 92);
      expect(rows[0].credit, 4.0);
      expect(rows[0].semester, '2026秋');
      expect(rows[1].score, 88);
      expect(rows[1].semester, '2026秋');
      expect(rows[2].score, 79.5);
      expect(rows[2].credit, 3.5);
      expect(rows[2].semester, '2025春');
    });

    test('validGradeRows fallbackSemester 为空时回退 2026秋；空 items 返回空', () {
      final o = RecognizeOutcome.fromResponse({
        'items': [
          {'course_name': '概率论', 'score': '90', 'credit': '3', 'semester': ''},
        ],
      });
      final rows = validGradeRows(o, fallbackSemester: '   ');
      expect(rows.single.semester, '2026秋');
      expect(
        validGradeRows(const RecognizeOutcome(), fallbackSemester: '2026秋'),
        isEmpty,
      );
    });
  });

  group('RecognizeFillButton', () {
    testWidgets('选图 → 识别 → 回填回调；展示来源面板与 PNG mime', (tester) async {
      final pickerSources = <ImageSource>[];
      String? gotKind;
      String? gotB64;
      String? gotMime;
      RecognizeOutcome? filled;
      final pngBytes = [137, 80, 78, 71, 1, 2, 3];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecognizeFillButton(
              kind: 'wishlist',
              client: _dummyClient(),
              preprocessService: allowedVisionPreprocess(),
              picker: (source) async {
                pickerSources.add(source);
                if (source == ImageSource.camera) {
                  return _fakeImage(pngBytes, 'photo.jpg');
                }
                return _fakeImage(pngBytes, 'IMG_001.PNG');
              },
              recognizer: (kind, b64, mime) async {
                gotKind = kind;
                gotB64 = b64;
                gotMime = mime;
                return {
                  'kind': kind,
                  'fields': {
                    'title': '降噪耳机',
                    'platform': '京东',
                    'current_price': '299.00',
                    'target_price': '199.50',
                  },
                  'warnings': ['价格以结算页为准'],
                };
              },
              onFilled: (o) async => filled = o,
            ),
          ),
        ),
      );

      expect(find.text('AI 识图'), findsOneWidget);
      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();

      // 来源面板：标题、隐私说明、两个入口
      expect(find.text('AI 识图填表'), findsOneWidget);
      expect(find.text('图片只用于本次识别，不会保存到相册或历史'), findsOneWidget);
      expect(find.text('拍照'), findsOneWidget);
      expect(find.text('从相册选择'), findsOneWidget);

      await tester.tap(find.text('从相册选择'));
      await tester.pumpAndSettle();

      expect(pickerSources, [ImageSource.gallery]);
      expect(gotKind, 'wishlist');
      expect(gotMime, 'image/png');
      expect(gotB64, base64Encode(pngBytes));
      expect(filled, isNotNull);
      expect(filled!.fields['title'], '降噪耳机');
      expect(filled!.fields['target_price'], '199.50');
      expect(filled!.warnings, ['价格以结算页为准']);
      expect(filled!.items, isEmpty);
      // 识别完成后恢复可点击
      expect(find.text('AI 识图'), findsOneWidget);
      expect(find.text('识别中…'), findsNothing);

      // 再点一次并选“拍照”：jpg 走默认 image/jpeg
      gotMime = null;
      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('拍照'));
      await tester.pumpAndSettle();
      expect(pickerSources, [ImageSource.gallery, ImageSource.camera]);
      expect(gotMime, 'image/jpeg');
    });

    testWidgets('取消选图不发请求、不回调', (tester) async {
      var called = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecognizeFillButton(
              kind: 'package',
              client: _dummyClient(),
              preprocessService: allowedVisionPreprocess(),
              picker: (_) async => null,
              recognizer: (_, _, _) async {
                called = true;
                return {};
              },
              onFilled: (_) async {},
            ),
          ),
        ),
      );
      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pumpAndSettle();
      expect(called, isFalse);
      expect(find.text('AI 识图'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('超过 2MB 直接提示，不发请求', (tester) async {
      var called = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecognizeFillButton(
              kind: 'package',
              client: _dummyClient(),
              preprocessService: allowedVisionPreprocess(),
              picker: (_) async =>
                  _fakeImage(Uint8List(kRecognizeMaxImageBytes + 1), 'big.jpg'),
              recognizer: (_, _, _) async {
                called = true;
                return {};
              },
              onFilled: (_) async {},
            ),
          ),
        ),
      );
      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(called, isFalse);
      expect(find.text('图片超过 2MB，请裁剪或换一张更清晰的图片后重试'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('AI 识图'), findsOneWidget);
    });

    testWidgets('ApiException 显示服务端消息；普通异常显示兜底文案', (tester) async {
      var mode = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecognizeFillButton(
              kind: 'shopping',
              client: _dummyClient(),
              preprocessService: allowedVisionPreprocess(),
              picker: (_) async => _fakeImage([1, 2, 3], 'a.jpg'),
              recognizer: (_, _, _) async {
                if (mode == 0) throw ApiException(429, '今日识图次数已用完');
                throw Exception('socket boom');
              },
              onFilled: (_) async {},
            ),
          ),
        ),
      );

      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('识别失败：今日识图次数已用完'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('AI 识图'), findsOneWidget);

      mode = 1;
      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('识别失败：请稍后重试或手动填写'), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('弹窗内：识别中禁用按钮，关闭弹窗后完成识别不崩溃也不回填', (tester) async {
      final completer = Completer<Map<String, dynamic>>();
      var filled = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () {
                  showDialog<void>(
                    context: ctx,
                    builder: (dctx) => AlertDialog(
                      content: RecognizeFillButton(
                        kind: 'exam',
                        client: _dummyClient(),
                        preprocessService: allowedVisionPreprocess(),
                        picker: (_) async => _fakeImage([1, 2, 3], 'a.jpg'),
                        recognizer: (_, _, _) => completer.future,
                        onFilled: (_) async => filled = true,
                      ),
                    ),
                  );
                },
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 识别中：文案变化且按钮禁用
      expect(find.text('识别中…'), findsOneWidget);
      final button = tester.widget<OutlinedButton>(find.byType(OutlinedButton));
      expect(button.onPressed, isNull);

      // 等待识别期间直接关闭弹窗
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.byType(RecognizeFillButton), findsNothing);

      // 识别请求此时才返回：组件已卸载，不应抛异常也不应回调
      completer.complete({
        'fields': {'name': '高等数学'},
        'warnings': [],
      });
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(filled, isFalse);
    });

    testWidgets('弹窗内识别只回填非空字段并内联展示警告，绝不自动保存', (tester) async {
      final nameCtrl = TextEditingController(text: '原名称');
      final dateCtrl = TextEditingController(text: '2026-12-20');
      final aiWarnings = <String>[];
      var dialogClosed = false;
      var saved = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  final ok = await showDialog<bool>(
                    context: ctx,
                    builder: (dctx) => StatefulBuilder(
                      builder: (dctx, setS) => AlertDialog(
                        title: const Text('新增考试倒计时'),
                        content: SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              RecognizeFillHeader(
                                warnings: aiWarnings,
                                button: RecognizeFillButton(
                                  kind: 'exam',
                                  client: _dummyClient(),
                                  preprocessService: allowedVisionPreprocess(),
                                  picker: (_) async =>
                                      _fakeImage([1, 2, 3], 'ticket.jpg'),
                                  recognizer: (kind, b64, mime) async => {
                                    'kind': kind,
                                    'fields': {
                                      'name': '高等数学',
                                      'exam_date': '',
                                      'notes': '19:00 三教101',
                                    },
                                    'warnings': ['考场以准考证为准'],
                                  },
                                  onFilled: (outcome) async {
                                    if (!dctx.mounted) return;
                                    final f = outcome.fields;
                                    fillTextIfPresent(
                                      nameCtrl,
                                      pickField(f, 'name'),
                                    );
                                    fillTextIfPresent(
                                      dateCtrl,
                                      pickField(f, 'exam_date'),
                                    );
                                    setS(() {
                                      aiWarnings
                                        ..clear()
                                        ..addAll(outcome.warnings);
                                    });
                                  },
                                ),
                              ),
                              const SizedBox(height: 8),
                              TextField(controller: nameCtrl),
                              TextField(controller: dateCtrl),
                            ],
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dctx, false),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(dctx, true),
                            child: const Text('保存'),
                          ),
                        ],
                      ),
                    ),
                  );
                  dialogClosed = true;
                  if (ok == true) saved = true;
                },
                child: const Text('打开弹窗'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();
      expect(find.text('请核对识别结果后保存'), findsOneWidget);

      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pumpAndSettle();

      // 非空字段覆盖原值；识别为空的日期保留默认日期
      expect(nameCtrl.text, '高等数学');
      expect(dateCtrl.text, '2026-12-20');
      // 警告以橙色小字内联显示在弹窗中
      expect(find.text('考场以准考证为准'), findsOneWidget);
      final warnText = tester.widget<Text>(find.text('考场以准考证为准'));
      expect(warnText.style?.color, Colors.orange.shade800);
      // 只回填，不自动保存、不自动关闭
      expect(saved, isFalse);
      expect(dialogClosed, isFalse);
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(dialogClosed, isTrue);
      expect(saved, isFalse);
    });

    testWidgets('360dp 窄屏：弹窗内按钮、长提示与多条警告不溢出', (tester) async {
      // 360dp 宽手机屏
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nameCtrl = TextEditingController();
      final notesCtrl = TextEditingController();
      const longNote = '已识别 6 门课程，保存时一并导入，多门以识别结果为准（修改下方输入框不影响批量导入）';
      const warnings = <String>[
        longNote,
        '识别到等级制成绩（如“优秀/良好”），已跳过缺少百分制分数的课程，请手动补录',
        '超过 20 条，仅保留前 20 条',
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (outer) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showDialog<void>(
                      context: outer,
                      builder: (dctx) => AlertDialog(
                        title: const Text('录入课程成绩（仅自己可见）'),
                        content: SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              RecognizeFillHeader(
                                note: longNote,
                                warnings: warnings,
                                button: RecognizeFillButton(
                                  kind: 'grade',
                                  client: _dummyClient(),
                                  preprocessService: allowedVisionPreprocess(),
                                  onFilled: (_) async {},
                                ),
                              ),
                              const SizedBox(height: 8),
                              TextField(controller: nameCtrl),
                              const SizedBox(height: 12),
                              TextField(controller: notesCtrl),
                            ],
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dctx),
                            child: const Text('取消'),
                          ),
                        ],
                      ),
                    );
                  },
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      // 布局无溢出异常
      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('AI 识图'), findsOneWidget);
      expect(find.text('请核对识别结果后保存'), findsOneWidget);
      // 按钮与提示都在 360dp 宽的弹窗内可见，不被挤出屏幕
      final btnRect = tester.getRect(find.byType(RecognizeFillButton));
      expect(btnRect.left, greaterThanOrEqualTo(0));
      expect(btnRect.right, lessThanOrEqualTo(360));
      // 多条警告逐条内联显示在按钮下方
      expect(find.textContaining('超过 20 条，仅保留前 20 条'), findsOneWidget);
      // 弹窗内容可滚动，滚到底部仍无溢出
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
