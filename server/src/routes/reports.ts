/**
 * LifeOS v1.6 报告路由：
 *  - GET  /api/reports/history            历史快照列表（默认仅当前版本；all_versions=1 返回全部版本审计）
 *  - GET  /api/reports/snapshot/:type/:period   当前快照（?version=N 取历史版本）
 *  - GET  /api/reports/trends             0.6 趋势页三图数据（支出趋势 / 分类占比 / 结余与预算进度）
 *  - POST /api/reports/generate           生成报告；不带 type 时保持旧版周报语义（默认返回历史，force 重算）
 *  - POST /api/reports/monthly            旧版月度洞察（兼容；每次重算并保留快照版本）
 * 所有接口只读写 req.member 自己的数据，不接受 owner_id 参数。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { HttpError } from '../lib/sync.js';
import {
  REPORT_TIMEZONE,
  REPORT_TYPES,
  TREND_GRANULARITIES,
  TREND_VIEWS,
  generateReportForMember,
  getReportSnapshotForMember,
  getReportTrendsForMember,
  listReportHistoryForMember,
  resolveReportPeriod,
  streamReportForMember,
  type ReportType,
  type ReportStreamEvent,
  type TrendGranularity,
  type TrendView,
} from '../lib/reports.js';
import { generateMonthlyInsightForMember, generateWeeklyReportForMember } from '../lib/weekly-report.js';

const typeSchema = z.enum(REPORT_TYPES);

function parseTypeQuery(raw: unknown): ReportType | undefined {
  if (raw === undefined || raw === '') return undefined;
  const parsed = typeSchema.safeParse(raw);
  if (!parsed.success) throw new HttpError(400, 'invalid_query', 'type 仅支持 daily / weekly / monthly');
  return parsed.data;
}

function parseNonNegInt(raw: unknown, fallback: number, min: number, max: number, name: string): number {
  if (raw === undefined || raw === '') return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < min || n > max) {
    throw new HttpError(400, 'invalid_query', `${name} 应为 ${min}..${max} 的整数`);
  }
  return n;
}

function parseBooleanQuery(raw: unknown): boolean {
  return raw === '1' || raw === 'true' || raw === true;
}

export function registerReportRoutes(app: FastifyInstance): void {
  // 历史快照列表（只返回当前成员）
  app.get('/api/reports/history', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const type = parseTypeQuery(q.type);
    const period = typeof q.period === 'string' && q.period.trim() ? q.period.trim() : undefined;
    const limit = parseNonNegInt(q.limit, 20, 1, 100, 'limit');
    const offset = parseNonNegInt(q.offset, 0, 0, 1_000_000, 'offset');
    const allVersions = parseBooleanQuery(q.all_versions) || parseBooleanQuery(q.include_history);
    return listReportHistoryForMember(req.member.id, {
      type,
      period,
      limit,
      offset,
      allVersions,
    });
  });

  // 指定周期的当前快照（或 ?version=N 的历史版本）
  app.get('/api/reports/snapshot/:type/:period', async (req) => {
    const params = (req.params ?? {}) as { type?: string; period?: string };
    const q = (req.query ?? {}) as Record<string, unknown>;
    const parsedType = typeSchema.safeParse(params.type);
    if (!parsedType.success) {
      throw new HttpError(400, 'invalid_type', 'type 仅支持 daily / weekly / monthly');
    }
    const type = parsedType.data;
    // 通过统一解析器校验并归一周期键（周报任意周内日期 → 周一），非法值抛 400
    const resolved = resolveReportPeriod(type, { period: String(params.period ?? '') });
    let version: number | undefined;
    if (q.version !== undefined && q.version !== '') {
      version = parseNonNegInt(q.version, 1, 1, 1_000_000, 'version');
    }
    const snapshot = getReportSnapshotForMember(req.member.id, type, resolved.period_key, { version });
    if (!snapshot) {
      throw new HttpError(
        404,
        'report_not_found',
        `尚未生成该${type === 'daily' ? '日' : type === 'weekly' ? '周' : '月'}报告（${resolved.period_key}）`,
      );
    }
    return snapshot;
  });

  // 0.6 趋势页数据
  app.get('/api/reports/trends', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const g = q.granularity === undefined || q.granularity === '' ? 'day' : q.granularity;
    const parsedG = z.enum(TREND_GRANULARITIES).safeParse(g);
    if (!parsedG.success) {
      throw new HttpError(400, 'invalid_query', 'granularity 仅支持 day / week / month');
    }
    const anchor = typeof q.anchor === 'string' && q.anchor.trim() ? q.anchor.trim() : undefined;
    // v1.9 双视角：view=net（默认，净消费）/ view=cash（现金流）；返回体同时带 net、cash 两个视角块。
    const v = q.view === undefined || q.view === '' ? 'net' : q.view;
    const parsedV = z.enum(TREND_VIEWS).safeParse(v);
    if (!parsedV.success) {
      throw new HttpError(400, 'invalid_query', 'view 仅支持 net / cash');
    }
    return getReportTrendsForMember(req.member.id, {
      granularity: parsedG.data as TrendGranularity,
      anchor,
      view: parsedV.data as TrendView,
    });
  });

  // 生成报告
  app.post('/api/reports/generate', async (req) => {
    const rawBody = req.body && typeof req.body === 'object' ? (req.body as Record<string, unknown>) : {};
    const bodySchema = z
      .object({
        type: z.unknown().optional(),
        date: z.unknown().optional(),
        period: z.unknown().optional(),
        force: z.unknown().optional(),
        skip_llm: z.unknown().optional(),
      })
      .passthrough();
    const parsed = bodySchema.safeParse(rawBody);
    if (!parsed.success) throw new HttpError(400, 'invalid_body', '请求体格式不正确');
    const body = parsed.data;
    const force = body.force === true;
    const skipLlm = body.skip_llm === true;
    const date = typeof body.date === 'string' && body.date.trim() ? body.date.trim() : undefined;
    const period = typeof body.period === 'string' && body.period.trim() ? body.period.trim() : undefined;
    if (date !== undefined && period !== undefined) {
      throw new HttpError(400, 'invalid_body', 'date 与 period 只能传一个');
    }
    if (date !== undefined && !/^\d{4}-\d{2}-\d{2}$/.test(date)) {
      throw new HttpError(400, 'invalid_period', 'date 应为 YYYY-MM-DD');
    }
    if (period !== undefined && !/^(\d{4}-\d{2}-\d{2}|\d{4}-\d{2})$/.test(period)) {
      throw new HttpError(400, 'invalid_period', 'period 应为 YYYY-MM-DD（日/周）或 YYYY-MM（月）');
    }
    // 旧版行为兼容：未显式传 type 时沿用 /api/reports/generate = 周报（默认返回历史，force 才重算）
    if (body.type === undefined || body.type === null || body.type === '') {
      const resolved = resolveReportPeriod('weekly', { date, period });
      let r: Awaited<ReturnType<typeof generateWeeklyReportForMember>>;
      try {
        r = await generateWeeklyReportForMember(req.member, {
          weekStart: resolved.period_key,
          force,
          skipLlm,
        });
      } catch (err) {
        if (err instanceof RangeError) throw new HttpError(400, 'invalid_period', err.message);
        throw err;
      }
      let snap = r.snapshot;
      // 旧版 from_store 早退路径不携带 snapshot 字段：补取当前快照，兼容响应里仍能拿到结构化结果与版本号
      if (!snap && r.from_store === true) {
        try {
          snap = getReportSnapshotForMember(req.member.id, 'weekly', resolved.period_key) ?? undefined;
        } catch {
          snap = undefined;
        }
      }
      if (!snap) {
        return {
          id: r.id,
          snapshot_id: null,
          type: 'weekly',
          period_type: 'weekly',
          period_key: resolved.period_key,
          week_start_date: r.week_start_date,
          summary_markdown: r.summary_markdown,
          llm_used: r.llm_used,
          from_store: r.from_store === true,
          window_utc: r.window_utc,
          degraded: true,
          status: 'degraded',
          degraded_reason: 'snapshot_unavailable',
        };
      }
      return {
        ...snap,
        id: r.id,
        snapshot_id: snap.id,
        week_start_date: r.week_start_date,
        summary_markdown: r.summary_markdown,
        llm_used: r.llm_used,
        from_store: r.from_store === true,
        window_utc: r.window_utc,
      };
    }
    const parsedType = typeSchema.safeParse(body.type);
    if (!parsedType.success) {
      throw new HttpError(400, 'invalid_type', 'type 仅支持 daily / weekly / monthly');
    }
    const type = parsedType.data;
    // 新体系：显式 type 时统一走 v1.6 报告引擎（固定六章节、事实表、字数上限、版本化快照）
    return generateReportForMember(req.member, {
      type,
      date,
      period,
      force,
      skipLlm,
      generatedBy: force ? 'force' : 'manual',
    });
  });

  // 旧版月度洞察（兼容；每次重算并保留快照版本）
  app.post('/api/reports/monthly', async (req) => {
    const r = await generateMonthlyInsightForMember(req.member);
    const snap = r.snapshot;
    if (!snap) {
      return {
        month: r.month,
        summary_markdown: r.summary_markdown,
        llm_used: r.llm_used,
        window_utc: r.window_utc,
        degraded: true,
        status: 'degraded',
        degraded_reason: 'snapshot_unavailable',
      };
    }
    return {
      ...snap,
      month: r.month,
      summary_markdown: r.summary_markdown,
      llm_used: r.llm_used,
      window_utc: r.window_utc,
    };
  });

  // v1.8：SSE 流式生成报告。事件顺序固定：facts（秒出事实+图表+下钻）→ delta*（各章节经守卫的解读分片）→ done（落库快照）。
  // 鉴权/成员隔离同 /api/reports/generate（仅 req.member 本人数据）；超时/降级与 generate 共用 collectReportFacts/interpretWithModel/数字守卫。
  app.post('/api/reports/generate-stream', async (req, reply) => {
    const rawBody = req.body && typeof req.body === 'object' ? (req.body as Record<string, unknown>) : {};
    const bodySchema = z
      .object({
        type: z.unknown().optional(),
        date: z.unknown().optional(),
        period: z.unknown().optional(),
        force: z.unknown().optional(),
        skip_llm: z.unknown().optional(),
      })
      .passthrough();
    const parsed = bodySchema.safeParse(rawBody);
    if (!parsed.success) throw new HttpError(400, 'invalid_body', '请求体格式不正确');
    const body = parsed.data;
    const force = body.force === true;
    const skipLlm = body.skip_llm === true;
    const date = typeof body.date === 'string' && body.date.trim() ? body.date.trim() : undefined;
    const period = typeof body.period === 'string' && body.period.trim() ? body.period.trim() : undefined;
    if (date !== undefined && period !== undefined) throw new HttpError(400, 'invalid_body', 'date 与 period 只能传一个');
    if (date !== undefined && !/^\d{4}-\d{2}-\d{2}$/.test(date)) throw new HttpError(400, 'invalid_period', 'date 应为 YYYY-MM-DD');
    if (period !== undefined && !/^(\d{4}-\d{2}-\d{2}|\d{4}-\d{2})$/.test(period)) {
      throw new HttpError(400, 'invalid_period', 'period 应为 YYYY-MM-DD（日/周）或 YYYY-MM（月）');
    }
    const parsedType = typeSchema.safeParse(body.type);
    if (!parsedType.success) throw new HttpError(400, 'invalid_type', 'type 仅支持 daily / weekly / monthly');
    const type = parsedType.data;
    // 周期解析失败在建立 SSE 前以普通 400 返回
    try {
      resolveReportPeriod(type, { date, period });
    } catch (err) {
      if (err instanceof RangeError) throw new HttpError(400, 'invalid_period', err.message);
      throw err;
    }
    reply.hijack();
    const raw = reply.raw;
    raw.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
      'X-Accel-Buffering': 'no',
    });
    if (typeof (raw as { flushHeaders?: () => void }).flushHeaders === 'function') raw.flushHeaders();
    let closed = false;
    const ac = new AbortController();
    const onAborted = () => {
      closed = true;
      ac.abort();
    };
    raw.on('close', onAborted);
    req.raw.on('aborted', onAborted);
    const heartbeat = setInterval(() => {
      if (closed || raw.writableEnded) return;
      try {
        raw.write(': ping\n\n');
      } catch {
        /* 连接已断开 */
      }
    }, 15_000);
    const writeEvent = (ev: ReportStreamEvent) => {
      if (closed || raw.writableEnded) return;
      raw.write(`event: ${ev.type}\ndata: ${JSON.stringify(ev)}\n\n`);
    };
    try {
      await streamReportForMember(req.member, {
        type: type as ReportType,
        date,
        period,
        force,
        skipLlm,
        generatedBy: force ? 'force' : 'manual',
        emit: (ev) => {
          writeEvent(ev);
        },
      });
    } catch (err) {
      const code = err instanceof HttpError ? err.code : 'report_stream_failed';
      const message = err instanceof HttpError ? err.message : '报告生成失败，请稍后重试';
      if (!closed && !raw.writableEnded) {
        raw.write(`event: error\ndata: ${JSON.stringify({ type: 'error', code, message })}\n\n`);
      }
    } finally {
      clearInterval(heartbeat);
      raw.off('close', onAborted);
      req.raw.off('aborted', onAborted);
      if (!raw.writableEnded) {
        try {
          raw.end();
        } catch {
          /* ignore */
        }
      }
    }
    return reply;
  });
}

/** 供文档/自检引用的路由常量。 */
export const REPORT_ROUTE_PREFIX = '/api/reports';
export const REPORT_TIMEZONE_NAME = REPORT_TIMEZONE;
