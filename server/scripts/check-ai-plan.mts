/**
 * LifeOS 1.4.7「AI 助手增强」验收脚本 C：AI 规划（POST /api/ai/plan）+ 场景白名单 + 配额 + 路由层。
 *
 * 运行（任选其一）：
 *   cd server && npx tsx scripts/check-ai-plan.mts
 *   npx tsc -p .check-build/tsconfig.json && node .check-build/out/scripts/check-ai-plan.mjs
 * （沙箱里若 esbuild 子进程被禁，可用第二种 tsc 编译成 JS 后 node 运行；脚本本身不依赖 schema.sql 路径）
 *
 * 覆盖点（契约 §6.5）：
 *   1. 场景推断：meal / budget / week 关键词、显式 scene 优先、meal 先于 budget；
 *   2. §6.3 常量：PLAN_SCENES / PLAN_ALLOWED_ACTIONS / PLAN_SCENE_HINT / PLAN_INSTRUCTIONS 关键约束；
 *   3. finalizeAssistantText 在 allowedActionTypes 下过滤：budget 场景 shopping 被拒（type_not_allowed）；
 *      文本块路径 + toolCalls 路径；知识问句守卫只在未传 allowedActionTypes 时生效；
 *   4. runAssistantTurn + fake deps：多提案（假设可独立调用）、allowedActionTypes → tools schema、
 *      extraSystemBlocks/personalContext 进 system、history 顺序、stream（onDelta/onReplace）；
 *   5. quota：getQuotaSummary 含 chat/recognize/plan；plan 锁与 chat 锁互不阻塞、同组重入 429 busy；
 *   6. HTTP 路由层：未配置 503 llm_not_configured；chat 非流式响应字段/落库 feature='chat' 兼容；
 *      plan 非流式 / SSE（meta→delta→replace→done，feature:'plan'、scene、feature 列、ai_actions 提案落库、
 *      历史带入、显式 scene 覆盖、AI_TOOLS_MODE=off 不发 tools、401 映射中文引导、400 校验、会话列表 quota）。
 */
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type ActionType = import('../src/lib/citations.js').ActionType;
type TurnInput = import('../src/lib/citations.js').AssistantTurnInput;
type TurnDeps = import('../src/lib/citations.js').AssistantTurnDeps;
type LlmToolCall = import('../src/lib/llm.js').LlmToolCall;

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-ai-plan-'));
const dbPath = join(tmpDir, 'ai-plan.db');

// 必须在 import config.ts 之前设置；清空可能从 server/.env 读到的大模型/密钥/限额材料，下面按用例覆盖 env 对象
process.env['DB_PATH'] = dbPath;
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-ai-plan-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LLM_API_KEY'] = '';
process.env['LLM_BASE_URL'] = '';
process.env['LLM_MODEL'] = '';
process.env['LIFEOS_SECRET_KEY'] = '';
process.env['AI_FEATURE_TOKEN_LIMITS'] = '';
process.env['AI_TOOLS_MODE'] = 'auto';
process.env['AI_WINDOW_HOURS'] = '5';
process.env['AI_WINDOW_TOKEN_LIMIT'] = '5000000';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');
const { withQuota, getQuotaSummary } = await import('../src/lib/quota.js');
const { HttpError } = await import('../src/lib/sync.js');
const { PLAN_SCENES, PLAN_ALLOWED_ACTIONS, PLAN_SCENE_HINT, PLAN_INSTRUCTIONS, resolvePlanScene } = await import(
  '../src/lib/ai-plan.js'
);
const { finalizeAssistantText, runAssistantTurn, TOOL_MODE_INSTRUCTIONS } = await import('../src/lib/citations.js');
const { resetLlmLayerForTests } = await import('../src/lib/llm.js');

let passed = 0;
const failures: string[] = [];

function section(title: string): void {
  console.log(`\n== ${title}`);
}

async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg}`);
  }
}

async function expectHttpError(
  fn: () => unknown | Promise<unknown>,
  status: number,
  code: string,
  msgPart?: string,
): Promise<void> {
  let caught: unknown = null;
  try {
    await fn();
  } catch (err) {
    caught = err;
  }
  assert.ok(caught, `预期抛 HttpError(${status}, ${code})，但没有抛错`);
  assert.ok(caught instanceof HttpError, `预期 HttpError，实际：${String(caught)}`);
  assert.equal(caught.statusCode, status, `statusCode 应为 ${status}，实际 ${caught.statusCode}`);
  assert.equal(caught.code, code, `code 应为 ${code}，实际 ${caught.code}`);
  if (msgPart) assert.ok(caught.message.includes(msgPart), `message 应含「${msgPart}」，实际「${caught.message}」`);
}

// ============================================================================
// 固定时间 + 测试素材
// ============================================================================
/** 北京时间 2026-12-20 13:00（年底，便于给 todo 写 12-25 / 12-31 这类未来绝对日期） */
const NOW = Date.parse('2026-12-20T05:00:00.000Z');

const SNAPSHOT = '【生活数据快照·测试】\n- 购物清单｜共 1 项\n  · 鸡蛋 × 3';

const MEAL_REPLY =
  '**结论**\n今晚推荐番茄炒蛋和清炒时蔬。\n\n' +
  '**依据**\n购物清单里有鸡蛋 × 3，番茄和青菜需要购买。\n\n' +
  '**行动清单**\n1. 买番茄 2 个；\n2. 买青菜 1 把。\n\n' +
  ':::action {"type":"shopping","title":"番茄","qty":"2 个"}:::\n' +
  ':::action {"type":"shopping","title":"青菜","qty":"1 把"}:::\n' +
  ':::action {"type":"todo","title":"不该出现的待办","due_date":"2026-12-31"}:::\n' +
  ':::action {"type":"wishlist","title":"机械键盘"}:::\n';

const BUDGET_REPLY =
  '**结论**\n本月餐饮开销偏高，外卖是主要超支来源。\n\n' +
  '**依据**\n账本显示本月餐饮占比较高（数据来自测试上游的固定回复）。\n\n' +
  '**行动清单**\n1. 设置下月餐饮预算；\n2. 复盘本周外卖订单。\n\n' +
  ':::action {"type":"todo","title":"设置下月餐饮预算","due_date":"2026-12-31"}:::\n' +
  ':::action {"type":"todo","title":"复盘本周外卖订单","due_date":"2026-12-25"}:::\n' +
  ':::action {"type":"shopping","title":"外卖","qty":"1 个"}:::\n';

const WEEK_REPLY =
  '**结论**\n本周先保考试复习，其余任务延后。\n\n' +
  '**依据**\n待办里有高数复习，考试在下周。\n\n' +
  '**行动清单**\n1. 周五前复习高数第三章。\n\n' +
  ':::action {"type":"todo","title":"周五前复习高数第三章","due_date":"2026-12-25"}:::\n' +
  ':::action {"type":"shopping","title":"咖啡","qty":"2 盒"}:::\n';

const CHAT_REPLY = '你好，我是 LifeOS 助手。';

function plannedReply(userText: string): string {
  if (userText.includes('今晚吃什么')) return MEAL_REPLY;
  if (userText.includes('超支')) return BUDGET_REPLY;
  if (userText.includes('计划') || userText.includes('安排')) return WEEK_REPLY;
  return CHAT_REPLY;
}

// ============================================================================
// 本机临时 OpenAI 兼容上游（流式 / 非流式 / 401）
// ============================================================================
type CapturedReq = { url: string; auth: string; body: Record<string, any> };
let upstreamMode: 'ok' | 'unauthorized' = 'ok';
const captured: CapturedReq[] = [];

function lastUserText(body: Record<string, any>): string {
  const msgs = Array.isArray(body?.['messages']) ? (body['messages'] as Array<Record<string, any>>) : [];
  for (let i = msgs.length - 1; i >= 0; i -= 1) {
    const m = msgs[i]!;
    if (m['role'] !== 'user') continue;
    const c = m['content'];
    if (typeof c === 'string') return c;
    if (Array.isArray(c)) {
      const t = (c as Array<Record<string, any>>).find((p) => p && p['type'] === 'text');
      if (t && typeof t['text'] === 'string') return t['text'] as string;
    }
    return '';
  }
  return '';
}

const upstream = createServer((req, res) => {
  let raw = '';
  req.on('data', (chunk) => {
    raw += chunk;
  });
  req.on('end', () => {
    let body: Record<string, any> = {};
    try {
      body = JSON.parse(raw) as Record<string, any>;
    } catch {
      // 保留空对象
    }
    captured.push({ url: req.url ?? '', auth: String(req.headers['authorization'] ?? ''), body });
    if (upstreamMode === 'unauthorized') {
      res.writeHead(401, { 'content-type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ error: { message: 'mock invalid api key', type: 'authentication_error' } }));
      return;
    }
    const reply = plannedReply(lastUserText(body));
    const usage = { prompt_tokens: 120, completion_tokens: 80, total_tokens: 200 };
    if (body['stream'] === true) {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache',
        Connection: 'keep-alive',
      });
      const send = (obj: unknown): void => {
        res.write(`data: ${JSON.stringify(obj)}\n\n`);
      };
      // 分片流式：切 3 段，模拟真实上游逐段返回（每个数据块含至少 1 个完整 UTF-8 字符——用 slice 按 UTF-16 切可能切到代理对，但回复里没有 emoji）
      const size = Math.max(1, Math.ceil(reply.length / 3));
      for (let i = 0; i < reply.length; i += size) {
        send({
          id: 'cmpl-plan',
          object: 'chat.completion.chunk',
          choices: [{ index: 0, delta: { role: 'assistant', content: reply.slice(i, i + size) }, finish_reason: null }],
        });
      }
      send({ id: 'cmpl-plan', object: 'chat.completion.chunk', choices: [{ index: 0, delta: {}, finish_reason: 'stop' }], usage });
      res.write('data: [DONE]\n\n');
      res.end();
    } else {
      res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
      res.end(
        JSON.stringify({
          id: 'cmpl-plan',
          object: 'chat.completion',
          model: body['model'] ?? 'mock',
          choices: [{ index: 0, message: { role: 'assistant', content: reply }, finish_reason: 'stop' }],
          usage,
        }),
      );
    }
  });
});
await new Promise<void>((resolveListen) => upstream.listen(0, '127.0.0.1', resolveListen));
const upstreamPort = (upstream.address() as AddressInfo).port;
const upstreamBase = `http://127.0.0.1:${upstreamPort}/v1`;

// ============================================================================
// 应用与成员
// ============================================================================
const ADMIN = 'admin-key-for-ai-plan-check-0123456789abcdef';
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const adminId = (db.prepare('SELECT id FROM members ORDER BY created_at ASC LIMIT 1').get() as { id: string }).id;

async function api(
  method: 'GET' | 'PUT' | 'POST' | 'PATCH' | 'DELETE',
  url: string,
  payload?: unknown,
  apiKey: string = ADMIN,
) {
  const headers: Record<string, string> = {};
  if (apiKey) headers['x-api-key'] = apiKey;
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as object } : {}) });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body, text: res.body, headers: res.headers };
}

function parseSse(raw: string): Array<Record<string, any>> {
  return raw
    .split('\n\n')
    .map((b) => b.trim())
    .filter((b) => b.startsWith('data:'))
    .map((b) => JSON.parse(b.slice(5).trim()) as Record<string, any>);
}

function convRows(convId: string): Array<Record<string, any>> {
  return db
    .prepare(
      `SELECT role, content, feature, tokens_used, data_domains_json, created_at FROM ai_messages
        WHERE owner_id = ? AND conversation_id = ? ORDER BY created_at ASC, rowid ASC`,
    )
    .all(adminId, convId) as Array<Record<string, any>>;
}

function actionRows(convId: string): Array<Record<string, any>> {
  return db
    .prepare(`SELECT * FROM ai_actions WHERE conversation_id = ? ORDER BY created_at ASC, rowid ASC`)
    .all(convId) as Array<Record<string, any>>;
}

function domainKeys(domains: unknown): string[] {
  assert.ok(Array.isArray(domains), 'data_domains 应为数组');
  return (domains as Array<Record<string, any>>).map((d) => String(d['key']));
}

function namesOfTools(body: Record<string, any>): string[] {
  const tools = body['tools'];
  if (!Array.isArray(tools)) return [];
  return (tools as Array<Record<string, any>>).map((t) => String(t?.['function']?.['name'] ?? ''));
}

const SNAPSHOT_KEYS = ['family', 'wishlist', 'health'];

// ============================================================================
// 一、场景推断 / 白名单 / 提示词（ai-plan.ts 纯函数）
// ============================================================================
section('一、场景推断 / 白名单 / 提示词（ai-plan.ts 纯函数）');

await check('resolvePlanScene：meal 关键词（今晚吃什么 / 晚饭做什么菜 / 周末想吃点好的 / 早餐食谱）', () => {
  for (const g of ['今晚吃什么', '晚饭做什么菜', '周末想吃点好的', '早餐食谱']) {
    assert.equal(resolvePlanScene(g, 'auto'), 'meal', `「${g}」应推断为 meal`);
    assert.equal(resolvePlanScene(g), 'meal', `「${g}」不传 scene 应推断为 meal`);
  }
});

await check('resolvePlanScene：budget 关键词（超支 / 预算 / 开销 / 花得 / 钱去哪 / 省钱）', () => {
  for (const g of ['这个月为什么超支', '帮我看看预算', '最近开销好大', '外卖花得太多', '钱都去哪了', '怎么才能省点钱']) {
    assert.equal(resolvePlanScene(g, 'auto'), 'budget', `「${g}」应推断为 budget`);
  }
});

await check('resolvePlanScene：无关键命中 → 兜底 week（这周怎么安排 / 帮我做个计划 / 随便聊聊）', () => {
  for (const g of ['这周怎么安排', '帮我做个计划', '随便聊聊']) {
    assert.equal(resolvePlanScene(g, 'auto'), 'week', `「${g}」应兜底为 week`);
  }
});

await check('resolvePlanScene：显式 scene 优先于关键词；auto / undefined / null 才走推断', () => {
  assert.equal(resolvePlanScene('今晚吃什么', 'week'), 'week');
  assert.equal(resolvePlanScene('今晚吃什么', 'budget'), 'budget');
  assert.equal(resolvePlanScene('这个月为什么超支', 'meal'), 'meal');
  assert.equal(resolvePlanScene('随便', 'budget'), 'budget');
  assert.equal(resolvePlanScene('今晚吃什么', 'auto'), 'meal');
  assert.equal(resolvePlanScene('今晚吃什么', undefined), 'meal');
  assert.equal(resolvePlanScene('今晚吃什么', null), 'meal');
  assert.equal(resolvePlanScene('这个月为什么超支', 'auto'), 'budget');
});

await check('resolvePlanScene：同时命中 meal 与 budget 时 meal 优先；预算词不误判为 meal', () => {
  assert.equal(resolvePlanScene('今晚吃什么，顺便看看为什么超支', 'auto'), 'meal');
  assert.equal(resolvePlanScene('周末想吃点好的，预算只有 50', 'auto'), 'meal');
  assert.equal(resolvePlanScene('外卖花得太多，想省点钱', 'auto'), 'budget');
});

await check('PLAN_SCENES = [meal,budget,week]；PLAN_ALLOWED_ACTIONS 逐场景只放行对应动作', () => {
  assert.deepEqual([...PLAN_SCENES], ['meal', 'budget', 'week']);
  // 1.4.9：meal 场景新增厨房动作（pantry 入库 / recipe 存菜谱），budget / week 仍只放行 todo
  assert.deepEqual(PLAN_ALLOWED_ACTIONS, {
    meal: ['shopping', 'pantry', 'recipe'],
    budget: ['todo'],
    week: ['todo'],
  });
  assert.deepEqual(Object.keys(PLAN_SCENE_HINT).sort(), ['budget', 'meal', 'week']);
  assert.deepEqual(Object.keys(PLAN_INSTRUCTIONS).sort(), ['budget', 'meal', 'week']);
});

await check('PLAN_SCENE_HINT：三场景各带对应数据域关键词（与 ai-data 命中的域一致）', () => {
  for (const k of ['购物清单', '买菜', '心愿', '健康']) assert.ok(PLAN_SCENE_HINT.meal.includes(k), `meal hint 缺「${k}」`);
  for (const k of ['账本', '预算', '支出', '分类']) assert.ok(PLAN_SCENE_HINT.budget.includes(k), `budget hint 缺「${k}」`);
  for (const k of ['待办', '课表', '考试', '目标', '进度']) {
    assert.ok(PLAN_SCENE_HINT.week.includes(k), `week hint 缺「${k}」`);
  }
});

await check('PLAN_INSTRUCTIONS 公共约束：三段结构 / 不编造 / 数据不足直说 / 只提议待确认', () => {
  for (const scene of PLAN_SCENES) {
    const p = PLAN_INSTRUCTIONS[scene];
    for (const k of ['**结论**', '**依据**', '**行动清单**', '不编造', '当前数据不足', '待确认', '推测']) {
      assert.ok(p.includes(k), `${scene} 提示词缺公共约束「${k}」`);
    }
    assert.ok(p.includes('标记动作块') || p.includes('动作块'), `${scene} 提示词未说明动作协议`);
  }
});

await check('PLAN_INSTRUCTIONS：meal 说明 shopping 的 action JSON 与 propose_shopping_item 两种方式', () => {
  const p = PLAN_INSTRUCTIONS.meal;
  for (const k of [
    '【场景：今晚吃什么',
    ':::action {"type":"shopping","title":"番茄","qty":"2 个"}:::',
    'propose_shopping_item',
    'qty',
    '1–3 道',
    '最多 8 个动作块',
    '只允许 shopping',
    '不要提议 transaction / todo / wishlist',
  ]) {
    assert.ok(p.includes(k), `meal 提示词缺「${k}」`);
  }
  assert.ok(!p.includes('【场景：这个月为什么超支') && !p.includes('【场景：这周怎么安排'), 'meal 提示词不应混入其它场景说明');
});

await check('PLAN_INSTRUCTIONS：budget 说明 todo 的 action JSON（due_date）与 propose_todo 两种方式', () => {
  const p = PLAN_INSTRUCTIONS.budget;
  for (const k of [
    '【场景：这个月为什么超支',
    ':::action {"type":"todo","title":"设置下月餐饮预算","due_date":"2026-12-31"}:::',
    'propose_todo',
    'due_date',
    'YYYY-MM-DD',
    '2–3 条',
    '只允许 todo',
    '不要提议 transaction / shopping / wishlist',
    '超支',
  ]) {
    assert.ok(p.includes(k), `budget 提示词缺「${k}」`);
  }
  assert.ok(!p.includes('【场景：今晚吃什么') && !p.includes('【场景：这周怎么安排'), 'budget 提示词不应混入其它场景说明');
});

await check('PLAN_INSTRUCTIONS：week 说明 todo 的 action JSON（due_date）与 propose_todo、3 件要事与风险', () => {
  const p = PLAN_INSTRUCTIONS.week;
  for (const k of [
    '【场景：这周怎么安排',
    ':::action {"type":"todo","title":"周五前复习高数第三章","due_date":"2026-12-25"}:::',
    'propose_todo',
    'due_date',
    'YYYY-MM-DD',
    '3 件事',
    '风险',
    '周一到周日',
    '只允许 todo',
    '不要提议 transaction / shopping / wishlist',
  ]) {
    assert.ok(p.includes(k), `week 提示词缺「${k}」`);
  }
  assert.ok(!p.includes('【场景：今晚吃什么') && !p.includes('【场景：这个月为什么超支'), 'week 提示词不应混入其它场景说明');
});

// ============================================================================
// 二、finalizeAssistantText 按 allowedActionTypes 过滤（文本块 + toolCalls）
// ============================================================================
section('二、finalizeAssistantText：allowedActionTypes 白名单过滤（文本块 + toolCalls）');

await check('budget 白名单 [todo]：混合 todo + shopping 只留 todo，shopping 记 type_not_allowed', () => {
  const f = finalizeAssistantText(BUDGET_REPLY, {
    message: '本月开销太大了帮我复盘',
    nowMs: NOW,
    allowedActionTypes: ['todo'],
  });
  assert.equal(f.actions.length, 2);
  assert.deepEqual(f.actions.map((a) => a.type), ['todo', 'todo']);
  const p0 = f.actions[0]!.payload as { type: string; title: string; due_date: string | null };
  assert.equal(p0.title, '设置下月餐饮预算');
  assert.equal(p0.due_date, '2026-12-31');
  assert.equal(f.rejected.length, 1);
  assert.equal(f.rejected[0]!.reason, 'type_not_allowed');
  assert.ok(f.content.includes(':::action {"type":"todo","title":"设置下月餐饮预算","due_date":"2026-12-31"}:::'));
  assert.ok(!f.content.includes('"shopping"'), '被拒的 shopping 动作块不应留在正文中');
});

await check('canonical 预算问句「这个月为什么超支」+ [todo]：仍产出 todo 提案（知识问句守卫不误伤规划）', () => {
  const f = finalizeAssistantText(BUDGET_REPLY, {
    message: '这个月为什么超支',
    nowMs: NOW,
    allowedActionTypes: ['todo'],
  });
  assert.equal(f.actions.length, 2);
  assert.ok(f.actions.every((a) => a.type === 'todo'));
  assert.deepEqual(f.rejected.map((r) => r.reason), ['type_not_allowed']);
});

await check('未传 allowedActionTypes（聊天路径）：知识问句照旧剥离 action，reason=knowledge_question', () => {
  const f = finalizeAssistantText(BUDGET_REPLY, { message: '这个月为什么超支', nowMs: NOW });
  assert.equal(f.actions.length, 0);
  assert.ok(f.rejected.length >= 1);
  assert.ok(f.rejected.every((r) => r.reason === 'knowledge_question'), `实际 reasons=${f.rejected.map((r) => r.reason).join(',')}`);
});

await check('meal 白名单 [shopping]：混合 shopping + todo + wishlist 只留 shopping，其余 type_not_allowed', () => {
  const f = finalizeAssistantText(MEAL_REPLY, {
    message: '今晚吃什么',
    nowMs: NOW,
    allowedActionTypes: ['shopping'],
  });
  assert.equal(f.actions.length, 2);
  assert.deepEqual(f.actions.map((a) => a.type), ['shopping', 'shopping']);
  const list = f.actions.map((a) => {
    const p = a.payload as { title: string; qty: string | null };
    return [p.title, p.qty];
  });
  assert.deepEqual(list, [
    ['番茄', '2 个'],
    ['青菜', '1 把'],
  ]);
  assert.deepEqual(f.rejected.map((r) => r.reason), ['type_not_allowed', 'type_not_allowed']);
  assert.ok(!f.content.includes('不该出现的待办') && !f.content.includes('机械键盘'), '非法动作内容不应留在正文');
  assert.ok(f.content.includes('今晚推荐番茄炒蛋和清炒时蔬。'), '可见正文应保留');
});

await check('week 白名单 [todo]：混合 todo + shopping 只留 todo；「这周怎么安排」+ [todo] 也产出提案', () => {
  const ok = finalizeAssistantText(WEEK_REPLY, { message: '这周怎么安排', nowMs: NOW, allowedActionTypes: ['todo'] });
  assert.equal(ok.actions.length, 1);
  const p = ok.actions[0]!.payload as { type: string; title: string; due_date: string | null };
  assert.equal(p.type, 'todo');
  assert.equal(p.title, '周五前复习高数第三章');
  assert.equal(p.due_date, '2026-12-25');
  assert.deepEqual(ok.rejected.map((r) => r.reason), ['type_not_allowed']);
  // 空数组 = 什么都不允许（同样是规划场景）
  const none = finalizeAssistantText(WEEK_REPLY, { message: '这周怎么安排', nowMs: NOW, allowedActionTypes: [] });
  assert.equal(none.actions.length, 0);
  assert.ok(none.rejected.length >= 1 && none.rejected.every((r) => r.reason === 'type_not_allowed'));
});

await check('toolCalls 路径：propose_todo 保留、propose_shopping_item 被 [todo] 白名单拒为 type_not_allowed', () => {
  const toolCalls: LlmToolCall[] = [
    { id: 'call_1', name: 'propose_todo', arguments: JSON.stringify({ title: '设置下月餐饮预算', due_date: '2026-12-31' }) },
    { id: 'call_2', name: 'propose_shopping_item', arguments: JSON.stringify({ title: '番茄', qty: '2 个' }) },
  ];
  const f = finalizeAssistantText('', {
    message: '本月开销太大了帮我复盘',
    nowMs: NOW,
    allowedActionTypes: ['todo'],
    toolCalls,
  });
  assert.equal(f.actions.length, 1);
  const p = f.actions[0]!.payload as { type: string; title: string; due_date: string | null };
  assert.equal(p.type, 'todo');
  assert.equal(p.title, '设置下月餐饮预算');
  assert.equal(p.due_date, '2026-12-31');
  assert.deepEqual(f.rejected.map((r) => r.reason), ['type_not_allowed']);
  assert.ok(f.content.startsWith('已为你整理好可执行的操作，请确认：'), '空正文+toolCalls 时应使用默认提示语');
  assert.ok(f.content.includes(':::action {"type":"todo","title":"设置下月餐饮预算","due_date":"2026-12-31"}:::'));
  assert.ok(!f.content.includes('"shopping"'));
});

await check('toolCalls 路径：canonical「这周怎么安排」+ [todo] 的 propose_todo 不被知识问句守卫剥离', () => {
  const f = finalizeAssistantText('', {
    message: '这周怎么安排',
    nowMs: NOW,
    allowedActionTypes: ['todo'],
    toolCalls: [{ id: 'call_w', name: 'propose_todo', arguments: JSON.stringify({ title: '周五前复习高数第三章', due_date: '2026-12-25' }) }],
  });
  assert.equal(f.actions.length, 1);
  assert.equal((f.actions[0]!.payload as { title: string }).title, '周五前复习高数第三章');
  assert.equal(f.rejected.length, 0);
});

// ============================================================================
// 三、runAssistantTurn + fake deps（规划提示词 / 白名单 / 工具 / 历史 / 流式）
// ============================================================================
section('三、runAssistantTurn + fake deps：规划场景多提案 / 工具 / 历史 / 流式');

type DepsOptions = { streamChunks?: string[]; usage?: { prompt_tokens: number; completion_tokens: number; total_tokens: number } };
type FakeReply = { content: string; toolCalls?: LlmToolCall[] };

function makeDeps(reply: FakeReply, options: DepsOptions = {}) {
  const calls: Array<{ messages: any[]; opts: Record<string, any> }> = [];
  let searchCalls = 0;
  const usage = options.usage ?? { prompt_tokens: 120, completion_tokens: 80, total_tokens: 200 };
  const deps: TurnDeps = {
    search: async () => {
      searchCalls += 1;
      return [];
    },
    complete: async (messages, opts) => {
      calls.push({ messages: messages as any[], opts: opts as Record<string, any> });
      return { content: reply.content, usage, ...(reply.toolCalls ? { toolCalls: reply.toolCalls } : {}) };
    },
    stream: async function* (messages, opts) {
      calls.push({ messages: messages as any[], opts: opts as Record<string, any> });
      for (const chunk of options.streamChunks ?? [reply.content]) yield { delta: chunk };
      if (reply.toolCalls) yield { toolCalls: reply.toolCalls };
      yield { usage };
    },
  };
  return { deps, calls, getSearchCalls: () => searchCalls };
}

function planTurn(over: Partial<TurnInput>): TurnInput {
  return {
    message: '今晚吃什么',
    history: [],
    webSearch: false,
    usePersonalData: true,
    personalContext: SNAPSHOT,
    contextMode: 'fresh',
    extraSystemBlocks: [PLAN_INSTRUCTIONS.meal],
    enableTools: false,
    allowedActionTypes: [...PLAN_ALLOWED_ACTIONS.meal] as ActionType[],
    nowMs: NOW,
    stream: false,
    ...over,
  };
}

await check('meal 文本模式：2 条 shopping 提案（todo/wishlist 被剔除）、快照进 system 不进历史、无工具无搜索', async () => {
  const { deps, calls, getSearchCalls } = makeDeps({ content: MEAL_REPLY });
  const res = await runAssistantTurn(planTurn({}), deps);
  assert.equal(calls.length, 1);
  const c0 = calls[0]!;
  assert.equal(c0.opts['tools'], undefined, 'enableTools=false 时不应传 tools');
  assert.equal(c0.opts['toolChoice'], undefined, 'enableTools=false 时不应传 toolChoice');
  const sys = String(c0.messages[0]!['content']);
  assert.ok(sys.includes(PLAN_INSTRUCTIONS.meal), 'system 应包含 meal 规划提示词');
  assert.ok(sys.includes('购物清单｜共 1 项'), 'system 应包含个人数据快照');
  assert.ok(sys.includes('鸡蛋 × 3'));
  assert.equal(c0.messages.length, 2, '无历史时 messages = [system, user]');
  assert.equal(c0.messages[0]!['role'], 'system');
  assert.deepEqual(
    c0.messages.slice(1).map((m: any) => m['role']),
    ['user'],
  );
  assert.ok(String(c0.messages[1]!['content']).includes('今晚吃什么'));
  assert.equal(getSearchCalls(), 0, '规划场景不检索联网');
  assert.deepEqual(res.actions.map((a) => a.type), ['shopping', 'shopping']);
  assert.deepEqual(
    res.actions.map((a) => (a.payload as { title: string }).title),
    ['番茄', '青菜'],
  );
  assert.equal((res.actions[0]!.payload as { qty: string | null }).qty, '2 个');
  assert.deepEqual(res.rejectedActions.map((r) => r.reason), ['type_not_allowed', 'type_not_allowed']);
  assert.ok(!res.content.includes('不该出现的待办') && !res.content.includes('机械键盘'));
  assert.ok(res.content.includes(':::action {"type":"shopping","title":"番茄","qty":"2 个"}:::'));
  assert.equal(res.sources.length, 0);
  assert.equal(res.noEvidence, false);
  assert.equal(res.streamed, false);
  assert.equal(res.usage?.total, 200);
  assert.equal(res.usage?.prompt, 120);
  assert.equal(res.usage?.completion, 80);
  assert.equal(res.contextMode, 'fresh');
});

await check('budget 工具模式：tools 只暴露 propose_todo、toolChoice=auto；system 含规划提示词 + 工具模式说明', async () => {
  const { deps, calls } = makeDeps({ content: BUDGET_REPLY });
  const res = await runAssistantTurn(
    planTurn({
      message: '这个月为什么超支',
      extraSystemBlocks: [PLAN_INSTRUCTIONS.budget],
      enableTools: true,
      allowedActionTypes: [...PLAN_ALLOWED_ACTIONS.budget] as ActionType[],
    }),
    deps,
  );
  assert.equal(calls.length, 1);
  const c0 = calls[0]!;
  const tools = c0.opts['tools'] as Array<Record<string, any>> | undefined;
  assert.ok(Array.isArray(tools), 'enableTools=true 应传 tools');
  assert.deepEqual(
    tools!.map((t) => t['function']?.['name']),
    ['propose_todo'],
  );
  assert.equal(c0.opts['toolChoice'], 'auto');
  const sys = String(c0.messages[0]!['content']);
  assert.ok(sys.includes(PLAN_INSTRUCTIONS.budget), 'system 应包含 budget 规划提示词');
  assert.ok(!sys.includes('【场景：今晚吃什么'), 'system 不应混入其它场景提示词');
  assert.ok(sys.includes(TOOL_MODE_INSTRUCTIONS), 'system 应含工具模式说明');
  assert.equal(res.actions.length, 2);
  assert.ok(res.actions.every((a) => a.type === 'todo'));
  assert.deepEqual(res.rejectedActions.map((r) => r.reason), ['type_not_allowed']);
});

await check('meal 工具模式 + toolCalls 返回：只暴露并保留 propose_shopping_item / propose_pantry_item / propose_recipe，todo 工具调用被拒；正文带上归一动作块', async () => {
  const toolCalls: LlmToolCall[] = [
    { id: 'call_a', name: 'propose_shopping_item', arguments: JSON.stringify({ title: '番茄', qty: '2 个' }) },
    { id: 'call_b', name: 'propose_todo', arguments: JSON.stringify({ title: '不该出现', due_date: '2026-12-31' }) },
  ];
  const { deps, calls } = makeDeps({ content: '**结论**\n建议购买番茄。', toolCalls });
  const res = await runAssistantTurn(planTurn({ enableTools: true }), deps);
  assert.equal(calls.length, 1);
  const tools = calls[0]!.opts['tools'] as Array<Record<string, any>>;
  assert.deepEqual(
    tools.map((t) => t['function']?.['name']),
    ['propose_shopping_item', 'propose_pantry_item', 'propose_recipe'],
  );
  assert.equal(res.actions.length, 1);
  assert.equal(res.actions[0]!.type, 'shopping');
  assert.equal((res.actions[0]!.payload as { title: string }).title, '番茄');
  assert.equal((res.actions[0]!.payload as { qty: string | null }).qty, '2 个');
  assert.deepEqual(res.rejectedActions.map((r) => r.reason), ['type_not_allowed']);
  assert.ok(res.content.includes('建议购买番茄。'));
  assert.ok(res.content.includes(':::action {"type":"shopping","title":"番茄","qty":"2 个"}:::'));
  assert.ok(!res.content.includes('不该出现'));
});

await check('流式 + 历史：history 顺序保留、onDelta 逐段原文、finalized 不同时 onReplace、streamed=true', async () => {
  const history: TurnInput['history'] = [
    { role: 'user', content: '上个月也超支了' },
    { role: 'assistant', content: '上个月主要超在餐饮。' },
  ];
  const part1 = BUDGET_REPLY.slice(0, 120);
  const part2 = BUDGET_REPLY.slice(120);
  const { deps, calls } = makeDeps({ content: BUDGET_REPLY }, { streamChunks: [part1, part2] });
  const ac = new AbortController();
  const deltas: string[] = [];
  const replaces: string[] = [];
  const res = await runAssistantTurn(
    planTurn({
      message: '这个月为什么超支',
      history,
      stream: true,
      extraSystemBlocks: [PLAN_INSTRUCTIONS.budget],
      allowedActionTypes: [...PLAN_ALLOWED_ACTIONS.budget] as ActionType[],
    }),
    { ...deps, signal: ac.signal, onDelta: (d) => deltas.push(d), onReplace: (c) => replaces.push(c) },
  );
  assert.equal(calls.length, 1);
  const c0 = calls[0]!;
  assert.equal(c0.opts['tools'], undefined);
  assert.equal(c0.opts['signal'], ac.signal, 'stream 应带 AbortSignal');
  assert.deepEqual(
    c0.messages.map((m: any) => m['role']),
    ['system', 'user', 'assistant', 'user'],
  );
  assert.equal(c0.messages[1]!['content'], '上个月也超支了');
  assert.equal(c0.messages[2]!['content'], '上个月主要超在餐饮。');
  assert.equal(c0.messages[3]!['content'], '这个月为什么超支');
  const sys = String(c0.messages[0]!['content']);
  assert.ok(sys.includes(PLAN_INSTRUCTIONS.budget));
  assert.ok(!sys.includes('上个月主要超在餐饮。'), '历史不应混入 system');
  assert.equal(deltas.join(''), BUDGET_REPLY, 'onDelta 拼接应等于上游原文');
  assert.deepEqual(deltas, [part1, part2]);
  assert.equal(res.streamed, true);
  assert.equal(res.rawContent, BUDGET_REPLY);
  assert.equal(replaces.length, 1, '正文被归一化后应调用一次 onReplace');
  assert.equal(replaces[0], res.content);
  assert.notEqual(res.content, BUDGET_REPLY, '移除/归一动作块后 content 应与原文不同');
  assert.equal(res.actions.length, 2);
  assert.deepEqual(res.actions.map((a) => a.type), ['todo', 'todo']);
  assert.ok(res.content.includes(':::action {"type":"todo","title":"设置下月餐饮预算","due_date":"2026-12-31"}:::'));
  assert.ok(!res.content.includes('"shopping"'));
  assert.equal(res.usage?.total, 200);
});

await check('工具模式下也不把 allowedActionTypes 放过的知识问句剥离（runAssistantTurn 传参链）', async () => {
  const { deps } = makeDeps({ content: WEEK_REPLY });
  const res = await runAssistantTurn(
    planTurn({
      message: '这周怎么安排',
      extraSystemBlocks: [PLAN_INSTRUCTIONS.week],
      enableTools: true,
      allowedActionTypes: ['todo'],
    }),
    deps,
  );
  assert.equal(res.actions.length, 1);
  assert.equal(res.actions[0]!.type, 'todo');
  assert.equal((res.actions[0]!.payload as { title: string }).title, '周五前复习高数第三章');
});

// ============================================================================
// 四、配额：summary 含 plan；plan 锁与 chat 锁互不阻塞；同组重入 busy
// ============================================================================
section('四、配额：getQuotaSummary + withQuota 锁');

await check('getQuotaSummary(admin)：features 含 chat/recognize/plan（plan 标签「规划」、未设限额），旧字段齐全', () => {
  const q = getQuotaSummary(adminId);
  assert.equal(q.window_hours, 5);
  assert.equal(q.window_limit, 5000000);
  assert.equal(q.remaining, 5000000 - q.window_used);
  const keys = q.features.map((f: any) => f.key);
  assert.ok(keys.includes('chat') && keys.includes('recognize') && keys.includes('plan'), `features keys=${keys.join(',')}`);
  const plan = q.features.find((f: any) => f.key === 'plan')!;
  assert.equal(plan.label, '规划');
  assert.equal(plan.limit, null);
  assert.equal(plan.remaining, null);
  assert.equal(plan.used, q.window_used);
  assert.equal((q.features.find((f: any) => f.key === 'chat') as any).label, '对话');
  assert.equal((q.features.find((f: any) => f.key === 'recognize') as any).label, '识图');
});

await check('withQuota 锁：plan 持锁时 chat 仍可进入（互不阻塞）；同组第二个 plan 429 busy；释放后可重入', async () => {
  let chatAcquired = false;
  let planBusy: unknown = null;
  let reentered = false;
  await withQuota(adminId, 'plan', async () => {
    // 不同配额组：chat 不应被 plan 阻塞
    await withQuota(adminId, 'chat', async () => {
      chatAcquired = true;
    });
    assert.equal(chatAcquired, true, 'plan 持锁时 chat 应能取得自己的锁');
    // 同一 owner 同一组：第二个 plan 应 429 busy
    try {
      await withQuota(adminId, 'plan', async () => {
        // 不应进入
      });
    } catch (err) {
      planBusy = err;
    }
  });
  assert.ok(planBusy instanceof HttpError, `同组重入应抛 HttpError，实际 ${String(planBusy)}`);
  assert.equal((planBusy as InstanceType<typeof HttpError>).statusCode, 429);
  assert.equal((planBusy as InstanceType<typeof HttpError>).code, 'busy');
  assert.ok((planBusy as Error).message.includes('已有 AI 请求正在进行'));
  // 锁已释放：再次申请 plan 可进入
  await withQuota(adminId, 'plan', async () => {
    reentered = true;
  });
  assert.equal(reentered, true, 'plan 锁释放后应可再次进入');
});

await check('withQuota 锁：plan 持锁时 form-image（识图组）仍可进入（三组各自独立）；同组第二个识图请求提示识图文案', async () => {
  let recognizeOk = false;
  let recognizeBusy: unknown = null;
  await withQuota(adminId, 'plan', async () => {
    await withQuota(adminId, 'form-image', async () => {
      recognizeOk = true;
      try {
        await withQuota(adminId, 'form-image', async () => {
          // 不应进入
        });
      } catch (err) {
        recognizeBusy = err;
      }
    });
  });
  assert.equal(recognizeOk, true);
  assert.ok(recognizeBusy instanceof HttpError && recognizeBusy.statusCode === 429);
  assert.ok((recognizeBusy as Error).message.includes('已有识图请求正在进行'));
});

// ============================================================================
// 五、HTTP 路由层
// ============================================================================
section('五、HTTP 路由层：未配置 503 / chat 兼容 / plan 非流式与 SSE / 落库 / 历史 / 校验 / 401 / 列表');

await check('未配置：GET /api/ai/conversations → llm_configured=false、model=null、quota.features 含 plan', async () => {
  const r = await api('GET', '/api/ai/conversations');
  assert.equal(r.status, 200, r.text.slice(0, 200));
  assert.equal(r.body.llm_configured, false);
  assert.equal(r.body.model, null);
  assert.equal(r.body.llm_model, null);
  assert.ok(Array.isArray(r.body.conversations));
  const q = r.body.quota;
  assert.equal(q.window_hours, 5);
  assert.equal(q.daily_limit, 5000000);
  assert.equal(q.daily_used, q.window_used);
  assert.ok(q.features.some((f: any) => f.key === 'plan' && f.label === '规划'));
});

await check('未配置：POST /api/ai/chat 与 /api/ai/plan 均 503 llm_not_configured（中文引导），不写消息不调上游', async () => {
  const before = captured.length;
  for (const [url, payload] of [
    ['/api/ai/chat', { message: '你好', stream: false }],
    ['/api/ai/plan', { goal: '今晚吃什么', stream: false }],
  ] as Array<[string, Record<string, unknown>]>) {
    const r = await api('POST', url, payload);
    assert.equal(r.status, 503, `${url} 状态码应为 503，实际 ${r.status}: ${r.text.slice(0, 160)}`);
    assert.equal(r.body.error, 'llm_not_configured');
    assert.ok(String(r.body.message).includes('尚未配置大模型'), `message 应为中文配置引导，实际：${r.body.message}`);
    assert.ok(String(r.body.message).includes('API Key'));
  }
  assert.equal(captured.length, before, '未配置时不应调用上游');
  const cnt = (db.prepare('SELECT COUNT(*) AS c FROM ai_messages').get() as { c: number }).c;
  assert.equal(cnt, 0, '未配置被拒的请求不应落库消息');
});

// 配置服务端 Key（静态 env 即「管理员配置的服务端 Key」兜底）
env.LLM_API_KEY = 'sk-plan-check-key';
env.LLM_BASE_URL = upstreamBase;
env.LLM_MODEL = 'mock-plan-model';
process.env['LLM_API_KEY'] = env.LLM_API_KEY;
process.env['LLM_BASE_URL'] = env.LLM_BASE_URL;
process.env['LLM_MODEL'] = env.LLM_MODEL;
resetLlmLayerForTests();

await check('配置服务端 Key 后：列表 llm_configured=true、llm_source=server、model=生效模型', async () => {
  const r = await api('GET', '/api/ai/conversations');
  assert.equal(r.status, 200);
  assert.equal(r.body.llm_configured, true);
  assert.equal(r.body.llm_source, 'server');
  assert.equal(r.body.model, 'mock-plan-model');
  assert.equal(r.body.llm_model, 'mock-plan-model');
  assert.equal(r.body.quota.window_used, 0);
  assert.ok(r.body.quota.features.some((f: any) => f.key === 'plan'));
});

await check('chat 非流式兼容：200 返回 content、无 feature/scene 字段；落库 2 条 feature=chat；上游带 model 与全量工具', async () => {
  const r = await api('POST', '/api/ai/chat', { message: '你好', stream: false, conversation_id: 'plan-check-chat' });
  assert.equal(r.status, 200, r.text.slice(0, 200));
  assert.equal(r.body.content, CHAT_REPLY);
  assert.equal(r.body.conversation_id, 'plan-check-chat');
  assert.ok(typeof r.body.message_id === 'string' && r.body.message_id.length > 0);
  assert.equal(r.body.feature, undefined, 'chat 响应不应多出 feature 字段');
  assert.equal(r.body.scene, undefined, 'chat 响应不应多出 scene 字段');
  assert.deepEqual(r.body.actions, []);
  assert.equal(r.body.tokens_used, 200, 'chat 仍按上游 usage 计费');
  const up = captured[captured.length - 1]!;
  assert.equal(up.auth, 'Bearer sk-plan-check-key');
  assert.equal(up.body['model'], 'mock-plan-model');
  assert.notEqual(up.body['stream'], true, '非流式 chat 的上游请求不应是 stream=true');
  const msgs = up.body['messages'] as Array<Record<string, any>>;
  assert.equal(msgs[0]!['role'], 'system');
  assert.equal(msgs[msgs.length - 1]!['role'], 'user');
  assert.equal(msgs[msgs.length - 1]!['content'], '你好');
  assert.ok(!String(msgs[0]!['content']).includes('【场景：'), 'chat 不应带规划场景提示词');
  assert.deepEqual(namesOfTools(up.body).sort(), [
    'propose_pantry_item',
    'propose_recipe',
    'propose_shopping_item',
    'propose_todo',
    'propose_transaction',
    'propose_wishlist',
  ]);
  assert.equal(up.body['tool_choice'], 'auto');
  const rows = convRows('plan-check-chat');
  assert.equal(rows.length, 2);
  assert.deepEqual(rows.map((x) => x['role']), ['user', 'assistant']);
  assert.deepEqual(rows.map((x) => x['feature']), ['chat', 'chat']);
  assert.equal(rows[0]!['content'], '你好');
  assert.equal(rows[1]!['content'], CHAT_REPLY);
  assert.equal(rows[1]!['tokens_used'], 200);
});

await check('plan 非流式（meal）：返回 feature=plan/scene=meal、2 条 shopping 提案、meta 配额字段与 data_domains', async () => {
  const r = await api('POST', '/api/ai/plan', {
    goal: '今晚吃什么',
    scene: 'auto',
    stream: false,
    web_search: false,
    conversation_id: 'plan-check-meal',
  });
  assert.equal(r.status, 200, r.text.slice(0, 300));
  const b = r.body;
  assert.equal(b.conversation_id, 'plan-check-meal');
  assert.ok(typeof b.message_id === 'string' && b.message_id.length > 0);
  assert.equal(b.feature, 'plan');
  assert.equal(b.scene, 'meal');
  assert.ok(b.content.includes('今晚推荐番茄炒蛋和清炒时蔬。'));
  assert.ok(b.content.includes(':::action {"type":"shopping","title":"番茄","qty":"2 个"}:::'));
  assert.ok(b.content.includes(':::action {"type":"shopping","title":"青菜","qty":"1 把"}:::'));
  assert.ok(!b.content.includes('不该出现的待办') && !b.content.includes('机械键盘'));
  assert.equal(b.actions.length, 2);
  assert.deepEqual(
    b.actions.map((a: any) => a.type),
    ['shopping', 'shopping'],
  );
  assert.ok(b.actions.every((a: any) => typeof a.proposal_id === 'string' && a.proposal_id.length > 0), '提案应带 proposal_id');
  assert.equal(b.actions[0].payload.title, '番茄');
  assert.equal(b.actions[0].payload.qty, '2 个');
  assert.equal(b.actions[1].payload.title, '青菜');
  assert.equal(b.actions[1].payload.qty, '1 把');
  assert.equal(b.actions[0].status, 'proposed');
  assert.deepEqual(b.sources, []);
  assert.equal(b.no_evidence, false);
  assert.equal(b.context_mode, 'fresh');
  assert.ok(Array.isArray(b.data_domains));
  const keys = domainKeys(b.data_domains);
  for (const k of SNAPSHOT_KEYS) assert.ok(keys.includes(k), `meal 场景 data_domains 应含 ${k}（实际：${keys.join(',')}）`);
  assert.ok(b.data_domains.every((d: any) => typeof d.label === 'string' && typeof d.items === 'number'));
  assert.equal(b.tokens_used, 200);
  assert.equal(b.prompt_tokens, 120);
  assert.equal(b.completion_tokens, 80);
  assert.equal(b.window_hours, 5);
  assert.equal(b.window_limit, 5000000);
  assert.equal(b.window_used, 200 + 200, '上一轮 chat 已用 200，本轮 200 → window_used=400');
  assert.equal(b.daily_used, b.window_used);
  assert.equal(b.daily_limit, 5000000);
  // 上游请求：提示词 + 工具只暴露 shopping + 历史为空
  const up = captured[captured.length - 1]!;
  assert.equal(up.body['model'], 'mock-plan-model');
  const msgs = up.body['messages'] as Array<Record<string, any>>;
  assert.deepEqual(
    msgs.map((m) => m['role']),
    ['system', 'user'],
  );
  assert.equal(msgs[1]!['content'], '今晚吃什么');
  const sys = String(msgs[0]!['content']);
  assert.ok(sys.includes(PLAN_INSTRUCTIONS.meal), 'system 应含 meal 规划提示词');
  assert.ok(!sys.includes('【场景：这个月为什么超支') && !sys.includes('【场景：这周怎么安排'));
  assert.deepEqual(namesOfTools(up.body), ['propose_shopping_item', 'propose_pantry_item', 'propose_recipe']);
  assert.equal(up.body['tool_choice'], 'auto');
  // 落库：2 条消息 feature=plan；ai_actions 2 条 shopping 提案
  const rows = convRows('plan-check-meal');
  assert.deepEqual(rows.map((x) => x['role']), ['user', 'assistant']);
  assert.deepEqual(rows.map((x) => x['feature']), ['plan', 'plan']);
  assert.equal(rows[0]!['content'], '今晚吃什么');
  assert.equal(rows[1]!['content'], b.content);
  assert.equal(rows[1]!['tokens_used'], 200);
  assert.deepEqual(JSON.parse(String(rows[1]!['data_domains_json'])), b.data_domains);
  const acts = actionRows('plan-check-meal');
  assert.equal(acts.length, 2);
  assert.deepEqual(acts.map((a) => a['type']), ['shopping', 'shopping']);
  assert.ok(acts.every((a) => a['status'] === 'proposed'));
  assert.ok(acts.every((a) => a['member_id'] === adminId));
  assert.ok(acts.every((a) => a['message_id'] === b.message_id));
  assert.deepEqual(JSON.parse(String(acts[0]!['payload_json'])), { type: 'shopping', title: '番茄', qty: '2 个' });
  assert.deepEqual(JSON.parse(String(acts[1]!['payload_json'])), { type: 'shopping', title: '青菜', qty: '1 把' });
  assert.equal(acts[0]!['original_text'], '今晚吃什么');
});

let budgetSseFinal = '';
await check('plan 流式 SSE（budget）：meta→delta→replace→done，事件字段/顺序与 feature=plan、scene=budget、配额按 200 累计', async () => {
  const r = await api('POST', '/api/ai/plan', {
    goal: '这个月为什么超支',
    scene: 'auto',
    stream: true,
    web_search: false,
    conversation_id: 'plan-check-budget-sse',
  });
  assert.equal(r.status, 200, r.text.slice(0, 300));
  assert.ok(String(r.headers['content-type'] ?? '').includes('text/event-stream'), `content-type 应为 SSE，实际 ${String(r.headers['content-type'])}`);
  const ev = parseSse(r.text);
  assert.ok(ev.length >= 4, `SSE 事件数应 >= 4，实际 ${ev.length}`);
  assert.equal(ev[0]!['type'], 'meta', `首个事件应为 meta，实际 ${ev[0]!['type']}`);
  const last = ev[ev.length - 1]!;
  assert.equal(last['type'], 'done', `末个事件应为 done，实际 ${last['type']}`);
  const allowedTypes = new Set(['meta', 'status', 'delta', 'replace', 'done', 'error']);
  assert.ok(ev.every((e) => allowedTypes.has(String(e['type']))), `出现未知事件类型：${ev.map((e) => e['type']).join(',')}`);
  assert.ok(!ev.some((e) => e['type'] === 'error'), '正常路径不应有 error 事件');
  // --- meta ---
  const meta = ev[0]!;
  assert.equal(meta['feature'], 'plan');
  assert.equal(meta['scene'], 'budget');
  assert.equal(meta['conversation_id'], 'plan-check-budget-sse');
  assert.ok(typeof meta['user_message_id'] === 'string' && meta['user_message_id'].length > 0);
  assert.equal(meta['context_mode'], 'fresh');
  assert.ok(Array.isArray(meta['data_domains']) && domainKeys(meta['data_domains']).includes('finance'), 'budget 场景 data_domains 应命中 finance');
  assert.equal(meta['window_hours'], 5);
  assert.equal(meta['window_limit'], 5000000);
  assert.equal(meta['window_used'], 400, 'meta.window_used 为本轮开始前已用（chat 200 + meal 200）');
  assert.equal(meta['daily_used'], meta['window_used']);
  assert.equal(meta['daily_limit'], 5000000);
  // --- delta / replace ---
  const deltas = ev.filter((e) => e['type'] === 'delta');
  assert.ok(deltas.length >= 2, '应有至少 2 个 delta 事件');
  assert.equal(deltas.map((d) => d['content']).join(''), BUDGET_REPLY, 'delta 拼接应等于上游原文');
  const replaces = ev.filter((e) => e['type'] === 'replace');
  assert.equal(replaces.length, 1, '归一化后应有一个 replace 事件');
  assert.ok(typeof replaces[0]!['content'] === 'string' && String(replaces[0]!['content']).includes(':::action {"type":"todo"'));
  // --- done ---
  assert.equal(last['feature'], 'plan');
  assert.equal(last['scene'], 'budget');
  assert.equal(last['conversation_id'], 'plan-check-budget-sse');
  assert.equal(last['content'], replaces[0]!['content'], 'done.content 应与 replace 后的最终正文一致');
  budgetSseFinal = String(last['content']);
  assert.ok(budgetSseFinal.includes(':::action {"type":"todo","title":"设置下月餐饮预算","due_date":"2026-12-31"}:::'));
  assert.ok(budgetSseFinal.includes(':::action {"type":"todo","title":"复盘本周外卖订单","due_date":"2026-12-25"}:::'));
  assert.ok(!budgetSseFinal.includes('"shopping"') && !budgetSseFinal.includes('外卖","qty'));
  assert.equal(last['actions'].length, 2);
  assert.deepEqual(
    last['actions'].map((a: any) => a.type),
    ['todo', 'todo'],
  );
  assert.equal(last['actions'][0].payload.title, '设置下月餐饮预算');
  assert.equal(last['actions'][0].payload.due_date, '2026-12-31');
  assert.equal(last['actions'][1].payload.title, '复盘本周外卖订单');
  assert.equal(last['actions'][1].payload.due_date, '2026-12-25');
  assert.ok(last['actions'].every((a: any) => typeof a['proposal_id'] === 'string' && a['proposal_id'].length > 0));
  assert.ok(typeof last['message_id'] === 'string' && last['message_id'].length > 0);
  assert.ok(last['message_id'] !== meta['user_message_id'], 'assistant message_id 应与 user_message_id 不同');
  assert.deepEqual(last['sources'], []);
  assert.equal(last['no_evidence'], false);
  assert.equal(last['tokens_used'], 200);
  assert.equal(last['prompt_tokens'], 120);
  assert.equal(last['completion_tokens'], 80);
  assert.equal(last['window_used'], 600, 'done.window_used = 本轮开始前 400 + 本轮 200');
  assert.equal(last['daily_used'], last['window_used']);
  assert.equal(last['window_limit'], 5000000);
  assert.deepEqual(last['data_domains'], meta['data_domains'], 'meta 与 done 的 data_domains 应一致');
  // --- 上游 ---
  const up = captured[captured.length - 1]!;
  assert.equal(up.body['stream'], true);
  assert.deepEqual(namesOfTools(up.body), ['propose_todo']);
  assert.equal(up.body['tool_choice'], 'auto');
  const upMsgs = up.body['messages'] as Array<Record<string, any>>;
  assert.ok(String(upMsgs[0]!['content']).includes(PLAN_INSTRUCTIONS.budget));
  // --- 落库 ---
  const rows = convRows('plan-check-budget-sse');
  assert.deepEqual(rows.map((x) => x['role']), ['user', 'assistant']);
  assert.deepEqual(rows.map((x) => x['feature']), ['plan', 'plan']);
  assert.equal(rows[0]!['content'], '这个月为什么超支');
  assert.equal(rows[1]!['content'], budgetSseFinal);
  assert.equal(rows[1]!['id'], undefined); // 查询列不含 id，避免误用
  assert.equal(rows[1]!['tokens_used'], 200);
  const acts = actionRows('plan-check-budget-sse');
  assert.equal(acts.length, 2);
  assert.deepEqual(acts.map((a) => a['type']), ['todo', 'todo']);
  assert.ok(acts.every((a) => a['status'] === 'proposed' && a['message_id'] === last['message_id']));
  assert.deepEqual(JSON.parse(String(acts[0]!['payload_json'])), { type: 'todo', title: '设置下月餐饮预算', due_date: '2026-12-31' });
});

await check('plan 同会话追问（week 兜底推断）：历史按时间正序带入、sceneHint 命中待办/课表/考试/目标域、feature=plan', async () => {
  const r = await api('POST', '/api/ai/plan', {
    goal: '帮我做个计划',
    stream: false,
    conversation_id: 'plan-check-budget-sse',
  });
  assert.equal(r.status, 200, r.text.slice(0, 300));
  const b = r.body;
  assert.equal(b.feature, 'plan');
  assert.equal(b.scene, 'week');
  assert.equal(b.conversation_id, 'plan-check-budget-sse');
  assert.equal(b.actions.length, 1, 'week 只放行 todo：WEEK_REPLY 的 shopping 应被剔除');
  assert.equal(b.actions[0].type, 'todo');
  assert.equal(b.actions[0].payload.title, '周五前复习高数第三章');
  assert.equal(b.actions[0].payload.due_date, '2026-12-25');
  assert.ok(b.content.includes(':::action {"type":"todo","title":"周五前复习高数第三章","due_date":"2026-12-25"}:::'));
  assert.ok(!b.content.includes('"shopping"') && !b.content.includes('咖啡'));
  const keys = domainKeys(b.data_domains);
  for (const k of ['todos', 'courses', 'exams', 'goals']) assert.ok(keys.includes(k), `week 场景应命中 ${k}（实际：${keys.join(',')}）`);
  const up = captured[captured.length - 1]!;
  const upMsgs = up.body['messages'] as Array<Record<string, any>>;
  assert.deepEqual(
    upMsgs.map((m) => m['role']),
    ['system', 'user', 'assistant', 'user'],
    '应带入该会话已有 2 条历史 + 本轮 user',
  );
  assert.equal(upMsgs[1]!['content'], '这个月为什么超支');
  assert.equal(upMsgs[2]!['content'], budgetSseFinal, '历史里的 assistant 内容应为上轮落库正文');
  assert.equal(upMsgs[3]!['content'], '帮我做个计划');
  const sys = String(upMsgs[0]!['content']);
  assert.ok(sys.includes(PLAN_INSTRUCTIONS.week));
  assert.ok(!sys.includes('【场景：这个月为什么超支'), 'system 只带本轮 week 提示词');
  assert.deepEqual(namesOfTools(up.body), ['propose_todo']);
  assert.equal(b.window_used, 600 + 200);
  const rows = convRows('plan-check-budget-sse');
  assert.deepEqual(rows.map((x) => x['role']), ['user', 'assistant', 'user', 'assistant']);
  assert.deepEqual(rows.map((x) => x['feature']), ['plan', 'plan', 'plan', 'plan']);
  assert.equal(rows[2]!['content'], '帮我做个计划');
  assert.equal(rows[3]!['content'], b.content);
  assert.equal(actionRows('plan-check-budget-sse').length, 3, '上轮 2 条 + 本轮 1 条 todo 提案');
});

await check('显式 scene 覆盖推断：「这周怎么安排」+ scene=budget → 用 budget 提示词与 [todo] 白名单（shopping 被拒仍产出 todo）', async () => {
  const r = await api('POST', '/api/ai/plan', {
    goal: '这周怎么安排',
    scene: 'budget',
    stream: false,
    conversation_id: 'plan-check-override',
  });
  assert.equal(r.status, 200, r.text.slice(0, 300));
  const b = r.body;
  assert.equal(b.feature, 'plan');
  assert.equal(b.scene, 'budget', '显式 scene 应优先于关键词推断');
  assert.equal(b.actions.length, 1, 'WEEK_REPLY 含 todo + shopping：budget 白名单只放行 todo');
  assert.equal(b.actions[0].type, 'todo');
  assert.equal(b.actions[0].payload.title, '周五前复习高数第三章');
  assert.ok(!b.content.includes('"shopping"') && !b.content.includes('咖啡'));
  assert.ok(domainKeys(b.data_domains).includes('finance'), 'sceneHint 用 budget → 应命中 finance');
  const up = captured[captured.length - 1]!;
  const sys = String((up.body['messages'] as Array<Record<string, any>>)[0]!['content']);
  assert.ok(sys.includes(PLAN_INSTRUCTIONS.budget), 'system 应为 budget 提示词');
  assert.ok(!sys.includes('【场景：这周怎么安排'));
  assert.deepEqual(namesOfTools(up.body), ['propose_todo']);
});

await check('AI_TOOLS_MODE=off：plan 请求不发送 tools/tool_choice，文本 :::action 仍按白名单生效', async () => {
  env.AI_TOOLS_MODE = 'off';
  try {
    const r = await api('POST', '/api/ai/plan', {
      goal: '今晚吃什么',
      stream: false,
      conversation_id: 'plan-check-toolsoff',
    });
    assert.equal(r.status, 200, r.text.slice(0, 300));
    assert.equal(r.body.feature, 'plan');
    assert.equal(r.body.scene, 'meal');
    assert.equal(r.body.actions.length, 2);
    assert.deepEqual(
      r.body.actions.map((a: any) => a.type),
      ['shopping', 'shopping'],
    );
    const up = captured[captured.length - 1]!;
    assert.equal(up.body['tools'], undefined, 'AI_TOOLS_MODE=off 时上游请求不应带 tools');
    assert.equal(up.body['tool_choice'], undefined, 'AI_TOOLS_MODE=off 时上游请求不应带 tool_choice');
  } finally {
    env.AI_TOOLS_MODE = 'auto';
  }
});

await check('参数校验：goal 空/超长、scene 非法、conversation_id 空 → 400 invalid_body 中文提示，不落库不调上游', async () => {
  const before = captured.length;
  const msgCount = (db.prepare('SELECT COUNT(*) AS c FROM ai_messages').get() as { c: number }).c;
  const cases: Array<[Record<string, unknown>, string]> = [
    [{ goal: '', stream: false }, '规划目标不能为空'],
    [{ goal: '   ', stream: false }, '规划目标不能为空'],
    [{ goal: 'x'.repeat(501), stream: false }, '最多 500 字'],
    [{ goal: '今晚吃什么', scene: 'invalid', stream: false }, 'invalid'],
    [{ goal: '今晚吃什么', conversation_id: '', stream: false }, 'invalid'],
  ];
  for (const [payload, part] of cases) {
    const r = await api('POST', '/api/ai/plan', payload);
    assert.equal(r.status, 400, `payload=${JSON.stringify(payload).slice(0, 80)} 状态码应为 400，实际 ${r.status}: ${r.text.slice(0, 160)}`);
    assert.equal(r.body.error, 'invalid_body');
    const hay = `${r.body.message} ${r.text}`;
    assert.ok(hay.includes(part), `错误信息应包含「${part}」，实际：${r.body.message}`);
  }
  assert.equal(captured.length, before, '校验失败不应调用上游');
  const after = (db.prepare('SELECT COUNT(*) AS c FROM ai_messages').get() as { c: number }).c;
  assert.equal(after, msgCount, '校验失败不应写 ai_messages');
  const rows = convRows('plan-check-401');
  assert.equal(rows.length, 0, '不存在的会话不应因校验失败产生消息');
});

const AUTH_GUIDE = 'AI 回复失败：大模型 API Key 无效或无权限，请到「AI 助手设置」检查 Key 与模型';

await check('上游 401：plan SSE 发出 error 事件（中文引导，无 done），不落助手消息，用户消息保留 feature=plan', async () => {
  upstreamMode = 'unauthorized';
  try {
    const r = await api('POST', '/api/ai/plan', {
      goal: '今晚吃什么',
      stream: true,
      conversation_id: 'plan-check-401',
    });
    assert.equal(r.status, 200, `SSE 已开流后错误以事件返回，HTTP 仍为 200，实际 ${r.status}`);
    assert.ok(String(r.headers['content-type'] ?? '').includes('text/event-stream'));
    const ev = parseSse(r.text);
    assert.ok(ev.length >= 1, 'SSE 应至少有 meta/error 事件');
    assert.equal(ev[0]!['type'], 'meta');
    const err = ev[ev.length - 1]!;
    assert.equal(err['type'], 'error', `末事件应为 error，实际 ${err['type']}`);
    assert.equal(err['message'], AUTH_GUIDE, `401 应映射成中文引导，实际：${err['message']}`);
    assert.ok(!ev.some((e) => e['type'] === 'done'), '失败路径不应有 done 事件');
    const rows = convRows('plan-check-401');
    assert.equal(rows.length, 1, '只应保留用户消息，不应落助手消息');
    assert.equal(rows[0]!['role'], 'user');
    assert.equal(rows[0]!['feature'], 'plan');
    assert.equal(rows[0]!['content'], '今晚吃什么');
    assert.equal(actionRows('plan-check-401').length, 0, '失败路径不应写提案');
  } finally {
    upstreamMode = 'ok';
  }
});

await check('上游 401：chat SSE 同样映射中文引导 error 事件（无 done），只落用户消息 feature=chat', async () => {
  upstreamMode = 'unauthorized';
  try {
    const r = await api('POST', '/api/ai/chat', {
      message: '你好',
      stream: true,
      conversation_id: 'chat-check-401',
    });
    assert.equal(r.status, 200);
    const ev = parseSse(r.text);
    const err = ev[ev.length - 1]!;
    assert.equal(err['type'], 'error');
    assert.equal(err['message'], AUTH_GUIDE);
    assert.ok(!ev.some((e) => e['type'] === 'done'));
    const rows = convRows('chat-check-401');
    assert.equal(rows.length, 1);
    assert.equal(rows[0]!['feature'], 'chat');
    assert.equal(rows[0]!['role'], 'user');
  } finally {
    upstreamMode = 'ok';
  }
});

await check('会话列表收尾：conversations 含各会话；quota.features 的 used 按 feature 统计（chat=200，plan=1000），旧字段兼容', async () => {
  const r = await api('GET', '/api/ai/conversations');
  assert.equal(r.status, 200);
  const b = r.body;
  assert.equal(b.llm_configured, true);
  const ids = (b.conversations as Array<Record<string, any>>).map((c) => c['conversation_id']);
  for (const id of ['plan-check-chat', 'plan-check-meal', 'plan-check-budget-sse', 'plan-check-override', 'plan-check-toolsoff', 'plan-check-401', 'chat-check-401']) {
    assert.ok(ids.includes(id), `会话列表应包含 ${id}（实际：${ids.join(',')}）`);
  }
  const q = b.quota;
  assert.equal(q.window_hours, 5);
  assert.equal(q.window_limit, 5000000);
  assert.equal(q.window_used, 1200, 'chat 200 + plan 4×200 + toolsoff 200 = 1200（失败请求 0 token 不计）');
  assert.equal(q.remaining, 5000000 - 1200);
  assert.equal(q.daily_used, 1200);
  assert.equal(q.daily_limit, 5000000);
  const byKey = new Map((q.features as Array<Record<string, any>>).map((f) => [f['key'], f]));
  assert.equal(byKey.get('chat')!['used'], 200, 'chat.used 只统计 feature=chat');
  assert.equal(byKey.get('plan')!['used'], 1000, 'plan.used 只统计 feature=plan');
  assert.equal(byKey.get('plan')!['label'], '规划');
  assert.equal(byKey.get('plan')!['limit'], null);
  assert.equal(byKey.get('plan')!['remaining'], null);
  assert.equal(byKey.get('recognize')!['used'], 0);
});

await check('会话详情（GET /api/ai/conversations/:id）：plan 会话消息正文为最终归一内容，feature=plan 已落库', async () => {
  const r = await api('GET', '/api/ai/conversations/plan-check-budget-sse');
  assert.equal(r.status, 200, r.text.slice(0, 200));
  const msgs = r.body.messages as Array<Record<string, any>>;
  assert.equal(msgs.length, 4);
  assert.deepEqual(msgs.map((m) => m['role']), ['user', 'assistant', 'user', 'assistant']);
  assert.equal(msgs[1]!['content'], budgetSseFinal);
  assert.ok(!String(msgs[1]!['content']).includes('"shopping"'));
});

await check('成员隔离：其他成员看不到 admin 的规划会话，自己的配额为 0 且 llm_configured=false（无个人 Key 但服务端 Key 兜底 → true）', async () => {
  const created = await api('POST', '/api/members', { name: '规划检查成员', role: 'member' });
  assert.equal(created.status, 201, created.text.slice(0, 200));
  const memberKey = String(created.body.api_key);
  const r = await api('GET', '/api/ai/conversations', undefined, memberKey);
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.conversations, []);
  assert.equal(r.body.quota.window_used, 0);
  assert.ok(r.body.quota.features.some((f: any) => f.key === 'plan' && f.used === 0));
  assert.equal(r.body.llm_configured, true, '服务端 Key 对成员生效');
  const d = await api('GET', '/api/ai/conversations/plan-check-meal', undefined, memberKey);
  if (d.status === 200) assert.deepEqual(d.body.messages, [], '不应读到别人的消息');
  else assert.ok(d.status === 403 || d.status === 404, `跨成员读取应被拒或为空，实际 ${d.status}`);
});

// ============================================================================
// 收尾
// ============================================================================
try {
  await app.close();
} catch {
  // 忽略
}
try {
  await new Promise<void>((resolveClose) => upstream.close(() => resolveClose()));
} catch {
  // 忽略
}
closeDb();
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  // 临时目录清理失败不影响验收结果
}

console.log(`\n结果：共 ${passed + failures.length} 项：${passed} 通过，${failures.length} 失败`);
if (failures.length > 0) {
  for (const f of failures) console.error(' - ' + f);
  process.exitCode = 1;
}
