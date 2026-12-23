import 'package:flutter/material.dart';

import '../services/app_state.dart';

/// 根据成员 ID 从 AppState 解析最新的自定义昵称与自定义头像 URL。
/// 优先匹配 `currentMember` / `familyMembers`，找不到时回退到消息里记录的旧昵称。
({String name, String? avatarUrl}) resolveMemberDisplay(
  AppState? state, {
  String? memberId,
  String? fallbackName,
}) {
  final id = (memberId ?? '').trim();
  final fb = (fallbackName ?? '').trim();
  if (state != null && id.isNotEmpty) {
    final cur = state.currentMember;
    if (cur != null && (cur['id'] ?? '').toString().trim() == id) {
      final n = (cur['name'] ?? '').toString().trim();
      final a = (cur['avatar_url'] ?? '').toString().trim();
      return (
        name: n.isNotEmpty ? n : (fb.isNotEmpty ? fb : '成员'),
        avatarUrl: a.isNotEmpty ? a : null,
      );
    }
    for (final m in state.familyMembers) {
      if ((m['id'] ?? '').toString().trim() == id) {
        final n = (m['name'] ?? '').toString().trim();
        final a = (m['avatar_url'] ?? '').toString().trim();
        return (
          name: n.isNotEmpty ? n : (fb.isNotEmpty ? fb : '成员'),
          avatarUrl: a.isNotEmpty ? a : null,
        );
      }
    }
  }
  return (name: fb.isNotEmpty ? fb : '家人', avatarUrl: null);
}

/// 统一的家庭成员头像组件：有自定义头像时加载网络图片，缺省或加载失败回退到首字圆头像。
class MemberAvatar extends StatelessWidget {
  const MemberAvatar({
    super.key,
    required this.name,
    this.avatarUrl,
    this.state,
    this.radius = 18,
    this.backgroundColor,
    this.foregroundColor,
  });

  final String name;
  final String? avatarUrl;
  final AppState? state;
  final double radius;
  final Color? backgroundColor;
  final Color? foregroundColor;

  static const _palette = <Color>[
    Color(0xFF4F8EF7),
    Color(0xFFF59E0B),
    Color(0xFF10B981),
    Color(0xFFEC4899),
    Color(0xFF8B5CF6),
    Color(0xFF06B6D4),
  ];

  @override
  Widget build(BuildContext context) {
    final trimmed = name.trim();
    final baseColor = _palette[trimmed.hashCode.abs() % _palette.length];
    final bg = backgroundColor ?? baseColor.withValues(alpha: 0.2);
    final fg = foregroundColor ?? baseColor;
    final ch = trimmed.isNotEmpty ? String.fromCharCode(trimmed.runes.first) : '家';

    Widget fallback() => CircleAvatar(
      radius: radius,
      backgroundColor: bg,
      foregroundColor: fg,
      child: Text(
        ch,
        style: TextStyle(
          fontSize: (radius * 0.82).clamp(11.0, 22.0),
          fontWeight: FontWeight.w700,
        ),
      ),
    );

    final url = (avatarUrl ?? '').trim();
    final s = state;
    if (url.isEmpty || s == null || !s.isConfigured) {
      return fallback();
    }
    final resolved = s.client.absoluteUrl(url);
    return SizedBox(
      width: radius * 2,
      height: radius * 2,
      child: ClipOval(
        child: Image.network(
          resolved,
          headers: s.client.assetHeaders,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => fallback(),
        ),
      ),
    );
  }
}
