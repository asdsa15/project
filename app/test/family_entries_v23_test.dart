// v2.3 §10.1 家庭入口验收：
//  - 家庭页聊天固定首位、协作/足迹/证件保单为主入口、订阅与其他模块进「更多」；
//  - 按成员排序、显隐、恢复默认（仅本机，隐藏不撤权）；家庭协作中心同样按人保存并兼容旧 key。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/pages/family_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/family_entry_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FamilyFakeState extends AppState {
  _FamilyFakeState({String memberId = 'mA'}) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = <String, dynamic>{'id': memberId, 'name': '我', 'role': 'member'};
  }

  @override
  Future<void> syncAll() async {}

  @override
  Future<String> loadChatDraft() async => '';
}

void _useSurface(WidgetTester tester, [Size size = const Size(400, 1500)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

double _readingOrder(WidgetTester tester,String key){
  final point=tester.getTopLeft(find.byKey(ValueKey(key)));
  return point.dy*tester.view.physicalSize.width+point.dx;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('FamilyEntryPrefs 纯逻辑', () {
    test('默认顺序 / 规范化 / 排序 / 显隐 / 恢复默认', () {
      final prefs = FamilyEntryPrefs.defaults();
      expect(prefs.familyOrder, <String>['hub', 'trips', 'certs', 'subs', 'assets']);
      expect(prefs.visibleFor(FamilyEntryScope.familyPage), prefs.familyOrder);
      expect(prefs.hubOrder, <String>['album', 'chat', 'memories', 'weekly']);

      // 规范化：丢弃未知/重复，补齐缺失。
      final normalized = FamilyEntryCatalog.normalizeOrder(
        FamilyEntryScope.familyPage,
        <String>['subs', 'bogus', 'subs', 'hub'],
      );
      expect(normalized, <String>['subs', 'hub', 'trips', 'certs', 'assets']);

      prefs.move(FamilyEntryScope.familyPage, 'certs', -1);
      expect(prefs.familyOrder.take(3), <String>['hub', 'certs', 'trips']);
      prefs.move(FamilyEntryScope.familyPage, 'certs', -5); // 越界忽略
      expect(prefs.familyOrder.take(2), <String>['hub', 'certs']);

      prefs.setHidden(FamilyEntryScope.familyPage, 'certs', true);
      expect(prefs.isHidden(FamilyEntryScope.familyPage, 'certs'), isTrue);
      expect(prefs.visibleFor(FamilyEntryScope.familyPage), isNot(contains('certs')));
      // 隐藏只影响显示，仍在完整顺序中（可在编辑面板恢复）。
      expect(prefs.familyOrder, contains('certs'));

      // 家庭协作中心聊天固定不可隐藏。
      prefs.setHidden(FamilyEntryScope.hub, 'chat', true);
      expect(prefs.isHidden(FamilyEntryScope.hub, 'chat'), isFalse);

      prefs.reset(FamilyEntryScope.familyPage);
      expect(prefs.familyOrder, <String>['hub', 'trips', 'certs', 'subs', 'assets']);
      expect(prefs.familyHidden, isEmpty);
    });

    test('按成员持久化、隔离，并兼容旧 family_hub_order_v1', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'family_hub_order_v1': <String>['weekly', 'album', 'chat', 'memories'],
      });
      // 无分人配置时回退旧 key。
      final legacy = await FamilyEntryPrefs.load('mA');
      expect(legacy.hubOrder, <String>['weekly', 'album', 'chat', 'memories']);

      legacy.move(FamilyEntryScope.familyPage, 'trips', -1);
      legacy.setHidden(FamilyEntryScope.hub, 'album', true);
      await legacy.save('mA');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(FamilyEntryPrefs.keyFor('mA')), isNotNull);
      expect(prefs.getStringList(FamilyEntryPrefs.legacyHubOrderKey)!.first, 'weekly');

      final reloaded = await FamilyEntryPrefs.load('mA');
      expect(reloaded.familyOrder.take(2), <String>['trips', 'hub']);
      expect(reloaded.isHidden(FamilyEntryScope.hub, 'album'), isTrue);

      // 另一成员不受影响（默认顺序 + 无隐藏）。
      final other = await FamilyEntryPrefs.load('mB');
      expect(other.familyOrder, <String>['hub', 'trips', 'certs', 'subs', 'assets']);
      expect(other.familyHidden, isEmpty);
      expect(other.isHidden(FamilyEntryScope.hub, 'album'), isFalse);

      // JSON 容错：坏字段回退默认。
      final broken = FamilyEntryPrefs.fromJson(<String, dynamic>{
        'family': <String, dynamic>{'order': 'subs,unknown', 'hidden': <String>['hub', 'nope']},
        'hub': 'bad',
      });
      expect(broken.familyOrder.first, 'subs');
      expect(broken.familyHidden, <String>{'hub'});
      expect(broken.hubOrder, <String>['album', 'chat', 'memories', 'weekly']);
    });
  });

  group('FamilyPage 入口布局与按人偏好', () {
    testWidgets('聊天固定首位；协作/足迹/证件保单为主入口；订阅与资产在「更多」', (tester) async {
      _useSurface(tester);
      final state = _FamilyFakeState();
      await tester.pumpWidget(MaterialApp(home: FamilyPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(_readingOrder(tester, 'family-entry-chat'), lessThan(_readingOrder(tester, 'family-entry-hub')));
      expect(_readingOrder(tester, 'family-entry-hub'), lessThan(_readingOrder(tester, 'family-entry-trips')));
      expect(_readingOrder(tester, 'family-entry-trips'), lessThan(_readingOrder(tester, 'family-entry-certs')));
      expect(find.byKey(const ValueKey('family-more-label')), findsOneWidget);
      expect(_readingOrder(tester, 'family-more-label'), lessThan(_readingOrder(tester, 'family-entry-subs')));
      expect(_readingOrder(tester, 'family-entry-subs'), lessThan(_readingOrder(tester, 'family-entry-assets')));
      // 默认展开证件保单面板，订阅列表默认不展示。
      expect(find.byKey(const ValueKey('family-panel-title')), findsOneWidget);
      expect(find.textContaining('证件保单（'), findsOneWidget);
    });

    testWidgets('排序 / 隐藏 / 恢复默认按成员保存；隐藏入口仍在编辑面板可达', (tester) async {
      _useSurface(tester);
      final state = _FamilyFakeState(memberId: 'mA');
      await tester.pumpWidget(MaterialApp(home: FamilyPage(state: state)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('family-entries-edit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-entries-sheet')), findsOneWidget);

      // 足迹上移到家庭协作之前。
      await tester.tap(find.byKey(const ValueKey('family-entry-up-trips')));
      await tester.pumpAndSettle();
      // 隐藏证件保单。
      await tester.tap(find.byKey(const ValueKey('family-entry-toggle-certs')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('family-entries-done')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(_readingOrder(tester, 'family-entry-trips'), lessThan(_readingOrder(tester, 'family-entry-hub')));
      expect(find.byKey(const ValueKey('family-entry-certs')), findsNothing);
      // 隐藏证件保单不撤权：编辑面板仍可重新开启（开关存在且为关）。
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(FamilyEntryPrefs.keyFor('mA'));
      expect(raw, isNotNull);
      expect(raw!, contains('certs'));

      // 重新进入页面：顺序与隐藏保持。
      await tester.pumpWidget(MaterialApp(home: FamilyPage(key: const ValueKey('fam-2'), state: state)));
      await tester.pumpAndSettle();
      expect(_readingOrder(tester, 'family-entry-trips'), lessThan(_readingOrder(tester, 'family-entry-hub')));
      expect(find.byKey(const ValueKey('family-entry-certs')), findsNothing);

      // 打开编辑面板恢复默认。
      await tester.tap(find.byKey(const ValueKey('family-entries-edit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-entry-toggle-certs')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('family-entries-reset')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('family-entries-done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-entry-certs')), findsOneWidget);
      expect(_readingOrder(tester, 'family-entry-hub'), lessThan(_readingOrder(tester, 'family-entry-trips')));

      // 换成另一成员：默认顺序，不受 mA 影响。
      final other = _FamilyFakeState(memberId: 'mB');
      await tester.pumpWidget(MaterialApp(home: FamilyPage(key: const ValueKey('fam-3'), state: other)));
      await tester.pumpAndSettle();
      expect(_readingOrder(tester, 'family-entry-hub'), lessThan(_readingOrder(tester, 'family-entry-trips')));
      expect(find.byKey(const ValueKey('family-entry-certs')), findsOneWidget);
    });

    testWidgets('订阅入口切换面板后，加号绑定新增订阅', (tester) async {
      _useSurface(tester);
      final state = _FamilyFakeState();
      await tester.pumpWidget(MaterialApp(home: FamilyPage(state: state)));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('family-entry-subs')));
      await tester.tap(find.byKey(const ValueKey('family-entry-subs')));
      await tester.pumpAndSettle();
      expect(find.textContaining('家庭周期订阅（'), findsOneWidget);
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('新增家庭周期订阅'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('FamilyHubPage 按人显隐与恢复默认', () {
    testWidgets('隐藏入口不丢其他入口，恢复默认可回到四项', (tester) async {
      _useSurface(tester, const Size(400, 1500));
      final state = _FamilyFakeState(memberId: 'mA');
      await tester.pumpWidget(MaterialApp(home: FamilyHubPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const ValueKey('family-hub-edit-entries')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-hub-toggle-album')), findsOneWidget);
      // 聊天固定不可隐藏。
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('family-hub-toggle-chat'))).onChanged,
        isNull,
      );
      await tester.tap(find.byKey(const ValueKey('family-hub-toggle-album')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('family-hub-order-done')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('family-hub-album-entry')), findsNothing);
      for (final key in const [
        'family-hub-chat-entry',
        'family-hub-memories-entry',
        'family-hub-weekly-entry',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget);
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(FamilyEntryPrefs.keyFor('mA'))!, contains('"album"'));

      // 另一成员默认看到全部四项。
      final other = _FamilyFakeState(memberId: 'mB');
      await tester.pumpWidget(MaterialApp(home: FamilyHubPage(key: const ValueKey('hub-b'), state: other)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-hub-album-entry')), findsOneWidget);

      // mA 恢复默认。
      await tester.pumpWidget(MaterialApp(home: FamilyHubPage(key: const ValueKey('hub-a2'), state: state)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('family-hub-edit-entries')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('family-hub-reset')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('family-hub-order-done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-hub-album-entry')), findsOneWidget);
    });
  });
}
