/**
 * LifeOS v1.6 模型抽象层（F）验收脚本。
 *
 * 覆盖：
 *  1. 注册表解析：LLM_PROFILES / LLM_PROFILE_<id>_*、旧 LLM_* 完全兼容、保留/重名/缺省能力；
 *  2. 能力矩阵：声明能力与 probe 结果取交集（声明 false 恒为 false），maxContext 以声明为准；
 *  3. feature 路由解析：chat / report(JSON 推断) / vision(图片推断) / plan / 别名 form-image→vision / default；
 *  4. 能力降级：tools、jsonMode 不支持的自动裁剪；stream 不支持的退化为单帧；
 *  5. 失败自动降级：候选 500 → 下一可用 profile；流式未输出前可降级、已输出后中断不静默拼接；
 *  6. vision 能力筛选与无可用 profile 的明确报错；maxContext 超限跳过并降级；
 *  7. 影子流量：并行、只写审计（shadow=true）不返回、不影响主调用结果；
 *  8. 热更新（路由/灰度/删除/禁用/灰度提升/回滚）无需重启，落库后 reload 可恢复；
 *  9. 管理 API 仅 admin；overview 全量脱敏（不出现任何明文 key）；probe 连通性与能力写回；
 *  10. 成员 BYOK 优先（绕过服务端路由、用成员 key + 主 profile 端点）、显式 credentials 直连自定义上游；
 *  11. HTTP 端到端：POST /api/ai/chat 经抽象层完成调用并记录审计（ownerId / prompt_version / profile_id）。
 *
 * 运行（避免 tsx 在某些 Windows 环境 EPERM；临时目录放 server/.check-llm，跑完删除）：
 *   cd server
 *   npx tsc --outDir .check-llm --rootDir . --target ES2022 --module NodeNext --moduleResolution NodeNext \
 *     --skipLibCheck --esModuleInterop --allowSyntheticDefaultImports --resolveJsonModule scripts/check-llm-layer.mts
 *   Copy-Item src/db/schema.sql .check-llm/src/db/schema.sql -Force
 *   node .check-llm/scripts/check-llm-layer.mjs
 * （`npx tsx scripts/check-llm-layer.mts` 亦可，脚本本身不依赖 tsx 专有语法。）
 *
 * 不读取 server/.env：所有用到的环境变量均在 import config 之前显式覆盖；临时 DB/密钥文件位于系统临时目录。
 */
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ============================================================================
// 0. 测试用 mock 上游（本机随机端口，OpenAI 兼容 /v1/chat/completions）
// ============================================================================
type MockCaps = { tools: boolean; vision: boolean; jsonMode: boolean; stream: boolean };
type CapturedReq = { profile: string; path: string; auth: string; body: any };
type CandidateMode = 'ok' | 'fail' | 'fail-mid-stream';

const MOCK_PROFILES: Record<string, { caps: MockCaps }> = {
  main: { caps: { tools: true, vision: true, jsonMode: true, stream: true } },
  cheap: { caps: { tools: false, vision: false, jsonMode: true, stream: true } },
  vision: { caps: { tools: false, vision: true, jsonMode: false, stream: false } },
  candidate: { caps: { tools: true, vision: true, jsonMode: true, stream: true } },
  broken: { caps: { tools: true, vision: true, jsonMode: true, stream: true } },
  alt: { caps: { tools: true, vision: true, jsonMode: true, stream: true } },
};

const SECRETS = {
  main: 'sk-main-secret-1114444',
  cheap: 'sk-cheap-secret-2225555',
  vision: 'sk-vision-secret-3336666',
  candidate: 'sk-candidate-secret-7778888',
  broken: 'sk-broken-secret-9990000',
  alt: 'sk-alt-secret-5551234',
  member: 'sk-member-secret-888999777',
  direct: 'sk-direct-secret-666555444',
};
const ALL_SECRETS = Object.values(SECRETS);
const MASKED_PATTERN = /sk-[A-Za-z0-9_-]{8,}/;

const captured: CapturedReq[] = [];
const modes: { candidate: CandidateMode } = { candidate: 'ok' };

function hasImagePart(messages: unknown): boolean {
  if (!Array.isArray(messages)) return false;
  return messages.some((m: any) => Array.isArray(m?.content) && m.content.some((p: any) => p?.type === 'image_url' || p?.type === 'image'));
}

function mockText(profile: string, jsonMode: boolean, hasImage: boolean): string {
  if (jsonMode) return JSON.stringify(hasImage ? { profile, kind: 'vision-json' } : { profile });
  if (hasImage) {
    if (profile === 'vision') return 'vision-ok';
    return `${profile}-vision-ok`;
  }
  switch (profile) {
    case 'main':
      return 'main-ok';
    case 'cheap':
      return 'cheap-ok';
    case 'vision':
      return 'vision-plain';
    case 'candidate':
      return 'candidate-ok';
    case 'alt':
      return 'alt-ok';
    default:
      return `${profile}-ok`;
  }
}

function sendJson(res: import('node:http').ServerResponse, status: number, body: unknown): void {
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(body));
}

const upstream = createServer((req, res) => {
  void (async () => {
    let raw = '';
    for await (const chunk of req) raw += String(chunk);
    let body: any = {};
    try {
      body = JSON.parse(raw);
    } catch {
      body = {};
    }
    const pathname = new URL(req.url ?? '/', 'http://127.0.0.1').pathname;
    const match = /^\/([a-z-]+)\/v1\/chat\/completions$/.exec(pathname);
    const profile = match?.[1] ?? '';
    const auth = String(req.headers['authorization'] ?? '');
    if (!match || !MOCK_PROFILES[profile]) {
      sendJson(res, 404, { error: { message: `mock: unknown path ${pathname}` } });
      return;
    }
    captured.push({ profile, path: pathname, auth, body });
    const spec = MOCK_PROFILES[profile]!;

    if (profile === 'broken') {
      // 故意把收到的 key 原样回显在错误体里：用于验证错误/探活结果的脱敏
      sendJson(res, 401, { error: { message: `Incorrect API key provided: ${auth.replace(/^Bearer\s+/i, '')}.` } });
      return;
    }
    if (profile === 'candidate' && modes.candidate === 'fail') {
      sendJson(res, 500, { error: { message: 'candidate upstream exploded' } });
      return;
    }
    if (profile === 'candidate' && modes.candidate === 'fail-mid-stream') {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8', 'cache-control': 'no-cache' });
      res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { content: 'partial-' } }] })}\n\n`);
      res.on('error', () => undefined);
      setTimeout(() => res.destroy(new Error('mock stream break')), 30);
      return;
    }

    const wantsStream = body?.stream === true;
    const jsonMode = body?.response_format !== undefined && body?.response_format !== null;
    const hasImage = hasImagePart(body?.messages);
    // mock 忠实反映自身能力：不支持的请求参数直接 400（这样 probe 才能测出真实能力）
    if (Array.isArray(body?.tools) && body.tools.length > 0 && !spec.caps.tools) {
      sendJson(res, 400, { error: { message: `${profile} mock does not support tools` } });
      return;
    }
    if (jsonMode && !spec.caps.jsonMode) {
      sendJson(res, 400, { error: { message: `${profile} mock does not support response_format` } });
      return;
    }
    const text = mockText(profile, jsonMode, hasImage);

    if (wantsStream && spec.caps.stream) {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8', 'cache-control': 'no-cache' });
      const mid = Math.ceil(text.length / 2);
      for (const part of [text.slice(0, mid), text.slice(mid)]) {
        if (part) res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { content: part } }] })}\n\n`);
      }
      res.write(`data: ${JSON.stringify({ choices: [], usage: { prompt_tokens: 7, completion_tokens: 6, total_tokens: 13 } })}\n\n`);
      res.write('data: [DONE]\n\n');
      res.end();
      return;
    }

    sendJson(res, 200, {
      id: `cmpl-${profile}`,
      object: 'chat.completion',
      model: body?.model ?? 'mock',
      choices: [{ index: 0, message: { role: 'assistant', content: text }, finish_reason: 'stop' }],
      usage: { prompt_tokens: 11, completion_tokens: 2, total_tokens: 13 },
    });
  })().catch((err: unknown) => {
    try {
      sendJson(res, 500, { error: { message: `mock crashed: ${String(err)}` } });
    } catch {
      // 响应已结束/连接已销毁
    }
  });
});
await new Promise<void>((resolveListen) => upstream.listen(0, '127.0.0.1', resolveListen));
const upstreamPort = (upstream.address() as AddressInfo).port;
const base = `http://127.0.0.1:${upstreamPort}`;

// ============================================================================
// 1. 隔离环境（必须在 import config 之前）：临时 DB、固定旧 LLM_* + 多 profile
// ============================================================================
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-llm-layer-'));
const dbPath = join(tmpDir, 'llm-layer.db');
const ADMIN = 'admin-key-for-llm-layer-check-0123456789';

function setEnv(key: string, value: string): void {
  process.env[key] = value;
}
setEnv('DB_PATH', dbPath);
setEnv('LOG_LEVEL', 'error');
setEnv('NODE_ENV', 'test');
setEnv('RATE_LIMIT_PER_MIN', '100000');
setEnv('LIFEOS_ADMIN_KEY', ADMIN);
setEnv('LIFEOS_ADMIN_NAME', '管理员');
setEnv('LIFEOS_SECRET_KEY', 'llm-layer-check-master-key-material-0123456789');
setEnv('AI_TOOLS_MODE', 'auto');
setEnv('AI_WINDOW_HOURS', '5');
setEnv('AI_WINDOW_TOKEN_LIMIT', '5000000');
setEnv('AI_FEATURE_TOKEN_LIMITS', '');
setEnv('LLM_STATE_PERSIST', '1');
// 旧主模型 env 完全兼容：main 只显式覆盖能力，不再重复声明 base/key/model
setEnv('LLM_BASE_URL', `${base}/main/v1`);
setEnv('LLM_API_KEY', SECRETS.main);
setEnv('LLM_MODEL', 'main-model');
setEnv('LLM_PROFILES', 'main,cheap,vision,candidate,broken');
setEnv('LLM_PROFILE_MAIN_TOOLS', '1');
setEnv('LLM_PROFILE_MAIN_VISION', '1');
setEnv('LLM_PROFILE_MAIN_JSON_MODE', '1');
setEnv('LLM_PROFILE_MAIN_STREAM', '1');
setEnv('LLM_PROFILE_MAIN_MAX_CONTEXT', '64000');
setEnv('LLM_PROFILE_CHEAP_BASE_URL', `${base}/cheap/v1`);
setEnv('LLM_PROFILE_CHEAP_API_KEY', SECRETS.cheap);
setEnv('LLM_PROFILE_CHEAP_MODEL', 'cheap-model');
setEnv('LLM_PROFILE_CHEAP_TOOLS', '0');
setEnv('LLM_PROFILE_CHEAP_VISION', '0');
setEnv('LLM_PROFILE_CHEAP_JSON_MODE', '1');
setEnv('LLM_PROFILE_CHEAP_STREAM', '1');
setEnv('LLM_PROFILE_CHEAP_MAX_CONTEXT', '32000');
setEnv('LLM_PROFILE_VISION_BASE_URL', `${base}/vision/v1`);
setEnv('LLM_PROFILE_VISION_API_KEY', SECRETS.vision);
setEnv('LLM_PROFILE_VISION_MODEL', 'vision-model');
setEnv('LLM_PROFILE_VISION_TOOLS', '0');
setEnv('LLM_PROFILE_VISION_VISION', '1');
setEnv('LLM_PROFILE_VISION_JSON_MODE', '0');
setEnv('LLM_PROFILE_VISION_STREAM', '0');
setEnv('LLM_PROFILE_VISION_MAX_CONTEXT', '16000');
setEnv('LLM_PROFILE_CANDIDATE_BASE_URL', `${base}/candidate/v1`);
setEnv('LLM_PROFILE_CANDIDATE_API_KEY', SECRETS.candidate);
setEnv('LLM_PROFILE_CANDIDATE_MODEL', 'candidate-model');
setEnv('LLM_PROFILE_CANDIDATE_TOOLS', '1');
setEnv('LLM_PROFILE_CANDIDATE_VISION', '1');
setEnv('LLM_PROFILE_CANDIDATE_JSON_MODE', '1');
setEnv('LLM_PROFILE_CANDIDATE_STREAM', '1');
setEnv('LLM_PROFILE_BROKEN_BASE_URL', `${base}/broken/v1`);
setEnv('LLM_PROFILE_BROKEN_API_KEY', SECRETS.broken);
setEnv('LLM_PROFILE_BROKEN_MODEL', 'broken-model');
setEnv('LLM_PROFILE_BROKEN_TOOLS', '1');
setEnv('LLM_PROFILE_BROKEN_VISION', '1');
setEnv('LLM_PROFILE_BROKEN_JSON_MODE', '1');
setEnv('LLM_PROFILE_BROKEN_STREAM', '1');
setEnv('FEATURE_MODEL_MAP', 'chat:main,report:cheap,vision:vision,plan:main,form-image:vision,default:main,unknownfeat:ghost');
setEnv('LLM_PROMPT_VERSION', 'v1.6-check');
setEnv('LLM_PROMPT_VERSIONS', 'chat:chat-v1,report:report-v1');
setEnv('LLM_SHADOW_MAP', '');
setEnv('LLM_GRAY_MAP', '');
setEnv('LLM_FALLBACK_ORDER', '');

const llm = await import('../src/lib/llm/index.js');
const facade = await import('../src/lib/llm.js');
const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const creds = await import('../src/lib/ai-credentials.js');

// ============================================================================
// 2. 断言/运行器
// ============================================================================
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? (err.stack ?? err.message).split('\n').slice(0, 5).join('\n        ') : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg}`);
  }
}

function noSecretLeak(label: string, value: unknown, extraSecrets: string[] = []): void {
  const text = typeof value === 'string' ? value : JSON.stringify(value);
  for (const secret of [...ALL_SECRETS, ...extraSecrets]) {
    assert.ok(!text.includes(secret), `${label} 不应包含明文 key（…${secret.slice(-4)}）`);
  }
  assert.ok(!MASKED_PATTERN.test(text), `${label} 出现了疑似完整 sk- key：${text.slice(0, 300)}`);
}

const originalFetch = globalThis.fetch;
/** 让 OpenAI SDK / provider 的 fetch 强制不走系统代理（避免本机代理劫持 127.0.0.1 mock） */
globalThis.fetch = ((input: any, init?: any) => {
  const next = { ...(init ?? {}) };
  next.dispatcher = undefined;
  return originalFetch(input, next);
}) as typeof fetch;

let app: Awaited<ReturnType<typeof buildApp>> | null = null;
let db: ReturnType<typeof getDb> | null = null;

async function api(method: 'GET' | 'POST' | 'PUT' | 'DELETE', url: string, apiKey: string | undefined, payload?: unknown) {
  const headers: Record<string, string> = {};
  if (apiKey) headers['x-api-key'] = apiKey;
  const res = await app!.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as object } : {}) });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body, text: res.body };
}

function cap(profile: string): CapturedReq[] {
  return captured.filter((c) => c.profile === profile);
}
function capOfLast(profile: string): CapturedReq {
  const list = cap(profile);
  assert.ok(list.length > 0, `mock 未收到 ${profile} 的请求`);
  return list[list.length - 1]!;
}
function resetCaptured(): void {
  captured.length = 0;
}

/** 收集流式输出（正常结束） */
async function collectStream(gen: AsyncIterable<{ delta?: string; usage?: any; toolCalls?: unknown }>): Promise<{ text: string; deltas: string[]; usage: any }> {
  const deltas: string[] = [];
  let usage: any = null;
  for await (const chunk of gen) {
    if (typeof chunk.delta === 'string') deltas.push(chunk.delta);
    if (chunk.usage) usage = chunk.usage;
  }
  return { text: deltas.join(''), deltas, usage };
}

// 初始化临时库（迁移）+ 引导 admin + 构建 Fastify 应用（注入测试用）
bootstrapAdmin();
app = await buildApp();
db = getDb();

// ============================================================================
// 3. 用例
// ============================================================================
console.log('LifeOS v1.6 模型抽象层验收（scripts/check-llm-layer.mts）');

await check('注册表（纯函数）：LLM_PROFILES 解析、旧 LLM_* 兼容、显式能力覆盖、缺省能力、保留 id 忽略', () => {
  const built = llm.buildProfilesFromEnv({
    LLM_PROFILES: 'Main, cheap ,main,cheap',
    LLM_API_KEY: 'sk-legacy-key-123456',
    LLM_BASE_URL: 'https://legacy.example/v1',
    LLM_MODEL: 'legacy-model',
    LLM_PROFILE_MAIN_MODEL: 'explicit-main-model',
    LLM_PROFILE_CHEAP_BASE_URL: 'https://cheap.example/v1',
    LLM_PROFILE_CHEAP_API_KEY: 'sk-cheap-key-abcdef',
    LLM_PROFILE_CHEAP_MODEL: 'cheap-model',
    LLM_PROFILE_CHEAP_TOOLS: '0',
    LLM_PROFILE_CHEAP_VISION: 'off',
    LLM_PROFILE_CHEAP_JSON_MODE: 'true',
    LLM_PROFILE_CHEAP_STREAM: 'false',
    LLM_PROFILE_CHEAP_MAX_CONTEXT: '32000',
  });
  assert.deepEqual([...built.keys()], ['main', 'cheap'], '去重 + 小写化后应只有 main、cheap');
  const mainP = built.get('main')!;
  assert.equal(mainP.baseUrl, 'https://legacy.example/v1', 'main.baseUrl 缺省沿用旧 LLM_BASE_URL');
  assert.equal(mainP.apiKey, 'sk-legacy-key-123456', 'main.apiKey 缺省沿用旧 LLM_API_KEY');
  assert.equal(mainP.model, 'explicit-main-model', '显式 LLM_PROFILE_MAIN_MODEL 优先于旧 LLM_MODEL');
  assert.equal(mainP.fromLegacy, true, 'main 沿用旧 env，fromLegacy 应为 true');
  assert.deepEqual(mainP.capabilities, { tools: true, vision: true, jsonMode: true, stream: true, maxContext: 128000 }, '未声明能力默认全支持');
  assert.ok(mainP.configured);

  const cheapP = built.get('cheap')!;
  assert.equal(cheapP.baseUrl, 'https://cheap.example/v1');
  assert.equal(cheapP.model, 'cheap-model');
  assert.equal(cheapP.fromLegacy, false);
  assert.deepEqual(
    cheapP.capabilities,
    { tools: false, vision: false, jsonMode: true, stream: false, maxContext: 32000 },
    '显式能力覆盖应生效（0/off/false 均解析为 false）',
  );
  assert.ok(cheapP.configured);

  const incomplete = llm.buildProfilesFromEnv({ LLM_PROFILES: 'solo', LLM_PROFILE_SOLO_BASE_URL: 'https://solo.example/v1' });
  const solo = incomplete.get('solo')!;
  assert.equal(solo.configured, false, '缺 apiKey/model 的 profile 视为未配置但仍在注册表');

  const legacyOnly = llm.buildProfilesFromEnv({ LLM_API_KEY: 'sk-legacy-only-777777', LLM_BASE_URL: 'https://legacy.example/v1', LLM_MODEL: 'legacy-model' });
  assert.ok(legacyOnly.has('main'), '未设置 LLM_PROFILES 时旧主模型自动注册为 main');
  assert.equal(legacyOnly.get('main')!.model, 'legacy-model');

  const reserved = llm.buildProfilesFromEnv({ LLM_PROFILES: 'member-byok,custom-credentials' });
  assert.deepEqual([...reserved.keys()], [], '保留 profile id 不应被注册');
  const reservedWithLegacy = llm.buildProfilesFromEnv({ LLM_PROFILES: 'member-byok,custom-credentials', LLM_API_KEY: 'sk-x-123456789', LLM_BASE_URL: 'https://x/v1', LLM_MODEL: 'm' });
  assert.deepEqual([...reservedWithLegacy.keys()], ['main'], '保留 id 被忽略，但旧 LLM_* 仍应自动注册为 main');
});

await check('能力矩阵（纯函数）：getEffectiveCapabilities = 声明能力 AND probe 能力；声明 false 恒为 false', () => {
  const built = llm.buildProfilesFromEnv({
    LLM_PROFILES: 'p',
    LLM_PROFILE_P_BASE_URL: 'https://p.example/v1',
    LLM_PROFILE_P_API_KEY: 'sk-p-key-123456',
    LLM_PROFILE_P_MODEL: 'p-model',
    LLM_PROFILE_P_TOOLS: '0',
    LLM_PROFILE_P_VISION: '0',
    LLM_PROFILE_P_JSON_MODE: '1',
    LLM_PROFILE_P_STREAM: '1',
    LLM_PROFILE_P_MAX_CONTEXT: '32000',
  });
  const p = built.get('p')!;
  assert.deepEqual(p.declared, { tools: false, vision: false, jsonMode: true, stream: true, maxContext: 32000 });
  const eff = llm.getEffectiveCapabilities(p, {
    reachable: true,
    checkedAt: new Date().toISOString(),
    capabilities: { tools: true, vision: true, jsonMode: false, stream: false },
  });
  assert.deepEqual(eff, { tools: false, vision: false, jsonMode: false, stream: false, maxContext: 32000 }, 'probe 只能进一步收紧能力');
  const noProbe = llm.getEffectiveCapabilities(p, undefined);
  assert.deepEqual(noProbe, { tools: false, vision: false, jsonMode: true, stream: true, maxContext: 32000 }, '未探测时按声明能力');
});

await check('兼容门面：lib/llm.ts 保持旧导出并新增运行时管理导出；ai-credentials 所需函数可从门面导入', () => {
  assert.equal(typeof facade.chatCompletion, 'function');
  assert.equal(typeof facade.chatCompletionStream, 'function');
  assert.equal(typeof facade.isLlmConfigured, 'function');
  assert.equal(typeof facade.extractJsonObject, 'function');
  assert.equal(typeof facade.getLegacyMainProfileOrNull, 'function', 'ai-credentials 依赖的 getLegacyMainProfileOrNull 必须由门面导出');
  assert.equal(typeof facade.getPrimaryServerProfileOrNull, 'function', 'ai-credentials 依赖的 getPrimaryServerProfileOrNull 必须由门面导出');
  assert.equal(facade.getLegacyMainProfileOrNull()?.id, 'main');
  assert.equal(facade.getPrimaryServerProfileOrNull()?.id, 'main');
  assert.ok(facade.isLlmConfigured(), '已配置服务端 profile，isLlmConfigured() 应为 true');
});

await check('初始 layer：profiles/routes/promptVersion 从 env 解析，未知 profile 路由被忽略', () => {
  llm.resetLlmLayerForTests();
  const layer = llm.reloadLlmLayer({ ignorePersisted: true });
  assert.deepEqual([...layer.profiles.keys()], ['main', 'cheap', 'vision', 'candidate', 'broken']);
  assert.equal(layer.profiles.get('main')!.fromLegacy, true, 'main 应沿用旧 LLM_* 三元组');
  for (const p of layer.profiles.values()) assert.ok(p.configured, `${p.id} 应 configured`);
  assert.equal(layer.state.routes['chat'], 'main');
  assert.equal(layer.state.routes['report'], 'cheap');
  assert.equal(layer.state.routes['vision'], 'vision');
  assert.equal(layer.state.routes['plan'], 'main');
  assert.equal(layer.state.routes['form-image'], 'vision');
  assert.equal(layer.state.routes['unknownfeat'], undefined, 'FEATURE_MODEL_MAP 指向未注册 profile 的 feature 应被忽略');
  assert.equal(layer.promptVersions['chat'], 'chat-v1');
  assert.equal(layer.promptVersions['report'], 'report-v1');
  assert.equal(layer.defaultPromptVersion, 'v1.6-check');
  assert.equal(layer.persistenceEnabled, true, 'LLM_STATE_PERSIST=1 应启用落库');
  const desc = llm.describeLlmRoute('report', layer);
  assert.equal(desc.configuredProfileId, 'cheap');
  assert.equal(desc.profileId, 'cheap');
  assert.equal(desc.promptVersion, 'report-v1');
  assert.equal(desc.chain[0], 'cheap', 'chain 首个候选应是路由指定的 cheap');
  assert.ok(desc.chain.includes('main'), 'chain 尾部应包含降级候选 main');
});

await check('feature 映射 + 调用记录：chat→main、report(JSON 推断)→cheap、plan→main、vision(图片推断)→vision', async () => {
  resetCaptured();
  const chat = await llm.chatCompletion([{ role: 'user', content: '你好' }]);
  assert.equal(chat.content, 'main-ok');
  assert.equal(chat.profileId, 'main');
  assert.equal(chat.requestedProfileId, 'main');
  assert.equal(chat.feature, 'chat', '普通文本缺省推断为 chat');
  assert.equal(chat.promptVersion, 'chat-v1');
  assert.equal(chat.fallbackUsed, false);
  assert.equal(chat.model, 'main-model');
  assert.ok(chat.usage && chat.usage.total_tokens === 13);
  assert.equal(typeof chat.elapsedMs, 'number');
  const cMain = capOfLast('main');
  assert.equal(cMain.auth, `Bearer ${SECRETS.main}`, 'main 使用旧 LLM_API_KEY');
  assert.equal(cMain.body.model, 'main-model', 'main 使用旧 LLM_MODEL');
  assert.equal(cMain.body.response_format, undefined, '非 JSON 调用不应携带 response_format');

  resetCaptured();
  const report = await llm.chatCompletion([{ role: 'user', content: '生成一份月度报告' }], { jsonMode: true });
  assert.equal(report.profileId, 'cheap', 'jsonMode 且未指定 feature 时推断为 report → cheap');
  assert.equal(report.feature, 'report');
  assert.equal(report.promptVersion, 'report-v1');
  assert.deepEqual(JSON.parse(report.content), { profile: 'cheap' }, 'JSON 模式返回 JSON 内容');
  const cCheap = capOfLast('cheap');
  assert.equal(cCheap.auth, `Bearer ${SECRETS.cheap}`);
  assert.equal(cCheap.body.model, 'cheap-model');
  assert.ok(cCheap.body.response_format, 'cheap 支持 jsonMode，请求应携带 response_format');
  assert.equal(report.model, 'cheap-model', 'result.model 应反映实际上游 profile 的 model');

  resetCaptured();
  const plan = await llm.chatCompletion([{ role: 'user', content: '帮我制定计划' }], { feature: 'plan' });
  assert.equal(plan.profileId, 'main');
  assert.equal(plan.feature, 'plan');
  assert.equal(plan.promptVersion, 'v1.6-check', '未配置 plan 专属版本时取默认 prompt 版本');

  resetCaptured();
  const unknown = await llm.chatCompletion([{ role: 'user', content: 'x' }], { feature: 'whatever' });
  assert.equal(unknown.profileId, 'main', '未知 feature 经 default 路由到 main');
  assert.equal(unknown.feature, 'whatever');

  resetCaptured();
  const imageMsg: import('../src/lib/llm/index.js').ChatMessage[] = [
    {
      role: 'user',
      content: [
        { type: 'text', text: '这张票据是什么' },
        { type: 'image_url', image_url: { url: 'data:image/png;base64,AAAA' } },
      ],
    },
  ];
  const vision = await llm.chatCompletion(imageMsg);
  assert.equal(vision.feature, 'vision', '含图片且未指定 feature 时推断为 vision');
  assert.equal(vision.profileId, 'vision');
  assert.equal(vision.content, 'vision-ok');
  assert.equal(vision.promptVersion, 'v1.6-check');
  const cVision = capOfLast('vision');
  assert.equal(cVision.auth, `Bearer ${SECRETS.vision}`);
  assert.equal(cVision.body.model, 'vision-model');
  assert.ok(hasImagePart(cVision.body.messages), 'vision profile 应收到原始图片内容');
  assert.equal(cap('main').length, 0, '识图请求不应落到 main');
});

await check('feature 别名：删除 form-image 显式路由后回退到 vision 路由（路由表可运行时更新）', async () => {
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { 'form-image': null } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.overview.routes['form-image'], undefined, 'null 应删除路由键');
  resetCaptured();
  const out = await llm.chatCompletion([{ role: 'user', content: '识别这张表单' }], { feature: 'form-image' });
  assert.equal(out.profileId, 'vision', 'form-image 无显式路由时应按别名命中 vision→vision');
  assert.equal(out.feature, 'form-image');
  assert.equal(capOfLast('vision').body.model, 'vision-model');
  const desc = llm.describeLlmRoute('form-image');
  assert.equal(desc.configuredProfileId, 'vision', '删除 form-image 显式路由后，描述按别名命中的 vision 路由');
  assert.equal(desc.profileId, 'vision');
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { 'form-image': 'vision' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
});

await check('能力裁剪：tools 不支持的 profile 自动剔除 tools 并记录 degraded；调用仍成功且不触发降级', async () => {
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'cheap' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  const tools = [{ type: 'function', function: { name: 'noop', description: 'noop tool', parameters: { type: 'object', properties: {} } } }];
  const out = await llm.chatCompletion([{ role: 'user', content: '用工具查一下' }], { feature: 'chat', tools, toolChoice: 'auto' });
  assert.equal(out.profileId, 'cheap');
  assert.equal(out.content, 'cheap-ok');
  assert.equal(out.fallbackUsed, false, '能力裁剪不是降级，不应切换 profile');
  assert.ok(out.degraded?.includes('tools'), `degraded 应包含 tools，实际 ${JSON.stringify(out.degraded)}`);
  const c = capOfLast('cheap');
  assert.equal(c.body.tools, undefined, 'cheap 不支持 tools，向上游的请求体不应带 tools');
  assert.equal(c.body.tool_choice, undefined);
  assert.equal(cap('main').length, 0, '不应调用 main');
  resetCaptured();
  // main 支持 tools：同一请求应保留 tools
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'main' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  const out2 = await llm.chatCompletion([{ role: 'user', content: '用工具查一下' }], { feature: 'chat', tools, toolChoice: 'auto' });
  assert.equal(out2.profileId, 'main');
  assert.ok(!(out2.degraded ?? []).includes('tools'));
  const c2 = capOfLast('main');
  assert.equal((c2.body.tools as unknown[]).length, 1, 'main 支持 tools，应透传 tools');
  assert.equal(c2.body.tool_choice, 'auto');
});

await check('jsonMode 能力矩阵：不支持的 profile 去掉 response_format 仍校验 JSON，非 JSON 输出自动降级到支持 jsonMode 的 profile', async () => {
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { report: 'vision' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  const out = await llm.chatCompletion([{ role: 'user', content: '给我 JSON' }], { feature: 'report', jsonMode: true });
  assert.equal(out.profileId, 'main', 'vision 不支持 jsonMode 且只回了普通文本 → JSON 校验失败 → 降级到支持 jsonMode 的 main');
  assert.deepEqual(JSON.parse(out.content), { profile: 'main' });
  assert.equal(out.requestedProfileId, 'vision');
  assert.equal(out.fallbackUsed, true);
  assert.equal(out.attempts?.[0]?.profileId, 'vision');
  assert.equal(out.attempts?.[0]?.ok, false);
  assert.match(out.attempts?.[0]?.error ?? '', /JSON/, '首次尝试应因输出不是有效 JSON 失败');
  const cv = capOfLast('vision');
  assert.equal(cv.body.response_format, undefined, 'vision 不支持 jsonMode：请求体不得携带 response_format');
  assert.ok(capOfLast('main').body.response_format, '降级后的 main 支持 jsonMode，应携带 response_format');
  assert.equal(cap('cheap').length, 0);

  // 支持 jsonMode 的 cheap + 正常 JSON：不出现 degraded
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { report: 'cheap' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  const ok = await llm.chatCompletion([{ role: 'user', content: '给我 JSON' }], { feature: 'report', jsonMode: true });
  assert.equal(ok.profileId, 'cheap');
  assert.deepEqual(JSON.parse(ok.content), { profile: 'cheap' });
  assert.ok(!(ok.degraded ?? []).includes('jsonMode'));
});

await check('流式：声明支持 stream 的 profile 走 SSE 增量；不支持 stream 的 profile 自动退化为单帧完整输出', async () => {
  // 1) chat→cheap 真实 SSE
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'cheap' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  const streamed = await collectStream(llm.chatCompletionStream([{ role: 'user', content: 'hi' }], { feature: 'chat' }));
  assert.equal(streamed.text, 'cheap-ok', '流式增量拼接应等于完整内容');
  assert.ok(streamed.deltas.length >= 2, `应收到多个增量帧，实际 ${JSON.stringify(streamed.deltas)}`);
  assert.equal(streamed.usage?.total_tokens, 13, '应回传上游 usage 帧');
  const cCheap = capOfLast('cheap');
  assert.equal(cCheap.body.stream, true, 'cheap 支持 stream，应以 stream=true 请求上游');
  assert.equal(cCheap.auth, `Bearer ${SECRETS.cheap}`);

  // 2) chat→vision（STREAM=0 声明）：退化为单帧
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'vision' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  const degraded = await collectStream(llm.chatCompletionStream([{ role: 'user', content: 'hi' }], { feature: 'chat', promptVersion: 'stream-fallback-v2' }));
  assert.equal(degraded.text, 'vision-plain', '不支持流式的 profile 应一次性返回完整内容');
  assert.deepEqual(degraded.deltas, ['vision-plain'], '完整内容应作为单帧 delta 输出');
  assert.equal(degraded.usage?.total_tokens, 13, '不支持流式时退化为单帧完整输出，并回传上游 usage');
  const cVision = capOfLast('vision');
  assert.notEqual(cVision.body.stream, true, 'vision 不支持 stream，向上游不得以 stream=true 请求');
  assert.equal(cap('main').length + cap('cheap').length, 0, '退化模式不切换 profile');
  const audit = await api('GET', '/api/admin/llm/audit?feature=chat&limit=1', ADMIN);
  assert.equal(audit.status, 200, audit.text.slice(0, 300));
  const rec = audit.body.records[0];
  assert.equal(rec.profileId, 'vision');
  assert.equal(rec.promptVersion, 'stream-fallback-v2');
  assert.equal(rec.stream, true);
  assert.equal(rec.ok, true);
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'main' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
});

await check('失败自动降级（非流式）：候选 profile 500 → 自动切到下一可用 profile，记录 attempts/fallbackUsed 与审计', async () => {
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'candidate' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  modes.candidate = 'fail';
  resetCaptured();
  try {
    const out = await llm.chatCompletion([{ role: 'user', content: '对不透明故障要能自动降级' }], { feature: 'chat', ownerId: 'owner-fallback-check', promptVersion: 'chat-fallback-v9' });
    assert.equal(out.profileId, 'main', 'candidate 500 后应自动降级到 main');
    assert.equal(out.content, 'main-ok');
    assert.equal(out.requestedProfileId, 'candidate');
    assert.equal(out.fallbackUsed, true);
    assert.equal(out.promptVersion, 'chat-fallback-v9');
    assert.ok(out.attempts && out.attempts.length >= 2, `attempts 应记录每次尝试，实际 ${JSON.stringify(out.attempts)}`);
    assert.equal(out.attempts[0]!.profileId, 'candidate');
    assert.equal(out.attempts[0]!.ok, false);
    assert.match(out.attempts[0]!.error ?? '', /500/);
    const last = out.attempts[out.attempts.length - 1]!;
    assert.equal(last.profileId, 'main');
    assert.equal(last.ok, true);
    assert.ok(!out.attempts.some((a) => a.profileId === 'vision'), '不应尝试未在链上靠前的 profile');
    assert.deepEqual(cap('candidate').length, 1);
    assert.deepEqual(cap('main').length, 1);
    assert.equal(capOfLast('candidate').auth, `Bearer ${SECRETS.candidate}`);
    assert.equal(capOfLast('main').auth, `Bearer ${SECRETS.main}`);
    const audit = await api('GET', '/api/admin/llm/audit?feature=chat&limit=1', ADMIN);
    const rec = audit.body.records[0];
    assert.equal(rec.profileId, 'main');
    assert.equal(rec.requestedProfileId, 'candidate');
    assert.equal(rec.ok, true);
    assert.equal(rec.fallbackUsed, true);
    assert.equal(rec.ownerId, 'owner-fallback-check');
    assert.equal(rec.promptVersion, 'chat-fallback-v9');
    assert.equal(rec.attempts[0].profileId, 'candidate');
    assert.equal(rec.attempts[0].ok, false);
    assert.ok(!JSON.stringify(audit.body).includes(SECRETS.candidate), '审计 attempts 不应包含任何 key');
  } finally {
    modes.candidate = 'ok';
  }
});

await check('失败自动降级（流式）：未输出任何帧前失败 → 自动切到下一 profile 输出成功', async () => {
  modes.candidate = 'fail';
  resetCaptured();
  try {
    const out = await collectStream(llm.chatCompletionStream([{ role: 'user', content: '流式也要能降级' }], { feature: 'chat', ownerId: 'owner-stream-fallback' }));
    assert.equal(out.text, 'main-ok', 'candidate 流式请求直接 500（未输出），应由 main 输出完整内容');
    assert.equal(cap('candidate').length, 1);
    assert.equal(cap('main').length, 1);
    assert.equal(capOfLast('main').body.stream, true, '降级后的 main 仍以流式请求');
    const audit = await api('GET', '/api/admin/llm/audit?feature=chat&limit=1', ADMIN);
    const rec = audit.body.records[0];
    assert.equal(rec.profileId, 'main');
    assert.equal(rec.requestedProfileId, 'candidate');
    assert.equal(rec.stream, true);
    assert.equal(rec.ok, true);
    assert.equal(rec.fallbackUsed, true);
    assert.ok(rec.attempts.some((a: any) => a.profileId === 'candidate' && a.ok === false));
  } finally {
    modes.candidate = 'ok';
  }
});

await check('流式中断：已向调用方输出部分内容后失败 → 抛出中断错误且不静默拼接其它 profile；审计 ok=false', async () => {
  modes.candidate = 'fail-mid-stream';
  resetCaptured();
  try {
    const deltas: string[] = [];
    let caught: unknown = null;
    try {
      for await (const chunk of llm.chatCompletionStream([{ role: 'user', content: '中途断流' }], { feature: 'chat', ownerId: 'owner-midstream' })) {
        if (typeof chunk.delta === 'string') deltas.push(chunk.delta);
      }
    } catch (err) {
      caught = err;
    }
    assert.ok(caught instanceof Error, '流式已输出部分内容后中断应抛错');
    assert.match(caught.message, /流式输出中断|不再降级/);
    assert.deepEqual(deltas, ['partial-'], '中断前已输出的增量应原样交付，不应出现 main 的内容');
    assert.equal(cap('main').length, 0, '已输出过内容后不得再调用 main 拼接');
    const audit = await api('GET', '/api/admin/llm/audit?feature=chat&limit=1', ADMIN);
    const rec = audit.body.records[0];
    assert.equal(rec.profileId, 'candidate');
    assert.equal(rec.ok, false);
    assert.equal(rec.stream, true);
    assert.match(rec.error ?? '', /流式输出中断/);
    assert.ok(!JSON.stringify(audit.body).includes(SECRETS.candidate), '审计 error 必须脱敏');
  } finally {
    modes.candidate = 'ok';
  }
});

await check('vision 能力：不支持 vision 的 profile 被跳过并自动降级；所有候选都不支持时明确报错并写失败审计', async () => {
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { vision: 'cheap' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  const imageMsg: import('../src/lib/llm/index.js').ChatMessage[] = [
    { role: 'user', content: [{ type: 'text', text: '看图' }, { type: 'image_url', image_url: { url: 'data:image/png;base64,BBBB' } }] },
  ];
  const out = await llm.chatCompletion(imageMsg);
  assert.equal(out.profileId, 'main', '路由 vision→cheap（无 vision 能力）应自动降级到 main');
  assert.equal(out.content, 'main-vision-ok');
  assert.equal(out.fallbackUsed, true);
  assert.equal(cap('cheap').length, 0, '无 vision 能力的 cheap 不应收到带图片的请求');
  assert.equal(cap('main').length, 1);
  assert.ok(out.attempts?.some((a) => a.profileId === 'cheap' && a.ok === false && (a.error ?? '').includes('vision')), 'attempts 应说明 cheap 因不支持 vision 被跳过');

  // 禁用所有支持 vision 的 profile：只剩 cheap
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { vision: 'cheap' }, disabled_profiles: ['main', 'vision', 'candidate', 'broken'] });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  let caught: unknown = null;
  try {
    await llm.chatCompletion(imageMsg);
  } catch (err) {
    caught = err;
  }
  assert.ok(caught instanceof Error, '没有任何支持 vision 的可用 profile 时应抛错');
  assert.match(caught.message, /没有支持视觉（vision）的可用 LLM profile/);
  assert.equal(cap('cheap').length, 0, '无 vision 能力的 cheap 不应被调用');
  const audit = await api('GET', '/api/admin/llm/audit?feature=vision&limit=1', ADMIN);
  const rec = audit.body.records[0];
  assert.equal(rec.ok, false);
  assert.match(rec.error ?? '', /vision/);
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { vision: 'vision' }, disabled_profiles: [] });
  assert.equal(res.status, 200, res.text.slice(0, 300));
});

await check('maxContext：prompt 估算超过 profile 上限时跳过该 profile 并自动降级', async () => {
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'vision' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  const big = '字'.repeat(17000); // 约 20400 tokens > vision(16000)，但 < main(64000)
  const out = await llm.chatCompletion([{ role: 'user', content: big }], { feature: 'chat' });
  assert.equal(out.profileId, 'main', '超 maxContext 的 vision 应被跳过，降级到 main');
  assert.equal(out.content, 'main-ok');
  assert.equal(out.fallbackUsed, true);
  assert.equal(cap('vision').length, 0, '超 maxContext 的 profile 不应向上游发送请求');
  const first = out.attempts?.[0];
  assert.equal(first?.profileId, 'vision');
  assert.equal(first?.ok, false);
  assert.match(first?.error ?? '', /maxContext/);
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'main' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
});

await check('影子流量：灰度影子并行发候选 profile，只写审计（shadow=true, shadowOf=main, source=shadow），主结果不受影响', async () => {
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'main' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  res = await api('PUT', '/api/admin/llm/gray', ADMIN, { shadow: { chat: 'candidate' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.overview.shadow.chat, 'candidate');
  resetCaptured();
  const out = await llm.chatCompletion([{ role: 'user', content: '影子流量' }], { feature: 'chat', promptVersion: 'shadow-prompt-vX', ownerId: 'owner-shadow' });
  assert.equal(out.profileId, 'main', '主调用结果必须来自主路由 main');
  assert.equal(out.content, 'main-ok');
  assert.equal(out.fallbackUsed, false);
  await llm.flushShadowTasks(llm.getLlmLayer());
  assert.ok(cap('main').length >= 1, '主调用应打到 main');
  assert.equal(cap('candidate').length, 1, '影子调用应打到 candidate');
  assert.equal(capOfLast('candidate').auth, `Bearer ${SECRETS.candidate}`, '影子使用自己的 profile 凭据');
  assert.notEqual(capOfLast('candidate').body.stream, true, '影子只走非流式');
  const audit = await api('GET', '/api/admin/llm/audit?feature=chat&limit=6', ADMIN);
  const records = audit.body.records as any[];
  const shadowRec = records.find((r) => r.shadow === true);
  assert.ok(shadowRec, `审计中应有 shadow=true 的记录，实际 ${JSON.stringify(records.map((r) => ({ s: r.shadow, p: r.profileId })))}`);
  assert.equal(shadowRec.profileId, 'candidate');
  assert.equal(shadowRec.shadowOf, 'main');
  assert.equal(shadowRec.source, 'shadow');
  assert.equal(shadowRec.promptVersion, 'shadow-prompt-vX', '影子记录应带同一 promptVersion');
  assert.equal(shadowRec.ownerId, 'owner-shadow');
  assert.equal(shadowRec.ok, true);
  const primaryRec = records.find((r) => r.shadow !== true);
  assert.equal(primaryRec.profileId, 'main');
  assert.equal(primaryRec.ok, true);

  // 影子失败不影响主调用
  modes.candidate = 'fail';
  resetCaptured();
  try {
    const out2 = await llm.chatCompletion([{ role: 'user', content: '影子挂了也不能影响主' }], { feature: 'chat', promptVersion: 'shadow-prompt-vY' });
    assert.equal(out2.profileId, 'main');
    assert.equal(out2.content, 'main-ok');
    assert.equal(out2.fallbackUsed, false);
    await llm.flushShadowTasks(llm.getLlmLayer());
    const audit2 = await api('GET', '/api/admin/llm/audit?feature=chat&limit=6', ADMIN);
    const failedShadow = (audit2.body.records as any[]).find((r) => r.shadow === true && r.promptVersion === 'shadow-prompt-vY');
    assert.ok(failedShadow, '失败的影子调用也应写审计');
    assert.equal(failedShadow.ok, false);
    assert.equal(failedShadow.profileId, 'candidate');
    assert.match(failedShadow.error ?? '', /影子调用失败/);
    assert.ok(!JSON.stringify(audit2.body).includes(SECRETS.candidate), '影子失败审计必须脱敏');
  } finally {
    modes.candidate = 'ok';
  }
  res = await api('PUT', '/api/admin/llm/gray', ADMIN, { shadow: { chat: null } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.overview.shadow.chat, undefined);
});

await check('运行时热更新：路由/落库/reload 恢复、100% 灰度、灰度降为 0、灰度提升、回滚 main、禁用 profile', async () => {
  // 路由热切 chat→cheap + 落库
  let before = (await api('GET', '/api/admin/llm/overview', ADMIN)).body.version as number;
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'cheap' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.ok, true);
  assert.equal(res.body.overview.routes.chat, 'cheap');
  assert.equal(res.body.overview.version, before + 1, '每次运行时更新 version 应 +1');
  assert.equal(res.body.overview.persistence.last_save_ok, true, '启用落库时更新应保存成功');
  resetCaptured();
  let out = await llm.chatCompletion([{ role: 'user', content: '热切到 cheap' }]);
  assert.equal(out.profileId, 'cheap');
  assert.equal(out.content, 'cheap-ok');

  // 不需要重启：reloadLlmLayer 从 DB 恢复
  const reloaded = llm.reloadLlmLayer();
  assert.equal(reloaded.state.routes.chat, 'cheap', 'reload 后应从 DB 恢复热更后的路由');
  assert.equal(reloaded.loadedFromStore, true);
  resetCaptured();
  out = await llm.chatCompletion([{ role: 'user', content: '重载后仍走 cheap' }]);
  assert.equal(out.profileId, 'cheap');
  const row = db!.prepare('SELECT state_json FROM llm_runtime_state WHERE id = 1').get() as { state_json: string } | undefined;
  assert.ok(row, 'llm_runtime_state 应有 id=1 的状态行');
  assert.ok(row.state_json.includes('"chat":"cheap"'), 'DB 中应持久化 "chat":"cheap"');

  // 灰度 100% → candidate
  res = await api('PUT', '/api/admin/llm/gray', ADMIN, { gray: { chat: { profile: 'candidate', percent: 100 } } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.deepEqual(res.body.overview.gray.chat, { profile: 'candidate', percent: 100 });
  resetCaptured();
  out = await llm.chatCompletion([{ role: 'user', content: '灰度 100%' }]);
  assert.equal(out.profileId, 'candidate', '灰度 100% 应全部进入 candidate');
  assert.equal(cap('cheap').length, 0);

  // 灰度调为 0 → 回退到路由 cheap
  res = await api('POST', '/api/admin/llm/gray/promote', ADMIN, { feature: 'chat', percent: 0 });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  out = await llm.chatCompletion([{ role: 'user', content: '灰度 0%' }]);
  assert.equal(out.profileId, 'cheap', '灰度 0% 应完全回退到路由 profile');
  assert.equal(cap('candidate').length, 0);

  // 灰度提升到 100 → candidate
  res = await api('POST', '/api/admin/llm/gray/promote', ADMIN, { feature: 'chat', percent: 100 });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  resetCaptured();
  out = await llm.chatCompletion([{ role: 'user', content: '灰度提升' }]);
  assert.equal(out.profileId, 'candidate');

  // 回滚该 feature → main，清掉该 feature 的灰度/影子
  res = await api('POST', '/api/admin/llm/rollback', ADMIN, { feature: 'chat' });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.ok, true);
  assert.equal(res.body.overview.routes.chat, 'main', 'rollback chat 应回到 main');
  assert.equal(res.body.overview.gray.chat, undefined, 'rollback 应清除该 feature 灰度');
  resetCaptured();
  out = await llm.chatCompletion([{ role: 'user', content: '回滚后' }]);
  assert.equal(out.profileId, 'main', '回滚后无需重启，下一次调用立即走 main');
  assert.equal(out.content, 'main-ok');

  // 禁用 profile：路由指向 cheap 但 cheap 被禁用 → 自动用下一可用 main
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'cheap' }, disabled_profiles: ['cheap'] });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.deepEqual(res.body.overview.disabled_profiles, ['cheap']);
  const cheapView = res.body.overview.profiles.find((p: any) => p.id === 'cheap');
  assert.equal(cheapView.enabled, false);
  resetCaptured();
  out = await llm.chatCompletion([{ role: 'user', content: '被禁用后' }]);
  assert.equal(out.profileId, 'main', '被禁用的 cheap 应被跳过');
  assert.equal(cap('cheap').length, 0);
  assert.equal(out.fallbackUsed, true);

  // 非法更新：未知 profile 400 且状态/版本不变；空 body 400
  before = (await api('GET', '/api/admin/llm/overview', ADMIN)).body.version as number;
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'ghost' } });
  assert.equal(res.status, 400, `未知 profile 应 400，实际 ${res.status}: ${res.text.slice(0, 200)}`);
  assert.match(res.text, /unknown_profile/);
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, {});
  assert.equal(res.status, 400, '空更新应 400');
  assert.match(res.text, /invalid_body/);
  res = await api('PUT', '/api/admin/llm/gray', ADMIN, { gray: { chat: { profile: 'candidate', percent: 101 } } });
  assert.equal(res.status, 400, 'percent 越界应 400');
  res = await api('POST', '/api/admin/llm/rollback', ADMIN, { feature: 'chat', to_profile: 'ghost' });
  assert.equal(res.status, 400, '回滚到不存在的 profile 应 400');
  const after = (await api('GET', '/api/admin/llm/overview', ADMIN)).body;
  assert.equal(after.version, before, '被拒绝的更新不得改变 version');
  assert.equal(after.routes.chat, 'cheap', '被拒绝的更新不得改变路由');

  // 恢复初始路由
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, {
    routes: { chat: 'main', report: 'cheap', vision: 'vision', plan: 'main', 'form-image': 'vision' },
    disabled_profiles: [],
  });
  assert.equal(res.status, 200, res.text.slice(0, 300));
});

await check('管理 API 仅 admin：成员 / 匿名访问 overview、probe、更新路由、灰度提升、回滚、审计均被拒绝', async () => {
  const created = await api('POST', '/api/members', ADMIN, { name: '普通成员', role: 'member' });
  assert.equal(created.status, 201, created.text.slice(0, 300));
  const memberKey = (created.body as { api_key: string }).api_key;
  const denied: Array<[string, 'GET' | 'POST' | 'PUT', string, unknown?]> = [
    ['GET', 'GET', '/api/admin/llm/overview'],
    ['GET audit', 'GET', '/api/admin/llm/audit'],
    ['POST probe', 'POST', '/api/admin/llm/probe', { profile_id: 'main' }],
    ['PUT routes', 'PUT', '/api/admin/llm/routes', { routes: { chat: 'cheap' } }],
    ['PUT gray', 'PUT', '/api/admin/llm/gray', { gray: { chat: { profile: 'candidate', percent: 100 } } }],
    ['POST gray/promote', 'POST', '/api/admin/llm/gray/promote', { feature: 'chat', percent: 100 }],
    ['POST rollback', 'POST', '/api/admin/llm/rollback', { feature: 'chat' }],
  ];
  for (const [label, method, url, payload] of denied) {
    const res = await api(method, url, memberKey, payload);
    assert.equal(res.status, 403, `成员访问 ${label} 应 403，实际 ${res.status}: ${res.text.slice(0, 160)}`);
    const anon = await api(method, url, undefined, payload);
    assert.equal(anon.status, 401, `匿名访问 ${label} 应 401，实际 ${anon.status}`);
  }
  // 被拒绝的写请求不得生效
  const over = await api('GET', '/api/admin/llm/overview', ADMIN);
  assert.equal(over.body.routes.chat, 'main');
  assert.equal(over.body.gray.chat, undefined);
});

let memberKey = '';
let memberId = '';

await check('管理 API：overview 全量脱敏（不出现任何明文 key / sk- 形态）；列出 profile 能力、feature 路由与提示词版本', async () => {
  const res = await api('GET', '/api/admin/llm/overview', ADMIN);
  assert.equal(res.status, 200, res.text.slice(0, 300));
  const over = res.body;
  noSecretLeak('overview', over);
  assert.equal(over.persistence.enabled, true);
  assert.equal(over.persistence.store_table, 'llm_runtime_state');
  assert.equal(over.persistence.loaded_from_store, true, '热更新已落库，overview 应显示从 DB 加载');
  assert.deepEqual(over.profiles.map((p: any) => p.id), ['main', 'cheap', 'vision', 'candidate', 'broken']);
  const mainP = over.profiles.find((p: any) => p.id === 'main');
  assert.equal(mainP.key_masked, '****4444', 'main key 只以掩码出现（末 4 位）');
  assert.equal(mainP.base_url, `${base}/main/v1`);
  assert.equal(mainP.configured, true);
  assert.equal(mainP.enabled, true);
  assert.equal(mainP.from_legacy, true);
  assert.deepEqual(mainP.capabilities, { tools: true, vision: true, jsonMode: true, stream: true, maxContext: 64000 }, 'main 显式覆盖 maxContext=64000');
  const cheapP = over.profiles.find((p: any) => p.id === 'cheap');
  assert.equal(cheapP.key_masked, '****5555');
  assert.equal(cheapP.apiKey, undefined, 'overview 不得暴露 apiKey 字段');
  assert.deepEqual(cheapP.capabilities, { tools: false, vision: false, jsonMode: true, stream: true, maxContext: 32000 });
  assert.equal(over.routes.chat, 'main');
  assert.equal(over.routes.report, 'cheap');
  assert.equal(over.routes.vision, 'vision');
  assert.equal(over.env_defaults.routes.chat, 'main', 'env_defaults 应保留 env 初始路由，用于对照');
  assert.equal(over.env_defaults.routes.unknownfeat, undefined);
  assert.equal(over.prompt_version.default, 'v1.6-check');
  assert.equal(over.prompt_version.map.chat, 'chat-v1');
  assert.equal(over.prompt_version.map.report, 'report-v1');
  const chatF = over.features.find((f: any) => f.feature === 'chat');
  const reportF = over.features.find((f: any) => f.feature === 'report');
  const visionF = over.features.find((f: any) => f.feature === 'vision');
  assert.equal(chatF.profileId, 'main');
  assert.equal(chatF.promptVersion, 'chat-v1');
  assert.equal(chatF.known, true);
  assert.equal(chatF.chain[0], 'main');
  assert.equal(reportF.profileId, 'cheap');
  assert.equal(reportF.promptVersion, 'report-v1');
  assert.equal(visionF.profileId, 'vision');
  assert.equal(typeof over.audit.buffer_size, 'number');
  assert.equal(over.audit.table, 'llm_call_audit');
});

await check('管理 API probe：探活写回能力（AND 收紧），broken 401 记录不可达 + 错误脱敏 + 不泄露 key', async () => {
  const res = await api('POST', '/api/admin/llm/probe', ADMIN, { capabilities: true, timeout_ms: 4000 });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  noSecretLeak('probe 响应', res.body);
  const results = res.body.results as any[];
  assert.equal(results.length, 5, '不传 profile_id 应探活全部 5 个 profile');
  const byId = new Map(results.map((r) => [r.profile_id, r]));
  const mainR = byId.get('main');
  assert.equal(mainR.reachable, true);
  assert.equal(typeof mainR.latency_ms, 'number');
  assert.equal(mainR.model, 'main-model');
  assert.equal(mainR.error, undefined);
  assert.deepEqual(mainR.capabilities, { tools: true, vision: true, jsonMode: true, stream: true }, 'main mock 四项能力探测均应 true');
  const visionR = byId.get('vision');
  assert.equal(visionR.reachable, true);
  assert.equal(visionR.capabilities.vision, true);
  assert.equal(visionR.capabilities.tools, false, 'vision mock 不支持 tools');
  assert.equal(visionR.capabilities.jsonMode, false, 'vision mock 不支持 jsonMode');
  assert.equal(visionR.capabilities.stream, false, 'vision mock 不支持 stream');
  const brokenR = byId.get('broken');
  assert.ok(brokenR, 'broken 也应在结果中');
  assert.equal(brokenR.reachable, false);
  assert.ok(typeof brokenR.error === 'string' && brokenR.error.length > 0, 'broken 应带脱敏后的错误信息');
  noSecretLeak('broken probe 结果', brokenR);
  assert.match(brokenR.error, /401|Incorrect|sk-\*\*\*|REDACTED/, '错误应保留状态信息但脱敏 key');
  assert.equal(capOfLast('broken').auth, `Bearer ${SECRETS.broken}`, 'probe 使用该 profile 的 key 发请求');

  // probe 能力写回并立即影响 overview 的有效能力与后续调用
  const over = res.body.overview;
  noSecretLeak('probe 返回的 overview', over);
  const visionP = over.profiles.find((p: any) => p.id === 'vision');
  assert.equal(visionP.probe.reachable, true);
  assert.deepEqual(visionP.capabilities, { tools: false, vision: true, jsonMode: false, stream: false, maxContext: 16000 }, '有效能力 = 声明 AND probe');
  assert.equal(visionP.declared.maxContext, 16000);
  const brokenP = over.profiles.find((p: any) => p.id === 'broken');
  assert.equal(brokenP.probe.reachable, false);

  // 单 profile probe + 未知 profile / 非法 timeout
  resetCaptured();
  const single = await api('POST', '/api/admin/llm/probe', ADMIN, { profile_id: 'cheap' });
  assert.equal(single.status, 200, single.text.slice(0, 300));
  assert.equal(single.body.results.length, 1);
  assert.equal(single.body.results[0].profile_id, 'cheap');
  assert.equal(single.body.results[0].reachable, true);
  assert.equal(cap('cheap').length, 1, '未传 capabilities:true 时只发 1 次连通性探测，不额外做四项能力探测');
  assert.ok(
    single.body.results[0].capabilities === undefined || single.body.results[0].capabilities.tools === false,
    '未重新探测时不得出现新的能力结论（最多回显上次缓存）',
  );
  noSecretLeak('single probe', single.body);
  const bad = await api('POST', '/api/admin/llm/probe', ADMIN, { profile_id: 'ghost' });
  assert.equal(bad.status, 400, bad.text.slice(0, 200));
  assert.match(bad.text, /unknown_profile/);
  const badTimeout = await api('POST', '/api/admin/llm/probe', ADMIN, { profile_id: 'main', timeout_ms: 10 });
  assert.ok(badTimeout.status === 400 || badTimeout.body?.results?.[0]?.reachable === false, '过小 timeout 应被拒绝或探测失败');
});

await check('成员 BYOK 优先：成员只存 api_key → 请求绕过服务端路由（仍在 cheap 路由时），用成员 key + 主 profile 端点/model；服务端全禁用时仍可用', async () => {
  // 普通成员在上面已创建
  const member = await api('POST', '/api/members', ADMIN, { name: 'BYOK成员', role: 'member' });
  assert.equal(member.status, 201, member.text.slice(0, 300));
  const m = member.body as { id: string; api_key: string };
  memberId = m.id;
  memberKey = m.api_key;

  // 让服务端路由当前指向 cheap，便于证明 BYOK 不走服务端路由
  let res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'cheap' } });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  const saved = creds.saveLlmSettings(db!, memberId, { api_key: SECRETS.member });
  assert.equal(saved.configured, true);
  assert.equal(saved.source, 'member');
  noSecretLeak('getLlmSettingsView', creds.getLlmSettingsView(db!, memberId));
  const resolved = creds.resolveLlmConfig(db!, memberId);
  assert.equal(resolved.source, 'member');
  assert.equal(resolved.apiKey, SECRETS.member);
  const override = creds.resolveMemberLlmOverride(db!, memberId);
  assert.ok(override, '成员已保存自己的 key，应解析出 memberOverride');
  assert.equal(override!.apiKey, SECRETS.member);
  assert.equal(override!.baseUrl, undefined, '成员未自定义 base_url 时由主 profile 补齐');
  assert.equal(override!.model, undefined, '成员未自定义 model 时由主 profile 补齐');

  resetCaptured();
  const out = await llm.chatCompletion([{ role: 'user', content: '用我自己的 key' }], { feature: 'chat', memberOverride: override!, ownerId: memberId });
  assert.equal(out.content, 'main-ok', '成员只保存 key 时应使用主 profile 的端点与模型');
  assert.equal(out.profileId, 'member-byok');
  assert.equal(capOfLast('main').auth, `Bearer ${SECRETS.member}`, '必须用成员自己的 key，而不是服务端 key');
  assert.equal(capOfLast('main').body.model, 'main-model');
  assert.equal(capOfLast('main').path, '/main/v1/chat/completions');
  assert.equal(cap('cheap').length, 0, 'BYOK 绕过服务端路由（即使 chat 路由指向 cheap）');
  const audit = await api('GET', '/api/admin/llm/audit?limit=1', ADMIN);
  const rec = audit.body.records[0];
  assert.equal(rec.profileId, 'member-byok');
  assert.equal(rec.source, 'member-byok');
  assert.equal(rec.ok, true);
  assert.equal(rec.ownerId, memberId);
  noSecretLeak('BYOK 审计', audit.body, [SECRETS.member]);

  // 成员自定义 base_url/model 也可用；但这里只测服务端全部禁用时成员 BYOK 仍可用
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { disabled_profiles: ['main', 'cheap', 'vision', 'candidate', 'broken'] });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(facade.isLlmConfigured(), false, '服务端 profile 全部禁用时 isLlmConfigured() 为 false');
  assert.equal(creds.resolveLlmConfig(db!, memberId).source, 'member');
  resetCaptured();
  const out2 = await llm.chatCompletion([{ role: 'user', content: '服务端全禁用仍用我的 key' }], { feature: 'chat', memberOverride: override! });
  assert.equal(out2.content, 'main-ok');
  assert.equal(out2.profileId, 'member-byok');
  assert.equal(capOfLast('main').auth, `Bearer ${SECRETS.member}`);
  assert.equal(cap('cheap').length, 0);
  // 服务端侧未配置成员 → none + isLlmConfigured 仍为 false
  assert.equal(creds.resolveLlmConfig(db!, `no-such-member-${Date.now()}`).source, 'none');
  res = await api('PUT', '/api/admin/llm/routes', ADMIN, { routes: { chat: 'main' }, disabled_profiles: [] });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(facade.isLlmConfigured(), true);
});

await check('显式 credentials：完全跳过服务端 profile 路由，直连给定 baseUrl/model/apiKey，并记录 source=custom-credentials', async () => {
  resetCaptured();
  const out = await llm.chatCompletion([{ role: 'user', content: '直连自定义上游' }], {
    feature: 'chat',
    credentials: { apiKey: SECRETS.direct, baseUrl: `${base}/alt/v1`, model: 'alt-model' },
    ownerId: 'owner-direct',
  });
  assert.equal(out.content, 'alt-ok');
  assert.equal(out.profileId, 'custom-credentials');
  assert.equal(out.feature, 'chat', '显式 feature 优先于凭据推断：指定 chat 时应保留 chat');
  const c = capOfLast('alt');
  assert.equal(c.auth, `Bearer ${SECRETS.direct}`);
  assert.equal(c.body.model, 'alt-model');
  assert.equal(c.path, '/alt/v1/chat/completions');
  assert.equal(cap('main').length + cap('cheap').length, 0, '显式 credentials 不应调用任何服务端 profile');
  const audit = await api('GET', '/api/admin/llm/audit?feature=chat&limit=1', ADMIN);
  const rec = audit.body.records[0];
  assert.equal(rec.profileId, 'custom-credentials');
  assert.equal(rec.source, 'custom-credentials');
  assert.equal(rec.ownerId, 'owner-direct');
  noSecretLeak('显式 credentials 审计', audit.body, [SECRETS.direct]);

  // 未指定 feature：inferFeature 推断为 test
  resetCaptured();
  const out2 = await llm.chatCompletion([{ role: 'user', content: '设置页测试' }], {
    credentials: { apiKey: SECRETS.direct, baseUrl: `${base}/alt/v1`, model: 'alt-model' },
  });
  assert.equal(out2.feature, 'test');
  assert.equal(out2.profileId, 'custom-credentials');
  assert.equal(capOfLast('alt').body.model, 'alt-model');
});

await check('门面兼容：旧 chatCompletion / chatCompletionStream 新签名仍可用，extractJsonObject 不变', async () => {
  resetCaptured();
  const out = await facade.chatCompletion([{ role: 'user', content: '门面调用' }], { feature: 'chat' });
  assert.equal(out.content, 'main-ok');
  assert.equal(capOfLast('main').auth, `Bearer ${SECRETS.main}`);
  const streamed = await collectStream(facade.chatCompletionStream([{ role: 'user', content: '门面流式' }], { feature: 'chat' }));
  assert.equal(streamed.text, 'main-ok');
  assert.deepEqual(facade.extractJsonObject('前缀 ```json\n{"a":1}\n``` 后缀'), { a: 1 });
  assert.equal(facade.getLegacyMainProfileOrNull()?.apiKey, SECRETS.main, 'getLegacyMainProfileOrNull 返回服务端主 profile');
});

await check('HTTP 端到端：POST /api/ai/chat 走抽象层（成员 BYOK 优先）并写入审计（ownerId/feature/profile_id/prompt_version）', async () => {
  // 此时成员 memberId 已保存自己的 BYOK key；chat 路由已恢复为 main
  resetCaptured();
  const res = await api('POST', '/api/ai/chat', memberKey, { message: '你好，简单打个招呼', stream: false });
  assert.equal(res.status, 200, `POST /api/ai/chat 应成功，实际 ${res.status}: ${res.text.slice(0, 400)}`);
  noSecretLeak('/api/ai/chat 响应', res.body, [SECRETS.member]);
  const reqsToMain = cap('main');
  assert.ok(reqsToMain.length >= 1, '应收到端到端对话发往主 profile 的请求');
  assert.ok(reqsToMain.every((c) => c.auth === `Bearer ${SECRETS.member}`), '成员已保存 BYOK key：端到端 chat 请求必须使用成员 key（优先于服务端 key）');
  assert.equal(cap('cheap').length, 0, 'chat feature 路由 main，不应打 cheap');
  const audit = await api('GET', '/api/admin/llm/audit?feature=chat&limit=10', ADMIN);
  assert.equal(audit.status, 200, audit.text.slice(0, 300));
  noSecretLeak('端到端审计', audit.body, [SECRETS.member]);
  const e2e = (audit.body.records as any[]).find((r) => r.ownerId === memberId && r.feature === 'chat' && r.profileId === 'member-byok');
  assert.ok(e2e, `审计中应有该成员的端到端 chat 记录（ownerId=${memberId}, profileId=member-byok）`);
  assert.equal(e2e.source, 'member-byok');
  assert.equal(e2e.promptVersion, 'chat-v1', 'chat feature 应记录 LLM_PROMPT_VERSIONS 中的 chat:chat-v1');
  assert.equal(e2e.ok, true);
  assert.equal(e2e.stream, false);

  // 清掉成员 BYOK → 服务端 key 接管（still main）
  creds.clearLlmSettings(db!, memberId);
  resetCaptured();
  const res2 = await api('POST', '/api/ai/chat', memberKey, { message: '清掉个人 key 后再聊', stream: false });
  assert.equal(res2.status, 200, res2.text.slice(0, 300));
  assert.ok(cap('main').length >= 1);
  assert.ok(cap('main').every((c) => c.auth === `Bearer ${SECRETS.main}`), '清除成员 key 后应回退服务端 main key');
  const audit2 = await api('GET', '/api/admin/llm/audit?feature=chat&limit=10', ADMIN);
  const latest = (audit2.body.records as any[])[0];
  assert.equal(latest.ownerId, memberId);
  assert.equal(latest.profileId, 'main');
  assert.equal(latest.source, 'profile');
  assert.equal(latest.promptVersion, 'chat-v1');
});

// ============================================================================
// 4. 汇总与清理
// ============================================================================
try {
  await llm.flushShadowTasks(llm.getLlmLayer());
} catch {
  // 忽略收尾等待错误
}
try {
  closeDb();
} catch {
  // 已关闭
}
await new Promise<void>((resolveClose) => {
  (upstream as any).closeAllConnections?.();
  upstream.close(() => resolveClose());
});
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  // Windows 上偶发文件占用：临时目录位于系统 temp，不残留数据库于仓库
}

console.log('');
console.log(`通过 ${passed} 项，失败 ${failures.length} 项`);
if (failures.length > 0) {
  console.error('失败用例：');
  for (const f of failures) console.error(` - ${f}`);
  process.exitCode = 1;
} else {
  console.log('LLM 抽象层验收全部通过 ✔');
}
