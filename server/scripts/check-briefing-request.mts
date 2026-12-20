/**
 * 1.4.8 回归：POST /api/briefings/generate 的地区字段容错（npx tsx scripts/check-briefing-request.mts）
 *
 * 现场问题：手机端定位只拿到坐标（逆地理失败）时 RegionOption.cityQuery / province 为空串，
 * 旧代码把 `city: ""`、`province: ""` 原样发出，服务端 zod `.min(1)` 整单 400 invalid_body。
 * 修复后：空串 / 空白 / null 等同于未传，trim 后回退到成员设置的 weather_*，正常生成简报。
 *
 * 离线检测：截断全局 fetch（所有外部抓取立即失败），LLM 不配置，走 fallback 简报，不触网。
 */
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-brief-req-'));
process.env['DB_PATH'] = join(tmp, 'brief-req.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-brief-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '我';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];
globalThis.fetch = (async () => {
  throw new Error('offline-check');
}) as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

const ADMIN = 'admin-key-for-brief-check-0123456789abcdef';
const H = { 'x-api-key': ADMIN, 'content-type': 'application/json' };
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;
const now = new Date().toISOString();
db.prepare(
  `INSERT INTO member_settings (owner_id, weather_city, weather_province, weather_district, created_at, updated_at)
   VALUES (?, 'Chengdu', '四川', '简阳', ?, ?)
   ON CONFLICT(owner_id) DO UPDATE SET weather_city='Chengdu', weather_province='四川', weather_district='简阳'`,
).run(adminId, now, now);

const generate = (payload: Record<string, unknown>) =>
  app.inject({ method: 'POST', url: '/api/briefings/generate', headers: H, payload });

// 1) 现场复现：空串 city / province（旧版 1.4.7 及以前就是这样被 400 拒绝的）
const empty = await generate({ city: '', province: '', district: '', force: true, include_ai_deals: false, news_count: 6 });
const emptyBody = empty.body ? empty.json() : ({} as any);
expect('空串 city/province 不再 400，返回 200 且有简报', empty.statusCode === 200 && Boolean(emptyBody.briefing), `status=${empty.statusCode} body=${empty.body.slice(0, 200)}`);
expect('未出现 invalid_body 校验错误', emptyBody?.error !== 'invalid_body', JSON.stringify(emptyBody?.error ?? '').slice(0, 200));

// 2) 空串时回退到成员设置 weather_*（不沿用空字符串）
expect('region_used.city 回退为成员设置 Chengdu', emptyBody?.briefing?.region_used?.city === 'Chengdu', JSON.stringify(emptyBody?.briefing?.region_used));
expect('region_used.province 回退为成员设置 四川', emptyBody?.briefing?.region_used?.province === '四川', JSON.stringify(emptyBody?.briefing?.region_used));

// 3) 纯空白 / null 同样视为未传
const blank = await generate({ city: '   ', province: '  ', district: null, force: true, include_ai_deals: false, news_count: 6 });
expect('空白与 null 也按未传处理并回退到设置', blank.statusCode === 200 && blank.json()?.briefing?.region_used?.city === 'Chengdu', `status=${blank.statusCode}`);

// 4) 显式传入的非空地区仍优先于成员设置（原行为不变）
const explicit = await generate({ city: 'Beijing', province: '北京', district: '朝阳', force: true, include_ai_deals: false, news_count: 6 });
const explicitBody = explicit.body ? explicit.json() : ({} as any);
expect('显式 city/province/district 仍优先', explicit.statusCode === 200 && explicitBody?.briefing?.region_used?.city === 'Beijing' && explicitBody?.briefing?.region_used?.province === '北京', JSON.stringify(explicitBody?.briefing?.region_used));

const failed = checks.filter((c) => !c.ok).length;
console.log(`\n${checks.length - failed}/${checks.length} passed`);
await app.close();
closeDb();
process.exit(failed ? 1 : 0);
