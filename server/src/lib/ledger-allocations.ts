/**
 * LifeOS · 实际账本流水的跨模块分配校验（ledger-allocations）
 *
 * 总方案 §3.3 / §6.1：实际收支只按已确认流水计算；关联原流水时必须检查归属与已分配金额，
 * 同一笔回款/退款流水不能同时抵报销和售后两次，也不能在多张报销单 / 多条退款记录间复用。
 *
 * 本模块只做「读占用 + 判断」，不写任何业务表，也不改历史数据：
 *  - 占用来源（有效占用）：
 *      1) reimbursement_settlements.txn_id   → JOIN reimbursements 取 owner_id（报销到账）
 *      2) after_sales_ledger_links(txn_id, relation_type='refund') → 售后退款
 *      3) after_sales_refunds.txn_id 但缺少对应 refund link 的历史行（防御性兜底，同样视为占用）
 *    after_sales_ledger_links 的 relation_type='source'（原消费流水关联）不算占用。
 *  - 当前策略为「单笔实际流水独占」：只要已有任一占用，新的报销结算或售后退款都拒绝
 *    （409 txn_already_allocated）。同一退款记录用同一幂等键重试由 after-sales 在调用本校验前返回原结果，
 *    不会被误判为重复占用；报销结算没有幂等键，同一流水第二次提交一律拒绝。
 *  - 无占用时再校验本次金额（分）≤ 流水金额（元→分四舍五入），否则 409 txn_allocation_exceeds_amount。
 *  - 若占用记录的 owner_id 与流水 owner_id 不一致，拒绝新写入（409 txn_allocation_owner_mismatch）。
 *  - 并发：调用方必须在 SQLite 的写事务（BEGIN IMMEDIATE）内先校验再插入；本模块不自行开启事务。
 *  - 索引：ensureTxnAllocationIndexes 只补建 reimbursement_settlements(txn_id) 的部分唯一索引；
 *    旧库若已有重复 txn_id 则跳过建索引（不清理/不改写历史数据），新写入仍由事务内校验拦截。
 *    售后侧已有的 ux_after_sales_links_refund_txn 唯一索引继续生效。
 */
import type Database from 'better-sqlite3';
import { HttpError } from './sync.js';

export type TxnAllocationModule = 'reimbursement' | 'after_sales_refund';

/** 一条有效占用：一笔实际流水被某个业务记录用来抵一次回款/退款。金额单位：分。 */
export type TxnAllocation = {
  module: TxnAllocationModule;
  /** settlement.id；售后退款为 refund.id（旧数据缺 link 时同 refund.id，缺 refund 时为 link.id） */
  record_id: string;
  /** 业务父单：reimbursement_id 或 after-sales case_id */
  parent_id: string;
  owner_id: string;
  amount_cents: number;
  reimbursement_id?: string;
  refund_id?: string;
  case_id?: string;
  item_id?: string | null;
};

export type TxnAllocationConflictCode =
  | 'txn_allocation_owner_mismatch'
  | 'txn_already_allocated'
  | 'txn_allocation_exceeds_amount';

export type TxnAllocationConflict = {
  statusCode: 409;
  code: TxnAllocationConflictCode;
  message: string;
  extra: {
    txn_id: string;
    txn_owner_id: string;
    txn_amount_cents: number;
    allocated_cents: number;
    requested_cents: number;
    allocations: TxnAllocation[];
  };
};

export type TxnAllocationInspection = {
  txn_id: string;
  txn_owner_id: string | null;
  txn_type: string | null;
  txn_kind: string | null;
  txn_amount_cents: number;
  allocations: TxnAllocation[];
  allocated_cents: number;
};

type TxnRow = {
  id: string;
  owner_id: string;
  amount: number | null;
  type: string;
  kind: string | null;
  deleted_at: string | null;
};

function tableExists(db: Database.Database, name: string): boolean {
  return Boolean(db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name));
}

/** 账本金额以「元」REAL 存储，报销/售后以「分」INTEGER 存储；这里统一转成整数分。无效/非正金额按 0 计。 */
export function ledgerAmountToCents(amount: unknown): number {
  const yuan = typeof amount === 'number' ? amount : Number(amount);
  if (!Number.isFinite(yuan) || yuan <= 0) return 0;
  return Math.round(yuan * 100);
}

function getTxn(db: Database.Database, txnId: string): TxnRow | undefined {
  return db
    .prepare(`SELECT id, owner_id, amount, type, kind, deleted_at FROM transactions WHERE id = ?`)
    .get(txnId) as TxnRow | undefined;
}

/**
 * 列出某笔流水当前的全部有效占用（报销到账 + 售后退款）。只读，不校验归属/金额。
 * 表不存在（旧库尚未建售后表）时对应来源视为 0 条占用。
 */
export function listTxnAllocations(db: Database.Database, txnId: string): TxnAllocation[] {
  const out: TxnAllocation[] = [];

  if (tableExists(db, 'reimbursement_settlements') && tableExists(db, 'reimbursements')) {
    const rows = db
      .prepare(
        `SELECT s.id AS record_id, s.reimbursement_id AS reimbursement_id, r.owner_id AS owner_id, s.amount_cents AS amount_cents
           FROM reimbursement_settlements s
           LEFT JOIN reimbursements r ON r.id = s.reimbursement_id
          WHERE s.txn_id = ?
          ORDER BY s.settled_at ASC, s.id ASC`,
      )
      .all(txnId) as Array<{
      record_id: string;
      reimbursement_id: string;
      owner_id: string | null;
      amount_cents: number | null;
    }>;
    for (const row of rows) {
      out.push({
        module: 'reimbursement',
        record_id: row.record_id,
        parent_id: row.reimbursement_id,
        // 关联报销单缺失（孤儿行）时留空 owner，后续会按归属不一致拒绝新写入，而不是当作无占用
        owner_id: row.owner_id ?? '',
        amount_cents: Math.round(Number(row.amount_cents) || 0),
        reimbursement_id: row.reimbursement_id,
      });
    }
  }

  if (tableExists(db, 'after_sales_ledger_links')) {
    const rows = db
      .prepare(
        `SELECT l.id AS link_id, l.owner_id AS link_owner_id, l.case_id AS case_id, l.item_id AS item_id,
                l.refund_id AS refund_id, l.amount_cents AS link_amount_cents,
                r.id AS joined_refund_id, r.owner_id AS refund_owner_id, r.amount_cents AS refund_amount_cents
           FROM after_sales_ledger_links l
           LEFT JOIN after_sales_refunds r ON r.id = l.refund_id
          WHERE l.relation_type = 'refund' AND l.txn_id = ?
          ORDER BY l.created_at ASC, l.id ASC`,
      )
      .all(txnId) as Array<{
      link_id: string;
      link_owner_id: string;
      case_id: string;
      item_id: string | null;
      refund_id: string | null;
      link_amount_cents: number | null;
      joined_refund_id: string | null;
      refund_owner_id: string | null;
      refund_amount_cents: number | null;
    }>;
    for (const row of rows) {
      const refundId = row.joined_refund_id ?? row.refund_id ?? null;
      const amount = row.link_amount_cents ?? row.refund_amount_cents ?? 0;
      out.push({
        module: 'after_sales_refund',
        record_id: refundId ?? row.link_id,
        parent_id: row.case_id,
        owner_id: row.link_owner_id,
        amount_cents: Math.round(Number(amount) || 0),
        ...(refundId ? { refund_id: refundId } : {}),
        case_id: row.case_id,
        item_id: row.item_id,
      });
    }
  }

  // 防御性兜底：历史/异常数据里 after_sales_refunds.txn_id 有值但缺 refund link，也算占用
  if (tableExists(db, 'after_sales_refunds')) {
    const hasLinks = tableExists(db, 'after_sales_ledger_links');
    const rows = db
      .prepare(
        `SELECT r.id AS refund_id, r.case_id AS case_id, r.item_id AS item_id, r.owner_id AS owner_id, r.amount_cents AS amount_cents
           FROM after_sales_refunds r
          WHERE r.txn_id = ?
            ${
              hasLinks
                ? `AND NOT EXISTS (
                     SELECT 1 FROM after_sales_ledger_links l
                      WHERE l.refund_id = r.id AND l.relation_type = 'refund'
                   )`
                : ''
            }
          ORDER BY r.created_at ASC, r.id ASC`,
      )
      .all(txnId) as Array<{
      refund_id: string;
      case_id: string;
      item_id: string | null;
      owner_id: string;
      amount_cents: number | null;
    }>;
    for (const row of rows) {
      out.push({
        module: 'after_sales_refund',
        record_id: row.refund_id,
        parent_id: row.case_id,
        owner_id: row.owner_id,
        amount_cents: Math.round(Number(row.amount_cents) || 0),
        refund_id: row.refund_id,
        case_id: row.case_id,
        item_id: row.item_id,
      });
    }
  }

  return out;
}

/** 读取某笔流水的分配快照（流水本身 + 全部有效占用 + 累计已分配分）。 */
export function inspectTxnAllocations(db: Database.Database, txnId: string): TxnAllocationInspection {
  const txn = getTxn(db, txnId);
  const allocations = listTxnAllocations(db, txnId);
  return {
    txn_id: txnId,
    txn_owner_id: txn?.owner_id ?? null,
    txn_type: txn?.type ?? null,
    txn_kind: txn?.kind ?? null,
    txn_amount_cents: ledgerAmountToCents(txn?.amount),
    allocations,
    allocated_cents: allocations.reduce((sum, a) => sum + a.amount_cents, 0),
  };
}

/**
 * 判断本次想占用 txnId 的业务是否可以写入。无冲突返回 null；有冲突返回可供抛出的结构。
 * 不抛异常、不写库；调用方负责把 conflict 映射为 HttpError（售后需要把「已有退款占用」映射成旧错误码）。
 */
export function findTxnAllocationConflict(
  db: Database.Database,
  input: { txnId: string; ownerId: string; requestedCents: number },
): TxnAllocationConflict | null {
  const txn = getTxn(db, input.txnId);
  // 流水不存在/已删除/不属本人属于调用方原有的 404/400 校验；这里不改变旧错误码优先级
  if (!txn || txn.deleted_at) return null;

  const allocations = listTxnAllocations(db, input.txnId);
  const allocated = allocations.reduce((sum, a) => sum + a.amount_cents, 0);
  const txnAmountCents = ledgerAmountToCents(txn.amount);
  const base = {
    txn_id: input.txnId,
    txn_owner_id: txn.owner_id,
    txn_amount_cents: txnAmountCents,
    allocated_cents: allocated,
    requested_cents: input.requestedCents,
    allocations,
  };

  if (txn.owner_id !== input.ownerId) {
    return {
      statusCode: 409,
      code: 'txn_allocation_owner_mismatch',
      message: '关联交易不属于当前成员，不能分配',
      extra: base,
    };
  }

  const mismatched = allocations.find((a) => a.owner_id !== txn.owner_id);
  if (mismatched) {
    return {
      statusCode: 409,
      code: 'txn_allocation_owner_mismatch',
      message: '该流水存在归属不一致的历史占用，已拒绝新的分配',
      extra: base,
    };
  }

  if (allocations.length > 0) {
    return {
      statusCode: 409,
      code: 'txn_already_allocated',
      message: '该流水已被报销到账或售后退款占用，一笔实际流水只能分配一次',
      extra: base,
    };
  }

  if (input.requestedCents > txnAmountCents) {
    return {
      statusCode: 409,
      code: 'txn_allocation_exceeds_amount',
      message: `本次分配金额超过关联流水金额（流水 ${(txnAmountCents / 100).toFixed(2)} 元，本次 ${(input.requestedCents / 100).toFixed(2)} 元）`,
      extra: base,
    };
  }

  return null;
}

/** 把 findTxnAllocationConflict 的结果抛成统一 HttpError（409 + 明细）。 */
export function throwTxnAllocationConflict(conflict: TxnAllocationConflict): never {
  throw new HttpError(conflict.statusCode, conflict.code, conflict.message, conflict.extra);
}

/**
 * 惰性、幂等地补建「同一报销结算流水只能出现一次」的唯一索引（不碰业务数据）。
 * - 旧库如果已经有重复 txn_id，跳过建索引，不清理历史；返回 false。
 * - 索引名为 ux_reimbursement_settlements_txn，WHERE txn_id IS NOT NULL（NULL 不受限）。
 * - 可在写事务内调用；创建失败（如并发/脏数据）只返回 false，不抛异常，不阻断新写入的既有校验。
 */
export function ensureTxnAllocationIndexes(db: Database.Database): { reimbursement_txn_unique: boolean } {
  let unique = false;
  try {
    if (tableExists(db, 'reimbursement_settlements')) {
      const existing = db
        .prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'index' AND name = 'ux_reimbursement_settlements_txn'`)
        .get();
      if (existing) {
        unique = true;
      } else {
        const duplicate = db
          .prepare(
            `SELECT 1 AS x FROM reimbursement_settlements
              WHERE txn_id IS NOT NULL
              GROUP BY txn_id HAVING COUNT(*) > 1 LIMIT 1`,
          )
          .get();
        if (!duplicate) {
          db.exec(
            `CREATE UNIQUE INDEX IF NOT EXISTS ux_reimbursement_settlements_txn
               ON reimbursement_settlements(txn_id) WHERE txn_id IS NOT NULL`,
          );
          unique = true;
        }
      }
    }
  } catch {
    unique = false;
  }
  return { reimbursement_txn_unique: unique };
}
