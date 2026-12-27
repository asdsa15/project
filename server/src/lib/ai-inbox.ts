/**
 * LifeOS §7 统一录入收件箱（ai-inbox.ts）
 *
 * 能力与硬约束：
 *  1. 任何输入（文字、短信粘贴、允许的图片 OCR 文本、转发内容、离线转写）先执行 §2 数据边界检查；
 *     药盒、处方、证件、含敏感字段保单直接拦截，绝不入云、绝不入队。
 *  2. 快递短信先剥离取件凭证（取件码/手机号），不发给云端模型。
 *  3. 支持 10 类日常合成/真实输入拆分为可独立确认的子提案，带字段级置信度（high/medium/low）。
 *  4. 金额统一按最小货币单位（分）计算：subtotal_cents - discount_cents + surcharge_cents === paid_amount_cents，
 *     不符时阻止对应金额项提交，须人工核对修改后再提交。
 *  5. 去重键：(owner_id, batch_id, sub_item_id) 唯一约束；相同内容哈希仅提示疑似重复（suspected_duplicate）。
 *  6. 支持部分确认、仅重试失败项、逐项独立撤销，撤销前检查目标记录版本，已被手工修改时提示冲突并保留新值。
 */
import type Database from 'better-sqlite3';
import { createHash, randomUUID } from 'node:crypto';
import type { Member } from '../auth/index.js';
import { nowIso } from '../db/index.js';
import {
  checkOutboundBoundary,
  isAiFeatureEnabled,
  scrubPickupCredentialsForModel,
} from './ai-boundary.js';
import { HttpError } from './sync.js';
import {
  associateVoucher,
  associationFailure,
  type AssociationChoice,
} from './receipt-association.js';

type Db = Database.Database;

export const INBOX_CATEGORIES = [
  'receipt',
  'express_sms',
  'school_notice',
  'ticket',
  'utility_bill',
  'shopping_list',
  'schedule',
  'product_label',
  'meeting_notice',
  'return_notice',
] as const;
export type InboxCategory = (typeof INBOX_CATEGORIES)[number];

export type InboxItemStatus = 'pending' | 'committed' | 'failed' | 'undone';
export type FieldConfidence = 'high' | 'medium' | 'low';

export type InboxProposalItem = {
  sub_item_id: string;
  action_type: 'transaction' | 'pantry' | 'todo' | 'shopping' | 'package' | 'trip' | 'event';
  title: string;
  fields: Record<string, unknown>;
  field_confidence: Record<string, FieldConfidence>;
  needs_manual_check: boolean;
  money_mismatch?: boolean;
  status: InboxItemStatus;
  result_id?: string | null;
  committed_updated_at?: string | null;
  error?: string | null;
};

export type InboxBatchResult = {
  batch_id: string;
  owner_id: string;
  category: InboxCategory;
  content_hash: string;
  suspected_duplicate: boolean;
  stripped_credentials: number;
  items: InboxProposalItem[];
  created_at: string;
};

const readyDbs = new WeakSet<object>();

export function ensureInboxTables(db: Db): void {
  if (readyDbs.has(db)) return;
  db.exec(`
    CREATE TABLE IF NOT EXISTS ai_inbox_batches (
      id             TEXT PRIMARY KEY,
      owner_id       TEXT NOT NULL,
      category       TEXT NOT NULL,
      content_hash   TEXT NOT NULL,
      source_channel TEXT NOT NULL DEFAULT 'text',
      created_at     TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_ai_inbox_batches_owner_hash ON ai_inbox_batches(owner_id, content_hash);

    CREATE TABLE IF NOT EXISTS ai_inbox_items (
      owner_id             TEXT NOT NULL,
      batch_id             TEXT NOT NULL,
      sub_item_id          TEXT NOT NULL,
      action_type          TEXT NOT NULL,
      title                TEXT NOT NULL,
      fields_json          TEXT NOT NULL,
      confidence_json      TEXT NOT NULL,
      needs_manual_check   INTEGER NOT NULL DEFAULT 0,
      money_mismatch       INTEGER NOT NULL DEFAULT 0,
      status               TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','committed','failed','undone')),
      result_id            TEXT,
      committed_updated_at TEXT,
      last_error           TEXT,
      created_at           TEXT NOT NULL,
      updated_at           TEXT NOT NULL,
      PRIMARY KEY (owner_id, batch_id, sub_item_id)
    );
  `);
  readyDbs.add(db);
}

/** 金额校验（按分）：subtotal - discount + surcharge === paid */
export function verifyReceiptAmountsCents(input: {
  subtotal_cents: number;
  discount_cents?: number;
  surcharge_cents?: number;
  paid_amount_cents: number;
}): { valid: boolean; expected_paid_cents: number; diff_cents: number } {
  const sub = Math.round(input.subtotal_cents);
  const disc = Math.round(input.discount_cents ?? 0);
  const sur = Math.round(input.surcharge_cents ?? 0);
  const paid = Math.round(input.paid_amount_cents);
  const expected = sub - disc + sur;
  const diff = paid - expected;
  return { valid: diff === 0 && paid > 0, expected_paid_cents: expected, diff_cents: diff };
}

function sha256(text: string): string {
  return createHash('sha256').update(text.trim().replace(/\s+/g, ' ')).digest('hex').slice(0, 32);
}

function detectCategory(text: string, hint?: string): InboxCategory {
  if (hint && (INBOX_CATEGORIES as readonly string[]).includes(hint)) return hint as InboxCategory;
  if (/(小票|实付|小计|优惠|收银|超市|买菜)/.test(text)) return 'receipt';
  if (/(快递|包裹|运单|顺丰|中通|圆通|韵达|京东快递|极兔|菜鸟|驿站|取件)/.test(text)) return 'express_sms';
  if (/(学校|老师|家长会|班级|作业|返校|放学)/.test(text)) return 'school_notice';
  if (/(高铁|动车|航班|车次|检票口|站台|出发|到达|票价)/.test(text)) return 'ticket';
  if (/(水费|电费|燃气费|宽带费|物业费|账单金额|缴费截止)/.test(text)) return 'utility_bill';
  if (/(课表|课程|第\d节|教室|周一|周二|周三)/.test(text)) return 'schedule';
  if (/(保质期|生产日期|净含量|配料|贮存条件)/.test(text)) return 'product_label';
  if (/(会议|参会|会议室|腾讯会议|议程)/.test(text)) return 'meeting_notice';
  if (/(退货|退款|售后|退回|寄回)/.test(text)) return 'return_notice';
  return 'shopping_list';
}

function extractDateYmd(text: string, fallbackYmd: string): { ymd: string; confidence: FieldConfidence } {
  const m = /(20\d{2})[-/.年](\d{1,2})[-/.月](\d{1,2})/.exec(text);
  if (m) {
    const ymd = `${m[1]}-${String(Number(m[2])).padStart(2, '0')}-${String(Number(m[3])).padStart(2, '0')}`;
    return { ymd, confidence: 'high' };
  }
  return { ymd: fallbackYmd, confidence: 'low' };
}

function extractMoneyCents(text: string, labelRe: RegExp): number | null {
  const m = labelRe.exec(text);
  if (!m || !m[1]) return null;
  const v = Number(m[1]);
  return Number.isFinite(v) && v >= 0 ? Math.round(v * 100) : null;
}

/**
 * 统一录入解析入口（先执行 §2 边界检查，再拆分独立子提案并持久化为 pending）。
 */
export function ingestInboxInput(
  db: Db,
  ownerId: string,
  input: {
    text: string;
    categoryHint?: string;
    sourceChannel?: 'text' | 'sms' | 'image_ocr' | 'forward' | 'offline_voice';
    structuredReceipt?: {
      merchant?: string;
      occurred_at?: string;
      subtotal_cents: number;
      discount_cents?: number;
      surcharge_cents?: number;
      paid_amount_cents: number;
      items: Array<{ name: string; qty?: string; unit?: string; is_food?: boolean; category?: string }>;
    };
    nowMs?: number;
  },
): InboxBatchResult {
  if (!isAiFeatureEnabled('inbox')) {
    throw new HttpError(503, 'feature_disabled', '统一录入收件箱功能当前已关闭');
  }
  ensureInboxTables(db);
  const rawText = String(input.text ?? '').trim();
  if (!rawText && !input.structuredReceipt) {
    throw new HttpError(400, 'empty_input', '录入内容不能为空');
  }

  // §2 发送前强制边界检查：健康、用药、证件、敏感保单直接拦截
  const boundary = checkOutboundBoundary(rawText);
  if (boundary.blocked) {
    throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止进入 AI 收件箱');
  }

  const nowMs = input.nowMs ?? Date.now();
  const now = new Date(nowMs).toISOString();
  const today = new Date(nowMs + 8 * 3_600_000).toISOString().slice(0, 10);

  // §7 快递短信先剥离取件凭证再做后续处理
  const { cleaned: safeText, strippedCount } = scrubPickupCredentialsForModel(rawText);
  const category = input.structuredReceipt ? 'receipt' : detectCategory(safeText, input.categoryHint);
  const contentHash = sha256(safeText || JSON.stringify(input.structuredReceipt));

  const priorDup = db
    .prepare(`SELECT id FROM ai_inbox_batches WHERE owner_id = ? AND content_hash = ? LIMIT 1`)
    .get(ownerId, contentHash) as { id: string } | undefined;

  const batchId = randomUUID();
  const proposals: InboxProposalItem[] = [];

  if (category === 'receipt') {
    const r = input.structuredReceipt;
    if (r) {
      const check = verifyReceiptAmountsCents({
        subtotal_cents: r.subtotal_cents,
        discount_cents: r.discount_cents ?? 0,
        surcharge_cents: r.surcharge_cents ?? 0,
        paid_amount_cents: r.paid_amount_cents,
      });
      proposals.push({
        sub_item_id: 'tx_1',
        action_type: 'transaction',
        title: `记账：${r.merchant || '商超小票'} ${(r.paid_amount_cents / 100).toFixed(2)} 元`,
        fields: {
          amount_cents: r.paid_amount_cents,
          amount: r.paid_amount_cents / 100,
          subtotal_cents: r.subtotal_cents,
          discount_cents: r.discount_cents ?? 0,
          surcharge_cents: r.surcharge_cents ?? 0,
          tx_type: 'expense',
          category: '买菜',
          occurred_at: r.occurred_at || today,
          note: r.merchant ? `${r.merchant}小票` : '小票消费',
        },
        field_confidence: {
          amount: check.valid ? 'high' : 'low',
          occurred_at: r.occurred_at ? 'high' : 'low',
          merchant: r.merchant ? 'high' : 'medium',
        },
        needs_manual_check: !check.valid || !r.occurred_at,
        money_mismatch: !check.valid,
        status: 'pending',
      });
      r.items.forEach((it, idx) => {
        if (it.is_food === false) return;
        proposals.push({
          sub_item_id: `pantry_${idx + 1}`,
          action_type: 'pantry',
          title: `补库存：${it.name}${it.qty ? ` (${it.qty})` : ''}`,
          fields: {
            name: it.name.trim().slice(0, 100),
            qty: it.qty ?? '1份',
            unit: it.unit ?? null,
            category: it.category ?? '蔬菜',
            location: '冷藏',
          },
          field_confidence: {
            name: 'high',
            qty: it.qty ? 'high' : 'low',
          },
          needs_manual_check: !it.qty,
          status: 'pending',
        });
      });
    } else {
      const paidCents = extractMoneyCents(safeText, /(?:实付|合计|总计|支付)\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)/) ?? 0;
      const subCents = extractMoneyCents(safeText, /(?:小计|商品金额)\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)/) ?? paidCents;
      const discCents = extractMoneyCents(safeText, /(?:优惠|折扣|满减)\s*[-¥￥]?\s*(\d+(?:\.\d{1,2})?)/) ?? 0;
      const surCents = extractMoneyCents(safeText, /(?:配送费|打包费|附加费)\s*[+¥￥]?\s*(\d+(?:\.\d{1,2})?)/) ?? 0;
      const check = paidCents > 0
        ? verifyReceiptAmountsCents({ subtotal_cents: subCents, discount_cents: discCents, surcharge_cents: surCents, paid_amount_cents: paidCents })
        : { valid: false, expected_paid_cents: 0, diff_cents: 0 };
      const dateInfo = extractDateYmd(safeText, today);
      proposals.push({
        sub_item_id: 'tx_1',
        action_type: 'transaction',
        title: `记账：小票 ${(paidCents / 100).toFixed(2)} 元`,
        fields: {
          amount_cents: paidCents,
          amount: paidCents / 100,
          subtotal_cents: subCents,
          discount_cents: discCents,
          surcharge_cents: surCents,
          tx_type: 'expense',
          category: '买菜',
          occurred_at: dateInfo.ymd,
          note: safeText.slice(0, 60),
        },
        field_confidence: { amount: check.valid ? 'high' : 'low', occurred_at: dateInfo.confidence },
        needs_manual_check: !check.valid || dateInfo.confidence === 'low',
        money_mismatch: !check.valid,
        status: 'pending',
      });
    }
  } else if (category === 'express_sms') {
    const carrierMatch = /(顺丰|中通|圆通|申通|韵达|极兔|京东|邮政|德邦)/.exec(safeText);
    const trackingMatch = /\b([A-Z]{2}\d{9,15}|\d{12,18})\b/.exec(safeText);
    proposals.push({
      sub_item_id: 'pkg_1',
      action_type: 'package',
      title: `快递跟踪：${carrierMatch?.[1] ?? '未知快递'}包裹`,
      fields: {
        title: `${carrierMatch?.[1] ?? '快递'}包裹`,
        carrier: carrierMatch?.[1] ?? '其他',
        tracking_no: trackingMatch?.[1] ?? '',
        status: 'pending_pickup',
      },
      field_confidence: {
        carrier: carrierMatch ? 'high' : 'low',
        tracking_no: trackingMatch ? 'high' : 'low',
      },
      needs_manual_check: !trackingMatch,
      status: 'pending',
    });
  } else if (category === 'ticket') {
    const dateInfo = extractDateYmd(safeText, today);
    const priceCents = extractMoneyCents(safeText, /(?:票价|金额|实付)\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)/);
    proposals.push({
      sub_item_id: 'trip_1',
      action_type: 'trip',
      title: `行程：${safeText.slice(0, 28)}`,
      fields: {
        city_name: safeText.slice(0, 20),
        start_date: dateInfo.ymd,
        notes: safeText.slice(0, 80),
      },
      field_confidence: { start_date: dateInfo.confidence, city_name: 'medium' },
      needs_manual_check: dateInfo.confidence === 'low',
      status: 'pending',
    });
    if (priceCents && priceCents > 0) {
      proposals.push({
        sub_item_id: 'tx_ticket_1',
        action_type: 'transaction',
        title: `交通支出：${(priceCents / 100).toFixed(2)} 元`,
        fields: {
          amount_cents: priceCents,
          amount: priceCents / 100,
          tx_type: 'expense',
          category: '交通',
          occurred_at: dateInfo.ymd,
          note: '车票/出行',
        },
        field_confidence: { amount: 'high', occurred_at: dateInfo.confidence },
        needs_manual_check: dateInfo.confidence === 'low',
        status: 'pending',
      });
    }
  } else if (category === 'utility_bill' || category === 'return_notice') {
    const dateInfo = extractDateYmd(safeText, today);
    const amountCents = extractMoneyCents(safeText, /(?:金额|应缴|实付|退款)\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)/) ?? 0;
    const isReturn = category === 'return_notice';
    proposals.push({
      sub_item_id: isReturn ? 'tx_refund_1' : 'tx_util_1',
      action_type: 'transaction',
      title: `${isReturn ? '退款入账' : '生活缴费'}：${(amountCents / 100).toFixed(2)} 元`,
      fields: {
        amount_cents: amountCents,
        amount: amountCents / 100,
        tx_type: isReturn ? 'income' : 'expense',
        kind: isReturn ? 'refund' : 'payment',
        category: isReturn ? '退款' : '居住',
        occurred_at: dateInfo.ymd,
        note: safeText.slice(0, 60),
      },
      field_confidence: { amount: amountCents > 0 ? 'high' : 'low', occurred_at: dateInfo.confidence },
      needs_manual_check: amountCents <= 0 || dateInfo.confidence === 'low',
      money_mismatch: amountCents <= 0,
      status: 'pending',
    });
  } else if (category === 'shopping_list') {
    const tokens = safeText
      .split(/[,，、\n;；]+/)
      .map((t) => t.trim())
      .filter((t) => t.length > 0)
      .slice(0, 15);
    tokens.forEach((tok, idx) => {
      proposals.push({
        sub_item_id: `shop_${idx + 1}`,
        action_type: 'shopping',
        title: `购物清单：${tok.slice(0, 30)}`,
        fields: { title: tok.slice(0, 60), qty: null },
        field_confidence: { title: 'high' },
        needs_manual_check: false,
        status: 'pending',
      });
    });
  } else if (category === 'product_label') {
    const dateInfo = extractDateYmd(safeText, today);
    proposals.push({
      sub_item_id: 'pantry_label_1',
      action_type: 'pantry',
      title: `入库：${safeText.slice(0, 28)}`,
      fields: {
        name: safeText.slice(0, 40),
        qty: '1份',
        expiry_date: dateInfo.confidence === 'high' ? dateInfo.ymd : null,
        location: '冷藏',
      },
      field_confidence: { name: 'medium', expiry_date: dateInfo.confidence },
      needs_manual_check: true,
      status: 'pending',
    });
  } else {
    // school_notice / schedule / meeting_notice -> todo
    const dateInfo = extractDateYmd(safeText, today);
    proposals.push({
      sub_item_id: 'todo_1',
      action_type: 'todo',
      title: `待办提醒：${safeText.slice(0, 40)}`,
      fields: { title: safeText.slice(0, 120), due_date: dateInfo.ymd },
      field_confidence: { title: 'high', due_date: dateInfo.confidence },
      needs_manual_check: dateInfo.confidence === 'low',
      status: 'pending',
    });
  }

  db.transaction(() => {
    db.prepare(
      `INSERT INTO ai_inbox_batches (id, owner_id, category, content_hash, source_channel, created_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
    ).run(batchId, ownerId, category, contentHash, input.sourceChannel ?? 'text', now);

    const ins = db.prepare(
      `INSERT INTO ai_inbox_items (
        owner_id, batch_id, sub_item_id, action_type, title, fields_json, confidence_json,
        needs_manual_check, money_mismatch, status, result_id, committed_updated_at, last_error,
        created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', NULL, NULL, NULL, ?, ?)`,
    );
    for (const p of proposals) {
      ins.run(
        ownerId,
        batchId,
        p.sub_item_id,
        p.action_type,
        p.title,
        JSON.stringify(p.fields),
        JSON.stringify(p.field_confidence),
        p.needs_manual_check ? 1 : 0,
        p.money_mismatch ? 1 : 0,
        now,
        now,
      );
    }
  })();

  return {
    batch_id: batchId,
    owner_id: ownerId,
    category,
    content_hash: contentHash,
    suspected_duplicate: Boolean(priorDup),
    stripped_credentials: strippedCount,
    items: proposals,
    created_at: now,
  };
}

/**
 * §7 部分确认与幂等提交（含服务端字段重算与校验）：
 *  - 同一 (owner_id, batch_id, sub_item_id) 重复提交直接返回 repeated=true 与原 result_id，绝不重复写库；
 *  - 若存在金额不符（money_mismatch）且未通过 edits 修正，阻止提交该金额项并返回 failed；
 *  - 每项独立落库，部分失败不影响已成功项，可仅重试失败项。
 */
/**
 * B1：AI 收件箱项的显式关联选择（来自 edits[subId] 合并后的字段）。
 *  - associate_transaction_id / transaction_id → 关联指定已有流水；
 *  - associate_new=true / force_new=true / associate_action='new' → 明确选择新建；
 *  - 缺省 → 无显式选择（仅可信编号/已确认关系可复用；同日同额候选只返回 needs_confirmation）。
 */
function parseInboxAssociationChoice(fields: Record<string, unknown>): AssociationChoice | null {
  const tid = fields.associate_transaction_id ?? fields.transaction_id;
  if (typeof tid === 'string' && tid.trim() !== '') return { action: 'link', transactionId: tid.trim() };
  if (fields.associate_new === true || fields.force_new === true || fields.associate_action === 'new') return { action: 'new' };
  if (fields.associate_action === 'skip') return { action: 'skip' };
  return null;
}

export function commitInboxItems(
  db: Db,
  member: Member,
  batchId: string,
  subItemIds: string[],
  edits?: Record<string, Record<string, unknown>>,
): {
  batch_id: string;
  results: Array<{
    sub_item_id: string;
    ok: boolean;
    repeated?: boolean;
    result_id?: string | null;
    status: InboxItemStatus;
    error?: string;
    message?: string;
    candidates?: unknown[];
    differences?: unknown[];
    conflicts?: unknown[];
    matched_by?: string | null;
  }>;
} {
  ensureInboxTables(db);
  const results: Array<{
    sub_item_id: string;
    ok: boolean;
    repeated?: boolean;
    result_id?: string | null;
    status: InboxItemStatus;
    error?: string;
    message?: string;
    candidates?: unknown[];
    differences?: unknown[];
    conflicts?: unknown[];
    matched_by?: string | null;
  }> = [];

  for (const subId of subItemIds) {
    const row = db
      .prepare(`SELECT * FROM ai_inbox_items WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`)
      .get(member.id, batchId, subId) as
      | {
          action_type: string;
          fields_json: string;
          money_mismatch: number;
          status: InboxItemStatus;
          result_id: string | null;
        }
      | undefined;
    if (!row) {
      results.push({ sub_item_id: subId, ok: false, status: 'failed', error: 'item_not_found' });
      continue;
    }
    if (row.status === 'committed' && row.result_id) {
      results.push({ sub_item_id: subId, ok: true, repeated: true, result_id: row.result_id, status: 'committed' });
      continue;
    }

    let fields: Record<string, unknown> = {};
    try {
      fields = JSON.parse(row.fields_json) as Record<string, unknown>;
    } catch { /* ignore */ }
    if (edits && edits[subId]) {
      fields = { ...fields, ...edits[subId] };
    }
    // 内部标记：本次提交是复用已有流水（而非新建）。放在 fields_json 里供撤销时判断「只解除关联不删原账」。
    delete fields._reused_transaction;

    // 服务端重新校验边界与金额
    const boundaryCheck = checkOutboundBoundary(JSON.stringify(fields));
    if (boundaryCheck.blocked) {
      results.push({ sub_item_id: subId, ok: false, status: 'failed', error: boundaryCheck.reasonCode ?? 'boundary_blocked' });
      continue;
    }
    let reusedTransactionId: string | null = null;
    if (row.action_type === 'transaction') {
      const paidCents = typeof fields.amount_cents === 'number'
        ? Math.round(fields.amount_cents)
        : Math.round((Number(fields.amount) || 0) * 100);
      if (paidCents <= 0) {
        results.push({ sub_item_id: subId, ok: false, status: 'failed', error: 'invalid_amount' });
        continue;
      }
      if (typeof fields.subtotal_cents === 'number') {
        const check = verifyReceiptAmountsCents({
          subtotal_cents: Number(fields.subtotal_cents),
          discount_cents: Number(fields.discount_cents ?? 0),
          surcharge_cents: Number(fields.surcharge_cents ?? 0),
          paid_amount_cents: paidCents,
        });
        if (!check.valid) {
          db.prepare(`UPDATE ai_inbox_items SET status = 'failed', money_mismatch = 1, last_error = 'amount_mismatch', updated_at = ? WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`)
            .run(nowIso(), member.id, batchId, subId);
          results.push({ sub_item_id: subId, ok: false, status: 'failed', error: 'amount_mismatch' });
          continue;
        }
      }
      fields.amount = paidCents / 100;

      // B1 账单判断：与支付事件 / 账单导入 / 小票共用关联规则。
      // 可信编号或已确认凭证关系 → 核对本人/方向/币种/金额/有效状态后复用；冲突或原账被占用 → 不覆盖；
      // 无可靠编号 → 即使只有一笔同日同额候选也只返回候选，需用户显式选择（associate_transaction_id / associate_new）。
      const direction: 'expense' | 'income' = fields.tx_type === 'income' ? 'income' : 'expense';
      const occurredAtRaw = String(fields.occurred_at || nowIso().slice(0, 10));
      const explicitChoice = parseInboxAssociationChoice(fields);
      const association = associateVoucher(db, {
        source: 'ai_inbox',
        voucherId: `${batchId}:${subId}`,
        ownerId: member.id,
        amountCents: paidCents,
        direction,
        occurredAt: occurredAtRaw,
        kind: fields.kind ? String(fields.kind) : 'payment',
        transactionNo: typeof fields.transaction_no === 'string' ? fields.transaction_no : null,
        explicit: explicitChoice,
      });
      if (association.decision === 'skip') {
        results.push({ sub_item_id: subId, ok: false, status: row.status, error: 'association_skipped' });
        continue;
      }
      if (association.decision === 'conflict' || association.decision === 'needs_confirmation') {
        const failure = associationFailure(association);
        db.prepare(
          `UPDATE ai_inbox_items SET last_error = ?, updated_at = ? WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
        ).run(failure.code, nowIso(), member.id, batchId, subId);
        results.push({
          sub_item_id: subId,
          ok: false,
          status: row.status,
          error: failure.code,
          message: failure.message,
          candidates: association.decision === 'needs_confirmation' ? association.candidates : [],
          differences: association.differences,
          conflicts: association.conflicts,
        });
        continue;
      }
      reusedTransactionId = association.decision === 'reuse' ? association.transactionId : null;
    }

    try {
      const committed = db.transaction(() => {
        const ts = nowIso();
        const generatedId = randomUUID();
        const resultId = reusedTransactionId ?? generatedId;
        if (row.action_type === 'transaction') {
          if (!reusedTransactionId) {
            db.prepare(
              `INSERT INTO transactions (id, owner_id, type, amount, category, occurred_at, note, kind, confirm_status, dedup_hash, channel_txn_no, created_at, updated_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'confirmed', ?, ?, ?, ?)`,
            ).run(
              resultId,
              member.id,
              fields.tx_type === 'income' ? 'income' : 'expense',
              Number(fields.amount),
              String(fields.category || '其他'),
              String(fields.occurred_at || ts.slice(0, 10)),
              String(fields.note || ''),
              fields.kind ? String(fields.kind) : 'payment',
              `ai-inbox:${batchId}:${subId}`,
              typeof fields.transaction_no === 'string' && fields.transaction_no.trim() !== '' ? fields.transaction_no.trim() : null,
              ts,
              ts,
            );
          }
        } else if (row.action_type === 'pantry') {
          db.prepare(
            `INSERT INTO pantry_items (id, owner_id, name, qty, category, expiry_date, location, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          ).run(
            resultId,
            member.id,
            String(fields.name || '食材'),
            fields.qty != null ? String(fields.qty) : null,
            fields.category != null ? String(fields.category) : null,
            fields.expiry_date != null ? String(fields.expiry_date) : null,
            fields.location != null ? String(fields.location) : null,
            ts,
            ts,
          );
        } else if (row.action_type === 'todo') {
          db.prepare(
            `INSERT INTO todos (id, owner_id, title, due_date, is_completed, created_at, updated_at)
             VALUES (?, ?, ?, ?, 0, ?, ?)`,
          ).run(resultId, member.id, String(fields.title || '待办'), fields.due_date != null ? String(fields.due_date) : null, ts, ts);
        } else if (row.action_type === 'shopping') {
          db.prepare(
            `INSERT INTO shopping_items (id, owner_id, title, qty, added_by, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?)`,
          ).run(resultId, member.id, String(fields.title || '物品'), fields.qty != null ? String(fields.qty) : null, member.name, ts, ts);
        } else if (row.action_type === 'package') {
          db.prepare(
            `INSERT INTO packages (id, owner_id, title, carrier, tracking_no, status, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
          ).run(
            resultId,
            member.id,
            String(fields.title || '包裹'),
            String(fields.carrier || '其他'),
            fields.tracking_no ? String(fields.tracking_no) : null,
            String(fields.status || 'pending_pickup'),
            ts,
            ts,
          );
        } else if (row.action_type === 'trip') {
          db.prepare(
            `INSERT INTO trips (id, owner_id, city_name, start_date, notes, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?)`,
          ).run(resultId, member.id, String(fields.city_name || '行程'), String(fields.start_date || ts.slice(0, 10)), fields.notes ? String(fields.notes) : null, ts, ts);
        } else {
          throw new Error(`unsupported_action_type:${row.action_type}`);
        }

        const tableMap: Record<string, string> = {
          transaction: 'transactions',
          pantry: 'pantry_items',
          todo: 'todos',
          shopping: 'shopping_items',
          package: 'packages',
          trip: 'trips',
        };
        const tbl = tableMap[row.action_type];
        if (reusedTransactionId) fields._reused_transaction = true;
        else delete fields._reused_transaction;
        let committedUpdatedAt = ts;
        if (tbl) {
          const targetRow = db.prepare(`SELECT updated_at FROM ${tbl} WHERE id = ?`).get(resultId) as { updated_at?: string } | undefined;
          if (targetRow?.updated_at) committedUpdatedAt = targetRow.updated_at;
        }
        db.prepare(
          `UPDATE ai_inbox_items
              SET status = 'committed', fields_json = ?, money_mismatch = 0,
                  result_id = ?, committed_updated_at = ?, last_error = NULL, updated_at = ?
            WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
        ).run(JSON.stringify(fields), resultId, committedUpdatedAt, ts, member.id, batchId, subId);
        return resultId;
      })();
      results.push({ sub_item_id: subId, ok: true, repeated: false, result_id: committed, status: 'committed' });
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      db.prepare(
        `UPDATE ai_inbox_items SET status = 'failed', last_error = ?, updated_at = ? WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
      ).run(msg.slice(0, 200), nowIso(), member.id, batchId, subId);
      results.push({ sub_item_id: subId, ok: false, status: 'failed', error: msg });
    }
  }
  return { batch_id: batchId, results };
}

/**
 * §7 单项独立撤销（不影响同批次其他已提交项；目标记录被手工修改过时返回 conflict 并保留新值）。
 */
export function undoInboxItem(
  db: Db,
  ownerId: string,
  batchId: string,
  subItemId: string,
): { undone: boolean; conflict?: boolean; repeated?: boolean; reason?: string } {
  ensureInboxTables(db);
  return db.transaction(() => {
    const row = db
      .prepare(`SELECT * FROM ai_inbox_items WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`)
      .get(ownerId, batchId, subItemId) as
      | {
          action_type: string;
          status: InboxItemStatus;
          result_id: string | null;
          committed_updated_at: string | null;
          fields_json?: string | null;
        }
      | undefined;
    if (!row) return { undone: false, reason: 'item_not_found' };
    if (row.status === 'undone') return { undone: true, repeated: true };
    if (row.status !== 'committed' || !row.result_id) return { undone: false, reason: 'not_committed' };

    const tableMap: Record<string, string> = {
      transaction: 'transactions',
      pantry: 'pantry_items',
      todo: 'todos',
      shopping: 'shopping_items',
      package: 'packages',
      trip: 'trips',
    };
    const tbl = tableMap[row.action_type];
    if (!tbl) return { undone: false, reason: 'unsupported_type' };

    const cols = row.action_type === 'transaction' ? 'deleted_at, updated_at, created_at, dedup_hash' : 'deleted_at, updated_at';
    const target = db.prepare(`SELECT ${cols} FROM ${tbl} WHERE id = ?`).get(row.result_id) as
      | { deleted_at: string | null; updated_at: string | null; created_at?: string | null; dedup_hash?: string | null }
      | undefined;
    if (!target) return { undone: false, reason: 'target_missing' };
    // B1：AI 收件箱复用了已有流水（可信编号/显式关联）时，撤销本项只解除关联，绝不能把原账一起软删。
    // 仅当流水确实是本项创建的（dedup_hash 标记或旧数据的 created_at 与提交时间一致）才允许删除。
    if (row.action_type === 'transaction') {
      // 仅当流水确实是本项创建的才允许软删；复用的已有流水（提交时打了内部标记）只解除关联。
      let reused = false;
      try {
        reused = Boolean((JSON.parse(row.fields_json ?? '{}') as Record<string, unknown>)._reused_transaction);
      } catch { /* ignore */ }
      if (reused) {
        const ts = nowIso();
        db.prepare(
          `UPDATE ai_inbox_items SET status = 'undone', updated_at = ? WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
        ).run(ts, ownerId, batchId, subItemId);
        return { undone: true, repeated: false, reason: 'unlinked_reused_transaction' };
      }
    }
    if (row.committed_updated_at && target.updated_at && target.updated_at > row.committed_updated_at) {
      return {
        undone: false,
        conflict: true,
        reason: '目标记录在提交后已被手工修改，已保留新值，未执行撤销。',
      };
    }

    const ts = nowIso();
    db.prepare(`UPDATE ${tbl} SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL`).run(ts, ts, row.result_id);
    db.prepare(
      `UPDATE ai_inbox_items SET status = 'undone', updated_at = ? WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
    ).run(ts, ownerId, batchId, subItemId);
    return { undone: true, repeated: false };
  })();
}
