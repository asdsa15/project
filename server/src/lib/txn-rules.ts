/**
 * v16 批次 0.8：记账轻量规则（商户包含 X → 分类 Y）。
 *
 * - 单条件、无布尔组合、无正则；每条规则只做一个「包含」判断。
 * - 每个 owner 最多 20 条（含 disabled）。
 * - 匹配前统一 NFKC → 小写 → 折叠空白 → 去首尾空白。
 * - transactions 表没有 merchant 列：match_field='merchant' 时优先用显式传入的
 *   merchant 文本；没有时回退为 [counterparty, note] 以空格拼接后的文本。
 * - 自动分类只补空分类（category IS NULL 或 TRIM(category)='') 且 kind='payment'
 *   且未软删的本人交易；已分类交易永不覆盖。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { z } from 'zod';
import { getDb, nowIso } from '../db/index.js';
import { HttpError } from './sync.js';

export const TXN_RULE_LIMIT = 20;
export const TXN_RULE_KEYWORD_MAX = 50;
export const TXN_RULE_CATEGORY_MAX = 30;
export const TXN_RULE_NAME_MAX = 40;
export const TXN_RULE_DEFAULT_PRIORITY = 100;
export const TXN_RULE_PRIORITY_MAX = 100000;
export const TXN_RULE_APPLY_SAMPLE_LIMIT = 20;

export const MATCH_FIELDS = ['merchant', 'counterparty', 'note', 'category'] as const;
export type MatchField = (typeof MATCH_FIELDS)[number];

export const MATCH_FIELD_LABELS: Record<MatchField, string> = {
  merchant: '商户（对方/备注）',
  counterparty: '对方',
  note: '备注',
  category: '分类',
};

export interface TxnRule {
  id: string;
  owner_id: string;
  name: string | null;
  match_field: MatchField;
  keyword: string;
  category: string;
  priority: number;
  enabled: 0 | 1;
  hit_count: number;
  created_at: string;
  updated_at: string;
}

export interface TxnRuleTextInput {
  merchant?: string | null;
  counterparty?: string | null;
  note?: string | null;
  category?: string | null;
}

/** 纯函数可接受的规则形状（enabled 缺省视为启用，priority 缺省 100）。 */
export interface TxnRuleCandidate {
  id?: string;
  match_field?: MatchField | string | null;
  keyword: string;
  category: string;
  priority?: number | null;
  enabled?: number | boolean | null;
  created_at?: string | null;
}

export interface TxnRuleListResult {
  rules: TxnRule[];
  count: number;
  limit: number;
}

export interface TxnRuleApplySample {
  transaction_id: string;
  occurred_at: string | null;
  amount: number | null;
  type: string | null;
  counterparty: string | null;
  note: string | null;
  rule_id: string;
  keyword: string;
  category: string;
}

export interface TxnRuleApplyResult {
  dry_run: boolean;
  scanned: number;
  matched: number;
  applied: number;
  samples: TxnRuleApplySample[];
}

export interface TxnRuleTestResult {
  rule_id: string;
  match_field: MatchField;
  keyword: string;
  category: string;
  enabled: 0 | 1;
  sample: string;
  normalized_sample: string;
  matched: boolean;
}

const ensuredDbs = new WeakSet<object>();

/** 模块自建表与索引（独立于 schema.sql；IF NOT EXISTS 可重复调用）。 */
export function ensureTxnRulesSchema(db: Database.Database = getDb()): void {
  if (ensuredDbs.has(db)) return;
  db.exec(`
    CREATE TABLE IF NOT EXISTS transaction_rules (
      id TEXT PRIMARY KEY,
      owner_id TEXT NOT NULL,
      name TEXT,
      match_field TEXT NOT NULL DEFAULT 'merchant'
        CHECK (match_field IN ('merchant', 'counterparty', 'note', 'category')),
      keyword TEXT NOT NULL,
      category TEXT NOT NULL,
      priority INTEGER NOT NULL DEFAULT 100,
      enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
      hit_count INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_transaction_rules_owner_priority
      ON transaction_rules (owner_id, priority DESC, created_at ASC);
  `);
  ensuredDbs.add(db);
}

/* ------------------------------------------------------------------ */
/* 纯函数：归一化与匹配                                                 */
/* ------------------------------------------------------------------ */

/** NFKC + 小写 + 折叠空白（含全角空格/制表/换行）+ 去首尾空白。 */
export function normalizeMatchText(value: unknown): string {
  if (value === null || value === undefined) return '';
  return String(value)
    .normalize('NFKC')
    .toLowerCase()
    .replace(/\s+/gu, ' ')
    .trim();
}

function ruleEnabled(rule: TxnRuleCandidate): boolean {
  if (rule.enabled === undefined || rule.enabled === null) return true;
  return rule.enabled === 1 || rule.enabled === true;
}

function rulePriority(rule: TxnRuleCandidate): number {
  const n = Number(rule.priority);
  return Number.isFinite(n) ? n : TXN_RULE_DEFAULT_PRIORITY;
}

/** priority 降序；同优先级按 created_at 升序（先创建先命中）；再按输入顺序稳定排序。 */
export function sortRulesForMatch<T extends TxnRuleCandidate>(rules: readonly T[]): T[] {
  return rules
    .map((rule, index) => ({ rule, index }))
    .sort((a, b) => {
      const dp = rulePriority(b.rule) - rulePriority(a.rule);
      if (dp !== 0) return dp;
      const ca = a.rule.created_at ?? '';
      const cb = b.rule.created_at ?? '';
      if (ca !== cb) return ca < cb ? -1 : 1;
      return a.index - b.index;
    })
    .map((x) => x.rule);
}

function textFieldOf(text: TxnRuleTextInput, field: MatchField): string {
  switch (field) {
    case 'counterparty':
      return text.counterparty ?? '';
    case 'note':
      return text.note ?? '';
    case 'category':
      return text.category ?? '';
    case 'merchant':
    default: {
      const explicit = normalizeMatchText(text.merchant);
      if (explicit) return String(text.merchant);
      // transactions 没有 merchant 列：用 对方 + 备注 拼接后的文本代表「商户」文本
      return [text.counterparty, text.note]
        .filter((v) => v !== null && v !== undefined && String(v).trim() !== '')
        .join(' ');
    }
  }
}

/** 单条规则的包含判断：两侧都做 normalizeMatchText，纯字面量子串匹配，不解析正则。 */
export function ruleMatchesText(rule: TxnRuleCandidate, text: TxnRuleTextInput): boolean {
  const keyword = normalizeMatchText(rule.keyword);
  if (!keyword) return false;
  const field = (MATCH_FIELDS as readonly string[]).includes(String(rule.match_field))
    ? (rule.match_field as MatchField)
    : 'merchant';
  return normalizeMatchText(textFieldOf(text, field)).includes(keyword);
}

/**
 * 对一段交易文本套用规则：只看 enabled，按 priority 降序取第一条命中；没有命中返回 null。
 * 不修改传入的 rules 数组。
 */
export function applyRulesToText<T extends TxnRuleCandidate>(
  text: TxnRuleTextInput,
  rules: readonly T[],
): T | null {
  for (const rule of sortRulesForMatch(rules)) {
    if (!ruleEnabled(rule)) continue;
    if (ruleMatchesText(rule, text)) return rule;
  }
  return null;
}

/* ------------------------------------------------------------------ */
/* 校验（zod v3）                                                      */
/* ------------------------------------------------------------------ */

type Issue = { path: (string | number)[]; message: string };

function charLength(s: string): number {
  return Array.from(s).length;
}

function requiredText(label: string, max: number) {
  return z
    .string({ required_error: `${label}必填`, invalid_type_error: `${label}必须是字符串` })
    .transform((s) => s.trim())
    .superRefine((s, ctx) => {
      const n = charLength(s);
      if (n === 0) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, message: `${label}不能为空` });
      } else if (n > max) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, message: `${label}不能超过 ${max} 个字符` });
      }
    });
}

const nameField = z
  .string({ invalid_type_error: '规则名称必须是字符串' })
  .transform((s) => s.trim())
  .superRefine((s, ctx) => {
    if (charLength(s) > TXN_RULE_NAME_MAX) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: `规则名称不能超过 ${TXN_RULE_NAME_MAX} 个字符` });
    }
  });

const matchFieldSchema = z.enum(MATCH_FIELDS, {
  errorMap: () => ({ message: `匹配字段只能是 ${MATCH_FIELDS.join('、')} 之一` }),
});

const keywordField = requiredText('关键词', TXN_RULE_KEYWORD_MAX);
const categoryField = requiredText('分类', TXN_RULE_CATEGORY_MAX);

const priorityField = z
  .number({ required_error: '优先级必填', invalid_type_error: '优先级必须是数字' })
  .int('优先级必须是整数')
  .min(0, '优先级不能小于 0')
  .max(TXN_RULE_PRIORITY_MAX, `优先级不能超过 ${TXN_RULE_PRIORITY_MAX}`);

const enabledField = z
  .union([z.boolean(), z.literal(0), z.literal(1)], {
    errorMap: () => ({ message: '启用状态只能是 0、1 或布尔值' }),
  })
  .transform((v) => (v === true || v === 1 ? 1 : 0) as 0 | 1);

const createRuleSchema = z.object({
  name: nameField.nullish(),
  match_field: matchFieldSchema.optional(),
  keyword: keywordField,
  category: categoryField,
  priority: priorityField.optional(),
  enabled: enabledField.optional(),
});

const updateRuleSchema = z
  .object({
    name: nameField.nullable().optional(),
    match_field: matchFieldSchema.optional(),
    keyword: keywordField.optional(),
    category: categoryField.optional(),
    priority: priorityField.optional(),
    enabled: enabledField.optional(),
  })
  .refine((obj) => Object.keys(obj).length > 0, { message: '至少需要提供一个要更新的字段' });

export type CreateRuleInput = z.infer<typeof createRuleSchema>;
export type UpdateRuleInput = z.infer<typeof updateRuleSchema>;

function parseOrThrow<T>(schema: z.ZodType<T, z.ZodTypeDef, unknown>, input: unknown): T {
  if (input === null || typeof input !== 'object' || Array.isArray(input)) {
    throw new HttpError(400, 'invalid_rule', '参数校验失败：请求体必须是 JSON 对象');
  }
  const result = schema.safeParse(input);
  if (!result.success) {
    const issues = result.error.issues as Issue[];
    const detail = issues.map((i) => `${i.path.length ? `${i.path.join('.')} ` : ''}${i.message}`).join('；');
    throw new HttpError(400, 'invalid_rule', `参数校验失败：${detail}`);
  }
  return result.data;
}

export function parseCreateRuleInput(input: unknown): CreateRuleInput {
  return parseOrThrow(createRuleSchema, input);
}

export function parseUpdateRuleInput(input: unknown): UpdateRuleInput {
  return parseOrThrow(updateRuleSchema, input);
}

/* ------------------------------------------------------------------ */
/* CRUD                                                               */
/* ------------------------------------------------------------------ */

const RULE_COLUMNS =
  'id, owner_id, name, match_field, keyword, category, priority, enabled, hit_count, created_at, updated_at';

function countRules(db: Database.Database, ownerId: string): number {
  const row = db.prepare('SELECT COUNT(*) AS c FROM transaction_rules WHERE owner_id = ?').get(ownerId) as { c: number };
  return Number(row?.c ?? 0);
}

function findRule(db: Database.Database, ownerId: string, id: string): TxnRule | undefined {
  return db.prepare(`SELECT ${RULE_COLUMNS} FROM transaction_rules WHERE id = ? AND owner_id = ?`).get(id, ownerId) as
    | TxnRule
    | undefined;
}

/** 列表：priority DESC；同优先级按创建顺序（rowid 升序，先创建先命中）。 */
export function listRules(ownerId: string, db: Database.Database = getDb()): TxnRuleListResult {
  ensureTxnRulesSchema(db);
  const rules = db
    .prepare(
      `SELECT ${RULE_COLUMNS} FROM transaction_rules WHERE owner_id = ?
       ORDER BY priority DESC, created_at ASC, rowid ASC`,
    )
    .all(ownerId) as TxnRule[];
  return { rules, count: rules.length, limit: TXN_RULE_LIMIT };
}

export function createRule(
  ownerId: string,
  rawInput: unknown,
  db: Database.Database = getDb(),
): { rule: TxnRule; count: number; limit: number } {
  const input = parseCreateRuleInput(rawInput);
  ensureTxnRulesSchema(db);
  const tx = db.transaction(() => {
    const used = countRules(db, ownerId);
    if (used >= TXN_RULE_LIMIT) {
      throw new HttpError(
        409,
        'rule_limit_reached',
        `最多只能保存 ${TXN_RULE_LIMIT} 条分类规则（已保存 ${used} 条，含停用规则），请先删除不用的规则后再添加`,
      );
    }
    const id = randomUUID();
    const ts = nowIso();
    db.prepare(
      `INSERT INTO transaction_rules
         (id, owner_id, name, match_field, keyword, category, priority, enabled, hit_count, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
    ).run(
      id,
      ownerId,
      input.name !== undefined && input.name !== null && input.name !== '' ? input.name : null,
      input.match_field ?? 'merchant',
      input.keyword,
      input.category,
      input.priority ?? TXN_RULE_DEFAULT_PRIORITY,
      input.enabled ?? 1,
      ts,
      ts,
    );
    return { rule: findRule(db, ownerId, id) as TxnRule, count: countRules(db, ownerId), limit: TXN_RULE_LIMIT };
  });
  return tx.immediate();
}

export function updateRule(
  ownerId: string,
  id: string,
  rawInput: unknown,
  db: Database.Database = getDb(),
): { rule: TxnRule } {
  const input = parseUpdateRuleInput(rawInput);
  ensureTxnRulesSchema(db);
  const existing = findRule(db, ownerId, id);
  if (!existing) throw new HttpError(404, 'rule_not_found', '规则不存在或无权访问');
  const sets: string[] = [];
  const params: unknown[] = [];
  if (input.name !== undefined) {
    sets.push('name = ?');
    params.push(input.name === null || input.name === '' ? null : input.name);
  }
  if (input.match_field !== undefined) {
    sets.push('match_field = ?');
    params.push(input.match_field);
  }
  if (input.keyword !== undefined) {
    sets.push('keyword = ?');
    params.push(input.keyword);
  }
  if (input.category !== undefined) {
    sets.push('category = ?');
    params.push(input.category);
  }
  if (input.priority !== undefined) {
    sets.push('priority = ?');
    params.push(input.priority);
  }
  if (input.enabled !== undefined) {
    sets.push('enabled = ?');
    params.push(input.enabled);
  }
  sets.push('updated_at = ?');
  params.push(nowIso());
  params.push(id, ownerId);
  db.prepare(`UPDATE transaction_rules SET ${sets.join(', ')} WHERE id = ? AND owner_id = ?`).run(...params);
  return { rule: findRule(db, ownerId, id) as TxnRule };
}

export function deleteRule(
  ownerId: string,
  id: string,
  db: Database.Database = getDb(),
): { id: string; deleted: true; count: number; limit: number } {
  ensureTxnRulesSchema(db);
  const info = db.prepare('DELETE FROM transaction_rules WHERE id = ? AND owner_id = ?').run(id, ownerId);
  if (info.changes === 0) throw new HttpError(404, 'rule_not_found', '规则不存在或无权访问');
  return { id, deleted: true, count: countRules(db, ownerId), limit: TXN_RULE_LIMIT };
}

/** 对一段样例文本试跑单条规则（不要求规则启用；用于页面「试用」/测试）。 */
export function testRule(
  ownerId: string,
  id: string,
  sample: string,
  db: Database.Database = getDb(),
): TxnRuleTestResult {
  ensureTxnRulesSchema(db);
  const rule = findRule(db, ownerId, id);
  if (!rule) throw new HttpError(404, 'rule_not_found', '规则不存在或无权访问');
  const text: TxnRuleTextInput = {};
  if (rule.match_field === 'counterparty') text.counterparty = sample;
  else if (rule.match_field === 'note') text.note = sample;
  else if (rule.match_field === 'category') text.category = sample;
  else text.merchant = sample;
  return {
    rule_id: rule.id,
    match_field: rule.match_field,
    keyword: rule.keyword,
    category: rule.category,
    enabled: rule.enabled,
    sample,
    normalized_sample: normalizeMatchText(sample),
    matched: ruleMatchesText(rule, text),
  };
}

/* ------------------------------------------------------------------ */
/* 应用到交易 / 新交易自动分类                                           */
/* ------------------------------------------------------------------ */

/** 自动分类的 WHERE 片段：本人、未删、可自动分类的支付类场景、分类为空或仅由解析器猜测。 */
const UNCATEGORIZED_PAYMENT_WHERE =
  "owner_id = ? AND deleted_at IS NULL AND kind IN ('payment','transfer','auto_debit')" +
  " AND (category IS NULL OR TRIM(category) = '' OR category_source = 'parser')";

/** 可被规则/历史覆盖来源的支付场景（红包/退款/内部划转不在此列）。 */
export const AUTO_CATEGORIZABLE_KINDS = ['payment', 'transfer', 'auto_debit'] as const;

/** 历史同类决策只信任这些来源的分类（避免用低置信度解析猜测自我强化）。 */
export const TRUSTED_CATEGORY_SOURCES = ['user', 'rule', 'history', 'llm'] as const;

/** 「核对即学习」自动生成规则时使用的优先级（高于默认 100，让学到的规则优先命中）。 */
export const TXN_RULE_LEARNED_PRIORITY = 200;

interface UncategorizedRow {
  id: string;
  occurred_at: string | null;
  amount: number | null;
  type: string | null;
  kind: string;
  counterparty: string | null;
  note: string | null;
  category: string | null;
  category_source: string | null;
}

/**
 * 对本人未分类（category 为空）且 kind='payment'、未软删的交易应用规则。
 * - dryRun=true：只统计命中数与样例，不写 transactions、不写 hit_count。
 * - 已分类交易 / 非 payment / 已软删 / 他人交易不在扫描范围内。
 * - 命中数按交易计；每条被实际改写的交易给命中的规则 hit_count + 1。
 */
export function applyRulesToTransactions(
  ownerId: string,
  options: { dryRun?: boolean } = {},
  db: Database.Database = getDb(),
): TxnRuleApplyResult {
  const dryRun = options.dryRun === true;
  ensureTxnRulesSchema(db);
  const rules = listRules(ownerId, db).rules;
  const tx = db.transaction((): TxnRuleApplyResult => {
    const rows = db
      .prepare(
        `SELECT id, occurred_at, amount, type, kind, counterparty, note, category, category_source
           FROM transactions
          WHERE ${UNCATEGORIZED_PAYMENT_WHERE}
          ORDER BY occurred_at DESC, created_at DESC, id ASC`,
      )
      .all(ownerId) as UncategorizedRow[];
    const updateTxn = db.prepare(
      `UPDATE transactions SET category = ?, category_source = 'rule', updated_at = ? WHERE id = ? AND ${UNCATEGORIZED_PAYMENT_WHERE}`,
    );
    const bumpHit = db.prepare(
      'UPDATE transaction_rules SET hit_count = hit_count + 1 WHERE id = ? AND owner_id = ?',
    );
    const samples: TxnRuleApplySample[] = [];
    let matched = 0;
    let applied = 0;
    const ts = nowIso();
    for (const row of rows) {
      // transactions 无 merchant 列 → merchant 字段由 counterparty + note 派生
      const rule = applyRulesToText(
        { merchant: null, counterparty: row.counterparty, note: row.note, category: row.category },
        rules,
      );
      if (!rule || !rule.id) continue;
      matched += 1;
      if (samples.length < TXN_RULE_APPLY_SAMPLE_LIMIT) {
        samples.push({
          transaction_id: row.id,
          occurred_at: row.occurred_at,
          amount: row.amount,
          type: row.type,
          counterparty: row.counterparty,
          note: row.note,
          rule_id: rule.id,
          keyword: rule.keyword,
          category: rule.category,
        });
      }
      if (dryRun) continue;
      const info = updateTxn.run(rule.category, ts, row.id, ownerId);
      if (info.changes > 0) {
        applied += 1;
        bumpHit.run(rule.id, ownerId);
      }
    }
    return { dry_run: dryRun, scanned: rows.length, matched, applied, samples };
  });
  return tx.immediate();
}

export type AutoCategorizeOutcome = {
  /** 命中的用户规则；历史同类决策时为 null */
  rule: TxnRule | null;
  category: string;
  source: 'rule' | 'history';
};

/** 交易行是否允许被规则/历史自动改写分类：分类为空或仅由解析器猜测。 */
function rowEligibleForAutoCategory(row: {
  kind: string;
  category: string | null;
  category_source: string | null;
}): boolean {
  if (!(AUTO_CATEGORIZABLE_KINDS as readonly string[]).includes(row.kind)) return false;
  const cat = row.category === null || row.category === undefined ? '' : String(row.category).trim();
  const src = row.category_source === null || row.category_source === undefined ? '' : String(row.category_source).trim();
  return cat === '' || src === 'parser';
}

/** 找同一 owner 最近一条已确认、同对方且来源可信的同类交易分类（历史同类决策）。 */
export function findHistoryCategoryForCounterparty(
  ownerId: string,
  counterparty: string,
  excludeTxnId: string | null,
  db: Database.Database = getDb(),
): string | null {
  const cp = counterparty.trim();
  if (!cp) return null;
  const row = db
    .prepare(
      `SELECT category FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'
          AND TRIM(COALESCE(counterparty, '')) = ? AND category IS NOT NULL AND TRIM(category) <> ''
          AND category_source IN ('user','rule','history','llm')
          AND (? IS NULL OR id <> ?)
        ORDER BY occurred_at DESC, updated_at DESC, id DESC
        LIMIT 1`,
    )
    .get(ownerId, cp, excludeTxnId, excludeTxnId) as { category: string } | undefined;
  const cat = row && typeof row.category === 'string' ? row.category.trim() : '';
  return cat === '' ? null : cat;
}

/**
 * 单笔交易写入后的自动分类钩子（sync.upsertRow 的 insert/update、CSV 导入入账后调用）。
 * 决策链：用户规则 → 历史同类（同 counterparty 曾确认的分类）→ 保持原状。
 * 只在「本人 + 未删 + kind ∈ (payment/transfer/auto_debit) + (分类为空 或 category_source='parser')」时生效；
 * 不覆盖 rule/history/llm/user 来源的分类。不开启独立事务，可安全地在调用方已有的事务内运行。
 */
export function autoCategorizeTransactionRow(
  transactionId: string,
  db: Database.Database = getDb(),
): AutoCategorizeOutcome | null {
  ensureTxnRulesSchema(db);
  const row = db
    .prepare(
      `SELECT id, owner_id, kind, category, category_source, counterparty, note, deleted_at
         FROM transactions WHERE id = ?`,
    )
    .get(transactionId) as
    | {
        id: string;
        owner_id: string;
        kind: string;
        category: string | null;
        category_source: string | null;
        counterparty: string | null;
        note: string | null;
        deleted_at: string | null;
      }
    | undefined;
  if (!row || row.deleted_at !== null) return null;
  if (!rowEligibleForAutoCategory(row)) return null;

  const rules = listRules(row.owner_id, db).rules;
  const rule = rules.length > 0
    ? applyRulesToText(
        { merchant: null, counterparty: row.counterparty, note: row.note, category: row.category },
        rules,
      )
    : null;
  if (rule && rule.id) {
    const info = db
      .prepare(
        `UPDATE transactions SET category = ?, category_source = 'rule', updated_at = ?
          WHERE id = ? AND ${UNCATEGORIZED_PAYMENT_WHERE}`,
      )
      .run(rule.category, nowIso(), row.id, row.owner_id);
    if (info.changes === 0) return null;
    db.prepare('UPDATE transaction_rules SET hit_count = hit_count + 1 WHERE id = ? AND owner_id = ?').run(
      rule.id,
      row.owner_id,
    );
    return { rule, category: rule.category, source: 'rule' };
  }

  // 历史同类：用户规则没命中时，参考同对方曾确认过的可信分类
  const historyCategory = findHistoryCategoryForCounterparty(row.owner_id, row.counterparty ?? '', row.id, db);
  if (historyCategory) {
    const info = db
      .prepare(
        `UPDATE transactions SET category = ?, category_source = 'history', updated_at = ?
          WHERE id = ? AND ${UNCATEGORIZED_PAYMENT_WHERE}`,
      )
      .run(historyCategory, nowIso(), row.id, row.owner_id);
    if (info.changes === 0) return null;
    return { rule: null, category: historyCategory, source: 'history' };
  }
  return null;
}

/* ------------------------------------------------------------------ */
/* 核对即学习：改分类时自动生成/更新一条 txn_rule + 审计日志             */
/* ------------------------------------------------------------------ */

export interface LearnRuleCorrectionInput {
  counterparty?: string | null;
  merchant?: string | null;
  note?: string | null;
  category: string;
  /** 触发学习的交易 id（可空，仅用于审计日志） */
  txnId?: string | null;
  /** 审计来源：correction（交易改分类） / learn（显式核对即学习） */
  source?: string | null;
}

export interface LearnRuleResult {
  rule: TxnRule;
  created: boolean;
  keyword: string;
  match_field: MatchField;
  log_id: string;
  /** B1：保存规则后按该规则补上分类的既有流水数（不含被单笔纠正的 txnId）。 */
  applied: number;
}

function pickLearnField(input: LearnRuleCorrectionInput): { field: MatchField; keyword: string } | null {
  const counterparty = typeof input.counterparty === 'string' ? input.counterparty.trim() : '';
  if (counterparty) return { field: 'counterparty', keyword: counterparty };
  const merchant = typeof input.merchant === 'string' ? input.merchant.trim() : '';
  if (merchant) return { field: 'merchant', keyword: merchant };
  const noteRaw = typeof input.note === 'string' ? input.note.trim() : '';
  if (noteRaw) {
    // 备注常是「微信支付 自动识别（rule_version） · 对方」：取最后一段非空片段作为关键词，避免整段过拟合
    const segments = noteRaw.split(/[·|，,;；]/u).map((s) => s.trim()).filter((s) => s.length > 0);
    const keyword = segments.length > 1 ? segments[segments.length - 1]! : noteRaw;
    return { field: 'note', keyword };
  }
  return null;
}

/**
 * 显式「以后同类也这样分」：保存/更新一条 txn_rule（同名规则存在则更新）。
 * - 优先 match_field='counterparty'（有 counterparty 时）；无 counterparty 用 merchant / note 关键词；
 * - 同名规则（同 field + 归一后同 keyword）存在 → 更新 category / priority / enabled=1；
 * - 不存在则创建（受 TXN_RULE_LIMIT 限制，超限抛 409 rule_limit_reached）；
 * - 每次学习写 category_learning_log 审计；
 * - B1：单笔纠正只改本笔（txnId 指定，category_source='user'），随后仅用刚保存的本人规则补
 *   其他未分类/仅解析器猜测的流水（category_source='rule'，每条被改流水该规则 hit_count+1）；
 *   已有可信分类（手工/规则/历史/LLM）、他人流水、已删流水、非支付类、停用规则均不变。
 */
export function learnRuleFromCorrection(
  ownerId: string,
  rawInput: LearnRuleCorrectionInput,
  db: Database.Database = getDb(),
): LearnRuleResult {
  ensureTxnRulesSchema(db);
  const category = typeof rawInput.category === 'string' ? rawInput.category.trim() : '';
  if (!category) throw new HttpError(400, 'invalid_rule', '分类不能为空');
  if (charLength(category) > TXN_RULE_CATEGORY_MAX) {
    throw new HttpError(400, 'invalid_rule', `分类不能超过 ${TXN_RULE_CATEGORY_MAX} 个字符`);
  }
  const picked = pickLearnField(rawInput);
  if (!picked) throw new HttpError(400, 'invalid_rule', '缺少可用于学习的关键词（对方/商户/备注至少填一个）');
  const keyword = picked.keyword.length > TXN_RULE_KEYWORD_MAX
    ? picked.keyword.slice(0, TXN_RULE_KEYWORD_MAX)
    : picked.keyword;
  const normalizedKeyword = normalizeMatchText(keyword);
  if (!normalizedKeyword) throw new HttpError(400, 'invalid_rule', '关键词不能为空');

  const tx = db.transaction((): LearnRuleResult => {
    const existing = db
      .prepare(`SELECT ${RULE_COLUMNS} FROM transaction_rules WHERE owner_id = ? AND match_field = ?`)
      .all(ownerId, picked.field) as TxnRule[];
    const matched = existing.find((r) => normalizeMatchText(r.keyword) === normalizedKeyword);
    const ts = nowIso();
    let rule: TxnRule;
    let created = false;
    if (matched) {
      const nextPriority = Math.max(Number(matched.priority) || 0, TXN_RULE_LEARNED_PRIORITY);
      db.prepare(
        `UPDATE transaction_rules
            SET category = ?, priority = ?, enabled = 1, updated_at = ?
          WHERE id = ? AND owner_id = ?`,
      ).run(category, nextPriority, ts, matched.id, ownerId);
      rule = findRule(db, ownerId, matched.id) as TxnRule;
    } else {
      const used = countRules(db, ownerId);
      if (used >= TXN_RULE_LIMIT) {
        throw new HttpError(
          409,
          'rule_limit_reached',
          `最多只能保存 ${TXN_RULE_LIMIT} 条分类规则（已保存 ${used} 条，含停用规则），请先删除不用的规则后再添加`,
        );
      }
      const id = randomUUID();
      db.prepare(
        `INSERT INTO transaction_rules
           (id, owner_id, name, match_field, keyword, category, priority, enabled, hit_count, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, 1, 0, ?, ?)`,
      ).run(
        id,
        ownerId,
        `核对学习 · ${keyword}`.slice(0, TXN_RULE_NAME_MAX),
        picked.field,
        keyword,
        category,
        TXN_RULE_LEARNED_PRIORITY,
        ts,
        ts,
      );
      rule = findRule(db, ownerId, id) as TxnRule;
      created = true;
    }
    const logId = randomUUID();
    db.prepare(
      `INSERT INTO category_learning_log (id, owner_id, txn_id, keyword, category, source, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
    ).run(
      logId,
      ownerId,
      rawInput.txnId ?? null,
      keyword,
      category,
      (rawInput.source ?? '').trim() || 'correction',
      ts,
    );
    // B1：显式学习才扩散。先把本次纠正的那一笔定为 user 分类（不经过规则），
    // 再只让刚保存的本人规则补其他缺口；已有分类、他人账、已删账、非支付类都不动。
    let applied = 0;
    const currentId = typeof rawInput.txnId === 'string' && rawInput.txnId.length > 0 ? rawInput.txnId : null;
    if (currentId) {
      db.prepare(
        `UPDATE transactions
            SET category = ?, category_source = 'user', updated_at = ?
          WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
      ).run(category, ts, currentId, ownerId);
    }
    const candidates = db
      .prepare(
        `SELECT id, counterparty, note, category
           FROM transactions
          WHERE ${UNCATEGORIZED_PAYMENT_WHERE} AND id <> ?
          ORDER BY occurred_at DESC, created_at DESC, id ASC`,
      )
      .all(ownerId, currentId ?? '') as { id: string; counterparty: string | null; note: string | null; category: string | null }[];
    const updateTxn = db.prepare(
      `UPDATE transactions SET category = ?, category_source = 'rule', updated_at = ?
        WHERE id = ? AND ${UNCATEGORIZED_PAYMENT_WHERE}`,
    );
    const bumpHit = db.prepare(
      'UPDATE transaction_rules SET hit_count = hit_count + 1 WHERE id = ? AND owner_id = ?',
    );
    for (const row of candidates) {
      const matchedRow = ruleMatchesText(rule, {
        merchant: null,
        counterparty: row.counterparty,
        note: row.note,
        category: row.category,
      });
      if (!matchedRow) continue;
      const info = updateTxn.run(rule.category, ts, row.id, ownerId);
      if (info.changes > 0) {
        applied += 1;
        bumpHit.run(rule.id, ownerId);
      }
    }
    return { rule, created, keyword, match_field: picked.field, log_id: logId, applied };
  });
  return tx.immediate();
}
