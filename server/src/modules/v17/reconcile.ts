/**
 * LifeOS v1.7 P1.3 · 今日待核对（GET /api/reconcile/today）——只读聚合，不写任何表。
 *
 * 数据来源（按现有表结构的实际状态取值，详见 server/notes-v17-p13.md）：
 *  1) payment_events.status = 'pending'（待补金额/待处理）→ kind 'payment_pending'，needs_me。
 *     若表上将来出现系统重试态（status = 'retry'/'retrying'，或 retry_count > 0 / next_retry_at 非空）→
 *     kind 'payment_retry'，status 'system_retrying'。当前 schema 无这些列/状态，故 retrying_count 恒为 0；
 *     客户端发件箱重试由 App 自行合并，不在服务端。
 *  2) transactions.confirm_status = 'pending' 且未删除 → kind 'bill_pending'，needs_me。
 *  3) 疑似重复（同成员、未删除、kind <> 'transfer' 的流水）：
 *       A. 同金额（分）、同方向（type），发生时间相差 ≤ 10 分钟 → 只标记后发生的；
 *       B. 同商户（counterparty 去空白、忽略大小写，非空）、同北京日（date(occurred_at,'+8 hours')）≥ 2 笔 → 只标记后发生的（按发生时间、created_at、id 排序）。
 *     命中任一 → kind 'duplicate_suspect'（status needs_me）。同一交易若既待确认又疑似重复，只出一条，优先 duplicate_suspect。
 *  4) 去重：已被待处理支付事件 linked_txn_id 指向的交易不再单独列出；items.key 为 'payment_event:<id>' / 'transaction:<id>'。
 *  5) “今天”：date 为北京今日；未结清的待办（待确认、疑似重复）不按发生日期截断——积压项同样需要今天处理。
 *     所有金额统一为元（payment_events.amount_cents ÷ 100）、两位小数精度；事件 amount_cents 为空（待补金额）时不输出 amount。
 */
import type { FastifyInstance } from 'fastify';
import { getDb, nowIso } from '../../db/index.js';
import { shanghaiToday } from '../../lib/recurring.js';
import { shanghaiMonthRangeUtc } from '../../lib/period.js';
import {
  computePeriodFinance,
  loadOwnerReimbLedger,
  summarizeReceivables,
} from '../v19/reimburse.js';

type ReconcileStatus = 'needs_me' | 'system_retrying';
export type ReconcileDuplicateCandidate = {
  id: string;
  title: string;
  counterparty?: string | null;
  note?: string | null;
  category?: string | null;
  source?: string | null;
  amount: number;
  type: string;
  kind: string;
  confirm_status: string;
  is_shared: number;
  occurred_at: string;
  updated_at?: string | null;
  has_split?: boolean;
  can_merge: boolean;
  merge_blocked_reason?: string;
};

type ReconcileItem = {
  key: string;
  kind: string;
  title: string;
  amount?: number;
  occurred_at?: string;
  status: ReconcileStatus;
  source_id?: string;
  detail?: string;
  /** v2.5.15：duplicate_suspect 携带内容指纹，供「保留两笔」持久化忽略使用 */
  fingerprint?: string;
  /** v2.5.22：服务端明确给出的疑似重复候选集合与可合并判定，客户端不按金额猜配对 */
  candidate_ids?: string[];
  candidates?: ReconcileDuplicateCandidate[];
  can_merge?: boolean;
  merge_blocked_reason?: string;
  same_amount_diff_merchant?: boolean;
};

type PaymentEventRow = {
  id: string;
  owner_id: string;
  kind: string;
  direction: string;
  status: string;
  amount_cents: number | null;
  needs_amount: number;
  channel: string;
  merchant: string | null;
  counterparty: string | null;
  note: string | null;
  occurred_at: string;
  linked_txn_id: string | null;
  deleted_at: string | null;
  retry_count?: number | null;
  next_retry_at?: string | null;
};

type TxRow = {
  id: string;
  amount: number;
  type: string;
  kind: string;
  confirm_status: string;
  counterparty: string | null;
  note: string | null;
  category: string | null;
  source: string | null;
  is_shared: number | null;
  split_json: string | null;
  parent_txn_id: string | null;
  occurred_at: string;
  created_at: string;
  updated_at: string | null;
  bj_day: string | null;
};

const TEN_MIN_MS = 10 * 60 * 1000;

function tableColumns(table: string): Set<string> {
  const rows = getDb().prepare(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>;
  return new Set(rows.map((r) => r.name));
}

function firstNonEmpty(...values: Array<string | null | undefined>): string | null {
  for (const v of values) {
    if (typeof v === 'string' && v.trim() !== '') return v.trim();
  }
  return null;
}

/** 解析时间为毫秒时间戳；无时区后缀的串按 UTC 解释（与 SQLite date() 一致）。无法解析返回 null。 */
function parseTs(raw: unknown): number | null {
  if (typeof raw !== 'string' || raw.trim() === '') return null;
  let s = raw.trim();
  if (!/([zZ]|[+-]\d\d:?\d\d)$/.test(s)) s = `${s.replace(' ', 'T')}Z`;
  const ms = Date.parse(s);
  return Number.isFinite(ms) ? ms : null;
}

function centsOf(amount: unknown): number | null {
  const n = Number(amount);
  if (!Number.isFinite(n)) return null;
  return Math.round(n * 100);
}

/**
 * v2.5.15 疑似重复账单内容指纹（跨端统一算法，不依赖交易 ID）：
 * `v1|<ownerId>|<type>|<amountCents>|<occurredMinuteUtc>|<normalizedCounterpartyOrNote>`
 */
export function duplicateContentFingerprint(
  ownerId: string,
  tx: {
    type?: string | null;
    amount?: unknown;
    occurred_at?: string | null;
    counterparty?: string | null;
    note?: string | null;
  },
): string {
  const typeNorm = (tx.type ?? 'expense').trim().toLowerCase();
  const cents = centsOf(tx.amount) ?? 0;
  const ts = parseTs(tx.occurred_at);
  const minuteBucket = ts !== null ? String(Math.floor(ts / 60_000)) : (tx.occurred_at ?? '').trim();
  const rawLabel = firstNonEmpty(tx.counterparty, tx.note) ?? '';
  const labelNorm = rawLabel.toLowerCase().replace(/\s+/g, ' ');
  return `v1|${ownerId}|${typeNorm}|${cents}|${minuteBucket}|${labelNorm}`;
}

export function loadIgnoredDuplicateFingerprints(
  db: ReturnType<typeof getDb>,
  ownerId: string,
): Set<string> {
  try {
    const rows = db
      .prepare(`SELECT fingerprint FROM duplicate_ignore WHERE owner_id = ?`)
      .all(ownerId) as Array<{ fingerprint: string }>;
    return new Set(rows.map((r) => r.fingerprint));
  } catch {
    return new Set<string>();
  }
}

export function addIgnoredDuplicateFingerprints(
  db: ReturnType<typeof getDb>,
  ownerId: string,
  fingerprints: readonly string[],
): number {
  const cleaned = fingerprints
    .map((f) => (typeof f === 'string' ? f.trim() : ''))
    .filter((f) => f.length > 0 && f.length <= 400);
  if (cleaned.length === 0) return 0;
  const ts = nowIso();
  const stmt = db.prepare(
    `INSERT OR IGNORE INTO duplicate_ignore (owner_id, fingerprint, created_at) VALUES (?, ?, ?)`,
  );
  let added = 0;
  const run = db.transaction(() => {
    for (const fp of cleaned) {
      const info = stmt.run(ownerId, fp, ts);
      if (info.changes > 0) added += 1;
    }
  });
  run();
  return added;
}

/**
 * v2.5.15：取消疑似重复忽略（按成员作用域，幂等）。
 * 只删除 ownerId 自己的 `duplicate_ignore` 记录；指纹不存在时静默跳过，返回实际删除行数。
 */
export function removeIgnoredDuplicateFingerprints(
  db: ReturnType<typeof getDb>,
  ownerId: string,
  fingerprints: readonly string[],
): number {
  const cleaned = fingerprints
    .map((f) => (typeof f === 'string' ? f.trim() : ''))
    .filter((f) => f.length > 0 && f.length <= 400);
  if (cleaned.length === 0) return 0;
  const stmt = db.prepare(
    `DELETE FROM duplicate_ignore WHERE owner_id = ? AND fingerprint = ?`,
  );
  let removed = 0;
  const run = db.transaction(() => {
    for (const fp of cleaned) {
      const info = stmt.run(ownerId, fp);
      if (info.changes > 0) removed += 1;
    }
  });
  run();
  return removed;
}

/**
 * 收集成员当前全部「待核对」条目（/api/reconcile/today 与每日个人摘要的 pending_reconcile_count 共用同一口径）：
 * 待处理支付事件（不限发生日期，含跨日积压；status ∈ pending/retry/retrying）+ 待确认账单 + 疑似重复。
 * 已被待处理事件关联的交易只由事件代表；只读，不写任何表。调用方按 item.status 区分 needs_me / system_retrying。
 * 说明：客户端本机通知/发件箱里的待核对项不在服务端数据范围内，由客户端自行合并，不在此函数中虚构。
 */
export function collectReconcileItems(db: ReturnType<typeof getDb>, ownerId: string): ReconcileItem[] {
    const items: ReconcileItem[] = [];

    // ---- 1) 支付收件箱待处理事件 ----
    const peCols = tableColumns('payment_events');
    const hasRetryCount = peCols.has('retry_count');
    const hasNextRetry = peCols.has('next_retry_at');
    const extraSelect = `${hasRetryCount ? '' : ', NULL AS retry_count'}${hasNextRetry ? '' : ', NULL AS next_retry_at'}`;
    const events = db
      .prepare(
        `SELECT *${extraSelect} FROM payment_events
          WHERE owner_id = ? AND deleted_at IS NULL AND status IN ('pending','retry','retrying')
          ORDER BY occurred_at ASC, id ASC`,
      )
      .all(ownerId) as PaymentEventRow[];

    const linkedByEvent = new Set<string>();
    for (const ev of events) {
      if (ev.linked_txn_id) linkedByEvent.add(ev.linked_txn_id);
      const retrying =
        ev.status === 'retry' ||
        ev.status === 'retrying' ||
        Number(ev.retry_count ?? 0) > 0 ||
        (ev.next_retry_at !== null && ev.next_retry_at !== undefined);
      const title =
        firstNonEmpty(ev.merchant, ev.counterparty, ev.note) ?? (ev.kind === 'red_packet' ? '红包待补金额' : '支付事件待处理');
      const item: ReconcileItem = {
        key: `payment_event:${ev.id}`,
        kind: retrying ? 'payment_retry' : 'payment_pending',
        title,
        occurred_at: ev.occurred_at,
        status: retrying ? 'system_retrying' : 'needs_me',
        source_id: ev.id,
        detail: retrying
          ? `支付事件系统重试中${Number(ev.retry_count ?? 0) > 0 ? `（第 ${Number(ev.retry_count)} 次）` : ''}`
          : ev.needs_amount === 1
            ? '支付收件箱：待补金额后入账'
            : '支付收件箱：待确认入账',
      };
      // payment_events.amount_cents 本身即“分”；接口统一输出“元”，待补金额（NULL）时不输出 amount。
      const cents =
        ev.amount_cents === null || ev.amount_cents === undefined || !Number.isFinite(Number(ev.amount_cents))
          ? null
          : Math.round(Number(ev.amount_cents));
      if (cents !== null) item.amount = cents / 100;
      items.push(item);
    }

    // ---- 2) 交易：疑似重复 + 待确认 ----
    const txCols = tableColumns('transactions');
    const txExtraCols = [
      txCols.has('source') ? 'source' : 'NULL AS source',
      txCols.has('is_shared') ? 'is_shared' : '0 AS is_shared',
      txCols.has('split_json') ? 'split_json' : 'NULL AS split_json',
      txCols.has('parent_txn_id') ? 'parent_txn_id' : 'NULL AS parent_txn_id',
      txCols.has('updated_at') ? 'updated_at' : 'NULL AS updated_at',
    ].join(', ');
    const txns = db
      .prepare(
        `SELECT id, amount, type, kind, confirm_status, counterparty, note, category, ${txExtraCols}, occurred_at, created_at,
                date(occurred_at, '+8 hours') AS bj_day
           FROM transactions
          WHERE owner_id = ? AND deleted_at IS NULL
          ORDER BY occurred_at ASC, created_at ASC, id ASC`,
      )
      .all(ownerId) as TxRow[];

    const txById = new Map<string, TxRow>();
    const childRefundParents = new Set<string>();
    for (const t of txns) {
      txById.set(t.id, t);
      if (t.parent_txn_id && t.parent_txn_id.trim() !== '') {
        childRefundParents.add(t.parent_txn_id.trim());
      }
    }

    const dupReasons = new Map<string, string[]>();
    const dupPeers = new Map<string, Set<string>>();
    const addReason = (id: string, reason: string, peerId?: string): void => {
      const cur = dupReasons.get(id);
      if (cur) {
        if (!cur.includes(reason)) cur.push(reason);
      } else {
        dupReasons.set(id, [reason]);
      }
      if (peerId && peerId !== id) {
        let peers = dupPeers.get(id);
        if (!peers) {
          peers = new Set<string>();
          dupPeers.set(id, peers);
        }
        peers.add(peerId);
      }
    };

    // 参与重复判定的流水：内部划转/还信用卡（kind='transfer'）不是消费，不参与也不被标记。
    const candidates = txns
      .filter((t) => t.kind !== 'transfer')
      .map((t) => ({ row: t, ts: parseTs(t.occurred_at), cents: centsOf(t.amount) }));

    // 规则 A：同金额、同方向、时间差 ≤ 10 分钟 → 只标记后发生的
    const byAmountType = new Map<string, Array<{ row: TxRow; ts: number; cents: number | null }>>();
    for (const c of candidates) {
      if (c.ts === null || c.cents === null) continue;
      const key = `${c.row.type}|${c.cents}`;
      const list = byAmountType.get(key);
      if (list) list.push(c as { row: TxRow; ts: number; cents: number });
      else byAmountType.set(key, [c as { row: TxRow; ts: number; cents: number }]);
    }
    for (const list of byAmountType.values()) {
      list.sort((a, b) => a.ts - b.ts || a.row.created_at.localeCompare(b.row.created_at) || a.row.id.localeCompare(b.row.id));
      for (let i = 1; i < list.length; i++) {
        const cur = list[i] as (typeof list)[number];
        for (let j = i - 1; j >= 0; j--) {
          const prev = list[j] as (typeof list)[number];
          if (cur.ts - prev.ts > TEN_MIN_MS) break;
          // 与更早的一笔相差 ≤10 分钟：当前这笔是“后发生/多余”的，记录所有命中对照
          addReason(cur.row.id, '10 分钟内同额同方向流水疑似重复', prev.row.id);
        }
      }
    }

    // 规则 B：同商户、同北京日 ≥ 2 笔 → 只标记后发生的（按发生时间、created_at、id 排序，最早的保留）
    const byMerchantDay = new Map<string, Array<{ row: TxRow; ts: number | null; cents: number | null; ord: number }>>();
    candidates.forEach((c, idx) => {
      const cp = (c.row.counterparty ?? '').trim().toLowerCase();
      if (cp === '' || !c.row.bj_day) return;
      const key = `${c.row.bj_day}|${cp}`;
      const entry = { row: c.row, ts: c.ts, cents: c.cents, ord: idx };
      const list = byMerchantDay.get(key);
      if (list) list.push(entry);
      else byMerchantDay.set(key, [entry]);
    });
    for (const list of byMerchantDay.values()) {
      if (list.length < 2) continue;
      list.sort((a, b) => {
        const ta = a.ts ?? Number.MAX_SAFE_INTEGER;
        const tb = b.ts ?? Number.MAX_SAFE_INTEGER;
        return ta - tb || a.row.created_at.localeCompare(b.row.created_at) || a.row.id.localeCompare(b.row.id) || a.ord - b.ord;
      });
      const earliest = list[0] as (typeof list)[number];
      for (let i = 1; i < list.length; i++) {
        addReason((list[i] as (typeof list)[number]).row.id, '同商户同日多笔疑似重复', earliest.row.id);
      }
    }

    const mergeBlockedReasonForPair = (a: TxRow, b: TxRow): string | null => {
      if (a.confirm_status !== 'confirmed' || b.confirm_status !== 'confirmed') {
        return '包含待确认流水，请先确认入账或关联通知';
      }
      if (a.type !== b.type) {
        return '收支方向相反，禁止直接合并';
      }
      if ((a.kind || 'payment') !== (b.kind || 'payment')) {
        return '退款与消费等不同类型记录，禁止直接合并';
      }
      if (a.kind === 'transfer' || b.kind === 'transfer') {
        return '内部转账记录不参与合并';
      }
      const ca = centsOf(a.amount);
      const cb = centsOf(b.amount);
      if (ca === null || cb === null || ca !== cb) {
        return '金额不一致，仅建议核实，不支持直接合并';
      }
      if (Number(a.is_shared ?? 0) !== Number(b.is_shared ?? 0)) {
        return '归属不同（家庭账与个人账），禁止直接合并';
      }
      const ta = parseTs(a.occurred_at);
      const tb = parseTs(b.occurred_at);
      if (ta === null || tb === null || Math.abs(ta - tb) > TEN_MIN_MS) {
        return '发生时间间隔超过 10 分钟，仅建议核实，不支持直接合并';
      }
      if ((a.split_json && a.split_json.trim() !== '') || (b.split_json && b.split_json.trim() !== '')) {
        return '包含 AA 分摊记录，暂不支持直接合并';
      }
      if (childRefundParents.has(a.id) || childRefundParents.has(b.id) || a.parent_txn_id || b.parent_txn_id) {
        return '关联退款记录无法自动迁移，暂不支持直接合并';
      }
      return null;
    };

    const ignoredFingerprints = loadIgnoredDuplicateFingerprints(db, ownerId);

    for (const t of txns) {
      // 已挂到待处理支付事件上的交易由事件条目代表，不重复列出
      if (linkedByEvent.has(t.id)) continue;
      const reasons = dupReasons.get(t.id);
      const cents = centsOf(t.amount);
      const baseTitle = firstNonEmpty(t.counterparty, t.note, t.category);
      const fp = duplicateContentFingerprint(ownerId, t);
      if (reasons && reasons.length > 0 && !ignoredFingerprints.has(fp)) {
        const peerSet = dupPeers.get(t.id);
        const groupRows: TxRow[] = [];
        const seenGroup = new Set<string>();
        const pushRow = (r: TxRow | undefined): void => {
          if (!r || seenGroup.has(r.id)) return;
          seenGroup.add(r.id);
          groupRows.push(r);
        };
        if (peerSet) {
          for (const pid of peerSet) pushRow(txById.get(pid));
        }
        pushRow(t);
        groupRows.sort((a, b) => {
          const ta = parseTs(a.occurred_at) ?? Number.MAX_SAFE_INTEGER;
          const tb = parseTs(b.occurred_at) ?? Number.MAX_SAFE_INTEGER;
          return ta - tb || a.created_at.localeCompare(b.created_at) || a.id.localeCompare(b.id);
        });

        let groupCanMerge = false;
        let firstBlockedReason: string | undefined;
        let sameAmountDiffMerchant = false;
        const candidateItems: ReconcileDuplicateCandidate[] = groupRows.map((row) => {
          let rowCanMerge = false;
          let rowBlocked: string | undefined;
          if (row.id === t.id) {
            for (const other of groupRows) {
              if (other.id === row.id) continue;
              const blocked = mergeBlockedReasonForPair(row, other);
              if (blocked === null) {
                rowCanMerge = true;
                groupCanMerge = true;
                const cpA = (row.counterparty ?? '').trim().toLowerCase();
                const cpB = (other.counterparty ?? '').trim().toLowerCase();
                if (cpA !== '' && cpB !== '' && cpA !== cpB) {
                  sameAmountDiffMerchant = true;
                }
              } else if (!rowBlocked) {
                rowBlocked = blocked;
              }
            }
          } else {
            const blocked = mergeBlockedReasonForPair(t, row);
            if (blocked === null) {
              rowCanMerge = true;
              groupCanMerge = true;
              const cpA = (t.counterparty ?? '').trim().toLowerCase();
              const cpB = (row.counterparty ?? '').trim().toLowerCase();
              if (cpA !== '' && cpB !== '' && cpA !== cpB) {
                sameAmountDiffMerchant = true;
              }
            } else {
              rowBlocked = blocked;
            }
          }
          if (!rowCanMerge && rowBlocked && !firstBlockedReason) {
            firstBlockedReason = rowBlocked;
          }
          return {
            id: row.id,
            title: firstNonEmpty(row.counterparty, row.note, row.category) ?? '未命名账单',
            counterparty: row.counterparty,
            note: row.note,
            category: row.category,
            source: row.source,
            amount: (centsOf(row.amount) ?? 0) / 100,
            type: row.type,
            kind: row.kind,
            confirm_status: row.confirm_status,
            is_shared: Number(row.is_shared ?? 0),
            occurred_at: row.occurred_at,
            updated_at: row.updated_at,
            has_split: Boolean(row.split_json && row.split_json.trim() !== ''),
            can_merge: rowCanMerge,
            ...(rowCanMerge || !rowBlocked ? {} : { merge_blocked_reason: rowBlocked }),
          };
        });

        const item: ReconcileItem = {
          key: `transaction:${t.id}`,
          kind: 'duplicate_suspect',
          title: baseTitle ?? '疑似重复账单',
          occurred_at: t.occurred_at,
          status: 'needs_me',
          source_id: t.id,
          detail: `疑似重复：${reasons.join('；')}`,
          fingerprint: fp,
          candidate_ids: candidateItems.map((c) => c.id),
          candidates: candidateItems,
          can_merge: groupCanMerge,
          ...(groupCanMerge || !firstBlockedReason ? {} : { merge_blocked_reason: firstBlockedReason }),
          ...(sameAmountDiffMerchant ? { same_amount_diff_merchant: true } : {}),
        };
        if (cents !== null) item.amount = cents / 100;
        items.push(item);
      } else if (t.confirm_status === 'pending') {
        const item: ReconcileItem = {
          key: `transaction:${t.id}`,
          kind: 'bill_pending',
          title: baseTitle ?? '待确认账单',
          occurred_at: t.occurred_at,
          status: 'needs_me',
          source_id: t.id,
          detail: '账单待确认',
        };
        if (cents !== null) item.amount = cents / 100;
        items.push(item);
      }
    }

    // 排序：需要我处理的在前，系统重试中在后；组内按发生时间倒序（最新在前），再按 key 稳定排序。
    const statusOrder: Record<ReconcileStatus, number> = { needs_me: 0, system_retrying: 1 };
    items.sort((a, b) => {
      const byStatus = statusOrder[a.status] - statusOrder[b.status];
      if (byStatus !== 0) return byStatus;
      const ta = parseTs(a.occurred_at) ?? 0;
      const tb = parseTs(b.occurred_at) ?? 0;
      return tb - ta || a.key.localeCompare(b.key);
    });
    return items;
}

export function registerReconcileRoutes(app: FastifyInstance): void {
  // v2.5.15：服务端疑似重复忽略指纹查询与批量写入（所有入口共享唯一真源）
  app.get('/api/reconcile/duplicate-ignores', async (req) => {
    const fps = Array.from(loadIgnoredDuplicateFingerprints(getDb(), req.member.id));
    return { fingerprints: fps };
  });

  app.post('/api/reconcile/duplicate-ignores', async (req) => {
    const body = (req.body ?? {}) as Record<string, unknown>;
    const rawList = Array.isArray(body.fingerprints)
      ? body.fingerprints
      : typeof body.fingerprint === 'string'
        ? [body.fingerprint]
        : [];
    const fps = rawList.filter((v): v is string => typeof v === 'string');
    const db = getDb();
    const added = addIgnoredDuplicateFingerprints(db, req.member.id, fps);
    return {
      added,
      fingerprints: Array.from(loadIgnoredDuplicateFingerprints(db, req.member.id)),
    };
  });

  // v2.5.15：取消疑似重复忽略（幂等）。DELETE 不携带请求体：指纹放 query（支持重复的
  // `fingerprints=` 或单个 `fingerprint=`），同时兼容 JSON body。只按当前成员作用域删除。
  app.delete('/api/reconcile/duplicate-ignores', async (req) => {
    const collect = (src: Record<string, unknown>): string[] => {
      const raw = src.fingerprints ?? src.fingerprint;
      const list = Array.isArray(raw) ? raw : typeof raw === 'string' ? [raw] : [];
      return list.filter((v): v is string => typeof v === 'string');
    };
    const query = (req.query ?? {}) as Record<string, unknown>;
    const body = (req.body ?? {}) as Record<string, unknown>;
    const db = getDb();
    const removed = removeIgnoredDuplicateFingerprints(db, req.member.id, [
      ...collect(query),
      ...collect(body),
    ]);
    return {
      removed,
      fingerprints: Array.from(loadIgnoredDuplicateFingerprints(db, req.member.id)),
    };
  });

  app.get('/api/reconcile/today', async (req) => {
    const member = req.member;
    const db = getDb();
    const date = shanghaiToday(new Date()).ymd;
    const items = collectReconcileItems(db, member.id);
    const needsMeCount = items.filter((i) => i.status === 'needs_me').length;
    const retryingCount = items.filter((i) => i.status === 'system_retrying').length;
    // ---- 4) v1.9 统一财务口径：本月已花（个人真实消费/净消费）+ 普通收入 + 待报销应收（单独列示） ----
    // 与 reports.ts / ai-data.ts 复用 modules/v19/reimburse.ts 的同一聚合：
    // 月度已花 = 原始支出 − 可报销部分(E) + 核销转个人承担(W) − 关联退款；报销到账不计普通收入。
    // 待核对 items 仍按现金流原始金额列示（待确认账单的金额尚未入账，不做净额调整）。
    let monthFinance: {
      month: string;
      month_spent: number;
      month_income: number;
      month_refund: number;
      month_cash_expense: number;
      month_reimbursed_offset: number;
      month_written_off_added: number;
      receivables: number;
      receivables_cents: number;
      receivables_count: number;
      finance_basis: 'net_consumption';
    } | null = null;
    try {
      const monthKey = date.slice(0, 7);
      const [mFrom, mTo] = shanghaiMonthRangeUtc(monthKey);
      const fin = computePeriodFinance(db, member.id, mFrom, mTo);
      const ledger = loadOwnerReimbLedger(db, member.id);
      const recv = summarizeReceivables(ledger);
      monthFinance = {
        month: monthKey,
        month_spent: fin.expense,
        month_income: fin.income,
        month_refund: fin.refund_total,
        month_cash_expense: fin.cash_expense,
        month_reimbursed_offset: fin.reimbursed_offset,
        month_written_off_added: fin.written_off_added,
        receivables: recv.total,
        receivables_cents: recv.total_cents,
        receivables_count: recv.outstanding_count,
        finance_basis: 'net_consumption',
      };
    } catch {
      monthFinance = null;
    }
    return {
      date,
      items,
      needs_me_count: needsMeCount,
      retrying_count: retryingCount,
      capabilities: { ledger_merge: true },
      ...(monthFinance ?? {}),
    };
  });
}
