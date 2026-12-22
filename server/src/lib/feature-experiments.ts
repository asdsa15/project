/**
 * §10.6 功能注册表 · 实验范围（feature_experiments）
 *
 * 管理员可把某个功能设为：
 *  - off      下架/停用：对所有成员不生效（外部调用/定时任务暂停，数据与导出保留）
 *  - self     仅管理员自己试用
 *  - selected 指定家庭成员可用
 *  - family   全家开放
 *
 * 兼容性约定：**表中没有记录 = 该功能默认开启（存量行为不变）**；只有管理员显式写入记录后才按范围收敛。
 * 这样新增开关不会破坏已有同步/搜索/来源抓取等路径，且"重开回到原状态"只需改回 family 或删除记录。
 */
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { HttpError } from './sync.js';

/** 服务端已登记的可实验功能 ID（与功能注册表文档一致） */
export const FEATURE_EXPERIMENT_IDS = [
  'sources.fetch',
  'ai.web',
  'search.external',
  'briefing.external',
  'offsite',
  'weekly_ai',
] as const;

export type FeatureExperimentId = (typeof FEATURE_EXPERIMENT_IDS)[number];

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
  /** 是否在 feature_experiments 中有显式配置（false = 默认开启） */
  configured: boolean;
  scope: ExperimentScope | 'default';
  enabled: boolean;
  exposed: boolean;
  updated_by: string | null;
  updated_at: string | null;
};

export function isKnownFeatureExperimentId(id: string): id is FeatureExperimentId {
  return (FEATURE_EXPERIMENT_IDS as readonly string[]).includes(id);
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
 *  - 无记录 → 默认开启（configured=false）；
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
    return {
      feature_id: featureId,
      configured: false,
      scope: 'default',
      enabled: true,
      exposed: true,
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
