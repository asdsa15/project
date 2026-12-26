/**
 * LifeOS §6 混合记忆系统（迁移、候选抽取、风险分层、冲突审核、排序召回与彻底遗忘）
 *
 * 严格遵循文首第 1、2 条与 §6：
 *  - 健康、证件、敏感保单：永远禁止写入或召回，明确要求记住也不能覆盖。
 *  - 财务状况和情绪：禁止从对话自动推断入库。
 *  - 精确住址、行踪规律：不得作为低风险普通口味偏好自动保存。
 *  - 低风险白名单（称呼、饮食口味、饮品偏好、表达偏好等）：仅在开关开启时可 auto 保存，带轻提示与撤销。
 *  - 中风险（工作、目标、家庭关系等）：进入 pending 批量确认，未确认前不召回、不覆盖旧事实。
 *  - 纯聊天、助手猜测、工具文本、转述、引用、玩笑、反讽、第三人信息一律排除。
 *  - “忘掉 X”支持先预览范围、确认后彻底清除内容、历史版本、索引/缓存与待处理任务，并记录 tombstone 供备份恢复重放。
 */
import type Database from 'better-sqlite3';
import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import { bigramText } from '../db/fts.js';
import {
  checkMemoryBoundary,
  checkOutboundBoundary,
  FORBIDDEN_MEMORY_CATEGORIES,
  isAiFeatureEnabled,
  NO_AUTO_MEMORY_CATEGORIES,
} from './ai-boundary.js';
import { cancelOwnerJobs } from './ai-jobs.js';

type Db = Database.Database;

export type MemoryStatus = 'auto' | 'pending' | 'confirmed' | 'rejected';
export type MemoryRiskTier = 'low' | 'medium' | 'explicit_only' | 'forbidden';

export type HybridMemoryRow = {
  id: string;
  owner_id: string;
  content: string;
  category: string;
  source: string;
  status: MemoryStatus;
  confidence: number;
  source_type: string;
  evidence_ref: string | null;
  valid_from: string | null;
  supersedes_id: string | null;
  reinforce_count: number;
  last_used_at: string | null;
  active: number;
  expires_at: string | null;
  revoked_at: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

export const ExtractedMemoryCandidateSchema = z.object({
  content: z.string().trim().min(2).max(200),
  category: z.string().trim().min(1).max(30),
  confidence: z.number().min(0).max(1),
  evidence_ref: z.string().trim().min(1).max(300),
  expires_at: z.string().datetime({ offset: true }).nullable().optional(),
});
export type ExtractedMemoryCandidate = z.infer<typeof ExtractedMemoryCandidateSchema>;

const migratedDbs = new WeakSet<object>();

/** §6.1 幂等迁移 member_memories 新列及辅助表（不复活已撤销/已删除记录，旧记录标为 legacy_manual） */
export function ensureHybridMemorySchema(db: Db): void {
  if (migratedDbs.has(db)) return;
  const cols = (db.prepare(`PRAGMA table_info(member_memories)`).all() as Array<{ name: string }>).map((c) => c.name);
  if (cols.length > 0) {
    const addCol = (name: string, ddl: string) => {
      if (!cols.includes(name)) {
        db.exec(`ALTER TABLE member_memories ADD COLUMN ${name} ${ddl}`);
        cols.push(name);
      }
    };
    addCol('status', `TEXT NOT NULL DEFAULT 'confirmed'`);
    addCol('confidence', `REAL NOT NULL DEFAULT 1.0`);
    addCol('source_type', `TEXT NOT NULL DEFAULT 'legacy_manual'`);
    addCol('evidence_ref', `TEXT`);
    addCol('valid_from', `TEXT`);
    addCol('supersedes_id', `TEXT`);
    addCol('reinforce_count', `INTEGER NOT NULL DEFAULT 1`);
    addCol('last_used_at', `TEXT`);
  }

  db.exec(`
    CREATE TABLE IF NOT EXISTS ai_memory_watermarks (
      owner_id         TEXT NOT NULL,
      conversation_id  TEXT NOT NULL,
      last_message_id  TEXT,
      last_seq         INTEGER NOT NULL DEFAULT 0,
      enabled_since    TEXT NOT NULL,
      updated_at       TEXT NOT NULL,
      PRIMARY KEY (owner_id, conversation_id)
    );
    CREATE TABLE IF NOT EXISTS ai_memory_suppressions (
      id           TEXT PRIMARY KEY,
      owner_id     TEXT NOT NULL,
      evidence_ref TEXT NOT NULL,
      created_at   TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS ux_mem_supp_owner_ev ON ai_memory_suppressions(owner_id, evidence_ref);
    CREATE TABLE IF NOT EXISTS ai_memory_tombstones (
      id          TEXT PRIMARY KEY,
      owner_id    TEXT NOT NULL,
      keyword     TEXT NOT NULL,
      purged_ids  TEXT NOT NULL,
      created_at  TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_mem_tombstone_owner ON ai_memory_tombstones(owner_id, created_at);
  `);
  migratedDbs.add(db);
}

/* -------------------------------------------------------------------------- */
/* §6.2 风险分层与消息过滤                                                     */
/* -------------------------------------------------------------------------- */

/** 低风险白名单关键词（称呼、口味、饮品、作息/表达偏好） */
const LOW_RISK_PREF_RE =
  /(叫我|称呼我|喜欢吃|爱吃|不吃|忌口|不爱吃|偏爱|清淡|少油|少盐|不吃辣|微辣|重辣|喝咖啡|不加糖|无糖|半糖|少冰|去冰|热饮|喝茶|牛奶|豆浆|回答简洁|简洁一点|详细一点|少用表情|喜欢用)/i;

/** 精确住址/行踪规律（§6.2：不得当作普通口味偏好自动保存） */
const SENSITIVE_LOCATION_ROUTINE_RE =
  /(住址|住在|小区|栋\d|单元\d|室$|门牌号|每天\s*\d+点.*?(出门|回家|上班|下班)|行踪|经常去.*?(酒吧|医院|银行)|定位|经纬度)/i;

/** 财务状况/情绪（文首第 1 条：禁止自动推断入库） */
const FINANCE_OR_EMOTION_RE =
  /(月薪|年薪|工资|存款|负债|房贷|车贷|欠款|破产|财务自由|股票亏|基金亏|赚了|收入|好难过|好焦虑|好烦|很郁闷|崩溃|生气|委屈|开心极了|心情不好|情绪低落|压力好大|抑郁)/i;

/** 中风险（工作、目标、家庭关系） */
const MEDIUM_RISK_RE =
  /(工作|职业|公司|岗位|程序员|老师|医生|学生|专业|考研|考公|目标|计划今年|我老婆|我老公|我爸|我妈|我儿子|我女儿|家里有|孩子上|结婚)/i;

/** 应跳过抽取的消息模式：转述、引用、玩笑、反讽、第三人、纯提问、临时闲聊 */
const SKIP_MESSAGE_RE =
  /(^(?:听说|据说|我朋友|我同事|别人说|他喜欢|她喜欢|我爸喜欢|我妈喜欢|我老公喜欢|我老婆喜欢|哈哈哈|开玩笑|开个玩笑|逗你的|假装|如果我是|比如|举个例子)|(?:开玩笑的|哈哈哈哈|反讽|说反话|转述|引用一下|^[请问|怎么|为什么|帮我查|今天天气])|「[^」]{6,}」)/i;

/** 判断一条聊天消息是否适合进入自动记忆抽取 */
export function shouldSkipMessageForMemory(msg: {
  role: string;
  content: string;
  isPure?: boolean;
  mode?: string | null;
}): { skip: boolean; reason?: string } {
  if (msg.role !== 'user') return { skip: true, reason: 'not_user_message' };
  if (msg.isPure || msg.mode === 'pure' || msg.mode === 'direct') return { skip: true, reason: 'pure_mode' };
  const text = String(msg.content ?? '').trim();
  if (text.length < 4) return { skip: true, reason: 'too_short' };
  if (checkOutboundBoundary(text).blocked) return { skip: true, reason: 'boundary_blocked' };
  if (SKIP_MESSAGE_RE.test(text)) return { skip: true, reason: 'quote_joke_third_party' };
  if (/[？?]$/.test(text) && !/(记住|以后都|我喜欢|我不吃|叫我)/.test(text)) {
    return { skip: true, reason: 'question_only' };
  }
  return { skip: false };
}

/** 判定记忆候选的风险等级 */
export function classifyMemoryRisk(content: string, category?: string | null): MemoryRiskTier {
  const cat = String(category ?? '').trim().toLowerCase();
  if (checkMemoryBoundary(content, cat).blocked) return 'forbidden';
  if (cat && FORBIDDEN_MEMORY_CATEGORIES.has(cat)) return 'forbidden';
  if (cat && NO_AUTO_MEMORY_CATEGORIES.has(cat)) return 'explicit_only';
  if (FINANCE_OR_EMOTION_RE.test(content)) return 'explicit_only';
  if (SENSITIVE_LOCATION_ROUTINE_RE.test(content)) return 'medium';
  if (MEDIUM_RISK_RE.test(content) || cat === 'work' || cat === 'goal' || cat === 'family') return 'medium';
  if (LOW_RISK_PREF_RE.test(content) && (cat === '' || cat === 'preference' || cat === 'routine' || cat === 'other')) {
    return 'low';
  }
  return 'medium';
}

/* -------------------------------------------------------------------------- */
/* 重复与冲突检测                                                              */
/* -------------------------------------------------------------------------- */

function tokenSet(text: string): Set<string> {
  return new Set(bigramText(text).split(/\s+/).filter(Boolean));
}

function jaccardSimilarity(a: string, b: string): number {
  const sa = tokenSet(a);
  const sb = tokenSet(b);
  if (sa.size === 0 || sb.size === 0) return 0;
  let inter = 0;
  for (const t of sa) if (sb.has(t)) inter += 1;
  return inter / (sa.size + sb.size - inter);
}

const NEGATION_RE = /(不吃|不喝|不喜欢|不爱|不要|不加|戒掉|忌口|讨厌|拒绝|无糖|免)/;

function isOppositePolarity(a: string, b: string): boolean {
  const na = NEGATION_RE.test(a);
  const nb = NEGATION_RE.test(b);
  if (na === nb) return false;
  // 去掉否定词后检查主体是否重叠
  const strip = (s: string) => s.replace(/(不喜欢|不爱吃|不爱|不吃|不喝|不要|不加|喜欢吃|喜欢|爱吃|爱喝|讨厌|习惯|喝|吃|加)/g, '');
  const sa = tokenSet(strip(a));
  const sb = tokenSet(strip(b));
  if (sa.size === 0 || sb.size === 0) return false;
  let overlap = 0;
  for (const t of sa) if (sb.has(t)) overlap += 1;
  return overlap >= 1;
}

export type UpsertMemoryOutcome =
  | { action: 'blocked'; reason: string }
  | { action: 'skipped'; reason: string }
  | { action: 'reinforced'; memoryId: string; reinforceCount: number }
  | { action: 'conflict_pending'; memoryId: string; supersedesId: string }
  | { action: 'created'; memoryId: string; status: MemoryStatus };

/**
 * 写入一条经过抽取的记忆候选（遵守 §6.2 全部规则：边界检查、证据归属、抑制检查、去重/冲突、风险分层）。
 */
export function upsertExtractedMemory(
  db: Db,
  ownerId: string,
  rawCandidate: unknown,
  opts: {
    nowMs?: number;
    allowAutoSave?: boolean;
    verifyEvidenceExists?: (evidenceRef: string) => boolean;
  } = {},
): UpsertMemoryOutcome {
  ensureHybridMemorySchema(db);
  const parsed = ExtractedMemoryCandidateSchema.safeParse(rawCandidate);
  if (!parsed.success) return { action: 'skipped', reason: 'invalid_schema' };
  const cand = parsed.data;

  // 1) 证据核对（无证据或来源已删除不保存）
  if (opts.verifyEvidenceExists && !opts.verifyEvidenceExists(cand.evidence_ref)) {
    return { action: 'skipped', reason: 'evidence_missing' };
  }

  // 2) 检查是否已被撤销抑制（避免同一来源重复抽取）
  const suppressed = db
    .prepare(`SELECT 1 FROM ai_memory_suppressions WHERE owner_id = ? AND evidence_ref = ?`)
    .get(ownerId, cand.evidence_ref);
  if (suppressed) return { action: 'skipped', reason: 'evidence_suppressed' };

  // 3) 风险分级 & 硬边界拦截
  const risk = classifyMemoryRisk(cand.content, cand.category);
  if (risk === 'forbidden') return { action: 'blocked', reason: 'forbidden_category_or_content' };
  if (risk === 'explicit_only') return { action: 'blocked', reason: 'finance_or_emotion_no_auto' };

  const nowMs = opts.nowMs ?? Date.now();
  const now = new Date(nowMs).toISOString();

  // 4) 同成员内查找近似/冲突项
  const existingRows = db
    .prepare(
      `SELECT * FROM member_memories
        WHERE owner_id = ? AND deleted_at IS NULL AND active = 1 AND revoked_at IS NULL
          AND status IN ('auto','confirmed')
          AND (expires_at IS NULL OR expires_at > ?)`,
    )
    .all(ownerId, now) as HybridMemoryRow[];

  for (const row of existingRows) {
    if (isOppositePolarity(row.content, cand.content)) {
      // 冲突：新候选进入 pending 并指向旧事实，未确认前绝不覆盖旧事实
      const id = randomUUID();
      db.prepare(
        `INSERT INTO member_memories (
          id, owner_id, content, category, source, status, confidence, source_type,
          evidence_ref, valid_from, supersedes_id, reinforce_count, last_used_at,
          active, expires_at, revoked_at, created_at, updated_at, deleted_at
        ) VALUES (?, ?, ?, ?, 'auto_extract', 'pending', ?, 'chat_extract', ?, ?, ?, 1, NULL, 1, ?, NULL, ?, ?, NULL)`,
      ).run(
        id,
        ownerId,
        cand.content,
        cand.category,
        cand.confidence,
        cand.evidence_ref,
        now,
        row.id,
        cand.expires_at ?? null,
        now,
        now,
      );
      return { action: 'conflict_pending', memoryId: id, supersedesId: row.id };
    }
    const sim = jaccardSimilarity(row.content, cand.content);
    if (sim >= 0.72 || row.content === cand.content) {
      // 重复：仅增强已有条目
      const nextCount = Number(row.reinforce_count ?? 1) + 1;
      db.prepare(
        `UPDATE member_memories SET reinforce_count = ?, last_used_at = ?, updated_at = ? WHERE id = ? AND owner_id = ?`,
      ).run(nextCount, now, now, row.id, ownerId);
      return { action: 'reinforced', memoryId: row.id, reinforceCount: nextCount };
    }
  }

  // 5) 新增：仅低风险 + 显式开启 auto_save 时标为 auto，其余一律 pending
  const autoSaveEnabled = opts.allowAutoSave ?? isAiFeatureEnabled('auto_memory_save');
  const status: MemoryStatus = risk === 'low' && autoSaveEnabled ? 'auto' : 'pending';
  const id = randomUUID();
  db.prepare(
    `INSERT INTO member_memories (
      id, owner_id, content, category, source, status, confidence, source_type,
      evidence_ref, valid_from, supersedes_id, reinforce_count, last_used_at,
      active, expires_at, revoked_at, created_at, updated_at, deleted_at
    ) VALUES (?, ?, ?, ?, 'auto_extract', ?, ?, 'chat_extract', ?, ?, NULL, 1, NULL, 1, ?, NULL, ?, ?, NULL)`,
  ).run(
    id,
    ownerId,
    cand.content,
    cand.category,
    status,
    cand.confidence,
    cand.evidence_ref,
    now,
    cand.expires_at ?? null,
    now,
    now,
  );
  return { action: 'created', memoryId: id, status };
}

/** 列出待确认候选记忆（仅当前成员本人） */
export function listPendingMemoryCandidates(db: Db, ownerId: string): HybridMemoryRow[] {
  ensureHybridMemorySchema(db);
  return db
    .prepare(
      `SELECT * FROM member_memories
        WHERE owner_id = ? AND deleted_at IS NULL AND active = 1 AND status = 'pending'
        ORDER BY created_at DESC`,
    )
    .all(ownerId) as HybridMemoryRow[];
}

/** 确认一条候选记忆（若存在 supersedes_id，保留旧版本但将其标为失效 active=0） */
export function confirmMemoryCandidate(
  db: Db,
  ownerId: string,
  memoryId: string,
  nowMs: number = Date.now(),
): boolean {
  ensureHybridMemorySchema(db);
  const now = new Date(nowMs).toISOString();
  return db.transaction(() => {
    const row = db
      .prepare(`SELECT * FROM member_memories WHERE id = ? AND owner_id = ? AND deleted_at IS NULL AND status = 'pending'`)
      .get(memoryId, ownerId) as HybridMemoryRow | undefined;
    if (!row) return false;
    // 确认前再次校验 §2 硬边界
    if (checkMemoryBoundary(row.content, row.category).blocked) return false;
    if (row.supersedes_id) {
      db.prepare(`UPDATE member_memories SET active = 0, updated_at = ? WHERE id = ? AND owner_id = ?`).run(
        now,
        row.supersedes_id,
        ownerId,
      );
    }
    db.prepare(`UPDATE member_memories SET status = 'confirmed', active = 1, updated_at = ? WHERE id = ? AND owner_id = ?`).run(
      now,
      memoryId,
      ownerId,
    );
    return true;
  })();
}

/** 拒绝一条候选记忆（并记录来源抑制，避免再次抽取） */
export function rejectMemoryCandidate(
  db: Db,
  ownerId: string,
  memoryId: string,
  nowMs: number = Date.now(),
): boolean {
  ensureHybridMemorySchema(db);
  const now = new Date(nowMs).toISOString();
  return db.transaction(() => {
    const row = db
      .prepare(`SELECT * FROM member_memories WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`)
      .get(memoryId, ownerId) as HybridMemoryRow | undefined;
    if (!row) return false;
    db.prepare(`UPDATE member_memories SET status = 'rejected', active = 0, revoked_at = ?, updated_at = ? WHERE id = ? AND owner_id = ?`).run(
      now,
      now,
      memoryId,
      ownerId,
    );
    if (row.evidence_ref) {
      db.prepare(`INSERT OR IGNORE INTO ai_memory_suppressions (id, owner_id, evidence_ref, created_at) VALUES (?, ?, ?, ?)`).run(
        randomUUID(),
        ownerId,
        row.evidence_ref,
        now,
      );
    }
    return true;
  })();
}

/** 撤销自动保存的记忆：立即停止召回，并抑制同一来源再次提取（§6.3） */
export function revokeAutoMemory(
  db: Db,
  ownerId: string,
  memoryId: string,
  nowMs: number = Date.now(),
): boolean {
  ensureHybridMemorySchema(db);
  const now = new Date(nowMs).toISOString();
  return db.transaction(() => {
    const row = db
      .prepare(`SELECT * FROM member_memories WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`)
      .get(memoryId, ownerId) as HybridMemoryRow | undefined;
    if (!row) return false;
    db.prepare(
      `UPDATE member_memories SET active = 0, revoked_at = ?, deleted_at = ?, updated_at = ? WHERE id = ? AND owner_id = ?`,
    ).run(now, now, now, memoryId, ownerId);
    if (row.evidence_ref) {
      db.prepare(`INSERT OR IGNORE INTO ai_memory_suppressions (id, owner_id, evidence_ref, created_at) VALUES (?, ?, ?, ?)`).run(
        randomUUID(),
        ownerId,
        row.evidence_ref,
        now,
      );
    }
    return true;
  })();
}

/* -------------------------------------------------------------------------- */
/* §6.3 排序召回与“忘掉 X”彻底清除 + 备份恢复重放                              */
/* -------------------------------------------------------------------------- */

/** 按成员权限过滤后，综合相关性、时效、置信度与重复强化排序召回（默认预算 800 字符） */
export function rankRecallableMemories(
  db: Db,
  ownerId: string,
  query: string,
  opts: { charBudget?: number; topK?: number; nowMs?: number } = {},
): HybridMemoryRow[] {
  ensureHybridMemorySchema(db);
  const nowMs = opts.nowMs ?? Date.now();
  const now = new Date(nowMs).toISOString();
  const charBudget = Math.max(100, opts.charBudget ?? 800);
  const topK = Math.max(1, opts.topK ?? 12);

  // 先按成员权限、状态（仅 auto/confirmed）、未过期、未撤销过滤
  const rows = db
    .prepare(
      `SELECT * FROM member_memories
        WHERE owner_id = ? AND deleted_at IS NULL AND active = 1 AND revoked_at IS NULL
          AND status IN ('auto','confirmed')
          AND (expires_at IS NULL OR expires_at > ?)`,
    )
    .all(ownerId, now) as HybridMemoryRow[];

  const safeRows = rows.filter(
    (r) => !FORBIDDEN_MEMORY_CATEGORIES.has(r.category) && checkOutboundBoundary(r.content).allowed,
  );
  const qTokens = tokenSet(query);

  const scored = safeRows.map((row) => {
    const rTokens = tokenSet(row.content);
    let overlap = 0;
    for (const t of qTokens) if (rTokens.has(t)) overlap += 1;
    const relevance = qTokens.size > 0 ? overlap / qTokens.size : 0.2;
    const ageDays = Math.max(0, (nowMs - Date.parse(row.updated_at || now)) / 86_400_000);
    const recency = 1 / (1 + ageDays / 30);
    const reinforce = Math.min(1, Math.log2(Math.max(1, Number(row.reinforce_count ?? 1)) + 1) / 3);
    const conf = Number.isFinite(row.confidence) ? row.confidence : 1;
    const score = relevance * 0.5 + recency * 0.2 + conf * 0.15 + reinforce * 0.15;
    return { row, score };
  });

  scored.sort((a, b) => b.score - a.score);
  const out: HybridMemoryRow[] = [];
  let usedChars = 0;
  for (const s of scored) {
    if (out.length >= topK) break;
    const len = s.row.content.length + 12;
    if (usedChars + len > charBudget && out.length > 0) continue;
    usedChars += len;
    out.push(s.row);
  }
  return out;
}

/** “忘掉 X”预览：展示将被彻底清除的记忆条数、历史版本数与说明 */
export function previewForgetMemory(
  db: Db,
  ownerId: string,
  keyword: string,
): {
  keyword: string;
  matchedMemories: Array<{ id: string; content: string; status: string; active: boolean }>;
  note: string;
} {
  ensureHybridMemorySchema(db);
  const kw = String(keyword ?? '').trim();
  if (!kw) return { keyword: '', matchedMemories: [], note: '请提供要遗忘的关键词。' };
  const allRows = db
    .prepare(`SELECT id, content, status, active FROM member_memories WHERE owner_id = ?`)
    .all(ownerId) as Array<{ id: string; content: string; status: string; active: number }>;
  const lower = kw.toLowerCase();
  const matched = allRows
    .filter((r) => r.content.toLowerCase().includes(lower))
    .map((r) => ({ id: r.id, content: r.content, status: r.status, active: r.active === 1 }));
  return {
    keyword: kw,
    matchedMemories: matched,
    note: '确认后将彻底删除上述记忆及其历史版本、取消未完成抽取任务并记录防复活删除标记；原聊天记录不会自动删除（保留无正文处理进度防止重放）。',
  };
}

/**
 * “忘掉 X”确认执行（§6.3）：
 *  - 硬删除本人所有匹配内容及历史版本；
 *  - 取消该成员未完成的记忆抽取任务；
 *  - 记录防复活 tombstone（备份恢复后可调用 replayMemoryTombstones 重放）；
 *  - 保留无正文的 watermark 进度以防重新抽取。
 */
export function executeForgetMemory(
  db: Db,
  ownerId: string,
  keyword: string,
  nowMs: number = Date.now(),
): { purgedCount: number; cancelledJobs: number; tombstoneId: string | null } {
  ensureHybridMemorySchema(db);
  const kw = String(keyword ?? '').trim();
  if (!kw) return { purgedCount: 0, cancelledJobs: 0, tombstoneId: null };
  const now = new Date(nowMs).toISOString();
  const lower = kw.toLowerCase();

  return db.transaction(() => {
    const rows = db
      .prepare(`SELECT id, content, evidence_ref FROM member_memories WHERE owner_id = ?`)
      .all(ownerId) as Array<{ id: string; content: string; evidence_ref: string | null }>;
    const toPurge = rows.filter((r) => r.content.toLowerCase().includes(lower));
    const purgedIds = toPurge.map((r) => r.id);

    for (const r of toPurge) {
      db.prepare(`DELETE FROM member_memories WHERE id = ? AND owner_id = ?`).run(r.id, ownerId);
      if (r.evidence_ref) {
        db.prepare(`INSERT OR IGNORE INTO ai_memory_suppressions (id, owner_id, evidence_ref, created_at) VALUES (?, ?, ?, ?)`).run(
          randomUUID(),
          ownerId,
          r.evidence_ref,
          now,
        );
      }
    }

    const cancelledJobs = cancelOwnerJobs(db, ownerId, { jobType: 'memory_extract', reason: 'forgotten_by_user', nowMs });
    const tombstoneId = randomUUID();
    db.prepare(
      `INSERT INTO ai_memory_tombstones (id, owner_id, keyword, purged_ids, created_at) VALUES (?, ?, ?, ?, ?)`,
    ).run(tombstoneId, ownerId, kw, JSON.stringify(purgedIds), now);

    return { purgedCount: purgedIds.length, cancelledJobs, tombstoneId };
  })();
}

/** 备份恢复后重放删除记录（§6.3：防止已遗忘内容复活） */
export function replayMemoryTombstones(db: Db): { replayedTombstones: number; purgedRows: number } {
  ensureHybridMemorySchema(db);
  const tombstones = db
    .prepare(`SELECT owner_id, keyword, purged_ids FROM ai_memory_tombstones`)
    .all() as Array<{ owner_id: string; keyword: string; purged_ids: string }>;
  let purgedRows = 0;
  db.transaction(() => {
    for (const t of tombstones) {
      let ids: string[] = [];
      try {
        const parsed = JSON.parse(t.purged_ids);
        if (Array.isArray(parsed)) ids = parsed.filter((x): x is string => typeof x === 'string');
      } catch { /* ignore */ }
      for (const id of ids) {
        purgedRows += db.prepare(`DELETE FROM member_memories WHERE id = ? AND owner_id = ?`).run(id, t.owner_id).changes;
      }
      if (t.keyword) {
        const rows = db
          .prepare(`SELECT id, content FROM member_memories WHERE owner_id = ?`)
          .all(t.owner_id) as Array<{ id: string; content: string }>;
        const lower = t.keyword.toLowerCase();
        for (const r of rows) {
          if (r.content.toLowerCase().includes(lower)) {
            purgedRows += db.prepare(`DELETE FROM member_memories WHERE id = ? AND owner_id = ?`).run(r.id, t.owner_id).changes;
          }
        }
      }
    }
  })();
  return { replayedTombstones: tombstones.length, purgedRows };
}
