/**
 * 数据导出与管理员手动快照备份路由（LifeOS v3 P0 地基）。
 *
 * - GET /api/export?format=json|csv&resource=transactions
 *   严格按当前登录成员权限导出其可见数据（本人私有 + 共享），不泄露他人私有行。
 * - POST /api/admin/backup
 *   仅管理员可触发一次立即 VACUUM INTO 在线备份，用于迁移前手动留存快照。
 */
import type { FastifyInstance } from 'fastify';
import { runBackup } from '../lib/backup.js';
import { getDb, nowIso } from '../db/index.js';
import type { Member } from '../auth/index.js';
import { requireAdmin } from '../auth/index.js';
import { RESOURCES, allColumns, findResource, pkColumns, type ResourceDef } from '../lib/resources.js';
import { HttpError } from '../lib/sync.js';
import {
  buildIcsCalendar,
  courseToIcsEvent,
  examToIcsEvent,
  familyEventToIcsEvent,
  type CourseExportRow,
  type ExamExportRow,
  type FamilyEventExportRow,
  type IcsEvent,
} from '../lib/ics.js';

const EXPORT_PAGE_SIZE = 2000;

type ExportTerm = { col: string; expr: string; dir: 'ASC' | 'DESC' };

function exportOrderTerms(def: ResourceDef): ExportTerm[] {
  const terms: ExportTerm[] = [];
  for (const raw of (def.orderBy ?? 'updated_at ASC').split(',')) {
    const m = /^\s*"?([A-Za-z_][A-Za-z0-9_]*)"?\s*(ASC|DESC)?\s*$/i.exec(raw);
    if (!m) throw new HttpError(500, 'invalid_order', `无法解析导出排序：${raw}`);
    const col = m[1]!;
    terms.push({ col, expr: `"${col}"`, dir: (m[2]?.toUpperCase() === 'DESC' ? 'DESC' : 'ASC') });
  }
  // 主键兜底，保证全序唯一，keyset 边界不重不漏
  for (const pk of pkColumns(def)) {
    if (!terms.some((t) => t.col === pk)) terms.push({ col: pk, expr: `"${pk}"`, dir: 'ASC' });
  }
  return terms;
}

/** 生成「严格排在 lastRow 之后」的 keyset 条件（逐列混合 ASC/DESC，NULL 位置按 SQLite 规则处理）。 */
function exportAfterClause(terms: ExportTerm[], lastRow: Record<string, unknown>): { sql: string; params: unknown[] } {
  const parts: string[] = [];
  const params: unknown[] = [];
  const prefixSql: string[] = [];
  const prefixParams: unknown[] = [];
  for (let i = 0; i < terms.length; i += 1) {
    const term = terms[i]!;
    const value = lastRow[term.col];
    const isNull = value === null || value === undefined;
    let afterSql: string;
    let afterParams: unknown[];
    if (term.dir === 'ASC') {
      // ASC：NULL 在最前
      if (isNull) { afterSql = `${term.expr} IS NOT NULL`; afterParams = []; }
      else { afterSql = `${term.expr} > ?`; afterParams = [value]; }
    } else if (isNull) {
      // DESC：NULL 在最后，NULL 之后没有行
      afterSql = '0';
      afterParams = [];
    } else {
      // DESC：比当前值小，或排在最后的 NULL
      afterSql = `(${term.expr} < ? OR ${term.expr} IS NULL)`;
      afterParams = [value];
    }
    parts.push(`(${[...prefixSql, afterSql].join(' AND ')})`);
    params.push(...prefixParams, ...afterParams);
    if (isNull) {
      prefixSql.push(`${term.expr} IS NULL`);
    } else {
      prefixSql.push(`${term.expr} = ?`);
      prefixParams.push(value);
    }
  }
  return { sql: parts.join(' OR '), params };
}

/**
 * 导出全量读取：在单个读事务快照内，按「业务排序 + 主键兜底」的 keyset 循环翻页直到取完。
 *  - keyset 用最后一行值构造严格后继条件（不再用 OFFSET，避免并发写入造成跳行/重复）；
 *  - deferred 事务在 WAL 下固定读取快照，导出期间的并发写入/软删除不会撕裂结果；
 *  - 可见性规则与 lib/sync.ts 的 visibilityClause 保持一致（不改变 listRows 的公共行为）。
 */
function listAllRowsForExport(def: ResourceDef, member: Member): Record<string, unknown>[] {
  const db = getDb();
  let visSql = '1=1';
  const params: unknown[] = [];
  if (def.visibility === 'private' || def.visibility === 'server') {
    // server 可见性用于按成员隔离的服务器生成资源（每日简报），导出同样只限本人
    visSql = 'owner_id = ?';
    params.push(member.id);
  } else if (def.visibility === 'hybrid') {
    visSql = '(owner_id = ? OR owner_id IS NULL)';
    params.push(member.id);
  }

  const cols = allColumns(def).join(', ');
  const terms = exportOrderTerms(def);
  const orderSql = terms.map((t) => `${t.expr} ${t.dir}`).join(', ');
  const baseWhere = `${visSql} AND deleted_at IS NULL`;

  const rows: Record<string, unknown>[] = [];
  const run = db.transaction(() => {
    let lastRow: Record<string, unknown> | null = null;
    for (;;) {
      let page: Record<string, unknown>[];
      if (!lastRow) {
        page = db
          .prepare(`SELECT ${cols} FROM ${def.table} WHERE ${baseWhere} ORDER BY ${orderSql} LIMIT ?`)
          .all(...params, EXPORT_PAGE_SIZE) as Record<string, unknown>[];
      } else {
        const after = exportAfterClause(terms, lastRow);
        page = db
          .prepare(`SELECT ${cols} FROM ${def.table} WHERE ${baseWhere} AND (${after.sql}) ORDER BY ${orderSql} LIMIT ?`)
          .all(...params, ...after.params, EXPORT_PAGE_SIZE) as Record<string, unknown>[];
      }
      rows.push(...page);
      if (page.length < EXPORT_PAGE_SIZE) break;
      lastRow = page[page.length - 1]!;
    }
  });
  // 外层 JSON 导出若已开启事务，则复用其快照；否则自己开启 deferred 读事务
  if (db.inTransaction) run(); else run.deferred();
  return rows;
}

function csvEscape(v: unknown): string {
  if (v === null || v === undefined) return '';
  const s = typeof v === 'string' ? v : JSON.stringify(v);
  if (/[",\r\n]/.test(s)) {
    return `"${s.replace(/"/g, '""')}"`;
  }
  return s;
}

function rowsToCsv(rows: Record<string, unknown>[]): string {
  if (rows.length === 0) return '';
  const headers = Object.keys(rows[0]!);
  const lines = [headers.map(csvEscape).join(',')];
  for (const row of rows) {
    lines.push(headers.map((h) => csvEscape(row[h])).join(','));
  }
  return `\uFEFF${lines.join('\r\n')}\r\n`;
}

// ---------------------------------------------------------------------------
// LifeOS 1.5.1：日历订阅（GET /api/export/ics）与网页看板（GET /dashboard）
//
// 鉴权都复用 app.ts 的 onRequest 钩子：仅 GET + 这两个路径前缀时把 ?token= 当成 X-API-Key，
// 随后仍走 authenticate()；这里只读 req.member，不再写第二套 token 校验。
// 可见性口径：
//   courses      owner_write_family_read → 全家可读（含本人）
//   exams        private                 → 仅本人 owner_id = member.id
//   family_events shared                 → 全家可读
//   todos        hybrid                  → 本人 owner_id = member.id 或共享 owner_id IS NULL
//   daily_briefings server(私有)          → 本人或历史共享行 owner_id IS NULL
//   transactions private                 → 仅本人 owner_id = member.id
//   shopping_items shared                → 全家可读
// ---------------------------------------------------------------------------

function escapeHtml(value: unknown): string {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

/** 整数分 → `¥1,234.56` / `-¥12.00`。 */
function formatYuan(cents: number): string {
  const rounded = Math.round(cents);
  const sign = rounded < 0 ? '-' : '';
  const abs = Math.abs(rounded);
  const yuan = Math.floor(abs / 100);
  const fen = abs % 100;
  return `${sign}¥${String(yuan).replace(/\B(?=(\d{3})+(?!\d))/g, ',')}.${String(fen).padStart(2, '0')}`;
}

/** 当前北京时间的月份键、日期与展示用时间戳（不依赖服务器本地时区）。 */
function beijingNow(now: Date): { monthKey: string; today: string; stamp: string } {
  const iso = new Date(now.getTime() + 8 * 60 * 60 * 1000).toISOString();
  return { monthKey: iso.slice(0, 7), today: iso.slice(0, 10), stamp: `${iso.slice(0, 10)} ${iso.slice(11, 16)}` };
}

/**
 * 记账 occurred_at → 北京时间月份 YYYY-MM。
 * - 纯日期（YYYY-MM-DD）：自然日，直接取年月；
 * - 带时区（Z / ±HH:mm）：换算到 UTC+8 后取年月；
 * - 不带时区的日期时间：按北京时间墙上时间取年月。
 */
function beijingMonthOf(raw: unknown): string | null {
  const s = String(raw ?? '').trim();
  if (!s) return null;
  const dOnly = /^(\d{4})-(\d{2})-\d{2}$/.exec(s);
  if (dOnly) return `${dOnly[1]}-${dOnly[2]}`;
  const m = /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?\s*(Z|[+-]\d{2}:?\d{2})?$/i.exec(
    s,
  );
  if (!m) return null;
  if (!m[7]) return `${m[1]}-${m[2]}`;
  let tz = 'Z';
  if (m[7].toUpperCase() !== 'Z') {
    const z = /^([+-])(\d{2}):?(\d{2})$/.exec(m[7]);
    if (!z) return null;
    tz = `${z[1]}${z[2]}:${z[3]}`;
  }
  const ms = Date.parse(`${m[1]}-${m[2]}-${m[3]}T${m[4]}:${m[5]}:${m[6] ?? '00'}${tz}`);
  if (Number.isNaN(ms)) return null;
  return new Date(ms + 8 * 60 * 60 * 1000).toISOString().slice(0, 7);
}

/** 汇总当前成员可见的课程 / 考试 / 家庭事件并生成整份 ICS 文本。 */
function buildIcsForMember(memberId: string, now: Date): string {
  const db = getDb();
  const events: IcsEvent[] = [];

  // 课程：全家可读（含本人），按各自所有者的学期开始日推算第 1 周周一。
  const courses = db
    .prepare(
      `SELECT id, owner_id, name, teacher, location, weekday, start_period, end_period, start_week, end_week, parity
         FROM courses WHERE deleted_at IS NULL ORDER BY weekday, start_period, id`,
    )
    .all() as (CourseExportRow & { owner_id: string })[];
  const termByOwner = new Map<string, string>();
  const settings = db.prepare('SELECT owner_id, term_start_date FROM member_settings').all() as {
    owner_id: string;
    term_start_date: string | null;
  }[];
  for (const s of settings) {
    if (s.term_start_date) termByOwner.set(s.owner_id, s.term_start_date);
  }
  for (const c of courses) {
    const ev = courseToIcsEvent(c, termByOwner.get(c.owner_id) ?? null);
    if (ev) events.push(ev);
  }

  // 考试：仅本人（private）。
  const exams = db
    .prepare(
      `SELECT id, name, exam_date, notes FROM exams WHERE deleted_at IS NULL AND owner_id = ? ORDER BY exam_date, id`,
    )
    .all(memberId) as ExamExportRow[];
  for (const e of exams) {
    const ev = examToIcsEvent(e);
    if (ev) events.push(ev);
  }

  // 家庭事件：全家可读（shared）。
  const familyEvents = db
    .prepare(
      `SELECT id, title, event_date, lunar_flag, repeat_yearly, category, notes
         FROM family_events WHERE deleted_at IS NULL ORDER BY event_date, id`,
    )
    .all() as FamilyEventExportRow[];
  for (const f of familyEvents) {
    const ev = familyEventToIcsEvent(f);
    if (ev) events.push(ev);
  }

  events.sort((a, b) => {
    const ka = `${a.start.date} ${a.start.time ?? '00:00'} ${a.uid}`;
    const kb = `${b.start.date} ${b.start.time ?? '00:00'} ${b.uid}`;
    return ka < kb ? -1 : ka > kb ? 1 : 0;
  });
  return buildIcsCalendar(events, { now });
}

const BRIEFING_STATUS_LABELS: Readonly<Record<string, string>> = {
  ok: '已生成',
  partial: '部分生成',
  failed: '生成失败',
};

interface DashboardData {
  memberName: string;
  generatedAt: string;
  todayBj: string;
  monthKey: string;
  todos: { title: string; due: string }[];
  briefing: { briefDate: string; location: string; weatherTip: string; statusLabel: string } | null;
  finance: { incomeCents: number; expenseCents: number; balanceCents: number; count: number } | null;
  shopping: { title: string; qty: string }[];
}

/** 读取 /dashboard 四块数据；口径见 renderDashboardHtml 底部说明。 */
function loadDashboardData(member: { id: string; name: string }, now: Date): DashboardData {
  const db = getDb();
  const { monthKey, today, stamp } = beijingNow(now);

  // 今日待办：hybrid（本人 + 共享 owner_id IS NULL）的未完成待办，按截止日期由近到远取前 10 条。
  const todoRows = db
    .prepare(
      `SELECT title, due_date FROM todos
        WHERE deleted_at IS NULL AND is_completed = 0 AND (owner_id = ? OR owner_id IS NULL)
        ORDER BY CASE WHEN due_date IS NULL OR TRIM(due_date) = '' THEN 1 ELSE 0 END,
                 due_date ASC, created_at DESC, id ASC
        LIMIT 10`,
    )
    .all(member.id) as { title: string; due_date: string | null }[];

  // 最新简报：本人或历史共享行（owner_id IS NULL），按 brief_date 倒序取最新一条，再按 updated_at 兜底。
  const briefRow = db
    .prepare(
      `SELECT brief_date, city, province, district, weather_tip, status FROM daily_briefings
        WHERE deleted_at IS NULL AND (owner_id = ? OR owner_id IS NULL)
        ORDER BY brief_date DESC, updated_at DESC, id DESC
        LIMIT 1`,
    )
    .get(member.id) as
    | {
        brief_date: string | null;
        city: string | null;
        province: string | null;
        district: string | null;
        weather_tip: string | null;
        status: string | null;
      }
    | undefined;

  // 本月记账：仅本人、未删除、已确认（与客户端「本月支出」口径一致，不含待确认）的记账。
  const txRows = db
    .prepare(
      `SELECT amount, type, occurred_at FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'`,
    )
    .all(member.id) as { amount: number | null; type: string | null; occurred_at: string | null }[];
  let incomeCents = 0;
  let expenseCents = 0;
  let txCount = 0;
  for (const tx of txRows) {
    if (beijingMonthOf(tx.occurred_at) !== monthKey) continue;
    const amount = Number(tx.amount);
    if (!Number.isFinite(amount)) continue;
    const cents = Math.round(amount * 100);
    if (tx.type === 'income') {
      incomeCents += cents;
      txCount += 1;
    } else if (tx.type === 'expense') {
      expenseCents += cents;
      txCount += 1;
    }
  }

  // 购物清单：shared，未完成，按添加时间倒序取前 15 条。
  const shopRows = db
    .prepare(
      `SELECT title, qty FROM shopping_items
        WHERE deleted_at IS NULL AND is_done = 0
        ORDER BY created_at DESC, id DESC
        LIMIT 15`,
    )
    .all() as { title: string; qty: string | null }[];

  let briefing: DashboardData['briefing'] = null;
  if (briefRow) {
    const parts: string[] = [];
    for (const p of [briefRow.province, briefRow.city, briefRow.district]) {
      const v = String(p ?? '').trim();
      if (v && !parts.includes(v)) parts.push(v);
    }
    const status = String(briefRow.status ?? '').trim();
    briefing = {
      briefDate: String(briefRow.brief_date ?? '').trim(),
      location: parts.join(' · '),
      weatherTip: String(briefRow.weather_tip ?? '').trim(),
      statusLabel: BRIEFING_STATUS_LABELS[status] ?? (status || '状态未知'),
    };
  }

  return {
    memberName: member.name,
    generatedAt: stamp,
    todayBj: today,
    monthKey,
    todos: todoRows.map((t) => ({ title: String(t.title ?? ''), due: String(t.due_date ?? '').trim() })),
    briefing,
    finance: txCount > 0 ? { incomeCents, expenseCents, balanceCents: incomeCents - expenseCents, count: txCount } : null,
    shopping: shopRows.map((s) => ({ title: String(s.title ?? ''), qty: String(s.qty ?? '').trim() })),
  };
}

/**
 * 单页 HTML 看板：内联样式、无脚本、无任何外链资源。所有用户文本都经过 escapeHtml。
 * 路由层另外下发 CSP（default-src 'none'）作为纵深防御，即使有漏转义也不会执行脚本。
 */
function renderDashboardHtml(d: DashboardData): string {
  const esc = escapeHtml;

  const todosHtml =
    d.todos.length === 0
      ? '<p class="empty">暂无</p>'
      : `<ul class="list">${d.todos
          .map((t) => {
            const dueDate = /^(\d{4}-\d{2}-\d{2})/.exec(t.due)?.[1] ?? '';
            const overdue = dueDate !== '' && dueDate < d.todayBj;
            const dueLabel = t.due === '' ? '无截止日期' : `截止 ${t.due}${overdue ? ' · 已逾期' : ''}`;
            return `<li><span class="item-title">${esc(t.title)}</span><span class="meta${overdue ? ' overdue' : ''}">${esc(dueLabel)}</span></li>`;
          })
          .join('')}</ul>`;

  let briefingHtml = '<p class="empty">暂无</p>';
  if (d.briefing) {
    const b = d.briefing;
    const headline = b.weatherTip !== '' ? b.weatherTip : b.statusLabel;
    const metaParts = [b.briefDate, b.location, b.weatherTip !== '' ? b.statusLabel : ''].filter((p) => p !== '');
    briefingHtml = `<p class="headline">${esc(headline)}</p><p class="meta">${esc(metaParts.join(' · ')) || '&nbsp;'}</p>`;
  }

  const financeHtml =
    d.finance === null
      ? '<p class="empty">暂无</p>'
      : `<dl class="money">
          <div><dt>收入合计</dt><dd>${esc(formatYuan(d.finance.incomeCents))}</dd></div>
          <div><dt>支出合计</dt><dd>${esc(formatYuan(d.finance.expenseCents))}</dd></div>
          <div class="net${d.finance.balanceCents < 0 ? ' negative' : ''}"><dt>结余</dt><dd>${esc(formatYuan(d.finance.balanceCents))}</dd></div>
        </dl>`;

  const shoppingHtml =
    d.shopping.length === 0
      ? '<p class="empty">暂无</p>'
      : `<ul class="list">${d.shopping
          .map(
            (s) =>
              `<li><span class="item-title">${esc(s.title)}</span>${s.qty === '' ? '' : `<span class="pill">${esc(s.qty)}</span>`}</li>`,
          )
          .join('')}</ul>`;

  const monthLabel = `${d.monthKey.slice(0, 4)} 年 ${Number(d.monthKey.slice(5, 7))} 月`;
  const title = 'LifeOS 看板';

  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="robots" content="noindex, nofollow">
<meta name="referrer" content="no-referrer">
<title>${esc(title)}</title>
<style>
  :root { color-scheme: light dark; --bg:#f3f5f4; --card:#ffffff; --text:#1c2320; --muted:#66736d; --line:#e2e8e4; --accent:#2f6f5e; --soft:#e8f2ee; --warn:#b45309; --neg:#b91c1c; --radius:16px; }
  @media (prefers-color-scheme: dark) { :root { --bg:#12161a; --card:#1b2127; --text:#e7ece9; --muted:#96a39c; --line:#2a3339; --accent:#7fd1b9; --soft:#1e3a33; --warn:#fbbf24; --neg:#f87171; } }
  * { box-sizing: border-box; }
  html { -webkit-text-size-adjust: 100%; text-size-adjust: 100%; }
  body { margin: 0; background: var(--bg); color: var(--text); font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", "Noto Sans CJK SC", "Segoe UI", sans-serif; line-height: 1.55; }
  main { max-width: 880px; margin: 0 auto; padding: 24px 16px 40px; }
  header { display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between; gap: 4px 16px; margin-bottom: 16px; }
  h1 { font-size: 22px; line-height: 1.3; margin: 0; letter-spacing: .02em; }
  .who { color: var(--muted); font-size: 13px; margin: 0; }
  .grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 14px; }
  @media (max-width: 680px) { .grid { grid-template-columns: 1fr; } main { padding: 18px 12px 32px; } }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: var(--radius); padding: 16px 18px; min-width: 0; }
  .card h2 { font-size: 15px; margin: 0 0 2px; display: flex; align-items: center; gap: 8px; }
  .card h2::before { content: ""; width: 8px; height: 8px; border-radius: 50%; background: var(--accent); flex: none; }
  .note { color: var(--muted); font-size: 12px; margin: 0 0 10px; }
  .empty { color: var(--muted); margin: 8px 0 2px; font-size: 14px; }
  .list { list-style: none; margin: 8px 0 0; padding: 0; }
  .list li { display: flex; align-items: baseline; justify-content: space-between; gap: 10px; padding: 7px 0; border-top: 1px solid var(--line); }
  .list li:first-child { border-top: 0; }
  .item-title { min-width: 0; overflow-wrap: anywhere; word-break: break-word; font-size: 14px; }
  .meta { color: var(--muted); font-size: 12px; white-space: nowrap; flex: none; }
  .meta.overdue { color: var(--warn); }
  .headline { margin: 8px 0 4px; font-size: 15px; overflow-wrap: anywhere; }
  .pill { flex: none; background: var(--soft); color: var(--accent); border-radius: 999px; padding: 1px 10px; font-size: 12px; max-width: 45%; overflow-wrap: anywhere; }
  .money { margin: 8px 0 0; }
  .money div { display: flex; align-items: baseline; justify-content: space-between; gap: 10px; padding: 7px 0; border-top: 1px solid var(--line); }
  .money div:first-child { border-top: 0; }
  .money dt { color: var(--muted); font-size: 13px; }
  .money dd { margin: 0; font-size: 15px; font-variant-numeric: tabular-nums; font-weight: 600; }
  .money .net { margin-top: 2px; }
  .money .net dd { color: var(--accent); font-size: 17px; }
  .money .net.negative dd { color: var(--neg); }
  footer { margin-top: 18px; padding: 14px 16px; background: var(--card); border: 1px solid var(--line); border-radius: var(--radius); color: var(--muted); font-size: 12px; }
  footer strong { color: var(--text); font-size: 13px; display: block; margin-bottom: 4px; }
  footer ul { margin: 0 0 8px; padding-left: 18px; }
  footer li { margin: 2px 0; }
  footer p { margin: 4px 0 0; }
</style>
</head>
<body>
<main>
<header>
  <h1>${esc(title)}</h1>
  <p class="who">${esc(d.memberName)} · 北京时间 ${esc(d.generatedAt)}</p>
</header>
<section class="grid" aria-label="看板内容">
  <article class="card">
    <h2>今日待办</h2>
    <p class="note">未完成的前 10 条 · 本人及家庭共享</p>
    ${todosHtml}
  </article>
  <article class="card">
    <h2>最新简报</h2>
    <p class="note">本人或共享的最新一期日报</p>
    ${briefingHtml}
  </article>
  <article class="card">
    <h2>本月记账汇总</h2>
    <p class="note">仅本人 · ${esc(monthLabel)} · 已确认记账</p>
    ${financeHtml}
  </article>
  <article class="card">
    <h2>购物清单</h2>
    <p class="note">家庭共享 · 未完成的前 15 条</p>
    ${shoppingHtml}
  </article>
</section>
<footer>
  <strong>数据口径</strong>
  <ul>
    <li>今日待办：当前成员本人及家庭共享（无 owner）的未完成待办，按截止日期由近到远取前 10 条；不含他人私有待办。</li>
    <li>最新简报：当前成员本人或家庭共享（无 owner）的最新一期日报，按 brief_date 倒序。</li>
    <li>本月记账：仅统计当前成员本人名下、${esc(monthLabel)}（北京时间）发生且已确认（不含待确认）的未删除记账；结余 = 收入合计 − 支出合计。</li>
    <li>购物清单：全家共享的未完成购物项，按添加时间倒序取前 15 条。</li>
  </ul>
  <p>生成时间：${esc(d.generatedAt)}（北京时间）· 本页含个人数据，请勿分享带 token 的链接。</p>
</footer>
</main>
</body>
</html>
`;
}

export function registerExportRoutes(app: FastifyInstance): void {
  app.get('/api/export', async (req, reply) => {
    const q = (req.query ?? {}) as { format?: string; resource?: string };
    const format = (q.format ?? 'json').toLowerCase();

    if (format === 'csv') {
      const resourcePath = q.resource ?? 'transactions';
      const def = findResource(resourcePath);
      if (!def) {
        throw new HttpError(400, 'invalid_resource', `不支持导出的资源：${resourcePath}`);
      }
      const rows = listAllRowsForExport(def, req.member);
      const csv = rowsToCsv(rows);
      const day = nowIso().slice(0, 10);
      reply
        .header('Content-Type', 'text/csv; charset=utf-8')
        .header('Content-Disposition', `attachment; filename="lifeos-${def.path}-${day}.csv"`);
      return csv;
    }

    if (format !== 'json') {
      throw new HttpError(400, 'invalid_format', 'format 仅支持 json 或 csv');
    }

    const data: Record<string, Record<string, unknown>[]> = {};
    const db = getDb();
    // 整份 JSON 导出共用一个读快照，保证跨资源一致
    const collect = db.transaction(() => {
      for (const def of RESOURCES) {
        data[def.path] = listAllRowsForExport(def, req.member);
      }
    });
    if (db.inTransaction) collect(); else collect.deferred();

    const payload = {
      exported_at: nowIso(),
      version: '3.0',
      member: { id: req.member.id, name: req.member.name, role: req.member.role },
      data,
    };
    const day = nowIso().slice(0, 10);
    reply
      .header('Content-Type', 'application/json; charset=utf-8')
      .header('Content-Disposition', `attachment; filename="lifeos-export-${day}.json"`);
    return payload;
  });

  app.post('/api/admin/backup', async (req) => {
    requireAdmin(req, '仅管理员可执行数据库快照备份');
    // 批次 0.9：与定时任务共用新的备份 runner（DB 快照 + uploads 目录 + manifest.json）
    const result = runBackup();
    return {
      ok: true,
      file: result.manifest.db.file,
      size_bytes: result.manifest.db.size,
      created_at: result.manifest.created_at,
      manifest: result.manifestPath,
      uploads_files: result.manifest.uploads.file_count,
      uploads_bytes: result.manifest.uploads.total_bytes,
    };
  });

  // ===== LifeOS 1.5.1：日历订阅（ICS）与网页看板 =====
  // 鉴权由 app.ts 的 onRequest 钩子统一处理（GET + 路径前缀时 ?token= 等价于 X-API-Key），
  // 路由内只使用 req.member；未携带/错误 token 在进入这里之前就已被 authenticate 拒绝为 401。
  app.get('/api/export/ics', async (req, reply) => {
    const now = new Date();
    const ics = buildIcsForMember(req.member.id, now);
    reply
      .header('Content-Type', 'text/calendar; charset=utf-8')
      .header('Content-Disposition', 'inline; filename="lifeos.ics"')
      .header('Cache-Control', 'no-store');
    return ics;
  });

  app.get('/dashboard', async (req, reply) => {
    const now = new Date();
    const html = renderDashboardHtml(loadDashboardData(req.member, now));
    reply
      .header('Content-Type', 'text/html; charset=utf-8')
      .header('Cache-Control', 'no-store')
      .header('X-Content-Type-Options', 'nosniff')
      .header('Referrer-Policy', 'no-referrer')
      // 纵深防御：即使某处漏转义，页面也不允许执行任何脚本/加载任何外部资源（样式为内联 <style>）
      .header(
        'Content-Security-Policy',
        "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
      );
    return html;
  });
}
