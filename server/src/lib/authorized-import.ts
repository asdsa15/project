/**
 * §10.2 S4 校园/教务/车票等「授权导入」：结构化文本（邮件/复制文本/识别文本）→ 解析为既有资源
 * （trips / courses / exams / todos），先预览（preview）再确认（confirm）落库，重复项跳过并说明。
 *
 * 不伪造 OCR：截图仅作为来源标记；服务端只读取可文本提取的上传文件或调用方提供的识别文本。
 */
import type Database from 'better-sqlite3';
import { randomUUID } from 'node:crypto';
import { HttpError } from './sync.js';

export type Db = Database.Database;

export const AUTHORIZED_IMPORT_TARGETS = ['trips', 'courses', 'exams', 'todos'] as const;
export type AuthorizedImportTarget = (typeof AUTHORIZED_IMPORT_TARGETS)[number];
export type AuthorizedImportKind = 'train_ticket' | 'course' | 'exam' | 'todo' | 'trip' | 'generic';

export type ParsedImportItem = {
  kind: AuthorizedImportKind;
  target: AuthorizedImportTarget;
  confidence: 'high' | 'medium' | 'low';
  /** 结构化文本解析为 verified；截图/上传无文本上下文时 unverified */
  verified_status: 'verified' | 'unverified';
  fields: Record<string, unknown>;
  preview_text: string;
  dedupe_key: string;
};

export type AuthorizedImportInput = {
  text?: string;
  source?: 'email' | 'screenshot' | 'text' | 'upload';
  kind?: 'auto' | 'train_ticket' | 'course' | 'exam' | 'todo' | 'trip';
  nowMs?: number;
};

const WEEKDAY_MAP: Record<string, number> = {
  一: 1, 二: 2, 三: 3, 四: 4, 五: 5, 六: 6, 日: 7, 天: 7,
  1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 7: 7,
};

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

function isValidYmd(v: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(v)) return false;
  const [y, m, d] = v.split('-').map(Number) as [number, number, number];
  const dt = new Date(Date.UTC(y, m - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d;
}

function parseDateToken(text: string, nowMs: number): { date: string | null; guessedYear: boolean } {
  const full = /((?:20)\d{2})\s*[-/.年]\s*(\d{1,2})\s*[-/.月]\s*(\d{1,2})\s*日?/.exec(text);
  if (full) {
    const y = Number(full[1]);
    const m = Number(full[2]);
    const d = Number(full[3]);
    const ymd = `${y}-${pad2(m)}-${pad2(d)}`;
    return { date: isValidYmd(ymd) ? ymd : null, guessedYear: false };
  }
  const md = /(\d{1,2})\s*月\s*(\d{1,2})\s*日?/.exec(text);
  if (md) {
    const year = Number(new Date(nowMs + 8 * 3600_000).toISOString().slice(0, 4));
    const ymd = `${year}-${pad2(Number(md[1]))}-${pad2(Number(md[2]))}`;
    return { date: isValidYmd(ymd) ? ymd : null, guessedYear: true };
  }
  return { date: null, guessedYear: false };
}

function parseTimeToken(text: string): string | null {
  const m = /(?:^|[^\d])([01]?\d|2[0-3]):([0-5]\d)(?:[^\d]|$)/.exec(text);
  if (!m) return null;
  return `${pad2(Number(m[1]))}:${m[2]}`;
}

function timeToPeriod(hhmm: string): number {
  const [h, m] = hhmm.split(':').map(Number) as [number, number];
  const mins = h * 60 + m;
  return Math.max(1, Math.min(14, Math.floor((mins - 8 * 60) / 45) + 1));
}

const TRAIN_NO_RE = /\b([GDCZTKYS]\d{1,4})\b/i;
const STATION_RE = /([\u4e00-\u9fa5]{2,10}?)(?:站)?\s*(?:->|→|—>|至|到|—|-)\s*([\u4e00-\u9fa5]{2,10}?)(?:站)?(?=$|[\s，,；;]|\d)/;

function parseTicketLine(line: string, nowMs: number): ParsedImportItem | null {
  const noM = TRAIN_NO_RE.exec(line);
  if (!noM) return null;
  const dateInfo = parseDateToken(line, nowMs);
  if (!dateInfo.date) return null;
  const stationM = STATION_RE.exec(line);
  if (!stationM) return null;
  const from = stationM[1]!;
  const to = stationM[2]!.replace(/站$/, '');
  const time = parseTimeToken(line);
  const seat = /(\d{1,2})\s*车\s*(\d{1,2})\s*[A-F]?\s*号?/.exec(line);
  const fields: Record<string, unknown> = {
    city_name: to,
    province: null,
    country: '中国',
    start_date: dateInfo.date,
    end_date: dateInfo.date,
    notes: [`车次 ${noM[1]!.toUpperCase()}`, time ? `出发 ${time}` : null, `行程 ${from}→${to}`, seat ? `座位 ${seat[1]}车${seat[2]}号` : null, '来源：授权导入']
      .filter(Boolean)
      .join('；'),
    visit_type: 'transit',
    transport_mode: 'train',
  };
  return {
    kind: 'train_ticket',
    target: 'trips',
    confidence: time ? 'high' : 'medium',
    verified_status: 'verified',
    fields,
    preview_text: `行程登记：${dateInfo.date}${time ? ` ${time}` : ''} ${noM[1]!.toUpperCase()} ${from}→${to}`,
    dedupe_key: `trip:train:${noM[1]!.toUpperCase()}:${dateInfo.date}:${from}>${to}`,
  };
}

function parseCourseLine(line: string, nowMs: number): ParsedImportItem | null {
  const wdM = /(?:周|星期|礼拜)([一二三四五六日天1-7])/.exec(line);
  if (!wdM) return null;
  const weekday = WEEKDAY_MAP[wdM[1]!] ?? null;
  if (!weekday) return null;
  let startPeriod = 0;
  let endPeriod = 0;
  const periodM = /第?\s*(\d{1,2})\s*[-~—至到]\s*(\d{1,2})\s*节/.exec(line);
  if (periodM) {
    startPeriod = Number(periodM[1]);
    endPeriod = Number(periodM[2]);
  } else {
    const timeRange = /(\d{1,2}:\d{2})\s*[-~—至到]\s*(\d{1,2}:\d{2})/.exec(line);
    if (timeRange) {
      startPeriod = timeToPeriod(timeRange[1]!);
      endPeriod = timeToPeriod(timeRange[2]!);
    } else {
      const singlePeriod = /第\s*(\d{1,2})\s*节/.exec(line);
      if (singlePeriod) startPeriod = endPeriod = Number(singlePeriod[1]);
    }
  }
  if (!startPeriod) return null;
  if (endPeriod < startPeriod) endPeriod = startPeriod;
  const locM = /(?:地点|教室|@)[:：]?\s*([^\s，,；;]+)/.exec(line);
  let name = line;
  const nameM = /(?:课程|课)[:：]\s*([^\s，,；;]+)/.exec(line);
  if (nameM) name = nameM[1]!;
  else {
    name = line
      .replace(/(?:周|星期|礼拜)[一二三四五六日天1-7]/g, ' ')
      .replace(/第?\s*\d{1,2}\s*[-~—至到]\s*\d{1,2}\s*节/g, ' ')
      .replace(/\d{1,2}:\d{2}\s*[-~—至到]\s*\d{1,2}:\d{2}/g, ' ')
      .replace(/(?:地点|教室)[:：]?\s*[^\s，,；;]+/g, ' ')
      .replace(/课程|课|[:：]/g, ' ')
      .trim();
    name = name.split(/\s+/)[0] ?? '';
  }
  if (!name) return null;
  const fields: Record<string, unknown> = {
    name: name.slice(0, 100),
    teacher: null,
    location: locM ? locM[1]!.slice(0, 60) : null,
    weekday,
    start_period: startPeriod,
    end_period: endPeriod,
    start_week: 1,
    end_week: 18,
    parity: 'all',
  };
  return {
    kind: 'course',
    target: 'courses',
    confidence: periodM ? 'high' : 'medium',
    verified_status: 'verified',
    fields,
    preview_text: `课程：${name} 周${wdM[1]} 第${startPeriod}-${endPeriod}节${locM ? ` @${locM[1]}` : ''}`,
    dedupe_key: `course:${name}:${weekday}:${startPeriod}`,
  };
}

function parseExamLine(line: string, nowMs: number): ParsedImportItem | null {
  if (!/(考试|测验|期末|期中|补考|exam|quiz)/i.test(line)) return null;
  const dateInfo = parseDateToken(line, nowMs);
  if (!dateInfo.date) return null;
  const time = parseTimeToken(line);
  const locM = /(?:地点|教室|考场|@)[:：]?\s*([^\s，,；;]+)/.exec(line);
  let name = line;
  const nameM = /(?:考试|测验|期末|期中|补考)[:：]\s*([^\s，,；;(（]+)/.exec(line);
  if (nameM) name = nameM[1]!;
  else {
    name = line
      .replace(/考试|测验|期末|期中|补考|exam|quiz/gi, ' ')
      .replace(/(?:20)?\d{2}\s*[-/.年]\s*\d{1,2}\s*[-/.月]\s*\d{1,2}\s*日?/g, ' ')
      .replace(/\d{1,2}:\d{2}/g, ' ')
      .replace(/(?:地点|教室|考场)[:：]?\s*[^\s，,；;]+/g, ' ')
      .trim();
    name = name.split(/\s+/)[0] ?? '';
  }
  if (!name) return null;
  const notes = [time ? `时间 ${time}` : null, locM ? `地点 ${locM[1]}` : null, '来源：授权导入'].filter(Boolean).join('；');
  const fields: Record<string, unknown> = {
    name: name.slice(0, 100),
    exam_date: dateInfo.date,
    node_type: 'exam',
    notes,
  };
  return {
    kind: 'exam',
    target: 'exams',
    confidence: locM ? 'high' : 'medium',
    verified_status: 'verified',
    fields,
    preview_text: `考试：${name} ${dateInfo.date}${time ? ` ${time}` : ''}${locM ? ` @${locM[1]}` : ''}`,
    dedupe_key: `exam:${name}:${dateInfo.date}`,
  };
}

function parseTodoLine(line: string, nowMs: number): ParsedImportItem | null {
  const m = /^(?:[-*]\s*)?(?:\[[ xX]\]\s*)?(?:待办|TODO|任务)[:：]?\s*(.+)$/i.exec(line) ?? /^(?:[-*]\s*)?\[[ xX]\]\s*(.+)$/.exec(line);
  if (!m) return null;
  let body = m[1]!.trim();
  const dateInfo = parseDateToken(body, nowMs);
  const dueM = /(?:截止|ddl|到期)[:：]?\s*((?:20)?\d{2}\s*[-/.年]\s*\d{1,2}\s*[-/.月]\s*\d{1,2}\s*日?|\d{1,2}月\d{1,2}日?)/i.exec(body);
  const due = dueM ? parseDateToken(dueM[1]!, nowMs).date : dateInfo.date;
  if (dueM) body = body.replace(dueM[0], '').trim();
  else if (dateInfo.date) body = body.replace(/(?:于|在)?\s*(?:(?:20)\d{2}\s*[-/.年]\s*)?\d{1,2}\s*[-/.月]\s*\d{1,2}\s*日?\s*(?:前|之前)?/, '').trim();
  const title = body.replace(/^[:：,，\s]+|[:：,，\s]+$/g, '').slice(0, 200);
  if (!title) return null;
  return {
    kind: 'todo',
    target: 'todos',
    confidence: due ? 'medium' : 'low',
    verified_status: 'verified',
    fields: { title, due_date: due ?? null, source_type: 'manual' },
    preview_text: `待办：${title}${due ? `（截止 ${due}）` : ''}`,
    dedupe_key: `todo:${title}:${due ?? ''}`,
  };
}

function parseTripLine(line: string, nowMs: number): ParsedImportItem | null {
  if (!/(行程|航班|出发|入住|旅行|前往|到达)/.test(line)) return null;
  const dateInfo = parseDateToken(line, nowMs);
  if (!dateInfo.date) return null;
  const cityM = /(?:前往|到达|目的地|入住|去)[:：]?\s*([\u4e00-\u9fa5]{2,12}|[A-Za-z ]{2,20})/.exec(line);
  const city = (cityM?.[1] ?? '').trim();
  if (!city) return null;
  const fields: Record<string, unknown> = {
    city_name: city.slice(0, 40),
    province: null,
    country: null,
    start_date: dateInfo.date,
    end_date: dateInfo.date,
    notes: line.slice(0, 500),
    visit_type: 'travel',
    transport_mode: /航班|飞机|机场/.test(line) ? 'plane' : /高铁|火车|车次/.test(line) ? 'train' : 'other',
  };
  return {
    kind: 'trip',
    target: 'trips',
    confidence: 'medium',
    verified_status: 'verified',
    fields,
    preview_text: `行程：${dateInfo.date} 前往 ${city}`,
    dedupe_key: `trip:${city}:${dateInfo.date}`,
  };
}

/** 纯函数：把结构化文本解析为候选导入项（不写库）。 */
export function parseAuthorizedImportText(text: string, opts: { nowMs?: number; kind?: AuthorizedImportInput['kind'] } = {}): ParsedImportItem[] {
  const nowMs = opts.nowMs ?? Date.now();
  const lines = String(text ?? '')
    .replace(/\r\n?/g, '\n')
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l.length > 0 && !l.startsWith('#'));
  const wantKind = opts.kind && opts.kind !== 'auto' ? opts.kind : null;
  const items: ParsedImportItem[] = [];
  const seen = new Set<string>();
  for (const line of lines) {
    let item: ParsedImportItem | null = null;
    if (!wantKind || wantKind === 'train_ticket') item = parseTicketLine(line, nowMs);
    if (!item && (!wantKind || wantKind === 'course')) item = parseCourseLine(line, nowMs);
    if (!item && (!wantKind || wantKind === 'exam')) item = parseExamLine(line, nowMs);
    if (!item && (!wantKind || wantKind === 'todo')) item = parseTodoLine(line, nowMs);
    if (!item && (!wantKind || wantKind === 'trip')) item = parseTripLine(line, nowMs);
    if (!item && !wantKind) {
      const title = line.replace(/^[-*]\s*/, '').trim().slice(0, 200);
      if (title.length >= 2) {
        item = {
          kind: 'generic',
          target: 'todos',
          confidence: 'low',
          verified_status: 'verified',
          fields: { title, due_date: null, source_type: 'manual' },
          preview_text: `待办（未识别结构化字段，请确认）：${title}`,
          dedupe_key: `todo:${title}:`,
        };
      }
    }
    if (!item) continue;
    if (seen.has(item.dedupe_key)) continue;
    seen.add(item.dedupe_key);
    items.push(item);
  }
  return items;
}

function findDuplicate(db: Db, ownerId: string, item: ParsedImportItem): string | null {
  try {
    if (item.target === 'trips') {
      const f = item.fields as { city_name: string; start_date: string; notes: string };
      const row = db
        .prepare(`SELECT id FROM trips WHERE owner_id = ? AND deleted_at IS NULL AND city_name = ? AND start_date = ? AND notes = ?`)
        .get(ownerId, f.city_name, f.start_date, f.notes) as { id: string } | undefined;
      return row?.id ?? null;
    }
    if (item.target === 'courses') {
      const f = item.fields as { name: string; weekday: number; start_period: number };
      const row = db
        .prepare(`SELECT id FROM courses WHERE owner_id = ? AND deleted_at IS NULL AND name = ? AND weekday = ? AND start_period = ?`)
        .get(ownerId, f.name, f.weekday, f.start_period) as { id: string } | undefined;
      return row?.id ?? null;
    }
    if (item.target === 'exams') {
      const f = item.fields as { name: string; exam_date: string };
      const row = db
        .prepare(`SELECT id FROM exams WHERE owner_id = ? AND deleted_at IS NULL AND name = ? AND exam_date = ?`)
        .get(ownerId, f.name, f.exam_date) as { id: string } | undefined;
      return row?.id ?? null;
    }
    if (item.target === 'todos') {
      const f = item.fields as { title: string; due_date: string | null };
      const row = db
        .prepare(`SELECT id FROM todos WHERE owner_id = ? AND deleted_at IS NULL AND title = ? AND COALESCE(due_date, '') = ?`)
        .get(ownerId, f.title, f.due_date ?? '') as { id: string } | undefined;
      return row?.id ?? null;
    }
  } catch {
    return null;
  }
  return null;
}

export function previewAuthorizedImport(
  db: Db,
  member: { id: string },
  input: AuthorizedImportInput,
): { preview: true; applied: false; source: string; kind: string; items: Array<ParsedImportItem & { duplicate: boolean; existing_id: string | null }>; warnings: string[] } {
  const source = input.source ?? 'text';
  const text = String(input.text ?? '');
  const parsed = parseAuthorizedImportText(text, { nowMs: input.nowMs, kind: input.kind ?? 'auto' });
  const warnings: string[] = [];
  if (source === 'screenshot') warnings.push('截图来源仅作为来源标记：请同时提供识别后的文本（text）再确认导入');
  if (parsed.length === 0) warnings.push('未识别到可导入的结构化条目，请检查文本格式或补充信息');
  const items = parsed.map((item) => {
    const dup = findDuplicate(db, member.id, item);
    return { ...item, verified_status: source === 'screenshot' && !text.trim() ? ('unverified' as const) : item.verified_status, duplicate: Boolean(dup), existing_id: dup };
  });
  return { preview: true, applied: false, source, kind: input.kind ?? 'auto', items, warnings };
}

export type AppliedImportItem = ParsedImportItem & { id?: string; duplicate: boolean; existing_id?: string | null; status: 'created' | 'duplicate' };

/** 确认导入：把预览通过（或重新解析）的条目写入既有表；重复条目跳过；任一条失败不影响其他条。 */
export function applyAuthorizedImport(
  db: Db,
  member: { id: string },
  input: AuthorizedImportInput & { items?: ParsedImportItem[] },
  opts: { nowMs?: number } = {},
): { applied: true; preview: false; source: string; kind: string; items: AppliedImportItem[]; warnings: string[]; created: number; duplicates: number; errors: Array<{ index: number; error: string }> } {
  const source = input.source ?? 'text';
  const nowMs = opts.nowMs ?? input.nowMs ?? Date.now();
  const now = new Date(nowMs).toISOString();
  const toApply: ParsedImportItem[] = Array.isArray(input.items) && input.items.length > 0
    ? input.items
    : parseAuthorizedImportText(String(input.text ?? ''), { nowMs, kind: input.kind ?? 'auto' });
  if (!Array.isArray(input.items) && toApply.length === 0) {
    throw new HttpError(400, 'nothing_to_import', '未识别到可导入的条目');
  }
  const results: AppliedImportItem[] = [];
  const errors: Array<{ index: number; error: string }> = [];
  let created = 0;
  let duplicates = 0;
  toApply.forEach((item, index) => {
    const existing = findDuplicate(db, member.id, item);
    if (existing) {
      duplicates += 1;
      results.push({ ...item, duplicate: true, existing_id: existing, status: 'duplicate' });
      return;
    }
    try {
      const id = randomUUID();
      const f = item.fields as Record<string, unknown>;
      if (item.target === 'trips') {
        db.prepare(
          `INSERT INTO trips (id, city_name, province, country, start_date, end_date, notes, owner_id, visibility, rev, visit_type, transport_mode, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'self', 1, ?, ?, ?, ?)`,
        ).run(
          id,
          String(f.city_name ?? ''),
          f.province ?? null,
          f.country ?? null,
          String(f.start_date ?? ''),
          f.end_date ?? null,
          f.notes ?? null,
          member.id,
          String(f.visit_type ?? 'travel'),
          String(f.transport_mode ?? 'other'),
          now,
          now,
        );
      } else if (item.target === 'courses') {
        db.prepare(
          `INSERT INTO courses (id, owner_id, name, teacher, location, weekday, start_period, end_period, start_week, end_week, parity, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        ).run(
          id,
          member.id,
          String(f.name ?? ''),
          f.teacher ?? null,
          f.location ?? null,
          Number(f.weekday ?? 1),
          Number(f.start_period ?? 1),
          Number(f.end_period ?? f.start_period ?? 1),
          Number(f.start_week ?? 1),
          Number(f.end_week ?? 18),
          String(f.parity ?? 'all'),
          now,
          now,
        );
      } else if (item.target === 'exams') {
        db.prepare(
          `INSERT INTO exams (id, owner_id, name, exam_date, review_plan_json, node_type, notes, created_at, updated_at)
           VALUES (?, ?, ?, ?, NULL, ?, ?, ?, ?)`,
        ).run(id, member.id, String(f.name ?? ''), String(f.exam_date ?? ''), String(f.node_type ?? 'exam'), f.notes ?? null, now, now);
      } else {
        db.prepare(
          `INSERT INTO todos (id, owner_id, title, due_date, source_type, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?)`,
        ).run(id, member.id, String(f.title ?? ''), (f.due_date as string | null) ?? null, String(f.source_type ?? 'manual'), now, now);
      }
      created += 1;
      results.push({ ...item, id, duplicate: false, status: 'created' });
    } catch (err) {
      errors.push({ index, error: err instanceof Error ? err.message : String(err) });
    }
  });
  const warnings: string[] = [];
  if (source === 'screenshot') warnings.push('截图来源：请确认预览条目与图片一致后再使用');
  return { applied: true, preview: false, source, kind: input.kind ?? 'auto', items: results, warnings, created, duplicates, errors };
}
