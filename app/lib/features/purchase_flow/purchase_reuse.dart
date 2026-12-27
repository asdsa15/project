// F4「照上次买」的纯逻辑模型：解析最近一次采购记录，结合家庭购物清单快照
// 生成**本地草稿**（不写入、不网络）。UI 只负责展示与调用 ReuseDraft 的方法。
//
// 安全边界：
// - 草稿只含商品、规格（保留在标题文本）和数量，不读取/不携带金额、价格、凭证、
//   负责人、claimed_by、完成状态。
// - 买齐项原项已完成/不在/规格变化时默认不可直接复用，必须由用户明确勾选
//   「作为新项添加」；不会改动原项。
// - 部分买到的项（plan 3 / bought 2 / remaining 1）默认不选；只有用户显式填写
//   「本次待购总量」（如 3盒）且与清单已有数量的单位一致时，才按差额更新原项；
//   单位不同或无法解析时不换算，要求用户填写「本次新增数量」并另加一项。

import 'package:uuid/uuid.dart';

import '../../services/shopping_reuse_write.dart';
import 'purchase_flow_models.dart';

// ---------------------------------------------------------------------------
// 数量解析（保守）
// ---------------------------------------------------------------------------

/// 可解析的数量：`3盒` → (3, 盒)；`1.5 kg` → (1.5, kg)；`3` → (3, '')。
class ParsedQty {
  const ParsedQty(this.value, this.unit);

  final num value;

  /// 归一化单位：去空白、转小写。空串表示纯数字（无单位）。
  final String unit;

  @override
  bool operator ==(Object other) =>
      other is ParsedQty && other.value == value && other.unit == unit;

  @override
  int get hashCode => Object.hash(value, unit);

  @override
  String toString() => 'ParsedQty($value, $unit)';
}

final RegExp _kQtyPattern = RegExp(r'^(\d+(?:\.\d+)?)\s*([A-Za-z\u4e00-\u9fff]+)?$');

/// 保守解析数量文本：必须是「正数 + 可选单位」，单位只允许连续字母/汉字。
///
/// 不解析「约3盒」「3-4盒」「一盒」「3盒装多送1」等模糊/复合文本，返回 null，
/// 由调用方要求用户明确输入。单位只做小写与去空白归一化，不做任何换算
/// （`kg` 与 `斤`、`L` 与 `ml` 永远视为不同单位）。
ParsedQty? parseQtyText(String? raw) {
  if (raw == null) return null;
  final text = raw.trim();
  if (text.isEmpty) return null;
  final m = _kQtyPattern.firstMatch(text);
  if (m == null) return null;
  final value = num.tryParse(m.group(1)!);
  if (value == null || !value.isFinite || value <= 0) return null;
  final unit = (m.group(2) ?? '').trim().toLowerCase();
  return ParsedQty(value, unit);
}

String _compactQty(num value, String unit) => '${formatQty(value)}${unit.trim()}';

String _displayQty(num value, String unit) {
  final u = unit.trim();
  return u.isEmpty ? formatQty(value) : '${formatQty(value)} $u';
}

String _compactParsed(ParsedQty q) => _compactQty(q.value, q.unit);

String _displayParsed(ParsedQty q) => _displayQty(q.value, q.unit);

/// 数量末尾的单位（来自 qty_text 或 unit 字段）；无法识别时为空串。
String reuseUnitSuffix(RunItem item) {
  final parsed = parseQtyText(item.qtyText);
  if (parsed != null) return parsed.unit;
  return (item.unit ?? '').trim().toLowerCase();
}

// ---------------------------------------------------------------------------
// 替代品实际购得信息（来自小票 payload.items，仅用于显示与确认）
// ---------------------------------------------------------------------------

class SubstituteActual {
  const SubstituteActual({required this.title, required this.qtyText});

  final String title;
  final String qtyText;

  bool get isUsable => title.trim().isNotEmpty && qtyText.trim().isNotEmpty;
}

// ---------------------------------------------------------------------------
// 分类与原购物项状态
// ---------------------------------------------------------------------------

enum ReuseKind { bought, partial, remaining, substitute, extra, planned }

/// 采购行分类：服务端视图里结果主要在 `status`，`kind` 目前是 `planned`/`extra`；
/// 两者任一命中都按结果分类，兼容 `kind` 直接给结果值的情况。
ReuseKind reuseKindOf(RunItem item) {
  final status = item.status.trim().toLowerCase();
  final kind = item.kind.trim().toLowerCase();
  if (kind == 'extra' || status == 'extra') return ReuseKind.extra;
  if (status == 'substitute' || kind == 'substitute') return ReuseKind.substitute;
  if (status == 'partial' || kind == 'partial') return ReuseKind.partial;
  if (status == 'bought' || kind == 'bought') return ReuseKind.bought;
  if (status == 'remaining' || kind == 'remaining') return ReuseKind.remaining;
  return ReuseKind.planned;
}

enum ReuseOriginalState { active, missing, done, changed }

String normalizeReuseTitle(String raw) =>
    raw.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

bool _isDoneRow(Map<String, dynamic> row) =>
    row['is_done'] == true || row['is_done'] == 1 || row['is_done'] == '1';

String _rowId(Map<String, dynamic> row) => (row['id'] ?? '').toString().trim();

String _rowTitle(Map<String, dynamic> row) => (row['title'] ?? '').toString().trim();

String _rowQty(Map<String, dynamic> row) => (row['qty'] ?? '').toString().trim();

bool _isDeletedRow(Map<String, dynamic> row) {
  final deleted = (row['deleted_at'] ?? '').toString().trim();
  return deleted.isNotEmpty && deleted != 'null';
}

// ---------------------------------------------------------------------------
// 草稿行与校验结果
// ---------------------------------------------------------------------------

class ReuseLinePlan {
  const ReuseLinePlan({required this.ready, this.write, this.note, this.blocker});

  /// 当前输入是否足以生成一条可提交的写入。
  final bool ready;
  final ShoppingReuseWrite? write;

  /// 预览说明（勾选后将发生什么）。
  final String? note;

  /// 未就绪的原因 / 需要用户补充的输入。
  final String? blocker;
}

class ReuseDraftLine {
  const ReuseDraftLine({
    required this.item,
    required this.kind,
    required this.originalState,
    required this.newItemId,
    this.currentItemId,
    this.currentTitle,
    this.currentQtyText,
    this.substituteActual,
    this.selected = false,
    this.asNew = false,
    this.substituteConfirmed = false,
    this.totalInput = '',
    this.addedInput = '',
  });

  final RunItem item;
  final ReuseKind kind;
  final ReuseOriginalState originalState;

  /// 当前家庭清单里对应原项的 id / 标题 / 数量（原项缺失时为 null）。
  final String? currentItemId;
  final String? currentTitle;
  final String? currentQtyText;

  /// 替代品实际购得信息；为空表示未取到，不能确认规格因此不能勾选。
  final SubstituteActual? substituteActual;

  /// 首次生成本地草稿时固定的客户端 id，重试复用，避免重复新增。
  final String newItemId;

  /// 用户是否勾选本行。
  final bool selected;

  /// 原项不在/已完成/规格变化时，用户是否显式选择「作为新项添加」。
  final bool asNew;

  /// 用户是否已确认替代品的实际规格。
  final bool substituteConfirmed;

  /// partial/remaining/planned：用户显式填写的「本次待购总量」。
  final String totalInput;

  /// 单位不同/无法计算差额时，用户显式填写的「本次新增数量」。
  final String addedInput;

  ReuseDraftLine copyWith({
    bool? selected,
    bool? asNew,
    bool? substituteConfirmed,
    String? totalInput,
    String? addedInput,
  }) {
    return ReuseDraftLine(
      item: item,
      kind: kind,
      originalState: originalState,
      newItemId: newItemId,
      currentItemId: currentItemId,
      currentTitle: currentTitle,
      currentQtyText: currentQtyText,
      substituteActual: substituteActual,
      selected: selected ?? this.selected,
      asNew: asNew ?? this.asNew,
      substituteConfirmed: substituteConfirmed ?? this.substituteConfirmed,
      totalInput: totalInput ?? this.totalInput,
      addedInput: addedInput ?? this.addedInput,
    );
  }

  /// extra/substitute 永远新增；其余类型可能更新原项或按用户明确选择新增。
  bool get isAddOnlyKind =>
      kind == ReuseKind.extra || kind == ReuseKind.substitute;

  /// 原项不在/已完成/规格变化：勾选即表示用户明确选择「作为新项添加」。
  bool get needsAsNewChoice =>
      !isAddOnlyKind && originalState != ReuseOriginalState.active;

  ParsedQty? get existingParsed => parseQtyText(currentQtyText);

  ReuseLinePlan get plan => planReuseLine(this);

  /// 本条的数量是否无法用已有数量计算：单位不同/现有数量无法解析时，
  /// UI 需要展示「本次新增数量」输入框。
  bool get needsExplicitAddedInput {
    if (kind != ReuseKind.partial &&
        kind != ReuseKind.remaining &&
        kind != ReuseKind.planned) {
      return false;
    }
    if (originalState != ReuseOriginalState.active) return false;
    final existing = existingParsed;
    final total = parseQtyText(totalInput);
    if (existing == null) return true;
    return total != null && total.unit != existing.unit;
  }
}

String _inactiveReason(ReuseDraftLine line) {
  switch (line.originalState) {
    case ReuseOriginalState.missing:
      return '原购物项已不在家庭清单';
    case ReuseOriginalState.done:
      return '原购物项已完成';
    case ReuseOriginalState.changed:
      final now = (line.currentTitle ?? '').trim();
      return now.isEmpty || now == line.item.title.trim()
          ? '原购物项规格已变化'
          : '原购物项规格已变化（现为“$now”）';
    case ReuseOriginalState.active:
      return '';
  }
}

String _exampleQty(ReuseDraftLine line) {
  final suffix = reuseUnitSuffix(line.item);
  return suffix.isEmpty ? '3' : '3$suffix';
}

ReuseLinePlan _notReady(String blocker, {String? note}) =>
    ReuseLinePlan(ready: false, blocker: blocker, note: note);

ReuseLinePlan _ready(ShoppingReuseWrite write, {String? note}) =>
    ReuseLinePlan(ready: true, write: write, note: note);

/// 纯函数：计算某一行在当前输入下能否写入以及将写入什么。
ReuseLinePlan planReuseLine(ReuseDraftLine line) {
  final item = line.item;
  final title = item.title.trim();

  switch (line.kind) {
    case ReuseKind.extra:
      if (title.isEmpty) return _notReady('商品名称缺失');
      final rawQty = item.qtyText?.trim() ?? '';
      final suffix = reuseUnitSuffix(item);
      final qty = rawQty.isNotEmpty
          ? rawQty
          : (item.purchasedQty > 0
              ? _compactQty(item.purchasedQty, suffix)
              : _compactQty(item.plannedQty, suffix));
      if (qty.trim().isEmpty || qty.trim() == '0') {
        return _notReady('数量缺失，请手工添加');
      }
      return _ready(
        ShoppingReuseWrite(
          kind: ShoppingReuseWriteKind.add,
          id: line.newItemId,
          title: title,
          qty: qty,
        ),
        note: '新增临时加购“$title” × $qty（默认不选）',
      );

    case ReuseKind.substitute:
      final actual = line.substituteActual;
      if (actual == null || !actual.isUsable) {
        return _notReady('未能读取上次实际购得的替代品名称/数量，请手工添加');
      }
      if (!line.substituteConfirmed) {
        return _notReady('请先核对并勾选“已确认替代品规格”');
      }
      return _ready(
        ShoppingReuseWrite(
          kind: ShoppingReuseWriteKind.add,
          id: line.newItemId,
          title: actual.title.trim(),
          qty: actual.qtyText.trim(),
        ),
        note: '新增替代品“${actual.title.trim()}” × ${actual.qtyText.trim()}',
      );

    case ReuseKind.bought:
      if (title.isEmpty) return _notReady('商品名称缺失');
      final suffix = reuseUnitSuffix(item);
      final rawQty = item.qtyText?.trim() ?? '';
      final qty = rawQty.isNotEmpty
          ? rawQty
          : _compactQty(
              item.purchasedQty > 0 ? item.purchasedQty : item.plannedQty,
              suffix,
            );
      if (qty.trim().isEmpty || qty.trim() == '0') {
        return _notReady('数量缺失，请手工添加');
      }
      if (line.originalState == ReuseOriginalState.active) {
        final id = (line.currentItemId ?? '').trim();
        if (id.isEmpty) return _notReady('原购物项缺少标识，无法更新');
        return _ready(
          ShoppingReuseWrite(
            kind: ShoppingReuseWriteKind.update,
            id: id,
            title: title,
            qty: qty,
          ),
          note: '更新原购物项“$title”的数量为 $qty（保留现有认领）',
        );
      }
      if (!line.asNew) {
        return _notReady('${_inactiveReason(line)}；不会修改原项，如要复用请勾选“作为新项添加”');
      }
      return _ready(
        ShoppingReuseWrite(
          kind: ShoppingReuseWriteKind.add,
          id: line.newItemId,
          title: title,
          qty: qty,
        ),
        note: '新增“$title” × $qty（不改原项）',
      );

    case ReuseKind.partial:
    case ReuseKind.remaining:
    case ReuseKind.planned:
      if (title.isEmpty) return _notReady('商品名称缺失');
      final suffix = reuseUnitSuffix(item);
      final existing = parseQtyText(line.currentQtyText);

      if (line.originalState != ReuseOriginalState.active) {
        if (!line.asNew) {
          return _notReady(
            '${_inactiveReason(line)}；不会修改原项，如要复用请勾选“作为新项添加”',
          );
        }
        final total = parseQtyText(line.totalInput);
        if (line.totalInput.trim().isEmpty) {
          return _notReady('请填写本次要购买的总量，如 ${_exampleQty(line)}');
        }
        if (total == null) {
          return _notReady('本次要购买的总量请填写“数字+单位”，如 ${_exampleQty(line)}');
        }
        return _ready(
          ShoppingReuseWrite(
            kind: ShoppingReuseWriteKind.add,
            id: line.newItemId,
            title: title,
            qty: _compactParsed(total),
          ),
          note: '新增“$title” × ${_displayParsed(total)}（原项已变化，不改原项）',
        );
      }

      final existingId = (line.currentItemId ?? '').trim();
      if (existingId.isEmpty) return _notReady('原购物项缺少标识，无法更新');
      final existingDisplay = existing != null
          ? _displayParsed(existing)
          : ((line.currentQtyText ?? '').trim().isNotEmpty
              ? line.currentQtyText!.trim()
              : '未知数量');
      final total = parseQtyText(line.totalInput);

      if (line.totalInput.trim().isEmpty) {
        return _notReady(
          '清单已有 $existingDisplay 待购；请填写本次待购总量（如 ${_exampleQty(line)}）'
          '${line.kind == ReuseKind.partial ? '，才会补差额' : '，如需增加'}',
        );
      }
      if (total == null) {
        return _notReady('本次待购总量请填写“数字+单位”，如 ${_exampleQty(line)}');
      }

      final unitMismatch = existing == null || existing.unit != total.unit;
      if (unitMismatch) {
        final added = parseQtyText(line.addedInput);
        if (line.addedInput.trim().isEmpty) {
          return _notReady(
            existing == null
                ? '原项现有数量无法解析，不猜单位；请填写本次要新增的数量（不改原项）'
                : '单位不同（原项 $existingDisplay，本次 ${_displayParsed(total)}），不换算；'
                    '请填写本次要新增的数量（将另加一项，不改原项）',
          );
        }
        if (added == null) {
          return _notReady('本次新增数量请填写“数字+单位”，如 2${existing?.unit ?? suffix}');
        }
        return _ready(
          ShoppingReuseWrite(
            kind: ShoppingReuseWriteKind.add,
            id: line.newItemId,
            title: title,
            qty: _compactParsed(added),
          ),
          note: '新增“$title” × ${_displayParsed(added)}（不改原项、不合并不同单位）',
        );
      }

      final delta = total.value - existing.value;
      final rounded = (delta * 1000).round() / 1000;
      if (rounded <= 0) {
        return _notReady(
          rounded == 0
              ? '清单已有 $existingDisplay 待购，无需补差额'
              : '总量低于已有待购量；如要减少，请直接在家庭清单修改',
        );
      }
      return _ready(
        ShoppingReuseWrite(
          kind: ShoppingReuseWriteKind.update,
          id: existingId,
          title: title,
          qty: _compactParsed(total),
        ),
        note: '已有 $existingDisplay 待购，补差额 ${_displayQty(rounded, existing.unit)}，'
            '更新为 ${_displayParsed(total)}（保留现有认领）',
      );
  }
}

// ---------------------------------------------------------------------------
// 草稿
// ---------------------------------------------------------------------------

class ReuseDraft {
  const ReuseDraft({
    required this.run,
    required this.baseFingerprint,
    required this.lines,
    required this.familySnapshot,
  });

  final ShoppingRun run;

  /// 生成草稿时的家庭购物清单快照指纹；提交时再次比对，变化即要求重新预览。
  final String baseFingerprint;
  final List<ReuseDraftLine> lines;
  final List<Map<String, dynamic>> familySnapshot;

  /// 根据最近采购记录 + 当前家庭购物清单快照生成**本地草稿**。
  ///
  /// [idGenerator] 供测试固定新增项 id；默认 UUID v4。
  factory ReuseDraft.fromRun(
    ShoppingRun run,
    List<Map<String, dynamic>> familyShopping, {
    Map<String, SubstituteActual> substituteActuals = const {},
    String Function()? idGenerator,
  }) {
    final gen = idGenerator ?? () => const Uuid().v4();
    final snapshot = <Map<String, dynamic>>[
      for (final row in familyShopping) Map<String, dynamic>.from(row),
    ];
    final byId = <String, Map<String, dynamic>>{
      for (final row in snapshot)
        if (_rowId(row).isNotEmpty && !_isDeletedRow(row)) _rowId(row): row,
    };

    final lines = <ReuseDraftLine>[];
    for (final item in run.items) {
      final kind = reuseKindOf(item);
      var state = ReuseOriginalState.missing;
      String? currentId;
      String? currentTitle;
      String? currentQtyText;
      if (kind != ReuseKind.extra && kind != ReuseKind.substitute) {
        final shoppingId = (item.shoppingItemId ?? '').trim();
        final row = shoppingId.isEmpty ? null : byId[shoppingId];
        if (row != null) {
          currentId = _rowId(row);
          currentTitle = _rowTitle(row);
          currentQtyText = _rowQty(row);
          if (_isDoneRow(row)) {
            state = ReuseOriginalState.done;
          } else if (normalizeReuseTitle(currentTitle) !=
              normalizeReuseTitle(item.title)) {
            state = ReuseOriginalState.changed;
          } else {
            state = ReuseOriginalState.active;
          }
        }
      }
      lines.add(
        ReuseDraftLine(
          item: item,
          kind: kind,
          originalState: state,
          newItemId: gen(),
          currentItemId: currentId,
          currentTitle: currentTitle,
          currentQtyText: currentQtyText,
          substituteActual: substituteActuals[item.id],
          // 买齐项且原项仍可更新时默认勾选，方便一键“照上次买”；
          // 其余类型默认不选（partial 需显式填总量、替代需确认、加购不默认选）。
          selected: kind == ReuseKind.bought &&
              state == ReuseOriginalState.active,
        ),
      );
    }

    return ReuseDraft(
      run: run,
      baseFingerprint: shoppingListFingerprint(snapshot),
      lines: lines,
      familySnapshot: snapshot,
    );
  }

  ReuseDraftLine? lineById(String runItemId) {
    for (final line in lines) {
      if (line.item.id == runItemId) return line;
    }
    return null;
  }

  ReuseDraft replace(ReuseDraftLine next) => ReuseDraft(
        run: run,
        baseFingerprint: baseFingerprint,
        lines: [for (final l in lines) l.item.id == next.item.id ? next : l],
        familySnapshot: familySnapshot,
      );

  ReuseDraft updateLine(
    String runItemId,
    ReuseDraftLine Function(ReuseDraftLine line) change,
  ) {
    final line = lineById(runItemId);
    if (line == null) return this;
    return replace(change(line));
  }

  /// 当前勾选且真正可写入的行（每行只取一条，且对目标 id 去重，防止重复写）。
  List<ReuseDraftLine> get selectedReadyLines => <ReuseDraftLine>[
        for (final line in lines)
          if (_lineWouldWrite(line)) line,
      ];

  bool _lineWouldWrite(ReuseDraftLine line) {
    if (!line.selected) return false;
    if (line.needsAsNewChoice && !line.asNew) return false;
    if (line.kind == ReuseKind.substitute && !line.substituteConfirmed) {
      return false;
    }
    final plan = line.plan;
    return plan.ready && plan.write != null;
  }

  /// 本次确认将写入的指令：只包含勾选且完成必要确认的行，按目标 id 去重。
  List<ShoppingReuseWrite> selectedWrites() {
    final seen = <String>{};
    final out = <ShoppingReuseWrite>[];
    for (final line in lines) {
      if (!_lineWouldWrite(line)) continue;
      final write = line.plan.write!;
      if (seen.add(write.id)) out.add(write);
    }
    return out;
  }

  List<String> previewEffects() {
    final beforeQty = <String, String>{
      for (final row in familySnapshot) _rowId(row): _rowQty(row),
    };
    final out = <String>[];
    for (final write in selectedWrites()) {
      if (write.isUpdate) {
        final before = beforeQty[write.id] ?? '';
        out.add(
          '更新「${write.title}」：数量 ${before.isEmpty ? '（空）' : before} → ${write.qty}（保留当前认领）',
        );
      } else {
        out.add('新增「${write.title}」× ${write.qty}');
      }
    }
    return out;
  }

  String get previewHeader {
    final writes = selectedWrites();
    if (writes.isEmpty) return '尚未勾选要复用的商品';
    final updates = writes.where((w) => w.isUpdate).length;
    final adds = writes.length - updates;
    return '将添加到家庭共享购物清单：更新 $updates 项、新增 $adds 项';
  }
}

// ---------------------------------------------------------------------------
// 差异（中途家人修改清单时提示重新预览）
// ---------------------------------------------------------------------------

/// 对比两份家庭购物清单快照，给出人能读懂的差异；无差异返回空列表。
List<String> shoppingListDiff(
  List<Map<String, dynamic>> before,
  List<Map<String, dynamic>> after,
) {
  final b = <String, Map<String, dynamic>>{
    for (final r in before)
      if (_rowId(r).isNotEmpty) _rowId(r): r,
  };
  final a = <String, Map<String, dynamic>>{
    for (final r in after)
      if (_rowId(r).isNotEmpty) _rowId(r): r,
  };
  final out = <String>[];
  for (final id in a.keys) {
    if (!b.containsKey(id)) out.add('新增「${_rowTitle(a[id]!)}」');
  }
  for (final id in b.keys) {
    if (!a.containsKey(id)) {
      out.add('移除「${_rowTitle(b[id]!)}」');
      continue;
    }
    final x = b[id]!;
    final y = a[id]!;
    if (shoppingListFingerprint([x]) == shoppingListFingerprint([y])) {
      continue;
    }
    final parts = <String>[];
    if (_rowTitle(x) != _rowTitle(y)) {
      parts.add('名称由「${_rowTitle(x)}」改为「${_rowTitle(y)}」');
    }
    if (_rowQty(x) != _rowQty(y)) {
      parts.add('「${_rowTitle(y)}」数量 ${_rowQty(x).isEmpty ? '（空）' : _rowQty(x)} → '
          '${_rowQty(y).isEmpty ? '（空）' : _rowQty(y)}');
    }
    if (_isDoneRow(x) != _isDoneRow(y)) {
      parts.add('「${_rowTitle(y)}」${_isDoneRow(y) ? '已完成' : '恢复为待购'}');
    }
    if ((x['claimed_by'] ?? '').toString() !=
        (y['claimed_by'] ?? '').toString()) {
      parts.add('「${_rowTitle(y)}」认领已变化');
    }
    if (_isDeletedRow(x) != _isDeletedRow(y)) {
      parts.add('「${_rowTitle(y)}」删除状态已变化');
    }
    if (parts.isEmpty) parts.add('「${_rowTitle(y)}」已变化');
    out.add(parts.join('，'));
  }
  return out;
}
