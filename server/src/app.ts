import Fastify, { type FastifyInstance } from 'fastify';
import cors from '@fastify/cors';
import sensible from '@fastify/sensible';
import { env } from './config.js';
import { authenticate, bootstrapAdmin, generateApiKey, hashKey } from './auth/index.js';
import { getDb, nowIso } from './db/index.js';
import { registerBriefingRoutes } from './routes/briefings.js';
import { registerMediaRoutes } from './routes/media.js';
import { registerResourceRoutes } from './routes/resources.js';
import { registerActions } from './routes/actions.js';
import { registerAiRoutes } from './routes/ai.js';
import { registerAiSettings } from './routes/ai-settings.js';
import { registerExportRoutes } from './routes/export.js';
import { registerGeoRoutes } from './routes/geo.js';
import { registerPlaceRoutes } from './routes/places.js';
import { registerRecognizeRoutes } from './routes/recognize.js';
import { registerKitchenRoutes } from './routes/kitchen.js';
import { registerImportRoutes } from './routes/import.js';
import { registerRecurringRoutes } from './routes/recurring.js';
import { runAutomationRules } from './lib/rules.js';
import { generateMonthlyInsightForMember, generateWeeklyReportForMember } from './lib/weekly-report.js';
import { HttpError } from './lib/sync.js';
import { z } from 'zod';
import { randomUUID } from 'node:crypto';

/** 简单内存限流：每 Key / 认证失败 IP 每分钟请求数上限（方案 4.2 规范 2：错误返回 401 并限流） */
const buckets = new Map<string, { count: number; resetAt: number }>();

function pruneBuckets(now: number): void {
  if (buckets.size <= 1000) return;
  for (const [k, v] of buckets) {
    if (now > v.resetAt) buckets.delete(k);
  }
}

function isRateLimited(key: string, limit: number): boolean {
  const now = Date.now();
  const b = buckets.get(key);
  return !!b && now <= b.resetAt && b.count >= limit;
}

function hitRateLimit(key: string, limit: number): boolean {
  const now = Date.now();
  pruneBuckets(now);
  const b = buckets.get(key);
  if (!b || now > b.resetAt) {
    buckets.set(key, { count: 1, resetAt: now + 60_000 });
    return true;
  }
  b.count += 1;
  return b.count <= limit;
}

export async function buildApp(): Promise<FastifyInstance> {
  const app = Fastify({
    logger: { level: env.LOG_LEVEL },
    bodyLimit: 4 * 1024 * 1024,
  });

  await app.register(cors, { origin: true });
  await app.register(sensible);

  app.setErrorHandler((err, req, reply) => {
    if (err instanceof HttpError) {
      reply.code(err.statusCode).send({ error: err.code, message: err.message });
      return;
    }
    const status = (err as { statusCode?: number }).statusCode;
    if (status && status < 500) {
      reply.code(status).send({
        error: 'bad_request',
        message: (err as Error).message,
      });
      return;
    }
    req.log.error(err);
    reply.code(500).send({ error: 'internal', message: '服务器内部错误' });
  });

  // 健康检查：不需要鉴权，供 docker healthcheck / 运维探活
  app.get('/healthz', async () => {
    const db = getDb();
    const memberCount = (db.prepare(`SELECT COUNT(*) AS c FROM members`).get() as { c: number }).c;
    db.prepare('SELECT 1').get();
    return {
      status: 'ok',
      time: nowIso(),
      db: 'ok',
      members: memberCount,
      version: '1.5.2',
    };
  });

  // 客户端自托管版本检查（免鉴权，方便家人检查更新）
  app.get('/api/app/version', async () => ({
    version: '1.5.2',
    build_date: '2026-12-20',
    changelog: '1.5.2 分享扩展修复：系统分享（文字/链接）在 App 已打开时也即时存入收集箱，并给出「已存入收集箱」提示；含 1.5.1 全部功能（增量同步游标 / 离线发件箱 / 回收站 / 备份恢复；首页与家庭页整理、足迹地图独立页；家庭厨房、周期账自动生成、CSV 账单导入、AI 识图记账、AA 分摊与结算、疑似重复合并、家庭相册、专注计时、日历订阅 ICS 与 Web 看板）',
    download_hint: '请联系管理员获取最新安装包，或在正式服启用自托管下载',
  }));

  // 免费实时汇率（用于出境旅游预算换算，失败自动兜底参考汇率）
  app.get('/api/tools/fx', async () => {
    const fallback = { CNY: 1, USD: 0.138, JPY: 21.2, EUR: 0.129, HKD: 1.075, GBP: 0.109, KRW: 196.0, THB: 4.75 };
    try {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 5000);
      try {
        const res = await fetch('https://open.er-api.com/v6/latest/CNY', { signal: controller.signal });
        if (res.ok) {
          const data = (await res.json()) as { rates?: Record<string, number>; time_last_update_utc?: string };
          if (data.rates) {
            return {
              base: 'CNY',
              source: 'live',
              updated_at: data.time_last_update_utc ?? nowIso(),
              rates: {
                CNY: 1,
                USD: data.rates['USD'] ?? fallback.USD,
                JPY: data.rates['JPY'] ?? fallback.JPY,
                EUR: data.rates['EUR'] ?? fallback.EUR,
                HKD: data.rates['HKD'] ?? fallback.HKD,
                GBP: data.rates['GBP'] ?? fallback.GBP,
                KRW: data.rates['KRW'] ?? fallback.KRW,
                THB: data.rates['THB'] ?? fallback.THB,
              },
            };
          }
        }
      } finally {
        clearTimeout(timer);
      }
    } catch {
      // 降级兜底
    }
    return { base: 'CNY', source: 'fallback', updated_at: nowIso(), rates: fallback };
  });

  // ===== 以下全部需要鉴权 =====
  app.addHook('onRequest', async (req, reply) => {
    // LifeOS 1.5.1：仅日历订阅（GET /api/export/ics…）与仪表盘（GET /dashboard…）接受 ?token= 作为 X-API-Key 的等价来源，
    // 供浏览器/日历客户端等无法自定义请求头的场景使用；随后仍走原 authenticate 校验。其它路径/方法不接受 query token。
    if (
      req.method === 'GET' &&
      (req.url.startsWith('/api/export/ics') || req.url.startsWith('/dashboard')) &&
      typeof (req.query as any)?.token === 'string' &&
      (req.query as any).token.length > 0
    ) {
      req.headers['x-api-key'] = (req.query as any).token;
    }

    if (req.url === '/healthz' || req.url.startsWith('/healthz?')) return;
    if (req.url === '/api/app/version' || req.url.startsWith('/api/app/version?')) return;
    if (req.url === '/' || req.url.startsWith('/?')) return;

    const authFailKey = `authfail:${req.ip}`;
    const authFailLimit = Math.max(20, Math.floor(env.RATE_LIMIT_PER_MIN / 2));
    if (isRateLimited(authFailKey, authFailLimit)) {
      reply.code(429).send({ error: 'rate_limited', message: '认证失败次数过多，请稍后重试' });
      return;
    }

    await authenticate(req, reply);
    if (reply.sent) {
      hitRateLimit(authFailKey, authFailLimit);
      return;
    }

    const key = String(req.headers['x-api-key']);
    if (!hitRateLimit(`key:${hashKey(key)}`, env.RATE_LIMIT_PER_MIN)) {
      reply.code(429).send({ error: 'rate_limited', message: '请求过于频繁，请稍后重试' });
    }
  });

  app.get('/', async () => ({
    name: 'LifeOS API',
    version: '1.5.2',
    hint: '请求头需携带 X-API-Key',
    docs: '/api',
  }));

  // 当前身份
  app.get('/api/me', async (req) => ({
    member: req.member,
  }));

  // 家庭成员基础名录（所有已认证成员可读，含在线状态，不含任何 Key）
  app.get('/api/family/members', async () => {
    const rows = getDb()
      .prepare(
        `SELECT id, name, role, last_seen_at FROM members WHERE deleted_at IS NULL AND is_active = 1 ORDER BY joined_at ASC`,
      )
      .all() as Array<{ id: string; name: string; role: string; last_seen_at: string | null }>;
    const now = Date.now();
    return {
      members: rows.map((r) => {
        const ts = r.last_seen_at ? Date.parse(r.last_seen_at) : 0;
        const isOnline = Number.isFinite(ts) && ts > 0 && now - ts <= 5 * 60_000;
        return { ...r, is_online: isOnline };
      }),
    };
  });

  // 成员管理（仅 admin）
  app.get('/api/members', async (req) => {
    if (req.member.role !== 'admin') throw new HttpError(403, 'forbidden', '仅管理员可查看成员列表');
    const rows = getDb()
      .prepare(
        `SELECT id, name, role, joined_at, is_active, created_at, updated_at
           FROM members WHERE deleted_at IS NULL ORDER BY joined_at ASC`,
      )
      .all();
    return { members: rows };
  });

  app.post('/api/members', async (req, reply) => {
    if (req.member.role !== 'admin') throw new HttpError(403, 'forbidden', '仅管理员可添加成员');

    const body = z
      .object({
        name: z.string().min(1).max(32),
        role: z.enum(['admin', 'member']).default('member'),
      })
      .safeParse(req.body);
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.message);

    const apiKey = generateApiKey();
    const id = randomUUID();
    const ts = nowIso();

    getDb()
      .prepare(
        `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, 1, ?, ?)`,
      )
      .run(id, body.data.name, hashKey(apiKey), body.data.role, ts, ts, ts);

    reply.code(201);
    // 明文 Key 只在创建时返回一次，服务端只存哈希
    return { id, name: body.data.name, role: body.data.role, api_key: apiKey, warning: '此 Key 仅显示一次，请立即保存' };
  });

  app.delete('/api/members/:id', async (req) => {
    if (req.member.role !== 'admin') throw new HttpError(403, 'forbidden', '仅管理员可吊销成员');
    const { id } = req.params as { id: string };
    if (id === req.member.id) throw new HttpError(400, 'invalid', '不能吊销自己的 Key');

    const ts = nowIso();
    const info = getDb()
      .prepare(`UPDATE members SET is_active = 0, deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL`)
      .run(ts, ts, id);

    if (info.changes === 0) throw new HttpError(404, 'not_found', '成员不存在');
    return { id, revoked: true, note: '请同时移除该成员的组网设备（方案 4.2 规范 8）' };
  });

  // 管理员修改成员信息 / 暂停或恢复访问（不删数据）
  app.patch('/api/members/:id', async (req) => {
    if (req.member.role !== 'admin') throw new HttpError(403, 'forbidden', '仅管理员可修改成员');
    const { id } = req.params as { id: string };
    const body = z
      .object({
        name: z.string().min(1).max(32).optional(),
        role: z.enum(['admin', 'member']).optional(),
        is_active: z.boolean().optional(),
      })
      .safeParse(req.body);
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.message);
    if (id === req.member.id && body.data.is_active === false) {
      throw new HttpError(400, 'invalid', '不能暂停自己的账号');
    }

    const sets: string[] = [];
    const vals: unknown[] = [];
    if (body.data.name !== undefined) {
      sets.push('name = ?');
      vals.push(body.data.name);
    }
    if (body.data.role !== undefined) {
      sets.push('role = ?');
      vals.push(body.data.role);
    }
    if (body.data.is_active !== undefined) {
      sets.push('is_active = ?');
      vals.push(body.data.is_active ? 1 : 0);
    }
    if (sets.length === 0) throw new HttpError(400, 'invalid_body', '未提供可更新字段');

    const ts = nowIso();
    sets.push('updated_at = ?');
    vals.push(ts, id);

    const info = getDb()
      .prepare(`UPDATE members SET ${sets.join(', ')} WHERE id = ? AND deleted_at IS NULL`)
      .run(...vals);
    if (info.changes === 0) throw new HttpError(404, 'not_found', '成员不存在');
    return { id, updated: true, ...body.data };
  });

  // 管理员轮换/重置成员 API Key（旧 Key 立即失效，成员历史数据全保留）
  app.post('/api/members/:id/rotate-key', async (req) => {
    if (req.member.role !== 'admin') throw new HttpError(403, 'forbidden', '仅管理员可重置成员 Key');
    const { id } = req.params as { id: string };

    const apiKey = generateApiKey();
    const ts = nowIso();
    const info = getDb()
      .prepare(`UPDATE members SET api_key_hash = ?, is_active = 1, updated_at = ? WHERE id = ? AND deleted_at IS NULL`)
      .run(hashKey(apiKey), ts, id);

    if (info.changes === 0) throw new HttpError(404, 'not_found', '成员不存在');
    return { id, api_key: apiKey, rotated_at: ts, warning: '旧 Key 已立即失效，请将新 Key 发给对应成员' };
  });

  // 管理员专属：家庭账单整合汇总（仅管理员主动开启汇总视图时调用，普通成员不可见）
  app.get('/api/admin/family-transactions', async (req) => {
    if (req.member.role !== 'admin') {
      throw new HttpError(403, 'forbidden', '仅管理员可查看家庭整合账单');
    }
    const db = getDb();
    const byMember = db
      .prepare(
        `SELECT m.id AS member_id, m.name AS member_name,
                COALESCE(SUM(CASE WHEN t.type = 'expense' THEN t.amount ELSE 0 END), 0) AS expense,
                COALESCE(SUM(CASE WHEN t.type = 'income' THEN t.amount ELSE 0 END), 0) AS income,
                COUNT(t.id) AS count
           FROM members m
      LEFT JOIN transactions t
             ON t.owner_id = m.id AND t.deleted_at IS NULL AND t.confirm_status = 'confirmed'
          WHERE m.deleted_at IS NULL
       GROUP BY m.id, m.name
       ORDER BY m.joined_at ASC`,
      )
      .all() as Array<{ member_id: string; member_name: string; expense: number; income: number; count: number }>;

    const recent = db
      .prepare(
        `SELECT t.id, t.owner_id, m.name AS owner_name, t.amount, t.type, t.category, t.note, t.occurred_at
           FROM transactions t
           JOIN members m ON m.id = t.owner_id
          WHERE t.deleted_at IS NULL AND t.confirm_status = 'confirmed'
       ORDER BY t.occurred_at DESC
          LIMIT 100`,
      )
      .all();

    const totalExpense = byMember.reduce((s, r) => s + r.expense, 0);
    const totalIncome = byMember.reduce((s, r) => s + r.income, 0);
    return { total_expense: totalExpense, total_income: totalIncome, by_member: byMember, rows: recent };
  });

  // 自动化规则引擎手动触发（重算目标进度 + 扫描临期订阅/证件）
  app.post('/api/rules/run', async () => runAutomationRules());

  // 个人 AI 周报手动生成（严格只汇总当前请求成员的私有数据）
  // 周报落库即为快照：默认返回已有原文；只有显式 force=true（用户点「生成本周」）才按本周最新数据重算。
  app.post('/api/reports/generate', async (req) => {
    const body = (req.body ?? {}) as { force?: unknown };
    return generateWeeklyReportForMember(req.member, { force: body.force === true });
  });

  // 个人 AI 月度深度洞察（严格只汇总当前请求成员的私有数据）
  app.post('/api/reports/monthly', async (req) => generateMonthlyInsightForMember(req.member));

  // 快递单号主动识别快递公司并尝试抓取最新物流轨迹（可选回写 packages 表）
  const tracking = new Map<string,{until:number; result:Record<string,unknown>}>();
  app.post('/api/packages/track', async (req) => {
    const body = z
      .object({
        tracking_no: z.string().trim().min(5).max(40),
        package_id: z.string().optional(),
      })
      .safeParse(req.body);
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.message);

    const no = body.data.tracking_no;
    const cacheKey = JSON.stringify([req.member.id,body.data.package_id,no]);
    const cached = tracking.get(cacheKey);
    if (cached && cached.until>Date.now()) return {...cached.result,cached:true};
    if (!hitRateLimit('tracking:'+req.member.id,6)) {
      throw new HttpError(429,'rate_limited','每分钟最多查询六次新轨迹，请稍后再试');
    }
    const comNames: Record<string, string> = {
      shunfeng: '顺丰速运', zhongtong: '中通快递', yuantong: '圆通速递', yunda: '韵达快递',
      shentong: '申通快递', jtexpress: '极兔速递', jd: '京东物流', ems: '邮政EMS',
      youzhengguonei: '中国邮政', debangwuliu: '德邦快递', cainiao: '菜鸟速递',
    };

    let comCode = '';
    let carrierName = '';
    let latestInfo = '';
    let status: 'in_transit' | 'pickup' | 'delivered' = 'in_transit';
    let traces: Array<{ time: string; context: string }> = [];

    try {
      const autoRes = await fetch(
        `https://www.kuaidi100.com/autonumber/autoComNum?text=${encodeURIComponent(no)}`,
        { headers: { 'User-Agent': 'Mozilla/5.0' }, signal: AbortSignal.timeout(6000) },
      );
      if (autoRes.ok) {
        const autoJson = (await autoRes.json()) as { auto?: Array<{ comCode?: string }> };
        comCode = autoJson.auto?.[0]?.comCode ?? '';
        carrierName = comNames[comCode] ?? comCode;
      }
    } catch {
      // 忽略识别超时
    }

    if (comCode) {
      try {
        const qRes = await fetch(
          `https://www.kuaidi100.com/query?type=${encodeURIComponent(comCode)}&postid=${encodeURIComponent(no)}`,
          {
            headers: { 'User-Agent': 'Mozilla/5.0', Referer: 'https://www.kuaidi100.com/' },
            signal: AbortSignal.timeout(7000),
          },
        );
        if (qRes.ok) {
          const qJson = (await qRes.json()) as {
            status?: string;
            state?: string;
            message?: string;
            data?: Array<{ ftime?: string; time?: string; context?: string }>;
          };
          if (Array.isArray(qJson.data) && qJson.data.length > 0) {
            traces = qJson.data.slice(0, 6).map((d) => ({
              time: d.ftime ?? d.time ?? '',
              context: d.context ?? '',
            }));
            latestInfo = `${traces[0]!.time} ${traces[0]!.context}`.trim();
            const txt = traces[0]!.context;
            if (qJson.state === '3' || /已签收|签收人/.test(txt)) {
              status = 'delivered';
            } else if (/已入柜|已放入|请取件|待取件|已到达.*驿站|已存入/.test(txt)) {
              status = 'pickup';
            }
          }
        }
      } catch {
        // 忽略查询风控或超时
      }
    }

    if (!latestInfo) {
      latestInfo = carrierName
        ? `已识别为「${carrierName}」（部分快递需手机号验证，可点击外部链接查详情）`
        : '暂未匹配到公开轨迹，可点击下方外部链接直接查询';
    }

    if (body.data.package_id && traces.length>0) {
      const ts = nowIso();
      getDb()
        .prepare(
          `UPDATE packages
              SET carrier = COALESCE(NULLIF(?, ''), carrier),
                  status = ?,
                  notes = ?,
                  updated_at = ?
            WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
        )
        .run(carrierName, status, latestInfo.slice(0, 120), ts, body.data.package_id, req.member.id);
    }

    const result = {
      tracking_no: no,
      com_code: comCode,
      carrier: carrierName,
      status,
      latest_info: latestInfo,
      traces,
      query_url: `https://m.kuaidi100.com/result.jsp?nu=${encodeURIComponent(no)}`,
    };
    if (tracking.size>=128) tracking.delete(tracking.keys().next().value!);
    tracking.set(cacheKey,{until:Date.now()+(traces.length ? 600000 : 60000), result});
    return result;
  });

  await registerBriefingRoutes(app);
  await registerMediaRoutes(app);
  registerImportRoutes(app);
  registerRecurringRoutes(app);
  await registerGeoRoutes(app);
  await registerPlaceRoutes(app);
  await registerRecognizeRoutes(app);
  registerKitchenRoutes(app);
  registerAiRoutes(app);
  registerAiSettings(app);
  registerExportRoutes(app);
  await registerResourceRoutes(app);
  registerActions(app);

  return app;
}

export { bootstrapAdmin };
