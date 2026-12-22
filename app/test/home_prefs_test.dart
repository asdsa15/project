// v1.7 P1.2 首页偏好纯模型测试：默认值 / JSON 往返 / 坏 JSON / 未知字段与错误类型容错。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/home_card_display.dart';
import 'package:lifeos_app/utils/home_prefs.dart';

void main() {
  group('HomePrefs 默认值', () {
    test('默认值：周一起始、compact、三项共享开关默认开启', () {
      const p = HomePrefs.defaults;
      expect(p.weekStartsOn, 1);
      expect(p.density, HomePrefs.densityCompact);
      expect(p.order, isEmpty);
      expect(p.hidden, isEmpty);
      expect(p.pinned, isEmpty);
      expect(p.shareNewTripsByDefault, isTrue);
      expect(p.showFamilyOnHome, isTrue);
      expect(p.notifyFamily, isTrue);
      expect(p.isCompact, isTrue);
      expect(p.isComfortable, isFalse);
      expect(p.startsOnSunday, isFalse);
      expect(HomePrefs.fromJsonString(null), p);
      expect(HomePrefs.fromJsonString(''), p);
      expect(HomePrefs.fromJsonString('   '), p);
      expect(HomePrefs.fromJson(const <String, dynamic>{}), p);
      expect(HomePrefs.fromState(null), p);
      expect(HomePrefs.fromState(const <String, dynamic>{}), p);
    });

    test('默认卡片顺序包含 7 张约定卡片且 id 与 home-app 一致', () {
      expect(kHomeCardOrder, <String>[
        'date',
        'metrics',
        'today',
        'quick',
        'reminders',
        'family',
        'briefing',
      ]);
      expect(kHomeCardLabels.keys.toList(), kHomeCardOrder);
      for (final id in kHomeCardOrder) {
        expect(kHomeCardLabels[id], isNotEmpty);
      }
      expect(
        HomePrefs.defaults.effectiveOrder(kHomeCardOrder),
        kHomeCardOrder,
      );
    });

    test('场景选项与字号档位', () {
      expect(kHomeSceneOptions.map((e) => e.$1).toList(), <String>[
        'student',
        'work',
        'shift',
        'family',
        'personal',
      ]);
      expect(kHomeFontOptions.map((e) => e.$1).toList(),
          <double>[0.9, 1.0, 1.15, 1.3]);
    });
  });

  group('HomePrefs JSON 往返', () {
    test('完整自定义偏好 toJsonString → fromJsonString 后相等', () {
      const original = HomePrefs(
        order: <String>['family', 'today', 'date', 'briefing', 'quick'],
        hidden: <String>{'metrics', 'reminders'},
        pinned: <String>{'today'},
        density: HomePrefs.densityComfortable,
        weekStartsOn: 7,
        shareNewTripsByDefault: false,
        showFamilyOnHome: false,
        notifyFamily: false,
      );
      final raw = original.toJsonString();
      expect(raw, isA<String>());
      final decoded = HomePrefs.fromJsonString(raw);
      expect(decoded, original);
      expect(decoded.hashCode, original.hashCode);
      expect(decoded.order, original.order);
      expect(decoded.hidden, original.hidden);
      expect(decoded.pinned, original.pinned);
      expect(decoded.density, HomePrefs.densityComfortable);
      expect(decoded.weekStartsOn, 7);
      expect(decoded.shareNewTripsByDefault, isFalse);
      expect(decoded.showFamilyOnHome, isFalse);
      expect(decoded.notifyFamily, isFalse);
      expect(decoded.isComfortable, isTrue);
      expect(decoded.startsOnSunday, isTrue);
      // JSON 键名固定，供 home-app 等端读取。
      final map = jsonDecode(raw) as Map<String, dynamic>;
      expect(map.keys.toSet(), <String>{
        'order',
        'hidden',
        'pinned',
        'density',
        'week_starts_on',
        'share_new_trips_by_default',
        'show_family_on_home',
        'notify_family',
      });
    });

    test('fromState 读取 home_json 字符串与已解析 Map 两种形态', () {
      const p = HomePrefs(
        density: HomePrefs.densityComfortable,
        weekStartsOn: 7,
        notifyFamily: false,
      );
      final fromString = HomePrefs.fromState(<String, dynamic>{
        'home_json': p.toJsonString(),
        'other': 1,
      });
      expect(fromString, p);
      final fromMap = HomePrefs.fromState(<String, dynamic>{
        'home_json': p.toJson(),
      });
      expect(fromMap, p);
      // 非字符串/非 Map 的脏值回退默认。
      expect(
        HomePrefs.fromState(<String, dynamic>{'home_json': 42}),
        HomePrefs.defaults,
      );
      expect(
        HomePrefs.fromState(<String, dynamic>{'home_json': null}),
        HomePrefs.defaults,
      );
    });

    test('copyWith 只覆盖指定字段', () {
      const base = HomePrefs();
      final changed = base.copyWith(
        density: HomePrefs.densityComfortable,
        weekStartsOn: 7,
        hidden: const <String>{'family'},
      );
      expect(changed.density, HomePrefs.densityComfortable);
      expect(changed.weekStartsOn, 7);
      expect(changed.hidden, <String>{'family'});
      expect(changed.shareNewTripsByDefault, isTrue);
      expect(changed.order, isEmpty);
      final back = changed.copyWith(
        density: HomePrefs.densityCompact,
        weekStartsOn: 1,
        hidden: const <String>{},
      );
      expect(back, base);
    });
  });

  group('HomePrefs 坏 JSON / 未知字段容错', () {
    test('坏 JSON / 非对象 JSON 一律回退默认值且不抛异常', () {
      const bad = <String>[
        'not json',
        '{',
        '{"order": [}',
        '123',
        '[]',
        'null',
        '"compact"',
        'true',
        '   {broken}   ',
      ];
      for (final raw in bad) {
        expect(HomePrefs.fromJsonString(raw), HomePrefs.defaults,
            reason: 'input=$raw');
      }
    });

    test('未知字段被保留（v1.9 不再擦掉其它端写入的扩展字段），旧别名键仍可读取', () {
      final p = HomePrefs.fromJsonString(jsonEncode(<String, dynamic>{
        'density': 'comfortable',
        'week_starts_on': 7,
        'show_family': false,
        'notify_family_activity': false,
        'future_field': <String, dynamic>{'x': 1},
        'another_unknown': <dynamic>[1, 2, 3],
      }));
      expect(p.density, HomePrefs.densityComfortable);
      expect(p.weekStartsOn, 7);
      expect(p.showFamilyOnHome, isFalse);
      expect(p.notifyFamily, isFalse);
      expect(p.shareNewTripsByDefault, isTrue);
      // 未知字段往返保存不丢失。
      final round = HomePrefs.fromJsonString(p.toJsonString());
      expect(round.extra['future_field'], <String, dynamic>{'x': 1});
      expect(round.extra['another_unknown'], <dynamic>[1, 2, 3]);
      expect(round, p);
    });

    test('错误类型逐字段回退，不因单个坏字段丢弃整份偏好', () {
      final p = HomePrefs.fromJsonString(jsonEncode(<String, dynamic>{
        'density': 'weird-density',
        'week_starts_on': 3,
        'order': 12,
        'hidden': 'family, metrics metrics ,, briefing',
        'pinned': <dynamic>['today', '', '  ', 'today', 1],
        'share_new_trips_by_default': 'off',
        'show_family_on_home': 0,
        'notify_family': 'bogus',
      }));
      expect(p.density, HomePrefs.densityCompact);
      expect(p.weekStartsOn, 1);
      expect(p.order, isEmpty);
      expect(p.hidden, <String>{'family', 'metrics', 'briefing'});
      expect(p.pinned, <String>{'today', '1'});
      expect(p.shareNewTripsByDefault, isFalse);
      expect(p.showFamilyOnHome, isFalse);
      // 无法识别的布尔字符串回退默认 true。
      expect(p.notifyFamily, isTrue);
    });

    test('字符串布尔 / 中文布尔 / 0-1 数值容错', () {
      HomePrefs parse(Object? v) => HomePrefs.fromJson(<String, dynamic>{
            'share_new_trips_by_default': v,
          });
      expect(parse('true').shareNewTripsByDefault, isTrue);
      expect(parse('false').shareNewTripsByDefault, isFalse);
      expect(parse('0').shareNewTripsByDefault, isFalse);
      expect(parse('1').shareNewTripsByDefault, isTrue);
      expect(parse('是').shareNewTripsByDefault, isTrue);
      expect(parse('否').shareNewTripsByDefault, isFalse);
      expect(parse(0).shareNewTripsByDefault, isFalse);
      expect(parse(1).shareNewTripsByDefault, isTrue);
      expect(parse(7).shareNewTripsByDefault, isTrue); // 非法数值回退默认
      expect(parse(null).shareNewTripsByDefault, isTrue);
    });

    test('密度与周起始日容错：大小写/中文/字符串数字', () {
      expect(
        HomePrefs.fromJson(<String, dynamic>{'density': 'Comfortable'}).density,
        HomePrefs.densityComfortable,
      );
      expect(
        HomePrefs.fromJson(<String, dynamic>{'density': '舒适'}).density,
        HomePrefs.densityComfortable,
      );
      expect(
        HomePrefs.fromJson(<String, dynamic>{'density': '未知'}).density,
        HomePrefs.densityCompact,
      );
      expect(
        HomePrefs.fromJson(<String, dynamic>{'density': 1}).density,
        HomePrefs.densityCompact,
      );
      for (final raw in <Object>[
        7,
        '7',
        'sun',
        'Sunday',
        '周日',
        '星期日',
        '周日起',
      ]) {
        expect(
          HomePrefs.fromJson(<String, dynamic>{'week_starts_on': raw})
              .weekStartsOn,
          7,
          reason: 'raw=$raw',
        );
      }
      for (final raw in <Object?>[1, 'mon', '周一', null, 0, 8, 'whatever']) {
        expect(
          HomePrefs.fromJson(<String, dynamic>{'week_starts_on': raw})
              .weekStartsOn,
          1,
          reason: 'raw=$raw',
        );
      }
    });

    test('order / hidden / pinned 支持 JSON 数组字符串并去重', () {
      final p = HomePrefs.fromJson(<String, dynamic>{
        'order': '["today","date","today",""]',
        'hidden': '["family","family"]',
        'pinned': '["metrics"]',
      });
      expect(p.order, <String>['today', 'date']);
      expect(p.hidden, <String>{'family'});
      expect(p.pinned, <String>{'metrics'});
      final broken = HomePrefs.fromJson(<String, dynamic>{
        'order': '[bad json',
        'hidden': 99,
        'pinned': false,
      });
      expect(broken.order, isEmpty);
      expect(broken.hidden, isEmpty);
      expect(broken.pinned, isEmpty);
    });
  });

  group('HomePrefs.effectiveOrder', () {
    test('自定义顺序生效、去重、忽略未知 id，缺失卡片按默认顺序补齐', () {
      const p = HomePrefs(
        order: <String>[
          'family',
          'family',
          'unknown-card',
          'date',
          'reminders',
        ],
        hidden: <String>{'metrics'},
      );
      final ids = p.effectiveOrder(kHomeCardOrder);
      expect(ids, <String>[
        'family',
        'date',
        'reminders',
        'metrics',
        'today',
        'quick',
        'briefing',
      ]);
      // 结果恰为全部已知卡片（hidden 不影响顺序，由调用方过滤）。
      expect(ids.toSet(), kHomeCardOrder.toSet());
      expect(ids.length, kHomeCardOrder.length);
      expect(p.isHidden('metrics'), isTrue);
      expect(p.isHidden('family'), isFalse);
    });

    test('空顺序 = 默认顺序；置顶集合可查询', () {
      const p = HomePrefs(pinned: <String>{'today'});
      expect(p.effectiveOrder(kHomeCardOrder), kHomeCardOrder);
      expect(p.isPinned('today'), isTrue);
      expect(p.isPinned('date'), isFalse);
    });
  });

  group('HomeCardDisplay 展示偏好（H8/H10，按卡片 ID 保存）', () {
    test('旧配置没有 display 字段：全部按自动显示处理，空卡不常驻', () {
      final legacy = HomePrefs.fromJsonString(jsonEncode(<String, dynamic>{
        'order': <String>['reminders', 'date'],
        'hidden': <String>[],
        'pinned': <String>['date'],
        'sizes': <String, String>{'reminders': 'L'},
      }));
      expect(legacy.display, isEmpty);
      for (final id in HomeCardDisplay.onDemandCardIds) {
        expect(HomeCardDisplay.modeOf(legacy.display, id),
            HomeCardDisplay.auto);
        expect(HomeCardDisplay.isAlways(legacy.display, id), isFalse);
        expect(HomeCardDisplay.modeLabel(HomeCardDisplay.modeOf(legacy.display, id)),
            '有内容时显示');
      }
      // 未知卡 id 也按自动（旧行为），不会凭空常驻。
      expect(HomeCardDisplay.modeOf(legacy.display, 'unknown'), HomeCardDisplay.auto);
    });

    test('withMode：always 写入，auto 删除；旧配置往返 JSON 稳定', () {
      var d = const <String, String>{};
      d = HomeCardDisplay.withMode(d, 'package', HomeCardDisplay.always);
      d = HomeCardDisplay.withMode(d, 'health', 'always');
      expect(d, <String, String>{'package': 'always', 'health': 'always'});
      expect(HomeCardDisplay.isAlways(d, 'package'), isTrue);
      expect(HomeCardDisplay.isAlways(d, 'reminders'), isFalse);
      final preferences = HomePrefs.defaults.copyWith(display: d);
      final decoded = HomePrefs.fromJsonString(preferences.toJsonString());
      expect(decoded.display, <String, String>{
        'package': 'always',
        'health': 'always',
      });
      expect(decoded, preferences);
      // 切回自动 → 键被删除；全部自动时 JSON 不再写 display，与旧配置一致。
      final back = HomeCardDisplay.withMode(
          HomeCardDisplay.withMode(d, 'package', HomeCardDisplay.auto),
          'health',
          HomeCardDisplay.auto);
      expect(back, isEmpty);
      final plain = preferences.copyWith(display: back);
      final map = jsonDecode(plain.toJsonString()) as Map<String, dynamic>;
      expect(map.containsKey('display'), isFalse);
      expect(HomePrefs.fromJsonString(plain.toJsonString()), HomePrefs.defaults);
    });

    test('display 坏值 / 未知值容错：只认 always，其余一律回退自动', () {
      expect(HomeCardDisplay.parse(null), isEmpty);
      expect(HomeCardDisplay.parse(42), isEmpty);
      expect(HomeCardDisplay.parse('[bad'), isEmpty);
      expect(
        HomeCardDisplay.parse(<String, dynamic>{
          'package': 'always',
          'health': '常驻',
          'reminders': 'auto',
          'family': 'bogus',
          'footprint': true,
          '': 'always',
          'unknown-card': 'always',
        }),
        <String, String>{
          'package': 'always',
          'health': 'always',
          'footprint': 'always',
          'unknown-card': 'always',
        },
      );
      // JSON 字符串形态同样可读。
      expect(HomeCardDisplay.parse('{"package":"always","health":"auto"}'),
          <String, String>{'package': 'always'});
      // 错误类型整体回退自动，不影响其它偏好。
      final p = HomePrefs.fromJson(<String, dynamic>{
        'density': 'comfortable',
        'display': 99,
      });
      expect(p.display, isEmpty);
      expect(p.density, HomePrefs.densityComfortable);
    });

    test('触发条件说明与家庭关闭原因：两处编辑器共用同一文案', () {
      for (final id in <String>['reminders', 'family', 'footprint', 'package', 'health']) {
        expect(HomeCardDisplay.triggerFor(id), isNotEmpty, reason: id);
      }
      expect(HomeCardDisplay.triggerFor('family'), contains('在首页显示家庭共享动态'));
      expect(HomeCardDisplay.familyOffReason, contains('不会自动改动你的隐私设置'));
      expect(HomeCardDisplay.canAdd('family', showFamilyOnHome: false), isFalse);
      expect(HomeCardDisplay.canAdd('family', showFamilyOnHome: true), isTrue);
      expect(HomeCardDisplay.blockReason('family', showFamilyOnHome: false), isNotNull);
      expect(HomeCardDisplay.blockReason('package', showFamilyOnHome: false), isNull);
      expect(HomeCardDisplay.modeLabel(HomeCardDisplay.always), '始终显示');
      expect(HomeCardDisplay.modeLabel(HomeCardDisplay.auto), '有内容时显示');
    });
  });
}
