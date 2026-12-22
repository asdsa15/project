import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_album_page.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/services/app_state.dart';

/// v1.7 家庭相册 / 协作中心测试替身：只提供页面展示需要的本地数据，不走网络。
class _FakeFamilyState extends AppState {
  _FakeFamilyState(this._photos) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'me', 'name': '我', 'role': 'member'};
    familyMembers = [
      {'id': 'me', 'name': '我'},
      {'id': 'm2', 'name': '妈妈'},
    ];
  }

  final List<Map<String, dynamic>> _photos;

  @override
  List<Map<String, dynamic>> get familyPhotos => _photos;

  @override
  Future<void> syncAll() async {}
}

void _usePhoneSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Map<String, dynamic> _photo(
  int i, {
  String ownerId = 'me',
  String? caption,
}) {
  final taken = DateTime(2026, 1, 1).add(Duration(days: i));
  return {
    'id': 'p$i',
    'owner_id': ownerId,
    'photo_url': 'http://127.0.0.1:9/album-$i.jpg',
    'caption': caption ?? '照片$i',
    'taken_at': taken.toIso8601String(),
    'created_at': taken.toIso8601String(),
  };
}

void main() {
  testWidgets('家庭相册空态有引导和添加入口', (tester) async {
    _usePhoneSurface(tester);
    await tester.pumpWidget(
      MaterialApp(home: FamilyAlbumPage(state: _FakeFamilyState([]))),
    );
    await tester.pump();

    expect(find.text('家庭相册'), findsOneWidget);
    expect(find.text('还没有家庭照片'), findsOneWidget);
    expect(find.text('添加第一张照片'), findsOneWidget);
    expect(find.byTooltip('添加照片'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('相册网格：标题/日期/作者分层，长标题省略，大量图片懒加载且坏图有占位', (tester) async {
    _usePhoneSurface(tester);
    final photos = [
      for (int i = 1; i <= 40; i++)
        _photo(
          i,
          ownerId: i == 40 ? 'm2' : 'me',
          caption: i == 40 ? '这是一段很长很长的家庭旅行照片标题' * 6 : null,
        ),
    ];
    await tester.pumpWidget(
      MaterialApp(home: FamilyAlbumPage(state: _FakeFamilyState(photos))),
    );
    // 测试环境的 HTTP 替身会让网络图片立即失败，触发失败占位。
    for (int i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.byKey(const ValueKey('family_photo_p40')), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_p1')), findsNothing);
    expect(find.byKey(const ValueKey('family_photo_owner_p40')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('family_photo_failed_p40')),
      findsOneWidget,
    );
    expect(find.text('图片加载失败'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('家庭协作中心：相册/聊天入口不重复，分区标题清晰，空态可读', (tester) async {
    _usePhoneSurface(tester);
    final state = _FakeFamilyState([]);
    await tester.pumpWidget(MaterialApp(home: FamilyHubPage(state: state)));
    await tester.pump();

    expect(find.byKey(const ValueKey('family-hub-entries')), findsOneWidget);
    expect(find.byKey(const ValueKey('family-hub-album-entry')), findsOneWidget);
    expect(find.byKey(const ValueKey('family-hub-chat-entry')), findsOneWidget);
    expect(find.text('家人聊天'), findsOneWidget);
    expect(find.text('家庭相册'), findsOneWidget);
    expect(find.text('待办任务 · 购物清单'), findsOneWidget);
    expect(find.text('购物清单为空'), findsOneWidget);
    expect(find.byKey(const ValueKey('family-hub-section-0')), findsOneWidget);

    await tester.tap(find.text('纪念日'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('family-hub-section-2')), findsOneWidget);
    expect(find.text('家庭事件 · 纪念日与倒数日'), findsOneWidget);
    expect(find.text('暂无家庭纪念日/倒数日'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
