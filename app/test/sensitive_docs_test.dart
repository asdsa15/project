// LifeOS v1.6 证件/保单保险箱页面测试（fake service，不访问真实 API）。
//
// 覆盖：列表脱敏与到期状态、空态/错误态/重试、无密钥横幅、表单校验与创建后脱敏、
// reveal 二次确认 → 明文显示 → 30 秒自动隐藏 → 审计入口，以及窄屏无溢出冒烟。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/sensitive_docs_page.dart';
import 'package:lifeos_app/services/sensitive_docs_service.dart';

const String _docId = 'doc-1';
const String _fullDocNo = '110101199001011234';
const String _fullPolicyNo = 'P-2026-000088';
const String _fullNote = '受益人：张三；理赔电话 13800000000';

String _maskForTest(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return '';
  if (s.length <= 4) return '*' * s.length;
  if (s.length <= 8) return '${s.substring(0, 1)}****${s.substring(s.length - 1)}';
  return '${s.substring(0, 4)}${'*' * (s.length - 8)}${s.substring(s.length - 4)}';
}

class FakeSensitiveDocsApi implements SensitiveDocsApi {
  FakeSensitiveDocsApi({
    List<SensitiveDocItem>? items,
    this.status = const SensitiveVaultStatus(available: true, keyId: 'v1'),
  }) : items = [...?items];

  List<SensitiveDocItem> items;
  SensitiveVaultStatus status;
  Object? statusError;
  Object? listError;
  Object? revealError;
  Object? auditError;
  Object? createError;

  final List<String> revealIds = [];
  final List<String> revealPurposes = [];
  final List<SensitiveDocDraft> created = [];
  final List<String> deletedIds = [];
  final Map<String, SensitiveDocReveal> revealResults = {};
  final Map<String, List<SensitiveDocAuditItem>> audits = {};
  int _seq = 0;

  @override
  Future<SensitiveVaultStatus> getStatus() async {
    if (statusError != null) throw statusError!;
    return status;
  }

  @override
  Future<List<SensitiveDocItem>> listDocs({String? docType, String? query}) async {
    if (listError != null) throw listError!;
    return items.where((e) => docType == null || e.docType == docType).toList(growable: false);
  }

  @override
  Future<SensitiveDocItem> createDoc(SensitiveDocDraft draft) async {
    if (createError != null) throw createError!;
    created.add(draft);
    final docNo = draft.docNo.trim();
    final policyNo = draft.policyNo.trim();
    final item = SensitiveDocItem(
      id: 'new-${++_seq}',
      title: draft.title.trim(),
      docType: draft.docType,
      docNoMasked: _maskForTest(docNo),
      hasDocNo: docNo.isNotEmpty,
      policyNoMasked: _maskForTest(policyNo),
      hasPolicyNo: policyNo.isNotEmpty,
      hasNote: draft.note.trim().isNotEmpty,
      holder: draft.holder.trim(),
      issuer: draft.issuer.trim(),
      issuedAt: draft.issuedAt.trim().isEmpty ? null : draft.issuedAt.trim(),
      expiryDate: draft.expiryDate.trim().isEmpty ? null : draft.expiryDate.trim(),
      remindDays: draft.remindDays,
      expiryStatus: draft.expiryDate.trim().isEmpty ? 'none' : 'ok',
      createdAt: '2026-12-20T10:00:00.000Z',
      updatedAt: '2026-12-20T10:00:00.000Z',
    );
    items.insert(0, item);
    return item;
  }

  @override
  Future<SensitiveDocItem> updateDoc(String id, SensitiveDocDraft draft) async {
    if (createError != null) throw createError!;
    final idx = items.indexWhere((e) => e.id == id);
    final old = items[idx];
    final draftNo = draft.docNo.trim();
    final draftPolicy = draft.policyNo.trim();
    final updated = SensitiveDocItem(
      id: id,
      title: draft.title.trim(),
      docType: draft.docType,
      docNoMasked: draftNo.isEmpty ? old.docNoMasked : _maskForTest(draftNo),
      hasDocNo: old.hasDocNo || draftNo.isNotEmpty,
      policyNoMasked: draftPolicy.isEmpty ? old.policyNoMasked : _maskForTest(draftPolicy),
      hasPolicyNo: old.hasPolicyNo || draftPolicy.isNotEmpty,
      hasNote: old.hasNote || draft.note.trim().isNotEmpty,
      holder: draft.holder.trim(),
      issuer: draft.issuer.trim(),
      issuedAt: draft.issuedAt.trim().isEmpty ? null : draft.issuedAt.trim(),
      expiryDate: draft.expiryDate.trim().isEmpty ? null : draft.expiryDate.trim(),
      remindDays: draft.remindDays,
      expiryStatus: old.expiryStatus,
      daysToExpiry: old.daysToExpiry,
    );
    items[idx] = updated;
    return updated;
  }

  @override
  Future<void> deleteDoc(String id) async {
    deletedIds.add(id);
    items.removeWhere((e) => e.id == id);
  }

  @override
  Future<SensitiveDocReveal> revealDoc(String id, {String purpose = '本人在私密环境查看'}) async {
    revealIds.add(id);
    revealPurposes.add(purpose);
    if (revealError != null) throw revealError!;
    audits.putIfAbsent(id, () => []).insert(
      0,
      SensitiveDocAuditItem(
        id: 'audit-${audits[id]!.length + 1}',
        actorId: 'member-1',
        actorName: '张三',
        action: 'reveal',
        purpose: purpose,
        at: '2026-12-20T10:30:00.000Z',
      ),
    );
    return revealResults[id] ??
        const SensitiveDocReveal(
          id: _docId,
          docNo: _fullDocNo,
          policyNo: _fullPolicyNo,
          note: _fullNote,
          revealedAt: '2026-12-20T10:30:00.000Z',
          autoHideSeconds: 30,
          auditId: 'audit-1',
        );
  }

  @override
  Future<List<SensitiveDocAuditItem>> listAudit(String id) async {
    if (auditError != null) throw auditError!;
    return List<SensitiveDocAuditItem>.of(audits[id] ?? const []);
  }
}

SensitiveDocItem _idCardItem() => const SensitiveDocItem(
      id: _docId,
      title: '本人身份证',
      docType: 'id_card',
      docNoMasked: '1101**********1234',
      hasDocNo: true,
      hasNote: true,
      holder: '张三',
      issuer: '北京市公安局',
      issuedAt: '2020-01-01',
      expiryDate: '2027-01-01',
      remindDays: 30,
      expiryStatus: 'expiring',
      daysToExpiry: 12,
      createdAt: '2026-01-01T00:00:00.000Z',
      updatedAt: '2026-01-01T00:00:00.000Z',
    );

SensitiveDocItem _policyItem() => const SensitiveDocItem(
      id: 'doc-2',
      title: '家庭医疗险',
      docType: 'insurance_policy',
      docNoMasked: 'P-20**********0088',
      hasDocNo: true,
      policyNoMasked: 'P-20**********0088',
      hasPolicyNo: true,
      holder: '李四',
      issuer: '某保险公司',
      issuedAt: '2025-06-01',
      expiryDate: '2026-06-01',
      remindDays: 60,
      expiryStatus: 'expired',
      daysToExpiry: -5,
      createdAt: '2026-01-01T00:00:00.000Z',
      updatedAt: '2026-01-01T00:00:00.000Z',
    );

Widget _app(SensitiveDocsApi api) => MaterialApp(home: SensitiveDocsPage(api: api));

/// 页面里任何 Text / SelectableText / EditableText 都不得出现完整明文。
void _expectNoPlaintext(WidgetTester tester) {
  expect(find.textContaining(_fullDocNo), findsNothing);
  expect(find.textContaining(_fullPolicyNo), findsNothing);
  expect(find.textContaining('13800000000'), findsNothing);
  for (final w in tester.widgetList<Text>(find.byType(Text))) {
    final data = w.data ?? w.textSpan?.toPlainText() ?? '';
    expect(data.contains(_fullDocNo), isFalse, reason: '页面 Text 泄露了完整证件号：$data');
    expect(data.contains(_fullPolicyNo), isFalse, reason: '页面 Text 泄露了完整保单号：$data');
  }
}

void main() {
  testWidgets('列表只显示脱敏号码与到期状态 chip，不触发 reveal', (tester) async {
    final api = FakeSensitiveDocsApi(items: [_idCardItem(), _policyItem()]);
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();

    expect(find.text('证件与保单'), findsOneWidget);
    expect(find.byKey(const ValueKey('doc-card-doc-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('doc-card-doc-2')), findsOneWidget);
    expect(find.text('本人身份证'), findsOneWidget);
    expect(find.text('家庭医疗险'), findsOneWidget);
    expect(find.text('身份证'), findsWidgets);
    expect(find.text('保险保单'), findsWidgets);

    // 脱敏号码与状态
    expect(find.text('证件号 1101**********1234'), findsOneWidget);
    expect(find.text('保单号 P-20**********0088'), findsOneWidget);
    expect(find.text('到期状态：12 天后到期'), findsOneWidget);
    expect(find.text('到期状态：已过期 5 天'), findsOneWidget);
    expect(find.textContaining('含安全备注（已加密）'), findsOneWidget);
    expect(find.textContaining('持有人 张三'), findsOneWidget);
    expect(find.textContaining('共 2 条 · 仅脱敏显示'), findsOneWidget);
    expect(find.textContaining('已过期 1'), findsOneWidget);
    expect(find.textContaining('即将到期 1'), findsOneWidget);

    // 列表阶段既不显示明文，也不调用 reveal
    _expectNoPlaintext(tester);
    expect(api.revealIds, isEmpty);
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);
    // 生物识别现状如实标注
    expect(find.text(kSensitiveDocBiometricNotice), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('空态可见；无密钥时显示不可用横幅', (tester) async {
    final api = FakeSensitiveDocsApi(
      items: const [],
      status: const SensitiveVaultStatus(available: false),
    );
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sensitive-docs-empty')), findsOneWidget);
    expect(find.text('还没有证件或保单'), findsOneWidget);
    expect(find.byKey(const ValueKey('vault-unavailable-banner')), findsOneWidget);
    expect(find.textContaining('LIFEOS_VAULT_KEY'), findsOneWidget);
    expect(find.byKey(const ValueKey('sensitive-docs-add')), findsOneWidget);
  });

  testWidgets('错误态显示原因并可重试恢复', (tester) async {
    final api = FakeSensitiveDocsApi(items: [_idCardItem()])
      ..listError = SensitiveDocsApiException(503, '保险箱未配置加密密钥，暂不可用');
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();

    expect(find.text('加载失败'), findsOneWidget);
    expect(find.text('保险箱未配置加密密钥，暂不可用'), findsOneWidget);
    expect(find.byKey(const ValueKey('sensitive-docs-retry')), findsOneWidget);

    api.listError = null;
    await tester.tap(find.byKey(const ValueKey('sensitive-docs-retry')));
    await tester.pumpAndSettle();
    expect(find.text('本人身份证'), findsOneWidget);
    expect(find.text('加载失败'), findsNothing);
    _expectNoPlaintext(tester);
  });

  testWidgets('新增表单校验必填与日期格式；合法输入提交后列表只出现脱敏号码', (tester) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = FakeSensitiveDocsApi(items: const []);
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('sensitive-docs-add')));
    await tester.pumpAndSettle();
    expect(find.text('新增证件/保单'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);

    // 1) 全部留空直接保存 → 既校验证件号也校验标题，不调用 API
    await tester.ensureVisible(find.byKey(const ValueKey('form-save-btn')));
    await tester.tap(find.byKey(const ValueKey('form-save-btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('form-error')), findsOneWidget);
    expect(find.textContaining('请填写标题'), findsOneWidget);
    expect(find.textContaining('请填写证件号/保单号'), findsOneWidget);
    expect(api.created, isEmpty);

    // 2) 填标题但日期非法 → 日期校验失败
    await tester.enterText(find.byKey(const ValueKey('form-title')), '本人护照');
    await tester.enterText(find.byKey(const ValueKey('form-issuedAt')), '2026-13-40');
    await tester.ensureVisible(find.byKey(const ValueKey('form-save-btn')));
    await tester.tap(find.byKey(const ValueKey('form-save-btn')));
    await tester.pumpAndSettle();
    expect(find.textContaining('签发日期格式应为 YYYY-MM-DD'), findsOneWidget);
    expect(find.textContaining('请填写证件号/保单号'), findsOneWidget);
    expect(api.created, isEmpty);

    // 3) 到期日早于签发日 → 校验失败
    await tester.enterText(find.byKey(const ValueKey('form-issuedAt')), '2026-05-01');
    await tester.enterText(find.byKey(const ValueKey('form-expiryDate')), '2026-04-01');
    await tester.ensureVisible(find.byKey(const ValueKey('form-save-btn')));
    await tester.tap(find.byKey(const ValueKey('form-save-btn')));
    await tester.pumpAndSettle();
    expect(find.textContaining('到期日期不能早于签发日期'), findsOneWidget);
    expect(api.created, isEmpty);

    // 4) 填入合法数据（含敏感备注与证件号）并选择 90 天提醒
    await tester.enterText(find.byKey(const ValueKey('form-issuedAt')), '2026-05-01');
    await tester.enterText(find.byKey(const ValueKey('form-expiryDate')), '2036-05-01');
    await tester.enterText(find.byKey(const ValueKey('form-docNo')), _fullDocNo);
    await tester.enterText(find.byKey(const ValueKey('form-holder')), '张三');
    await tester.enterText(find.byKey(const ValueKey('form-note')), _fullNote);
    await tester.ensureVisible(find.byKey(const ValueKey('form-remind-90')));
    await tester.tap(find.byKey(const ValueKey('form-remind-90')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('form-save-btn')));
    await tester.tap(find.byKey(const ValueKey('form-save-btn')));
    await tester.pumpAndSettle();

    expect(api.created, hasLength(1));
    expect(api.created.single.title, '本人护照');
    expect(api.created.single.docNo, _fullDocNo);
    expect(api.created.single.note, _fullNote);
    expect(api.created.single.remindDays, 90);

    // 表单已关闭并刷新列表；列表只剩脱敏值
    expect(find.text('新增证件/保单'), findsNothing);
    expect(find.byKey(const ValueKey('doc-card-new-1')), findsOneWidget);
    expect(find.text('本人护照'), findsOneWidget);
    expect(find.textContaining(_maskForTest(_fullDocNo)), findsWidgets);
    _expectNoPlaintext(tester);
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);

    // 等 SnackBar 自动消失，避免遗留计时器
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('创建时服务端 503：表单内联显示错误、不关闭、不回退明文', (tester) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = FakeSensitiveDocsApi(items: const [])
      ..createError = SensitiveDocsApiException(503, '保险箱未配置加密密钥（LIFEOS_VAULT_KEY），拒绝保存');
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sensitive-docs-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('form-title')), '护照');
    await tester.enterText(find.byKey(const ValueKey('form-docNo')), _fullDocNo);
    await tester.ensureVisible(find.byKey(const ValueKey('form-save-btn')));
    await tester.tap(find.byKey(const ValueKey('form-save-btn')));
    await tester.pumpAndSettle();

    expect(find.text('新增证件/保单'), findsOneWidget);
    expect(find.byKey(const ValueKey('form-error')), findsOneWidget);
    expect(find.textContaining('拒绝保存'), findsOneWidget);
    expect(find.byKey(const ValueKey('doc-card-new-1')), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('查看明文：二次确认 → 显示 → 30 秒自动隐藏 → 审计入口只含动作元数据', (tester) async {
    final api = FakeSensitiveDocsApi(items: [_idCardItem()]);
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();
    _expectNoPlaintext(tester);

    // 取消确认不触发 reveal
    await tester.ensureVisible(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.tap(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.pumpAndSettle();
    expect(find.text(kSensitiveDocRevealConfirmText), findsOneWidget);
    expect(find.textContaining('页面内二次确认'), findsWidgets);
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.revealIds, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.revealIds, isEmpty);
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);

    // 确认后调用 reveal，明文出现并开始 30 秒倒计时
    await tester.tap(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-confirm-btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(api.revealIds, [_docId]);
    expect(api.revealPurposes.single, contains('本人在私密环境查看'));
    expect(api.revealPurposes.single, contains('本人身份证'));
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsOneWidget);
    expect(find.text(_fullDocNo), findsOneWidget);
    expect(find.text(_fullPolicyNo), findsOneWidget);
    expect(find.textContaining('13800000000'), findsOneWidget);
    expect(find.text('30 秒后自动隐藏'), findsOneWidget);

    // 10 秒后：剩 20 秒，仍显示
    await tester.pump(const Duration(seconds: 10));
    expect(find.text('20 秒后自动隐藏'), findsOneWidget);
    expect(find.text(_fullDocNo), findsOneWidget);

    // 再过 19 秒：剩 1 秒，仍显示
    await tester.pump(const Duration(seconds: 19));
    expect(find.text('1 秒后自动隐藏'), findsOneWidget);
    expect(find.text(_fullDocNo), findsOneWidget);

    // 满 30 秒：自动隐藏并清除内存中的明文
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);
    expect(find.text('30 秒后自动隐藏'), findsNothing);
    expect(find.byKey(const ValueKey('reveal-hidden-notice')), findsOneWidget);
    _expectNoPlaintext(tester);

    // 再推进 10 秒也不会重新出现
    await tester.pump(const Duration(seconds: 10));
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);
    _expectNoPlaintext(tester);

    // 审计记录入口：只展示动作元数据，不出现明文
    await tester.ensureVisible(find.byKey(const ValueKey('audit-btn-doc-1')));
    await tester.tap(find.byKey(const ValueKey('audit-btn-doc-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('audit-list')), findsOneWidget);
    expect(find.textContaining('访问审计 · 本人身份证'), findsOneWidget);
    expect(find.text('张三'), findsWidgets);
    expect(find.textContaining('用途：本人在私密环境查看：本人身份证'), findsOneWidget);
    // 审计面板里同样不得出现任何完整明文（_expectNoPlaintext 会扫描所有 Text）
    _expectNoPlaintext(tester);
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('audit-list')), findsNothing);
  });

  testWidgets('立即隐藏按钮可手动清除明文并停止倒计时', (tester) async {
    final api = FakeSensitiveDocsApi(items: [_idCardItem()]);
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-confirm-btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text(_fullDocNo), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('27 秒后自动隐藏'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('reveal-hide-btn')));
    await tester.tap(find.byKey(const ValueKey('reveal-hide-btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);
    _expectNoPlaintext(tester);
    // 原本的定时器已取消：推进 40 秒仍保持隐藏，也不会抛出定时器异常
    await tester.pump(const Duration(seconds: 40));
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);
    expect(find.byKey(const ValueKey('reveal-hidden-notice')), findsNothing);
  });

  testWidgets('reveal 失败显示内联错误且无明文；解码失败不显示任何内容', (tester) async {
    final api = FakeSensitiveDocsApi(items: [_idCardItem()])
      ..revealError = SensitiveDocsApiException(503, '保险箱未配置加密密钥，暂不可用');
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-confirm-btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('reveal-error')), findsOneWidget);
    expect(find.textContaining('保险箱未配置加密密钥，暂不可用'), findsOneWidget);
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);
    _expectNoPlaintext(tester);
    expect(api.revealIds, [_docId]);

    // 失败后可再次确认重试；这次服务端成功返回，明文正常显示
    api.revealError = null;
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-confirm-btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(api.revealIds, [_docId, _docId]);
    expect(find.byKey(const ValueKey('reveal-error')), findsNothing);
    expect(find.text(_fullDocNo), findsOneWidget);
    // 跑完 30 秒自动隐藏，确保没有遗留计时器
    await tester.pump(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(find.text(_fullDocNo), findsNothing);
  });

  testWidgets('窄屏 320x568：列表、脱敏标签、确认面板与明文面板不溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = FakeSensitiveDocsApi(items: [_idCardItem(), _policyItem()]);
    await tester.pumpWidget(_app(api));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('doc-card-doc-1')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-btn-doc-1')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text(kSensitiveDocRevealConfirmText), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('reveal-confirm-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reveal-confirm-btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byKey(const ValueKey('revealed-plaintext')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsOneWidget);

    // 走完倒计时
    await tester.pump(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('revealed-plaintext')), findsNothing);

    // 窄屏表单也可滚动打开、不溢出
    await tester.ensureVisible(find.byKey(const ValueKey('sensitive-docs-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sensitive-docs-add')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('新增证件/保单'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('form-save-btn')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byTooltip('关闭').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pumpAndSettle();
  });
}
