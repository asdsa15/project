/**
 * LifeOS 1.4.7 AI 助手设置（成员 BYOK）/ 凭据解析 / feature 级配额 验收脚本。
 * 运行：cd server && npx tsx scripts/check-ai-settings.mts
 *
 * 覆盖：
 *  1. secret-box：AES-256-GCM 往返、主密钥文件生成、篡改/错密钥/非法格式失败；
 *  2. 凭据三态：成员 Key 优先于服务端 Key、服务端兜底、none；
 *  3. 保存/掩码/不返回明文/clear/清空 base_url 回退/非法 URL 拒绝/未提供 api_key 保持不变；
 *  4. 加密落库（DB 列与原始文件均非明文）；
 *  5. GET/PUT/DELETE/POST test 四个端点（本机临时 http server 模拟 OpenAI 兼容上游，校验 Authorization/baseUrl/model）；
 *  6. quota：锁按 owner:group 互不阻塞、busy 文案、feature 限额 429、getQuotaSummary、meteredCompletion 写 model_usage；
 *  7. schema.sql 新表/新列与 migrateExtraColumns 旧库幂等迁移。
 */
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
/** 定位 schema.sql：tsx 直跑（scripts/ → ../src/db）与 tsc 编译到临时目录后运行（dist/scripts/ → ../../src/db）都可用 */
function locateSchemaSql(): string {
  for (const candidate of [
    resolve(here, '../src/db/schema.sql'),
    resolve(here, '../../src/db/schema.sql'),
    resolve(here, '../../../src/db/schema.sql'),
    resolve(process.cwd(), 'src/db/schema.sql'),
  ]) {
    if (existsSync(candidate)) return candidate;
  }
  throw new Error(`找不到 schema.sql（here=${here}）`);
}
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-ai-settings-'));
const dbPath = join(tmpDir, 'ai-settings.db');

// 必须在 import config.ts 之前设置；清空可能从 server/.env 读到的大模型/密钥/限额材料，下面按用例覆盖 env 对象
process.env['DB_PATH'] = dbPath;
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-ai-settings-check-0123456789';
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

const Database = (await import('better-sqlite3')).default;
const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso, migrateExtraColumns } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');
const { sealSecret, openSecret, secretKeyFilePath } = await import('../src/lib/secret-box.js');
const {
  resolveLlmConfig,
  getLlmSettingsView,
  saveLlmSettings,
  clearLlmSettings,
  ensureMemberLlmConfigsTable,
} = await import('../src/lib/ai-credentials.js');
const {
  withQuota,
  meteredCompletion,
  getQuotaSummary,
  getWindowTokensUsed,
  getFeatureTokensUsed,
  quotaFeatureGroup,
} = await import('../src/lib/quota.js');
const { HttpError } = await import('../src/lib/sync.js');
const { resetLlmLayerForTests } = await import('../src/lib/llm.js');

let passed = 0;
const failures: string[] = [];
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

function setServerLlm(apiKey: string | undefined, baseUrl: string | undefined, model: string | undefined): void {
  env.LLM_API_KEY = apiKey;
  env.LLM_BASE_URL = baseUrl;
  env.LLM_MODEL = model;
  process.env['LLM_API_KEY'] = apiKey ?? '';
  process.env['LLM_BASE_URL'] = baseUrl ?? '';
  process.env['LLM_MODEL'] = model ?? '';
  resetLlmLayerForTests();
}

// ===== 本机临时 OpenAI 兼容上游 =====
type CapturedReq = { url: string; auth: string; body: Record<string, unknown> };
let upstreamMode: 'ok' | 'fail' = 'ok';
const captured: CapturedReq[] = [];
const upstream = createServer((req, res) => {
  let raw = '';
  req.on('data', (chunk) => {
    raw += chunk;
  });
  req.on('end', () => {
    let parsed: Record<string, unknown> = {};
    try {
      parsed = JSON.parse(raw) as Record<string, unknown>;
    } catch {
      // 保留空对象
    }
    captured.push({ url: req.url ?? '', auth: String(req.headers['authorization'] ?? ''), body: parsed });
    if (upstreamMode === 'ok') {
      res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
      res.end(
        JSON.stringify({
          id: 'cmpl-check-1',
          object: 'chat.completion',
          model: parsed['model'] ?? 'mock',
          choices: [{ index: 0, message: { role: 'assistant', content: '你好' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 11, completion_tokens: 2, total_tokens: 13 },
        }),
      );
    } else {
      res.writeHead(500, { 'content-type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ error: { message: 'mock upstream exploded', type: 'server_error' } }));
    }
  });
});
await new Promise<void>((resolveListen) => upstream.listen(0, '127.0.0.1', resolveListen));
const upstreamPort = (upstream.address() as AddressInfo).port;
const upstreamBase = `http://127.0.0.1:${upstreamPort}/v1`;

// ===== 应用与成员 =====
const ADMIN = 'admin-key-for-ai-settings-check-0123456789';
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;

async function api(method: 'GET' | 'PUT' | 'POST' | 'DELETE', url: string, apiKey: string | undefined, payload?: unknown) {
  const headers: Record<string, string> = {};
  if (apiKey) headers['x-api-key'] = apiKey;
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as object } : {}) });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body, text: res.body };
}

const createdB = await api('POST', '/api/members', ADMIN, { name: '成员B', role: 'member' });
assert.equal(createdB.status, 201, `创建成员B失败：${createdB.text.slice(0, 200)}`);
const memberB = createdB.body as { id: string; api_key: string };
const createdQ = await api('POST', '/api/members', ADMIN, { name: '配额成员Q', role: 'member' });
assert.equal(createdQ.status, 201, `创建成员Q失败：${createdQ.text.slice(0, 200)}`);
const memberQ = createdQ.body as { id: string; api_key: string };

try {
  // ================= 1. secret-box =================
  await check('secret-box：文件主密钥自动生成（32 字节、0600）、v1 格式加密且可解密往返', () => {
    env.LIFEOS_SECRET_KEY = '';
    const plain = 'sk-file-secret-abcdef123456';
    const cipher = sealSecret(plain);
    assert.match(cipher, /^v1:[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+$/);
    assert.ok(!cipher.includes(plain), '密文不应包含明文');
    assert.equal(openSecret(cipher), plain);
    const file = secretKeyFilePath();
    assert.ok(existsSync(file), '主密钥文件应已生成');
    assert.equal(dirname(file), tmpDir);
    const keyBytes = Buffer.from(readFileSync(file, 'utf8').trim(), 'base64');
    assert.equal(keyBytes.length, 32);
    if (process.platform !== 'win32') assert.equal(statSync(file).mode & 0o777, 0o600);
    const cipher2 = sealSecret(plain);
    assert.notEqual(cipher2, cipher, '随机 IV：两次加密密文应不同');
    assert.equal(openSecret(cipher2), plain);
  });

  await check('secret-box：篡改密文/篡改标签/错误密钥/非法格式均失败', () => {
    env.LIFEOS_SECRET_KEY = '';
    const plain = 'sk-tamper-check-123456';
    const cipher = sealSecret(plain);
    const [version, ivB64, tagB64, ctB64] = cipher.split(':');
    const flipFirst = (s: string) => (s[0] === 'A' ? 'B' : 'A') + s.slice(1);
    assert.throws(() => openSecret([version, ivB64, tagB64, flipFirst(ctB64!)].join(':')), /解密失败|密文/);
    assert.throws(() => openSecret([version, ivB64, flipFirst(tagB64!), ctB64].join(':')), /解密失败|密文/);
    // 错误主密钥
    env.LIFEOS_SECRET_KEY = 'another-master-key-material';
    assert.throws(() => openSecret(cipher), /解密失败/);
    const c2 = sealSecret(plain);
    assert.notEqual(c2, cipher);
    assert.equal(openSecret(c2), plain);
    env.LIFEOS_SECRET_KEY = '';
    assert.throws(() => openSecret(c2), /解密失败/);
    // 明文/版本/长度异常
    for (const bad of ['', 'garbage', 'v2:aaaa:bbbb:cccc', 'v1:aaaa:bbbb:cccc', 'v1:AAAAAAAAAAAAAAAA:AAAAAAAAAAAAAAAAAAAAAA:AAAA']) {
      let rejected = false;
      try {
        openSecret(bad);
      } catch {
        rejected = true;
      }
      assert.ok(rejected, `应拒绝格式非法的密文：${bad}`);
    }
    // 环境变量主密钥 = SHA-256(材料)：同一材料可再次解开
    env.LIFEOS_SECRET_KEY = 'stable-env-master-key';
    const c3 = sealSecret(plain);
    const c4 = sealSecret(plain);
    assert.notEqual(c3, c4);
    assert.equal(openSecret(c3), plain);
    assert.equal(openSecret(c4), plain);
    env.LIFEOS_SECRET_KEY = '';
  });

  // ================= 2. schema 与迁移 =================
  await check('schema：member_llm_configs 列齐全、ai_messages.feature 默认 chat、ensure 幂等', () => {
    const llmCols = (db.prepare('PRAGMA table_info(member_llm_configs)').all() as Array<{ name: string }>).map((c) => c.name);
    assert.deepEqual(llmCols, ['member_id', 'api_key_cipher', 'base_url', 'model', 'created_at', 'updated_at']);
    const msgCols = db.prepare('PRAGMA table_info(ai_messages)').all() as Array<{ name: string; dflt_value: string | null }>;
    const feature = msgCols.find((c) => c.name === 'feature');
    assert.ok(feature, 'ai_messages 应有 feature 列');
    assert.equal(feature!.dflt_value, "'chat'");
    ensureMemberLlmConfigsTable(db);
    ensureMemberLlmConfigsTable(db);
  });

  await check('迁移：旧库 ai_messages 缺 feature / 缺 member_llm_configs 时幂等补齐（旧消息归 chat）', () => {
    const mem = new Database(':memory:');
    try {
      mem.exec(readFileSync(locateSchemaSql(), 'utf8'));
      mem.exec('ALTER TABLE ai_messages DROP COLUMN feature');
      mem.exec('DROP TABLE member_llm_configs');
      const ts = nowIso();
      // schema.sql 开着 PRAGMA foreign_keys，先插一条成员满足 owner_id 外键
      mem
        .prepare(
          `INSERT INTO members(id,name,api_key_hash,role,joined_at,created_at,updated_at) VALUES('m1','旧库成员','hash-m1','member',?,?,?)`,
        )
        .run(ts, ts, ts);
      mem
        .prepare(
          `INSERT INTO ai_messages(id,owner_id,conversation_id,role,content,created_at,updated_at) VALUES('old-m','m1','c1','user','旧消息',?,?)`,
        )
        .run(ts, ts);
      migrateExtraColumns(mem);
      const cols = mem.prepare('PRAGMA table_info(ai_messages)').all() as Array<{ name: string }>;
      assert.equal(cols.filter((c) => c.name === 'feature').length, 1);
      const row = mem.prepare(`SELECT feature FROM ai_messages WHERE id='old-m'`).get() as { feature: string };
      assert.equal(row.feature, 'chat');
      assert.ok(
        mem.prepare(`SELECT name FROM sqlite_master WHERE type='table' AND name='member_llm_configs'`).get(),
        'migrateExtraColumns 应创建 member_llm_configs',
      );
      // 幂等：再跑一次不报错不重复加列
      migrateExtraColumns(mem);
      assert.equal(
        (mem.prepare('PRAGMA table_info(ai_messages)').all() as Array<{ name: string }>).filter((c) => c.name === 'feature').length,
        1,
      );
      // 防御性建表：删表后再 ensure 可恢复
      mem.exec('DROP TABLE member_llm_configs');
      ensureMemberLlmConfigsTable(mem);
      assert.ok(mem.prepare(`SELECT name FROM sqlite_master WHERE type='table' AND name='member_llm_configs'`).get());
    } finally {
      mem.close();
    }
  });

  // ================= 3. 凭据三态 =================
  await check('三态 none：无成员 Key 且无服务端配置 → configured=false/source=none/掩码空', () => {
    env.LIFEOS_SECRET_KEY = '';
    setServerLlm(undefined, undefined, undefined);
    clearLlmSettings(db, adminId);
    const cfg = resolveLlmConfig(db, adminId);
    assert.deepEqual(cfg, { configured: false, source: 'none', apiKey: '', baseUrl: '', model: '' });
    const view = getLlmSettingsView(db, adminId);
    assert.equal(view.configured, false);
    assert.equal(view.source, 'none');
    assert.equal(view.key_masked, '');
    assert.equal(view.has_own_key, false);
    assert.equal(view.server_configured, false);
    assert.deepEqual(view.defaults, { base_url: '', model: '' });
  });

  await check('三态 server：env 三者齐全时服务端兜底，视图 key_masked=服务端 Key 不含明文', () => {
    clearLlmSettings(db, adminId);
    setServerLlm('server-key-abcdef1234', 'https://server.example.com/v1', 'server-model');
    const cfg = resolveLlmConfig(db, adminId);
    assert.equal(cfg.configured, true);
    assert.equal(cfg.source, 'server');
    assert.equal(cfg.apiKey, 'server-key-abcdef1234');
    assert.equal(cfg.baseUrl, 'https://server.example.com/v1');
    assert.equal(cfg.model, 'server-model');
    const view = getLlmSettingsView(db, adminId);
    assert.equal(view.configured, true);
    assert.equal(view.source, 'server');
    assert.equal(view.key_masked, '服务端 Key');
    assert.equal(view.has_own_key, false);
    assert.equal(view.server_configured, true);
    assert.equal(view.base_url, 'https://server.example.com/v1');
    assert.equal(view.model, 'server-model');
    assert.deepEqual(view.defaults, { base_url: 'https://server.example.com/v1', model: 'server-model' });
    assert.ok(!JSON.stringify(view).includes('server-key-abcdef1234'), '视图不能含服务端明文 Key');
    // 环境三者缺一 → 视为未配置服务端
    setServerLlm('server-key-abcdef1234', 'https://server.example.com/v1', undefined);
    const partial = resolveLlmConfig(db, adminId);
    assert.equal(partial.configured, false);
    assert.equal(partial.source, 'none');
    setServerLlm('server-key-abcdef1234', 'https://server.example.com/v1', 'server-model');
  });

  await check('三态 member：成员 Key 优先于服务端 Key，base_url/model 空则回退 env，掩码为 sk-****+后4位', () => {
    const saved = saveLlmSettings(db, adminId, {
      api_key: '  sk-member-key-abcdefgh1234  ',
      base_url: 'https://member.example.com/v1///',
      model: '  member-model  ',
    });
    assert.equal(saved.configured, true);
    assert.equal(saved.source, 'member');
    assert.equal(saved.has_own_key, true);
    assert.equal(saved.server_configured, true);
    assert.equal(saved.key_masked, 'sk-****1234');
    assert.equal(saved.base_url, 'https://member.example.com/v1');
    assert.equal(saved.model, 'member-model');
    assert.deepEqual(saved.defaults, { base_url: 'https://server.example.com/v1', model: 'server-model' });
    assert.ok(!JSON.stringify(saved).includes('sk-member-key-abcdefgh1234'));
    const cfg = resolveLlmConfig(db, adminId);
    assert.deepEqual(cfg, {
      configured: true,
      source: 'member',
      apiKey: 'sk-member-key-abcdefgh1234',
      baseUrl: 'https://member.example.com/v1',
      model: 'member-model',
    });
    // 成员只填 Key：baseUrl/model 回退 env 默认
    saveLlmSettings(db, adminId, { base_url: '', model: '' });
    const cfgFallback = resolveLlmConfig(db, adminId);
    assert.equal(cfgFallback.source, 'member');
    assert.equal(cfgFallback.apiKey, 'sk-member-key-abcdefgh1234');
    assert.equal(cfgFallback.baseUrl, 'https://server.example.com/v1');
    assert.equal(cfgFallback.model, 'server-model');
    // 恢复成员自己的 base_url/model 供后续用例使用
    saveLlmSettings(db, adminId, { base_url: 'https://member.example.com/v1', model: 'member-model' });
  });

  // ================= 4. 保存规则 =================
  await check('保存：仅更新提供的列；api_key 空/未给保持密文不变；clear_api_key 清空；空串回退默认', () => {
    assert.equal(env.LLM_MODEL, 'server-model');
    const v1 = saveLlmSettings(db, memberB.id, {
      api_key: '  sk-memberb-secret-00001111  ',
      base_url: 'https://b.example.com/v1///',
      model: '  b-model  ',
    });
    assert.equal(v1.source, 'member');
    assert.equal(v1.key_masked, 'sk-****1111');
    assert.equal(v1.base_url, 'https://b.example.com/v1');
    assert.equal(v1.model, 'b-model');
    assert.equal(resolveLlmConfig(db, memberB.id).apiKey, 'sk-memberb-secret-00001111');
    const row1 = db.prepare('SELECT * FROM member_llm_configs WHERE member_id=?').get(memberB.id) as any;
    assert.ok(String(row1.api_key_cipher).startsWith('v1:'));
    assert.ok(!String(row1.api_key_cipher).includes('sk-memberb-secret'));
    assert.equal(openSecret(row1.api_key_cipher), 'sk-memberb-secret-00001111');
    assert.ok(row1.created_at && row1.updated_at);

    // 不提供 api_key：密文不变，仅更新 base_url/model
    const v2 = saveLlmSettings(db, memberB.id, { base_url: 'https://b2.example.com/v1', model: '' });
    assert.equal(v2.source, 'member');
    assert.equal(v2.has_own_key, true);
    assert.equal(v2.key_masked, 'sk-****1111');
    assert.equal(v2.base_url, 'https://b2.example.com/v1');
    assert.equal(v2.model, 'server-model', 'model 空串应回退 env 默认');
    const row2 = db.prepare('SELECT * FROM member_llm_configs WHERE member_id=?').get(memberB.id) as any;
    assert.equal(row2.api_key_cipher, row1.api_key_cipher, '未提供 api_key 时密文应保持不变');
    assert.equal(row2.base_url, 'https://b2.example.com/v1');
    assert.equal(row2.model, null, '空 model 应存 null');
    assert.equal(row2.created_at, row1.created_at);

    // api_key 为空白字符串：保持旧 Key
    const v3 = saveLlmSettings(db, memberB.id, { api_key: '   ' });
    assert.equal(v3.has_own_key, true);
    const row3 = db.prepare('SELECT * FROM member_llm_configs WHERE member_id=?').get(memberB.id) as any;
    assert.equal(row3.api_key_cipher, row1.api_key_cipher);

    // 清空 base_url = 置 null 回退默认（成员仍有 Key）
    const v3b = saveLlmSettings(db, memberB.id, { base_url: '' });
    assert.equal(v3b.base_url, env.LLM_BASE_URL);
    assert.equal((db.prepare('SELECT base_url FROM member_llm_configs WHERE member_id=?').get(memberB.id) as any).base_url, null);

    // clear_api_key 只清 Key → 服务端兜底
    const v4 = saveLlmSettings(db, memberB.id, { clear_api_key: true });
    assert.equal(v4.has_own_key, false);
    assert.equal(v4.source, 'server');
    assert.equal(v4.key_masked, '服务端 Key');
    assert.equal(v4.base_url, 'https://server.example.com/v1', '无个人 Key 时视图应展示服务端生效值');
    assert.equal(resolveLlmConfig(db, memberB.id).apiKey, 'server-key-abcdef1234');
    const row4 = db.prepare('SELECT * FROM member_llm_configs WHERE member_id=?').get(memberB.id) as any;
    assert.equal(row4.api_key_cipher, null);

    // 清除个人配置
    const v5 = clearLlmSettings(db, memberB.id);
    assert.equal(v5.source, 'server');
    assert.equal(v5.has_own_key, false);
    assert.equal((db.prepare('SELECT COUNT(*) c FROM member_llm_configs WHERE member_id=?').get(memberB.id) as { c: number }).c, 0);
  });

  await check('校验：非法/超长 base_url 与超长 model 被拒绝，空 base_url 回退默认', async () => {
    for (const bad of ['ftp://evil.example.com', 'not a url', 'javascript:alert(1)', 'https://x.example/' + 'a'.repeat(300)]) {
      assert.throws(
        () => saveLlmSettings(db, adminId, { base_url: bad }),
        (err: unknown) => err instanceof HttpError && err.statusCode === 400 && err.code === 'invalid_base_url',
        `应拒绝非法 base_url：${bad.slice(0, 40)}`,
      );
    }
    assert.throws(
      () => saveLlmSettings(db, adminId, { model: 'm'.repeat(121) }),
      (err: unknown) => err instanceof HttpError && err.statusCode === 400 && err.code === 'invalid_model',
    );

    // API 层 zod
    let r = await api('PUT', '/api/ai/settings', ADMIN, { base_url: 'ftp://evil.example.com' });
    assert.equal(r.status, 400);
    assert.equal(r.body.error, 'invalid_body');
    r = await api('PUT', '/api/ai/settings', ADMIN, { base_url: 'not a url' });
    assert.equal(r.status, 400);
    r = await api('PUT', '/api/ai/settings', ADMIN, { base_url: 'x'.repeat(301) });
    assert.equal(r.status, 400);
    r = await api('PUT', '/api/ai/settings', ADMIN, { api_key: 'k'.repeat(513) });
    assert.equal(r.status, 400);
    r = await api('PUT', '/api/ai/settings', ADMIN, { model: 'm'.repeat(121) });
    assert.equal(r.status, 400);
    // 400 后原配置保持不变
    assert.equal(resolveLlmConfig(db, adminId).apiKey, 'sk-member-key-abcdefgh1234');

    // 空 base_url → null 回退默认
    const v = saveLlmSettings(db, adminId, { base_url: '' });
    assert.equal(v.base_url, env.LLM_BASE_URL);
    assert.equal((db.prepare('SELECT base_url FROM member_llm_configs WHERE member_id=?').get(adminId) as any).base_url, null);
  });

  await check('加密落库：member_llm_configs 只存 v1 密文，DB 文件与 WAL 原始字节中搜不到明文', () => {
    const secret = 'sk-raw-db-scan-plaintext-778899';
    saveLlmSettings(db, memberB.id, { api_key: secret, base_url: 'https://scan.example.com/v1', model: 'scan-model' });
    const row = db.prepare('SELECT api_key_cipher FROM member_llm_configs WHERE member_id=?').get(memberB.id) as any;
    assert.ok(String(row.api_key_cipher).startsWith('v1:'));
    assert.ok(!String(row.api_key_cipher).includes(secret));
    assert.equal(openSecret(row.api_key_cipher), secret);
    db.pragma('wal_checkpoint(TRUNCATE)');
    for (const suffix of ['', '-wal', '-shm']) {
      const p = dbPath + suffix;
      if (existsSync(p)) {
        assert.ok(!readFileSync(p).includes(Buffer.from(secret)), `${suffix || '主库文件'} 原始字节不应含明文 Key`);
      }
    }
    clearLlmSettings(db, memberB.id);
  });

  // ================= 5. 设置端点 =================
  await check('API GET/PUT/DELETE：掩码、不返回明文、成员隔离、未认证 401', async () => {
    const getAdmin = await api('GET', '/api/ai/settings', ADMIN);
    assert.equal(getAdmin.status, 200);
    assert.equal(getAdmin.body.source, 'member');
    assert.equal(getAdmin.body.has_own_key, true);
    assert.equal(getAdmin.body.key_masked, 'sk-****1234');
    assert.equal(getAdmin.body.model, 'member-model');
    assert.ok(!getAdmin.text.includes('sk-member-key-abcdefgh1234'), 'GET 返回体不得含明文 Key');
    assert.equal(getAdmin.body.apiKey, undefined);
    assert.equal(getAdmin.body.api_key, undefined);

    // 成员B 看不到管理员的配置
    const getB0 = await api('GET', '/api/ai/settings', memberB.api_key);
    assert.equal(getB0.status, 200);
    assert.equal(getB0.body.has_own_key, false);
    assert.equal(getB0.body.source, 'server');
    assert.equal(getB0.body.key_masked, '服务端 Key');

    // 非 sk- 开头的 Key 掩码为 ****+后4位
    const putB = await api('PUT', '/api/ai/settings', memberB.api_key, {
      api_key: 'custom-plain-key-9876',
      base_url: 'https://custom.example.com/v1/',
      model: 'custom-model',
    });
    assert.equal(putB.status, 200);
    assert.equal(putB.body.source, 'member');
    assert.equal(putB.body.key_masked, '****9876');
    assert.equal(putB.body.base_url, 'https://custom.example.com/v1');
    assert.equal(putB.body.model, 'custom-model');
    assert.ok(!putB.text.includes('custom-plain-key-9876'), 'PUT 返回体不得含明文 Key');
    assert.equal(resolveLlmConfig(db, memberB.id).apiKey, 'custom-plain-key-9876');

    // 管理员配置不受成员B 影响
    assert.equal(resolveLlmConfig(db, adminId).apiKey, 'sk-member-key-abcdefgh1234');

    const delB = await api('DELETE', '/api/ai/settings', memberB.api_key);
    assert.equal(delB.status, 200);
    assert.equal(delB.body.has_own_key, false);
    assert.equal(delB.body.source, 'server');
    assert.equal(delB.body.key_masked, '服务端 Key');
    assert.equal((db.prepare('SELECT COUNT(*) c FROM member_llm_configs WHERE member_id=?').get(memberB.id) as { c: number }).c, 0);

    const noAuth = await api('GET', '/api/ai/settings', undefined);
    assert.equal(noAuth.status, 401);
  });

  // ================= 6. 测试连接端点（本机临时上游） =================
  await check('测试连接：未配置 → HTTP 400 llm_not_configured + 契约文案', async () => {
    setServerLlm(undefined, undefined, undefined);
    clearLlmSettings(db, memberB.id);
    const r = await api('POST', '/api/ai/settings/test', memberB.api_key, {});
    assert.equal(r.status, 400);
    assert.equal(r.body.error, 'llm_not_configured');
    assert.equal(r.body.message, '尚未配置大模型 API Key');
  });

  await check('测试连接：成功 → 用成员 baseUrl/model/Authorization，返回 ok/reply/latency，不记用量', async () => {
    // 服务端 env 指向不可达地址：若误用服务端配置会失败
    setServerLlm('server-key-should-not-be-used', 'http://127.0.0.1:1/v1', 'server-model-wrong');
    const saved = await api('PUT', '/api/ai/settings', memberB.api_key, {
      api_key: 'sk-member-test-key-12345678',
      base_url: `${upstreamBase}/`,
      model: 'member-model-for-test',
    });
    assert.equal(saved.status, 200);
    assert.equal(saved.body.base_url, upstreamBase);

    const usageBefore = (db.prepare('SELECT COUNT(*) c FROM model_usage WHERE owner_id=?').get(memberB.id) as { c: number }).c;
    const msgBefore = (db.prepare('SELECT COUNT(*) c FROM ai_messages WHERE owner_id=?').get(memberB.id) as { c: number }).c;
    captured.length = 0;
    upstreamMode = 'ok';
    const r = await api('POST', '/api/ai/settings/test', memberB.api_key, {});
    assert.equal(r.status, 200);
    assert.equal(r.body.ok, true);
    assert.equal(r.body.model, 'member-model-for-test');
    assert.equal(r.body.reply, '你好');
    assert.equal(typeof r.body.latency_ms, 'number');
    assert.ok(r.body.latency_ms >= 0);
    assert.equal(r.body.error, undefined);

    assert.equal(captured.length, 1, '应恰好请求一次上游');
    const req = captured[0]!;
    assert.equal(req.url, '/v1/chat/completions');
    assert.equal(req.auth, 'Bearer sk-member-test-key-12345678', '应使用成员 Key');
    assert.equal(req.body['model'], 'member-model-for-test', '应使用成员 model');
    assert.equal(req.body['stream'], false);
    assert.equal(req.body['max_tokens'], 16);
    assert.equal(req.body['temperature'], 0);
    assert.deepEqual(req.body['messages'], [{ role: 'user', content: '请只回复两个字：你好' }]);

    const usageAfter = (db.prepare('SELECT COUNT(*) c FROM model_usage WHERE owner_id=?').get(memberB.id) as { c: number }).c;
    const msgAfter = (db.prepare('SELECT COUNT(*) c FROM ai_messages WHERE owner_id=?').get(memberB.id) as { c: number }).c;
    assert.equal(usageAfter, usageBefore, '测试连接不记 model_usage');
    assert.equal(msgAfter, msgBefore, '测试连接不写 ai_messages');
  });

  await check('测试连接：上游 500 → HTTP 200 + ok:false + 错误文本截断 ≤200 字', async () => {
    captured.length = 0;
    upstreamMode = 'fail';
    const r = await api('POST', '/api/ai/settings/test', memberB.api_key, {});
    assert.equal(r.status, 200);
    assert.equal(r.body.ok, false);
    assert.equal(r.body.model, 'member-model-for-test');
    assert.equal(typeof r.body.latency_ms, 'number');
    assert.equal(typeof r.body.error, 'string');
    assert.ok(r.body.error.includes('LLM HTTP 500'), `错误应包含上游状态码：${r.body.error}`);
    assert.ok(r.body.error.length <= 200, '错误消息应截断到 200 字');
    assert.equal(r.body.reply, undefined);
    assert.equal(captured.length, 1);
    upstreamMode = 'ok';
  });

  await check('测试连接：成员未配置 Key → 服务端 env 兜底并带服务端 Authorization/model', async () => {
    clearLlmSettings(db, memberB.id);
    setServerLlm('server-key-fallback-9999', upstreamBase, 'server-model-fallback');
    captured.length = 0;
    const r = await api('POST', '/api/ai/settings/test', memberB.api_key, {});
    assert.equal(r.status, 200);
    assert.equal(r.body.ok, true);
    assert.equal(r.body.model, 'server-model-fallback');
    assert.equal(captured.length, 1);
    assert.equal(captured[0]!.url, '/v1/chat/completions');
    assert.equal(captured[0]!.auth, 'Bearer server-key-fallback-9999');
    assert.equal(captured[0]!.body['model'], 'server-model-fallback');
    // 视图 source 显示 server
    const view = await api('GET', '/api/ai/settings', memberB.api_key);
    assert.equal(view.body.source, 'server');
    assert.equal(view.body.key_masked, '服务端 Key');
    assert.ok(!view.text.includes('server-key-fallback-9999'));
  });

  // ================= 7. quota =================
  await check('quota 分组映射：识图三 feature → recognize，chat/plan/… 各自成组，未知 → other', () => {
    assert.equal(quotaFeatureGroup('form-image'), 'recognize');
    assert.equal(quotaFeatureGroup('payment-image'), 'recognize');
    assert.equal(quotaFeatureGroup('course-image'), 'recognize');
    assert.equal(quotaFeatureGroup('chat'), 'chat');
    assert.equal(quotaFeatureGroup('plan'), 'plan');
    assert.equal(quotaFeatureGroup('briefing'), 'briefing');
    assert.equal(quotaFeatureGroup('weekly'), 'weekly');
    assert.equal(quotaFeatureGroup('monthly'), 'monthly');
    assert.equal(quotaFeatureGroup('something-new'), 'other');
  });

  await check('quota 汇总：零用量固定含 chat/recognize/plan，limit/remaining 为 null', () => {
    env.AI_FEATURE_TOKEN_LIMITS = '';
    env.AI_WINDOW_TOKEN_LIMIT = 5_000_000;
    const s = getQuotaSummary(memberQ.id);
    assert.equal(s.window_hours, 5);
    assert.equal(s.window_limit, 5_000_000);
    assert.equal(s.window_used, 0);
    assert.equal(s.remaining, 5_000_000);
    assert.deepEqual(
      s.features.map((f: { key: string }) => f.key),
      ['chat', 'recognize', 'plan'],
    );
    assert.deepEqual(
      s.features.map((f: { label: string }) => f.label),
      ['对话', '识图', '规划'],
    );
    for (const f of s.features as Array<{ used: number; limit: number | null; remaining: number | null }>) {
      assert.equal(f.used, 0);
      assert.equal(f.limit, null);
      assert.equal(f.remaining, null);
    }
  });

  await check('quota 锁：chat 进行中 plan/识图可并发；同组并发 busy 文案按组区分；释放后可重入', async () => {
    env.AI_FEATURE_TOKEN_LIMITS = '';
    let releaseChat!: () => void;
    let chatEntered!: () => void;
    const chatGate = new Promise<void>((r) => {
      releaseChat = r;
    });
    const entered = new Promise<void>((r) => {
      chatEntered = r;
    });
    const chatRun = withQuota(memberQ.id, 'chat', async () => {
      chatEntered();
      await chatGate;
      return 'chat-done';
    });
    await entered;

    // 不同组互不阻塞
    assert.equal(await withQuota(memberQ.id, 'plan', async () => 'plan-done'), 'plan-done');
    let releaseRec!: () => void;
    const recGate = new Promise<void>((r) => {
      releaseRec = r;
    });
    const recRun = withQuota(memberQ.id, 'form-image', async () => {
      await recGate;
      return 'rec-done';
    });
    await new Promise((r) => setTimeout(r, 15));

    // 同组 chat 第二次 → 通用 busy 文案
    await expectHttpError(
      () => withQuota(memberQ.id, 'chat', async () => 'never'),
      429,
      'busy',
      '已有 AI 请求正在进行，请稍后再试',
    );
    // 同组识图（不同原始 feature 名，同一 recognize 组）→ 识图专属 busy 文案
    await expectHttpError(
      () => withQuota(memberQ.id, 'payment-image', async () => 'never'),
      429,
      'busy',
      '已有识图请求正在进行，请稍后再试',
    );

    releaseRec();
    assert.equal(await recRun, 'rec-done');
    releaseChat();
    assert.equal(await chatRun, 'chat-done');
    // 释放后同组可再次进入
    assert.equal(await withQuota(memberQ.id, 'chat', async () => 'again'), 'again');
    assert.equal(await withQuota(memberQ.id, 'course-image', async () => 'rec-again'), 'rec-again');
  });

  await check('quota 用量与 feature 限额：ai_messages+model_usage 分组合计、429 文案、summary 固定与扩展项', async () => {
    env.AI_FEATURE_TOKEN_LIMITS = JSON.stringify({ chat: 3_000_000, recognize: 500_000, monthly: 100 });
    env.AI_WINDOW_TOKEN_LIMIT = 5_000_000;
    const ts = nowIso();
    const insUsage = db.prepare(
      'INSERT INTO model_usage(owner_id,feature,prompt,completion,total,created_at) VALUES(?,?,?,?,?,?)',
    );
    insUsage.run(memberQ.id, 'chat', 1_000_000, 2_000_000, 3_000_000, ts);
    insUsage.run(memberQ.id, 'payment-image', 200_000, 50_000, 250_000, ts);
    insUsage.run(memberQ.id, 'course-image', 200_000, 50_000, 250_000, ts);
    insUsage.run(memberQ.id, 'briefing', 4, 3, 7, ts);
    const insMsg = db.prepare(
      `INSERT INTO ai_messages(id,owner_id,conversation_id,role,content,feature,tokens_used,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?)`,
    );
    insMsg.run('q-m1', memberQ.id, 'conv-q', 'user', 'hello', 'chat', 2000, ts, ts);
    insMsg.run('q-m2', memberQ.id, 'conv-q', 'assistant', 'hi', 'plan', 1000, ts, ts);

    const s = getQuotaSummary(memberQ.id);
    const byKey: Record<string, { key: string; label: string; used: number; limit: number | null; remaining: number | null }> =
      Object.fromEntries((s.features as Array<{ key: string }>).map((f) => [(f as { key: string }).key, f as any]));
    assert.equal(byKey['chat']!.used, 3_002_000, 'chat = ai_messages(feature=chat) + model_usage(feature=chat)');
    assert.equal(byKey['chat']!.limit, 3_000_000);
    assert.equal(byKey['chat']!.remaining, 0);
    assert.equal(byKey['recognize']!.used, 500_000, 'recognize = 三个识图 feature 的 model_usage 合计');
    assert.equal(byKey['recognize']!.limit, 500_000);
    assert.equal(byKey['recognize']!.remaining, 0);
    assert.equal(byKey['plan']!.used, 1000, 'plan = ai_messages(feature=plan)');
    assert.equal(byKey['plan']!.limit, null);
    assert.equal(byKey['plan']!.remaining, null);
    assert.equal(byKey['briefing']!.used, 7);
    assert.equal(byKey['briefing']!.limit, null);
    assert.equal(byKey['monthly']!.used, 0);
    assert.equal(byKey['monthly']!.limit, 100);
    assert.equal(byKey['monthly']!.remaining, 100);
    assert.equal(byKey['other'], undefined);
    assert.deepEqual(
      s.features.map((f: { key: string }) => f.key),
      ['chat', 'recognize', 'plan', 'briefing', 'monthly'],
    );
    const expectedTotal = 3_000_000 + 500_000 + 7 + 2000 + 1000;
    assert.equal(s.window_used, expectedTotal, '全局口径 = ai_messages + model_usage 全部');
    assert.equal(getWindowTokensUsed(memberQ.id), expectedTotal);
    assert.equal(s.remaining, 5_000_000 - expectedTotal);
    assert.equal(getFeatureTokensUsed(memberQ.id, 'recognize'), 500_000);

    // chat 限额已到 → 429 quota_exceeded + 对话文案
    await expectHttpError(
      () => withQuota(memberQ.id, 'chat', async () => 'never'),
      429,
      'quota_exceeded',
      '近 5 小时对话额度已用完',
    );
    // recognize 组：用原始 feature payment-image 调也命中识图限额与文案
    await expectHttpError(
      () => withQuota(memberQ.id, 'payment-image', async () => 'never'),
      429,
      'quota_exceeded',
      '近 5 小时识图额度已用完',
    );
    // plan 未配 feature 限额，且全局未超 → 仍可执行
    assert.equal(await withQuota(memberQ.id, 'plan', async () => 'ok'), 'ok');
    // monthly 限额 100 未用满 → 可执行
    assert.equal(await withQuota(memberQ.id, 'monthly', async () => 'ok'), 'ok');

    // 全局 AI_WINDOW_TOKEN_LIMIT 口径不变：等于当前总用量即触发全局 429
    env.AI_WINDOW_TOKEN_LIMIT = expectedTotal;
    await expectHttpError(
      () => withQuota(memberQ.id, 'plan', async () => 'never'),
      429,
      'quota_exceeded',
      '近 5 小时 AI 配额已用完',
    );
    env.AI_WINDOW_TOKEN_LIMIT = 5_000_000;
    env.AI_FEATURE_TOKEN_LIMITS = '';
  });

  await check('quota 按 feature 组隔离：识图额度耗尽不影响 chat/plan；chat 持锁时识图先报额度不足、chat 报 busy', async () => {
    env.AI_FEATURE_TOKEN_LIMITS = JSON.stringify({ recognize: 1 });
    env.AI_WINDOW_TOKEN_LIMIT = 5_000_000;
    db.prepare('DELETE FROM model_usage WHERE owner_id=?').run(memberB.id);
    db.prepare('DELETE FROM ai_messages WHERE owner_id=?').run(memberB.id);
    db.prepare(
      'INSERT INTO model_usage(owner_id,feature,prompt,completion,total,created_at) VALUES(?,?,?,?,?,?)',
    ).run(memberB.id, 'form-image', 1, 0, 1, nowIso());
    setServerLlm('group-key-123456', upstreamBase, 'meter-model');
    captured.length = 0;
    upstreamMode = 'ok';

    // 识图组已超额 → 429 识图文案，上游不被调用、不写用量
    await expectHttpError(
      () =>
        meteredCompletion(memberB.id, 'payment-image', [{ role: 'user', content: '票据' }], { timeoutMs: 5000 }),
      429,
      'quota_exceeded',
      '近 5 小时识图额度已用完',
    );
    assert.equal(captured.length, 0, '识图额度耗尽时不应调用上游');
    assert.equal(
      (db.prepare('SELECT COUNT(*) c FROM model_usage WHERE owner_id=?').get(memberB.id) as { c: number }).c,
      1,
      '识图额度耗尽时不应新增 model_usage',
    );

    // 同一成员 chat 组仍有额度、无锁：真实走 meteredCompletion 成功，用量记在原始 feature=chat 上
    const chatRes = await meteredCompletion(memberB.id, 'chat', [{ role: 'user', content: 'hello' }], {
      timeoutMs: 5000,
    });
    assert.equal(chatRes.content, '你好');
    assert.equal(captured.length, 1, 'chat 组不受识图额度耗尽影响');
    const chatRow = db
      .prepare("SELECT feature,prompt,completion,total FROM model_usage WHERE owner_id=? AND feature='chat'")
      .get(memberB.id) as { feature: string; prompt: number; completion: number; total: number } | undefined;
    assert.equal(chatRow?.feature, 'chat');
    assert.equal(chatRow?.total, 13);

    // plan / 识图三 feature 之外的组未被识图限额牵连
    assert.equal(await withQuota(memberB.id, 'plan', async () => 'plan-ok'), 'plan-ok');

    // chat 持锁进行中：识图请求先命中自己的额度（quota_exceeded 而非 busy）；同组 chat 才报 busy
    let releaseChat!: () => void;
    let chatEntered!: () => void;
    const chatGate = new Promise<void>((r) => {
      releaseChat = r;
    });
    const entered = new Promise<void>((r) => {
      chatEntered = r;
    });
    const chatRun = withQuota(memberB.id, 'chat', async () => {
      chatEntered();
      await chatGate;
      return 'held';
    });
    await entered;
    await expectHttpError(
      () => withQuota(memberB.id, 'course-image', async () => 'never'),
      429,
      'quota_exceeded',
      '近 5 小时识图额度已用完',
    );
    await expectHttpError(
      () => withQuota(memberB.id, 'chat', async () => 'never'),
      429,
      'busy',
      '已有 AI 请求正在进行，请稍后再试',
    );
    // 另一组 plan 在 chat 持锁期间未被阻塞（锁粒度为 feature 组）
    assert.equal(await withQuota(memberB.id, 'plan', async () => 'plan-during-chat'), 'plan-during-chat');
    releaseChat();
    assert.equal(await chatRun, 'held');
    env.AI_FEATURE_TOKEN_LIMITS = '';
  });

  await check('quota 限额：AI_FEATURE_TOKEN_LIMITS 非法 JSON 只告警不崩溃', () => {
    env.AI_FEATURE_TOKEN_LIMITS = '{not-valid-json';
    const warns: string[] = [];
    const origWarn = console.warn;
    console.warn = (...args: unknown[]) => {
      warns.push(args.map((a) => String(a)).join(' '));
    };
    let summary: any;
    try {
      summary = getQuotaSummary(memberQ.id);
    } finally {
      console.warn = origWarn;
    }
    assert.ok(summary, '非法 JSON 不应导致 getQuotaSummary 抛错');
    const chat = (summary.features as Array<{ key: string; limit: number | null }>).find((f) => f.key === 'chat');
    assert.equal(chat?.limit, null);
    assert.ok(warns.some((w) => w.includes('AI_FEATURE_TOKEN_LIMITS')), '应 console.warn 提示非法 JSON');
    env.AI_FEATURE_TOKEN_LIMITS = '';
  });

  await check('meteredCompletion：按原始 feature 写 model_usage；限额命中时不调用上游不写用量', async () => {
    env.AI_FEATURE_TOKEN_LIMITS = '';
    setServerLlm('meter-key-123456', upstreamBase, 'meter-model');
    db.prepare('DELETE FROM model_usage WHERE owner_id=?').run(memberB.id);
    captured.length = 0;
    upstreamMode = 'ok';
    const res = await meteredCompletion(memberB.id, 'form-image', [{ role: 'user', content: '看一下这张票据' }], {
      maxTokens: 12,
      timeoutMs: 5000,
    });
    assert.equal(res.content, '你好');
    assert.equal(captured.length, 1);
    assert.equal(captured[0]!.auth, 'Bearer meter-key-123456');
    assert.equal(captured[0]!.body['model'], 'meter-model');
    const rows = db
      .prepare('SELECT feature,prompt,completion,total FROM model_usage WHERE owner_id=? ORDER BY id')
      .all(memberB.id) as Array<{ feature: string; prompt: number; completion: number; total: number }>;
    assert.equal(rows.length, 1);
    assert.equal(rows[0]!.feature, 'form-image', 'model_usage.feature 应写原始 feature 而非配额组名');
    assert.equal(rows[0]!.prompt, 11);
    assert.equal(rows[0]!.completion, 2);
    assert.equal(rows[0]!.total, 13);
    // 该组用量（13）达到 recognize 限额 → 429，上游不被调用、不新增 model_usage
    env.AI_FEATURE_TOKEN_LIMITS = JSON.stringify({ recognize: 13 });
    captured.length = 0;
    await expectHttpError(
      () =>
        meteredCompletion(memberB.id, 'form-image', [{ role: 'user', content: 'again' }], { timeoutMs: 5000 }),
      429,
      'quota_exceeded',
      '近 5 小时识图额度已用完',
    );
    assert.equal(captured.length, 0, '限额命中时不应调用上游');
    assert.equal(
      (db.prepare('SELECT COUNT(*) c FROM model_usage WHERE owner_id=?').get(memberB.id) as { c: number }).c,
      1,
      '限额命中时不应写 model_usage',
    );
    env.AI_FEATURE_TOKEN_LIMITS = '';
  });
} finally {
  try {
    await app.close();
  } catch {
    // 忽略关闭异常
  }
  try {
    await new Promise<void>((r) => upstream.close(() => r()));
  } catch {
    // 忽略关闭异常
  }
  closeDb();
  try {
    rmSync(tmpDir, { recursive: true, force: true });
  } catch {
    // 临时目录清理失败不影响验收结果
  }
}

console.log(`\n结果：${passed} 项通过，${failures.length} 项失败`);
if (failures.length > 0) {
  for (const f of failures) console.error(' - ' + f);
  process.exitCode = 1;
}
