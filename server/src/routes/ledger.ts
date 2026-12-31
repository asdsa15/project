/**
 * 账本汇总与检索路由（v2.5.20）：
 * - GET /api/ledger/summary      汇总卡片与月度收支：严格 owner_id = req.member.id + deleted_at IS NULL + confirm_status='confirmed'
 * - GET /api/ledger/transactions 账单列表与搜索：严格 owner_id = req.member.id + deleted_at IS NULL（含 pending/confirmed），keyset 分页
 * 注意：transactions.is_shared=1 仅表示「允许家庭只读共享视图展示」，本模块为个人账本接口，绝不跨 owner_id 返回他人记录。
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import { collectReconcileItems } from '../modules/v17/reconcile.js';

export type LedgerSearchAmountFilter =
  | { amount: number }
  | { minAmount: number; maxAmount: number };

/**
 * 解析搜索框中的金额意图：
 * - 区间：`100-250` 或 `100~250` → { minAmount: 100, maxAmount: 250 }
 * - 精确金额：`186.6` 或 `18` → { amount: 186.6 } / { amount: 18 }
 * - 其他文本（如「永辉」「退款」）→ null，走模糊文本匹配
 */
export function parseLedgerSearchQuery(q: string): LedgerSearchAmountFilter | null {
  if (typeof q !== 'string') return null;
  const s = q.trim();
  if (!s) return null;

  const range = /^(\d+(?:\.\d+)?)\s*(?:-|~)\s*(\d+(?:\.\d+)?)$/.exec(s);
  if (range) {
    const rawA = range[1];
    const rawB = range[2];
    if (rawA === undefined || rawB === undefined) return null;
    const a = Number(rawA);
    const b = Number(rawB);
    if (!Number.isFinite(a) || !Number.isFinite(b)) return null;
    return { minAmount: Math.min(a, b), maxAmount: Math.max(a, b) };
  }

  if (/^(?:\d+(?:\.\d+)?|\.\d+)$/.test(s)) {
    const amount = Number(s);
    if (!Number.isFinite(amount)) return null;
    return { amount };
  }
  return null;
}

type Scope = 'all' | 'family' | 'personal';
type TxnTypeFilter = 'all' | 'expense' | 'income';

type SummaryAggRow = {
  expense_cents: number | null;
  income_cents: number | null;
  count: number | null;
  refund_cents: number | null;
  reimbursement_cents: number | null;
};

type BreakdownRow = {
  family_expense_cents: number | null;
  personal_expense_cents: number | null;
  family_income_cents: number | null;
  personal_income_cents: number | null;
};

type MonthlyRow = {
  ym: string | null;
  expense_cents: number | null;
  income_cents: number | null;
};

type TxnRow = Record<string, unknown> & { id: string; occurred_at: string };

function firstStr(v: unknown): string | undefined {
  if (Array.isArray(v)) return v.length > 0 ? firstStr(v[0]) : undefined;
  if (typeof v === 'string') return v;
  if (typeof v === 'number' || typeof v === 'boolean') return String(v);
  return undefined;
}

function round2(v: number): number {
  return Math.round(v * 100) / 100;
}

function cents(n: number | null | undefined): number {
  return typeof n === 'number' && Number.isFinite(n) ? Math.round(n) : 0;
}

/** 日期边界归一化：YYYY-MM-DD → YYYY-MM-DDT00:00:00.000Z，其余 ISO 字符串原样保留以做字典序比较 */
function normalizeDateBound(raw: string | undefined): string | null {
  if (typeof raw !== 'string') return null;
  const s = raw.trim();
  if (!s) return null;
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return `${s}T00:00:00.000Z`;
  return s;
}

function parseScope(raw: string | undefined): Scope {
  const s = (raw ?? '').trim();
  if (!s || s === 'all') return 'all';
  if (s === 'family' || s === 'personal') return s;
  throw new HttpError(400, 'invalid_scope', 'scope 必须为 all / family / personal');
}

function scopeCondition(scope: Scope): string | null {
  if (scope === 'family') return 'is_shared = 1';
  if (scope === 'personal') return '(is_shared = 0 OR is_shared IS NULL)';
  return null;
}

function parseTxnTypeFilter(raw: string | undefined): TxnTypeFilter {
  const s = (raw ?? '').trim();
  if (!s || s === 'all') return 'all';
  if (s === 'expense' || s === 'income') return s;
  throw new HttpError(400, 'invalid_type', 'type 必须为 all / expense / income');
}

function currentShanghaiYear(): number {
  // 中国标准时间固定 UTC+8（无夏令时），取上海时区下的当前年份
  return new Date(Date.now() + 8 * 60 * 60 * 1000).getUTCFullYear();
}

function parseYear(raw: string | undefined): number {
  const s = (raw ?? '').trim();
  if (!s) return currentShanghaiYear();
  if (!/^\d{4}$/.test(s)) {
    throw new HttpError(400, 'invalid_year', 'year 需为 4 位数字年份');
  }
  return Number(s);
}

function parseOptionalNumber(raw: string | undefined, label: string): number | null {
  if (raw === undefined) return null;
  const s = raw.trim();
  if (!s) return null;
  const n = Number(s);
  if (!Number.isFinite(n)) {
    throw new HttpError(400, 'invalid_amount', `${label} 需为有效数字`);
  }
  return n;
}

function escapeLike(kw: string): string {
  return kw.replace(/[\\%_]/g, (m) => `\\${m}`);
}

function encodeLedgerCursor(occurredAt: string, id: string): string {
  return Buffer.from(JSON.stringify({ o: occurredAt, id }), 'utf8').toString('base64url');
}

function decodeLedgerCursor(raw: string): { o: string; id: string } {
  try {
    if (!/^[A-Za-z0-9_-]+$/.test(raw)) throw new Error('bad base64url');
    const parsed: unknown = JSON.parse(Buffer.from(raw, 'base64url').toString('utf8'));
    if (parsed && typeof parsed === 'object') {
      const o = (parsed as Record<string, unknown>)['o'];
      const id = (parsed as Record<string, unknown>)['id'];
      if (typeof o === 'string' && o.length > 0 && typeof id === 'string' && id.length > 0) {
        return { o, id };
      }
    }
  } catch {
    /* fall through */
  }
  throw new HttpError(400, 'invalid_cursor', '游标格式无效，请使用服务端返回的 next_cursor 原样回传');
}

function appendDateWindow(
  conds: string[],
  params: Array<string | number>,
  from: string | null,
  to: string | null,
): void {
  if (from) {
    conds.push('occurred_at >= ?');
    params.push(from);
  }
  if (to) {
    conds.push('occurred_at < ?');
    params.push(to);
  }
}

export function registerLedgerRoutes(app: FastifyInstance): void {
  // 幂等 DDL：确保检索/汇总索引存在（旧库重建 transactions 表后由这里补齐）；失败不阻塞服务启动
  try {
    const db = getDb();
    db.exec(`CREATE INDEX IF NOT EXISTS ix_transactions_owner_confirmed_page
      ON transactions(owner_id, occurred_at DESC, id DESC)
      WHERE deleted_at IS NULL AND confirm_status='confirmed'`);
    db.exec(`CREATE TABLE IF NOT EXISTS ledger_merges(
      owner_id TEXT NOT NULL, removed_id TEXT NOT NULL, kept_id TEXT NOT NULL, removed_source TEXT, kept_source TEXT,
      merged_at TEXT NOT NULL, restored_at TEXT, PRIMARY KEY(owner_id,removed_id,merged_at)
    )`);
    db.exec(
      `CREATE INDEX IF NOT EXISTS ix_transactions_owner_shared_occurred ON transactions(owner_id, is_shared, occurred_at DESC)`,
    );
    db.exec(
      `CREATE INDEX IF NOT EXISTS ix_transactions_owner_amount_occurred ON transactions(owner_id, amount, occurred_at DESC)`,
    );
  } catch (err) {
    app.log.warn({ err: err instanceof Error ? err.message : String(err) }, 'ledger index DDL skipped');
  }


  app.get('/api/ledger/merges', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const keptId = firstStr(q['kept_id'])?.trim() ?? '';
    const db = getDb();
    const conds = ['m.owner_id = ?', 'm.restored_at IS NULL'];
    const params: Array<string | number> = [req.member.id];
    if (keptId) {
      conds.push('m.kept_id = ?');
      params.push(keptId);
    }
    const rows = db
      .prepare(
        `SELECT m.removed_id, m.kept_id, m.removed_source, m.kept_source, m.merged_at,
                COALESCE(NULLIF(TRIM(k.counterparty), ''), NULLIF(TRIM(k.note), ''), k.category) AS kept_title,
                COALESCE(NULLIF(TRIM(r.counterparty), ''), NULLIF(TRIM(r.note), ''), r.category) AS removed_title,
                k.amount AS amount,
                k.type AS type,
                k.occurred_at AS kept_occurred_at,
                r.occurred_at AS removed_occurred_at,
                k.is_shared AS is_shared
           FROM ledger_merges m
           LEFT JOIN transactions k ON k.owner_id = m.owner_id AND k.id = m.kept_id
           LEFT JOIN transactions r ON r.owner_id = m.owner_id AND r.id = m.removed_id
          WHERE ${conds.join(' AND ')}
          ORDER BY m.merged_at DESC`,
      )
      .all(...params);
    return { items: rows };
  });

  app.post('/api/ledger/merges', async (req) => {
    const body = req.body as {
      keep?: string;
      remove?: string[];
      expected_versions?: Record<string, string>;
    } | undefined;
    const keep = body?.keep;
    const remove = body?.remove;
    const expectedVersions =
      body?.expected_versions && typeof body.expected_versions === 'object'
        ? body.expected_versions
        : null;
    if (
      typeof keep !== 'string' ||
      !keep ||
      !Array.isArray(remove) ||
      !remove.length ||
      remove.length > 50 ||
      remove.some((id) => typeof id !== 'string' || !id || id === keep) ||
      new Set(remove).size !== remove.length
    ) {
      throw new HttpError(400, 'invalid_merge', '请选择要保留和合并的账单');
    }
    const db = getDb();
    const owner = req.member.id;
    const now = new Date().toISOString();
    const txCols = new Set(
      (db.prepare(`PRAGMA table_info(transactions)`).all() as Array<{ name: string }>).map(
        (c) => c.name,
      ),
    );
    const extraSelect = [
      txCols.has('kind') ? 'kind' : "'payment' AS kind",
      txCols.has('split_json') ? 'split_json' : 'NULL AS split_json',
      txCols.has('parent_txn_id') ? 'parent_txn_id' : 'NULL AS parent_txn_id',
      txCols.has('counterparty') ? 'counterparty' : 'NULL AS counterparty',
      txCols.has('note') ? 'note' : 'NULL AS note',
      txCols.has('category') ? 'category' : 'NULL AS category',
      txCols.has('updated_at') ? 'updated_at' : 'NULL AS updated_at',
    ].join(', ');
    const getRow = db.prepare(
      `SELECT id, amount, type, source, occurred_at, is_shared, ${extraSelect}
         FROM transactions
        WHERE owner_id = ? AND id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'`,
    );

    const hasExternalRelations = (txnId: string): boolean => {
      if (txCols.has('parent_txn_id')) {
        const child = db
          .prepare(
            `SELECT 1 FROM transactions WHERE owner_id = ? AND parent_txn_id = ? AND deleted_at IS NULL LIMIT 1`,
          )
          .get(owner, txnId);
        if (child) return true;
      }
      try {
        const reimb = db
          .prepare(
            `SELECT 1 FROM reimbursement_links WHERE owner_id = ? AND (expense_txn_id = ? OR income_txn_id = ?) LIMIT 1`,
          )
          .get(owner, txnId, txnId);
        if (reimb) return true;
      } catch {
        // 表不存在时忽略
      }
      return false;
    };

    const parseTimeMs = (raw: unknown): number | null => {
      if (typeof raw !== 'string' || raw.trim() === '') return null;
      let s = raw.trim();
      if (!/([zZ]|[+-]\d\d:?\d\d)$/.test(s)) s = `${s.replace(' ', 'T')}Z`;
      const ms = Date.parse(s);
      return Number.isFinite(ms) ? ms : null;
    };

    let idempotent = false;
    let keptRow: TxnRow | undefined;

    db.transaction(() => {
      const winner = getRow.get(owner, keep) as TxnRow | undefined;
      if (!winner) throw new HttpError(409, 'merge_conflict', '保留项已变化或已被删除');
      if (winner['kind'] === 'transfer') {
        throw new HttpError(409, 'merge_conflict', '内部转账记录不支持合并');
      }
      if (expectedVersions && typeof expectedVersions[keep] === 'string' && expectedVersions[keep] !== '') {
        if (String(winner['updated_at'] ?? '') !== expectedVersions[keep]) {
          throw new HttpError(409, 'merge_conflict', '保留项已被他人或别处修改，请刷新后重试');
        }
      }

      // 幂等重放检查：若所有待合并项均已由当前成员归档到同一个 keep，直接返回成功，避免二次扣减或报错。
      const existingMerged = db
        .prepare(
          `SELECT removed_id FROM ledger_merges
            WHERE owner_id = ? AND kept_id = ? AND restored_at IS NULL`,
        )
        .all(owner, keep) as Array<{ removed_id: string }>;
      const existingSet = new Set(existingMerged.map((r) => r.removed_id));
      if (remove.every((id) => existingSet.has(id))) {
        idempotent = true;
        keptRow = winner;
        return;
      }

      const winnerCents = Math.round(Number(winner['amount']) * 100);
      const winnerShared = Number(winner['is_shared'] ?? 0);
      const winnerKind = String(winner['kind'] ?? 'payment');
      const winnerTs = parseTimeMs(winner['occurred_at']);
      if (winnerTs === null) {
        throw new HttpError(409, 'merge_conflict', '保留项发生时间无效');
      }

      const rowsToRemove: TxnRow[] = [];
      for (const id of remove) {
        const row = getRow.get(owner, id) as TxnRow | undefined;
        if (!row) {
          throw new HttpError(409, 'merge_conflict', '参与合并的账单已变化、未确认或不属于当前成员');
        }
        if (expectedVersions && typeof expectedVersions[id] === 'string' && expectedVersions[id] !== '') {
          if (String(row['updated_at'] ?? '') !== expectedVersions[id]) {
            throw new HttpError(409, 'merge_conflict', '账单版本已变化，请刷新后重新核对');
          }
        }
        const rowCents = Math.round(Number(row['amount']) * 100);
        const rowShared = Number(row['is_shared'] ?? 0);
        const rowKind = String(row['kind'] ?? 'payment');
        const rowTs = parseTimeMs(row['occurred_at']);
        if (row['type'] !== winner['type']) {
          throw new HttpError(409, 'merge_conflict', '收支方向相反，禁止直接合并');
        }
        if (rowKind !== winnerKind || rowKind === 'transfer') {
          throw new HttpError(409, 'merge_conflict', '退款或转账与普通消费不能直接合并');
        }
        if (rowCents !== winnerCents) {
          throw new HttpError(409, 'merge_conflict', '账单金额不一致，请重新核对');
        }
        if (rowShared !== winnerShared) {
          throw new HttpError(409, 'merge_conflict', '跨归属（家庭/个人）账单禁止直接合并');
        }
        if (rowTs === null || Math.abs(rowTs - winnerTs) > 600000) {
          throw new HttpError(409, 'merge_conflict', '发生时间间隔超过 10 分钟，请重新核对');
        }
        if (typeof row['split_json'] === 'string' && row['split_json'].trim() !== '') {
          throw new HttpError(409, 'merge_has_split', '包含 AA 分摊记录，暂不支持直接合并');
        }
        if ((typeof row['parent_txn_id'] === 'string' && row['parent_txn_id'].trim() !== '') || hasExternalRelations(id)) {
          throw new HttpError(409, 'merge_has_relations', '关联退款或报销记录无法自动迁移，已中止合并');
        }
        rowsToRemove.push(row);
      }

      for (const row of rowsToRemove) {
        const id = row.id;
        db.prepare(
          `INSERT INTO ledger_merges(owner_id, removed_id, kept_id, removed_source, kept_source, merged_at)
           VALUES(?, ?, ?, ?, ?, ?)`,
        ).run(owner, id, keep, row['source'] ?? null, winner['source'] ?? null, now);
        const upd = db
          .prepare(
            `UPDATE transactions SET deleted_at = ?, updated_at = ?
              WHERE owner_id = ? AND id = ? AND deleted_at IS NULL`,
          )
          .run(now, now, owner, id);
        if (upd.changes !== 1) {
          throw new HttpError(409, 'merge_conflict', '账单已被修改，合并已回滚');
        }
      }
      keptRow = winner;
    })();

    return {
      ok: true,
      idempotent,
      kept_id: keep,
      removed_ids: remove,
      merged_at: now,
      kept: keptRow
        ? {
            id: keptRow.id,
            amount: keptRow['amount'],
            type: keptRow['type'],
            category: keptRow['category'],
            note: keptRow['note'],
            counterparty: keptRow['counterparty'],
            source: keptRow['source'],
            occurred_at: keptRow['occurred_at'],
            is_shared: keptRow['is_shared'],
          }
        : undefined,
    };
  });

  app.post('/api/ledger/merges/:id/restore', async (req) => {
    const { id } = req.params as { id: string };
    const db = getDb();
    const owner = req.member.id;
    const now = new Date().toISOString();
    let keptId = '';
    db.transaction(() => {
      const row = db
        .prepare(
          `SELECT merged_at, kept_id FROM ledger_merges
            WHERE owner_id = ? AND removed_id = ? AND restored_at IS NULL`,
        )
        .get(owner, id) as { merged_at: string; kept_id: string } | undefined;
      if (!row) throw new HttpError(404, 'merge_missing', '未找到可恢复的账单');
      keptId = row.kept_id;
      const result = db
        .prepare(
          `UPDATE transactions SET deleted_at = NULL, updated_at = ?
            WHERE owner_id = ? AND id = ? AND deleted_at = ?`,
        )
        .run(now, owner, id, row.merged_at);
      if (result.changes !== 1) throw new HttpError(409, 'merge_conflict', '账单已变化，请刷新');
      db.prepare(
        `UPDATE ledger_merges SET restored_at = ?
          WHERE owner_id = ? AND removed_id = ? AND restored_at IS NULL`,
      ).run(now, owner, id);
    })();
    return { ok: true, restored_id: id, kept_id: keptId };
  });

  app.get('/api/ledger/summary', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const scope = parseScope(firstStr(q['scope']));
    const year = parseYear(firstStr(q['year']));
    const from = normalizeDateBound(firstStr(q['from']));
    const to = normalizeDateBound(firstStr(q['to']));
    const ownerId = req.member.id;
    const db = getDb();

    const scopeCond = scopeCondition(scope);
    const allCents = (col: string) => `CAST(ROUND(${col} * 100) AS INTEGER)`;

    // 1) 总体收支与退款/报销（受 scope 约束；退款与报销按分类/备注关键字近似识别）
    const winConds = ['owner_id = ?', 'deleted_at IS NULL', "confirm_status = 'confirmed'"];
    const winParams: Array<string | number> = [ownerId];
    if (scopeCond) winConds.push(scopeCond);
    appendDateWindow(winConds, winParams, from, to);

    const agg = db
      .prepare(
        `SELECT
           COALESCE(SUM(CASE WHEN type = 'expense' THEN ${allCents('amount')} ELSE 0 END), 0) AS expense_cents,
           COALESCE(SUM(CASE WHEN type = 'income' THEN ${allCents('amount')} ELSE 0 END), 0) AS income_cents,
           COUNT(*) AS count,
           COALESCE(SUM(CASE WHEN kind = 'refund' THEN ${allCents('amount')} ELSE 0 END), 0) AS refund_cents,
           COALESCE(SUM(
             CASE WHEN (category LIKE '%报销%' OR note LIKE '%报销%') THEN ${allCents('amount')} ELSE 0 END
           ), 0) AS reimbursement_cents
         FROM transactions
         WHERE ${winConds.join(' AND ')}`,
      )
      .get(...winParams) as SummaryAggRow | undefined;

    // 2) 家庭/个人拆分：独立于 scope，只看 owner_id + confirmed + 未删 + from/to
    const bdConds = ['owner_id = ?', 'deleted_at IS NULL', "confirm_status = 'confirmed'"];
    const bdParams: Array<string | number> = [ownerId];
    appendDateWindow(bdConds, bdParams, from, to);
    const bd = db
      .prepare(
        `SELECT
           COALESCE(SUM(CASE WHEN type = 'expense' AND is_shared = 1 THEN ${allCents('amount')} ELSE 0 END), 0) AS family_expense_cents,
           COALESCE(SUM(CASE WHEN type = 'expense' AND (is_shared = 0 OR is_shared IS NULL) THEN ${allCents('amount')} ELSE 0 END), 0) AS personal_expense_cents,
           COALESCE(SUM(CASE WHEN type = 'income' AND is_shared = 1 THEN ${allCents('amount')} ELSE 0 END), 0) AS family_income_cents,
           COALESCE(SUM(CASE WHEN type = 'income' AND (is_shared = 0 OR is_shared IS NULL) THEN ${allCents('amount')} ELSE 0 END), 0) AS personal_income_cents
         FROM transactions
         WHERE ${bdConds.join(' AND ')}`,
      )
      .get(...bdParams) as BreakdownRow | undefined;

    // 3) 指定年份 12 个月序列（受 scope 约束，补齐无数据月份）
    const mConds = [
      'owner_id = ?',
      'deleted_at IS NULL',
      "confirm_status = 'confirmed'",
      'occurred_at >= ?',
      'occurred_at < ?',
    ];
    const yearPrefix = String(year).padStart(4, '0');
    const nextYearPrefix = String(year + 1).padStart(4, '0');
    const mParams: Array<string | number> = [
      ownerId,
      `${yearPrefix}-01-01T00:00:00.000Z`,
      `${nextYearPrefix}-01-01T00:00:00.000Z`,
    ];
    if (scopeCond) mConds.push(scopeCond);

    const mRows = db
      .prepare(
        `SELECT
           substr(occurred_at, 1, 7) AS ym,
           COALESCE(SUM(CASE WHEN type = 'expense' THEN ${allCents('amount')} ELSE 0 END), 0) AS expense_cents,
           COALESCE(SUM(CASE WHEN type = 'income' THEN ${allCents('amount')} ELSE 0 END), 0) AS income_cents
         FROM transactions
         WHERE ${mConds.join(' AND ')}
         GROUP BY substr(occurred_at, 1, 7)`,
      )
      .all(...mParams) as MonthlyRow[];
    const mMap = new Map<string, { expenseCents: number; incomeCents: number }>();
    for (const r of mRows) {
      if (r.ym) mMap.set(r.ym, { expenseCents: cents(r.expense_cents), incomeCents: cents(r.income_cents) });
    }

    const monthly = Array.from({ length: 12 }, (_, i) => {
      const month = `${yearPrefix}-${String(i + 1).padStart(2, '0')}`;
      const item = mMap.get(month);
      return {
        month,
        expense: round2((item?.expenseCents ?? 0) / 100),
        income: round2((item?.incomeCents ?? 0) / 100),
      };
    });

    const expenseCents = cents(agg?.expense_cents);
    const incomeCents = cents(agg?.income_cents);
    return {
      expense: round2(expenseCents / 100),
      income: round2(incomeCents / 100),
      balance: round2((incomeCents - expenseCents) / 100),
      count: Number(agg?.count ?? 0),
      family_expense: round2(cents(bd?.family_expense_cents) / 100),
      personal_expense: round2(cents(bd?.personal_expense_cents) / 100),
      family_income: round2(cents(bd?.family_income_cents) / 100),
      personal_income: round2(cents(bd?.personal_income_cents) / 100),
      refund_amount: round2(cents(agg?.refund_cents) / 100),
      reimbursement_amount: round2(cents(agg?.reimbursement_cents) / 100),
      year,
      monthly,
    };
  });

  // v2.5.23：待确认流水原子确认（条件更新）。向后兼容：旧客户端继续走通用 upsert，
  // 新客户端在确认前调用本接口，由服务端保证「本人 + 未删 + 仍 pending + 版本一致 + 非疑似重复」。
  app.post('/api/ledger/transactions/:id/confirm', async (req) => {
    const params = req.params as { id?: string };
    const txnId = String(params.id ?? '').trim();
    if (!txnId) throw new HttpError(400, 'invalid_id', '缺少流水编号');
    const body = (req.body ?? {}) as { expected_updated_at?: unknown };
    const expected =
      typeof body.expected_updated_at === 'string' ? body.expected_updated_at : null;
    const db = getDb();
    const owner = req.member.id;
    const row = db
      .prepare(
        `SELECT * FROM transactions WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
      )
      .get(txnId, owner) as TxnRow | undefined;
    if (!row) throw new HttpError(404, 'not_found', '记录不存在或无权访问');
    const currentUpdated = String(row['updated_at'] ?? '');
    if (String(row['confirm_status'] ?? '') !== 'pending') {
      throw new HttpError(409, 'already_processed', '该流水已确认或状态已变化，请刷新后重试', {
        row,
      });
    }
    if (expected !== null && expected !== currentUpdated) {
      throw new HttpError(409, 'version_conflict', '记录已被修改，请刷新后重试', { row });
    }
    // 服务端重复/冲突结论优先于本地 pending 状态。
    const dup = collectReconcileItems(db, owner).find(
      (item) => item.kind === 'duplicate_suspect' && item.source_id === txnId,
    );
    if (dup) {
      throw new HttpError(409, 'duplicate_suspect', '该流水疑似重复，请先合并或分别保留', {
        candidates: dup.candidates ?? [],
        candidate_ids: dup.candidate_ids ?? [],
      });
    }
    const now = new Date().toISOString();
    const updated = db
      .prepare(
        `UPDATE transactions
            SET confirm_status = 'confirmed', updated_at = ?
          WHERE id = ? AND owner_id = ? AND deleted_at IS NULL
            AND confirm_status = 'pending' AND updated_at IS ?`,
      )
      .run(now, txnId, owner, row['updated_at'] ?? null);
    if (Number(updated.changes) !== 1) {
      const latest = db
        .prepare(`SELECT * FROM transactions WHERE id = ? AND owner_id = ?`)
        .get(txnId, owner) as TxnRow | undefined;
      throw new HttpError(409, 'version_conflict', '记录已被修改，请刷新后重试', {
        row: latest ?? null,
      });
    }
    return { ok: true, id: txnId, confirm_status: 'confirmed', updated_at: now };
  });

  app.get('/api/ledger/transactions', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const rawLimit = firstStr(q['limit']);
    let limit = 30;
    if (rawLimit !== undefined && rawLimit.trim() !== '') {
      const n = Number(rawLimit);
      if (Number.isFinite(n)) limit = Math.min(100, Math.max(1, Math.trunc(n)));
    }

    const rawCursor = (firstStr(q['cursor']) ?? '').trim();
    const cursor = rawCursor ? decodeLedgerCursor(rawCursor) : null;

    const scope = parseScope(firstStr(q['scope']));
    const typeFilter = parseTxnTypeFilter(firstStr(q['type']));
    const from = normalizeDateBound(firstStr(q['from']));
    const to = normalizeDateBound(firstStr(q['to']));

    const conds = ['owner_id = ?', 'deleted_at IS NULL'];
    const params: Array<string | number> = [req.member.id];
    const confirmed = firstStr(q['confirmed']) === '1';
    if (confirmed) conds.push("confirm_status = 'confirmed'");

    appendDateWindow(conds, params, from, to);

    const scopeCond = scopeCondition(scope);
    if (scopeCond) conds.push(scopeCond);
    if (typeFilter !== 'all') {
      conds.push('type = ?');
      params.push(typeFilter);
    }

    // q：金额/区间意图优先，否则走模糊文本；「退款」/「refund」额外放行 kind='refund'
    const kwRaw = (firstStr(q['q']) ?? '').trim();
    if (kwRaw) {
      const parsed = parseLedgerSearchQuery(kwRaw);
      if (parsed && 'amount' in parsed) {
        conds.push('CAST(ROUND(ABS(amount) * 100) AS INTEGER) = ?');
        params.push(Math.round(parsed.amount * 100));
      } else if (parsed && 'minAmount' in parsed) {
        conds.push('ABS(amount) >= ? AND ABS(amount) <= ?');
        params.push(parsed.minAmount, parsed.maxAmount);
      } else {
        const like = `%${escapeLike(kwRaw)}%`;
        const textConds = [
          "note LIKE ? ESCAPE '\\'",
          "category LIKE ? ESCAPE '\\'",
          "counterparty LIKE ? ESCAPE '\\'",
          "kind LIKE ? ESCAPE '\\'",
        ];
        params.push(like, like, like, like);
        if (kwRaw === '退款' || kwRaw.toLowerCase() === 'refund') {
          textConds.push("kind = 'refund'");
        }
        conds.push(`(${textConds.join(' OR ')})`);
      }
    }

    const exactAmount = parseOptionalNumber(firstStr(q['amount']), 'amount');
    if (exactAmount !== null) {
      conds.push('CAST(ROUND(ABS(amount) * 100) AS INTEGER) = ?');
      params.push(Math.round(exactAmount * 100));
    }
    const minAmount = parseOptionalNumber(firstStr(q['min_amount']), 'min_amount');
    if (minAmount !== null) {
      conds.push('ABS(amount) >= ?');
      params.push(minAmount);
    }
    const maxAmount = parseOptionalNumber(firstStr(q['max_amount']), 'max_amount');
    if (maxAmount !== null) {
      conds.push('ABS(amount) <= ?');
      params.push(maxAmount);
    }

    const db = getDb();
    const whereSql = conds.join(' AND ');
    const countRow = db
      .prepare(`SELECT COUNT(*) AS n FROM transactions WHERE ${whereSql}`)
      .get(...params) as { n: number } | undefined;
    const totalCount = Number(countRow?.n ?? 0);

    let statistics = {};
    if (confirmed) {
      const offset = Number(firstStr(q['offset_minutes']) ?? 0);
      if (!Number.isInteger(offset) || Math.abs(offset) > 840) {
        throw new HttpError(400, 'invalid_timezone', '时区偏移无效');
      }
      const amount = 'CAST(ROUND(ABS(amount) * 100) AS INTEGER)';
      const refund = `(kind = 'refund' OR type = 'refund' OR (type = 'income' AND category = '退款'))`;
      const net = `CASE WHEN ${refund} THEN -${amount}
        WHEN type = 'expense' AND COALESCE(kind,'payment') <> 'transfer'
          AND COALESCE(category,'') NOT IN ('信用卡还款','还款','转账') THEN ${amount}
        ELSE 0 END`;
      const totals = db.prepare(`SELECT
        COALESCE(SUM(${net}),0) AS net_cents,
        COALESCE(SUM(CASE WHEN ${refund} THEN ${amount} ELSE 0 END),0) AS refund_cents,
        COALESCE(SUM(CASE WHEN type = 'income' AND COALESCE(kind,'') NOT IN ('refund','transfer') AND COALESCE(category,'') <> '退款' THEN ${amount} ELSE 0 END),0) AS income_cents
        FROM transactions WHERE ${whereSql}`).get(...params) as Record<string,number>;
      const split = db.prepare(`SELECT
        COALESCE(SUM(CASE WHEN is_shared=1 THEN ${net} ELSE 0 END),0) AS family_net_cents,
        COALESCE(SUM(CASE WHEN COALESCE(is_shared,0)=0 THEN ${net} ELSE 0 END),0) AS personal_net_cents
        FROM transactions WHERE ${conds.filter(c=>c!==scopeCond).join(' AND ')}`).get(...params) as Record<string,number>;
      const days = db.prepare(`SELECT date(occurred_at, ?) AS day, COUNT(*) AS count,
        SUM(${net}) AS net_cents FROM transactions WHERE ${whereSql} GROUP BY day`)
        .all(offset + ' minutes', ...params) as Array<{day:string;count:number;net_cents:number}>;
      statistics = { ...totals, ...split, days: Object.fromEntries(days.map(({day,count,net_cents}) => [day,{count,net_cents}])) };
    }

    const pageConds = [...conds];
    const pageParams: Array<string | number> = [...params];
    if (cursor) {
      pageConds.push('(occurred_at < ? OR (occurred_at = ? AND id < ?))');
      pageParams.push(cursor.o, cursor.o, cursor.id);
    }

    const fetched = db
      .prepare(
        `SELECT * FROM transactions WHERE ${pageConds.join(' AND ')} ORDER BY occurred_at DESC, id DESC LIMIT ?`,
      )
      .all(...pageParams, limit + 1) as TxnRow[];

    const hasMore = fetched.length > limit;
    const items = hasMore ? fetched.slice(0, limit) : fetched;
    const last = items[items.length - 1];
    const nextCursor = last ? encodeLedgerCursor(String(last.occurred_at), String(last.id)) : null;

    return {
      items,
      next_cursor: nextCursor,
      has_more: hasMore,
      total_count: totalCount,
      ...statistics,
    };
  });
}
