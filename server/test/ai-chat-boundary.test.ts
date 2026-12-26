/**
 * 云端聊天入口的服务端数据边界：健康/证件在落库与调用模型前拒绝；取件凭证与手机号剥离后发送。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync } from 'node:fs';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type Json = Record<string, any>;
const captured: string[] = [];
const fakeServer = createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    captured.push(raw);
    const body = JSON.parse(raw || '{}') as Json;
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(
      JSON.stringify({
        model: body['model'] ?? 'fake-main',
        choices: [{ index: 0, message: { content: '好的' }, finish_reason: 'stop' }],
        usage: { prompt_tokens: 12, completion_tokens: 4, total_tokens: 16 },
      }),
    );
  });
});
await new Promise<void>((resolve) => fakeServer.listen(0, '127.0.0.1', () => resolve()));
const port = (fakeServer.address() as AddressInfo).port;

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-ai-chat-boundary-'));
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = 'lof_ai_chat_boundary_admin_key_0123456789';
process.env.LIFEOS_ADMIN_NAME = '边界管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
process.env.LLM_API_KEY = 'sk-test-key-0123456789';
process.env.LLM_BASE_URL = `http://127.0.0.1:${port}/v1`;
process.env.LLM_MODEL = 'fake-main';
process.env.LLM_PROFILE_MAIN_MAX_CONTEXT = '24000';
process.env.LLM_PROFILES = 'main';
process.env.LLM_STATE_PERSIST = '0';
process.env.AI_WINDOW_TOKEN_LIMIT = '5000000';

const { buildApp } = await import('../src/app.js');
const { bootstrapAdmin } = await import('../src/auth/index.js');
bootstrapAdmin();
const app = await buildApp();
const ADMIN_KEY = process.env.LIFEOS_ADMIN_KEY;

async function chat(payload: Json) {
  return app.inject({
    method: 'POST',
    url: '/api/ai/chat',
    headers: { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' },
    payload: { stream: false, ...payload },
  });
}

async function plan(payload: Json) {
  return app.inject({
    method: 'POST',
    url: '/api/ai/plan',
    headers: { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' },
    payload: { stream: false, ...payload },
  });
}

test('受限聊天内容被 403 拒绝且模型服务器收不到请求', async () => {
  captured.length = 0;
  const res = await chat({ message: '帮我看看这份体检报告，血压 150' });
  assert.equal(res.statusCode, 403, res.body);
  assert.equal(res.json().error, 'boundary_blocked_health');
  assert.equal(captured.length, 0);
});

test('附带证件/健康文档在发送前整单拒绝', async () => {
  captured.length = 0;
  for (const text of ['居民身份证号 110101199001011234', '我的用药记录：阿莫西林每日三次']) {
    const res = await chat({ message: '帮我整理这份资料', documents: [{ name: '资料', text }] });
    assert.equal(res.statusCode, 403, res.body);
    assert.match(res.json().error, /^boundary_blocked_/);
  }
  assert.equal(captured.length, 0);
});

test('取件凭证与手机号过服务端也不进入模型请求', async () => {
  captured.length = 0;
  const res = await chat({
    message: '取件码为：66-2-1708，到了联系 13800138000',
    documents: [{ name: '取件短信', text: '取货号 A1-9527 请到东门' }],
  });
  assert.equal(res.statusCode, 200, res.body);
  assert.equal(captured.length, 1);
  assert.equal(captured[0]!.includes('66-2-1708'), false);
  assert.equal(captured[0]!.includes('13800138000'), false);
  assert.equal(captured[0]!.includes('A1-9527'), false);
  assert.ok(captured[0]!.includes('取件凭证已本地保留'));
  assert.ok(captured[0]!.includes('手机号已脱敏'));
});

test('AI 规划入口同样在模型调用前拒绝受限内容', async () => {
  captured.length = 0;
  const res = await plan({ goal: '根据我的体检报告安排饮食，血压 150', scene: 'week' });
  assert.equal(res.statusCode, 403, res.body);
  assert.equal(res.json().error, 'boundary_blocked_health');
  assert.equal(captured.length, 0);
});

test('AI 规划入口剥离取件凭证与手机号后再送模型', async () => {
  captured.length = 0;
  const res = await plan({ goal: '周五 18:00 到东门取件，取件码为：66-2-1708，联系 13800138000', scene: 'week' });
  assert.equal(res.statusCode, 200, res.body);
  assert.ok(captured.length >= 1);
  for (const raw of captured) {
    assert.equal(raw.includes('66-2-1708'), false);
    assert.equal(raw.includes('13800138000'), false);
  }
  assert.ok(captured[0]!.includes('取件凭证已本地保留'));
  assert.ok(captured[0]!.includes('手机号已脱敏'));
});

test.after(async () => {
  await app.close();
  await new Promise<void>((resolve) => fakeServer.close(() => resolve()));
});
