import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/music_background_service.dart';
import 'package:lifeos_app/utils/duplicate_fingerprint.dart';
import 'package:lifeos_app/widgets/leisure/synced_lyrics_view.dart';

void main() {
  group('v2.5.15 SyncedLyricsView 手动滚动防拉回与回位', () {
    testWidgets('用户手动拖动歌词后推进播放进度，scroll offset 不被程序拉回，点按钮后恢复跟随',
        (tester) async {
      final lines = List<LrcLine>.generate(
        40,
        (i) => LrcLine(
          Duration(seconds: i * 4),
          i % 5 == 0
              ? '第 ${i + 1} 句这是一段故意拉长的多行折行歌词用于验证真实行高定位不产生漂移效果'
              : '第 ${i + 1} 句同步歌词内容测试',
        ),
      );
      final controller = ScrollController();
      addTearDown(controller.dispose);

      Duration currentPos = const Duration(seconds: 2);
      late StateSetter updateHost;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 320,
              child: StatefulBuilder(
                builder: (_, setState) {
                  updateHost = setState;
                  return SyncedLyricsView(
                    lines: lines,
                    position: currentPos,
                    isDarkBackground: true,
                    controller: controller,
                    autoResumeDelay: null,
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 模拟用户手指向上滑动查看后面的歌词
      await tester.drag(
        find.byKey(const ValueKey('synced_lyrics_scroll')),
        const Offset(0, -320),
      );
      await tester.pumpAndSettle();

      final offsetAfterDrag = controller.offset;
      expect(offsetAfterDrag, greaterThan(100));
      expect(find.byKey(const ValueKey('lyrics_resume_follow_btn')), findsOneWidget);

      // 连续推进 3 句歌词进度，断言 scroll offset 不被程序拉回
      for (final sec in const [6, 10, 14]) {
        updateHost(() => currentPos = Duration(seconds: sec));
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          controller.offset,
          closeTo(offsetAfterDrag, 0.5),
          reason: '手动拖动暂停跟随后，推进到 ${sec}s 不应被拉回',
        );
      }

      // 点击「回到当前歌词」按钮，恢复自动跟随并滚回当前行
      await tester.tap(find.byKey(const ValueKey('lyrics_resume_follow_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('lyrics_resume_follow_btn')), findsNothing);
      expect(controller.offset, lessThan(offsetAfterDrag));
    });
  });

  group('v2.5.15 疑似重复内容指纹跨端一致性', () {
    test('不依赖交易 ID，且同金额不同时间产生不同指纹（不误杀）', () {
      final fp1 = duplicateContentFingerprintOfTx(<String, dynamic>{
        'id': 'local-id-1',
        'owner_id': 'u1',
        'type': 'expense',
        'amount': 25.0,
        'occurred_at': '2026-12-25T08:03:00.000Z',
        'counterparty': '瑞幸咖啡',
      });
      final fp1AfterResync = duplicateContentFingerprintOfTx(<String, dynamic>{
        'id': 'server-id-999',
        'owner_id': 'u1',
        'type': 'expense',
        'amount': 25,
        'occurred_at': '2026-12-25T16:03:20+08:00',
        'note': '  瑞幸咖啡  ',
      });
      final fpOtherTime = duplicateContentFingerprintOfTx(<String, dynamic>{
        'id': 'server-id-1000',
        'owner_id': 'u1',
        'type': 'expense',
        'amount': 25.0,
        'occurred_at': '2026-12-25T14:04:00.000Z',
        'counterparty': '瑞幸咖啡',
      });

      expect(fp1, equals(fp1AfterResync));
      expect(fp1, isNot(equals(fpOtherTime)));

      final group = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'a',
          'owner_id': 'u1',
          'type': 'expense',
          'amount': 25.0,
          'occurred_at': '2026-12-25T08:00:00.000Z',
          'counterparty': '瑞幸咖啡',
        },
        <String, dynamic>{
          'id': 'b',
          'owner_id': 'u1',
          'type': 'expense',
          'amount': 25.0,
          'occurred_at': '2026-12-25T08:03:00.000Z',
          'counterparty': '瑞幸咖啡',
        },
      ];
      expect(isDuplicateGroupIgnored(group, <String>{fp1}), isTrue);
      expect(isDuplicateGroupIgnored(group, <String>{fpOtherTime}), isFalse);
    });
  });

  group('v2.5.15 音乐背景配置与内置清单解析', () {
    test('MusicBackgroundConfig JSON 往返与 MANIFEST 解析', () {
      const cfg = MusicBackgroundConfig(
        mode: MusicBackgroundMode.custom,
        customUrl: '/api/uploads/bg-1.jpg',
        customTone: MusicBackgroundTone.light,
        alignX: 0.25,
        alignY: -0.5,
        scrim: 0.36,
      );
      final restored = MusicBackgroundConfig.fromJson(cfg.toJson());
      expect(restored.mode, MusicBackgroundMode.custom);
      expect(restored.customUrl, '/api/uploads/bg-1.jpg');
      expect(restored.customTone, MusicBackgroundTone.light);
      expect(restored.alignX, closeTo(0.25, 0.001));
      expect(restored.alignY, closeTo(-0.5, 0.001));
      expect(restored.scrim, closeTo(0.36, 0.001));

      final presets = MusicBackgroundCatalog.parseManifest('''
# 注释行
江南夜.jpg|dark|江南夜
竹林晨光.jpg|light|竹林晨光
''');
      expect(presets.length, 2);
      expect(presets[0].isDark, isTrue);
      expect(presets[1].isDark, isFalse);
      expect(presets[1].assetPath, 'assets/music_backgrounds/竹林晨光.jpg');
    });

    test('真实内置图库 MANIFEST.txt 完整解析 9 张图（暗 5 / 浅 4）且文件均存在', () {
      final manifestFile = File('assets/music_backgrounds/MANIFEST.txt');
      expect(manifestFile.existsSync(), isTrue);
      final presets = MusicBackgroundCatalog.parseManifest(
        manifestFile.readAsStringSync(),
      );
      expect(presets.length, 9);
      expect(presets.where((p) => p.isDark).length, 5);
      expect(presets.where((p) => !p.isDark).length, 4);
      for (final p in presets) {
        expect(File(p.assetPath).existsSync(), isTrue, reason: '缺少资源 ${p.assetPath}');
        expect(p.name, isNot(contains('1080x1920')));
      }
    });
  });
}
