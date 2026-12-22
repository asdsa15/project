// LifeOS v1.7 polish-a —— 支付收件箱状态配色与「需要我处理 / 系统重试中」分组。
// 纯函数不依赖 BuildContext，页面渲染与单测共用。

import 'package:flutter/material.dart';

import '../services/payment_inbox_service.dart';

/// 收件箱事件对用户的含义（用于视觉分组，不改变服务端状态机）。
enum PaymentActionGroup {
  /// 需要我处理：补金额 / 确认入账 / 确认记录 / 忽略。
  needsMe,

  /// 系统重试中：自动扣款等金额已知、等待系统自动确认/重试的 pending 事件。
  systemRetrying,

  /// 已入账 / 已记录。
  settled,

  /// 已忽略。
  ignored,
}

/// 服务端 payment_events 仅有 pending / recorded / resolved / ignored 四态，
/// 没有独立的 retry 字段。这里把「自动扣款且金额已知、无需用户补录」的
/// pending 事件归为「系统重试中」，其余待处理（缺金额、待确认、待忽略）归为
/// 「需要我处理」，让用户在收件箱里一眼分清哪些要自己动手。
PaymentActionGroup paymentActionGroup(PaymentEventItem item) {
  switch (normalizePaymentStatus(item.status)) {
    case 'ignored':
      return PaymentActionGroup.ignored;
    case 'resolved':
    case 'recorded':
      return PaymentActionGroup.settled;
    case 'pending':
    default:
      if (item.kind == 'auto_debit' && item.amountCents != null && !item.needsAmount) {
        return PaymentActionGroup.systemRetrying;
      }
      return PaymentActionGroup.needsMe;
  }
}

String paymentActionGroupLabel(PaymentActionGroup group) {
  switch (group) {
    case PaymentActionGroup.needsMe:
      return '需要我处理';
    case PaymentActionGroup.systemRetrying:
      return '系统重试中';
    case PaymentActionGroup.settled:
      return '已处理';
    case PaymentActionGroup.ignored:
      return '已忽略';
  }
}

/// 分组辅助文案（仅用于待处理分组）。
String paymentActionGroupHint(PaymentActionGroup group, PaymentEventItem item) {
  switch (group) {
    case PaymentActionGroup.needsMe:
      if (item.awaitingAmount) return '金额待补，需要你确认';
      if (item.kind == 'internal_move') return '内部划转，等你确认记录';
      return '等你确认入账或忽略';
    case PaymentActionGroup.systemRetrying:
      return '等待系统自动确认，无需操作';
    case PaymentActionGroup.settled:
      return '已入账 / 已记录';
    case PaymentActionGroup.ignored:
      return '已忽略，可在列表中删除';
  }
}

/// 分组强调色（左边条 / 横幅）。
Color paymentActionGroupColor(PaymentActionGroup group) {
  switch (group) {
    case PaymentActionGroup.needsMe:
      return const Color(0xFFD97706);
    case PaymentActionGroup.systemRetrying:
      return const Color(0xFF2563EB);
    case PaymentActionGroup.settled:
      return const Color(0xFF059669);
    case PaymentActionGroup.ignored:
      return const Color(0xFF6B7280);
  }
}

Color paymentActionGroupBackground(PaymentActionGroup group) {
  switch (group) {
    case PaymentActionGroup.needsMe:
      return const Color(0xFFFFF7E6);
    case PaymentActionGroup.systemRetrying:
      return const Color(0xFFEFF6FF);
    case PaymentActionGroup.settled:
      return const Color(0xFFECFDF5);
    case PaymentActionGroup.ignored:
      return const Color(0xFFF3F4F6);
  }
}

IconData paymentActionGroupIcon(PaymentActionGroup group) {
  switch (group) {
    case PaymentActionGroup.needsMe:
      return Icons.assignment_ind_outlined;
    case PaymentActionGroup.systemRetrying:
      return Icons.sync;
    case PaymentActionGroup.settled:
      return Icons.check_circle_outline;
    case PaymentActionGroup.ignored:
      return Icons.visibility_off_outlined;
  }
}

/// 支付事件状态的配色（背景 / 前景），中文标签用 [paymentStatusLabel]。
({Color bg, Color fg}) paymentStatusColors(dynamic status) {
  switch (normalizePaymentStatus(status)) {
    case 'recorded':
      return (bg: const Color(0xFFE0F2FE), fg: const Color(0xFF0369A1));
    case 'resolved':
      return (bg: const Color(0xFFD1FAE5), fg: const Color(0xFF047857));
    case 'ignored':
      return (bg: const Color(0xFFE5E7EB), fg: const Color(0xFF4B5563));
    case 'pending':
    default:
      return (bg: const Color(0xFFFEF3C7), fg: const Color(0xFFB45309));
  }
}
