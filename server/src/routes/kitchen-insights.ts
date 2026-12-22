/**
 * LifeOS v1.6 食材库存智能预警路由
 *  - GET  /api/kitchen-insights       只读汇总当前成员可见的未删除食材：逐项状态/低库存/风险 + 汇总 + 建议采购清单
 *  - POST /api/shopping/from-kitchen  把建议采购清单（或显式传入的 items）写入家庭共享购物清单（与未完成购物项去重/幂等）
 *
 * 权限：完全沿用资源层。通过 listRows(RESOURCES['pantry-items'], req.member) 读取，与 GET /api/pantry-items 同一套
 * 可见性规则（pantry_items 当前为 shared：全家可见；owner_id 仅记录人留痕），本路由不接收 owner 参数、也不新增隔离语义。
 * 写入 shopping_items 时强制 owner_id = req.member.id、added_by = req.member.name、from_pantry = 1（来源留痕）。
 * 鉴权由 app.ts 的全局 onRequest 钩子完成（req.member）。
 */
import type { FastifyInstance } from 'fastify';
import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import type { Member } from '../auth/index.js';
import { getDb, nowIso } from '../db/index.js';
import { findResource } from '../lib/resources.js';
import { HttpError, listRows } from '../lib/sync.js';
import { canonIngredient, loadIngredientAliases, normIngredient } from '../lib/kitchen.js';
import { computeKitchenInsights, normalizeYmd, resolveTodayYmd } from '../lib/kitchen-insights.js';

const PAGE_SIZE = 2000;
const MAX_PAGES = 25;

const INVALID_TODAY = 'today 需为 YYYY-MM-DD 格式的有效日期（真实日历日，不接受空串/时间后缀）';

/** 请求体：允许空对象；items 可选（传了就用传入条目，否则按食材洞察的建议采购清单）；today 可选但必须严格合法。 */
const fromKitchenBody = z.object({
  today: z.unknown().optional(),
  items: z
    .array(
      z.object({
        name: z.string().trim().min(1).max(200),
        qty: z.union([z.string().max(30), z.number().finite()]).nullish(),
      }),
    )
    .min(1)
    .max(100)
    .optional(),
});

type RawRow = Record<string, unknown>;

/** 与 GET /api/pantry-items 相同的可见性过滤；分页取完（避免超过单页 2000 上限被静默截断），并防御性剔除软删。 */
function loadVisiblePantry(member: Member): RawRow[] {
  const def = findResource('pantry-items');
  if (!def) throw new HttpError(500, 'resource_missing', 'pantry-items 资源未注册');
  const rows: RawRow[] = [];
  for (let page = 0; page < MAX_PAGES; page += 1) {
    const result = listRows(def, member, { offset: page * PAGE_SIZE, limit: PAGE_SIZE, includeDeleted: false });
    rows.push(...result.rows);
    if (result.rows.length < PAGE_SIZE) break;
  }
  return rows.filter((r) => r['deleted_at'] === null || r['deleted_at'] === undefined);
}

/** GET ?today= 严格校验：缺省 → 当前北京时间日期；给了就必须是严格 YYYY-MM-DD 的真实日期（空串也拒绝）。 */
function parseTodayQuery(raw: unknown): string {
  if (raw === undefined) return resolveTodayYmd(null);
  if (typeof raw !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(raw)) {
    throw new HttpError(400, 'invalid_query', INVALID_TODAY);
  }
  const normalized = normalizeYmd(raw);
  if (!normalized) throw new HttpError(400, 'invalid_query', INVALID_TODAY);
  return normalized;
}

function normalizeQtyText(value: unknown): string | null {
  if (value === undefined || value === null) return null;
  if (typeof value === 'number') {
    if (!Number.isFinite(value)) return null;
    return String(value).slice(0, 30);
  }
  if (typeof value === 'string') {
    const s = value.trim();
    return s ? s.slice(0, 30) : null;
  }
  return null;
}

export function registerKitchenInsightsRoutes(app: FastifyInstance): void {
  app.get('/api/kitchen-insights', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const today = parseTodayQuery(q['today']);

    // 触发一次“库可用”检查，保证迁移已执行、错误以统一方式返回
    getDb();

    const rows = loadVisiblePantry(req.member);
    return computeKitchenInsights(rows, { today });
  });

  app.post('/api/shopping/from-kitchen', async (req) => {
    const rawBody = req.body === undefined || req.body === null ? {} : req.body;
    const parsed = fromKitchenBody.safeParse(rawBody);
    if (!parsed.success) {
      const first = parsed.error.issues[0];
      const path = first && first.path.length > 0 ? first.path.join('.') : 'body';
      throw new HttpError(400, 'invalid_body', `参数校验失败：${path} ${first?.message ?? ''}`.trim());
    }

    let today: string;
    if (parsed.data.today !== undefined) {
      const normalized = typeof parsed.data.today === 'string' ? normalizeYmd(parsed.data.today) : null;
      if (!normalized) throw new HttpError(400, 'invalid_body', INVALID_TODAY);
      today = normalized;
    } else {
      today = resolveTodayYmd(null);
    }

    const db = getDb();
    let wanted: Array<{ name: string; qty: string | null }>;
    if (parsed.data.items) {
      wanted = parsed.data.items.map((it) => ({ name: it.name, qty: normalizeQtyText(it.qty) }));
    } else {
      const rows = loadVisiblePantry(req.member);
      const result = computeKitchenInsights(rows, { today });
      wanted = result.shopping_suggestions.map((s) => ({ name: s.name, qty: s.qty_text }));
    }

    // 与 lib/kitchen.ts addMissingToShopping 相同的去重口径：只与未删除且未完成的购物项按 norm/canon 名称比较
    const aliases = loadIngredientAliases(db);
    const existing = db
      .prepare('SELECT title FROM shopping_items WHERE deleted_at IS NULL AND is_done = 0')
      .all() as Array<{ title: string | null }>;
    const normSeen = new Set<string>();
    const canonSeen = new Set<string>();
    for (const row of existing) {
      const title = String(row.title ?? '');
      const n = normIngredient(title);
      if (!n) continue;
      normSeen.add(n);
      canonSeen.add(canonIngredient(title, aliases));
    }

    return db.transaction(() => {
      const added: Array<{ id: string; title: string; qty: string | null }> = [];
      const skipped: Array<{ title: string; reason: string }> = [];
      const ts = nowIso();
      for (const item of wanted) {
        const title = item.name.trim();
        if (!title) continue;
        const n = normIngredient(title);
        if (!n) continue;
        const c = canonIngredient(title, aliases);
        if (normSeen.has(n) || canonSeen.has(c)) {
          skipped.push({ title, reason: 'already_in_shopping' });
          continue;
        }
        const id = randomUUID();
        db.prepare(
          `INSERT INTO shopping_items(id, owner_id, title, qty, added_by, is_done, source_recipe_id, from_pantry, created_at, updated_at)
           VALUES(?,?,?,?,?,0,NULL,1,?,?)`,
        ).run(id, req.member.id, title, item.qty, req.member.name, ts, ts);
        normSeen.add(n);
        canonSeen.add(c);
        added.push({ id, title, qty: item.qty });
      }
      return {
        today,
        added,
        skipped,
        added_count: added.length,
        skipped_count: skipped.length,
      };
    })();
  });
}
