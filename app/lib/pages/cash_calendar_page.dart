import 'package:flutter/material.dart';
import 'fixed_costs_page.dart';
import '../services/app_state.dart';
import '../utils/period.dart';
import 'life_planner/subscriptions_page.dart';

class CashCalendarPage extends StatefulWidget{
  const CashCalendarPage({super.key,required this.state,this.date});
  final AppState state;
  final DateTime? date;
  @override State<CashCalendarPage> createState()=>_CalendarState();
}
class _CalendarState extends State<CashCalendarPage>{
  late DateTime day=DateUtils.dateOnly(widget.date??DateTime.now());
  @override Widget build(BuildContext context){
    final cs=Theme.of(context).colorScheme;
    void subscriptions()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>SubscriptionsPage(state:widget.state)));
    return Scaffold(appBar:AppBar(title:const Text('资金日历'),actions:[IconButton(tooltip:'固定收支',icon:const Icon(Icons.event_repeat,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>FixedCostsPage(state:widget.state)))),TextButton(onPressed:subscriptions,child:const Text('订阅管理'))]),
      body:SafeArea(child:ListenableBuilder(listenable:widget.state,builder:(ctx,_){
        final first=DateTime(day.year,day.month);
        final entries=<int,List<({String name,double amount,bool forecast,bool income})>>{};
        void collect(Map<String,dynamic> row,bool plan){
          final date=parseLedgerTimestamp(row[plan?'next_billing_date':'occurred_at'])?.toLocal();
          if(date==null||!DateUtils.isSameMonth(date,day))return;
          final income=['income','refund'].contains(row['type']);
          (entries[date.day]??=[]).add((name:(plan? row['name'] : (row['note']??'').toString().trim().isEmpty?row['category']??row['type']:row['note']).toString(),
            amount:double.tryParse('${row['amount']}')??0,forecast:plan,income:income));
        }
        for(final tx in widget.state.transactions){if(tx['confirm_status']!='pending')collect(tx,false);}
        for(final sub in widget.state.subscriptions){if(![false,0,'0'].contains(sub['is_active']))collect(sub,true);}
        final rows=entries[day.day]??[];
        final net=rows.where((r)=>!r.forecast).fold<double>(0,(a,r)=>a+(r.income?r.amount:-r.amount));
        void move(int by)=>setState(()=>day=DateTime(day.year,day.month+by));
        return ListView(padding:const EdgeInsets.all(12),children:[
          Row(children:[IconButton(tooltip:'上个月',onPressed:()=>move(-1),icon:const Icon(Icons.chevron_left)),
            Expanded(child:Center(child:Text('${day.year} 年 ${day.month} 月',style:Theme.of(context).textTheme.titleMedium))),
            TextButton(onPressed:()=>setState(()=>day=DateUtils.dateOnly(DateTime.now())),child:const Text('今天')),
            IconButton(tooltip:'下个月',onPressed:()=>move(1),icon:const Icon(Icons.chevron_right))]),
          Card(child:Padding(padding:const EdgeInsets.symmetric(vertical:10),child:Column(children:[
            Row(children:[for(final name in '一二三四五六日'.split('')) Expanded(child:Center(child:Text(name)))]),
            for(int base=2-first.weekday;base<=DateUtils.getDaysInMonth(day.year,day.month);base+=7)
              Row(children:[for(int n=base;n<base+7;n++)Expanded(child:n<1||n>DateUtils.getDaysInMonth(day.year,day.month)?const SizedBox.shrink():
                Material(color:n==day.day?cs.primaryContainer:Colors.transparent,borderRadius:BorderRadius.circular(14),child:InkWell(
                  onTap:()=>setState(()=>day=DateTime(day.year,day.month,n)),
                  child:Padding(padding:const EdgeInsets.symmetric(vertical:8),child:Column(children:[Text('$n',style:TextStyle(color:n==day.day?cs.onPrimaryContainer:cs.onSurface)),const SizedBox(height:3),
                    SizedBox(height:5,child:Row(mainAxisAlignment:MainAxisAlignment.center,children:[
                      for(final plan in [false,true])if(entries[n]?.any((r)=>r.forecast==plan)??false)Container(width:5,margin:const EdgeInsets.symmetric(horizontal:1),decoration:BoxDecoration(color:plan?cs.tertiary:cs.primary,shape:BoxShape.circle))
                    ]))])))))]),
          ]))),
          ListTile(title:Text('${day.month} 月 ${day.day} 日 · 净额 ¥${net.toStringAsFixed(2)}'),subtitle:const Text('全部已确认流水 · 预计续费不计入净额')),
          if(rows.isEmpty)const Center(child:Text('当天没有流水或续费')),
          for(final r in rows) ListTile(leading:Icon(r.forecast?Icons.autorenew:Icons.receipt_long,color:r.forecast?cs.tertiary:cs.primary),title:Text(r.name),
            subtitle:Text(r.forecast?'预计续费':r.income?'收入 / 退款':'支出'),trailing:Text('¥${r.amount.toStringAsFixed(2)}'),onTap:r.forecast?subscriptions:null),
        ]);
      })));
  }
}
