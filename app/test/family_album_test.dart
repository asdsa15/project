import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_album_page.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/common/common.dart';
import 'package:shared_preferences/shared_preferences.dart';

// -----------------------------------------------------------------------------
// 假 AppState：只记录调用并更新内存里的 familyPhotos，不走任何网络 / 本地存储。
// -----------------------------------------------------------------------------

class _FakeAlbumState extends AppState {
  _FakeAlbumState({List<Map<String, dynamic>>? photos}) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'me', 'name': '我', 'role': 'member'};
    familyMembers = [
      {'id': 'me', 'name': '我'},
      {'id': 'm2', 'name': '妈妈'},
      {'id': 'm3', 'name': '爸爸'},
    ];
    _photos = [
      for (final p in photos ?? const <Map<String, dynamic>>[])
        Map<String, dynamic>.from(p),
    ];
  }

  late List<Map<String, dynamic>> _photos;

  @override
  List<Map<String, dynamic>> get familyPhotos => _photos;

  final List<String> uploadedBase64 = [];
  final List<String> uploadMimes = [];
  final List<Map<String, dynamic>> saved = [];
  final List<String> deleted = [];
  int deleteAttempts = 0;
  int syncCalls = 0;
  Object? uploadError;
  Object? saveError;
  Object? deleteError;
  Duration uploadDelay = Duration.zero;

  /// 直接改列表并通知（用于验证 hub 计数随 state 刷新）。
  void addPhotoAndNotify(Map<String, dynamic> photo) {
    _photos = [photo, ..._photos];
    notifyListeners();
  }

  @override
  Future<void> syncAll() async {
    syncCalls++;
  }

  @override
  Future<String> uploadFamilyPhoto(
    String base64, {
    String mime = 'image/jpeg',
  }) async {
    if (uploadDelay > Duration.zero) {
      await Future<void>.delayed(uploadDelay);
    }
    if (uploadError != null) throw uploadError!;
    uploadedBase64.add(base64);
    uploadMimes.add(mime);
    return '/api/uploads/album-${uploadedBase64.length}.jpg';
  }

  @override
  Future<void> saveFamilyPhoto({
    String? id,
    required String photoUrl,
    String? caption,
    String? takenAt,
  }) async {
    if (saveError != null) throw saveError!;
    saved.add({
      'id': id,
      'photoUrl': photoUrl,
      'caption': caption,
      'takenAt': takenAt,
    });
    final row = <String, dynamic>{
      'id': id ?? 'new-${saved.length}',
      'owner_id': 'me',
      'photo_url': photoUrl,
      'caption': caption,
      'taken_at': takenAt,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    _photos = [row, ..._photos];
    notifyListeners();
  }

  @override
  Future<void> deleteFamilyPhoto(String id) async {
    deleteAttempts++;
    if (deleteError != null) throw deleteError!;
    deleted.add(id);
    _photos = [
      for (final p in _photos)
        if (p['id']?.toString() != id) p,
    ];
    notifyListeners();
  }
}

// -----------------------------------------------------------------------------
// 夹具与工具
// -----------------------------------------------------------------------------

Map<String, dynamic> _photo({
  required String id,
  required String url,
  String? caption,
  String? takenAt,
  String? createdAt,
  String ownerId = 'me',
  String? deletedAt,
}) => {
  'id': id,
  'owner_id': ownerId,
  'photo_url': url,
  'caption': caption,
  'taken_at': takenAt,
  'created_at': createdAt ?? takenAt ?? '2026-01-01T00:00:00',
  'deleted_at': deletedAt,
};

/// p2(06-01) > p3(按 created_at 03-15) > p1(01-01)；p4 是已软删行，不应展示。
List<Map<String, dynamic>> _samplePhotos() => [
  _photo(
    id: 'p1',
    url: '/api/uploads/old.jpg',
    caption: '旧照片',
    takenAt: '2026-01-01T09:00:00',
    ownerId: 'me',
    createdAt: '2026-01-01T09:00:00',
  ),
  _photo(
    id: 'p2',
    url: '/api/uploads/new.jpg',
    caption: '海边日落',
    takenAt: '2026-06-01T10:30:00',
    ownerId: 'm2',
    createdAt: '2026-06-01T10:31:00',
  ),
  _photo(
    id: 'p3',
    url: '/api/uploads/mid.jpg',
    caption: null,
    takenAt: null,
    createdAt: '2026-03-15T08:00:00',
    ownerId: 'ghost',
  ),
  _photo(
    id: 'p4',
    url: '/api/uploads/deleted.jpg',
    caption: '已删除的照片',
    takenAt: '2026-07-01T12:00:00',
    deletedAt: '2026-07-02T00:00:00',
  ),
];

void _usePhoneSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 860);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<_FakeAlbumState> _pumpAlbum(
  WidgetTester tester, {
  List<Map<String, dynamic>>? photos,
  _FakeAlbumState? state,
  Future<PickedAlbumImage?> Function()? pickImage,
}) async {
  SharedPreferences.setMockInitialValues({});
  _usePhoneSurface(tester);
  final fake = state ?? _FakeAlbumState(photos: photos);
  await tester.pumpWidget(
    MaterialApp(
      home: FamilyAlbumPage(state: fake, pickImage: pickImage),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return fake;
}

List<String> _imageUrls(WidgetTester tester) {
  return tester.widgetList<Image>(find.byType(Image)).map((img) {
    final provider = img.image;
    if (provider is NetworkImage) return provider.url;
    if (provider is ResizeImage) {
      final inner = provider.imageProvider;
      if (inner is NetworkImage) return inner.url;
    }
    return provider.toString();
  }).toList();
}

/// SnackBar 自带 4 秒自动关闭计时器：测试结束前推进时钟，避免残留 timer。
Future<void> _flushSnackBars(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

PickedAlbumImage _smallPick(List<int> bytes) =>
    PickedAlbumImage(bytes: bytes, mime: 'image/jpeg');

void main() {
  testWidgets('空态：AppBar「家庭相册」+ 空态文案 + 添加第一张照片按钮', (tester) async {
    final fake = await _pumpAlbum(tester);

    expect(find.text('家庭相册'), findsOneWidget);
    expect(find.byType(AppEmptyState), findsOneWidget);
    expect(find.text('还没有家庭照片'), findsOneWidget);
    expect(find.text('添加第一张照片'), findsOneWidget);
    expect(find.byType(GridView), findsNothing);
    expect(find.byType(Image), findsNothing);
    expect(fake.uploadedBase64, isEmpty);
  });

  testWidgets('有照片：按拍摄时间倒序（缺省 created_at）展示网格，跳过软删行，带鉴权头', (tester) async {
    await _pumpAlbum(tester, photos: _samplePhotos());
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(AppEmptyState), findsNothing);
    expect(find.byType(GridView), findsOneWidget);
    expect(find.byType(Image), findsNWidgets(3));
    expect(_imageUrls(tester), [
      'http://127.0.0.1:9/api/uploads/new.jpg',
      'http://127.0.0.1:9/api/uploads/mid.jpg',
      'http://127.0.0.1:9/api/uploads/old.jpg',
    ]);

    // 第一张图就是最新的 p2，且带 X-API-Key。
    // 页面传了 cacheWidth 时 Flutter 会把 NetworkImage 包进 ResizeImage，
    // 因此先解包再校验底层 NetworkImage 的鉴权头。
    final rawProvider = tester.widget<Image>(find.byType(Image).first).image;
    final firstNetwork =
        (rawProvider is ResizeImage ? rawProvider.imageProvider : rawProvider)
            as NetworkImage;
    expect(firstNetwork.headers?['X-API-Key'], 'test-key');

    // 说明文字：有 caption 显示 caption，空 caption 显示占位。
    expect(find.text('海边日落'), findsOneWidget);
    expect(find.text('旧照片'), findsOneWidget);
    expect(find.text('未填写说明'), findsOneWidget);
    expect(find.text('已删除的照片'), findsNothing);

    // 2 列网格：p2 与 p3 在同一行、左右排列；p1 在下一行。
    final p2 = tester.getTopLeft(find.byKey(const ValueKey('family_photo_p2')));
    final p3 = tester.getTopLeft(find.byKey(const ValueKey('family_photo_p3')));
    final p1 = tester.getTopLeft(find.byKey(const ValueKey('family_photo_p1')));
    expect(p2.dy, p3.dy);
    expect(p3.dx, greaterThan(p2.dx));
    expect(p1.dy, greaterThan(p2.dy));
  });

  testWidgets('点击照片打开查看层：大图 + 说明 + 拍摄日期 + 上传者 + 删除按钮', (tester) async {
    await _pumpAlbum(tester, photos: _samplePhotos());
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byKey(const ValueKey('family_photo_p2')));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    // 网格里的 3 张 + 查看层里的大图 1 张。
    expect(find.byType(Image), findsNWidgets(4));
    expect(find.text('海边日落'), findsNWidgets(2));
    expect(find.text('拍摄于 2026年6月1日 10:30'), findsOneWidget);
    expect(find.text('由 妈妈 分享'), findsOneWidget);
    expect(find.text('删除照片'), findsOneWidget);

    // 关闭查看层。
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(find.byType(Image), findsNWidgets(3));
  });

  testWidgets('查看层：无说明 / 无拍摄日期 / 上传者缺失时显示占位且不崩', (tester) async {
    await _pumpAlbum(tester, photos: _samplePhotos());
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byKey(const ValueKey('family_photo_p3')));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.text('这张照片没有填写说明'), findsOneWidget);
    expect(find.textContaining('拍摄于'), findsNothing);
    expect(find.textContaining('分享'), findsNothing);
    expect(find.text('删除照片'), findsOneWidget);
  });

  testWidgets('删除：确认后调用 deleteFamilyPhoto，关闭查看层并提示已删除', (tester) async {
    final fake = await _pumpAlbum(tester, photos: _samplePhotos());
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byKey(const ValueKey('family_photo_p2')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除照片'));
    await tester.pumpAndSettle();

    // 二次确认。
    expect(find.text('删除这张照片？'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(fake.deleted, ['p2']);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('已删除照片'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_p2')), findsNothing);
    expect(find.byKey(const ValueKey('family_photo_p1')), findsOneWidget);
    expect(find.byType(Image), findsNWidgets(2));

    await _flushSnackBars(tester);
    expect(find.text('已删除照片'), findsNothing);
  });

  testWidgets('删除：取消二次确认不调用接口，查看层保留', (tester) async {
    final fake = await _pumpAlbum(tester, photos: _samplePhotos());
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byKey(const ValueKey('family_photo_p1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除照片'));
    await tester.pumpAndSettle();
    expect(find.text('删除这张照片？'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(fake.deleteAttempts, 0);
    expect(fake.deleted, isEmpty);
    expect(find.text('删除这张照片？'), findsNothing);
    expect(find.text('删除照片'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_p1')), findsOneWidget);
  });

  testWidgets('删除失败：查看层保留并提示失败原因；重试成功后关闭', (tester) async {
    final fake = await _pumpAlbum(tester, photos: _samplePhotos());
    await tester.pump(const Duration(milliseconds: 100));
    fake.deleteError = Exception('服务器开小差');

    await tester.tap(find.byKey(const ValueKey('family_photo_p1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除照片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(fake.deleteAttempts, 1);
    expect(fake.deleted, isEmpty);
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.textContaining('删除失败'), findsOneWidget);
    expect(find.textContaining('服务器开小差'), findsOneWidget);
    expect(find.text('删除照片'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_p1')), findsOneWidget);

    // 重试：成功后查看层关闭、SnackBar 提示。
    fake.deleteError = null;
    await tester.tap(find.text('删除照片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(fake.deleteAttempts, 2);
    expect(fake.deleted, ['p1']);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('已删除照片'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_p1')), findsNothing);

    await _flushSnackBars(tester);
  });

  testWidgets('上传成功：空态按钮 → 填写说明 → 上传并保存 → 新照片上屏 + SnackBar', (tester) async {
    final bytes = List<int>.generate(64, (i) => i);
    var pickCalls = 0;
    final fake = await _pumpAlbum(
      tester,
      pickImage: () async {
        pickCalls++;
        return _smallPick(bytes);
      },
    );

    await tester.tap(find.text('添加第一张照片'));
    await tester.pumpAndSettle();
    expect(pickCalls, 1);
    expect(find.text('照片说明'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '周末野餐');
    await tester.tap(find.text('上传'));
    await tester.pumpAndSettle();

    expect(fake.uploadedBase64, [base64Encode(bytes)]);
    expect(fake.uploadMimes, ['image/jpeg']);
    expect(fake.saved, hasLength(1));
    final saved = fake.saved.single;
    expect(saved['photoUrl'], '/api/uploads/album-1.jpg');
    expect(saved['caption'], '周末野餐');
    expect(saved['id'], isNull); // 新增不传 id，由 AppState 生成
    expect(saved['takenAt'], isA<String>());
    expect(DateTime.tryParse(saved['takenAt'] as String), isNotNull);

    expect(find.text('已添加照片'), findsOneWidget);
    expect(find.text('还没有家庭照片'), findsNothing);
    expect(find.text('周末野餐'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_new-1')), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);

    await _flushSnackBars(tester);
  });

  testWidgets('上传：AppBar 入口、说明留空存 null；取消说明对话框不上传', (tester) async {
    final fake = await _pumpAlbum(
      tester,
      pickImage: () async => _smallPick([1, 2, 3, 4]),
    );

    // AppBar 的「添加照片」按钮。
    await tester.tap(find.byTooltip('添加照片'));
    await tester.pumpAndSettle();
    expect(find.text('照片说明'), findsOneWidget);
    await tester.tap(find.text('上传'));
    await tester.pumpAndSettle();

    expect(fake.uploadedBase64, [
      base64Encode([1, 2, 3, 4]),
    ]);
    expect(fake.saved, hasLength(1));
    expect(fake.saved.single['caption'], isNull);
    expect(find.text('已添加照片'), findsOneWidget);
    await _flushSnackBars(tester);

    // 再次添加但取消：不产生新的上传 / 保存。
    await tester.tap(find.byTooltip('添加照片'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '不要这张');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(find.text('照片说明'), findsNothing);
    expect(fake.uploadedBase64, hasLength(1));
    expect(fake.saved, hasLength(1));
    expect(fake.saved.single['caption'], isNull);
  });

  testWidgets('选图取消：不弹说明框、不上传', (tester) async {
    var pickCalls = 0;
    final fake = await _pumpAlbum(
      tester,
      pickImage: () async {
        pickCalls++;
        return null;
      },
    );

    await tester.tap(find.text('添加第一张照片'));
    await tester.pumpAndSettle();

    expect(pickCalls, 1);
    expect(find.text('照片说明'), findsNothing);
    expect(fake.uploadedBase64, isEmpty);
    expect(fake.saved, isEmpty);
    expect(find.text('还没有家庭照片'), findsOneWidget);
  });

  testWidgets('上传超过 5MB：提示图片过大，不弹说明框、不调用上传', (tester) async {
    final tooBig = List<int>.filled(5 * 1024 * 1024 + 1, 7);
    final fake = await _pumpAlbum(
      tester,
      pickImage: () async => _smallPick(tooBig),
    );

    await tester.tap(find.text('添加第一张照片'));
    await tester.pumpAndSettle();

    expect(find.text('图片过大请换一张'), findsOneWidget);
    expect(find.text('照片说明'), findsNothing);
    expect(fake.uploadedBase64, isEmpty);
    expect(fake.saved, isEmpty);
    expect(fake.uploadMimes, isEmpty);
    expect(find.text('还没有家庭照片'), findsOneWidget);

    await _flushSnackBars(tester);
  });

  testWidgets('上传中：显示进度、禁用添加入口；完成后恢复并提示成功', (tester) async {
    final fake = _FakeAlbumState()
      ..uploadDelay = const Duration(milliseconds: 300);
    await _pumpAlbum(
      tester,
      state: fake,
      pickImage: () async => _smallPick([9, 8, 7]),
    );

    await tester.tap(find.text('添加第一张照片'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '进行中');
    await tester.tap(find.text('上传'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 上传尚未完成：进度指示可见、添加入口被禁用/替换。
    expect(fake.uploadedBase64, isEmpty);
    expect(fake.saved, isEmpty);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byTooltip('添加照片'), findsNothing);
    final emptyButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '添加第一张照片'),
    );
    expect(emptyButton.onPressed, isNull);

    // 上传完成：进度消失、入口恢复、照片上屏。
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(fake.uploadedBase64, [
      base64Encode([9, 8, 7]),
    ]);
    expect(fake.saved, hasLength(1));
    expect(fake.saved.single['caption'], '进行中');
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byTooltip('添加照片'), findsOneWidget);
    expect(find.text('已添加照片'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_new-1')), findsOneWidget);

    await _flushSnackBars(tester);
  });

  testWidgets('上传失败：提示原因、恢复按钮，可再次上传成功', (tester) async {
    final fake = _FakeAlbumState()..uploadError = Exception('网络不可用');
    await _pumpAlbum(
      tester,
      state: fake,
      pickImage: () async => _smallPick([5, 6]),
    );

    await tester.tap(find.text('添加第一张照片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上传'));
    await tester.pumpAndSettle();

    expect(find.textContaining('上传失败'), findsOneWidget);
    expect(find.textContaining('网络不可用'), findsOneWidget);
    expect(fake.uploadedBase64, isEmpty);
    expect(fake.saved, isEmpty);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byTooltip('添加照片'), findsOneWidget);
    expect(find.text('还没有家庭照片'), findsOneWidget);
    await _flushSnackBars(tester);

    // 重试。
    fake.uploadError = null;
    await tester.tap(find.byTooltip('添加照片'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '重试成功');
    await tester.tap(find.text('上传'));
    await tester.pumpAndSettle();

    expect(fake.uploadedBase64, [
      base64Encode([5, 6]),
    ]);
    expect(fake.saved, hasLength(1));
    expect(fake.saved.single['caption'], '重试成功');
    expect(find.text('已添加照片'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_new-1')), findsOneWidget);

    await _flushSnackBars(tester);
  });

  testWidgets('保存失败：提示上传失败、不残留 loading，再次尝试可成功', (tester) async {
    final fake = _FakeAlbumState()..saveError = Exception('保存失败');
    await _pumpAlbum(
      tester,
      state: fake,
      pickImage: () async => _smallPick([4, 4, 4]),
    );

    await tester.tap(find.text('添加第一张照片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上传'));
    await tester.pumpAndSettle();

    expect(fake.uploadedBase64, hasLength(1));
    expect(fake.saved, isEmpty);
    expect(find.textContaining('上传失败'), findsOneWidget);
    expect(find.textContaining('保存失败'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byTooltip('添加照片'), findsOneWidget);
    expect(find.text('还没有家庭照片'), findsOneWidget);
    await _flushSnackBars(tester);

    fake.saveError = null;
    await tester.tap(find.byTooltip('添加照片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上传'));
    await tester.pumpAndSettle();

    expect(fake.saved, hasLength(1));
    expect(find.text('已添加照片'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_new-1')), findsOneWidget);

    await _flushSnackBars(tester);
  });

  testWidgets('家庭页入口卡：显示「家庭相册」与照片数量，随 state 刷新，点击进入相册页', (tester) async {
    SharedPreferences.setMockInitialValues({});
    _usePhoneSurface(tester);
    final fake = _FakeAlbumState(
      photos: [
        _photo(
          id: 'h1',
          url: '/api/uploads/h1.jpg',
          caption: '入口一',
          takenAt: '2026-05-01T10:00:00',
        ),
        _photo(
          id: 'h2',
          url: '/api/uploads/h2.jpg',
          caption: '入口二',
          takenAt: '2026-04-01T10:00:00',
        ),
      ],
    );
    await tester.pumpWidget(MaterialApp(home: FamilyHubPage(state: fake)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(AppCard), findsWidgets);
    expect(find.text('家庭相册'), findsOneWidget);
    expect(find.text('共享照片 · 2 张'), findsOneWidget);
    // 原有 4 段 tab 仍然存在。
    expect(find.text('购物'), findsOneWidget);
    expect(find.text('家务'), findsOneWidget);
    expect(find.text('纪念日'), findsOneWidget);
    expect(find.text('用药'), findsOneWidget);

    // state 变化后计数自动刷新。
    fake.addPhotoAndNotify(
      _photo(
        id: 'h3',
        url: '/api/uploads/h3.jpg',
        caption: '入口三',
        takenAt: '2026-06-01T10:00:00',
      ),
    );
    await tester.pump();
    expect(find.text('共享照片 · 3 张'), findsOneWidget);
    expect(find.text('共享照片 · 2 张'), findsNothing);

    // 点击入口卡 → 进入家庭相册页。
    await tester.tap(find.text('家庭相册'));
    await tester.pumpAndSettle();

    expect(find.byType(FamilyAlbumPage), findsOneWidget);
    expect(find.widgetWithText(AppBar, '家庭相册'), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_h1')), findsOneWidget);
    expect(find.byKey(const ValueKey('family_photo_h3')), findsOneWidget);
    // 旧路由已不可见。
    expect(find.text('共享照片 · 3 张'), findsNothing);
    expect(find.text('购物'), findsNothing);
  });

  testWidgets('家庭页入口卡：相册为空时显示 0 张，点击进入空态相册', (tester) async {
    SharedPreferences.setMockInitialValues({});
    _usePhoneSurface(tester);
    final fake = _FakeAlbumState();

    await tester.pumpWidget(MaterialApp(home: FamilyHubPage(state: fake)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('家庭相册'), findsOneWidget);
    expect(find.text('共享照片 · 0 张'), findsOneWidget);

    await tester.tap(find.text('家庭相册'));
    await tester.pumpAndSettle();

    expect(find.byType(FamilyAlbumPage), findsOneWidget);
    expect(find.text('还没有家庭照片'), findsOneWidget);
    expect(find.text('添加第一张照片'), findsOneWidget);
  });
}
