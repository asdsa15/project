import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/cash_calendar_page.dart';
import 'package:lifeos_app/pages/focus_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/theme/app_theme.dart';
import 'package:lifeos_app/theme/template_style.dart';
import 'package:lifeos_app/utils/home_favorite_tools.dart';
import 'package:lifeos_app/utils/home_template_prefs.dart';
import 'package:lifeos_app/widgets/attention_strip.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main(){
  setUp(()=>SharedPreferences.setMockInitialValues({}));
  test('常用保留自定义顺序、按权限筛选、限制八项',(){
    expect(resolveHomeFavorites([],allowed:(_)=>true),kHomeFavoriteDefaultKeys);
    expect(resolveHomeFavorites(kHomeFavoriteSupportedKeys,allowed:(_)=>true),hasLength(8));
    expect(resolveHomeFavorites(['travel_map','family_kitchen','reader_library','reader_library'],allowed:(k)=>k!='family_kitchen'),['travel_map','reader_library']);
  });
  testWidgets('仅待取投影为行动，签收后消失，不写入私人待办',(tester)async{
    final s=AppState()..packages=[{'id':'1','status':'pickup'},{'id':'2','status':'in_transit'}];
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:AttentionStrip(s))));
    expect(find.text('待取件 1'),findsOneWidget);
    s.packages.first['status']='delivered';
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:AttentionStrip(s,key:const ValueKey('changed')))));
    expect(find.text('待取件 1'),findsNothing);
    expect(s.todos,isEmpty);
  });
  for(final tpl in HomeTemplate.values){
    for(final b in Brightness.values){
      testWidgets('$tpl $b 资金日历可翻月，排除未确认与预计费用',(tester)async{
        tester.view.physicalSize=const Size(320,660);
        tester.view.devicePixelRatio=1;
        addTearDown(tester.view.reset);
        final state=AppState()..transactions=[
          {'type':'income','amount':100,'occurred_at':'2026-12-22','category':'工资'},
          {'type':'expense','amount':40,'occurred_at':'2026-12-22','category':'餐饮'},
          {'type':'expense','amount':20,'occurred_at':'2026-12-22','confirm_status':'pending','category':'未定'},
        ]..subscriptions=[{'name':'测试月费','next_billing_date':'2026-12-22','amount':20}];
        await tester.pumpWidget(MaterialApp(theme:buildLifeOsTheme(brightness:b,seed:Colors.green,template:HomeTemplateStyle.of(tpl,dark:b==Brightness.dark)),home:CashCalendarPage(state:state,date:DateTime(2026,12,22))));
        expect(find.textContaining('净额 ¥60.00'),findsOneWidget);
        expect(find.text('未定'),findsNothing);
        await tester.scrollUntilVisible(find.text('测试月费'),100);
        expect(find.text('预计续费'),findsOneWidget);
        await tester.tap(find.byTooltip('下个月'));
        await tester.pumpAndSettle();
        expect(find.text('2027 年 1 月'),findsOneWidget);
        expect(tester.takeException(),isNull);
      });
    }
  }
  testWidgets('专注任务选择排除已完成待办',(tester)async{
    final s=AppState()..todos=[{'title':'已结束','is_completed':1},{'title':'写读书笔记','is_completed':0}];
    await tester.pumpWidget(MaterialApp(home:FocusPage(state:s)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('选择未完成待办'));
    await tester.tap(find.byTooltip('选择未完成待办'));
    await tester.pumpAndSettle();
    expect(find.text('已结束'),findsNothing);
    await tester.tap(find.text('写读书笔记'));
    await tester.pumpAndSettle();
    expect(find.text('写读书笔记'),findsOneWidget);
  });
}
