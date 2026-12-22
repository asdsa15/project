import 'package:flutter/material.dart';

import '../services/app_state.dart';
import 'family_chat_page.dart';

/// v1.7：家庭留言板（旧入口）已并入独立全屏的 [FamilyChatPage]。
///
/// 保留原构造器签名以兼容既有调用方：打开本页即进入家庭聊天。
class FamilyBoardPage extends StatelessWidget {
  final AppState state;

  const FamilyBoardPage({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    return FamilyChatPage(state: state);
  }
}
