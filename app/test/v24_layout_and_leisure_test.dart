// LifeOS 2.4 布局、模板、目录完整性与休闲本地库回归测试。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/leisure_store.dart';
import 'package:lifeos_app/utils/external_handoff.dart';
import 'package:lifeos_app/utils/feature_directory.dart';
import 'package:lifeos_app/utils/home_template_prefs.dart';
import 'package:lifeos_app/utils/txt_reader_engine.dart';
import 'package:lifeos_app/utils/workday_override.dart';
import 'package:lifeos_app/widgets/home/home_template_headers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    HomeTemplateStore.instance.resetForTest();
  });

  group('目录完整性与新增入口', () {
    test('所有稳定 key 均已分组且有用途说明，无重复或漏登', () {
      expect(featureDirectoryIntegrityProblems(), isEmpty);
    });

    test('搜索别名可命中本地音乐、本地阅读与取字识码', () {
      expect(
        searchFeatureDirectory('听歌', kitchenEnabled: true)
            .map((e) => e.key),
        contains('music_library'),
      );
      expect(
        searchFeatureDirectory('小说', kitchenEnabled: true)
            .map((e) => e.key),
        contains('reader_library'),
      );
      expect(
        searchFeatureDirectory('截图识别', kitchenEnabled: true)
            .map((e) => e.key),
        contains('image_extract'),
      );
    });
  });

  group('HomeTemplateStore 按成员持久化、预览与回退', () {
    test('预览不落盘；应用后记录快照并可一键恢复', () async {
      final store = HomeTemplateStore.instance;
      await store.load('m1');
      expect(store.savedFor('m1'), HomeTemplate.mountains);

      store.setPreview(HomeTemplate.leisure);
      expect(store.effectiveFor('m1'), HomeTemplate.leisure);
      expect(store.savedFor('m1'), HomeTemplate.mountains);
      expect(store.hasSnapshotFor('m1'), isFalse);

      store.clearPreview();
      expect(store.effectiveFor('m1'), HomeTemplate.mountains);

      await store.apply('m1', HomeTemplate.timeline);
      expect(store.savedFor('m1'), HomeTemplate.timeline);
      expect(store.snapshotFor('m1'), HomeTemplate.mountains);
      // 其他成员不受影响
      expect(store.savedFor('m2'), HomeTemplate.mountains);

      final restored = await store.restoreSnapshot('m1');
      expect(restored, isTrue);
      expect(store.savedFor('m1'), HomeTemplate.mountains);
      expect(store.hasSnapshotFor('m1'), isFalse);
    });

    testWidgets('MistyMountainBackdrop 与 LeisureContinueCard 正常渲染不溢出', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: <Widget>[
                const MistyMountainBackdrop(
                  seedColor: Color(0xFFB8623F),
                  backgroundColor: Color(0xFFF7F6F2),
                  dark: false,
                  child: SizedBox(height: 140, width: double.infinity),
                ),
                LeisureContinueCard(
                  backgroundColor: Colors.white,
                  borderColor: Colors.black12,
                  accentColor: const Color(0xFFB8623F),
                  inkColor: Colors.black87,
                  secondaryInkColor: Colors.black54,
                  onOpenReader: () {},
                  onOpenMusic: () {},
                  onSwitchToDaily: () {},
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.byKey(const ValueKey('home_leisure_continue_card')), findsOneWidget);
      expect(find.text('还没有正在听读的内容'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('LeisureDatabase 成员隔离与持久化', () {
    test('曲目、阅读进度、书签、播放队列按成员严格隔离', () async {
      final db = LeisureDatabase.memory();
      addTearDown(db.close);

      await db.upsertItem(
        const LeisureMediaItem(
          id: 'b1',
          memberScope: 'alice',
          mediaType: 'book',
          uri: '/tmp/a.txt',
          displayName: '三体',
          updatedAt: 100,
        ),
      );
      await db.upsertItem(
        const LeisureMediaItem(
          id: 'b1',
          memberScope: 'bob',
          mediaType: 'book',
          uri: '/tmp/b.txt',
          displayName: '流浪地球',
          updatedAt: 200,
        ),
      );

      final aliceBooks = await db.listItems('alice', mediaType: 'book');
      final bobBooks = await db.listItems('bob', mediaType: 'book');
      expect(aliceBooks.single.displayName, '三体');
      expect(bobBooks.single.displayName, '流浪地球');

      await db.updateProgress(
        memberScope: 'alice',
        itemId: 'b1',
        chapterIndex: 5,
        paragraphOffset: 420,
      );
      final updatedAlice = await db.listItems('alice', mediaType: 'book');
      expect(updatedAlice.single.chapterIndex, 5);
      expect(updatedAlice.single.paragraphOffset, 420);

      await db.addBookmark(
        const LeisureBookmark(
          id: 'bm1',
          memberScope: 'alice',
          itemId: 'b1',
          chapterIndex: 5,
          paragraphOffset: 420,
          snippet: '第五章 片段',
          createdAt: 300,
        ),
      );
      expect(await db.listBookmarks('alice', 'b1'), hasLength(1));
      expect(await db.listBookmarks('bob', 'b1'), isEmpty);

      await db.replaceQueue('alice', <String>['m2', 'm1']);
      final q = await db.listQueue('alice');
      expect(q.map((e) => e.itemId).toList(), <String>['m2', 'm1']);

      await db.removeItem('alice', 'b1');
      expect(await db.listItems('alice', mediaType: 'book'), isEmpty);
      expect(await db.listItems('bob', mediaType: 'book'), hasLength(1));
    });
  });

  group('TXT 阅读引擎与自然排序', () {
    test('检测 BOM、UTF-8 与非 UTF-8 字节', () {
      expect(detectTxtEncoding(<int>[0xEF, 0xBB, 0xBF, 0x61]), ('utf-8-bom', true));
      expect(detectTxtEncoding(<int>[0x68, 0x69]), ('utf-8', true));
      expect(detectTxtEncoding(<int>[0xD6, 0xD0]), ('gbk-suggested', false));
    });

    test('识别章节索引与无章节分块回退', () {
      const novel = '序言内容\n\n第一章 开始\n你好世界\n\n第二章 旅程\n继续出发';
      final idx = buildTxtChapterIndex(novel);
      expect(idx.chapters.length, 3);
      expect(idx.chapters[0].title, '楔子 / 序');
      expect(idx.chapters[1].title, '第一章 开始');
      expect(idx.chapters[2].title, '第二章 旅程');

      final plain = '甲' * 9500;
      final chunked = buildTxtChapterIndex(plain, fallbackCharsPerChunk: 4000);
      expect(chunked.chapters.length, 3);
    });

    test('自然数字排序：第 2 集 排在 第 10 集 之前', () {
      final list = <String>['第 10 集', '第 2 集', '第 1 集'];
      list.sort(compareNaturalStrings);
      expect(list, <String>['第 1 集', '第 2 集', '第 10 集']);
    });
  });

  group('M6 调休补班覆盖与 M8 外部交接标记', () {
    test('2026-01-02 休、2026-01-04 补班，个人排班覆盖优先级最高', () {
      final d0102 = resolveWorkday(DateTime(2026, 1, 2));
      expect(d0102.isWorkday, isFalse);
      expect(d0102.source, 'holiday_override');

      final d0104 = resolveWorkday(DateTime(2026, 1, 4));
      expect(d0104.isWorkday, isTrue);
      expect(d0104.source, 'holiday_override');

      final overridden = resolveWorkday(
        DateTime(2026, 1, 4),
        personalShiftOverrides: const <String, bool>{'2026-01-04': false},
      );
      expect(overridden.isWorkday, isFalse);
      expect(overridden.source, 'personal_shift');

      final uri = buildAmapSearchUri('成都东站');
      expect(uri.scheme, 'amapuri');
      expect(uri.queryParameters['keywords'], '成都东站');
    });

    test('M8 外部交接仅标记外部打开，缺失文件安全返回提示', () async {
      expect(ExternalOpenCategory.comic.modeTag, '外部打开');
      expect(ExternalOpenCategory.video.modeTag, '外部打开');
      expect(ExternalOpenCategory.fileTransfer.modeTag, '外部打开');
      final res = await openFileExternally(
        'D:/nonexistent_lifeos_sample.mp4',
        category: ExternalOpenCategory.video,
      );
      expect(res.opened, isFalse);
      expect(res.message, contains('找不到'));
    });
  });
}
