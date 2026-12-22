// 公共设计系统组件测试：tokens + AppCard / AppSectionTitle / AppEmptyState /
// AppSummaryStrip / AppAsyncView（含 compact 空态在 360dp、1.0 字号下的高度约束）。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/theme/tokens.dart';
import 'package:lifeos_app/widgets/common/common.dart';

Widget _wrap(Widget child, {ThemeData? theme, double textScale = 1.0}) {
  return MaterialApp(
    theme: theme ??
        ThemeData(useMaterial3: true, colorSchemeSeed: kSeedColors.first),
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: Scaffold(body: child),
      ),
    ),
  );
}

void main() {
  test('tokens：五色种子、圆角/间距与语义常量', () {
    expect(kSeedColors, hasLength(5));
    expect(kSeedColors.toSet(), hasLength(5));
    expect(kSeedKeys, ['blue', 'indigo', 'amber', 'rose', 'slate']);
    // DS 2.0：首项默认改为暖陶土（key 仍为 'blue' 以兼容既有持久化），其余低饱和。
    expect(kThemeSeedColors['blue'], const Color(0xFFB8623F));
    expect(kThemeSeedColors['indigo'], const Color(0xFF6E7F9B));
    expect(kThemeSeedColors['amber'], const Color(0xFFC2924F));
    expect(kThemeSeedColors['rose'], const Color(0xFFB8737A));
    expect(kThemeSeedColors['slate'], const Color(0xFF5E6876));
    expect(kSeedColorOf('rose'), const Color(0xFFB8737A));
    expect(kSeedColorOf('unknown'), kSeedColors.first);
    expect(kSeedColorOf(null), kSeedColors.first);

    expect(kRadiusCard, 20);
    expect(kRadiusControl, 14);
    expect(kGapPage, 12);
    expect(kGapCard, 12);
    expect(kGapItem, 8);
    expect(kDanger, const Color(0xFFC25B52));
    expect(kWarning, kCoral);
    expect(kSuccess, kSage);

    final light = ColorScheme.fromSeed(
      seedColor: kSeedColors.first,
      brightness: Brightness.light,
    );
    final dark = ColorScheme.fromSeed(
      seedColor: kSeedColors.first,
      brightness: Brightness.dark,
    );
    // DS 2.0：浅色取消 1px 描边（transparent），深色仅保留 white 0.06 高光边。
    expect(kCardBorder(light), Colors.transparent);
    expect(kCardBorder(dark), Colors.white.withValues(alpha: 0.06));
  });

  testWidgets('AppCard：默认内边距/外边距与覆盖项、圆角描边、点击回调', (tester) async {
    var taps = 0;
    await tester.pumpWidget(_wrap(
      AppCard(onTap: () => taps++, child: const Text('卡片内容')),
    ));

    expect(find.text('卡片内容'), findsOneWidget);
    final card = tester.widget<Card>(find.byType(Card));
    final cs = Theme.of(tester.element(find.byType(AppCard))).colorScheme;
    // DS2.0：外边距移到带漫射阴影的外壳 Container 上，Card 自身零边距。
    final shell = tester.widget<Container>(
      find.descendant(of: find.byType(AppCard), matching: find.byType(Container)).first,
    );
    expect(shell.margin, const EdgeInsets.only(bottom: kGapCard));
    expect(shell.decoration, isA<BoxDecoration>());
    expect((shell.decoration! as BoxDecoration).boxShadow, kCardShadowOf(cs));
    expect(card.elevation, 0);
    final shape = card.shape! as RoundedRectangleBorder;
    expect(shape.borderRadius, BorderRadius.circular(kRadiusCard));
    expect(shape.side.color, kCardBorder(cs));

    final paddingFinder = find.byWidgetPredicate(
      (w) => w is Padding && w.padding == const EdgeInsets.all(kPadCard),
    );
    expect(
      find.descendant(of: find.byType(AppCard), matching: paddingFinder),
      findsOneWidget,
    );

    await tester.tap(find.text('卡片内容'));
    await tester.pump();
    expect(taps, 1);

    // 覆盖 padding / margin / color。
    await tester.pumpWidget(_wrap(
      AppCard(
        padding: const EdgeInsets.all(20),
        margin: const EdgeInsets.all(4),
        color: const Color(0xFFFFF7ED),
        child: const Text('自定义卡片'),
      ),
    ));
    final custom = tester.widget<Card>(find.byType(Card));
    final customShell = tester.widget<Container>(
      find.descendant(of: find.byType(AppCard), matching: find.byType(Container)).first,
    );
    expect(customShell.margin, const EdgeInsets.all(4));
    expect(custom.color, const Color(0xFFFFF7ED));
    expect(
      find.byWidgetPredicate(
        (w) => w is Padding && w.padding == const EdgeInsets.all(20),
      ),
      findsOneWidget,
    );
  });

  testWidgets('AppSectionTitle：标题 14/w600 + 可选右侧动作', (tester) async {
    var taps = 0;
    await tester.pumpWidget(_wrap(
      Column(
        children: [
          AppSectionTitle(
            '今日重点',
            trailing: TextButton(
              onPressed: () => taps++,
              child: const Text('全部'),
            ),
          ),
          const AppSectionTitle('没有动作的分组'),
        ],
      ),
    ));

    expect(find.text('今日重点'), findsOneWidget);
    final title = tester.widget<Text>(find.text('今日重点'));
    expect(title.style?.fontSize, 14);
    expect(title.style?.fontWeight, FontWeight.w600);

    expect(find.text('全部'), findsOneWidget);
    await tester.tap(find.text('全部'));
    await tester.pump();
    expect(taps, 1);

    expect(find.text('没有动作的分组'), findsOneWidget);
    expect(find.byType(TextButton), findsOneWidget);
  });

  testWidgets('AppEmptyState：常规态图标/标题/说明/主按钮可点', (tester) async {
    var taps = 0;
    await tester.pumpWidget(_wrap(
      AppEmptyState(
        icon: Icons.inbox_outlined,
        title: '还没有内容',
        message: '添加第一条记录后，这里会显示摘要',
        actionLabel: '添加',
        onAction: () => taps++,
      ),
    ));

    expect(find.byIcon(Icons.inbox_outlined), findsOneWidget);
    expect(find.text('还没有内容'), findsOneWidget);
    expect(find.text('添加第一条记录后，这里会显示摘要'), findsOneWidget);
    final button = find.widgetWithText(FilledButton, '添加');
    expect(button, findsOneWidget);

    await tester.tap(button);
    await tester.pump();
    expect(taps, 1);

    // 不传 message / actionLabel 时不渲染说明与按钮。
    await tester.pumpWidget(_wrap(
      const AppEmptyState(icon: Icons.inbox_outlined, title: '空空如也'),
    ));
    expect(find.text('空空如也'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('AppEmptyState(compact)：360dp/1.0 字号单行且总高 ≤ 90dp', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var taps = 0;
    await tester.pumpWidget(_wrap(
      Padding(
        padding: const EdgeInsets.all(kGapPage),
        child: AppEmptyState(
          compact: true,
          icon: Icons.event_available_outlined,
          title: '今天没有到期的重点',
          actionLabel: '添加待办',
          onAction: () => taps++,
        ),
      ),
    ));

    expect(tester.takeException(), isNull);
    final size = tester.getSize(find.byType(AppEmptyState));
    expect(size.width, 360 - kGapPage * 2);
    expect(size.height, lessThanOrEqualTo(90));
    // ignore: avoid_print
    print('COMMON_TEST compact empty height @360dp/1.0 = ${size.height}dp');

    // 单行：图标、标题、按钮纵向中心对齐（按钮垂直居中于行内）。
    final iconRect = tester.getRect(find.byIcon(Icons.event_available_outlined));
    final titleRect = tester.getRect(find.text('今天没有到期的重点'));
    final buttonRect = tester.getRect(find.byType(FilledButton));
    expect(iconRect.center.dy, closeTo(buttonRect.center.dy, 1.0));
    expect(titleRect.center.dy, closeTo(buttonRect.center.dy, 1.0));
    // 图标在标题左侧，标题在按钮左侧。
    expect(iconRect.right, lessThanOrEqualTo(titleRect.left));
    expect(titleRect.right, lessThanOrEqualTo(buttonRect.left));

    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    expect(taps, 1);

    // 带可选 message 时仍保持在 90dp 以内。
    await tester.pumpWidget(_wrap(
      Padding(
        padding: const EdgeInsets.all(kGapPage),
        child: AppEmptyState(
          compact: true,
          icon: Icons.cloud_off_outlined,
          title: '今天没有到期的重点',
          message: '离线也能查看已缓存的数据',
          actionLabel: '添加待办',
          onAction: () {},
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    final withMessage = tester.getSize(find.byType(AppEmptyState));
    expect(withMessage.height, lessThanOrEqualTo(90));
    // ignore: avoid_print
    print('COMMON_TEST compact empty(+message) height = ${withMessage.height}dp');
  });

  testWidgets('AppEmptyState(compact)：1.5 字号不溢出（无 message 时仍 ≤ 90dp）', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_wrap(
      Padding(
        padding: const EdgeInsets.all(kGapPage),
        child: AppEmptyState(
          compact: true,
          icon: Icons.event_available_outlined,
          title: '今天没有到期的重点',
          message: '离线也能查看已缓存的数据',
          actionLabel: '添加待办',
          onAction: () {},
        ),
      ),
      textScale: 1.5,
    ));
    // 1.5 字号下允许标题/说明换行增高，只要求不溢出。
    expect(tester.takeException(), isNull);
    expect(find.byType(FilledButton), findsOneWidget);
    final withMessage = tester.getSize(find.byType(AppEmptyState));
    // ignore: avoid_print
    print('COMMON_TEST compact empty(+message) height @1.5 = ${withMessage.height}dp');

    // 不带说明时 1.5 字号仍保持在 90dp 以内。
    await tester.pumpWidget(_wrap(
      Padding(
        padding: const EdgeInsets.all(kGapPage),
        child: AppEmptyState(
          compact: true,
          icon: Icons.event_available_outlined,
          title: '今天没有到期的重点',
          actionLabel: '添加待办',
          onAction: () {},
        ),
      ),
      textScale: 1.5,
    ));
    expect(tester.takeException(), isNull);
    final withoutMessage = tester.getSize(find.byType(AppEmptyState));
    expect(withoutMessage.height, lessThanOrEqualTo(90));
    // ignore: avoid_print
    print('COMMON_TEST compact empty(no message) height @1.5 = ${withoutMessage.height}dp');
  });

  testWidgets('AppSummaryStrip：等分、0 值弱化、非零主色、点击与语义', (tester) async {
    final semantics = tester.ensureSemantics();
    var itemTap = 0;
    var fallbackTap = 0;
    await tester.pumpWidget(_wrap(
      SizedBox(
        width: 336,
        child: AppSummaryStrip(
          onTap: () => fallbackTap++,
          items: [
            AppSummaryItem(
              icon: Icons.check_circle_outline,
              value: '3',
              label: '待办',
              onTap: () => itemTap++,
            ),
            const AppSummaryItem(
              icon: Icons.timer_outlined,
              value: '0',
              label: '到期',
              zero: true,
            ),
          ],
        ),
      ),
    ));

    expect(find.text('3'), findsOneWidget);
    expect(find.text('待办'), findsOneWidget);
    expect(find.text('0'), findsOneWidget);
    expect(find.text('到期'), findsOneWidget);

    final cs = Theme.of(tester.element(find.byType(AppSummaryStrip))).colorScheme;
    expect(tester.widget<Text>(find.text('3')).style?.color, cs.primary);
    expect(
      tester.widget<Icon>(find.byIcon(Icons.check_circle_outline)).color,
      cs.primary,
    );
    expect(tester.widget<Text>(find.text('0')).style?.color, cs.onSurfaceVariant);
    expect(
      tester.widget<Icon>(find.byIcon(Icons.timer_outlined)).color,
      cs.onSurfaceVariant,
    );

    // 每项一个 Expanded，横向等分。
    expect(
      find.descendant(
        of: find.byType(AppSummaryStrip),
        matching: find.byType(Expanded),
      ),
      findsNWidgets(2),
    );
    // 语义：标签 + 数值，如「待办 3」。
    expect(find.bySemanticsLabel('待办 3'), findsOneWidget);
    expect(find.bySemanticsLabel('到期 0'), findsOneWidget);

    // 单项 onTap 优先；0 值项虽弱化仍可点并回退到整条 onTap。
    await tester.tap(find.text('3'));
    await tester.pump();
    expect(itemTap, 1);
    expect(fallbackTap, 0);

    await tester.tap(find.text('0'));
    await tester.pump();
    expect(itemTap, 1);
    expect(fallbackTap, 1);

    // 空 items 不占位。
    await tester.pumpWidget(_wrap(const AppSummaryStrip(items: [])));
    expect(find.byType(InkWell), findsNothing);
    semantics.dispose();
  });

  testWidgets('AppSummaryStrip：4 项在 360dp / 1.5 字号下不溢出', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_wrap(
      Padding(
        padding: const EdgeInsets.all(kGapPage),
        child: const AppSummaryStrip(
          items: [
            AppSummaryItem(icon: Icons.check_circle_outline, value: '12', label: '待办'),
            AppSummaryItem(
              icon: Icons.timer_outlined,
              value: '0',
              label: '到期',
              zero: true,
            ),
            AppSummaryItem(
              icon: Icons.warning_amber_outlined,
              value: '2',
              label: '逾期',
              zero: false,
            ),
            AppSummaryItem(icon: Icons.task_alt, value: '8', label: '完成率'),
          ],
        ),
      ),
      textScale: 1.5,
    ));
    expect(tester.takeException(), isNull);
    expect(find.text('待办'), findsOneWidget);
    expect(find.text('完成率'), findsOneWidget);
  });

  testWidgets('AppAsyncView：加载/错误重试/空/正常四态', (tester) async {
    final semantics = tester.ensureSemantics();
    var retries = 0;
    Widget build({
      bool loading = false,
      String? error,
      bool isEmpty = false,
      bool offline = false,
      DateTime? lastSyncedAt,
    }) {
      return _wrap(
        SizedBox(
          width: 360,
          child: AppAsyncView(
            loading: loading,
            error: error,
            isEmpty: isEmpty,
            onRetry: () => retries++,
            offline: offline,
            lastSyncedAt: lastSyncedAt,
            emptyBuilder: (context) => const AppEmptyState(
              icon: Icons.inbox_outlined,
              title: '暂无数据',
            ),
            child: const Text('真实内容'),
          ),
        ),
      );
    }

    // loading：骨架占位（语义「加载中」），不显示 child/空态/错误。
    await tester.pumpWidget(build(loading: true, isEmpty: true, error: '忽略'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(find.text('真实内容'), findsNothing);
    expect(find.text('暂无数据'), findsNothing);
    expect(find.text('重试'), findsNothing);
    expect(find.bySemanticsLabel('加载中'), findsOneWidget);

    // error：错误文案 + 主标题 + 重试按钮触发 onRetry。
    await tester.pumpWidget(build(error: '网络开小差了'));
    expect(find.text('加载失败'), findsOneWidget);
    expect(find.text('网络开小差了'), findsOneWidget);
    expect(find.text('真实内容'), findsNothing);
    expect(find.text('暂无数据'), findsNothing);
    final retry = find.widgetWithText(FilledButton, '重试');
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pump();
    expect(retries, 1);

    // empty：走 emptyBuilder。
    await tester.pumpWidget(build(isEmpty: true));
    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.text('真实内容'), findsNothing);
    expect(find.text('重试'), findsNothing);

    // 正常：显示 child。
    await tester.pumpWidget(build());
    expect(find.text('真实内容'), findsOneWidget);
    expect(find.text('暂无数据'), findsNothing);
    expect(find.text('重试'), findsNothing);
    semantics.dispose();
  });

  testWidgets('AppAsyncView：offline + lastSyncedAt 顶部提示条，不改变内容', (tester) async {
    Widget build({required bool offline, DateTime? lastSyncedAt}) {
      return _wrap(
        SizedBox(
          width: 360,
          child: AppAsyncView(
            loading: false,
            error: null,
            isEmpty: false,
            offline: offline,
            lastSyncedAt: lastSyncedAt,
            emptyBuilder: (context) => const Text('空'),
            child: const Text('缓存内容'),
          ),
        ),
      );
    }

    final synced = DateTime(2026, 1, 2, 9, 5);
    await tester.pumpWidget(build(offline: true, lastSyncedAt: synced));
    expect(find.text('缓存内容'), findsOneWidget);
    expect(find.text('离线 · 上次同步 09:05'), findsOneWidget);
    expect(find.text('加载失败'), findsNothing);

    // offline 但无 lastSyncedAt：不显示提示条。
    await tester.pumpWidget(build(offline: true));
    expect(find.text('缓存内容'), findsOneWidget);
    expect(find.textContaining('离线'), findsNothing);

    // 在线：即使有 lastSyncedAt 也不显示提示条。
    await tester.pumpWidget(build(offline: false, lastSyncedAt: synced));
    expect(find.textContaining('离线'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('AppAsyncView：四态在 360dp / 1.5 字号下不溢出', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Widget build({bool loading = false, String? error, bool isEmpty = false}) {
      return _wrap(
        SizedBox(
          width: 360,
          child: AppAsyncView(
            loading: loading,
            error: error,
            isEmpty: isEmpty,
            offline: true,
            lastSyncedAt: DateTime(2026, 1, 2, 9, 5),
            onRetry: () {},
            emptyBuilder: (context) => const AppEmptyState(
              icon: Icons.inbox_outlined,
              title: '暂无数据',
              message: '这里还没有任何记录',
              actionLabel: '去添加',
              onAction: null,
            ),
            child: const Text('真实内容'),
          ),
        ),
      );
    }

    await tester.pumpWidget(build(loading: true));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(build(error: '网络连接失败，请检查网络后重试，已缓存的数据仍可离线查看'));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(build(isEmpty: true));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(build());
    expect(tester.takeException(), isNull);
    expect(find.text('真实内容'), findsOneWidget);
    expect(find.text('离线 · 上次同步 09:05'), findsOneWidget);
  }, skip: false);
}
