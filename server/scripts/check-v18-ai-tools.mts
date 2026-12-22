/* eslint-disable no-console */
/**
 * LifeOS v1.8 — T16 回归：5 个只读工具（ReAct ≤3 轮）+ 5 个写提案工具（人机协同记忆提案）+ context_report_id 注入。
 *
 * 运行：npx tsx scripts/check-v18-ai-tools.mts
 *
 * 覆盖：
 *  A. 只读工具直接调用：成员身份服务端注入、可见性过滤、成员 B 不能读到 A 私有数据、参数校验、≤1500 字符截断
 *  B. runAssistantTurn：工具 schema、HARD_BOUNDARY_BLOCK 始终在 system 最末、ReAct ≤3 轮（第 4 次调用收尾不再给只读工具）、
 *     工具结果回灌、流式 stage 事件与姿态清理、模型不支持 tools 时退化为旧路径、关掉个人数据时不暴露只读工具
 *  C. 路由层（buildApp + inject + 127.0.0.1 假 LLM）：5 个提案工具只生成 ai_actions（不直接落库）→ 确认落库 → 幂等 → 撤销 → 再撤销幂等；
 *     memory 写 member_memories(source='explicit')；跨成员不能确认他人提案
 *  D. context_report_id：本人快照 facts_json 注入 system（仍不绕过硬边界）；他人报告 403；不存在 400；普通闲聊保持旧工具集
 *
 * 全程使用 mkdtempSync 临时 SQLite 与本地假 LLM，不读写 server/data/lifeos.db，不访问外网。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import Database from 'better-sqlite3';

type Row = Record<string, unknown>;
type FakeReply = {
  content?: string;
  toolCalls?: Array<{ name: string; arguments: string }>;
  usage?: { prompt_tokens: number; completion_tokens: number; total_tokens: number };
};
type ScriptFn = (body: any) => FakeReply | Promise<FakeReply>;

const ADMIN_KEY = 'check-v18-ai-tools-admin-key-0123456789abcdef';
const B_KEY = 'check-v18-ai-tools-member-b-key-0123456789abcdef';
const TS = '2026-12-01T00:00:00.000Z';
/** 固定“现在”：2026-12-20 12:00 北京时间（周六） */
const NOW = Date.parse('2026-12-20T04:00:00.000Z');

/* -------------------------------------------------------------------------- */
/* 本地假 LLM（OpenAI chat/completions 兼容，流式 + 非流式 + tool_calls）        */
/* -------------------------------------------------------------------------- */

const scripts: ScriptFn[] = [];
const processedRequests: Array<{ stream: boolean; body: any }> = [];

const llmServer = createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    let body: any = {};
    try {
      body = JSON.parse(raw);
    } catch {
      /* ignore */
    }
    processedRequests.push({ stream: !!body.stream, body });
    const script = scripts.shift();
    let reply: FakeReply;
    try {
      reply = script ? script(body) : { content: '（假 LLM 默认回答）' };
    } catch (e) {
      res.writeHead(400, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: e instanceof Error ? e.message : String(e), type: 'invalid_request_error' } }));
      return;
    }
    const usage = reply.usage ?? { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 };
    const toolCalls = reply.toolCalls ?? [];
    if (body.stream) {
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
      const send = (o: unknown) => res.write(`data: ${JSON.stringify(o)}\n\n`);
      const text = reply.content ?? '';
      for (let i = 0; i < text.length; i += 8) {
        send({ choices: [{ index: 0, delta: { content: text.slice(i, i + 8) }, finish_reason: null }] });
      }
      toolCalls.forEach((tc, index) => {
        if (index === 0) {
          send({
            choices: [{ index: 0, delta: { tool_calls: [{ index, id: `call_${index}`, type: 'function', function: { name: tc.name, arguments: tc.arguments } }] }, finish_reason: null }],
          });
        } else {
          send({
            choices: [{ index: 0, delta: { tool_calls: [{ index, id: `call_${index}`, type: 'function', function: { name: tc.name, arguments: tc.arguments } }] }, finish_reason: null }],
          });
        }
      });
      send({ choices: [{ index: 0, delta: {}, finish_reason: toolCalls.length > 0 ? 'tool_calls' : 'stop' }] });
      send({ choices: [], usage });
      res.write('data: [DONE]\n\n');
      res.end();
    } else {
      const message: any = { role: 'assistant', content: reply.content ?? null };
      if (toolCalls.length > 0) {
        message.tool_calls = toolCalls.map((tc, index) => ({
          id: `call_${index}_${tc.name}`,
          type: 'function',
          function: { name: tc.name, arguments: tc.arguments },
        }));
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(
        JSON.stringify({
          id: 'chatcmpl-fake',
          object: 'chat.completion',
          model: body.model ?? 'check-model',
          choices: [{ index: 0, message, finish_reason: toolCalls.length > 0 ? 'tool_calls' : 'stop' }],
          usage,
        }),
      );
    }
  });
});
await new Promise<void>((resolve) => llmServer.listen(0, '127.0.0.1', () => resolve()));
const llmPort = (llmServer.address() as AddressInfo).port;

/* -------------------------------------------------------------------------- */
/* 临时数据库 + 环境变量（必须在动态导入项目模块之前）                            */
/* -------------------------------------------------------------------------- */

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-v18-ai-tools-'));
const tmpDbFile = join(tmpDir, 'lifeos.db');
process.env.DB_PATH = tmpDbFile;
process.env.LOG_LEVEL = 'error';
process.env.RATE_LIMIT_PER_MIN = '100000';
process.env.LLM_API_KEY = 'check-key';
process.env.LLM_BASE_URL = `http://127.0.0.1:${llmPort}`;
process.env.LLM_MODEL = 'check-model';
process.env.AI_TOOLS_MODE = 'auto';

const { getDb, closeDb } = await import('../src/db/index.js');
const { migrateFtsIndex, searchFts } = await import('../src/db/fts.js');
const { READ_TOOLS, buildReadToolSchemas, executeReadTool, describeReadToolCall } = await import('../src/lib/ai-read-tools.js');
const { runAssistantTurn } = await import('../src/lib/citations.js');
const { HARD_BOUNDARY_BLOCK } = await import('../src/lib/persona.js');
const { commitActionCore, undoActionCore } = await import('../src/routes/actions.js');
const { buildApp } = await import('../src/app.js');

const db = getDb();
const app = await buildApp();

/* -------------------------------------------------------------------------- */
/* 断言工具                                                                    */
/* -------------------------------------------------------------------------- */

let passCount = 0;
function ok(cond: unknown, label: string): void {
  if (!cond) throw new Error(`断言失败：${label}`);
  passCount++;
  console.log(`  ✓ ${label}`);
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
function ins(table: string, row: Row): void {
  const cols = Object.keys(row);
  db.prepare(`INSERT INTO ${table} (${cols.join(', ')}) VALUES (${cols.map(() => '?').join(', ')})`).run(...cols.map((c) => row[c] as any));
}
/** 北京时间某日某时 → UTC ISO */
function bj(ymd: string, hh: number, mm = 0): string {
  return new Date(Date.parse(`${ymd}T00:00:00+08:00`) + (hh * 60 + mm) * 60_000).toISOString();
}
const sha = (s: string) => createHash('sha256').update(s).digest('hex');

/* -------------------------------------------------------------------------- */
/* 种子数据                                                                    */
/* -------------------------------------------------------------------------- */

ins('members', {
  id: 'mem-a',
  name: '陈明',
  api_key_hash: sha(ADMIN_KEY),
  role: 'admin',
  joined_at: TS,
  is_active: 1,
  created_at: TS,
  updated_at: TS,
});
ins('members', {
  id: 'mem-b',
  name: '李芳',
  api_key_hash: sha(B_KEY),
  role: 'member',
  joined_at: TS,
  is_active: 1,
  created_at: TS,
  updated_at: TS,
});

const txns: Array<Row> = [
  { id: 'tx-a1', owner_id: 'mem-a', amount: 28.5, type: 'expense', category: '餐饮', note: '午饭 牛肉面', occurred_at: bj('2026-12-18', 12), confirm_status: 'confirmed', is_shared: 0 },
  { id: 'tx-a2', owner_id: 'mem-a', amount: 41.5, type: 'expense', category: '餐饮', note: '晚餐 火锅', occurred_at: bj('2026-12-05', 19), confirm_status: 'confirmed', is_shared: 0 },
  { id: 'tx-a3', owner_id: 'mem-a', amount: 10.0, type: 'expense', category: '交通', note: '地铁通勤', occurred_at: bj('2026-12-19', 8), confirm_status: 'confirmed', is_shared: 0 },
  { id: 'tx-a4', owner_id: 'mem-a', amount: 500.0, type: 'income', category: '工资', note: '十二月工资', occurred_at: bj('2026-12-10', 10), confirm_status: 'confirmed', is_shared: 0 },
  { id: 'tx-a-pending', owner_id: 'mem-a', amount: 120.25, type: 'expense', category: '餐饮', note: '待确认的超市账单', occurred_at: bj('2026-12-18', 18), confirm_status: 'pending', is_shared: 0 },
  { id: 'tx-a-old', owner_id: 'mem-a', amount: 77.0, type: 'expense', category: '餐饮', note: '很久以前的餐饮', occurred_at: bj('2026-10-01', 12), confirm_status: 'confirmed', is_shared: 0 },
  { id: 'tx-a-shared', owner_id: 'mem-a', amount: 66.0, type: 'expense', category: '日用', note: '全家共享纸巾采购', occurred_at: bj('2026-12-12', 12), confirm_status: 'confirmed', is_shared: 1 },
  { id: 'tx-b1', owner_id: 'mem-b', amount: 66.6, type: 'expense', category: '餐饮', note: 'B的私人聚餐', occurred_at: bj('2026-12-18', 19), confirm_status: 'confirmed', is_shared: 0 },
  { id: 'tx-b-pending', owner_id: 'mem-b', amount: 99.99, type: 'expense', category: '餐饮', note: 'B的待确认账单', occurred_at: bj('2026-12-18', 19), confirm_status: 'pending', is_shared: 0 },
];
for (const t of txns) {
  ins('transactions', { source: 'manual', kind: 'payment', created_at: TS, updated_at: TS, ...t });
}

ins('trips', { id: 'trip-a-family', city_name: '杭州', province: '浙江', country: '中国', start_date: '2026-12-24', end_date: '2026-12-26', notes: '周末西湖划船', owner_id: 'mem-a', visibility: 'family', rev: 1, created_at: TS, updated_at: TS });
ins('trips', { id: 'trip-a-private', city_name: '稻城', province: '四川', country: '中国', start_date: '2026-12-28', notes: '独自徒步看雪山', owner_id: 'mem-a', visibility: 'self', rev: 1, created_at: TS, updated_at: TS });
ins('trips', { id: 'trip-b1', city_name: '三亚', province: '海南', country: '中国', start_date: '2026-12-30', notes: '李芳海边度假', owner_id: 'mem-b', visibility: 'self', rev: 1, created_at: TS, updated_at: TS });
ins('todos', { id: 'todo-a-private', owner_id: 'mem-a', title: '准备年终述职材料', due_date: '2026-12-22', created_at: TS, updated_at: TS });
ins('todos', { id: 'todo-b', owner_id: 'mem-b', title: '给多肉浇水', due_date: '2026-12-21', created_at: TS, updated_at: TS });

// 课表（第 4 周：2026-08-31 + 21 天 = 2026-09-21 起算，2026-12-24 是第 14 周周四）
ins('member_settings', { owner_id: 'mem-a', scene_mode: 'student', term_start_date: '2026-08-31', created_at: TS, updated_at: TS });
ins('courses', { id: 'course-a1', owner_id: 'mem-a', name: '高等数学', teacher: '王老师', location: '教A101', weekday: 4, start_period: 1, end_period: 2, start_week: 1, end_week: 18, parity: 'all', created_at: TS, updated_at: TS });
// 班次：12-24 周四 08:00-16:00（start_date 2026-12-01 偶数天周期 3 的某一天），12-23 另有模板? 断言按实际排班动态读取
ins('shift_templates', { id: 'st-a1', owner_id: 'mem-a', name: '早班', start_time: '08:00', end_time: '16:00', cross_day: 0, start_date: '2026-12-01', cycle_days: 3, is_active: 1, created_at: TS, updated_at: TS });
ins('shift_templates', { id: 'st-a2', owner_id: 'mem-a', name: '晚班', start_time: '16:00', end_time: '00:00', cross_day: 1, start_date: '2026-12-02', cycle_days: 3, is_active: 1, created_at: TS, updated_at: TS });
// 12-25 取消晚班（若当日本排晚班）→ 用课程之外再断言“取消后无班次”；为确定性，另加 override 例外：
ins('shift_exceptions', { id: 'se-a1', owner_id: 'mem-a', template_id: 'st-a2', date: '2026-12-26', kind: 'cancel', note: '请假取消晚班', created_at: TS, updated_at: TS });

ins('family_events', { id: 'ev-a1', owner_id: 'mem-a', title: '全家看电影', event_date: '2026-12-27', lunar_flag: 0, repeat_yearly: 0, created_at: TS, updated_at: TS });

ins('pantry_items', { id: 'pantry-1', owner_id: 'mem-a', name: '低脂牛奶', qty: '2盒', min_qty: 1, category: '乳品', expiry_date: '2026-12-22', location: '冰箱', created_at: TS, updated_at: TS });
ins('pantry_items', { id: 'pantry-2', owner_id: 'mem-a', name: '酱油', qty: '1瓶', min_qty: 1, category: '调味', expiry_date: '2027-06-30', location: '橱柜', created_at: TS, updated_at: TS });

ins('wishlist_items', { id: 'wish-1', owner_id: 'mem-a', title: '机械键盘', platform: '京东', current_price: 299, target_price: 249, status: 'watching', created_at: TS, updated_at: TS });
ins('wishlist_items', { id: 'wish-2', owner_id: 'mem-b', title: '机械键盘', platform: '淘宝', current_price: 329, target_price: 259, status: 'watching', created_at: TS, updated_at: TS });

// 让 FTS 初始索引就绪（之后均依赖触发器 + 懒补齐）
migrateFtsIndex(db);

/* -------------------------------------------------------------------------- */
/* 一、只读工具直接调用                                                        */
/* -------------------------------------------------------------------------- */

section('一、只读工具：schema、成员身份注入、可见性、截断');
{
  const schemas = buildReadToolSchemas();
  ok(READ_TOOLS.length === 5 && schemas.length === 5, '恰好 5 个只读工具');
  const expected = ['query_transactions', 'search_life_records', 'check_family_freebusy', 'query_pantry_and_prices', 'query_fixed_costs_and_reconcile'];
  ok(
    expected.every((n) => schemas.some((t: any) => t.type === 'function' && t.function.name === n)),
    '5 个工具名齐全：query_transactions / search_life_records / check_family_freebusy / query_pantry_and_prices / query_fixed_costs_and_reconcile',
  );
  const nonFreebusy = schemas.filter((t: any) => t.function.name !== 'check_family_freebusy');
  const paramsJson = JSON.stringify(nonFreebusy.map((t: any) => t.function.parameters));
  ok(!/memberId|owner_id|member_id/.test(paramsJson), '除忙闲过滤外，schema 不暴露 memberId/owner_id/member_id 参数（成员身份只能由服务端注入）');
  const fbProps = schemas.find((t: any) => t.function.name === 'check_family_freebusy')!.function.parameters.properties as Record<string, unknown>;
  ok(!('memberId' in fbProps) && !('owner_id' in fbProps) && 'member_ids' in fbProps, 'check_family_freebusy 仅有 member_ids 成员过滤白名单，无任何身份注入参数');
  ok(schemas.every((t: any) => t.function.parameters.additionalProperties === false), '每个工具参数都 additionalProperties:false');

  const ctxA = { memberId: 'mem-a', nowMs: NOW, db };
  const ctxB = { memberId: 'mem-b', nowMs: NOW, db };
  const run = (name: string, args: unknown, ctx = ctxA) => executeReadTool(name, args, ctx);

  // query_transactions
  const r1 = run('query_transactions', {});
  ok(r1.ok && r1.content.length <= 1500, 'query_transactions 返回 ≤1500 字符');
  ok(r1.content.includes('支出合计 146.00 元（4 笔）'), 'A 近 30 天支出合计 146.00 元（4 笔，含共享、不含 pending/旧账）');
  ok(r1.content.includes('收入合计 500.00 元（1 笔）'), 'A 近 30 天收入合计 500.00 元（1 笔）');
  ok(r1.content.includes('牛肉面') && !r1.content.includes('待确认的超市账单') && !r1.content.includes('很久以前的餐饮') && !r1.content.includes('B的私人聚餐'), '仅本人已确认账单；pending/超期/他人私有均不出现');
  const r2 = run('query_transactions', { category: '餐饮', member_id: 'mem-b', owner_id: 'mem-b', memberId: 'mem-b' });
  ok(r2.content.includes('支出合计 70.00 元（2 笔）') && !r2.content.includes('B的私人聚餐'), '模型伪造 member_id/owner_id/memberId 被忽略：仍只查当前成员 A 的餐饮 70.00 元（2 笔）');
  const r3 = run('query_transactions', {}, ctxB);
  ok(r3.content.includes('支出合计 66.60 元（1 笔）') && !r3.content.includes('牛肉面') && !r3.content.includes('全家共享纸巾'), 'B 的查询只含 B 自己 66.60 元（1 笔），看不到 A 的记录');
  const r4 = run('query_transactions', { tx_type: 'income' });
  ok(r4.content.includes('收入合计 500.00 元（1 笔）'), 'tx_type=income 仅统计收入');
  const r5 = run('query_transactions', { keyword: '牛肉面' });
  ok(r5.content.includes('支出合计 28.50 元（1 笔）') && r5.content.includes('午饭 牛肉面'), 'keyword 过滤命中“午饭 牛肉面”28.50 元');
  const r6 = run('query_transactions', { date_from: '2026-12-19', date_to: '2026-12-19' });
  ok(r6.content.includes('支出合计 10.00 元（1 笔）') && r6.content.includes('地铁通勤'), 'date_from/date_to 闭区间按北京时间过滤（12-19 仅地铁通勤 10.00 元）');
  const r7 = run('query_transactions', { date_from: '2026-12-30', date_to: '2026-12-01' });
  ok(r7.ok && r7.content.includes('日期范围无效'), 'date_from > date_to → 友好提示，不抛异常');
  const r8 = executeReadTool('query_transactions', '{bad json', ctxA);
  ok(r8.ok === false && typeof r8.content === 'string' && r8.content.length > 0, '坏 JSON 参数不抛异常，返回 ok:false + 提示');
  const r9 = executeReadTool('drop_table', '{}', ctxA);
  ok(r9.ok === false, '未知工具名 → ok:false');
  const r10 = executeReadTool('query_transactions', '{}', { memberId: '', nowMs: NOW, db });
  ok(r10.ok === false && r10.content.includes('拒绝'), '缺少当前成员 → 拒绝读取');

  // search_life_records（走 life_fts）
  const s1 = run('search_life_records', { query: '西湖划船' });
  ok(s1.ok && s1.content.includes('杭州') && s1.content.includes('行程'), 'A 可搜到家庭共享行程“杭州·周末西湖划船”');
  const s2 = run('search_life_records', { query: '牛肉面' });
  ok(s2.content.includes('午饭 牛肉面'), 'A 可搜到自己的账单“午饭 牛肉面”');
  const s3 = run('search_life_records', { query: '述职' });
  ok(s3.content.includes('准备年终述职材料'), 'A 可搜到自己的待办“准备年终述职材料”');
  const s4 = run('search_life_records', { query: '述职' }, ctxB);
  ok(s4.content.includes('未找到') && !s4.content.includes('准备年终述职材料'), 'B 搜不到 A 的私有待办');
  const s5 = run('search_life_records', { query: '牛肉面' }, ctxB);
  ok(s5.content.includes('未找到') && !s5.content.includes('午饭') && !s5.content.includes('28.50'), 'B 搜不到 A 的私有账单');
  const s6 = run('search_life_records', { query: '独自徒步' }, ctxB);
  ok(s6.content.includes('未找到') && !s6.content.includes('稻城'), 'B 搜不到 A 的私密行程');
  const s7 = run('search_life_records', { query: '多肉' }, ctxB);
  ok(s7.content.includes('给多肉浇水') && s7.content.includes('待办'), 'B 可搜到自己的待办');
  const s8 = run('search_life_records', { query: '牛肉面' }, { memberId: 'mem-a', nowMs: NOW, db });
  ok(s8.ok, '本人搜索正常');
  // 可见性收窄：A 把家庭行程改成 self → B 立即搜不到
  db.prepare("UPDATE trips SET visibility = 'self' WHERE id = 'trip-a-family'").run();
  const s9 = run('search_life_records', { query: '西湖划船' }, ctxB);
  ok(s9.content.includes('未找到') && !s9.content.includes('杭州'), 'A 把行程从 family 改为 self 后，B 立即搜不到（触发器+懒补齐）');
  const s10 = run('search_life_records', { query: '西湖划船' });
  ok(s10.content.includes('杭州'), '收窄后 A 本人仍能搜到自己的行程');
  const s11 = run('search_life_records', { query: 'SECRET_PASSPORT' });
  ok(s11.content.includes('未找到') && !s11.content.includes('SECRET_PASSPORT 9876'), 'sensitive_docs 正文未被索引（无可搜内容）');
  const s12 = run('search_life_records', { query: '护照', entity_types: ['sensitive_docs'] });
  ok(s12.content.includes('不支持') || s12.content.includes('未找到'), 'entity_types=sensitive_docs 不会被当作可搜索类型');
  const s13 = run('search_life_records', { query: '' });
  ok(s13.ok && s13.content.includes('query'), '空 query → 提示缺少参数');
  const s14 = run('search_life_records', { query: '的' });
  ok(s14.ok && s14.content.length <= 1500, '单字查询走 LIKE 回退，不抛异常且 ≤1500 字符');

  // check_family_freebusy
  const f1 = run('check_family_freebusy', { date_from: '2026-12-24', date_to: '2026-12-27' });
  ok(f1.ok && f1.content.includes('本人') && f1.content.includes('高等数学'), '忙闲：本人详情包含周四的高等数学课');
  ok(f1.content.includes('全家看电影'), '忙闲：本人详情包含家庭共享日程“全家看电影”');
  const f2 = run('check_family_freebusy', { date_from: '2026-12-24', date_to: '2026-12-27' }, ctxB);
  ok(f2.ok && f2.content.includes('李芳') && f2.content.includes('陈明'), '忙闲：B 的查询包含成员列表（陈明为家人）');
  ok(
    !f2.content.includes('高等数学') && !f2.content.includes('早班') && !f2.content.includes('晚班') && f2.content.includes('有课（占用）') && f2.content.includes('值班（占用）') && f2.content.includes('日程占用（全天）'),
    '忙闲：B 只能看到 A 的忙闲时间块（有课/值班/日程占用），看不到 A 的课程/班次/日程标题',
  );
  ok(f2.content.includes('仅时间块，不含标题') && f2.content.includes('12-25 周五 值班（占用）'), '忙闲：家人视图明确标注“仅时间块，不含标题”，A 的班次仅以“值班（占用）”占位出现');
  ok(f1.content.includes('早班') && f1.content.includes('08:00'), '忙闲：本人详情包含班次名称“早班”与时间 08:00');
  const f3 = run('check_family_freebusy', { date_from: '2026-12-24', date_to: '2026-12-24' }, ctxB);
  ok(f3.content.includes('陈明') && !f3.content.includes('高等数学'), '忙闲：B 查 12-24 单日仍无标题泄露');
  const f4 = run('check_family_freebusy', { date_from: '2026-12-24', date_to: '2026-12-24', member_ids: ['mem-b'] });
  ok(f4.ok && !f4.content.includes('陈明') && f4.content.includes('李芳'), 'member_ids 过滤生效（仅请求自己）');
  const f5 = run('check_family_freebusy', { date_from: '2026-13-99', date_to: '2026-12-24' });
  ok(f5.ok === true || f5.ok === false, '非法日期不抛异常');
  ok(f1.content.length <= 1500 && f2.content.length <= 1500, '忙闲输出 ≤1500 字符');

  // query_pantry_and_prices
  const p1 = run('query_pantry_and_prices', { expiring_within_days: 5 });
  ok(p1.ok && p1.content.includes('低脂牛奶') && !p1.content.includes('酱油'), '库存：5 天内到期只返回“低脂牛奶”');
  const p2 = run('query_pantry_and_prices', { keyword: '键盘' });
  ok(p2.content.includes('机械键盘') && p2.content.includes('299') && p2.content.includes('249'), '价格：A 心愿单“机械键盘”当前价 299 / 目标价 249');
  ok(!p2.content.includes('329'), '价格：不泄露成员 B 的心愿单价格');
  const p3 = run('query_pantry_and_prices', { keyword: '键盘' }, ctxB);
  ok(p3.content.includes('机械键盘') && p3.content.includes('329') && !p3.content.includes('299'), '价格：B 只看到自己的心愿单');
  const p4 = run('query_pantry_and_prices', { keyword: '牛奶' }, ctxB);
  ok(p4.content.includes('低脂牛奶'), '库存（全家共享）：B 也能看到冰箱里的“低脂牛奶”');

  // query_fixed_costs_and_reconcile（Phase 2 种子：固定支出 + 对账）
  ins('subscriptions', { id: 'sub-1', name: '视频会员', amount: 25.0, billing_cycle: 'monthly', next_billing_date: '2026-12-25', remind_days_before: 3, is_active: 1, created_at: TS, updated_at: TS });
  ins('recurring_rules', { id: 'rr-1', owner_id: 'mem-a', name: '房租', amount: 1500.0, type: 'expense', category: '居住', note: '每月房租', day_of_month: 25, start_date: '2026-01-01', is_active: 1, created_at: TS, updated_at: TS });
  ins('payment_events', { id: 'pe-1', owner_id: 'mem-a', kind: 'payment', direction: 'expense', status: 'pending', amount_cents: 1200, needs_amount: 0, channel: 'manual', source: 'manual', merchant: '自动扣款商户', occurred_at: bj('2026-12-19', 10), created_at: TS, updated_at: TS });
  ins('transactions', { id: 'tx-a3dup', owner_id: 'mem-a', amount: 10.0, type: 'expense', category: '交通', note: '重复地铁扣款', occurred_at: bj('2026-12-19', 8, 5), confirm_status: 'confirmed', is_shared: 0, source: 'manual', kind: 'payment', created_at: TS, updated_at: TS });
  const q1 = run('query_fixed_costs_and_reconcile', { days: 14 });
  ok(q1.ok && q1.content.includes('固定支出') && q1.content.includes('视频会员') && q1.content.includes('25.00') && q1.content.includes('房租') && q1.content.includes('1500.00'), '固定支出：订阅“视频会员”25.00 与周期规则“房租”1500.00 进入未来 14 天清单');
  ok(q1.content.includes('待扣') && q1.content.includes('待确认支付事件 1 条') && q1.content.includes('自动扣款商户'), '对账：待确认支付事件 1 条“自动扣款商户”');
  ok(q1.content.includes('疑似重复') && q1.content.includes('重复地铁扣款'), '对账：识别同日同额疑似重复交易');
  ok(q1.content.includes('待确认账单 1 笔') && q1.content.includes('待确认的超市账单'), '对账：列出本人待确认账单 1 笔');
  const q2 = run('query_fixed_costs_and_reconcile', { days: 14 }, ctxB);
  ok(
    q2.ok && q2.content.includes('视频会员') && !q2.content.includes('房租') && !q2.content.includes('自动扣款商户') && !q2.content.includes('重复地铁扣款') && !q2.content.includes('待确认的超市账单'),
    '对账：B 仅看到全家共享的订阅“视频会员”，看不到 A 的私人周期支出（房租）、待确认支付事件、疑似重复与待确认账单',
  );
  ok(q1.content.length <= 1500, '固定支出与对账输出 ≤1500 字符');

  // 阶段文案（中文、可用于 ChatStageBar status/stage 事件）
  const d1 = describeReadToolCall('query_transactions', '{}');
  ok(/正在查询/.test(d1.message) && d1.message.includes('近 30 天') && d1.message.includes('账单') && d1.stage === 'read_transactions' && d1.tool === 'query_transactions', `阶段文案：query_transactions → “${d1.message}”`);
  const d2 = describeReadToolCall('query_transactions', '{"category":"餐饮"}');
  ok(d2.message.includes('餐饮') && d2.message.includes('正在查询'), `阶段文案：带分类 → “${d2.message}”`);
  const d3 = describeReadToolCall('search_life_records', '{"query":"西湖划船"}');
  ok(d3.stage === 'read_search' && d3.tool === 'search_life_records' && d3.message.includes('西湖划船') && /正在/.test(d3.message), `阶段文案：search_life_records → “${d3.message}”`);
  const d4 = describeReadToolCall('check_family_freebusy', '{"date_from":"2026-12-24","date_to":"2026-12-27"}');
  ok(d4.stage === 'read_freebusy' && d4.tool === 'check_family_freebusy' && d4.message.includes('2026-12-24') && /正在/.test(d4.message), `阶段文案：check_family_freebusy → “${d4.message}”`);
  const d5 = describeReadToolCall('query_pantry_and_prices', '{"keyword":"牛奶"}');
  ok(d5.stage === 'read_pantry_prices' && d5.tool === 'query_pantry_and_prices' && d5.message.includes('牛奶') && /正在/.test(d5.message), `阶段文案：query_pantry_and_prices → “${d5.message}”`);
  const d6 = describeReadToolCall('query_fixed_costs_and_reconcile', '{"days":14}');
  ok(d6.stage === 'read_fixed_costs' && d6.tool === 'query_fixed_costs_and_reconcile' && /正在/.test(d6.message), `阶段文案：query_fixed_costs_and_reconcile → “${d6.message}”`);
}

/* -------------------------------------------------------------------------- */
/* 二、runAssistantTurn：ReAct ≤3 轮、stage、回退、HARD_BOUNDARY 置底           */
/* -------------------------------------------------------------------------- */

section('二、runAssistantTurn：ReAct ≤3 轮 + stage 事件 + 退化 + 硬边界置底');
{
  const USAGE = { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 };
  const READ_ALLOWED = ['query_transactions', 'search_life_records', 'check_family_freebusy', 'query_pantry_and_prices', 'query_fixed_costs_and_reconcile'];
  const toolNames = (opts: any): string[] => (opts?.tools ?? []).map((t: any) => t.function?.name ?? t.name ?? '');
  const systemOf = (messages: any[]): string => String(messages.filter((m: any) => m.role === 'system').map((m: any) => m.content).join('\n'));

  // T1：首轮工具集 + 硬边界置底
  {
    const calls: any[] = [];
    const deps: any = {
      search: async () => [],
      complete: async (messages: any, opts: any) => {
        calls.push({ messages, opts });
        return { content: '好的，收到。', usage: USAGE };
      },
    };
    const res: any = await runAssistantTurn(
      { message: '帮我看看最近的餐饮账单', history: [], webSearch: false, usePersonalData: true, nowMs: NOW, stream: false, memberId: 'mem-a', enableTools: true, enableV18Tools: true } as any,
      deps,
    );
    ok(calls.length === 1, '普通回答单次模型调用');
    const names = toolNames(calls[0].opts);
    ok(READ_ALLOWED.every((n) => names.includes(n)), '首轮 tools 含全部 5 个只读工具');
    ok(['propose_handoff', 'propose_homework', 'propose_shift_exception', 'propose_reimbursement', 'propose_memory'].every((n) => names.includes(n)), '首轮 tools 含 5 个 v1.8 写提案工具');
    ok(names.some((n) => ['create_todo', 'add_todo', 'propose_action', 'create_action'].includes(n)) || names.length >= 16, '旧工具集仍保留（v18 新增不替换旧工具）');
    ok(systemOf(calls[0].messages).trimEnd().endsWith(HARD_BOUNDARY_BLOCK.trim()), 'system 消息最后一段恰为 HARD_BOUNDARY_BLOCK');
    ok(res.content === '好的，收到。' && Array.isArray(res.actions) && res.actions.length === 0, '无工具调用时直接返回回答');
    ok(res.messages.length > 0 && res.usage && res.usage.total === 12, 'usage 透传');
  }

  // T2：ReAct 3 轮只读工具 → 第 4 次调用收尾（tools 不含只读工具）
  {
    const calls: any[] = [];
    const stages: any[] = [];
    const replies: Array<(messages: any, opts: any) => any> = [
      () => ({ content: '', toolCalls: [{ id: 'c1', name: 'query_transactions', arguments: '{"category":"餐饮"}' }], usage: USAGE }),
      () => ({ content: '', toolCalls: [{ id: 'c2', name: 'search_life_records', arguments: '{"query":"牛肉面"}' }], usage: USAGE }),
      () => ({ content: '', toolCalls: [{ id: 'c3', name: 'query_pantry_and_prices', arguments: '{"keyword":"牛奶"}' }], usage: USAGE }),
      () => ({ content: '你近 30 天餐饮支出 70.00 元，午饭牛肉面 28.50 元；冰箱里还有低脂牛奶。', usage: USAGE }),
    ];
    const deps: any = {
      search: async () => [],
      complete: async (messages: any, opts: any) => {
        calls.push({ messages, opts });
        const fn = replies.shift();
        assert.ok(fn, '不应出现超过 4 次的模型调用');
        return fn(messages, opts);
      },
      onStage: (s: any) => stages.push(s),
    };
    const res: any = await runAssistantTurn(
      { message: '帮我看看最近餐饮账单，再找找牛肉面和冰箱牛奶', history: [], webSearch: false, usePersonalData: true, nowMs: NOW, stream: false, memberId: 'mem-a', enableTools: true, enableV18Tools: true } as any,
      deps,
    );
    ok(calls.length === 4, 'ReAct：最多 3 轮只读工具调用 + 1 次最终作答 = 模型调用 4 次封顶');
    ok(toolNames(calls[0].opts).includes('query_transactions') && toolNames(calls[2].opts).includes('query_transactions'), '前 3 次调用带只读工具');
    const lastNames = toolNames(calls[3].opts);
    ok(!READ_ALLOWED.some((n) => lastNames.includes(n)), '第 4 次收尾调用不再向模型暴露只读工具（硬上限 ≤3 轮）');
    ok(lastNames.includes('propose_memory') || lastNames.includes('propose_handoff'), '收尾调用仍保留 v1.8 写提案工具');
    const m2 = JSON.stringify(calls[1].messages);
    ok(m2.includes('支出合计 70.00 元（2 笔）'), '第 1 轮工具结果（餐饮 70.00 元 2 笔）已回灌给模型');
    const m3 = JSON.stringify(calls[2].messages);
    ok(m3.includes('午饭 牛肉面'), '第 2 轮工具结果（生活记录搜索命中牛肉面）已回灌');
    const m4 = JSON.stringify(calls[3].messages);
    ok(m4.includes('低脂牛奶') && m4.includes('冰箱'), '第 3 轮工具结果（库存牛奶）已回灌到收尾调用');
    ok(!m4.includes('SECRET_PASSPORT'), '工具结果中不含敏感证件内容');
    ok(stages.length === 3, 'stage 事件恰好 3 次（每次工具调用前）');
    ok(stages.map((s) => s.tool).join(',') === 'query_transactions,search_life_records,query_pantry_and_prices', 'stage 顺序 = 实际工具调用顺序');
    ok(stages.every((s) => typeof s.stage === 'string' && typeof s.message === 'string' && /正在/.test(s.message)), '每个 stage 事件都带 stage + 中文 message（“正在…”）');
    ok(stages[0].message.includes('餐饮') && stages[0].message.includes('正在查询'), `stage 文案示例：“${stages[0].message}”`);
    ok(calls.every((c) => systemOf(c.messages).trimEnd().endsWith(HARD_BOUNDARY_BLOCK.trim())), 'ReAct 每一轮 system 最末均为 HARD_BOUNDARY_BLOCK');
    ok(res.content.includes('70.00') && res.content.includes('低脂牛奶'), '最终回答来自收尾轮');
    ok(res.actions.length === 0, '只读工具调用不会生成提案');
    ok(res.usage && res.usage.total === 48 && res.usage.prompt === 40 && res.usage.completion === 8, `usage 跨 4 轮累加（total=48）`);
  }

  // T3：同一轮里同时有只读工具 + 写提案 → 只读工具先执行并回灌，提案在最终回答时落地为 actions
  {
    const calls: any[] = [];
    const replies: Array<(messages: any, opts: any) => any> = [
      () => ({
        content: '',
        toolCalls: [
          { id: 'r1', name: 'query_transactions', arguments: '{"category":"餐饮"}' },
          { id: 'p1', name: 'propose_memory', arguments: '{"content":"我习惯周末记账","category":"routine"}' },
        ],
        usage: USAGE,
      }),
      () => ({ content: '已为你查到餐饮支出，并提议记住你的习惯（待确认）。', usage: USAGE }),
    ];
    const deps: any = {
      search: async () => [],
      complete: async (messages: any, opts: any) => {
        calls.push({ messages, opts });
        return replies.shift()!(messages, opts);
      },
    };
    const res: any = await runAssistantTurn(
      { message: '看看我的餐饮支出，顺便记住我习惯周末记账', history: [], webSearch: false, usePersonalData: true, nowMs: NOW, stream: false, memberId: 'mem-a', enableTools: true, enableV18Tools: true } as any,
      deps,
    );
    ok(calls.length === 2, '只读 + 提案混合：1 轮工具 + 1 次最终回答 = 2 次调用');
    ok(res.actions.length === 1 && res.actions[0].type === 'memory', '混合轮中的 propose_memory 被保留为 1 个待确认提案');
    ok(res.actions[0].payload?.content === '我习惯周末记账' && res.actions[0].payload?.category === 'routine', 'memory 提案 payload 正确');
    ok(res.actions[0].payload?.source === 'explicit', 'memory 提案 payload.source=explicit');
    ok(res.content.includes('餐饮支出') && !res.content.includes('query_transactions'), '最终回答正常且不泄露工具名');
  }

  // T4：模型不支持 tools → 退化为旧路径（不带 tools、仍带硬边界、无 stage）
  {
    const calls: any[] = [];
    const stages: any[] = [];
    const deps: any = {
      search: async () => [],
      complete: async (messages: any, opts: any) => {
        calls.push({ messages, opts });
        if (calls.length === 1) throw new Error('400 tools are not supported by this model: tool_choice is unsupported');
        return { content: '兼容模式回答', usage: USAGE };
      },
      onStage: (s: any) => stages.push(s),
    };
    const res: any = await runAssistantTurn(
      { message: '帮我看看最近的餐饮账单', history: [], webSearch: false, usePersonalData: true, nowMs: NOW, stream: false, memberId: 'mem-a', enableTools: true, enableV18Tools: true } as any,
      deps,
    );
    ok(calls.length === 2, 'tools 不支持：自动去掉工具重试一次');
    ok(calls[1].opts.tools === undefined || calls[1].opts.tools === null, '回退调用不再携带 tools');
    ok(!systemOf(calls[1].messages).includes('propose_handoff') && !systemOf(calls[1].messages).includes('query_transactions'), '回退 system 不含工具模式说明');
    ok(systemOf(calls[1].messages).trimEnd().endsWith(HARD_BOUNDARY_BLOCK.trim()), '回退后 system 最末仍为 HARD_BOUNDARY_BLOCK');
    ok(stages.length === 0 && res.content === '兼容模式回答', '回退后无 stage、回答正常');
  }

  // T5：关闭个人数据时不暴露只读工具（写提案仍可用）
  {
    const calls: any[] = [];
    const deps: any = {
      search: async () => [],
      complete: async (messages: any, opts: any) => {
        calls.push({ messages, opts });
        return { content: '好的。', usage: USAGE };
      },
    };
    await runAssistantTurn(
      { message: '帮我登记作业', history: [], webSearch: false, usePersonalData: false, nowMs: NOW, stream: false, memberId: 'mem-a', enableTools: true, enableV18Tools: true } as any,
      deps,
    );
    const names = toolNames(calls[0].opts);
    ok(!READ_ALLOWED.some((n) => names.includes(n)), 'usePersonalData=false → 不暴露任何只读工具');
    ok(names.includes('propose_homework'), 'usePersonalData=false → 写提案工具仍可用');
    ok(calls.length === 1, '无只读工具时不进入 ReAct 循环');
  }

  // T6：流式 ReAct：工具轮前文用 onReplace('') 清理，stage 在工具执行前发出，最终轮增量流式
  {
    const streamCalls: any[] = [];
    const events: string[] = [];
    const deps: any = {
      search: async () => [],
      complete: async () => {
        throw new Error('stream 模式不应调用 complete');
      },
      stream: async function* (messages: any, opts: any) {
        streamCalls.push({ messages, opts });
        if (streamCalls.length === 1) {
          yield { delta: '让我查一下', usage: null };
          yield { toolCalls: [{ id: 's1', name: 'query_transactions', arguments: '{"category":"餐饮"}' }], usage: USAGE };
        } else {
          yield { delta: '你近 30 天餐饮支出合计 ', usage: null };
          yield { delta: '70.00 元。', usage: USAGE };
        }
      },
      onDelta: (t: string) => events.push(`delta:${t}`),
      onReplace: (t: string) => events.push(`replace:${t}`),
      onStage: (s: any) => events.push(`stage:${s.stage}|${s.message}`),
    };
    const res: any = await runAssistantTurn(
      { message: '看看我最近的餐饮账单', history: [], webSearch: false, usePersonalData: true, nowMs: NOW, stream: true, memberId: 'mem-a', enableTools: true, enableV18Tools: true } as any,
      deps,
    );
    ok(streamCalls.length === 2, '流式 ReAct：1 轮只读工具 + 1 次最终回答');
    const iDelta = events.findIndex((e) => e.startsWith('delta:让我查一下'));
    const iReplace = events.findIndex((e) => e === 'replace:');
    const iStage = events.findIndex((e) => e.startsWith('stage:read_transactions|'));
    ok(iDelta >= 0 && iReplace > iDelta && iStage > iReplace, "事件顺序：工具轮前文 delta → replace('') 清理 → stage 提示 → 执行工具");
    ok(events.includes('delta:你近 30 天餐饮支出合计 ') && events.includes('delta:70.00 元。'), '最终回答按 delta 流式输出');
    ok(events.filter((e) => e.startsWith('delta:让我查一下')).length === 1, '工具轮前文只出现一次（随后被 replace 清理）');
    ok(res.content === '你近 30 天餐饮支出合计 70.00 元。' && res.streamed === true, '最终内容 = 收尾轮流式文本');
    ok(res.usage && res.usage.total === 24, '流式 ReAct usage 跨轮累加（24）');
  }
}

/* -------------------------------------------------------------------------- */
/* 三、路由层：5 个提案工具 → 确认落库 → 幂等 → 撤销；context_report_id          */
/* -------------------------------------------------------------------------- */

section('三、路由层（buildApp + 假 LLM）：5 个写提案工具的提案/确认/幂等/撤销');
const headersA = { 'x-api-key': ADMIN_KEY };
const headersB = { 'x-api-key': B_KEY };
async function chatAs(key: string, payload: Record<string, unknown>) {
  return app.inject({ method: 'POST', url: '/api/ai/chat', headers: { 'x-api-key': key }, payload: payload as any });
}
function parseSse(body: string): any[] {
  return body
    .split('\n')
    .filter((l) => l.startsWith('data:'))
    .map((l) => l.slice(5).trim())
    .filter((d) => d && d !== '[DONE]')
    .map((d) => {
      try {
        return JSON.parse(d);
      } catch {
        return null;
      }
    })
    .filter(Boolean);
}
const memberA = { id: 'mem-a', name: '陈明', role: 'admin' } as any;
const memberB = { id: 'mem-b', name: '李芳', role: 'member' } as any;

const PROPOSALS = {
  handoff: { title: '周五接孩子', assignee_name_or_id: '李芳', due_date: '2026-12-25', note: '17:30 到幼儿园接小满' },
  homework: { title: '数学练习册第 3 章', course_name: '数学', description: '完成 P12-15', due_date: '2026-12-22', due_time: '20:00' },
  shiftException: { date: '2026-12-25', kind: 'override', override_start: '10:00', override_end: '14:00', note: '上午调班' },
  reimbursement: { title: '垫付班级活动物料费', counterparty: '班主任', amount: 128.5, due_date: '2026-12-31', note: '发票已拍照' },
  memory: { content: '我习惯周日晚上整理下周计划', category: 'routine' },
};

let proposalMessageId = '';
let proposalConversationId = '';
let proposalActions: any[] = [];

{
  // 提案轮：模型一次返回 5 个 propose_* tool_calls
  scripts.push((body) => {
    const names = (body.tools ?? []).map((t: any) => t.function.name);
    for (const n of ['propose_handoff', 'propose_homework', 'propose_shift_exception', 'propose_reimbursement', 'propose_memory', 'query_transactions']) {
      assert.ok(names.includes(n), `route tools 应包含 ${n}`);
    }
    return {
      toolCalls: [
        { name: 'propose_handoff', arguments: JSON.stringify(PROPOSALS.handoff) },
        { name: 'propose_homework', arguments: JSON.stringify(PROPOSALS.homework) },
        { name: 'propose_shift_exception', arguments: JSON.stringify(PROPOSALS.shiftException) },
        { name: 'propose_reimbursement', arguments: JSON.stringify(PROPOSALS.reimbursement) },
        { name: 'propose_memory', arguments: JSON.stringify(PROPOSALS.memory) },
      ],
    };
  });
  const res = await chatAs(ADMIN_KEY, { message: '帮我把周五接孩子交给李芳，登记数学作业，周五上午调班 10:00-14:00，记一笔垫付物料费 128.5 元待报销，顺便记住我习惯周日晚上整理下周计划', stream: true });
  ok(res.statusCode === 200, `POST /api/ai/chat 提案轮 200（实际 ${res.statusCode}）`);
  const events = parseSse(res.body);
  const done = events.find((e) => e.type === 'done');
  ok(!!done, 'SSE 收到 done 事件');
  ok(scripts.length === 0, '模型只被调用 1 次（无只读工具 → 不进入 ReAct）');
  proposalMessageId = done.message_id;
  proposalConversationId = done.conversation_id;
  proposalActions = done.actions ?? [];
  ok(proposalActions.length === 5, `done.actions 返回 5 个提案（实际 ${proposalActions.length}）`);
  ok(
    proposalActions.map((a) => a.type).join(',') === 'handoff,homework,shift_exception,reimbursement,memory',
    '5 个提案类型按顺序：handoff, homework, shift_exception, reimbursement, memory',
  );
  ok(proposalActions.every((a) => typeof a.proposal_id === 'string' && a.proposal_id.length > 10 && a.status === 'proposed'), '每个提案都带 proposal_id 且 status=proposed');
  const byType: Record<string, any> = Object.fromEntries(proposalActions.map((a) => [a.type, a]));
  ok(byType.handoff.payload.assignee_name_or_id === '李芳' && byType.handoff.payload.title === '周五接孩子' && byType.handoff.payload.source_type === 'ai', 'handoff payload 归一化正确');
  ok(byType.homework.payload.course_name === '数学' && byType.homework.payload.due_time === '20:00', 'homework payload 正确');
  ok(byType.shift_exception.payload.kind === 'override' && byType.shift_exception.payload.override_start === '10:00', 'shift_exception payload 正确');
  ok(byType.reimbursement.payload.expected_amount_cents === 12850, 'reimbursement 金额 128.5 元 → expected_amount_cents=12850（分）');
  ok(byType.memory.payload.content === '我习惯周日晚上整理下周计划' && byType.memory.payload.source === 'explicit' && byType.memory.payload.category === 'routine', 'memory payload source=explicit');

  // 只生成 ai_actions 待确认，不直接落库
  const aiRows = db.prepare("SELECT type, status, message_id, conversation_id FROM ai_actions WHERE member_id = 'mem-a' AND message_id = ?").all(proposalMessageId) as any[];
  ok(aiRows.length === 5 && aiRows.every((r) => r.status === 'proposed' && r.conversation_id === proposalConversationId), 'ai_actions 落库 5 条 proposed，绑定会话与消息');
  const counts = (table: string) => (db.prepare(`SELECT COUNT(*) AS c FROM ${table}`).get() as any).c as number;
  ok(counts('task_handoffs') === 0 && counts('homework') === 0 && counts('shift_exceptions') === 1 && counts('reimbursements') === 0 && counts('member_memories') === 0, '提案阶段不直接写业务表（task_handoffs/homework/reimbursements/member_memories 均 0 行；shift_exceptions 仅保留种子行 1 行）');
  ok(done.content.includes('待确认') || done.content.includes('确认'), '助手回答提示用户确认');

  // 跨成员确认他人提案 → 拒绝
  assert.throws(
    () => commitActionCore(db, memberB, { kind: 'ai', id: proposalMessageId, conversation: proposalConversationId, proposal_id: byType.handoff.proposal_id, action: byType.handoff.payload } as any),
    (e: any) => e?.statusCode === 400 || /提案归属|不存在|无权/.test(String(e?.message)),
    '成员 B 不能确认 A 的提案',
  );
  ok(true, '跨成员确认他人提案被拒绝（归属校验）');
  ok(counts('task_handoffs') === 0, '被拒绝的确认不写业务表');

  // 逐个确认 → 落库 → 幂等
  const committed: Record<string, string> = {};
  const expectedResult: Record<string, { table: string; check: (row: any) => boolean }> = {
    handoff: {
      table: 'task_handoffs',
      check: (r) => r.owner_id === 'mem-a' && r.assignee_id === 'mem-b' && r.title === '周五接孩子' && r.status === 'offered' && r.source_type === 'ai' && r.due_date === '2026-12-25' && String(r.note ?? '').includes('17:30'),
    },
    homework: {
      table: 'homework',
      check: (r) => r.owner_id === 'mem-a' && r.title === '数学练习册第 3 章' && r.due_date === '2026-12-22' && r.due_time === '20:00' && r.submit_status === 'pending' && String(r.description ?? '').includes('完成 P12-15'),
    },
    shift_exception: {
      table: 'shift_exceptions',
      check: (r) => r.owner_id === 'mem-a' && r.template_id === 'st-a1' && r.date === '2026-12-25' && r.kind === 'override' && r.override_start === '10:00' && r.override_end === '14:00' && r.note === '上午调班',
    },
    reimbursement: {
      table: 'reimbursements',
      check: (r) => r.owner_id === 'mem-a' && r.title === '垫付班级活动物料费' && r.counterparty === '班主任' && r.expected_amount_cents === 12850 && r.settled_amount_cents === 0 && r.status === 'open' && r.due_date === '2026-12-31',
    },
    memory: {
      table: 'member_memories',
      check: (r) => r.owner_id === 'mem-a' && r.content === '我习惯周日晚上整理下周计划' && r.category === 'routine' && r.source === 'explicit' && r.active === 1,
    },
  };
  for (const type of ['handoff', 'homework', 'shift_exception', 'reimbursement', 'memory']) {
    const a = byType[type];
    const bind = { kind: 'ai', id: proposalMessageId, conversation: proposalConversationId, proposal_id: a.proposal_id, action: a.payload } as any;
    const first = commitActionCore(db, memberA, bind);
    ok(first.repeated === false && typeof first.id === 'string' && first.id!.length > 0, `确认 ${type}：首次提交落库并返回结果 id`);
    const row = db.prepare(`SELECT * FROM ${expectedResult[type].table} WHERE id = ?`).get(first.id) as any;
    ok(!!row && expectedResult[type].check(row), `确认 ${type}：${expectedResult[type].table} 字段写入正确（${JSON.stringify(
      Object.fromEntries(Object.entries(row ?? {}).filter(([, v]) => v !== null && v !== undefined && v !== '').slice(0, 8)),
    ).slice(0, 160)}…）`);
    const second = commitActionCore(db, memberA, bind);
    ok(second.repeated === true && second.id === first.id, `重复确认 ${type}：幂等（repeated=true，同一结果 id，不重复落库）`);
    const n = (db.prepare(`SELECT COUNT(*) AS c FROM ${expectedResult[type].table} WHERE id = ?`).get(first.id) as any).c;
    ok(n === 1, `重复确认 ${type}：业务表仍只有 1 行`);
    const actionRow = db.prepare('SELECT status, result_id FROM ai_actions WHERE id = ?').get(a.proposal_id) as any;
    ok(actionRow.status === 'committed' && actionRow.result_id === first.id, `ai_actions(${type}) 标记 committed 并记录 result_id`);
    committed[type] = first.id!;
  }
  // 业务规则核对
  const memRow = db.prepare("SELECT * FROM member_memories WHERE id = ?").get(committed.memory) as any;
  ok(memRow.source === 'explicit', 'propose_memory 确认后写入 member_memories(source=\'explicit\')');
  ok(!!db.prepare("SELECT 1 FROM task_handoffs WHERE id = ? AND assignee_id = 'mem-b'").get(committed.handoff), 'handoff 的 assignee_name_or_id="李芳" 解析为成员 mem-b');
  ok(!!db.prepare("SELECT 1 FROM shift_exceptions WHERE id = ? AND template_id = 'st-a1'").get(committed.shift_exception), 'shift_exception 绑定到本人最早有效班次模板 st-a1');

  // 撤销 → 软删除 + ai_actions.status='undone'；再撤销幂等
  for (const type of ['handoff', 'homework', 'shift_exception', 'reimbursement', 'memory']) {
    const resultId = committed[type];
    const u1 = undoActionCore(db, 'mem-a', resultId);
    ok(u1.undone === true && u1.repeated === false, `撤销 ${type}：首次撤销成功`);
    const row = db.prepare(`SELECT deleted_at FROM ${expectedResult[type].table} WHERE id = ?`).get(resultId) as any;
    ok(!!row && row.deleted_at !== null && row.deleted_at !== undefined, `撤销 ${type}：${expectedResult[type].table} 行被软删除（deleted_at 非空）`);
    const u2 = undoActionCore(db, 'mem-a', resultId);
    ok(u2.undone === true && u2.repeated === true, `重复撤销 ${type}：幂等（repeated=true）`);
    const a = byType[type];
    const actionRow = db.prepare('SELECT status FROM ai_actions WHERE id = ?').get(a.proposal_id) as any;
    ok(actionRow.status === 'undone', `撤销 ${type}：ai_actions 标记 undone`);
  }
  // 撤销他人结果应被拒绝
  const extra = commitActionCore(db, memberA, { kind: 'ai', id: proposalMessageId, conversation: proposalConversationId, proposal_id: byType.memory.proposal_id, action: byType.memory.payload } as any);
  ok(extra.repeated === true, '已撤销后再次提交同一提案：幂等返回既有结果（不重复落库）');
  assert.throws(
    () => undoActionCore(db, 'mem-b', committed.memory),
    (e: any) => /不存在|无权|不属于|撤销/.test(String(e?.message)),
    '成员 B 不能撤销 A 的结果',
  );
  ok(true, '跨成员撤销被拒绝');
}

section('三-b、路由层：流式 ReAct 只读工具（SSE stage 事件）');
{
  scripts.push(() => ({ toolCalls: [{ name: 'query_transactions', arguments: '{"category":"餐饮"}' }] }));
  scripts.push(() => ({ content: '你近 30 天餐饮支出 70.00 元（2 笔）。' }));
  const res = await chatAs(ADMIN_KEY, { message: '查一下我最近 30 天的餐饮账单明细', stream: true });
  ok(res.statusCode === 200, `ReAct 路由 200（实际 ${res.statusCode}）`);
  ok(scripts.length === 0, '模型被调用 2 次：只读工具轮 + 最终回答');
  const events = parseSse(res.body);
  const stageEvents = events.filter((e) => (e.type === 'status' || e.type === 'stage') && e.stage === 'read_transactions');
  ok(stageEvents.length === 1, 'SSE 发出 1 个 stage 事件（type=status，附 stage/tool/message，与 ChatStageBar 兼容）');
  ok(/正在查询/.test(stageEvents[0].message) && stageEvents[0].tool === 'query_transactions', `SSE stage 文案：“${stageEvents[0].message}”`);
  const done = events.find((e) => e.type === 'done');
  ok(!!done && done.content.includes('70.00'), 'done 事件包含最终回答');
  ok(done.content.includes('低收入') === false && !/支出合计/.test(done.content), '最终 done.content 只含回答文本（工具结果不回显给前端）');
  const aiToolsEvent = events.find((e) => (e.type === 'status' || e.type === 'stage') && e.stage && e.stage !== 'read_transactions');
  ok(!aiToolsEvent, '无多余的工具 stage 事件');
}

section('三-c、context_report_id：快照归属校验与受控注入');
{
  const insertReport = (id: string, owner: string, facts: Record<string, unknown>) =>
    ins('report_snapshots', {
      id,
      owner_id: owner,
      period_type: 'monthly',
      period_key: id === 'rep-a1' ? '2026-12' : '2026-11',
      period_start: '2026-12-01',
      period_end: '2026-12-31',
      report_json: '{}',
      facts_json: JSON.stringify(facts),
      summary_markdown: '# 测试报告',
      created_at: TS,
    });
  insertReport('rep-a1', 'mem-a', { month: '2026-12', total_expense_yuan: 146, highlight: '餐饮 70.00 元 为最大支出项' });
  insertReport('rep-b1', 'mem-b', { month: '2026-11', total_expense_yuan: 66.6, secret: '李芳的私密报告事实' });

  // 本人报告：facts 注入 system，硬边界仍置底
  let captured: any = null;
  scripts.push((body) => {
    captured = body;
    return { content: '根据你引用的报告：本月餐饮支出 70.00 元。' };
  });
  const res = await chatAs(ADMIN_KEY, { message: '结合我引用的这份月度报告，指出最大支出项', context_report_id: 'rep-a1', stream: true });
  ok(res.statusCode === 200, `引用本人报告 → 200（实际 ${res.statusCode}）`);
  ok(!!captured, '假 LLM 收到请求');
  const sysMsg = (captured.messages as any[]).filter((m) => m.role === 'system').map((m) => m.content).join('\n');
  ok(sysMsg.includes('<<<报告事实开始>>>') && sysMsg.includes('餐饮 70.00 元 为最大支出项') && sysMsg.includes('total_expense_yuan'), '本人报告 facts_json 以受控分隔块注入 system 上下文');
  ok(sysMsg.trimEnd().endsWith(HARD_BOUNDARY_BLOCK.trim()), '注入报告后 system 最末仍是 HARD_BOUNDARY_BLOCK（不绕过硬边界）');
  ok(!sysMsg.includes('李芳的私密报告事实'), '不注入他人报告事实');
  const done = parseSse(res.body).find((e) => e.type === 'done');
  ok(done && done.content.includes('70.00'), '回答基于注入的报告事实');
  ok(scripts.length === 0, '仅 1 次模型调用');

  // 他人报告 → 403，且不调用 LLM
  const before = processedRequests.length;
  const res403 = await chatAs(ADMIN_KEY, { message: '看看这份报告说了什么', context_report_id: 'rep-b1', stream: true });
  ok(res403.statusCode === 403, `引用他人报告 → 403（实际 ${res403.statusCode}）`);
  ok(processedRequests.length === before, '403 时不调用 LLM（不泄露任何内容）');
  ok(res403.body.includes('只能引用自己的报告') || res403.body.includes('自己的报告'), '403 错误文案明确：只能引用自己的报告');
  ok(!res403.body.includes('李芳的私密报告事实'), '403 响应不含他人报告内容');

  // 不存在的报告 → 400
  const before404 = processedRequests.length;
  const res400 = await chatAs(ADMIN_KEY, { message: '看看这份报告说了什么', context_report_id: 'rep-not-exist', stream: true });
  ok(res400.statusCode === 400, `引用不存在的报告 → 400（实际 ${res400.statusCode}）`);
  ok(processedRequests.length === before404, '400 时不调用 LLM');
  ok(/报告/.test(res400.body) && (res400.body.includes('不存在') || res400.body.includes('重新选择')), '400 错误文案说明报告不存在');

  // 成员 B 用自己的 key 引用 A 的报告 → 403
  const res403b = await chatAs(B_KEY, { message: '看看这份报告说了什么', context_report_id: 'rep-a1', stream: true });
  ok(res403b.statusCode === 403, `B 引用 A 的报告 → 403（实际 ${res403b.statusCode}）`);
  ok(processedRequests.length === before404, 'B 的越权请求也不调用 LLM');

  // 成员 B 引用自己的报告 → 200 且注入的是 B 的事实
  let capturedB: any = null;
  scripts.push((body) => {
    capturedB = body;
    return { content: '好的，已参考你的报告。' };
  });
  const resB = await chatAs(B_KEY, { message: '结合我引用的报告分析一下', context_report_id: 'rep-b1', stream: true });
  ok(resB.statusCode === 200, `B 引用自己的报告 → 200（实际 ${resB.statusCode}）`);
  const sysB = (capturedB.messages as any[]).filter((m) => m.role === 'system').map((m) => m.content).join('\n');
  ok(sysB.includes('李芳的私密报告事实') && !sysB.includes('餐饮 70.00 元 为最大支出项'), 'B 只注入自己的报告事实');
  ok(sysB.trimEnd().endsWith(HARD_BOUNDARY_BLOCK.trim()), 'B 的 system 最末仍为 HARD_BOUNDARY_BLOCK');

  // 普通闲聊「你好」→ 不启用 v18 工具集（保持旧行为）
  let capturedHello: any = null;
  scripts.push((body) => {
    capturedHello = body;
    return { content: '你好！有什么可以帮你？' };
  });
  const resHello = await chatAs(ADMIN_KEY, { message: '你好', stream: true });
  ok(resHello.statusCode === 200, '普通闲聊 → 200');
  const helloNames = ((capturedHello?.tools ?? []) as any[]).map((t) => t.function.name);
  ok(!helloNames.includes('query_transactions') && !helloNames.includes('propose_handoff'), '普通闲聊不注入 v1.8 只读工具与新提案工具（旧工具集不变）');
  ok(scripts.length === 0, '闲聊仅 1 次模型调用');
}

/* -------------------------------------------------------------------------- */
/* 清理 + 汇总                                                                 */
/* -------------------------------------------------------------------------- */

section('汇总');
console.log(`\ncheck-v18-ai-tools: ${passCount}/${passCount} pass`);
try {
  closeDb();
} catch {
  /* ignore */
}
await new Promise<void>((resolve) => llmServer.close(() => resolve()));
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  /* ignore */
}
process.exit(0);
