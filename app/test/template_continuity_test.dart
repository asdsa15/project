import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/theme/app_theme.dart';
import 'package:lifeos_app/services/leisure_store.dart';
import 'package:lifeos_app/theme/template_style.dart';
import 'package:lifeos_app/utils/home_template_prefs.dart';
import 'package:lifeos_app/utils/txt_reader_engine.dart';

void main() {
  for (final brightness in Brightness.values) {
    for (final tpl in HomeTemplate.values) {
      test('$tpl $brightness 页面、导航、抽屉与弹层同源', () {
        final style = HomeTemplateStyle.of(
          tpl,
          dark: brightness == Brightness.dark,
        );
        final theme = buildLifeOsTheme(
          brightness: brightness,
          seed: Colors.red,
          template: style,
        );
        expect(theme.scaffoldBackgroundColor, style.pageBg);
        expect(theme.navigationBarTheme.backgroundColor, style.barBg);
        expect(theme.drawerTheme.backgroundColor, style.cardBg);
        expect(theme.cardTheme.color, style.cardBg);
        expect(theme.dialogTheme.backgroundColor, style.cardBg);
        expect(theme.bottomSheetTheme.backgroundColor, style.cardBg);
        expect(theme.colorScheme.primary, style.accent);
        final fg = theme.colorScheme.onPrimary.computeLuminance();
        final bg = theme.colorScheme.primary.computeLuminance();
        expect(
          fg > bg ? (fg + .05) / (bg + .05) : (bg + .05) / (fg + .05),
          greaterThanOrEqualTo(4.5),
        );
      });
    }
  }

  test('随听随读使用最新进度，删除或切换成员不残留旧记录', () async {
    final db = LeisureDatabase.memory();
    addTearDown(db.close);
    for (final kind in ['book', 'music']) {
      await db.upsertItem(
        LeisureMediaItem(
          id: kind,
          memberScope: 'a',
          mediaType: kind,
          uri: '/test/$kind',
          displayName: kind,
          updatedAt: kind == 'book' ? 1 : 2,
        ),
      );
    }
    expect((await db.latestItem('a'))?.mediaType, 'music');
    expect(await db.latestItem('b'), isNull);
    await db.updateProgress(
      memberScope: 'a',
      itemId: 'book',
      chapterIndex: 7,
      paragraphOffset: 157,
    );
    final latest = await db.latestItem('a');
    expect(latest?.mediaType, 'book');
    expect(latest?.chapterIndex, 7);
    expect(latest?.paragraphOffset, 157);
    await db.removeItem('a', 'book');
    expect((await db.latestItem('a'))?.mediaType, 'music');
  });

  test('GBK 中文及跨 64KB 边界的 UTF8 均可还原', () async {
    final dir = await Directory.systemTemp.createTemp('lifeos_read_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/book.txt');
    await file.writeAsBytes([0xd6, 0xd0, 0xce, 0xc4]);
    expect((await loadTxtFileWithIndex(file.path)).$1, '中文');
    final book = '文' * 22000;
    await file.writeAsBytes(utf8.encode(book));
    expect((await loadTxtFileWithIndex(file.path)).$1, book);
  });
}
