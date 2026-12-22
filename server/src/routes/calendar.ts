/**
 * LifeOS v1.6 订阅日历导出路由（只读）。
 *
 *   GET /api/calendar/export.ics?from=YYYY-MM-DD&to=YYYY-MM-DD&types=subscriptions,reminders,anniversaries&alarm=1d|1h|none&owner_id=...
 *   GET /api/calendar/export-preview  （同样的查询参数，返回 JSON 供 App 预览）
 *
 * 鉴权：沿用全局 onRequest 钩子的 X-API-Key / `?token=`（仅用于日历客户端订阅，见 app.ts 与文档）。
 * 数据隔离：默认只导出「本人」可见的数据——共享表 subscriptions 全部可见；
 * reminders 若有 owner 列则过滤 owner = 本人（无 owner 列时按共享处理并在 warnings 记录）；
 * anniversaries 是私有表，仅当表存在且包含 owner_id 列时按 owner_id = 本人 查询，否则跳过并记录 warning。
 * admin 可通过 owner_id 指定他人（仅影响私有数据归属与提醒过滤；共享订阅仍会导出）。
 * 本路由不读取也不输出任何密钥列；所有 TEXT 先脱敏再交给 ics-export 做 RFC 5545 转义。
 */
import type { FastifyInstance, FastifyReply, FastifyRequest } from 'fastify';
import { getDb } from '../db/index.js';
import { requireAdmin } from '../auth/index.js';
import {
  CALENDAR_SOURCE_TYPES,
  DEFAULT_RANGE_DAYS,
  MAX_RANGE_DAYS,
  addDays,
  buildIcs,
  eventInRange,
  eventToPreview,
  normalizeRrule,
  parseCalendarDate,
  parseDateOnly,
  parseUtcDateTime,
  redactSecrets,
  shanghaiToday,
  type CalendarEvent,
  type CalendarSourceType,
} from '../lib/ics-export.js';

type Row = Record<string, unknown>;

const ALLOWED_ALARMS: Readonly<Record<string, number | null>> = {
  '1d': 1440,
  '1h': 60,
  none: null,
};

const CYCLE_LABELS: Readonly<Record<string, string>> = {
  monthly: '每月',
  quarterly: '每季度',
  yearly: '每年',
  weekly: '每周',
  daily: '每天',
};

interface ExportQuery {
  from: string;
  to: string;
  types: CalendarSourceType[];
  alarmMinutes: number | null;
  targetOwnerId: string;
}

interface ExportStats {
  events: number;
  skipped: number;
  by_type: Record<CalendarSourceType, number>;
  warnings: string[];
}

function qstr(value: unknown): string {
  if (Array.isArray(value)) return typeof value[0] === 'string' ? value[0].trim() : '';
  return typeof value === 'string' ? value.trim() : '';
}

function quoteIdent(name: string): string {
  return `"${name.replace(/"/g, '""')}"`;
}

function sendError(reply: FastifyReply, status: number, error: string, message: string): void {
  reply.code(status).send({ error, message });
}

function listTables(): Set<string> {
  const rows = getDb().prepare(`SELECT name FROM sqlite_master WHERE type = 'table'`).all() as { name: string }[];
  return new Set(rows.map((r) => r.name));
}

function tableColumns(table: string): Set<string> {
  const rows = getDb().prepare(`PRAGMA table_info(${quoteIdent(table)})`).all() as { name: string }[];
  return new Set(rows.map((r) => r.name));
}

function pickColumn(columns: Set<string>, candidates: readonly string[]): string | null {
  for (const c of candidates) if (columns.has(c)) return c;
  return null;
}

function parseQuery(raw: unknown, member: { id: string; role: string }): ExportQuery | { error: string; message: string } {
  const q = (raw ?? {}) as Record<string, unknown>;
  const today = shanghaiToday();

  let fromRaw = qstr(q['from']);
  let toRaw = qstr(q['to']);
  if (!fromRaw && !toRaw) {
    fromRaw = today;
    toRaw = addDays(today, DEFAULT_RANGE_DAYS - 1);
  } else if (!fromRaw) {
    fromRaw = today;
  } else if (!toRaw) {
    toRaw = addDays(fromRaw, DEFAULT_RANGE_DAYS - 1);
  }
  const fromParts = parseCalendarDate(fromRaw);
  const toParts = parseCalendarDate(toRaw);
  if (!fromParts || !toParts) {
    return { error: 'bad_request', message: 'from/to 必须是合法的 YYYY-MM-DD 日期' };
  }
  if (fromRaw > toRaw) return { error: 'bad_request', message: 'from 不能晚于 to' };
  const fromMs = Date.UTC(fromParts.y, fromParts.m - 1, fromParts.d);
  const toMs = Date.UTC(toParts.y, toParts.m - 1, toParts.d);
  const spanDays = Math.round((toMs - fromMs) / 86_400_000) + 1;
  if (spanDays > MAX_RANGE_DAYS + 1) {
    return { error: 'bad_request', message: `导出区间过长：最多 ${MAX_RANGE_DAYS} 天（当前 ${spanDays} 天）` };
  }

  // types：默认全部；显式传空串视为未指定；未知类型 400；去重保序。
  const typesRaw = qstr(q['types']);
  let types: CalendarSourceType[];
  if (!typesRaw) {
    types = [...CALENDAR_SOURCE_TYPES];
  } else {
    const requested = typesRaw
      .split(',')
      .map((s) => s.trim().toLowerCase())
      .filter((s) => s.length > 0);
    if (requested.length === 0) {
      types = [...CALENDAR_SOURCE_TYPES];
    } else {
      const unknown = requested.filter((t) => !(CALENDAR_SOURCE_TYPES as readonly string[]).includes(t));
      if (unknown.length > 0) {
        return { error: 'bad_request', message: `未知的 types：${unknown.join(',')}（可选 subscriptions,reminders,anniversaries）` };
      }
      types = [...new Set(requested)] as CalendarSourceType[];
    }
  }

  const alarmRaw = qstr(q['alarm']).toLowerCase() || '1d';
  if (!Object.prototype.hasOwnProperty.call(ALLOWED_ALARMS, alarmRaw)) {
    return { error: 'bad_request', message: 'alarm 只能是 1d、1h 或 none' };
  }
  const alarmMinutes = ALLOWED_ALARMS[alarmRaw] ?? null;

  // owner_id：仅本人；admin 可显式指定他人；非 admin 指定他人 403（不泄露成员是否存在）。
  const ownerRaw = qstr(q['owner_id']);
  let targetOwnerId = member.id;
  if (ownerRaw && ownerRaw !== member.id) {
    // 统一使用 requireAdmin 守卫（保持本接口原有的 { error, message } 返回形状）
    try {
      requireAdmin({ member } as Pick<FastifyRequest, 'member'>, '只能导出自己的日历');
    } catch {
      return { error: 'forbidden', message: '只能导出自己的日历' };
    }
    const exists = getDb().prepare(`SELECT 1 AS ok FROM members WHERE id = ?`).get(ownerRaw) as { ok: number } | undefined;
    if (!exists) return { error: 'not_found', message: '指定的成员不存在' };
    targetOwnerId = ownerRaw;
  }

  return { from: fromRaw, to: toRaw, types, alarmMinutes, targetOwnerId };
}

// ---------------------------------------------------------------------------
// 数据源加载（全部只读；所有表/列先探测再查询，缺口记为 warning 而不报错）
// ---------------------------------------------------------------------------

function loadSubscriptions(
  tables: Set<string>,
  events: CalendarEvent[],
  warnings: Set<string>,
  skipped: { count: number },
): void {
  if (!tables.has('subscriptions')) {
    warnings.add('subscriptions_table_missing');
    return;
  }
  const columns = tableColumns('subscriptions');
  if (!columns.has('id') || !columns.has('name') || !columns.has('next_billing_date')) {
    warnings.add('subscriptions_incompatible');
    return;
  }
  const currencyCol = pickColumn(columns, ['currency', 'currency_code']);
  const noteCol = pickColumn(columns, ['note', 'notes', 'remark', 'remarks', 'memo']);
  const cycleCol = columns.has('billing_cycle') ? 'billing_cycle' : null;
  const sql = `SELECT * FROM subscriptions${columns.has('deleted_at') ? ' WHERE deleted_at IS NULL' : ''}`;
  const rows = getDb().prepare(sql).all() as Row[];
  for (const row of rows) {
    if (columns.has('is_active') && Number(row['is_active']) === 0) {
      skipped.count += 1; // 已停用的订阅不导出
      continue;
    }
    const name = redactSecrets(String(row['name'] ?? '')).trim();
    if (!name) {
      warnings.add('subscriptions_row_skipped');
      skipped.count += 1;
      continue;
    }
    const date = parseDateOnly(row['next_billing_date']);
    if (!date) {
      warnings.add('subscriptions_row_skipped');
      skipped.count += 1;
      continue;
    }
    const cycleRaw = cycleCol ? String(row[cycleCol] ?? '').trim().toLowerCase() : '';
    let rrule: string | undefined;
    if (cycleRaw) {
      const normalized = normalizeRrule(cycleRaw);
      if (normalized) rrule = normalized;
      else warnings.add('subscriptions_unknown_cycle');
    }
    const amountRaw = row['amount'];
    const amount =
      typeof amountRaw === 'number' && Number.isFinite(amountRaw)
        ? String(amountRaw)
        : String(amountRaw ?? '').trim();
    const currency = currencyCol ? String(row[currencyCol] ?? '').trim().slice(0, 12) : '';
    const descLines: string[] = [];
    if (amount) descLines.push(`金额：${redactSecrets(amount)}${currency ? ` ${redactSecrets(currency)}` : ''}`);
    if (cycleRaw) descLines.push(`续费周期：${CYCLE_LABELS[cycleRaw] ?? redactSecrets(cycleRaw).slice(0, 20)}`);
    descLines.push(`下次续费：${date}`);
    const note = noteCol ? redactSecrets(row[noteCol] ?? '').trim() : '';
    if (note) descLines.push(`备注：${note}`);
    events.push({
      type: 'subscription',
      id: String(row['id']),
      summary: `订阅续费：${name}`,
      startDate: date,
      ...(rrule ? { rrule } : {}),
      description: descLines.join('\n'),
      categories: ['订阅'],
    });
  }
}

function loadReminders(
  tables: Set<string>,
  targetOwnerId: string,
  events: CalendarEvent[],
  warnings: Set<string>,
  skipped: { count: number },
): void {
  if (!tables.has('reminders')) {
    warnings.add('reminders_table_missing');
    return;
  }
  const columns = tableColumns('reminders');
  const idCol = columns.has('id') ? 'id' : null;
  const titleCol = pickColumn(columns, ['title', 'name', 'summary', 'content']);
  const dateCol = pickColumn(columns, ['due_date', 'remind_at', 'reminder_time', 'due_at', 'remind_time', 'remind_date']);
  if (!idCol || !titleCol || !dateCol) {
    warnings.add('reminders_incompatible');
    return;
  }
  const ownerCol = pickColumn(columns, ['owner_id', 'member_id', 'created_by']);
  const doneCol = pickColumn(columns, ['is_done', 'done', 'completed', 'is_completed']);
  const noteCol = pickColumn(columns, ['note', 'notes', 'description', 'remark', 'content', 'body']);
  const where: string[] = [];
  const params: unknown[] = [];
  if (columns.has('deleted_at')) where.push('deleted_at IS NULL');
  if (ownerCol) {
    where.push(`${quoteIdent(ownerCol)} = ?`);
    params.push(targetOwnerId);
  } else {
    warnings.add('reminders_shared_no_owner');
  }
  const sql = `SELECT * FROM reminders${where.length > 0 ? ` WHERE ${where.join(' AND ')}` : ''}`;
  const rows = getDb().prepare(sql).all(...params) as Row[];
  for (const row of rows) {
    if (doneCol && row[doneCol] !== null && row[doneCol] !== undefined && Number(row[doneCol]) !== 0) {
      skipped.count += 1; // 已完成的提醒不再需要出现在日历里
      continue;
    }
    const title = redactSecrets(String(row[titleCol] ?? '')).trim();
    if (!title) {
      warnings.add('reminders_row_skipped');
      skipped.count += 1;
      continue;
    }
    const when = parseUtcDateTime(row[dateCol]);
    if (!when) {
      warnings.add('reminders_row_skipped');
      skipped.count += 1;
      continue;
    }
    const note = noteCol && noteCol !== titleCol ? redactSecrets(row[noteCol] ?? '').trim() : '';
    events.push({
      type: 'reminder',
      id: String(row[idCol]),
      summary: title,
      startUtc: when.utc,
      ...(note ? { description: note } : {}),
      categories: ['提醒'],
    });
  }
}

function loadAnniversaries(
  tables: Set<string>,
  targetOwnerId: string,
  events: CalendarEvent[],
  warnings: Set<string>,
  skipped: { count: number },
): void {
  if (!tables.has('anniversaries')) {
    warnings.add('anniversaries_table_missing');
    return;
  }
  const columns = tableColumns('anniversaries');
  if (!columns.has('id') || !columns.has('owner_id') || !columns.has('title') || !columns.has('target_date')) {
    warnings.add('anniversaries_incompatible');
    return;
  }
  const kindCol = columns.has('kind') ? 'kind' : null;
  const ruleCol = columns.has('repeat_rule') ? 'repeat_rule' : null;
  const noteCol = pickColumn(columns, ['note', 'notes', 'remark']);
  const where = ['owner_id = ?'];
  if (columns.has('deleted_at')) where.push('deleted_at IS NULL');
  const sql = `SELECT * FROM anniversaries WHERE ${where.join(' AND ')}`;
  const rows = getDb().prepare(sql).all(targetOwnerId) as Row[];
  for (const row of rows) {
    const title = redactSecrets(String(row['title'] ?? '')).trim();
    if (!title) {
      warnings.add('anniversaries_row_skipped');
      skipped.count += 1;
      continue;
    }
    const date = parseDateOnly(row['target_date']);
    if (!date) {
      warnings.add('anniversaries_row_skipped');
      skipped.count += 1;
      continue;
    }
    const kind = kindCol ? String(row[kindCol] ?? '').trim().toLowerCase() : 'anniversary';
    const kindLabel = kind === 'birthday' ? '生日' : kind === 'countdown' ? '倒数日' : '纪念日';
    let rrule: string | undefined;
    if (ruleCol && kind !== 'countdown') {
      const rawRule = String(row[ruleCol] ?? '').trim().toLowerCase();
      if (rawRule && rawRule !== 'none' && rawRule !== 'once') {
        const normalized = normalizeRrule(rawRule);
        if (normalized) rrule = normalized;
        else warnings.add('anniversaries_unknown_rule');
      }
    }
    const descLines: string[] = [`类型：${kindLabel}`];
    const note = noteCol ? redactSecrets(row[noteCol] ?? '').trim() : '';
    if (note) descLines.push(`备注：${note}`);
    events.push({
      type: 'anniversary',
      id: String(row['id']),
      summary: title,
      startDate: date,
      ...(rrule ? { rrule } : {}),
      description: descLines.join('\n'),
      categories: ['纪念日'],
    });
  }
}

function collectEvents(query: ExportQuery): { events: CalendarEvent[]; stats: ExportStats; generatedAt: string; warnings: string[] } {
  const tables = listTables();
  const warnings = new Set<string>();
  const events: CalendarEvent[] = [];
  const skipped = { count: 0 };
  const alarmMinutes = query.alarmMinutes;
  if (query.types.includes('subscriptions')) loadSubscriptions(tables, events, warnings, skipped);
  if (query.types.includes('reminders')) loadReminders(tables, query.targetOwnerId, events, warnings, skipped);
  if (query.types.includes('anniversaries')) loadAnniversaries(tables, query.targetOwnerId, events, warnings, skipped);

  // 区间过滤 + 统一挂载 VALARM（全局 alarm 配置；null 表示不挂）
  const inRange = events.filter((ev) => eventInRange(ev, query.from, query.to));
  const by_type: Record<CalendarSourceType, number> = { subscriptions: 0, reminders: 0, anniversaries: 0 };
  const exported: CalendarEvent[] = inRange.map((ev) => {
    by_type[ev.type === 'subscription' ? 'subscriptions' : ev.type === 'reminder' ? 'reminders' : 'anniversaries'] += 1;
    return alarmMinutes === null ? ev : { ...ev, alarmMinutes };
  });
  return {
    events: exported,
    stats: { events: exported.length, skipped: skipped.count, by_type, warnings: [...warnings].sort() },
    generatedAt: new Date().toISOString(),
    warnings: [...warnings].sort(),
  };
}

// ---------------------------------------------------------------------------
// 路由
// ---------------------------------------------------------------------------

export function registerCalendarRoutes(app: FastifyInstance): void {
  app.get('/api/calendar/export.ics', async (req, reply) => {
    const parsed = parseQuery(req.query, req.member);
    if ('error' in parsed) return sendError(reply, parsed.error === 'forbidden' ? 403 : parsed.error === 'not_found' ? 404 : 400, parsed.error, parsed.message);

    let events: CalendarEvent[];
    let stats: ExportStats;
    let warnings: string[];
    try {
      ({ events, stats, warnings } = collectEvents(parsed));
    } catch {
      req.log.error('calendar export failed while reading sources');
      return sendError(reply, 500, 'internal_error', '日历导出失败，请稍后重试');
    }
    const body = buildIcs(events, { now: new Date(), calendarName: 'LifeOS 订阅与提醒' });
    reply
      .header('Content-Type', 'text/calendar; charset=utf-8')
      .header('Content-Disposition', 'attachment; filename="lifeos.ics"')
      .header('Cache-Control', 'private, no-store')
      .header('X-Content-Type-Options', 'nosniff')
      .header('X-LifeOS-Calendar-Events', String(stats.events))
      .header('X-LifeOS-Calendar-Skipped', String(stats.skipped))
      .header('X-LifeOS-Calendar-Warnings', warnings.join(',') || 'none');
    return reply.code(200).send(body);
  });

  app.get('/api/calendar/export-preview', async (req, reply) => {
    const parsed = parseQuery(req.query, req.member);
    if ('error' in parsed) return sendError(reply, parsed.error === 'forbidden' ? 403 : parsed.error === 'not_found' ? 404 : 400, parsed.error, parsed.message);

    let events: CalendarEvent[];
    let stats: ExportStats;
    try {
      ({ events, stats } = collectEvents(parsed));
    } catch {
      req.log.error('calendar preview failed while reading sources');
      return sendError(reply, 500, 'internal_error', '日历预览失败，请稍后重试');
    }
    const alarm = parsed.alarmMinutes === null ? 'none' : parsed.alarmMinutes === 1440 ? '1d' : '1h';
    reply.header('Cache-Control', 'private, no-store');
    return reply.code(200).send({
      format: 'json',
      generated_at: new Date().toISOString(),
      range: { from: parsed.from, to: parsed.to },
      types: parsed.types,
      alarm,
      owner_id: parsed.targetOwnerId,
      counts: stats,
      events: events.map((ev) => eventToPreview(ev)),
    });
  });
}
