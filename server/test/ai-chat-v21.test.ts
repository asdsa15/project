/**
 * §10.3 端到端（假 LLM + 临时库）：/api/ai/modes、mode/constraint/context 元数据、pure/auto/quick/research 映射、
 * 上下文用量与截断、不支持档位 400、切模型不丢本轮输入、research 阶段事件；/api/search/web 停用源跳过与来源卡。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type Json = Record<string, any>;

const captured: Json[] = [];
const fakeServer = createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    let body: Json = {};
    try {
      body = JSON.parse(raw) as Json;
    } catch {
      body = {};
    }
    captured.push(body);
    const content = '假模型回答';
    if (body['stream']) {
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
      res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { content }, finish_reason: null }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ usage: { prompt_tokens: 12, completion_tokens: 4, total_tokens: 16 } })}\n\n`);
      res.write('data: [DONE]\n\n');
      res.end();
      return;
    }
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(
      JSON.stringify({
        model: body['model'],
        choices: [{ index: 0, message: { content }, finish_reason: 'stop' }],
        usage: { prompt_tokens: 12, completion_tokens: 4, total_tokens: 16 },
      }),
    );
  });
});

await new Promise<void>((resolve) => fakeServer.listen(0, '127.0.0.1', () => resolve()));
const port = (fakeServer.address() as AddressInfo).port;

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-ai-chat-v21-'));
const ADMIN_KEY = 'lof_ai_chat_v21_admin_key_0123456789';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = 'AI管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
process.env.LLM_API_KEY = 'sk-test-key-0123456789';
process.env.LLM_BASE_URL = `http://127.0.0.1:${port}/v1`;
process.env.LLM_MODEL = 'fake-main';
process.env.LLM_PROFILE_MAIN_MAX_CONTEXT = '8000';
process.env.LLM_PROFILES = 'main,alt';
process.env.LLM_PROFILE_ALT_BASE_URL = `http://127.0.0.1:${port}/v1`;
process.env.LLM_PROFILE_ALT_API_KEY = 'sk-alt-key-0123456789';
process.env.LLM_PROFILE_ALT_MODEL = 'fake-alt';
process.env.LLM_PROFILE_ALT_MAX_CONTEXT = '8000';
process.env.LLM_STATE_PERSIST = '0';
process.env.AI_WINDOW_TOKEN_LIMIT = '5000000';

// 拦截所有非本地假 LLM 的外网请求（搜索/天气等），保证测试离线且快速
const realFetch = globalThis.fetch;
globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
  if (!url.includes('127.0.0.1')) {
    return new Response('<html><body></body></html>', { status: 200, headers: { 'content-type': 'text/html' } });
  }
  return realFetch(input, init);
}) as typeof fetch;

const { buildApp } = await import('../src/app.js');
const { bootstrapAdmin } = await import('../src/auth/index.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { createSource } = await import('../src/lib/source-registry.js');

bootstrapAdmin();
const app = await buildApp();
const db = getDb();

async function call(method: 'GET' | 'POST' | 'PUT' | 'DELETE', url: string, key: string, payload?: unknown) {
  const headers: Record<string, string> = { 'x-api-key': key };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload } : {}) });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body, raw: res.body };
}

function parseSse(raw: string): Json[] {
  return raw
    .split('\n')
    .filter((l) => l.startsWith('data: '))
    .map((l) => {
      try {
        return JSON.parse(l.slice(6)) as Json;
      } catch {
        return {};
      }
    });
}

test.after(async () => {
  await app.close();
  closeDb();
  globalThis.fetch = realFetch;
  await new Promise<void>((resolve) => fakeServer.close(() => resolve()));
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

test('GET /api/ai/modes：模式/约束/档位能力表；模型 8000 上下文时 long/max 不支持', async () => {
  const r = await call('GET', '/api/ai/modes', ADMIN_KEY);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.modes.length, 7);
  assert.deepEqual(r.body.constraints.map((c: Json) => c.level), ['loose', 'standard', 'strict']);
  assert.equal(r.body.model_max_context, 8000);
  const longTier = r.body.context_tiers.find((t: Json) => t.id === 'long');
  assert.equal(longTier.supported, false);
  assert.ok(String(longTier.note).includes('32000'));
  assert.equal(r.body.context_tiers.find((t: Json) => t.id === 'short').supported, true);
  assert.equal(r.body.llm_configured, true);
  assert.ok(String(r.body.llm_input_disclosure).includes('远端'));
});

test('mode=pure/direct：忽略请求的联网/个人数据，无工具；响应披露远端模型接收输入；约束强制 strict', async () => {
  captured.length = 0;
  const r = await call('POST', '/api/ai/chat', ADMIN_KEY, {
    message: '你好',
    mode: 'pure',
    stream: false,
    web_search: true,
    use_personal_data: true,
  });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.resolved_mode, 'pure');
  assert.equal(r.body.mode, 'pure');
  assert.equal(r.body.constraint_level, 'strict');
  assert.equal(r.body.constraint_forced, true);
  assert.deepEqual(r.body.tools_used, []);
  assert.equal(r.body.web_used, false);
  assert.equal(r.body.personal_data_used, false);
  assert.equal(r.body.model_receives_input, true);
  assert.equal(r.body.pure_model, true);
  assert.ok(r.body.context_usage && typeof r.body.context_usage.used_tokens === 'number');
  assert.equal(r.body.context_usage.estimated_cost, null);
  const sent = captured[captured.length - 1]!;
  assert.equal(sent['tools'], undefined, 'pure 模式不得发送工具');
  const messages = sent['messages'] as Json[];
  assert.equal(messages.some((m) => m.role === 'system' && String(m.content).includes('你是 LifeOS 个人生活助手')), false);
  assert.equal(messages[messages.length - 1]!.content, '你好');
});

test('mode=auto + 简单问候 → quick：不联网、不启用工具、不注入个人数据；SSE meta/done 含元数据', async () => {
  captured.length = 0;
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' },
    payload: { message: '你好', mode: 'auto', stream: true },
  });
  assert.equal(res.statusCode, 200, res.body.slice(0, 300));
  const events = parseSse(res.body);
  const meta = events.find((e) => e.type === 'meta');
  const done = events.find((e) => e.type === 'done');
  assert.equal(meta!.mode, 'auto');
  assert.equal(meta!.resolved_mode, 'quick');
  assert.equal(meta!.constraint_level, 'standard');
  assert.ok(meta!.context_usage, 'meta 含上下文用量预览');
  assert.equal(done!.resolved_mode, 'quick');
  assert.deepEqual(done!.tools_used, []);
  assert.equal(done!.web_used, false);
  assert.equal(done!.personal_data_used, false);
  assert.equal(done!.model_receives_input, true);
  assert.equal(done!.content, '假模型回答');
  const sent = captured[captured.length - 1]!;
  assert.equal(sent['tools'], undefined);
  assert.equal(typeof done!.context_usage.used_tokens, 'number');
});

test('mode=research：强制联网 + 阶段事件（沿用 status stage）；无结果降级回答并标 no_evidence', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' },
    payload: { message: '研究一下今天的最新新闻', mode: 'research', stream: true },
  });
  assert.equal(res.statusCode, 200, res.body.slice(0, 300));
  const events = parseSse(res.body);
  const meta = events.find((e) => e.type === 'meta');
  const done = events.find((e) => e.type === 'done');
  assert.equal(meta!.resolved_mode, 'research');
  assert.equal(meta!.research, true);
  assert.ok(events.some((e) => e.type === 'status' && e.stage === 'research_search'), '应有检索阶段事件');
  assert.equal(done!.web_used, true);
  assert.equal(done!.no_evidence, true, '离线空结果降级为自身知识回答');
  assert.deepEqual(done!.sources, []);
});

test('context_tier：不支持档位 → 400 context_tier_unsupported（含上限与建议）；short 档裁剪历史并返回 context_usage 元数据', async () => {
  const over = await call('POST', '/api/ai/chat', ADMIN_KEY, { message: '你好', mode: 'pure', stream: false, context_tier: 'long' });
  assert.equal(over.status, 400, over.raw);
  assert.equal(over.body.error, 'context_tier_unsupported');
  assert.ok(String(over.body.message).includes('8000') && String(over.body.message).includes('32000'));
  assert.ok(String(over.body.message).includes('分段摘要'));

  const maxAlias = await call('POST', '/api/ai/chat', ADMIN_KEY, { message: '你好', mode: 'pure', stream: false, context_tier: '1m' });
  assert.equal(maxAlias.status, 400);
  assert.equal(maxAlias.body.error, 'context_tier_unsupported');

  // 预置较长的历史消息（> short 档 2000 字符预算）验证裁剪元数据
  const adminRow = db.prepare(`SELECT id FROM members WHERE role = 'admin' LIMIT 1`).get() as { id: string };
  const conv = 'conv-ctx-tier';
  const ts = new Date(Date.now() - 60_000).toISOString();
  for (let i = 0; i < 10; i++) {
    const role = i % 2 === 0 ? 'user' : 'assistant';
    db.prepare(
      `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, tokens_used, feature, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, 0, 'chat', ?, ?)`,
    ).run(`ctx-${i}`, adminRow.id, conv, role, `第${i}条历史 ` + '长'.repeat(500), ts, ts);
  }
  const short = await call('POST', '/api/ai/chat', ADMIN_KEY, {
    message: '继续',
    conversation_id: conv,
    mode: 'quick',
    stream: false,
    context_tier: 'short',
  });
  assert.equal(short.status, 200, short.raw);
  const usage = short.body.context_usage;
  assert.equal(usage.tier, 'short');
  assert.equal(usage.truncated, true, '超出短档预算应标明裁剪');
  assert.equal(usage.max_messages, 8);
  assert.equal(usage.char_budget, 2000);
  assert.ok(usage.history_messages_kept < usage.history_messages_available);
  assert.ok(usage.history_rounds_kept >= 1);
  assert.equal(usage.available_tokens, 8000);
  assert.ok(usage.used_tokens > 0 && usage.used_tokens <= usage.available_tokens);
  assert.equal(usage.estimated_cost, null);
});

test('模型切换不丢本轮输入：同一会话切换 profile_id 时最后一条 user 消息仍是本轮输入，且 profile 生效', async () => {
  const first = await call('POST', '/api/ai/chat', ADMIN_KEY, {
    message: '第一轮问题',
    mode: 'quick',
    profile_id: 'main',
    stream: false,
  });
  assert.equal(first.status, 200, first.raw);
  const conv = first.body.conversation_id;
  captured.length = 0;
  const second = await call('POST', '/api/ai/chat', ADMIN_KEY, {
    message: '第二轮换模型的问题',
    conversation_id: conv,
    mode: 'quick',
    profile_id: 'alt',
    stream: false,
  });
  assert.equal(second.status, 200, second.raw);
  const sent = captured[captured.length - 1]!;
  assert.equal(sent['model'], 'fake-alt');
  const messages = sent['messages'] as Json[];
  assert.equal(messages[messages.length - 1]!.content, '第二轮换模型的问题', '当前输入不得因切换模型丢失');
  assert.ok(messages.some((m) => m.role === 'user' && m.content === '第一轮问题'), '历史仍保留上一轮');
  assert.equal(second.body.mode, 'quick');
  assert.equal(second.body.resolved_mode, 'quick');
});

test('GET /api/search/web：来源卡含类别/核实状态/交叉验证；停用的 SearXNG 源被跳过不阻塞；敏感缺证据给如何核实', async () => {
  // 无 SearXNG：回退现有引擎；测试 fetch 被拦截为空页面 → 0 结果但不报错
  const empty = await call('GET', '/api/search/web?q=' + encodeURIComponent('今天汇率怎么样'), ADMIN_KEY);
  assert.equal(empty.status, 200, empty.raw);
  assert.equal(empty.body.total, 0);
  assert.equal(Array.isArray(empty.body.providers), true);
  assert.ok(empty.body.guidance && empty.body.guidance.missing_reliable_evidence === true, '汇率敏感问题缺证据时给核实指引');
  assert.ok(empty.body.guidance.how_to_verify.some((s: string) => s.includes('银行') || s.includes('官方')));

  // 注册一个停用的 SearXNG 源：搜索层跳过（providers 记 disabled），仍返回 200
  createSource(db, { kind: 'searxng', name: 'SearXNG', url: 'https://searxng.example.com', enabled: false });
  const skipped = await call('GET', '/api/search/web?q=test', ADMIN_KEY);
  assert.equal(skipped.status, 200, skipped.raw);
  assert.equal(skipped.body.providers.find((p: Json) => p.provider === 'searxng')?.error, 'disabled');

  // 启用并注入 SearXNG 响应：来源卡字段、域名过滤、停用源不再被调用
  const searxSrc = db.prepare(`SELECT id FROM sources WHERE kind='searxng' LIMIT 1`).get() as { id: string };
  db.prepare(`UPDATE sources SET enabled = 1 WHERE id = ?`).run(searxSrc.id);
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    if (url.startsWith('https://searxng.example.com/search')) {
      return new Response(
        JSON.stringify({
          results: [
            { title: '央行发布最新汇率政策', url: 'https://www.gov.cn/zhengce/1', content: '政策原文 人民币汇率', engine: 'bing', publishedDate: '2026-12-20T00:00:00Z', category: 'news' },
            { title: '央行发布最新汇率政策解读', url: 'https://news.example.com/2', content: '解读 人民币汇率', engine: 'bing', publishedDate: '2026-12-20T01:00:00Z' },
          ],
        }),
        { status: 200, headers: { 'content-type': 'application/json' } },
      );
    }
    if (!url.includes('127.0.0.1')) return new Response('<html></html>', { status: 200, headers: { 'content-type': 'text/html' } });
    return realFetch(input, init);
  }) as typeof fetch;
  const ok = await call('GET', '/api/search/web?q=' + encodeURIComponent('汇率政策') + '&time_range=week', ADMIN_KEY);
  assert.equal(ok.status, 200, ok.raw);
  assert.equal(ok.body.total, 2);
  assert.equal(ok.body.time_range, 'week');
  const card = ok.body.items[0];
  assert.equal(card.index, 1);
  assert.ok(card.link.startsWith('https://'));
  assert.equal(card.category, 'policy');
  assert.equal(card.verification_status, 'verified', 'gov.cn 视为权威来源');
  assert.equal(typeof card.cross_verified, 'boolean');
  assert.ok(Array.isArray(card.corroborating_indices));
  assert.equal(ok.body.items[1].category, 'policy');
  assert.equal(ok.body.items[1].verification_status, 'unverified');
  assert.ok(ok.body.items.some((c: Json) => c.cross_verified === true), '两源标题相似应交叉验证');

  // 域名过滤
  const filtered = await call('GET', '/api/search/web?q=' + encodeURIComponent('汇率政策') + '&domain_deny=gov.cn', ADMIN_KEY);
  assert.equal(filtered.status, 200, filtered.raw);
  assert.equal(filtered.body.total, 1);
  assert.equal(filtered.body.items[0].domain, 'news.example.com');

  // 非法 time_range → 400
  const bad = await call('GET', '/api/search/web?q=x&time_range=century', ADMIN_KEY);
  assert.equal(bad.status, 400);
  assert.equal(bad.body.error, 'invalid_time_range');
});

test('来源管理 HTTP：成员只读、管理员 CRUD/导入/试抓/启停/垂类；授权导入预览确认；能力注册表；人设绑定/对话调整/导出', async () => {
  // 成员只读 /api/sources（无敏感信息），访问 /api/admin/sources → 403
  const mem = await call('POST', '/api/members', ADMIN_KEY, { name: '来源成员', role: 'member' });
  assert.equal(mem.status, 201, mem.raw);
  const memberKey = String(mem.body.api_key);
  const memberList = await call('GET', '/api/sources', memberKey);
  assert.equal(memberList.status, 200, memberList.raw);
  assert.ok(Array.isArray(memberList.body.sources));
  assert.ok(Array.isArray(memberList.body.vertical));
  assert.equal(memberList.body.integrations.find((i: Json) => i.provider === 'folo').enabled, false);
  const forbidden = await call('GET', '/api/admin/sources', memberKey);
  assert.equal(forbidden.status, 403);
  assert.equal(forbidden.body.error, 'forbidden');
  assert.equal((await call('POST', '/api/admin/sources', memberKey, { kind: 'rss', name: 'x', url: 'https://x.example.com/rss' })).status, 403);
  assert.equal((await call('GET', '/api/admin/sources', ADMIN_KEY)).status, 200);

  // 创建（重复 409）、导入预览、测试抓取、停用
  const created = await call('POST', '/api/admin/sources', ADMIN_KEY, {
    kind: 'rss',
    name: '测试源',
    url: 'https://route-test.example.com/rss',
    priority: 5,
    category: 'news',
  });
  assert.equal(created.status, 201, created.raw);
  const sid = created.body.source.id;
  const dup = await call('POST', '/api/admin/sources', ADMIN_KEY, { kind: 'rss', name: '重复', url: 'https://route-test.example.com/rss' });
  assert.equal(dup.status, 409);
  assert.equal(dup.body.error, 'duplicate_source');
  const preview = await call('POST', '/api/admin/sources/import', ADMIN_KEY, {
    dry_run: true,
    sources: [{ name: '导入A', url: 'https://import-a.example.com/rss' }, { name: '已存在', url: 'https://route-test.example.com/rss' }],
  });
  assert.equal(preview.status, 200, preview.raw);
  assert.equal(preview.body.would_import.length, 1);
  assert.equal(preview.body.duplicates.length, 1);
  const tested = await call('POST', `/api/admin/sources/${sid}/test`, ADMIN_KEY, {});
  assert.equal(tested.status, 200, tested.raw);
  assert.equal(tested.body.ok, true, '空 HTML 解析为 0 条也算抓取成功（离线拦截）');
  assert.equal(typeof tested.body.elapsed_ms, 'number');
  const disabled = await call('POST', `/api/admin/sources/${sid}/disable`, ADMIN_KEY, {});
  assert.equal(disabled.body.source.enabled, 0);
  const enabled = await call('POST', `/api/admin/sources/${sid}/enable`, ADMIN_KEY, {});
  assert.equal(enabled.body.source.enabled, 1);
  const verticalTest = await call('POST', '/api/admin/sources/vertical/drugs/test', ADMIN_KEY, {});
  assert.equal(verticalTest.status, 200, verticalTest.raw);
  assert.equal(verticalTest.body.verification_status, 'manual_only');

  // 授权导入 HTTP：预览不写入 → confirm 写入 → 重复跳过
  const imp = await call('POST', '/api/import/authorized', memberKey, {
    text: 'G1234 2026-12-25 08:00 成都东→重庆北\n待办：准备考试 截止2026-12-29',
    source: 'email',
    kind: 'auto',
  });
  assert.equal(imp.status, 200, imp.raw);
  assert.equal(imp.body.preview, true);
  assert.equal(imp.body.items.length, 2);
  const confirmed = await call('POST', '/api/import/authorized', memberKey, {
    text: 'G1234 2026-12-25 08:00 成都东→重庆北\n待办：准备考试 截止2026-12-29',
    source: 'email',
    kind: 'auto',
    confirm: true,
  });
  assert.equal(confirmed.status, 200, confirmed.raw);
  assert.equal(confirmed.body.applied, true);
  assert.equal(confirmed.body.created, 2);
  const again = await call('POST', '/api/import/authorized', memberKey, {
    text: 'G1234 2026-12-25 08:00 成都东→重庆北',
    source: 'email',
    kind: 'auto',
    confirm: true,
  });
  assert.equal(again.body.created, 0);
  assert.equal(again.body.duplicates, 1);

  // 能力注册表：包含定时助手缺口
  const caps = await call('GET', '/api/ai/capabilities', memberKey);
  assert.equal(caps.status, 200, caps.raw);
  assert.ok(caps.body.capabilities.some((c: Json) => c.id === 'doc_ocr' && c.status === 'available'));
  assert.ok(caps.body.gaps.some((g: Json) => g.id === 'scheduled_assistant'));

  // 人设 HTTP：角色绑定、对话调整提案→确认、导出、记忆总上限 409
  const bind = await call('PUT', '/api/persona/bindings', memberKey, { role_bindings: { student: 'study', work: 'efficiency' } });
  assert.equal(bind.status, 200, bind.raw);
  assert.deepEqual(bind.body.role_bindings, { student: 'study', work: 'efficiency' });
  const proposed = await call('POST', '/api/persona/adjust', memberKey, { instruction: '回答简短一点，语气温柔一点' });
  assert.equal(proposed.status, 200, proposed.raw);
  assert.equal(proposed.body.status, 'pending');
  assert.equal(proposed.body.preview.sentences.length, 2);
  const confirmedAdj = await call('POST', `/api/persona/adjust/${proposed.body.proposal_id}/confirm`, memberKey);
  assert.equal(confirmedAdj.status, 200, confirmedAdj.raw);
  assert.equal(confirmedAdj.body.view.persona.tone, 'warm');
  assert.equal(confirmedAdj.body.view.persona.verbosity, 'short');
  const exported = await call('GET', '/api/persona/export', memberKey);
  assert.equal(exported.status, 200, exported.raw);
  assert.equal(exported.body.version, 1);
  assert.equal(JSON.stringify(exported.body).includes('hard_boundaries'), false);
  const previewImport = await call('POST', '/api/persona/import', memberKey, { data: exported.body });
  assert.equal(previewImport.status, 200, previewImport.raw);
  assert.equal(previewImport.body.preview, true);
  // 超 1200 字的人设补充文本 → 400
  const tooLong = await call('PUT', '/api/persona', memberKey, { persona: { custom_text: '规'.repeat(1201) } });
  assert.equal(tooLong.status, 400);
  // 记忆总字数 2000 上限：写入 10×199=1990 后再加 20 字 → 409 memory_total_limit
  for (let i = 0; i < 10; i++) {
    const m = await call('POST', '/api/persona/memories', memberKey, { content: `${i}` + '记'.repeat(198), category: 'other' });
    assert.equal(m.status, 201, m.raw);
  }
  const over = await call('POST', '/api/persona/memories', memberKey, { content: '超出上限'.repeat(5) });
  assert.equal(over.status, 409, over.raw);
  assert.equal(over.body.error, 'memory_total_limit');
  // 纠正记忆
  const memId = (await call('GET', '/api/persona/memories', memberKey)).body.memories[0].id;
  const patched = await call('PATCH', `/api/persona/memories/${memId}`, memberKey, { content: '纠正后的短记忆' });
  assert.equal(patched.status, 200, patched.raw);
  assert.equal(patched.body.memory.content, '纠正后的短记忆');
});
