// 日历订阅页（LifeOS 1.5.1）测试：
//  1. 展示标题、两个地址（baseUrl 去尾斜杠、apiKey 按 query 组件编码）与使用/密钥说明；
//  2. 点「复制订阅地址」「复制看板地址」→ Clipboard.setData 写入对应地址 + SnackBar「已复制」；
//  3. 未配置服务器地址或密钥时显示空态，不展示带 token 的地址与复制按钮；
//  4. 全程不发起任何网络请求（HttpClient 创建次数为 0）；
//  5. 窄屏 + 大字号不溢出。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/calendar_subscribe_page.dart';
import 'package:lifeos_app/pages/family_album_page.dart';
import 'package:lifeos_app/pages/focus_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/home/home_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只观察、不拦截：记录页面是否创建过 HttpClient（即是否碰过网络层）。
class _ObservingHttpOverrides extends HttpOverrides {
  int created = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    created++;
    return super.createHttpClient(context);
  }
}

/// 现有测试（home_compact_test / family_album_test）的写法：直接构造 AppState 并设字段，
/// 不需要 override 任何方法——CalendarSubscribePage 只读 `state.client.baseUrl/apiKey`。
AppState _state({
  String url = 'http://192.168.1.10:8787',
  String key = 'test-key',
}) {
  final s = AppState();
  s.serverUrl = url;
  s.apiKey = key;
  return s;
}

/// 拦截系统剪贴板通道，记录写入内容。
List<String> _mockClipboard() {
  final copied = <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (
    MethodCall call,
  ) async {
    if (call.method == 'Clipboard.setData') {
      final args = call.arguments;
      if (args is Map && args['text'] is String) {
        copied.add(args['text'] as String);
      }
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

Future<void> _pump(WidgetTester tester, AppState state) async {
  await tester.pumpWidget(
    MaterialApp(home: CalendarSubscribePage(state: state)),
  );
  await tester.pumpAndSettle();
}

void main() {
  const specialKey = 'k 1&2=3/中文';
  const base = 'http://192.168.1.10:8787';
  final encoded = Uri.encodeQueryComponent(specialKey);
  final icsUrl = '$base/api/export/ics?token=$encoded';
  final dashboardUrl = '$base/dashboard?token=$encoded';

  group('CalendarSubscribePage 地址与展示', () {
    testWidgets('展示标题、两个带 token 的地址与使用/密钥说明，且不发起网络请求', (tester) async {
      final overrides = _ObservingHttpOverrides();
      final prev = HttpOverrides.current;
      HttpOverrides.global = overrides;
      addTearDown(() => HttpOverrides.global = prev);

      // baseUrl 带空白与多个尾部斜杠：地址里应干净地只剩一个「/」分隔。
      final state = _state(url: '  $base///  ', key: specialKey);
      await _pump(tester, state);

      expect(find.text('日历订阅'), findsOneWidget); // AppBar 标题
      expect(find.textContaining('日历订阅（ICS）'), findsOneWidget);
      expect(find.textContaining('Web 看板'), findsWidgets);
      expect(find.textContaining('api/export/ics?token='), findsOneWidget);
      expect(find.textContaining('dashboard?token='), findsOneWidget);
      expect(find.text(icsUrl), findsOneWidget);
      expect(find.text(dashboardUrl), findsOneWidget);
      // 编码细节：空格 → '+'，& = / 与中文都被转义，token 不会截断查询串。
      expect(encoded, 'k+1%262%3D3%2F%E4%B8%AD%E6%96%87');
      expect(icsUrl, '$base/api/export/ics?token=k+1%262%3D3%2F%E4%B8%AD%E6%96%87');
      expect(dashboardUrl, '$base/dashboard?token=k+1%262%3D3%2F%E4%B8%AD%E6%96%87');

      expect(find.byKey(const Key('calendar-copy-ics')), findsOneWidget);
      expect(find.byKey(const Key('calendar-copy-dashboard')), findsOneWidget);
      expect(find.text('复制订阅地址'), findsOneWidget);
      expect(find.text('复制看板地址'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('使用说明'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('使用说明'), findsOneWidget);
      expect(find.textContaining('添加订阅日历'), findsOneWidget);

      expect(overrides.created, 0, reason: '本页只读 state.client，不应创建 HttpClient');

      // 页面底部的密钥提醒在首屏之外，滚到底再断言。
      await tester.scrollUntilVisible(
        find.textContaining('密钥提醒'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('密钥提醒'), findsOneWidget);
      expect(find.textContaining('请勿外泄'), findsOneWidget);
    });

    testWidgets('未配置（地址与密钥均为空）：显示空态，不展示地址与复制按钮', (tester) async {
      await _pump(tester, _state(url: '', key: ''));

      expect(find.text('日历订阅'), findsOneWidget);
      expect(find.text('尚未配置服务器地址或访问密钥'), findsOneWidget);
      expect(find.textContaining('api/export/ics?token='), findsNothing);
      expect(find.textContaining('dashboard?token='), findsNothing);
      expect(find.byKey(const Key('calendar-copy-ics')), findsNothing);
      expect(find.byKey(const Key('calendar-copy-dashboard')), findsNothing);
      // 使用说明与密钥提醒仍然常驻。
      expect(find.text('使用说明'), findsOneWidget);
      expect(find.textContaining('密钥提醒'), findsOneWidget);
    });

    testWidgets('只有服务器地址、没有密钥：同样视为未配置', (tester) async {
      await _pump(tester, _state(url: base, key: ''));

      expect(find.text('尚未配置服务器地址或访问密钥'), findsOneWidget);
      expect(find.textContaining('api/export/ics?token='), findsNothing);
      expect(find.byKey(const Key('calendar-copy-ics')), findsNothing);
    });

    testWidgets('窄屏 320 宽 + 1.6 倍字号：整页可滚动、不溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(1.6),
            ),
            child: CalendarSubscribePage(
              state: _state(url: base, key: specialKey),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 滚到底：说明与密钥提醒都能到达，且全程无布局异常（溢出会进 takeException）。
      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.textContaining('密钥提醒'),
        200,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('密钥提醒'), findsOneWidget);
    });
  });

  group('CalendarSubscribePage 复制', () {
    testWidgets('点 calendar-copy-ics：写入 ICS 订阅地址并弹出 SnackBar「已复制」', (tester) async {
      final copied = _mockClipboard();
      await _pump(tester, _state(url: '$base/', key: specialKey));

      final button = find.byKey(const Key('calendar-copy-ics'));
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pump(); // 触发 Clipboard.setData 的 Future 与 SnackBar 入场帧
      await tester.pump(const Duration(milliseconds: 300));

      expect(copied, [icsUrl]);
      expect(find.text('已复制'), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);

      // 等 SnackBar 自动收起，避免测试结束时残留计时器。
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('已复制'), findsNothing);
    });

    testWidgets('点 calendar-copy-dashboard：写入 Web 看板地址并弹出 SnackBar「已复制」', (tester) async {
      final copied = _mockClipboard();
      await _pump(tester, _state(url: '$base/', key: specialKey));

      final button = find.byKey(const Key('calendar-copy-dashboard'));
      await tester.scrollUntilVisible(
        button,
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(copied, [dashboardUrl]);
      expect(find.text('已复制'), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('已复制'), findsNothing);
    });

    testWidgets('两个按钮先后点击：各写入自己的地址，密钥编码不变', (tester) async {
      final copied = _mockClipboard();
      await _pump(tester, _state(url: base, key: 'simple-key'));

      await tester.tap(find.byKey(const Key('calendar-copy-ics')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('已复制'), findsOneWidget);

      final dash = find.byKey(const Key('calendar-copy-dashboard'));
      await tester.scrollUntilVisible(
        dash,
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(dash);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // 旧 SnackBar 被替换，仍只显示一条「已复制」。
      expect(find.text('已复制'), findsOneWidget);

      expect(copied, [
        '$base/api/export/ics?token=simple-key',
        '$base/dashboard?token=simple-key',
      ]);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    testWidgets('点 calendar-copy-calendar-export：复制 v16 完整日程地址', (tester) async {
      final copied = _mockClipboard();
      await _pump(tester, _state(url: base, key: specialKey));

      final button = find.byKey(const Key('calendar-copy-calendar-export'));
      await tester.scrollUntilVisible(
        button,
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(
        find.text('$base/api/calendar/export.ics?token=$encoded'),
        findsOneWidget,
      );
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(copied, ['$base/api/calendar/export.ics?token=$encoded']);
      expect(find.text('已复制'), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });
  });

  group('全部功能面板（home_sheets）新增入口', () {
    Future<void> openSheet(WidgetTester tester, AppState state) async {
      await tester.tap(find.text('打开全部功能'));
      await tester.pumpAndSettle();
    }

    testWidgets('1.5.1 三个入口分组正确、可搜索、可打开对应页面', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = _state(url: base, key: 'test-key');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: TextButton(
                  onPressed: () => showHomeAllFeaturesSheet(
                    ctx,
                    state: state,
                    onQuickExpense: () {},
                    onQuickTodo: () {},
                    onOpenAsk: () {},
                    onPickRegion: () {},
                    onOpenOilDetail: () {},
                    onOpenWeather: () {},
                    onOpenTimeline: () {},
                    onAddMetric: () {},
                  ),
                  child: const Text('打开全部功能'),
                ),
              ),
            ),
          ),
        ),
      );
      await openSheet(tester, state);

      expect(find.text('全部功能'), findsOneWidget);
      // v2.4 R2：顶部新增分组切换标签，分组标题与标签同在，使用 findsWidgets 校验。
      for (final g in const ['个人', '家庭', '学习与工作', '管理']) {
        expect(find.text(g), findsWidgets, reason: '分组标题「$g」应显示');
      }
      // 新增三个入口。
      expect(find.text('家庭相册'), findsOneWidget);
      expect(find.text('专注计时'), findsOneWidget);
      expect(find.text('日历订阅'), findsOneWidget);

      // 搜索：只命中对应入口。
      await tester.enterText(find.byType(TextField), '相册');
      await tester.pump();
      expect(find.text('家庭相册'), findsOneWidget);
      expect(find.text('专注计时'), findsNothing);
      expect(find.text('日历订阅'), findsNothing);

      await tester.enterText(find.byType(TextField), '番茄钟');
      await tester.pump();
      expect(find.text('专注计时'), findsOneWidget);
      expect(find.text('家庭相册'), findsNothing);

      await tester.enterText(find.byType(TextField), '订阅');
      await tester.pump();
      expect(find.text('日历订阅'), findsOneWidget);
      expect(find.text('家庭相册'), findsNothing);

      // 点「日历订阅」→ CalendarSubscribePage。
      await tester.ensureVisible(find.text('日历订阅'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('日历订阅'));
      await tester.pumpAndSettle();
      expect(find.byType(CalendarSubscribePage), findsOneWidget);
      expect(find.byKey(const Key('calendar-copy-ics')), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // 重开面板，点「专注计时」→ FocusPage。
      await openSheet(tester, state);
      await tester.ensureVisible(find.text('专注计时'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('专注计时'));
      await tester.pumpAndSettle();
      expect(find.byType(FocusPage), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // 重开面板，点「家庭相册」→ FamilyAlbumPage。
      await openSheet(tester, state);
      await tester.ensureVisible(find.text('家庭相册'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('家庭相册'));
      await tester.pumpAndSettle();
      expect(find.byType(FamilyAlbumPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
