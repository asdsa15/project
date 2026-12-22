/* eslint-disable no-console */
/**
 * LifeOS v1.8.1 — AI 工作台离线验收脚本（临时 SQLite + 本地假 LLM，不读写真实 data/lifeos.db，不访问外网）
 *
 * 覆盖：
 *  1. GET /api/ai/models：profile 列表形状（id/name/label/model/provider/capabilities/is_default/source），
 *     脱敏（不含 API Key / base_url / 端口），default_profile_id / llm_configured / member_byok；
 *     未配置任何模型时返回空列表且 200。
 *  2. POST /api/ai/chat：profile_id 未知 → 400 invalid_profile；mode=direct/agent/web + documents 通过校验；
 *     仅文档无 message 允许并注入文档块；reasoning_content SSE reasoning 事件 + done.reasoning_content/reasoning_ms
 *     且不污染 content/历史（落库 reasoning_content 可在会话消息读回）；agent 模式 tool_call/tool_result 事件；
 *     缺省 mode 不输出新事件（旧协议不变）。
 *  3. POST /api/ai/extract：txt / csv / markdown / PDF（未压缩 + FlateDecode + data URL）/ 扫描件空 PDF 警告 /
 *     网页 URL 抓取（本地假页）/ 图片 base64 拒绝 / 参数校验。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { deflateSync } from 'node:zlib';

type Json = Record<string, any>;
type FakeReply = {
  content?: string;
  reasoning?: string;
  toolCalls?: Array<{ name: string; arguments: string }>;
  usage?: { prompt_tokens: number; completion_tokens: number; total_tokens: number };
};
type ScriptFn = (body: Json) => FakeReply | Promise<FakeReply>;

const scripts: ScriptFn[] = [];
const captured: Json[] = [];
let requestCount = 0;

const fakeServer = createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    const url = req.url ?? '/';
    if (req.method === 'GET' && url.startsWith('/page')) {
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
      res.end(
        '<!doctype html><html><head><title>测试页面标题</title><meta property="og:image" content="https://img.example.com/a.png"></head>' +
          '<body><script>alert("bad")</script><style>.x{color:red}</style><p>Hello 正文 &amp; 内容</p></body></html>',
      );
      return;
    }
    if (req.method === 'GET' && url.startsWith('/plain')) {
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      res.end('纯文本响应');
      return;
    }
    let body: Json = {};
    try {
      body = JSON.parse(raw) as Json;
    } catch {
      body = {};
    }
    requestCount += 1;
    captured.push(body);
    const script = scripts.shift();
    let reply: FakeReply = { content: '（假 LLM 默认回答）' };
    try {
      reply = script ? script(body) : { content: '（假 LLM 默认回答）' };
    } catch (err) {
      res.writeHead(400, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: err instanceof Error ? err.message : String(err) } }));
      return;
    }
    const usage = reply.usage ?? { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 };
    if (body['stream']) {
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
      const send = (o: unknown) => res.write(`data: ${JSON.stringify(o)}\n\n`);
      if (reply.reasoning) {
        for (let i = 0; i < reply.reasoning.length; i += 3) {
          send({ choices: [{ index: 0, delta: { reasoning_content: reply.reasoning.slice(i, i + 3) }, finish_reason: null }] });
        }
      }
      const text = reply.content ?? '';
      for (let i = 0; i < text.length; i += 4) {
        send({ choices: [{ index: 0, delta: { content: text.slice(i, i + 4) }, finish_reason: null }] });
      }
      (reply.toolCalls ?? []).forEach((tc, index) => {
        send({
          choices: [
            {
              index: 0,
              delta: { tool_calls: [{ index, id: `call_${index}`, type: 'function', function: { name: tc.name, arguments: tc.arguments } }] },
              finish_reason: null,
            },
          ],
        });
      });
      send({ choices: [{ index: 0, delta: {}, finish_reason: (reply.toolCalls ?? []).length > 0 ? 'tool_calls' : 'stop' }] });
      send({ usage });
      res.write('data: [DONE]\n\n');
      res.end();
      return;
    }
    const message: Json = { content: reply.content ?? '' };
    if (reply.reasoning) message['reasoning_content'] = reply.reasoning;
    if (reply.toolCalls && reply.toolCalls.length > 0) {
      message['tool_calls'] = reply.toolCalls.map((tc, index) => ({
        id: `call_${index}`,
        type: 'function',
        function: { name: tc.name, arguments: tc.arguments },
      }));
    }
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ model: body['model'], choices: [{ index: 0, message, finish_reason: 'stop' }], usage }));
  });
});

await new Promise<void>((resolve) => fakeServer.listen(0, '127.0.0.1', () => resolve()));
const port = (fakeServer.address() as AddressInfo).port;

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-ai-models-'));
const dataDir = join(tmpDir, 'data');
process.env['DB_PATH'] = join(dataDir, 'models.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'check-ai-models-admin-key-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
process.env['AI_WINDOW_TOKEN_LIMIT'] = '5000000';
process.env['LLM_API_KEY'] = 'sk-test-secret-key-1234567890abcdef';
process.env['LLM_BASE_URL'] = `http://127.0.0.1:${port}/v1`;
process.env['LLM_MODEL'] = 'fake-main-model';
process.env['LLM_PROFILES'] = 'main,reason';
process.env['LLM_PROFILE_REASON_BASE_URL'] = `http://127.0.0.1:${port}/v1`;
process.env['LLM_PROFILE_REASON_API_KEY'] = 'sk-reason-secret-key-0987654321fedcba';
process.env['LLM_PROFILE_REASON_MODEL'] = 'reason-model';
process.env['LLM_PROFILE_REASON_VISION'] = 'false';
process.env['LLM_STATE_PERSIST'] = '0';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb } = await import('../src/db/index.js');
const { resetLlmLayerForTests } = await import('../src/lib/llm.js');

bootstrapAdmin();
const app = await buildApp();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const HEADERS = { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' };

let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
function parseSse(body: string): Json[] {
  const out: Json[] = [];
  for (const line of body.split('\n')) {
    const t = line.trim();
    if (!t.startsWith('data:')) continue;
    const payload = t.slice(5).trim();
    if (!payload || payload === '[DONE]') continue;
    try {
      out.push(JSON.parse(payload) as Json);
    } catch {
      /* ignore */
    }
  }
  return out;
}
function buildPdf(contentStream: string, options: { compress?: boolean } = {}): Buffer {
  const raw = Buffer.from(contentStream, 'latin1');
  const data = options.compress ? deflateSync(raw) : raw;
  const dict = options.compress
    ? `<< /Length ${data.length} /Filter /FlateDecode >>`
    : `<< /Length ${data.length} >>`;
  return Buffer.concat([
    Buffer.from('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n', 'latin1'),
    Buffer.from(`1 0 obj\n${dict}\nstream\n`, 'latin1'),
    data,
    Buffer.from('\nendstream\nendobj\n%%EOF\n', 'latin1'),
  ]);
}

// ===========================================================================
section('1. GET /api/ai/models：脱敏模型目录');
await check('返回 main/reason 两个 profile，字段齐全且不含任何 Key / base_url', async () => {
  const res = await app.inject({ method: 'GET', url: '/api/ai/models', headers: HEADERS });
  assert.equal(res.statusCode, 200, res.body);
  const body = res.json() as Json;
  assert.deepEqual(body.profiles.map((p: Json) => p.id).sort(), ['main', 'reason']);
  const main = body.profiles.find((p: Json) => p.id === 'main');
  assert.equal(main.name, '主模型');
  assert.equal(main.label, '主模型');
  assert.equal(main.model, 'fake-main-model');
  assert.equal(typeof main.provider, 'string');
  assert.equal(main.is_default, true);
  assert.equal(main.source, 'env');
  assert.deepEqual(Object.keys(main.capabilities).sort(), ['json_mode', 'max_context', 'stream', 'tools', 'vision']);
  assert.equal(main.capabilities.max_context, 128000);
  const reason = body.profiles.find((p: Json) => p.id === 'reason');
  assert.equal(reason.model, 'reason-model');
  assert.equal(reason.capabilities.vision, false);
  assert.equal(body.default_profile_id, 'main');
  assert.equal(body.llm_configured, true);
  assert.equal(body.member_byok, false);
  const text = JSON.stringify(body);
  assert.ok(!text.includes('sk-test-secret-key'), '不得泄露 main API Key');
  assert.ok(!text.includes('sk-reason-secret-key'), '不得泄露 reason API Key');
  assert.ok(!text.includes('127.0.0.1'), '不得泄露 base_url');
  assert.ok(!text.includes('base_url') && !text.includes('api_key') && !text.includes('key_masked'));
});
await check('未登录 → 401', async () => {
  const res = await app.inject({ method: 'GET', url: '/api/ai/models' });
  assert.equal(res.statusCode, 401);
});

// ===========================================================================
section('2. POST /api/ai/chat：profile_id / mode / documents / reasoning / tool 步骤卡');
await check('未知 profile_id → 400 invalid_profile（中文提示，不落库用户消息）', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: { message: '你好', profile_id: 'no-such-profile', stream: false },
  });
  assert.equal(res.statusCode, 400, res.body);
  const body = res.json() as Json;
  assert.equal(body.error, 'invalid_profile');
  assert.ok(/未知的模型配置/.test(String(body.message)));
});
await check('direct 模式 + profile_id + documents：通过校验并注入文档块（无 LifeOS 系统前缀）', async () => {
  scripts.push(() => ({ content: '已阅读文档' }));
  captured.length = 0;
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: {
      message: '总结一下',
      mode: 'direct',
      profile_id: 'main',
      stream: false,
      documents: [{ name: '合同.txt', text: '这是一份合同正文内容' }],
    },
  });
  assert.equal(res.statusCode, 200, res.body);
  const body = res.json() as Json;
  assert.equal(body.content, '已阅读文档');
  assert.deepEqual(body.data_domains, []);
  assert.ok(captured.length >= 1);
  const sent = captured[captured.length - 1]!;
  assert.equal(sent['model'], 'fake-main-model');
  const messages = sent['messages'] as Json[];
  const sys = messages.find((m) => m.role === 'system');
  assert.ok(sys, 'direct 模式带文档时应注入文档系统块');
  assert.ok(String(sys!.content).includes('这是一份合同正文内容'));
  assert.ok(String(sys!.content).includes('合同.txt'));
  assert.ok(!String(sys!.content).includes('你是 LifeOS 个人生活助手'), '纯模型模式不应注入 LifeOS 系统提示词');
  assert.equal(sent['tools'], undefined, 'direct 模式不应带工具');
});
await check('只有 documents 没有 message → 允许，effectiveMessage=请阅读以下文档', async () => {
  scripts.push(() => ({ content: '文档已读' }));
  captured.length = 0;
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: { mode: 'direct', stream: false, documents: [{ name: 'a.txt', text: '内容 A' }] },
  });
  assert.equal(res.statusCode, 200, res.body);
  const sent = captured[captured.length - 1]!;
  const messages = sent['messages'] as Json[];
  const user = [...messages].reverse().find((m) => m.role === 'user');
  assert.equal(user!.content, '请阅读以下文档');
});
await check('message/images/documents 全空 → 400；documents 超过 3 份 → 400', async () => {
  const r1 = await app.inject({ method: 'POST', url: '/api/ai/chat', headers: HEADERS, payload: { stream: false } });
  assert.equal(r1.statusCode, 400);
  const r2 = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: {
      message: 'hi',
      mode: 'direct',
      stream: false,
      documents: [1, 2, 3, 4].map((i) => ({ name: `d${i}.txt`, text: 'x' })),
    },
  });
  assert.equal(r2.statusCode, 400);
});
await check('direct + reason profile：SSE 输出 reasoning 事件与 done.reasoning_content/reasoning_ms，不污染 content/历史', async () => {
  scripts.push(() => ({ reasoning: '先思考再回答', content: '最终答案' }));
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: { message: '1+1=?', mode: 'direct', profile_id: 'reason', stream: true },
  });
  assert.equal(res.statusCode, 200, res.body.slice(0, 300));
  const events = parseSse(res.body);
  const reasoningEvents = events.filter((e) => e.type === 'reasoning');
  assert.ok(reasoningEvents.length >= 1, '应有 reasoning 事件');
  assert.equal(reasoningEvents.map((e) => e.delta).join(''), '先思考再回答');
  const done = events.find((e) => e.type === 'done');
  assert.ok(done, '应有 done 事件');
  assert.equal(done!.content, '最终答案');
  assert.equal(done!.reasoning_content, '先思考再回答');
  assert.ok(Number.isInteger(done!.reasoning_ms) && done!.reasoning_ms >= 0, 'reasoning_ms 应为非负整数');
  assert.equal(typeof done!.conversation_id, 'string');
  const conv = await app.inject({
    method: 'GET',
    url: `/api/ai/conversations/${done!.conversation_id}`,
    headers: HEADERS,
  });
  assert.equal(conv.statusCode, 200);
  const msgs = (conv.json() as Json).messages as Json[];
  const assistant = [...msgs].reverse().find((m) => m.role === 'assistant');
  assert.equal(assistant!.content, '最终答案', 'reasoning 不得混入 content');
  assert.equal(assistant!.reasoning_content, '先思考再回答', '会话加载应返回 reasoning_content');
});
await check('direct 非流式：返回 reasoning_content（若有）', async () => {
  scripts.push(() => ({ reasoning: '非流式思考', content: '非流式答案' }));
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: { message: 'hi', mode: 'direct', profile_id: 'reason', stream: false },
  });
  assert.equal(res.statusCode, 200, res.body);
  const body = res.json() as Json;
  assert.equal(body.content, '非流式答案');
  assert.equal(body.reasoning_content, '非流式思考');
});
await check('mode 缺省：不输出 reasoning/tool_call/tool_result 新事件（保持旧 SSE 协议）', async () => {
  scripts.push(() => ({ reasoning: '旧协议不展示', content: '旧协议回答' }));
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: { message: '你好', stream: true },
  });
  assert.equal(res.statusCode, 200, res.body.slice(0, 300));
  const events = parseSse(res.body);
  assert.equal(events.filter((e) => e.type === 'reasoning').length, 0);
  assert.equal(events.filter((e) => e.type === 'tool_call' || e.type === 'tool_result').length, 0);
  assert.ok(!res.body.includes('旧协议不展示'), '缺省 mode 不在 SSE 暴露 reasoning 文本');
  const done = events.find((e) => e.type === 'done');
  assert.ok(done);
  assert.equal(done!.content, '旧协议回答');
  assert.equal(done!.reasoning_content, undefined);
});
await check('agent 模式：启用工具并输出结构化 tool_call / tool_result 步骤卡事件', async () => {
  scripts.push(() => ({
    content: '',
    toolCalls: [{ name: 'query_transactions', arguments: '{"limit":1,"date_from":"2026-12-01","date_to":"2026-12-20"}' }],
  }));
  scripts.push(() => ({ content: '账单已查询完毕' }));
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: { message: '帮我查一下本月账单', mode: 'agent', stream: true },
  });
  assert.equal(res.statusCode, 200, res.body.slice(0, 400));
  const events = parseSse(res.body);
  const call = events.find((e) => e.type === 'tool_call');
  const result = events.find((e) => e.type === 'tool_result');
  assert.ok(call, '应有 tool_call 事件');
  assert.equal(call!.name, 'query_transactions');
  assert.equal(typeof call!.arguments, 'object');
  assert.equal((call!.arguments as Json).limit, 1);
  assert.ok(result, '应有 tool_result 事件');
  assert.equal(result!.name, 'query_transactions');
  assert.equal(typeof result!.ok, 'boolean');
  assert.equal(typeof result!.summary, 'string');
  assert.ok(String(result!.summary).length <= 300, 'summary 应 ≤300 字');
  const done = events.find((e) => e.type === 'done');
  assert.equal(done!.content, '账单已查询完毕');
});
await check('web 模式：强制开启联网搜索（可通过校验并完成一轮）', async () => {
  scripts.push(() => ({ content: '联网回答' }));
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: HEADERS,
    payload: { message: '今天有什么新闻', mode: 'web', stream: false },
  });
  assert.equal(res.statusCode, 200, res.body.slice(0, 300));
  const body = res.json() as Json;
  assert.equal(body.content, '联网回答');
  assert.equal(typeof body.no_evidence, 'boolean');
});

// ===========================================================================
section('3. POST /api/ai/extract：TXT / CSV / Markdown / PDF / 网页 / 校验');
await check('txt 原样返回；csv / markdown 按文件名识别 kind', async () => {
  const txt = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { text: '你好 world\n第二行', filename: 'note.txt' },
  });
  assert.equal(txt.statusCode, 200, txt.body);
  const tb = txt.json() as Json;
  assert.equal(tb.ok, true);
  assert.equal(tb.kind, 'text');
  assert.equal(tb.title, 'note.txt');
  assert.equal(tb.text, '你好 world\n第二行');
  assert.equal(tb.chars, '你好 world\n第二行'.length);
  assert.equal(tb.truncated, false);

  const csv = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { text: 'a,b\n1,2', filename: 'bill.csv' },
  });
  assert.equal((csv.json() as Json).kind, 'csv');
  const md = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { text: '# 标题\n正文', filename: 'readme.md' },
  });
  assert.equal((md.json() as Json).kind, 'markdown');
});
await check('超长文本截断到 20000 字并标记 truncated', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { text: 'x'.repeat(25000), filename: 'big.txt' },
  });
  assert.equal(res.statusCode, 200, res.body.slice(0, 200));
  const b = res.json() as Json;
  assert.equal(b.chars, 20000);
  assert.equal(b.text.length, 20000);
  assert.equal(b.truncated, true);
});
await check('PDF（未压缩 Tj）提取文本', async () => {
  const pdf = buildPdf('BT /F1 12 Tf 72 720 Td (Hello PDF 你好) Tj ET');
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { base64: pdf.toString('base64'), filename: 'contract.pdf', mime: 'application/pdf' },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.ok, true);
  assert.equal(b.kind, 'pdf');
  assert.equal(b.title, 'contract.pdf');
  assert.ok(String(b.text).includes('Hello PDF'), `应提取到文本，实际：${b.text}`);
  assert.equal(b.chars, String(b.text).length);
});
await check('PDF（FlateDecode + data URL + UTF-16BE 十六进制字符串）提取文本', async () => {
  const hex = 'FEFF' + Buffer.from('电子发票 ¥199.00', 'utf16le').swap16().toString('hex').toUpperCase();
  const pdf = buildPdf(`BT <${hex}> Tj ET`, { compress: true });
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { base64: `data:application/pdf;base64,${pdf.toString('base64')}`, filename: 'invoice.pdf' },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.kind, 'pdf');
  assert.ok(String(b.text).includes('电子发票'), `应解码 UTF-16BE，实际：${b.text}`);
  assert.ok(String(b.text).includes('199.00'));
});
await check('扫描件 PDF（无可提取文本）→ 200 text="" + 中文 warning', async () => {
  const pdf = buildPdf('BT ET');
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { base64: pdf.toString('base64'), filename: 'scan.pdf', mime: 'application/pdf' },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.kind, 'pdf');
  assert.equal(b.text, '');
  assert.equal(b.chars, 0);
  assert.equal(b.warning, '未能从 PDF 提取到文本（可能为扫描件）');
});
await check('网页链接提取：去 script/style/标签、解码实体、取 title', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { url: `http://127.0.0.1:${port}/page` },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.ok, true);
  assert.equal(b.kind, 'web');
  assert.equal(b.title, '测试页面标题');
  assert.ok(String(b.text).includes('Hello 正文 & 内容'));
  assert.ok(!String(b.text).includes('alert('));
  assert.ok(!String(b.text).includes('color:red'));
  assert.equal(b.url, `http://127.0.0.1:${port}/page`);
});
await check('base64 图片被拒绝（400）；空 body → 400；非 http 链接 → 400', async () => {
  const png = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    'base64',
  );
  const img = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { base64: png.toString('base64'), mime: 'image/png', filename: 'x.png' },
  });
  assert.equal(img.statusCode, 400, img.body);
  assert.match(String((img.json() as Json).message), /仅支持文本文档/);
  const empty = await app.inject({ method: 'POST', url: '/api/ai/extract', headers: HEADERS, payload: {} });
  assert.equal(empty.statusCode, 400);
  const badUrl = await app.inject({
    method: 'POST',
    url: '/api/ai/extract',
    headers: HEADERS,
    payload: { url: 'ftp://example.com/a.txt' },
  });
  assert.equal(badUrl.statusCode, 400);
  assert.equal((badUrl.json() as Json).error, 'invalid_url');
});

// ===========================================================================
section('4. 未配置任何模型时 GET /api/ai/models 优雅返回空列表');
await check('清空 LLM 环境变量后 → { profiles: [], default_profile_id: null, llm_configured: false, member_byok: false }', async () => {
  const saved: Record<string, string | undefined> = {};
  const keys = ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'LLM_PROFILE_REASON_BASE_URL', 'LLM_PROFILE_REASON_API_KEY', 'LLM_PROFILE_REASON_MODEL', 'LLM_PROFILE_REASON_VISION'];
  for (const k of keys) {
    saved[k] = process.env[k];
    // 置空串（而非 delete）：覆盖 config 已读取的 env 兜底值，等价于未配置任何模型
    process.env[k] = '';
  }
  resetLlmLayerForTests();
  try {
    const res = await app.inject({ method: 'GET', url: '/api/ai/models', headers: HEADERS });
    assert.equal(res.statusCode, 200, res.body);
    const body = res.json() as Json;
    assert.deepEqual(body.profiles, []);
    assert.equal(body.default_profile_id, null);
    assert.equal(body.llm_configured, false);
    assert.equal(body.member_byok, false);
  } finally {
    for (const [k, v] of Object.entries(saved)) {
      if (v !== undefined) process.env[k] = v;
    }
    resetLlmLayerForTests();
  }
});

// ---- 收尾 ----
await app.close();
closeDb();
await new Promise<void>((resolve) => fakeServer.close(() => resolve()));
rmSync(tmpDir, { recursive: true, force: true });

console.log(`\nRESULT: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f}`);
  process.exit(1);
}
process.exit(0);
