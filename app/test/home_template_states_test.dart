// ignore_for_file: deprecated_member_use

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/leisure_store.dart';
import 'package:lifeos_app/widgets/home/home_leisure_continue.dart';
import 'package:lifeos_app/widgets/home/home_template_headers.dart';

Widget _cardHarness({
  bool isLoading = false,
  String? errorText,
  VoidCallback? onRetry,
  String? title,
  String? subtitle,
  bool music = false,
  VoidCallback? onOpenReader,
  VoidCallback? onOpenMusic,
  VoidCallback? onSwitchToDaily,
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
}) {
  final dark = brightness == Brightness.dark;
  return MaterialApp(
    theme: ThemeData(
      brightness: brightness,
      colorSchemeSeed: const Color(0xFFB8623F),
      useMaterial3: true,
    ),
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(360, 640),
        textScaler: TextScaler.linear(textScale),
      ),
      child: Scaffold(
        backgroundColor: dark
            ? const Color(0xFF1D1B18)
            : const Color(0xFFF7F6F2),
        body: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          child: LeisureContinueCard(
            backgroundColor: dark ? const Color(0xFF2A2723) : Colors.white,
            borderColor: dark ? Colors.white24 : Colors.black12,
            accentColor: const Color(0xFFB8623F),
            inkColor: dark ? Colors.white : Colors.black87,
            secondaryInkColor: dark ? Colors.white70 : Colors.black54,
            title: title,
            subtitle: subtitle,
            music: music,
            isLoading: isLoading,
            errorText: errorText,
            onRetry: onRetry,
            onOpenReader: onOpenReader ?? () {},
            onOpenMusic: onOpenMusic ?? () {},
            onSwitchToDaily: onSwitchToDaily,
          ),
        ),
      ),
    ),
  );
}

LeisureMediaItem _media({
  required String id,
  String name = '三体',
  String type = 'book',
  int positionMs = 0,
  int chapterIndex = 2,
}) {
  return LeisureMediaItem(
    id: id,
    memberScope: 'alice',
    mediaType: type,
    uri: '/tmp/$id',
    displayName: name,
    positionMs: positionMs,
    chapterIndex: chapterIndex,
    updatedAt: 1,
  );
}

Widget _wrapperHarness({
  required Future<LeisureMediaItem?> Function(String scope) loadLatest,
  required Listenable revision,
  String memberScope = 'alice',
  void Function(LeisureMediaItem?)? onOpenReader,
  void Function(LeisureMediaItem?)? onOpenMusic,
  VoidCallback? onSwitchToDaily,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: HomeLeisureContinue(
          memberScope: memberScope,
          backgroundColor: Colors.white,
          borderColor: Colors.black12,
          accentColor: const Color(0xFFB8623F),
          inkColor: Colors.black87,
          secondaryInkColor: Colors.black54,
          loadLatest: loadLatest,
          revision: revision,
          onOpenReader: onOpenReader ?? (_) {},
          onOpenMusic: onOpenMusic ?? (_) {},
          onSwitchToDaily: onSwitchToDaily,
        ),
      ),
    ),
  );
}

void main() {
  group('LeisureContinueCard 共用状态', () {
    testWidgets('loading 与 error 不再伪装成空态', (tester) async {
      await tester.pumpWidget(_cardHarness(isLoading: true));
      expect(find.text('正在读取最近听读…'), findsOneWidget);
      expect(find.text('请稍候'), findsOneWidget);
      expect(find.text('还没有正在听读的内容'), findsNothing);
      expect(find.byKey(const ValueKey('home_leisure_retry')), findsNothing);
      expect(find.text('打开书架'), findsOneWidget);
      expect(find.text('本地音乐'), findsOneWidget);

      var retries = 0;
      await tester.pumpWidget(
        _cardHarness(errorText: '本地内容暂时读不出来，请点重试', onRetry: () => retries++),
      );
      expect(find.text('最近听读读取失败'), findsOneWidget);
      expect(find.text('本地内容暂时读不出来，请点重试'), findsOneWidget);
      expect(find.text('还没有正在听读的内容'), findsNothing);
      expect(find.byKey(const ValueKey('home_leisure_retry')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_leisure_retry')));
      expect(retries, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('空态装饰插画可折叠且不影响操作按钮', (tester) async {
      await tester.pumpWidget(_cardHarness());
      expect(find.text('还没有正在听读的内容'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_leisure_decor')), findsOneWidget);
      expect(find.text('收起插画'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('home_leisure_decor_toggle')));
      await tester.pump();
      expect(find.byKey(const ValueKey('home_leisure_decor')), findsNothing);
      expect(find.text('展开插画'), findsOneWidget);
      expect(find.text('还没有正在听读的内容'), findsOneWidget);
      expect(find.text('打开书架'), findsOneWidget);
      expect(find.text('本地音乐'), findsOneWidget);
      expect(find.text('切回山水日常'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('home_leisure_decor_toggle')));
      await tester.pump();
      expect(find.byKey(const ValueKey('home_leisure_decor')), findsOneWidget);
      expect(find.text('收起插画'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('有最近内容时不显示插画折叠按钮', (tester) async {
      await tester.pumpWidget(
        _cardHarness(title: '三体', subtitle: '阅读 · 第 3 章'),
      );
      expect(find.text('三体'), findsNWidgets(2));
      expect(find.text('继续阅读'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('home_leisure_decor_toggle')),
        findsNothing,
      );
    });

    for (final dark in <bool>[false, true]) {
      testWidgets('360dp + 2.0 大字 + ${dark ? 'dark' : 'light'} 下最后一个操作仍可触达', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var retries = 0;
        await tester.pumpWidget(
          _cardHarness(
            errorText: '本地内容暂时读不出来，请点重试',
            onRetry: () => retries++,
            brightness: dark ? Brightness.dark : Brightness.light,
            textScale: 2.0,
          ),
        );
        expect(tester.takeException(), isNull);
        final retry = find.byKey(const ValueKey('home_leisure_retry'));
        await tester.ensureVisible(retry);
        await tester.pumpAndSettle();
        expect(retry, findsOneWidget);
        await tester.tap(retry);
        await tester.pump();
        expect(retries, 1);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          _cardHarness(
            brightness: dark ? Brightness.dark : Brightness.light,
            textScale: 2.0,
          ),
        );
        expect(tester.takeException(), isNull);
        final toggle = find.byKey(const ValueKey('home_leisure_decor_toggle'));
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pump();
        expect(find.byKey(const ValueKey('home_leisure_decor')), findsNothing);
        expect(find.text('打开书架'), findsOneWidget);
        expect(find.text('本地音乐'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('HomeLeisureContinue 读取状态机', () {
    testWidgets('loading → loaded → revision 重载 → error 重试 → 音乐记录', (
      tester,
    ) async {
      final revision = ValueNotifier<int>(0);
      final calls = <String>[];
      final pending = <Completer<LeisureMediaItem?>>[];
      Future<LeisureMediaItem?> loader(String scope) {
        calls.add(scope);
        final completer = Completer<LeisureMediaItem?>();
        pending.add(completer);
        return completer.future;
      }

      LeisureMediaItem? openedReader;
      LeisureMediaItem? openedMusic;
      await tester.pumpWidget(
        _wrapperHarness(
          loadLatest: loader,
          revision: revision,
          onOpenReader: (item) => openedReader = item,
          onOpenMusic: (item) => openedMusic = item,
        ),
      );
      expect(calls, <String>['alice']);
      expect(find.text('正在读取最近听读…'), findsOneWidget);
      expect(find.text('还没有正在听读的内容'), findsNothing);

      pending[0].complete(_media(id: 'b1'));
      await tester.pump();
      expect(find.text('三体'), findsNWidgets(2));
      expect(find.text('阅读 · 第 3 章'), findsOneWidget);
      expect(find.text('继续阅读'), findsOneWidget);

      revision.value = 1;
      await tester.pump();
      expect(calls, <String>['alice', 'alice']);
      expect(find.text('正在读取最近听读…'), findsOneWidget);
      expect(find.text('三体'), findsNothing);

      pending[1].completeError(StateError('db locked'));
      await tester.pump();
      await tester.pump();
      expect(find.text('最近听读读取失败'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_leisure_retry')), findsOneWidget);
      expect(find.text('还没有正在听读的内容'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('home_leisure_retry')));
      await tester.pump();
      expect(calls.length, 3);
      expect(find.text('正在读取最近听读…'), findsOneWidget);

      pending[2].complete(
        _media(id: 'm1', name: '夜曲', type: 'music', positionMs: 65000),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('夜曲'), findsNWidgets(2));
      expect(find.text('音乐 · 1:05'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_leisure_retry')), findsNothing);

      await tester.tap(find.text('继续听歌'));
      await tester.pump();
      expect(openedMusic?.id, 'm1');
      expect(openedReader, isNull);

      await tester.tap(find.text('打开书架'));
      await tester.pump();
      expect(openedReader?.id, 'm1');

      await tester.pumpWidget(const SizedBox.shrink());
      revision.dispose();
    });

    testWidgets('读取中/成功后切换成员会按新 scope 重新读取', (tester) async {
      final revision = ValueNotifier<int>(0);
      final calls = <String>[];
      final pending = <Completer<LeisureMediaItem?>>[];
      Future<LeisureMediaItem?> loader(String scope) {
        calls.add(scope);
        final completer = Completer<LeisureMediaItem?>();
        pending.add(completer);
        return completer.future;
      }

      await tester.pumpWidget(
        _wrapperHarness(loadLatest: loader, revision: revision),
      );
      pending[0].complete(_media(id: 'a1', name: 'A 的书'));
      await tester.pump();
      expect(find.text('A 的书'), findsNWidgets(2));

      await tester.pumpWidget(
        _wrapperHarness(
          loadLatest: loader,
          revision: revision,
          memberScope: 'bob',
        ),
      );
      expect(calls, <String>['alice', 'bob']);
      expect(find.text('正在读取最近听读…'), findsOneWidget);
      pending[1].complete(null);
      await tester.pump();
      await tester.pump();
      expect(find.text('还没有正在听读的内容'), findsOneWidget);
      expect(find.text('A 的书'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      revision.dispose();
    });
  });
}
