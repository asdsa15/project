import 'package:flutter/material.dart';
import '../services/app_state.dart';
import '../pages/personal_extras_page.dart';
import '../pages/reconcile_page.dart';

int pickupCount(AppState state)=>state.packages.where((p)=>p['status']=='pickup').length;
class AttentionStrip extends StatelessWidget{
  const AttentionStrip(this.state,{super.key,this.review=true});
  final AppState state;
  final bool review;
  @override
  Widget build(BuildContext context)=>ListenableBuilder(listenable:state,builder:(context,_){
    final count=pickupCount(state);
    final cs=Theme.of(context).colorScheme;
    Widget link(IconData icon,String label,WidgetBuilder page)=> Expanded(child: TextButton.icon(
      onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:page)),
      icon:Icon(icon,size:18),label:Text(label),style:TextButton.styleFrom(padding:const EdgeInsets.symmetric(horizontal:4))));
    final pending=review?state.pendingReviewCount:0;
    if(pending+count==0)return const SizedBox.shrink();
    return Material(color:cs.primaryContainer.withValues(alpha:.44),borderRadius:BorderRadius.circular(16),child:Row(children:[
      if(pending>0)link(Icons.fact_check_outlined,'待核对 $pending',(_)=>ReconcilePage(state:state)),
      if(count>0)link(Icons.inventory_2_outlined,'待取件 $count',(_)=>PersonalExtrasPage(state:state,initialTab:2)),
    ]));
  });
}
