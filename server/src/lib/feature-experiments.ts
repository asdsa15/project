/**
 * §10.6 功能注册表 · 实验范围（feature_experiments）
 *
 * 管理员可把某个功能设为：
 *  - off      下架/停用：对所有成员不生效（外部调用/定时任务暂停，数据与导出保留）
 *  - self     仅管理员自己试用
 *  - selected 指定家庭成员可用
 *  - family   全家开放
 *
 * 默认策略分两类（见 FEATURE_EXPERIMENT_DEFAULT_ON_IDS / FEATURE_WRITE_EXPERIMENT_IDS）：
 *  - 存量能力（同步/搜索/来源抓取等）表中没有记录 = 默认开启，保持旧客户端与既有测试兼容；
 *  - 本轮新增写能力（v2.5.17 之后新增的写端点，或旧端点上新增的显式载荷/能力头）表中没有记录 = 默认关闭，
 *    必须先由管理员按 self / selected / family 显式开启；关闭时统一 403 feature_disabled，且不落库、不改状态。
 *    旧客户端原有的写端点与旧 payload 不因这些开关而改变（v2.5.17 回归测试见 test/write-feature-gates.test.ts）。
 * 两类功能一旦有显式记录都按范围收敛；"重开回到原状态"对存量是 family 或删除记录，对写入口必须显式开启。
 */
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { HttpError } from './sync.js';

/** 存量功能（未配置默认开启，兼容旧客户端；不得因 §6.3 改动而改变默认值） */
export const FEATURE_EXPERIMENT_DEFAULT_ON_IDS = [
  'sources.fetch',
  'ai.web',
  'search.external',
  'briefing.external',
  'offsite',
  'weekly_ai',
] as const;

/** 本轮新增写能力（未配置默认关闭；须管理员显式开启；具体触发条件见 requiredWriteExperimentId） */
export const FEATURE_WRITE_EXPERIMENT_IDS = [
  'purchase_flow.write',
  'receipt.write',
  'import.commit',
  'payment_events.write',
  'ai.write',
] as const;

/** 服务端已登记的可实验功能 ID（与功能注册表文档一致） */
export const FEATURE_EXPERIMENT_IDS = [
  ...FEATURE_EXPERIMENT_DEFAULT_ON_IDS,
  ...FEATURE_WRITE_EXPERIMENT_IDS,
] as const;

export type FeatureExperimentId = (typeof FEATURE_EXPERIMENT_IDS)[number];
export type WriteFeatureExperimentId = (typeof FEATURE_WRITE_EXPERIMENT_IDS)[number];

export const EXPERIMENT_SCOPES = ['off', 'self', 'selected', 'family'] as const;
export type ExperimentScope = (typeof EXPERIMENT_SCOPES)[number];

export type FeatureExperimentRow = {
  feature_id: string;
  scope: ExperimentScope;
  member_ids_json: string;
  updated_by: string | null;
  updated_at: string;
};

export type FeatureExperimentResolution = {
  feature_id: string;
  /** 是否在 feature_experiments 中有显式配置（false = 走该功能 ID 的默认策略） */
  configured: boolean;
  /** 该功能 ID 未配置时的默认值：存量为 true，本轮新增写入口为 false */
  default_enabled: boolean;
  scope: ExperimentScope | 'default';
  enabled: boolean;
  exposed: boolean;
  updated_by: string | null;
  updated_at: string | null;
};

export function isKnownFeatureExperimentId(id: string): id is FeatureExperimentId {
  return (FEATURE_EXPERIMENT_IDS as readonly string[]).includes(id);
}

/** 未配置时的默认值：只有登记在存量清单里的 ID 默认开启；未知 ID 与新增写入口一律按关闭处理（fail-closed）。 */
export function isDefaultEnabledFeatureExperiment(id: string): boolean {
  return (FEATURE_EXPERIMENT_DEFAULT_ON_IDS as readonly string[]).includes(id);
}

export function parseExperimentMemberIds(raw: unknown): string[] {
  if (Array.isArray(raw)) {
    return raw.filter((v): v is string => typeof v === 'string' && v.trim().length > 0).map((v) => v.trim());
  }
  if (typeof raw !== 'string' || raw.trim() === '') return [];
  try {
    const decoded = JSON.parse(raw);
    if (!Array.isArray(decoded)) return [];
    return decoded
      .filter((v): v is string => typeof v === 'string' && v.trim().length > 0)
      .map((v) => v.trim());
  } catch {
    return [];
  }
}

export function getFeatureExperimentRow(db: Database.Database, featureId: string): FeatureExperimentRow | undefined {
  return db.prepare(`SELECT * FROM feature_experiments WHERE feature_id = ?`).get(featureId) as
    | FeatureExperimentRow
    | undefined;
}

/**
 * 计算某功能对某成员的最终生效状态。
 *  - 无记录 → 按 ID 的默认策略（存量开启 / 新增写入口关闭，configured=false，default_enabled 给出默认值）；
 *  - off → 所有人不可用；family → 所有人可用；self → 仅 updated_by（设置者本人）可用；
 *  - selected → 仅 member_ids_json 列出的成员可用。
 */
export function resolveFeatureExperiment(
  db: Database.Database,
  featureId: string,
  memberId: string | null | undefined,
): FeatureExperimentResolution {
  const row = getFeatureExperimentRow(db, featureId);
  if (!row) {
    const defaultEnabled = isDefaultEnabledFeatureExperiment(featureId);
    return {
      feature_id: featureId,
      configured: false,
      default_enabled: defaultEnabled,
      scope: 'default',
      enabled: defaultEnabled,
      exposed: defaultEnabled,
      updated_by: null,
      updated_at: null,
    };
  }
  const scope = row.scope;
  let enabled = false;
  if (scope === 'family') enabled = true;
  else if (scope === 'off') enabled = false;
  else if (scope === 'self') enabled = Boolean(memberId) && row.updated_by === memberId;
  else if (scope === 'selected') enabled = Boolean(memberId) && parseExperimentMemberIds(row.member_ids_json).includes(memberId!);
  return {
    feature_id: featureId,
    configured: true,
    default_enabled: isDefaultEnabledFeatureExperiment(featureId),
    scope,
    enabled,
    exposed: enabled,
    updated_by: row.updated_by,
    updated_at: row.updated_at,
  };
}

/** 便捷布尔判断：成员当前是否可使用该功能（用于外部调用/定时任务路径）。 */
export function isFeatureEnabledForMember(
  db: Database.Database,
  featureId: string,
  memberId: string | null | undefined,
): boolean {
  return resolveFeatureExperiment(db, featureId, memberId).enabled;
}

/** 某成员的有效功能表（feature_id → 是否可用），所有已登记功能都给出取值。 */
export function effectiveFeatureMap(db: Database.Database, memberId: string | null | undefined): Record<string, boolean> {
  const out: Record<string, boolean> = {};
  for (const id of FEATURE_EXPERIMENT_IDS) {
    out[id] = resolveFeatureExperiment(db, id, memberId).enabled;
  }
  return out;
}

/** 管理员视角的原始配置（所有已登记功能；未配置的标 configured=false）。 */
export function listExperimentConfigs(db: Database.Database): Array<Record<string, unknown>> {
  return FEATURE_EXPERIMENT_IDS.map((id) => {
    const row = getFeatureExperimentRow(db, id);
    return {
      feature_id: id,
      configured: Boolean(row),
      default_enabled: isDefaultEnabledFeatureExperiment(id),
      scope: row ? row.scope : null,
      member_ids: row ? parseExperimentMemberIds(row.member_ids_json) : [],
      updated_by: row ? row.updated_by : null,
      updated_at: row ? row.updated_at : null,
    };
  });
}

/** 写入/更新实验范围（管理员操作；调用方负责 requireAdmin + 审计日志）。 */
export function setFeatureExperiment(
  db: Database.Database,
  featureId: string,
  input: { scope: unknown; memberIds?: unknown },
  updatedBy: string,
  nowIsoStr: string = nowIso(),
): FeatureExperimentRow {
  if (!isKnownFeatureExperimentId(featureId)) {
    throw new HttpError(400, 'invalid_body', `未知功能 ID：须为 ${FEATURE_EXPERIMENT_IDS.join(' / ')} 之一`);
  }
  const scope = typeof input.scope === 'string' && (EXPERIMENT_SCOPES as readonly string[]).includes(input.scope.trim())
    ? (input.scope.trim() as ExperimentScope)
    : null;
  if (!scope) throw new HttpError(400, 'invalid_body', `scope 必须是 ${EXPERIMENT_SCOPES.join(' / ')} 之一`);

  let memberIds: string[] = [];
  if (scope === 'selected') {
    const raw = input.memberIds;
    if (!Array.isArray(raw) || raw.some((v) => typeof v !== 'string')) {
      throw new HttpError(400, 'invalid_body', 'scope=selected 时 member_ids 必须是成员 ID 字符串数组');
    }
    memberIds = [...new Set(raw.map((v) => (v as string).trim()).filter((v) => v.length > 0))];
    if (memberIds.length === 0) {
      throw new HttpError(400, 'invalid_body', 'scope=selected 时至少选择一个家庭成员');
    }
    if (memberIds.length > 100) throw new HttpError(400, 'invalid_body', 'member_ids 最多 100 个');
    const stmt = db.prepare(`SELECT id FROM members WHERE id = ? AND deleted_at IS NULL`);
    const missing = memberIds.filter((id) => !stmt.get(id));
    if (missing.length > 0) {
      throw new HttpError(400, 'unknown_member', `member_ids 包含不存在的成员：${missing.slice(0, 3).join(', ')}`);
    }
  }

  db.prepare(
    `INSERT INTO feature_experiments (feature_id, scope, member_ids_json, updated_by, updated_at)
     VALUES (?, ?, ?, ?, ?)
     ON CONFLICT(feature_id) DO UPDATE SET
       scope = excluded.scope,
       member_ids_json = excluded.member_ids_json,
       updated_by = excluded.updated_by,
       updated_at = excluded.updated_at`,
  ).run(featureId, scope, JSON.stringify(memberIds), updatedBy, nowIsoStr);
  return getFeatureExperimentRow(db, featureId)!;
}

/** 格式化实验配置为对外 JSON。 */
export function presentExperiment(row: FeatureExperimentRow): Record<string, unknown> {
  return {
    feature_id: row.feature_id,
    scope: row.scope,
    member_ids: parseExperimentMemberIds(row.member_ids_json),
    updated_by: row.updated_by,
    updated_at: row.updated_at,
  };
}

/** 供外部调用路径使用的统一停用提示。 */
export function featureDisabledMessage(featureId: string): string {
  return `功能 ${featureId} 当前未对当前成员开放（管理员可在功能实验中调整范围）；已暂停新的外部调用，已有数据与导出保留`;
}

/* -------------------------------------------------------------------------- */
/* §6.3 本轮新增写入口的统一门禁（默认关闭）                                    */
/* -------------------------------------------------------------------------- */

function hasOwnField(body: unknown, key: string): boolean {
  return (
    Boolean(body) &&
    typeof body === 'object' &&
    !Array.isArray(body) &&
    Object.prototype.hasOwnProperty.call(body, key)
  );
}

/** 更新版客户端在旧端点启用新写能力时发送的显式能力头；值为下方某个 write id（单值，精确匹配）。 */
export const WRITE_FEATURE_HEADER = 'x-lifeos-write-feature';

function bodyHasAnyOwnField(body: unknown, keys: readonly string[]): boolean {
  return keys.some((key) => hasOwnField(body, key));
}

/** 旧 `/api/payment-events/:id/resolve` 上属于本轮新增“显式关联选择”的字段（v2.5.17 客户端只发 amount_cents）。 */
const RESOLVE_ASSOCIATION_FIELDS = [
  'association',
  'associate',
  'transaction_id',
  'associate_transaction_id',
  'create_new',
  'force_new',
  'associate_new',
  'associate_action',
] as const;

/** AI 收件箱提交 `edits[subItemId]` 中属于“显式关联选择”的字段（来自 ai-inbox.ts parseInboxAssociationChoice）。 */
const AI_INBOX_ASSOCIATION_FIELDS = [
  'associate_transaction_id',
  'transaction_id',
  'associate_new',
  'force_new',
  'associate_action',
] as const;

function aiInboxEditsHaveAssociationChoice(body: unknown): boolean {
  if (!body || typeof body !== 'object' || Array.isArray(body)) return false;
  const edits = (body as Record<string, unknown>).edits;
  if (!edits || typeof edits !== 'object' || Array.isArray(edits)) return false;
  for (const fields of Object.values(edits as Record<string, unknown>)) {
    if (fields && typeof fields === 'object' && !Array.isArray(fields) && bodyHasAnyOwnField(fields, AI_INBOX_ASSOCIATION_FIELDS)) {
      return true;
    }
  }
  return false;
}

function readWriteFeatureHeader(headers: unknown): WriteFeatureExperimentId | null {
  if (!headers || typeof headers !== 'object') return null;
  let raw: unknown;
  for (const [key, value] of Object.entries(headers as Record<string, unknown>)) {
    if (key.toLowerCase() === WRITE_FEATURE_HEADER) {
      raw = Array.isArray(value) ? value[0] : value;
      break;
    }
  }
  if (typeof raw !== 'string') return null;
  const value = raw.trim();
  return (FEATURE_WRITE_EXPERIMENT_IDS as readonly string[]).includes(value) ? (value as WriteFeatureExperimentId) : null;
}

/** 显式能力头只在该功能实际管辖的写入口上生效，避免误发/泄漏的头拦到无关请求。 */
function writeHeaderGovernsPath(featureId: WriteFeatureExperimentId, path: string): boolean {
  switch (featureId) {
    case 'purchase_flow.write':
      return (
        path === '/api/purchase-flow/shopping-runs' ||
        /^\/api\/purchase-flow\/shopping-runs\/[^/]+\/(?:match|shares)$/.test(path)
      );
    case 'receipt.write':
      return (
        path === '/api/purchase-flow/receipts/preview' ||
        path === '/api/purchase-flow/receipts/commit' ||
        path === '/api/receipts/commit'
      );
    case 'import.commit':
      return path === '/api/transactions/import' || path === '/api/transactions/import/preview';
    case 'payment_events.write':
      return /^\/api\/payment-events\/[^/]+\/resolve$/.test(path) || path === '/api/payment-events/batch-resolve';
    case 'ai.write':
      return path === '/api/ai/inbox/ingest' || /^\/api\/ai\/inbox\/[^/]+\/commit$/.test(path);
    default:
      return false;
  }
}

/**
 * 识别一次请求是否命中“本轮新增写能力”。纯函数，便于单测；app.ts 在 preValidation
 * （鉴权之后、业务处理器之前）调用，命中时再按成员范围校验，关闭时直接 403 feature_disabled，
 * 业务处理器不会执行（不落库、不改状态）。
 *
 * 触发条件（默认关闭只拦“真正新增的写能力”，不改变 v2.5.17 旧客户端行为）：
 *  1) v2.5.17 中不存在的整条新写端点：
 *     - POST /api/purchase-flow/shopping-runs/:run_id/shares → purchase_flow.write（分享授权；revoke 是纠错不拦）
 *     - POST /api/transactions/import/preview → import.commit（新增的服务端补导预览）
 *  2) v2.5.17 已存在的旧端点 + 本轮新增的显式载荷字段：
 *     - POST /api/transactions/import 带 associations → import.commit
 *     - POST /api/receipts/commit 带 association → receipt.write
 *     - POST /api/payment-events/:id/resolve 带 association/associate/transaction_id/associate_transaction_id/
 *       create_new/force_new/associate_new/associate_action → payment_events.write
 *     - POST /api/ai/inbox/:batchId/commit 的 edits[subItemId] 带 associate_transaction_id/transaction_id/
 *       associate_new/force_new/associate_action → ai.write
 *  3) 显式能力头 `X-LifeOS-Write-Feature: <write id>`（仅在旧端点 + 该功能管辖的路径上生效），供更新版客户端
 *     在“旧 payload 无法区分新旧客户端”的旧入口上主动声明走新能力：
 *       purchase_flow.write → POST /api/purchase-flow/shopping-runs、POST .../shopping-runs/:run_id/match
 *       receipt.write       → POST /api/purchase-flow/receipts/preview、POST /api/purchase-flow/receipts/commit、
 *                             POST /api/receipts/commit
 *       import.commit       → POST /api/transactions/import、POST /api/transactions/import/preview
 *       payment_events.write→ POST /api/payment-events/:id/resolve、POST /api/payment-events/batch-resolve
 *       ai.write            → POST /api/ai/inbox/ingest、POST /api/ai/inbox/:batchId/commit
 *
 * 旧客户端（v2.5.17）不带新字段、不发该头时，以上旧端点一律不被这些开关拦截：采购运行创建/匹配、
 * B2 回执预览/提交、账单导入、AI 投递与提交、支付事件 resolve、批量入账照旧进入业务校验。
 * 撤销/纠错（采购撤销、回执撤销、分享撤销/删除、AI 收件箱 undo、支付事件 unlink/restore）与全部只读 GET 永远不拦。
 */
export function requiredWriteExperimentId(
  method: string,
  rawUrl: string,
  body?: unknown,
  headers?: unknown,
): WriteFeatureExperimentId | null {
  if (method.toUpperCase() !== 'POST') return null;
  const path = (rawUrl.split('?')[0] ?? '').replace(/\/+$/, '') || '/';
  let featureId: WriteFeatureExperimentId | null = null;
  // 1) 整条新增端点（v2.5.17 路由表中不存在）
  if (/^\/api\/purchase-flow\/shopping-runs\/[^/]+\/shares$/.test(path)) featureId = 'purchase_flow.write';
  else if (path === '/api/transactions/import/preview') featureId = 'import.commit';
  // 2) 旧端点上的新显式载荷
  else if (path === '/api/transactions/import' && hasOwnField(body, 'associations')) featureId = 'import.commit';
  else if (path === '/api/receipts/commit' && hasOwnField(body, 'association')) featureId = 'receipt.write';
  else if (
    /^\/api\/payment-events\/[^/]+\/resolve$/.test(path) &&
    bodyHasAnyOwnField(body, RESOLVE_ASSOCIATION_FIELDS)
  ) {
    featureId = 'payment_events.write';
  } else if (/^\/api\/ai\/inbox\/[^/]+\/commit$/.test(path) && aiInboxEditsHaveAssociationChoice(body)) {
    featureId = 'ai.write';
  }
  if (featureId) return featureId;
  // 3) 更新版客户端显式能力头（旧端点旧 payload 上 opt-in）
  const headerFeature = readWriteFeatureHeader(headers);
  if (headerFeature && writeHeaderGovernsPath(headerFeature, path)) return headerFeature;
  return null;
}

/** 写入口门禁失败时的统一错误：403 feature_disabled，feature_id 顶层可见（由 app 的 error handler 展开 extra）。 */
export function assertWriteFeatureEnabled(
  db: Database.Database,
  featureId: WriteFeatureExperimentId,
  memberId: string | null | undefined,
): void {
  if (resolveFeatureExperiment(db, featureId, memberId).enabled) return;
  throw new HttpError(
    403,
    'feature_disabled',
    `功能 ${featureId} 当前未对当前成员开放（本轮新增写入口未配置时默认关闭，管理员可在功能实验中按 self / selected / family 开启）；本次请求已拒绝，未写入或修改任何数据；已有数据、只读历史与撤销、解除误关联等纠错仍可用`,
    { feature_id: featureId },
  );
}
