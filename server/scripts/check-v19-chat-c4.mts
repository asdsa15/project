/**
 * LifeOS v1.9 验收脚本（npx tsx scripts/check-v19-chat-c4.mts）
 * 覆盖：§4.1 事件总线（提交后派发 / 回滚不发 / 嵌套事务 / automation_runs 幂等），
 *       §4.2 SSE GET /api/events/stream（鉴权、两账号按 memberIds 精确投递、不泄正文、心跳、断开清理），
 *       §4.3 聊天 C4（未读、已读单调、引用占位、转交接/待办/购物/账目去重、接手/完成后原消息关联状态更新、20 条未读）。
 * 使用 mkdtempSync 创建的临时 SQLite 文件，绝不触碰真实 data/lifeos.db。
 */
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import http from 'node:http';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-v19-chat-c4-'));
process.env['DB_PATH'] = join(tmp, 'v19.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-v19-chat-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
// 缩短 SSE 心跳间隔便于测试（生产默认 25000ms）
process.env['LIFEOS_SSE_HEARTBEAT_MS'] = '80';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { generateApiKey, hashKey } = await import('../src/auth/index.js');
const bus = await import('../src/lib/event-bus.js');
const rules = await import('../src/lib/rules.js');
const perm = await import('../src/lib/perm-versions.js');
const events = await import('../src/routes/events.js');

const { onEvent, publishAfterCommit, recordAutomationRun, installEventHooks, taskHandoffEvent } = bus;
installEventHooks(getDb());

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

const ADMIN = process.env['LIFEOS_ADMIN_KEY']!;
bootstrapAdmin();
const app = await buildApp();
// lead 可能尚未在 app.ts 注册新路由 → 脚本自行补齐（已注册则跳过，避免重复路由）
if (!app.hasRoute({ method: 'GET', url: '/api/events/stream' })) {
  await events.registerEventRoutes(app);
  console.log('NOTE  app.ts 未注册 events 路由，脚本内已临时 registerEventRoutes(app)');
}
if (!app.hasRoute({ method: 'GET', url: '/api/family/chat/unread' })) {
  const fc = await import('../src/routes/family-chat.js');
  await fc.registerFamilyChatRoutes(app);
  console.log('NOTE  app.ts 未注册 family-chat 路由，脚本内已临时 registerFamilyChatRoutes(app)');
}
installEventHooks(getDb());
const db = getDb();

const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;
const now = new Date().toISOString();
const keyB = generateApiKey();
const keyC = generateApiKey();
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
).run('m-b', '小美', hashKey(keyB), now, now, now);
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
).run('m-c', '小刚', hashKey(keyC), now, now, now);
const HA = { 'x-api-key': ADMIN, 'content-type': 'application/json' };
const HB = { 'x-api-key': keyB, 'content-type': 'application/json' };
const HC = { 'x-api-key': keyC, 'content-type': 'application/json' };

type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any
const get = (url: string, h: Record<string, string>) => app.inject({ method: 'GET', url, headers: h });
const post = (url: string, h: Record<string, string>, payload?: unknown) => app.inject({ method: 'POST', url, headers: h, payload: payload as Json });
const put = (url: string, h: Record<string, string>, payload: unknown) => app.inject({ method: 'PUT', url, headers: h, payload: payload as Json });
const del = (url: string, h: Record<string, string>) => app.inject({ method: 'DELETE', url, headers: { 'x-api-key': h['x-api-key']! } });
const sendMsg = (h: Record<string, string>, row: Record<string, unknown>) => put('/api/messages', h, row);

// =====================================================================================
// 一、事件总线：提交后派发 / 回滚不派发 / 嵌套事务 / automation_runs 幂等
// =====================================================================================
console.log('\n--- 一、事件总线 ---');
const probes: Array<{ tag: string; phase: string }> = [];
let currentPhase = 'init';
const offProbe = onEvent((evt) => {
  if (evt.type === 'probe') probes.push({ tag: String(evt.payload?.['tag'] ?? ''), phase: currentPhase });
});
const probeEvent = (tag: string): bus.LifeOsEvent => ({ type: 'probe', memberIds: ['m-b'], payload: { tag } });

{
  currentPhase = 'no-tx';
  publishAfterCommit(db, probeEvent('direct'));
  expect('总线：无事务时 publishAfterCommit 同步派发', probes.some((p) => p.tag === 'direct'));

  currentPhase = 'in-tx';
  db.transaction(() => {
    publishAfterCommit(db, probeEvent('committed'));
    // 事务体内部尚未提交 → 不应已派发
    expect('总线：事务未提交时事件不派发（inTransaction 挂起）', !probes.some((p) => p.tag === 'committed'));
    expect('总线：db.inTransaction 在事务内为 true', db.inTransaction === true);
    currentPhase = 'tx-body-finished';
  })();
  currentPhase = 'after-commit';
  expect('总线：事务提交成功后事件被派发（在事务体返回之后、COMMIT 时点）', probes.some((p) => p.tag === 'committed' && p.phase === 'tx-body-finished'));

  currentPhase = 'rollback';
  let threw = false;
  const before = (db.prepare('SELECT COUNT(*) AS c FROM automation_runs').get() as { c: number }).c;
  try {
    db.transaction(() => {
      db.prepare(
        `INSERT INTO automation_runs (id, event_key, rule_name, status, payload_json, created_at) VALUES ('rollback-probe', 'rollback-probe-key', 'probe_rule', 'applied', '{}', ?)`,
      ).run(now);
      publishAfterCommit(db, probeEvent('rolled-back'));
      throw new Error('intentional rollback');
    })();
  } catch {
    threw = true;
  }
  currentPhase = 'after-rollback';
  expect('总线：事务抛错回滚（异常照常上抛）', threw);
  expect('总线：回滚的事务不派发事件', !probes.some((p) => p.tag === 'rolled-back'));
  const after = (db.prepare('SELECT COUNT(*) AS c FROM automation_runs').get() as { c: number }).c;
  expect('总线：回滚连数据库写入一起撤销（automation_runs 未留下 rollback-probe）', after === before, `before=${before} after=${after}`);

  // 嵌套事务（savepoint）：内层提交后仍须等最外层提交才派发；外层回滚丢弃内层事件
  currentPhase = 'nested';
  db.transaction(() => {
    db.transaction(() => {
      publishAfterCommit(db, probeEvent('nested-inner'));
    })();
    expect('总线：嵌套内层事务提交后、外层未提交前仍不派发', !probes.some((p) => p.tag === 'nested-inner'));
    currentPhase = 'nested-outer-body-finished';
  })();
  currentPhase = 'after-nested';
  expect('总线：嵌套事务最外层提交后派发内层事件（外层事务体返回之后才派发）', probes.some((p) => p.tag === 'nested-inner' && p.phase === 'nested-outer-body-finished'));

  currentPhase = 'nested-rollback';
  try {
    db.transaction(() => {
      db.transaction(() => {
        publishAfterCommit(db, probeEvent('nested-rolled-back'));
      })();
      throw new Error('outer rollback');
    })();
  } catch {
    /* expected */
  }
  currentPhase = 'after-nested-rollback';
  expect('总线：外层回滚丢弃内层已“提交”的事件', !probes.some((p) => p.tag === 'nested-rolled-back'));

  // 事务提交后派发的监听器内部再开事务并 publish（如 task_handoff → 规则 linked_message_status_sync）
  const inner: string[] = [];
  const off2 = onEvent((evt) => {
    if (evt.type !== 'probe2') return;
    if (evt.payload?.['tag'] === 'outer') {
      inner.push('outer');
      db.transaction(() => {
        publishAfterCommit(db, { type: 'probe2', payload: { tag: 'inner-from-listener' } });
      })();
      return;
    }
    inner.push(String(evt.payload?.['tag'] ?? ''));
  });
  publishAfterCommit(db, { type: 'probe2', payload: { tag: 'outer' } });
  expect('总线：监听器在提交后可安全开启新事务并继续派发', inner.join(',') === 'outer,inner-from-listener', inner.join(','));
  off2();
}
offProbe();

{
  // recordAutomationRun 幂等
  const first = recordAutomationRun(db, 'unit:key-1', 'unit_rule', 'applied', { n: 1 });
  const second = recordAutomationRun(db, 'unit:key-1', 'unit_rule', 'applied', { n: 1 });
  const cnt = (db.prepare(`SELECT COUNT(*) AS c FROM automation_runs WHERE event_key = 'unit:key-1'`).get() as { c: number }).c;
  expect('automation_runs：recordAutomationRun 首次 true、重复 false、只落一行', first === true && second === false && cnt === 1, `first=${first} second=${second} cnt=${cnt}`);
  expect('规则订阅：registerEventRoutes 后 ensureAutomationRuleSubscriptions 已生效', rules.isAutomationRuleSubscribed() === true);

  // reconcile_update 事件 → 幂等观察记录（重放不重复写）
  const recEvent: bus.LifeOsEvent = {
    type: 'reconcile_update',
    memberIds: ['m-b'],
    resourceType: 'payment_event',
    resourceId: 'pe-check-1',
    version: 1,
    payload: { status: 'pending', kind: 'red_packet' },
  };
  publishAfterCommit(db, recEvent);
  publishAfterCommit(db, recEvent);
  const rows = db.prepare(`SELECT * FROM automation_runs WHERE event_key = 'reconcile_update:pe-check-1'`).all() as Array<{ rule_name: string; payload_json: string }>;
  expect('规则：reconcile_update → automation_runs 幂等一条（reconcile_pending_watch）', rows.length === 1 && rows[0]!.rule_name === rules.RULE_RECONCILE_WATCH, JSON.stringify(rows));

  // family_message mention 事件 → 幂等记录（两次发布只一条）
  publishAfterCommit(db, { type: 'family_message', resourceType: 'family_message', resourceId: 'm-mention-probe', version: 1, payload: { action: 'created', seq: 999, mentions: ['m-b'] } });
  publishAfterCommit(db, { type: 'family_message', resourceType: 'family_message', resourceId: 'm-mention-probe', version: 1, payload: { action: 'created', seq: 999, mentions: ['m-b'] } });
  const mrows = db.prepare(`SELECT rule_name FROM automation_runs WHERE event_key = 'family_message:mention:m-mention-probe'`).all() as Array<{ rule_name: string }>;
  expect('规则：family_message.created(mentions 非空) → automation_runs 幂等一条（family_mention_watch）', mrows.length === 1 && mrows[0]!.rule_name === rules.RULE_FAMILY_MENTION, JSON.stringify(mrows));
}

// =====================================================================================
// 二、SSE：真实 HTTP 流式（两账号按 memberIds 投递、不泄正文、心跳、断开清理）
// =====================================================================================
console.log('\n--- 二、SSE /api/events/stream ---');

type SseEvent = { event: string; data: Json };
type SseConn = {
  status: number;
  headers: http.IncomingHttpHeaders;
  events: SseEvent[];
  raw: () => string;
  waitFor: (pred: (ev: SseEvent) => boolean, timeoutMs?: number) => Promise<SseEvent | null>;
  waitRaw: (pred: (raw: string) => boolean, timeoutMs?: number) => Promise<boolean>;
  close: () => void;
};

function openSse(baseUrl: string, key?: string): Promise<SseConn> {
  return new Promise((resolve, reject) => {
    const u = new URL('/api/events/stream', baseUrl);
    const req = http.request(
      {
        hostname: u.hostname,
        port: Number(u.port),
        path: u.pathname,
        method: 'GET',
        headers: key ? { 'x-api-key': key, accept: 'text/event-stream' } : { accept: 'text/event-stream' },
      },
      (res) => {
        let buf = '';
        let raw = '';
        const eventsList: SseEvent[] = [];
        res.setEncoding('utf8');
        res.on('data', (chunk: string) => {
          raw += chunk;
          buf += chunk;
          let idx: number;
          while ((idx = buf.indexOf('\n\n')) >= 0) {
            const frameText = buf.slice(0, idx);
            buf = buf.slice(idx + 2);
            let evName = 'message';
            const dataLines: string[] = [];
            for (const line of frameText.split('\n')) {
              if (line.startsWith('event:')) evName = line.slice(6).trim();
              else if (line.startsWith('data:')) dataLines.push(line.slice(5).trimStart());
            }
            if (dataLines.length > 0) {
              try {
                eventsList.push({ event: evName, data: JSON.parse(dataLines.join('\n')) });
              } catch {
                /* 忽略非 JSON 帧 */
              }
            }
          }
        });
        const waitFor = async (pred: (ev: SseEvent) => boolean, timeoutMs = 2000): Promise<SseEvent | null> => {
          const start = Date.now();
          for (;;) {
            const hit = eventsList.find(pred);
            if (hit) return hit;
            if (Date.now() - start > timeoutMs) return null;
            await new Promise((r) => setTimeout(r, 10));
          }
        };
        const waitRaw = async (pred: (r: string) => boolean, timeoutMs = 2000): Promise<boolean> => {
          const start = Date.now();
          for (;;) {
            if (pred(raw)) return true;
            if (Date.now() - start > timeoutMs) return false;
            await new Promise((r) => setTimeout(r, 10));
          }
        };
        resolve({
          status: res.statusCode ?? 0,
          headers: res.headers,
          events: eventsList,
          raw: () => raw,
          waitFor,
          waitRaw,
          close: () => {
            req.destroy();
            res.destroy();
          },
        });
      },
    );
    req.on('error', reject);
    req.end();
  });
}

function httpStatus(baseUrl: string, path: string, headers: Record<string, string>): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const u = new URL(path, baseUrl);
    const req = http.request({ hostname: u.hostname, port: Number(u.port), path: u.pathname + u.search, method: 'GET', headers }, (res) => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (c: string) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode ?? 0, body }));
    });
    req.on('error', reject);
    req.end();
  });
}

const baseUrl = await app.listen({ port: 0, host: '127.0.0.1' });
console.log(`临时服务 ${baseUrl}`);

// 鉴权：无 Key / 错误 Key → 401，不建立 SSE 流
{
  const anon = await httpStatus(baseUrl, '/api/events/stream', {});
  expect('SSE 鉴权：无 X-API-Key → 401', anon.status === 401 && !anon.body.includes('event:') && !anon.body.includes('data:'), `status=${anon.status} body=${anon.body.slice(0, 120)}`);
  const bad = await httpStatus(baseUrl, '/api/events/stream', { 'x-api-key': 'not-a-valid-key' });
  expect('SSE 鉴权：错误 X-API-Key → 401', bad.status === 401, `status=${bad.status}`);
  const unreadAnon = await get('/api/family/chat/unread', {});
  expect('聊天路由鉴权：无 Key 访问 unread → 401', unreadAnon.statusCode === 401, `status=${unreadAnon.statusCode}`);
}

const sseA = await openSse(baseUrl, ADMIN);
const sseB = await openSse(baseUrl, keyB);
const sseC = await openSse(baseUrl, keyC);
{
  const ct = String(sseA.headers['content-type'] ?? '');
  const cc = String(sseA.headers['cache-control'] ?? '');
  const xa = String(sseA.headers['x-accel-buffering'] ?? '');
  expect('SSE 响应：200 + text/event-stream + no-cache + X-Accel-Buffering: no', sseA.status === 200 && ct.includes('text/event-stream') && cc.includes('no-cache') && xa === 'no', `status=${sseA.status} ct=${ct} cc=${cc} xab=${xa}`);
  const stats = events.getSseStats();
  expect('SSE 订阅表：3 个成员各 1 条连接', stats.connections === 3 && stats.members === 3 && stats.byMember[adminId] === 1 && stats.byMember['m-b'] === 1 && stats.byMember['m-c'] === 1, JSON.stringify(stats));
  const gotPing = await sseB.waitRaw((r) => (r.match(/: ping/g) ?? []).length >= 2, 1500);
  expect('SSE 心跳：80ms 间隔下收到 ≥2 次 `: ping` 注释帧', gotPing, sseB.raw().slice(0, 200));
}

// =====================================================================================
// 三、聊天 C4：发送 → 引用 → 占位 → 未读/已读 → 转任务去重 → 关联状态
// =====================================================================================
console.log('\n--- 三、家庭聊天 C4 ---');

// ---- 3.1 引用 / mentions 字段写入与规范化 ----
const SECRET_TEXT_1 = '今晚谁接孩子？记得带雨伞';
const SECRET_TEXT_2 = '我来接，六点半到学校门口';
const SECRET_TEXT_3 = '记得买牛奶和鸡蛋';
let m1Seq = 0;
let m2Seq = 0;
{
  const r1 = await sendMsg(HA, { id: 'm1', content: SECRET_TEXT_1, mentions: ['m-b', 'm-b', ' m-c ', ''] });
  expect('发消息：PUT /api/messages 首条 → 201 inserted', r1.statusCode === 201 && r1.json()?.action === 'inserted', `status=${r1.statusCode} body=${r1.body.slice(0, 200)}`);
  const row1 = r1.json()?.row;
  m1Seq = row1?.seq;
  expect('mentions 规范化：去重/去空/trim → ["m-b","m-c"]，mentions_json 为 JSON 数组字符串', Array.isArray(row1?.mentions) && row1.mentions.join(',') === 'm-b,m-c' && row1?.mentions_json === '["m-b","m-c"]', `mentions=${JSON.stringify(row1?.mentions)} raw=${row1?.mentions_json}`);
  expect('新列默认值：未传 reply_to_id → null；linked_entity_type/id → null；reply_to null；linked_status null', row1?.reply_to_id === null && row1?.linked_entity_type === null && row1?.linked_entity_id === null && row1?.reply_to === null && row1?.linked_status === null, JSON.stringify({ reply_to_id: row1?.reply_to_id, reply_to: row1?.reply_to, linked_status: row1?.linked_status }));

  // 旧客户端不传 mentions → 默认 '[]'
  const legacy = await sendMsg(HC, { id: 'm-legacy', content: '旧客户端消息' });
  expect('旧客户端不传 mentions/mentions_json → 默认 [] 与 "[]"', legacy.statusCode === 201 && legacy.json()?.row?.mentions_json === '[]' && Array.isArray(legacy.json()?.row?.mentions) && legacy.json().row.mentions.length === 0, `status=${legacy.statusCode} row=${JSON.stringify(legacy.json()?.row?.mentions_json)}`);
  await del('/api/messages/m-legacy', HC); // 清理，避免影响后续未读统计

  // 非法 mentions / 引用目标
  const badMentions = await sendMsg(HA, { id: 'm-bad-mentions', content: 'x', mentions: 'not-an-array' });
  expect('mentions 非法（非数组）→ 400 invalid_mentions', badMentions.statusCode === 400 && badMentions.json()?.error === 'invalid_mentions', `status=${badMentions.statusCode} body=${badMentions.body.slice(0, 160)}`);
  const badMentions2 = await sendMsg(HA, { id: 'm-bad-mentions2', content: 'x', mentions_json: '{"a":1}' });
  expect('mentions_json 非法（非数组 JSON）→ 400 invalid_mentions', badMentions2.statusCode === 400 && badMentions2.json()?.error === 'invalid_mentions', `status=${badMentions2.statusCode} body=${badMentions2.body.slice(0, 160)}`);
  const badReply = await sendMsg(HA, { id: 'm-bad-reply', content: 'x', reply_to_id: 'no-such-msg' });
  expect('reply_to_id 指向不存在的消息 → 400 invalid_reply_target', badReply.statusCode === 400 && badReply.json()?.error === 'invalid_reply_target', `status=${badReply.statusCode} body=${badReply.body.slice(0, 160)}`);
  const selfReply = await sendMsg(HA, { id: 'm-self-reply', content: 'x', reply_to_id: 'm-self-reply' });
  expect('reply_to_id 指向自己 → 400 invalid_reply_target', selfReply.statusCode === 400 && selfReply.json()?.error === 'invalid_reply_target', `status=${selfReply.statusCode} body=${selfReply.body.slice(0, 160)}`);

  // B 回复 m1（引用 m1），同时测试 mentions_json 别名输入
  const r2 = await sendMsg(HB, { id: 'm2', content: SECRET_TEXT_2, reply_to_id: 'm1', mentions_json: '["m-c"]' });
  const row2 = r2.json()?.row;
  m2Seq = row2?.seq;
  expect('发消息：B 回复 m1 → 201，seq 单调递增（m2.seq > m1.seq）', r2.statusCode === 201 && Number(m2Seq) > Number(m1Seq), `status=${r2.statusCode} m1Seq=${m1Seq} m2Seq=${m2Seq}`);
  expect('引用：m2.reply_to 内联原消息（id=m1, unavailable=false, content）', row2?.reply_to_id === 'm1' && row2?.reply_to?.id === 'm1' && row2?.reply_to?.unavailable === false && row2?.reply_to?.content === SECRET_TEXT_1 && row2?.reply_unavailable === false, JSON.stringify(row2?.reply_to));
  expect('mentions_json 别名输入：m2.mentions=["m-c"]', Array.isArray(row2?.mentions) && row2.mentions.join(',') === 'm-c', JSON.stringify(row2?.mentions));
}

// ---- 3.2 SSE：新消息广播给三个在线成员（含发送者自己以同步多端），payload 不含敏感正文 ----
{
  const evA = await sseA.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm1' && e.data?.action === 'created', 1500);
  const evB = await sseB.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm1' && e.data?.action === 'created', 1500);
  const evC = await sseC.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm1' && e.data?.action === 'created', 1500);
  expect('SSE family_message.created：A/B/C 三个成员都收到新消息事件（广播）', !!evA && !!evB && !!evC, `A=${!!evA} B=${!!evB} C=${!!evC}`);
  expect('SSE 帧：data 含 type/resourceType/resourceId/version(change_seq)/seq/action，但不含 content/mentions/正文', !!evA && evA.data.type === 'family_message' && evA.data.resourceType === 'family_message' && evA.data.resourceId === 'm1' && typeof evA.data.version === 'number' && evA.data.seq === m1Seq && evA.data.action === 'created' && !('content' in evA.data) && !('mentions' in evA.data) && !('payload' in evA.data), JSON.stringify(evA?.data));
  const rawAll = sseA.raw() + sseB.raw() + sseC.raw();
  expect('SSE 不泄正文：三个连接的原始流均不含消息正文/图片/作者名', !rawAll.includes(SECRET_TEXT_1) && !rawAll.includes(SECRET_TEXT_2) && !rawAll.includes('管理员') && !rawAll.includes('小美'), 'raw contains sensitive text');
  const evB2 = await sseB.waitFor((e) => e.data?.resourceId === 'm2' && e.data?.action === 'created', 1500);
  expect('SSE family_message.created：m2（B 发送）事件带 seq 且无正文', !!evB2 && evB2.data.seq === m2Seq && !sseC.raw().includes(SECRET_TEXT_2), JSON.stringify(evB2?.data));
}

// ---- 3.3 未读 / 已读 ----
const maxSeqNow = (db.prepare('SELECT COALESCE(MAX(seq),0) AS m FROM family_messages').get() as { m: number }).m;
{
  // B 未读：只计他人未删消息（m1 来自 A；不含自己发的 m2，也不含已删除的 m-legacy）
  const ub = await get('/api/family/chat/unread', HB);
  const ubj = ub.json();
  expect('未读（B）：seq>0 且 owner!=B 且未删 → 仅 [m1.seq]，不含自己发的 m2', ub.statusCode === 200 && ubj.last_read_seq === 0 && ubj.unread_count === 1 && ubj.unread_seqs.length === 1 && ubj.unread_seqs[0] === m1Seq, JSON.stringify(ubj));
  // A 未读：m2 来自 B；m-legacy 已删除不计
  const ua = await get('/api/family/chat/unread', HA);
  const uaj = ua.json();
  expect('未读（A）：只计他人未删消息 → 仅 [m2.seq]（已删的 m-legacy 不计、自己的 m1 不计）', uaj.unread_count === 1 && uaj.unread_seqs[0] === m2Seq, JSON.stringify(uaj));
  // C 未读：m1、m2 均来自他人
  const uc = await get('/api/family/chat/unread', HC);
  expect('未读（C）：m1、m2 均为他人消息 → 2 条且按 seq 升序', uc.json()?.unread_count === 2 && uc.json()?.unread_seqs?.join(',') === [m1Seq, m2Seq].join(','), JSON.stringify(uc.json()));

  // 已读推进：B 读到 m1Seq
  const rb1 = await post('/api/family/chat/read', HB, { last_read_seq: m1Seq });
  const rb1j = rb1.json();
  expect('已读（B）：推进到 m1.seq → last_read_seq 更新、未读清零、advanced=true', rb1.statusCode === 200 && rb1j.last_read_seq === m1Seq && rb1j.unread_count === 0 && rb1j.advanced === true && rb1j.clamped === false, JSON.stringify(rb1j));

  // 单调不回退：B 再提交更小值（包括 0）→ 保持 m1Seq
  const rb2 = await post('/api/family/chat/read', HB, { last_read_seq: 0 });
  const rb2j = rb2.json();
  expect('已读单调：提交更小值 0 → 不回退（last_read_seq 仍为 m1.seq，advanced=false）', rb2.statusCode === 200 && rb2j.last_read_seq === m1Seq && rb2j.advanced === false, JSON.stringify(rb2j));
  const rb3 = await post('/api/family/chat/read', HB, { last_read_seq: Number(m1Seq) - 1 });
  expect('已读单调：提交 m1.seq-1 → 仍不回退', rb3.json()?.last_read_seq === m1Seq, JSON.stringify(rb3.json()));

  // 成员隔离：B 的已读推进不影响 A / C 的未读
  const ua2 = await get('/api/family/chat/unread', HA);
  const uc2 = await get('/api/family/chat/unread', HC);
  expect('成员隔离：B 推进已读不影响 A/C 游标（A 仍 1 条、C 仍 2 条、均 last_read_seq=0）', ua2.json()?.last_read_seq === 0 && ua2.json()?.unread_count === 1 && uc2.json()?.last_read_seq === 0 && uc2.json()?.unread_count === 2, `A=${JSON.stringify(ua2.json())} C=${JSON.stringify(uc2.json())}`);

  // 超过当前最大 seq → clamp 到 max_seq
  const rbClamp = await post('/api/family/chat/read', HB, { last_read_seq: maxSeqNow + 9999 });
  const rcj = rbClamp.json();
  expect('已读校验：超过当前最大 seq → clamp 到 max_seq（clamped=true，200）', rbClamp.statusCode === 200 && rcj.clamped === true && rcj.last_read_seq === maxSeqNow, JSON.stringify(rcj));

  // 非法值 → 400 validation_error
  for (const [label, val] of [['负数', -1], ['小数', 1.5], ['字符串', '3'], ['缺失', undefined], ['null', null]] as Array<[string, unknown]>) {
    const r = await post('/api/family/chat/read', HB, val === undefined ? {} : { last_read_seq: val });
    expect(`已读校验：${label} → 400 validation_error`, r.statusCode === 400 && r.json()?.error === 'validation_error', `status=${r.statusCode} body=${r.body.slice(0, 140)}`);
  }
  // 非法请求不能破坏既有游标
  const ucfg = await get('/api/family/chat/unread', HB);
  expect('已读校验：非法请求后游标保持 max_seq 不变', ucfg.json()?.last_read_seq === maxSeqNow && ucfg.json()?.unread_count === 0, JSON.stringify(ucfg.json()));
}

// ---- 3.4 引用占位：删除被引用消息后返回「原消息不可用」 ----
{
  const d1 = await del('/api/messages/m1', HA);
  expect('删除：A 删除自己的 m1 → 200 deleted', d1.statusCode === 200 && d1.json()?.deleted === true, `status=${d1.statusCode} body=${d1.body.slice(0, 160)}`);
  const evDel = await sseB.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm1' && e.data?.action === 'deleted', 1500);
  expect('SSE family_message.deleted：删除后广播事件（仅元数据）', !!evDel && evDel.data.resourceType === 'family_message', JSON.stringify(evDel?.data));

  const g2 = await get('/api/messages/m2', HB);
  const row2 = g2.json()?.row;
  expect('引用占位（单条读取）：m2.reply_to = {id:"m1", unavailable:true, text:"原消息不可用"}，reply_unavailable=true，不泄露已删原文', g2.statusCode === 200 && row2?.reply_to_id === 'm1' && row2?.reply_to?.id === 'm1' && row2?.reply_to?.unavailable === true && row2?.reply_to?.text === '原消息不可用' && row2?.reply_unavailable === true && !JSON.stringify(row2?.reply_to).includes(SECRET_TEXT_1), JSON.stringify(row2?.reply_to));

  const l2 = await get('/api/messages?limit=50', HB);
  const rows2 = (l2.json()?.rows ?? []) as Json[];
  const listRow2 = rows2.find((r) => r.id === 'm2');
  expect('引用占位（列表拉取）：GET /api/messages 中 m2 同样返回占位；已删 m1 不出现', l2.statusCode === 200 && listRow2?.reply_to?.unavailable === true && listRow2?.reply_to?.text === '原消息不可用' && listRow2?.reply_unavailable === true && !rows2.some((r) => r.id === 'm1'), JSON.stringify(listRow2?.reply_to));

  // 增量 after_seq 拉取也保持装饰字段
  const inc = await get(`/api/messages?after_seq=0&limit=50`, HB);
  const incRow = ((inc.json()?.rows ?? []) as Json[]).find((r) => r.id === 'm2');
  expect('引用占位（增量 after_seq 拉取）：m2 仍带 reply_to.unavailable 占位', incRow?.reply_to?.unavailable === true && incRow?.reply_unavailable === true && incRow?.mentions?.join(',') === 'm-c', JSON.stringify(incRow?.reply_to));

  // m1 已删 → B 的未读不受影响（B 已读 cursor 为 maxSeqNow）；C 的未读从 2 条降为 1 条（m1 已删，只剩 m2）
  const uc3 = await get('/api/family/chat/unread', HC);
  expect('未读定义：被删除的他人消息不计未读（C 原 2 条 → m1 删后剩 m2 共 1 条）', uc3.json()?.unread_count === 1 && uc3.json()?.unread_seqs?.[0] === m2Seq, JSON.stringify(uc3.json()));

  // 回复已删除消息：新消息允许引用已软删目标（列表里呈现占位）
  const rReplyDeleted = await sendMsg(HC, { id: 'm-reply-deleted', content: '引用已删除的消息', reply_to_id: 'm1' });
  const rdRow = rReplyDeleted.json()?.row;
  expect('引用已删除消息：允许发送，返回占位 reply_to.unavailable=true', rReplyDeleted.statusCode === 201 && rdRow?.reply_to?.unavailable === true && rdRow?.reply_unavailable === true && rdRow?.reply_to?.text === '原消息不可用', `status=${rReplyDeleted.statusCode} reply_to=${JSON.stringify(rdRow?.reply_to)}`);
  await del('/api/messages/m-reply-deleted', HC);
}

// ---- 3.5 未读 20 条（供 summarize 端点取数）：A 用 /sync 批量推送 20 条，B 未读恰好 20 ----
const twentyIds: string[] = [];
{
  // 先把 B 的游标推进到当前最新（含已删消息的 seq 上界），确保后续 20 条全部未读
  const curMax = (db.prepare('SELECT COALESCE(MAX(seq),0) AS m FROM family_messages').get() as { m: number }).m;
  await post('/api/family/chat/read', HB, { last_read_seq: curMax });
  await post('/api/family/chat/read', HA, { last_read_seq: curMax });
  const rows = Array.from({ length: 20 }, (_, i) => ({ id: `m-batch-${String(i + 1).padStart(2, '0')}`, content: `批量未读消息 #${i + 1}` }));
  twentyIds.push(...rows.map((r) => r.id));
  const sync = await post('/api/messages/sync', HA, { rows });
  const sj = sync.json();
  expect('sync 批量发送：POST /api/messages/sync 20 条 → 200 applied=20', sync.statusCode === 200 && sj?.applied === 20, `status=${sync.statusCode} body=${sync.body.slice(0, 200)}`);
  const ub = await get('/api/family/chat/unread', HB);
  const ubj = ub.json();
  expect('未读 20 条：B 的 unread_count=20、unread_seqs 为 20 个严格递增 seq、均 > last_read_seq', ubj.unread_count === 20 && Array.isArray(ubj.unread_seqs) && ubj.unread_seqs.length === 20 && ubj.unread_seqs.every((s: number, i: number) => i === 0 || s > ubj.unread_seqs[i - 1]) && ubj.unread_seqs[0] > ubj.last_read_seq, JSON.stringify({ last_read_seq: ubj.last_read_seq, unread_count: ubj.unread_count, first: ubj.unread_seqs?.[0], last: ubj.unread_seqs?.[19] }));
  const ua = await get('/api/family/chat/unread', HA);
  expect('未读 20 条：A（发送者本人）的未读不包含自己批量发送的 20 条', ua.json()?.unread_count === 0, JSON.stringify(ua.json()));

  // B 把游标推进到最新 → 未读清零
  const latest = ubj.unread_seqs[19] as number;
  const rb = await post('/api/family/chat/read', HB, { last_read_seq: latest });
  expect('已读：B 推进到最新一条 → unread_count=0，last_read_seq=最新 seq', rb.json()?.last_read_seq === latest && rb.json()?.unread_count === 0, JSON.stringify(rb.json()));
}

// ---- 3.6 消息转交接：幂等去重 + 事件 + 接手/完成联动 ----
console.log('\n--- 转交接 / 关联状态联动 ---');
let handoffId = '';
{
  const m4 = await sendMsg(HC, { id: 'm-conv-handoff', content: '周六交物业费 320 元\n记得带门禁卡' });
  expect('准备：C 发送待转交消息 m-conv-handoff → 201', m4.statusCode === 201 && m4.json()?.row?.seq > 0, `status=${m4.statusCode}`);
  // 等待三个 SSE 消费掉 created 事件，便于后续精确断言新增事件
  await sseA.waitFor((e) => e.data?.resourceId === 'm-conv-handoff' && e.data?.action === 'created', 1200);
  await sseB.waitFor((e) => e.data?.resourceId === 'm-conv-handoff' && e.data?.action === 'created', 1200);
  await sseC.waitFor((e) => e.data?.resourceId === 'm-conv-handoff' && e.data?.action === 'created', 1200);

  const badTarget = await post('/api/family/chat/messages/m-conv-handoff/convert', HB, { target: 'unknown' });
  expect('convert：非法 target → 400 validation_error', badTarget.statusCode === 400 && badTarget.json()?.error === 'validation_error', `status=${badTarget.statusCode} body=${badTarget.body.slice(0, 160)}`);
  const noAssignee = await post('/api/family/chat/messages/m-conv-handoff/convert', HB, { target: 'handoff' });
  expect('convert(handoff)：缺 assignee_id → 400 validation_error', noAssignee.statusCode === 400 && noAssignee.json()?.error === 'validation_error', `status=${noAssignee.statusCode} body=${noAssignee.body.slice(0, 160)}`);
  const selfAssignee = await post('/api/family/chat/messages/m-conv-handoff/convert', HB, { target: 'handoff', assignee_id: 'm-b' });
  expect('convert(handoff)：assignee 不能是自己 → 400', selfAssignee.statusCode === 400, `status=${selfAssignee.statusCode}`);
  const missingMsg = await post('/api/family/chat/messages/no-such-message/convert', HB, { target: 'handoff', assignee_id: 'm-c' });
  expect('convert：消息不存在 → 404 not_found', missingMsg.statusCode === 404 && missingMsg.json()?.error === 'not_found', `status=${missingMsg.statusCode}`);

  const beforeHandoffEventsA = sseA.events.filter((e) => e.event === 'task_handoff').length;
  const c1 = await post('/api/family/chat/messages/m-conv-handoff/convert', HB, { target: 'handoff', assignee_id: 'm-c' });
  const c1j = c1.json();
  handoffId = c1j?.linked_entity_id;
  expect('convert(handoff)：B 把 C 的消息转交接给 C（owner=B=当前成员，assignee=C）→ 201 created=true', c1.statusCode === 201 && c1j?.created === true && c1j?.idempotent === false && c1j?.target === 'handoff' && typeof handoffId === 'string' && handoffId.length > 0, `status=${c1.statusCode} body=${c1.body.slice(0, 300)}`);
  expect('convert(handoff)：实体 source_type="family_message" / source_id=消息 id / status=offered / title 取正文首行', c1j?.entity?.source_type === 'family_message' && c1j?.entity?.source_id === 'm-conv-handoff' && c1j?.entity?.status === 'offered' && c1j?.entity?.owner_id === 'm-b' && c1j?.entity?.assignee_id === 'm-c' && String(c1j?.entity?.title ?? '').includes('周六交物业费'), JSON.stringify({ st: c1j?.entity?.source_type, sid: c1j?.entity?.source_id, status: c1j?.entity?.status, title: c1j?.entity?.title }));
  expect('convert(handoff)：返回 message.linked_entity_type="handoff"、linked_entity_id=交接 id、linked_status="offered"', c1j?.message?.linked_entity_type === 'handoff' && c1j?.message?.linked_entity_id === handoffId && c1j?.message?.linked_status === 'offered', JSON.stringify({ lt: c1j?.message?.linked_entity_type, li: c1j?.message?.linked_entity_id, ls: c1j?.message?.linked_status }));

  // 重复请求 → 200 幂等，返回同一交接，不新增第二条
  const c2 = await post('/api/family/chat/messages/m-conv-handoff/convert', HB, { target: 'handoff', assignee_id: 'm-c', title: '不同标题也应幂等' });
  const c2j = c2.json();
  const hCount = (db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE source_type = 'family_message' AND source_id = 'm-conv-handoff'`).get() as { c: number }).c;
  expect('convert 去重：重复请求 → 200 created=false idempotent=true，返回同一 linked_entity_id，DB 仅 1 条交接', c2.statusCode === 200 && c2j?.created === false && c2j?.idempotent === true && c2j?.linked_entity_id === handoffId && c2j?.entity?.id === handoffId && hCount === 1, `status=${c2.statusCode} body=${c2.body.slice(0, 240)} hCount=${hCount}`);

  // 重复 push：同 owner+source 直接插入被唯一索引挡住；走 /api/task-handoffs 自定义创建也返回既有不被新增
  const dupInsert = db
    .prepare(
      `INSERT OR IGNORE INTO task_handoffs (id, owner_id, assignee_id, title, source_type, source_id, due_date, note, status, version, accepted_by, receipt_no, responded_at, created_at, updated_at, deleted_at)
       VALUES ('ho-dup-attempt', 'm-b', 'm-c', '重复 push', 'family_message', 'm-conv-handoff', NULL, NULL, 'offered', 1, NULL, 'HO-DUP-0001', NULL, ?, ?, NULL)`,
    )
    .run(now, now);
  const hCount2 = (db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE source_type = 'family_message' AND source_id = 'm-conv-handoff'`).get() as { c: number }).c;
  expect('重复 push 去重：唯一索引 ux_task_handoffs_source 生效（INSERT OR IGNORE changes=0，仍 1 条）', dupInsert.changes === 0 && hCount2 === 1, `changes=${dupInsert.changes} count=${hCount2}`);
  const dupRoute = await post('/api/task-handoffs', HB, { title: '重复走创建接口', source_type: 'family_message', source_id: 'm-conv-handoff', assignee_id: 'm-c' });
  const hCount3 = (db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE source_type = 'family_message' AND source_id = 'm-conv-handoff'`).get() as { c: number }).c;
  expect('重复 push 去重：POST /api/task-handoffs 同来源 → 409 duplicate（返回既有 row），不新增第二条', dupRoute.statusCode === 409 && dupRoute.json()?.row?.id === handoffId && hCount3 === 1, `status=${dupRoute.statusCode} body=${dupRoute.body.slice(0, 220)} count=${hCount3}`);

  // 转成其它目标 → 409 already_linked
  const otherTarget = await post('/api/family/chat/messages/m-conv-handoff/convert', HB, { target: 'todo' });
  expect('convert：消息已关联 handoff 后再转 todo → 409 already_linked', otherTarget.statusCode === 409 && otherTarget.json()?.error === 'already_linked', `status=${otherTarget.statusCode} body=${otherTarget.body.slice(0, 160)}`);

  // SSE：task_handoff(offered) 只推 owner(B)+assignee(C)，不推给 A；family_message.linked_update 广播给三者
  const thB = await sseB.waitFor((e) => e.event === 'task_handoff' && e.data?.resourceId === handoffId && e.data?.action === 'offered', 1500);
  const thC = await sseC.waitFor((e) => e.event === 'task_handoff' && e.data?.resourceId === handoffId && e.data?.action === 'offered', 1500);
  const thA = await sseA.waitFor((e) => e.event === 'task_handoff' && e.data?.resourceId === handoffId, 400);
  expect('SSE task_handoff.offered：仅 owner(B)+assignee(C) 收到，无关成员 A 收不到', !!thB && !!thC && thA === null && sseA.events.filter((e) => e.event === 'task_handoff').length === beforeHandoffEventsA, `B=${!!thB} C=${!!thC} A=${thA === null ? 'none' : JSON.stringify(thA?.data)}`);
  expect('SSE task_handoff 帧：只含 type/resourceType/resourceId/version/action/status 等元数据，无 title/note/正文', !!thC && thC.data.type === 'task_handoff' && thC.data.resourceType === 'task_handoff' && thC.data.resourceId === handoffId && thC.data.action === 'offered' && thC.data.status === 'offered' && typeof thC.data.version === 'number' && !('title' in thC.data) && !('note' in thC.data) && !JSON.stringify(thC.data).includes('周六交物业费'), JSON.stringify(thC?.data));
  const luA = await sseA.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm-conv-handoff' && e.data?.action === 'linked_update' && e.data?.linked_status === 'offered', 1500);
  const luB = await sseB.waitFor((e) => e.data?.resourceId === 'm-conv-handoff' && e.data?.linked_status === 'offered' && e.data?.action === 'linked_update', 1500);
  const luC = await sseC.waitFor((e) => e.data?.resourceId === 'm-conv-handoff' && e.data?.linked_status === 'offered' && e.data?.action === 'linked_update', 1500);
  expect('SSE family_message.linked_update（offered）：规则联动广播给 A/B/C，帧含 linked_entity_type=handoff/linked_entity_id/seq（无正文）', !!luA && !!luB && !!luC && luA.data.linked_entity_type === 'handoff' && luA.data.linked_entity_id === handoffId && typeof luA.data.version === 'number' && !('linked_status' in luA.data) === false && !JSON.stringify(luA.data).includes('周六交物业费'), JSON.stringify(luA?.data));

  // GET 消息：linked_status 实时 join = offered
  const gm = await get('/api/messages/m-conv-handoff', HC);
  expect('GET 消息：linked_status 实时 join = "offered"', gm.json()?.row?.linked_status === 'offered' && gm.json()?.row?.linked_entity_type === 'handoff' && gm.json()?.row?.linked_entity_id === handoffId, JSON.stringify({ ls: gm.json()?.row?.linked_status, le: gm.json()?.row?.linked_entity_type }));

  // 接手：C accept（expected_version=1）
  const accept = await post(`/api/task-handoffs/${handoffId}/respond`, HC, { action: 'accept', expected_version: 1 });
  expect('交接：assignee C accept（version 1）→ 200，status=accepted、version=2', accept.statusCode === 200 && accept.json()?.row?.status === 'accepted' && accept.json()?.row?.version === 2, `status=${accept.statusCode} body=${accept.body.slice(0, 200)}`);
  const accB = await sseB.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm-conv-handoff' && e.data?.linked_status === 'accepted' && e.data?.action === 'linked_update', 1500);
  const accA = await sseA.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm-conv-handoff' && e.data?.linked_status === 'accepted' && e.data?.action === 'linked_update', 1500);
  expect('接手联动：accept 后 SSE family_message.linked_update(linked_status=accepted) 广播到 B/A', !!accB && !!accA && accB?.data?.linked_entity_id === handoffId, JSON.stringify(accB?.data));
  const gm2 = await get('/api/messages/m-conv-handoff', HA);
  expect('接手联动：GET 消息 linked_status 更新为 "accepted"', gm2.json()?.row?.linked_status === 'accepted', JSON.stringify(gm2.json()?.row?.linked_status));

  // 完成：B（owner）complete（expected_version=2）
  const complete = await post(`/api/task-handoffs/${handoffId}/respond`, HB, { action: 'complete', expected_version: 2 });
  expect('交接：owner B complete（version 2）→ 200，status=completed、version=3', complete.statusCode === 200 && complete.json()?.row?.status === 'completed' && complete.json()?.row?.version === 3, `status=${complete.statusCode} body=${complete.body.slice(0, 200)}`);
  const doneC = await sseC.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm-conv-handoff' && e.data?.linked_status === 'completed' && e.data?.action === 'linked_update', 1500);
  expect('完成联动：complete 后 SSE family_message.linked_update(linked_status=completed) 到达 C', !!doneC && doneC.data.linked_entity_id === handoffId, JSON.stringify(doneC?.data));
  const gm3 = await get('/api/messages/m-conv-handoff', HC);
  expect('完成联动：GET 消息 linked_status 更新为 "completed"；列表中也带出', gm3.json()?.row?.linked_status === 'completed', JSON.stringify(gm3.json()?.row?.linked_status));
  const listDone = await get('/api/messages?limit=100', HC);
  const listRowDone = ((listDone.json()?.rows ?? []) as Json[]).find((r) => r.id === 'm-conv-handoff');
  expect('完成联动：列表拉取同样返回 linked_status="completed"', listRowDone?.linked_status === 'completed', JSON.stringify(listRowDone?.linked_status));

  // automation_runs：完成审计幂等
  const auditKey = `task_handoff:completed:${handoffId}:v3`;
  const auditRows = db.prepare('SELECT rule_name, status, payload_json FROM automation_runs WHERE event_key = ?').all(auditKey) as Array<{ rule_name: string; status: string; payload_json: string }>;
  expect('规则：交接完成 → automation_runs 一条 handoff_completed_audit（event_key 带 version）', auditRows.length === 1 && auditRows[0]!.rule_name === rules.RULE_HANDOFF_COMPLETED && auditRows[0]!.status === 'applied', JSON.stringify(auditRows));
  // 重放同一完成事件（同 handoff/version）→ 不重复写审计，也不重复生成任务
  const hRow = db.prepare('SELECT * FROM task_handoffs WHERE id = ?').get(handoffId) as Record<string, unknown>;
  const hTotalBefore = (db.prepare('SELECT COUNT(*) AS c FROM task_handoffs').get() as { c: number }).c;
  publishAfterCommit(db, taskHandoffEvent(hRow, 'completed'));
  publishAfterCommit(db, taskHandoffEvent(hRow, 'completed'));
  const auditAfter = (db.prepare('SELECT COUNT(*) AS c FROM automation_runs WHERE event_key = ?').get(auditKey) as { c: number }).c;
  const hTotalAfter = (db.prepare('SELECT COUNT(*) AS c FROM task_handoffs').get() as { c: number }).c;
  expect('automation_runs 幂等：重放同一完成事件两次 → 审计仍 1 条、交接表不新增', auditAfter === 1 && hTotalAfter === hTotalBefore, `audit=${auditAfter} before=${hTotalBefore} after=${hTotalAfter}`);
}

// ---- 3.7 消息转待办 / 购物 / 账目：幂等去重、事件、权限 ----
console.log('\n--- 转待办 / 购物 / 账目 ---');
{
  // todo
  const mt = await sendMsg(HA, { id: 'm-conv-todo', content: '周末大扫除' });
  expect('准备：A 发送 m-conv-todo → 201', mt.statusCode === 201);
  const t1 = await post('/api/family/chat/messages/m-conv-todo/convert', HC, { target: 'todo', due_date: '2026-12-31' });
  const t1j = t1.json();
  expect('convert(todo)：C 转待办 → 201 created=true，entity.owner_id=C、source_key=family_message:<msg>:<member>、linked_status="open"', t1.statusCode === 201 && t1j?.created === true && t1j?.linked_entity_type === 'todo' && t1j?.entity?.owner_id === 'm-c' && t1j?.entity?.source_type === 'manual' && t1j?.entity?.source_key === 'family_message:m-conv-todo:m-c' && t1j?.linked_status === 'open' && t1j?.message?.linked_entity_type === 'todo' && t1j?.message?.linked_entity_id === t1j?.linked_entity_id && t1j?.message?.linked_status === 'open', `status=${t1.statusCode} body=${t1.body.slice(0, 260)}`);
  const t2 = await post('/api/family/chat/messages/m-conv-todo/convert', HC, { target: 'todo' });
  const tCount = (db.prepare(`SELECT COUNT(*) AS c FROM todos WHERE source_key = 'family_message:m-conv-todo:m-c'`).get() as { c: number }).c;
  expect('convert(todo) 去重：重复请求 → 200 created=false，同一 linked_entity_id，todos 仅 1 条', t2.statusCode === 200 && t2.json()?.created === false && t2.json()?.linked_entity_id === t1j?.linked_entity_id && tCount === 1, `status=${t2.statusCode} body=${t2.body.slice(0, 200)} count=${tCount}`);
  const evTodo = await sseB.waitFor((e) => e.event === 'family_message' && e.data?.resourceId === 'm-conv-todo' && e.data?.action === 'linked_update' && e.data?.linked_entity_type === 'todo' && e.data?.linked_status === 'open', 1500);
  expect('SSE：todo 转换后广播 family_message.linked_update(linked_entity_type=todo, linked_status=open)', !!evTodo && evTodo.data.linked_entity_id === t1j?.linked_entity_id, JSON.stringify(evTodo?.data));
  // 可见性：todos 为 hybrid，C 自己可见（linked_status 对 owner 返回真实状态 'open'）
  const gt = await get('/api/messages/m-conv-todo', HC);
  expect('todo 关联可见性：owner C 读取消息 linked_status="open"', gt.json()?.row?.linked_status === 'open', JSON.stringify(gt.json()?.row?.linked_status));

  // shopping
  const ms = await sendMsg(HA, { id: 'm-conv-shop', content: '买洗洁精' });
  expect('准备：A 发送 m-conv-shop → 201', ms.statusCode === 201);
  const s1 = await post('/api/family/chat/messages/m-conv-shop/convert', HA, { target: 'shopping', qty: '2 瓶' });
  const s1j = s1.json();
  expect('convert(shopping)：A 转购物项 → 201 created=true，entity.title=买洗洁精、qty=2 瓶、is_done=0，linked_status="open"', s1.statusCode === 201 && s1j?.created === true && s1j?.entity?.title === '买洗洁精' && s1j?.entity?.qty === '2 瓶' && s1j?.entity?.is_done === 0 && s1j?.linked_status === 'open' && s1j?.message?.linked_entity_type === 'shopping' && s1j?.message?.linked_status === 'open', `status=${s1.statusCode} body=${s1.body.slice(0, 240)}`);
  const s2 = await post('/api/family/chat/messages/m-conv-shop/convert', HA, { target: 'shopping' });
  const sCount = (db.prepare(`SELECT COUNT(*) AS c FROM shopping_items WHERE id = ?`).get(s1j?.linked_entity_id) as { c: number }).c;
  const sTotal = (db.prepare(`SELECT COUNT(*) AS c FROM shopping_items`).get() as { c: number }).c;
  expect('convert(shopping) 去重：重复请求 → 200 created=false，shopping_items 仅 1 条', s2.statusCode === 200 && s2.json()?.created === false && s2.json()?.linked_entity_id === s1j?.linked_entity_id && sCount === 1 && sTotal === 1, `status=${s2.statusCode} sTotal=${sTotal} body=${s2.body.slice(0, 180)}`);
  // 另一个成员 B 再转同一消息 → 仍返回同一既有（指针去重，不新建）
  const s3 = await post('/api/family/chat/messages/m-conv-shop/convert', HB, { target: 'shopping' });
  const sTotal2 = (db.prepare(`SELECT COUNT(*) AS c FROM shopping_items`).get() as { c: number }).c;
  expect('convert(shopping) 去重：他人（B）重复转同一消息 → 200 幂等返回既有，不新建', s3.statusCode === 200 && s3.json()?.created === false && s3.json()?.linked_entity_id === s1j?.linked_entity_id && sTotal2 === 1, `status=${s3.statusCode} total=${sTotal2} body=${s3.body.slice(0, 180)}`);

  // ledger
  const ml = await sendMsg(HB, { id: 'm-conv-ledger', content: '打车回家 28.5 元' });
  expect('准备：B 发送 m-conv-ledger → 201', ml.statusCode === 201);
  const badAmt = await post('/api/family/chat/messages/m-conv-ledger/convert', HB, { target: 'ledger' });
  expect('convert(ledger)：缺 amount → 400 validation_error', badAmt.statusCode === 400 && badAmt.json()?.error === 'validation_error', `status=${badAmt.statusCode} body=${badAmt.body.slice(0, 140)}`);
  const negAmt = await post('/api/family/chat/messages/m-conv-ledger/convert', HB, { target: 'ledger', amount: -5 });
  expect('convert(ledger)：amount<=0 → 400 validation_error', negAmt.statusCode === 400 && negAmt.json()?.error === 'validation_error', `status=${negAmt.statusCode}`);
  const l1 = await post('/api/family/chat/messages/m-conv-ledger/convert', HB, { target: 'ledger', amount: 28.5, category: '交通' });
  const l1j = l1.json();
  expect('convert(ledger)：B 转账目 → 201 created=true，amount=28.5、type=expense、dedup_hash=family_message:<msg>:<member>、is_shared=0、linked_status="recorded"', l1.statusCode === 201 && l1j?.created === true && l1j?.entity?.amount === 28.5 && l1j?.entity?.type === 'expense' && l1j?.entity?.dedup_hash === 'family_message:m-conv-ledger:m-b' && l1j?.entity?.is_shared === 0 && l1j?.entity?.category === '交通' && l1j?.linked_status === 'recorded' && l1j?.message?.linked_entity_type === 'ledger' && l1j?.message?.linked_status === 'recorded', `status=${l1.statusCode} body=${l1.body.slice(0, 260)}`);
  const l2 = await post('/api/family/chat/messages/m-conv-ledger/convert', HB, { target: 'ledger', amount: 99 });
  const lCount = (db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE dedup_hash = 'family_message:m-conv-ledger:m-b'`).get() as { c: number }).c;
  expect('convert(ledger) 去重：重复请求（金额不同也幂等）→ 200 created=false，同一 id，transactions 仅 1 条且金额仍 28.5', l2.statusCode === 200 && l2.json()?.created === false && l2.json()?.linked_entity_id === l1j?.linked_entity_id && lCount === 1 && l2.json()?.entity?.amount === 28.5, `status=${l2.statusCode} count=${lCount} body=${l2.body.slice(0, 200)}`);

  // 删除消息后不能转；已删除的被引用消息不能转
  await del('/api/messages/m-conv-ledger', HB);
  const convDeleted = await post('/api/family/chat/messages/m-conv-ledger/convert', HB, { target: 'ledger', amount: 1 });
  expect('convert：已删除的消息 → 404 not_found', convDeleted.statusCode === 404 && convDeleted.json()?.error === 'not_found', `status=${convDeleted.statusCode}`);

  // 账目私有：他人通过消息 linked_status 只能看到 'linked'（不泄露私有账目状态）
  const gl = await get('/api/messages/m-conv-ledger', HC);
  expect('账目私有：非 owner（C）读取已转账目消息 → linked_status 仅 "linked"（不暴露私有账目状态）', gl.json()?.row?.linked_status === 'linked' && gl.json()?.row?.linked_entity_type === 'ledger', JSON.stringify({ ls: gl.json()?.row?.linked_status, le: gl.json()?.row?.linked_entity_type }));
}

// ---- 3.8 permission_bump：只在事务提交后推送、只推受影响成员、回滚不推 ----
console.log('\n--- permission_bump ---');
{
  const vBefore = (db.prepare(`SELECT version FROM resource_perm_versions WHERE member_id = 'm-b' AND resource = 'trips'`).get() as { version: number } | undefined)?.version ?? 0;
  const bumpBeforeA = sseA.events.filter((e) => e.event === 'permission_bump').length;
  const bumpBeforeC = sseC.events.filter((e) => e.event === 'permission_bump').length;
  // 回滚场景：事务内 bumpPermVersions 后抛错 → 版本回滚且不发事件
  let rolled = false;
  try {
    db.transaction(() => {
      perm.bumpPermVersions(db, 'trips');
      throw new Error('rollback permission bump');
    })();
  } catch {
    rolled = true;
  }
  const vAfterRollback = (db.prepare(`SELECT version FROM resource_perm_versions WHERE member_id = 'm-b' AND resource = 'trips'`).get() as { version: number } | undefined)?.version ?? 0;
  const bumpAfterRollbackB = sseB.events.filter((e) => e.event === 'permission_bump').length;
  expect('permission_bump：事务回滚 → 版本号不变且不发任何事件', rolled && vAfterRollback === vBefore && bumpAfterRollbackB === 0, `rolled=${rolled} vBefore=${vBefore} vAfter=${vAfterRollback} bumpB=${bumpAfterRollbackB}`);
  // 提交场景
  db.transaction(() => {
    perm.bumpPermVersions(db, 'trips');
  })();
  const evPb = await sseB.waitFor((e) => e.event === 'permission_bump' && e.data?.resource === 'trips', 1500);
  const evPbA = await sseA.waitFor((e) => e.event === 'permission_bump', 300);
  const evPbC = await sseC.waitFor((e) => e.event === 'permission_bump', 300);
  const vAfter = (db.prepare(`SELECT version FROM resource_perm_versions WHERE member_id = 'm-b' AND resource = 'trips'`).get() as { version: number }).version;
  expect('permission_bump：bumpPermVersions 提交后成员 B 收到事件（resource=trips、version=新版本号、只含元数据）', !!evPb && evPb.data.type === 'permission_bump' && evPb.data.version === vAfter && evPb.data.resourceType === 'trips' && evPb.data.resourceId === 'trips' && Object.keys(evPb.data).sort().join(',') === 'resource,resourceId,resourceType,type,version', JSON.stringify(evPb?.data));
  // bumpPermVersions(db, 'trips') 是「共享 trips 权限版本」的全局 bump：A/B/C 各收到 1 条，且每条 version 对应各自 member 的版本行（只含元数据）
  const rowsAfter = db.prepare(`SELECT member_id, version FROM resource_perm_versions WHERE resource = 'trips'`).all() as Array<{ member_id: string; version: number }>;
  const vA = rowsAfter.find((r) => r.member_id === adminId)?.version;
  const vC = rowsAfter.find((r) => r.member_id === 'm-c')?.version;
  expect('permission_bump：bump 作用于每个成员版本行，A/C 各收到 1 条（version 与各自 DB 行一致，未多发）', evPbA !== null && evPbC !== null && sseA.events.filter((e) => e.event === 'permission_bump').length === bumpBeforeA + 1 && sseC.events.filter((e) => e.event === 'permission_bump').length === bumpBeforeC + 1 && evPbA.data.version === vA && evPbC.data.version === vC, `vA=${vA} gotA=${evPbA?.data?.version} vC=${vC} gotC=${evPbC?.data?.version}`);
}

// ---- 3.9 断开清理：关闭三个客户端 → 订阅表清空、心跳定时器清理 ----
{
  sseA.close();
  sseB.close();
  sseC.close();
  const start = Date.now();
  while (events.getSseStats().connections > 0 && Date.now() - start < 1500) await new Promise((r) => setTimeout(r, 15));
  const stats = events.getSseStats();
  expect('SSE 断开清理：客户端关闭后订阅表 connections=0、members=0', stats.connections === 0 && stats.members === 0, JSON.stringify(stats));
  const after = events.closeAllSseConnections();
  expect('SSE 清理：closeAllSseConnections 无残留连接', after === 0);
}

// =====================================================================================
// 收尾
// =====================================================================================
await app.close();
closeDb();
try {
  rmSync(tmp, { recursive: true, force: true });
} catch {
  /* Windows 下文件句柄延迟释放，忽略清理失败 */
}

const passed = checks.filter((c) => c.ok).length;
const failed = checks.filter((c) => !c.ok);
console.log(`\n==== check-v19-chat-c4: ${passed}/${checks.length} passed, ${failed.length} failed ====`);
if (failed.length > 0) {
  for (const f of failed) console.log(`FAILED: ${f.name} ${f.detail ? '<< ' + f.detail : ''}`);
  process.exit(1);
}
process.exit(0);
