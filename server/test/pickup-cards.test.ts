/**
 * LifeOS 2.6.x · 家庭代取状态卡回归测试（临时 SQLite，不触碰真实 data/lifeos.db）
 *
 * 覆盖：货主预览/创建脱敏、私密包裹默认不可见、首个接手成功其余 409+最新结果、
 * expected_version 冲突、阶段提醒唯一且进入详情已看、催办幂等、撤回、改为自取、
 * “我已取”反馈→货主确认、物流签收单调关单且旧状态不回退不重开、终止后无待办提醒、
 * 过期、非参与者/跨账号拒绝、zod 严格校验与输入前缀/手机号/完整单号/取件码清洗。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

// 环境隔离必须在动态 import 服务端模块之前完成。
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-pickup-cards-test-'));
const ADMIN_KEY = 'lof_pickup_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '系统管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin } = await import('../src/auth/index.js');
const { registerPickupCardsRoutes } = await import('../src/routes/pickup-cards.js');
const pickupLib = await import('../src/lib/pickup-cards.js');

type Json = Record<string, any>;
interface TestMember {
  id: string;
  key: string;
  name: string;
}

const HOUR = 3_600_000;
const future = (hours = 24): string => new Date(Date.now() + hours * HOUR).toISOString();
const past = (minutes = 5): string => new Date(Date.now() - minutes * 60_000).toISOString();

// 任何家庭可见响应、货主响应里都不应出现的凭证/隐私片段。
const SECRETS = [
  'A1-2345',
  'ZT9876543210123',
  '13812345678',
  '884812',
  '553311',
  '776655',
  '取件码',
  '取件密码',
  '取货号',
  '凭码',
  '原始备注',
  '保密备注',
  '8899',
  '776611',
];
// 有些测试包会带安全备注，保留对“这些字符串不得出现”的独立断言。
function assertNoLeak(raw: string, label: string): void {
  for (const secret of SECRETS) {
    assert.equal(raw.includes(secret), false, `${label} 泄露了 ${JSON.stringify(secret)}: ${raw}`);
  }
}

async function call(
  app: any,
  method: 'GET' | 'POST',
  url: string,
  key?: string,
  payload?: unknown,
): Promise<{ status: number; body: Json; raw: string }> {
  const headers: Record<string, string> = {};
  if (key) headers['x-api-key'] = key;
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method,
    url,
    headers,
    ...(payload !== undefined ? { payload } : {}),
  });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body, raw: res.body };
}

let app: any;
let db: any;
let owner: TestMember;
let helperB: TestMember;
let helperC: TestMember;
let outsiderD: TestMember;

async function addMember(name: string): Promise<TestMember> {
  const r = await call(app, 'POST', '/api/members', ADMIN_KEY, { name, role: 'member' });
  assert.equal(r.status, 201, `创建成员 ${name} 失败: ${r.raw}`);
  return { id: String(r.body.id), key: String(r.body.api_key), name };
}

function insertPackage(ownerId: string, over: Record<string, unknown> = {}): string {
  const id = randomUUID();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO packages
       (id, owner_id, title, carrier, tracking_no, status, notes, phone_tail,
        pickup_code, pickup_station, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    id,
    ownerId,
    over.title ?? '普通包裹',
    over.carrier ?? '中通快递',
    over.tracking_no ?? 'ZT0000000000001',
    over.status ?? 'pickup',
    over.notes ?? null,
    over.phone_tail ?? null,
    over.pickup_code ?? null,
    over.pickup_station ?? null,
    ts,
    ts,
  );
  return id;
}

async function createCard(key: string, payload: Json) {
  return call(app, 'POST', '/api/pickup-cards', key, payload);
}

async function action(key: string, cardId: string, verb: string, expectedVersion: number) {
  return call(app, 'POST', `/api/pickup-cards/${cardId}/${verb}`, key, {
    expected_version: expectedVersion,
  });
}

function reminderCount(cardId: string, stage?: string): number {
  const row = stage
    ? (db
        .prepare('SELECT COUNT(*) AS n FROM pickup_card_reminders WHERE card_id = ? AND stage = ?')
        .get(cardId, stage) as { n: number })
    : (db.prepare('SELECT COUNT(*) AS n FROM pickup_card_reminders WHERE card_id = ?').get(cardId) as {
        n: number;
      });
  return row.n;
}

function pendingReminderCount(cardId: string): number {
  return (
    db
      .prepare(
        `SELECT COUNT(*) AS n FROM pickup_card_reminders
          WHERE card_id = ? AND cancelled_at IS NULL AND seen_at IS NULL`,
      )
      .get(cardId) as { n: number }
  ).n;
}

bootstrapAdmin();
app = await buildApp();
// 便于 lead 把路由接入 app.ts 后测试仍可直接运行：已接入则不重复注册。
if (!app.hasRoute({ method: 'GET', url: '/api/pickup-cards' })) {
  registerPickupCardsRoutes(app);
}
db = getDb();

const adminRow = db.prepare('SELECT id FROM members WHERE role = ? LIMIT 1').get('admin');
assert.ok(adminRow, 'bootstrapAdmin 应创建管理员');

// ===========================================================================
// 0) 货主、家人、旁观成员与主测试包裹
// ===========================================================================
let pkgMain: string;
let pkgPrivate: string;
let card1: string;

test('准备成员与带敏感凭证的包裹；预览只返回脱敏字段', async () => {
  owner = await addMember('货主甲');
  helperB = await addMember('家人乙');
  helperC = await addMember('家人丙');
  outsiderD = await addMember('路人丁');

  pkgMain = insertPackage(owner.id, {
    title: '取件码A1-2345 菜鸟驿站代取 原始备注',
    tracking_no: 'ZT9876543210123',
    status: 'pickup',
    notes: '保密备注 取件密码：884812 电话 13812345678',
    phone_tail: '5678',
    pickup_code: '取件码为：A1-2345',
    pickup_station: '菜鸟驿站（人民路138号）',
  });
  pkgPrivate = insertPackage(owner.id, {
    title: '私人包裹 原始备注',
    tracking_no: 'ZT0000000000999',
    status: 'pickup',
    notes: '保密备注',
    pickup_code: '凭码 776611',
    pickup_station: '私人驿站',
  });

  // 未登录 401
  for (const [method, url, payload] of [
    ['GET', '/api/pickup-cards', undefined],
    ['POST', '/api/pickup-cards/preview', { package_id: pkgMain }],
    ['POST', '/api/pickup-cards', { package_id: pkgMain, pickup_by: future() }],
    ['GET', '/api/pickup-cards/whatever', undefined],
    ['POST', '/api/pickup-cards/whatever/accept', { expected_version: 1 }],
  ] as Array<['GET' | 'POST', string, unknown]>) {
    const r = await call(app, method, url, undefined, payload);
    assert.equal(r.status, 401, `${method} ${url} 未登录应 401: ${r.raw}`);
  }

  // 预览：货主本人 200，只含脱敏字段
  const prev = await call(app, 'POST', '/api/pickup-cards/preview', owner.key, { package_id: pkgMain });
  assert.equal(prev.status, 200, prev.raw);
  assertNoLeak(prev.raw, '货主预览包裹');
  assert.equal(prev.body.package_id, pkgMain);
  assert.equal(prev.body.title, '家人代取包裹');
  assert.equal(prev.body.note, null);
  assert.equal(prev.body.redacted.title, true);
  // 未由货主选择备注时，不复制包裹原始 notes，也不伪造“已脱敏备注”
  assert.equal(prev.body.redacted.note, false);
  assert.equal(typeof prev.body.pickup_by, 'string');
  assert.ok(Date.parse(prev.body.pickup_by) > Date.now(), '默认截止时间应在未来');
  assert.equal(prev.body.can_create, true);
  assert.equal('package' in prev.body, false, '预览不得返回原始 package 对象');
  assert.equal('pickup_code' in prev.body, false);
  assert.equal('tracking_no' in prev.body, false);
  assert.equal('notes' in prev.body, false);

  // 货主选择的自定义字段也必须再次脱敏（标题内嵌取件码/凭码/手机号/长数字）
  for (const dirty of [
    { title: '取件码为：A1-2345 帮拿一下' },
    { title: '取件密码：884812 帮拿一下' },
    { title: '取货号 8899 帮拿一下' },
    { title: '凭码 776655 帮拿一下' },
    { note: '放门口，取件码 553311 谢啦' },
    { note: '凭码 776655 取件，联系电话 13812345678' },
    { station: '取货号 8899 菜鸟驿站' },
    { station: '菜鸟驿站 13812345678' },
    { title: '快递到了 电话 13812345678' },
    { title: '帮我拿一下 ZT9876543210123' },
  ]) {
    const r = await call(app, 'POST', '/api/pickup-cards/preview', owner.key, {
      package_id: pkgMain,
      ...dirty,
    });
    assert.equal(r.status, 200, `预览脱敏样例应 200: ${r.raw}`);
    assertNoLeak(r.raw, `自定义预览 ${JSON.stringify(dirty)}`);
    for (const v of Object.values(dirty)) {
      if (v.includes('取件码') || v.includes('取件密码') || v.includes('取货号') || v.includes('凭码')) {
        assert.equal(String(r.body.title).includes('取件'), false);
        assert.equal(String(r.body.note ?? '').includes('取件'), false);
      }
    }
  }

  // 私人包裹：其他成员预览/创建均 404，列表看不到
  const privPrev = await call(app, 'POST', '/api/pickup-cards/preview', helperB.key, {
    package_id: pkgPrivate,
  });
  assert.equal(privPrev.status, 404, privPrev.raw);
  const privCreate = await createCard(helperB.key, { package_id: pkgPrivate, pickup_by: future() });
  assert.equal(privCreate.status, 404, privCreate.raw);
  assertNoLeak(privPrev.raw + privCreate.raw, '私人包裹越权预览');

  const beforeList = await call(app, 'GET', '/api/pickup-cards', helperB.key);
  assert.equal(beforeList.status, 200, beforeList.raw);
  assert.equal(beforeList.body.cards.length, 0, '未建卡前家人列表应为空');
  assert.equal(beforeList.raw.includes(pkgPrivate), false);
  assert.equal(beforeList.raw.includes(pkgMain), false, '未建卡前包裹 id 不应出现在家庭列表');
});

test('货主创建共享卡：仅保存脱敏字段；重复活动卡 409；家庭视图无包裹链接与凭证', async () => {
  // 跨账号/多余字段 400 或 404
  const cross = await createCard(helperB.key, { package_id: pkgMain, pickup_by: future() });
  assert.equal(cross.status, 404, cross.raw);
  const extraCred = await createCard(owner.key, {
    package_id: pkgMain,
    pickup_by: future(),
    pickup_code: 'A1-2345',
  });
  assert.equal(extraCred.status, 400, extraCred.raw);
  const extraTrack = await createCard(owner.key, {
    package_id: pkgMain,
    pickup_by: future(),
    tracking_no: 'ZT9876543210123',
  });
  assert.equal(extraTrack.status, 400, extraTrack.raw);

  const created = await createCard(owner.key, {
    package_id: pkgMain,
    title: '取件码为：A1-2345 帮拿一下',
    station: '菜鸟驿站 东门',
    note: '放门口，取件码 553311 谢啦',
    pickup_by: future(24),
  });
  assert.equal(created.status, 201, created.raw);
  assertNoLeak(created.raw, '货主创建响应');
  const card = created.body.card;
  card1 = String(card.id);
  assert.equal(card.status, 'open');
  assert.equal(card.version, 1);
  assert.equal(card.title, '家人代取包裹');
  assert.equal(card.station, '菜鸟驿站 东门');
  assert.equal(card.note, '放门口');
  assert.equal(card.owner_id, owner.id);
  assert.equal(card.assignee_id, null);
  assert.deepEqual(card.card_ref, { type: 'pickup_card', id: card1 });
  assert.equal(card.owner_context.package_id, pkgMain);
  assert.equal(card.owner_context.package_status, 'pickup');

  // 数据库中落盘的行也不含凭证/原文
  const dbRow = db.prepare('SELECT * FROM pickup_cards WHERE id = ?').get(card1) as Json;
  assertNoLeak(JSON.stringify(dbRow), 'pickup_cards 数据库行');
  for (const forbiddenCol of ['pickup_code', 'tracking_no', 'phone', 'phone_tail', 'notes', 'raw_notes']) {
    assert.equal(forbiddenCol in dbRow, false, `pickup_cards 不应有列 ${forbiddenCol}`);
  }
  assert.equal(dbRow.title, '家人代取包裹');
  assert.equal(dbRow.note, '放门口');

  // 重复创建活动卡 409 + 最新安全卡
  const dup = await createCard(owner.key, { package_id: pkgMain, pickup_by: future(48) });
  assert.equal(dup.status, 409, dup.raw);
  assert.equal(dup.body.error, 'active_card_exists');
  assert.equal(dup.body.card.id, card1);
  assert.equal(dup.body.card.status, 'open');
  assert.equal(dup.body.card.version, 1);
  assertNoLeak(dup.raw, '重复创建 409');

  // 家人 open 列表：可见，但只有安全投影
  const listB = await call(app, 'GET', '/api/pickup-cards', helperB.key);
  assert.equal(listB.status, 200, listB.raw);
  assertNoLeak(listB.raw, '家人列表(open)');
  assert.equal(listB.body.cards.length, 1);
  const viewB = listB.body.cards[0];
  assert.equal(viewB.id, card1);
  assert.equal(viewB.package_id, undefined, '家庭视图不得返回 package_id');
  assert.equal(viewB.owner_context, undefined, '家庭视图不得返回 owner_context');
  assert.equal(viewB.is_owner, false);
  assert.equal(viewB.can_accept, true);
  assert.deepEqual(viewB.card_ref, { type: 'pickup_card', id: card1 });
  assert.equal(viewB.title, '家人代取包裹');
  assert.equal(viewB.note, '放门口');

  // 家人 open 详情：可见（可接手），但同样无包裹链接/凭证
  const detailB = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperB.key);
  assert.equal(detailB.status, 200, detailB.raw);
  assertNoLeak(detailB.raw, '家人详情(open)');
  assert.equal(detailB.body.card.package_id, undefined);
  assert.equal(detailB.body.card.owner_context, undefined);
  assert.equal('pickup_code' in detailB.body.card, false);
  assert.equal('tracking_no' in detailB.body.card, false);
  assert.equal('phone_tail' in detailB.body.card, false);
  assert.equal('notes' in detailB.body.card, false);

  // 货主详情 200：有 owner_context，但无凭证
  const detailA = await call(app, 'GET', `/api/pickup-cards/${card1}`, owner.key);
  assert.equal(detailA.status, 200, detailA.raw);
  assertNoLeak(detailA.raw, '货主详情');
  assert.equal(detailA.body.card.owner_context.package_id, pkgMain);
  assert.equal('pickup_code' in detailA.body.card, false);
  assert.equal('tracking_no' in detailA.body.card, false);
  assert.equal('notes' in detailA.body.card, false);
  assert.equal(detailA.raw.includes('pickup_code'), false);
});

// ===========================================================================
// 1) 接手竞态：第一个成功，第二个 409 + 最新结果；版本冲突与撤回
// ===========================================================================
test('首个接手成功；第二个成员和过期版本拿到 409 最新结果；非参与者被拒', async () => {
  // 接手前家人 B 详情为“已看”路径不改变版本
  const r1 = await action(helperB.key, card1, 'accept', 1);
  assert.equal(r1.status, 200, r1.raw);
  assertNoLeak(r1.raw, 'B 接手响应');
  assert.equal(r1.body.card.status, 'accepted');
  assert.equal(r1.body.card.version, 2);
  assert.equal(r1.body.card.assignee_id, helperB.id);
  assert.equal(r1.body.card.assignee_name, '家人乙');
  assert.equal(r1.body.card.is_assignee, true);
  assert.equal(r1.body.card.owner_context, undefined, '接手人视图不得返回 owner_context');
  assert.equal(r1.body.card.package_id, undefined);
  assert.equal(r1.body.card.can_feedback, true);

  // 第二个成员用最新版本接手：409 invalid_transition + 最新安全卡（不是 403）
  const c2 = await action(helperC.key, card1, 'accept', 2);
  assert.equal(c2.status, 409, c2.raw);
  assert.equal(c2.body.error, 'invalid_transition');
  assert.match(String(c2.body.message), /已有家人接手/);
  assert.equal(c2.body.card.status, 'accepted');
  assert.equal(c2.body.card.version, 2);
  assert.equal(c2.body.card.assignee_id, helperB.id);
  assert.equal(c2.body.card.assignee_id === helperC.id, false, 'C 不得成为共同接手人');
  assert.equal(c2.body.card.owner_context, undefined, '冲突最新结果不得泄露货主上下文');
  assert.equal(c2.body.card.can_feedback, false);
  assertNoLeak(c2.raw, 'C 接手冲突');

  // 第二个成员用旧版本：409 version_conflict + 最新结果
  const c1 = await action(helperC.key, card1, 'accept', 1);
  assert.equal(c1.status, 409, c1.raw);
  assert.equal(c1.body.error, 'version_conflict');
  assert.equal(c1.body.card.version, 2);
  assert.equal(c1.body.card.assignee_id, helperB.id);
  assertNoLeak(c1.raw, 'C 旧版本接手');

  // 重复接手/货主接手
  const bAgain = await action(helperB.key, card1, 'accept', 2);
  assert.equal(bAgain.status, 409, bAgain.raw);
  assert.equal(bAgain.body.error, 'invalid_transition');
  assert.equal(bAgain.body.card.assignee_id, helperB.id);
  const ownerAccept = await action(owner.key, card1, 'accept', 2);
  assert.equal(ownerAccept.status, 403, ownerAccept.raw);
  assert.equal(ownerAccept.body.error, 'forbidden');

  // 非参与者 D：不能看已接手的卡，列表/各动作均拒，且响应不泄露卡片内容
  const dDetail = await call(app, 'GET', `/api/pickup-cards/${card1}`, outsiderD.key);
  assert.equal(dDetail.status, 403, dDetail.raw);
  assert.equal(dDetail.raw.includes('家人代取包裹'), false);
  assert.equal(dDetail.raw.includes(helperB.id), false);
  assertNoLeak(dDetail.raw, '非参与者详情');
  const dList = await call(app, 'GET', '/api/pickup-cards', outsiderD.key);
  assert.equal(dList.status, 200, dList.raw);
  assert.equal(dList.body.cards.some((c: Json) => c.id === card1), false);
  assert.equal(dList.raw.includes('家人代取包裹'), false);
  for (const verb of ['feedback', 'urge', 'withdraw', 'self-pickup', 'confirm', 'close']) {
    const r = await action(outsiderD.key, card1, verb, 2);
    assert.equal(r.status, 403, `D ${verb} 应 403: ${r.raw}`);
    assert.equal(r.body.error, 'forbidden');
    assert.equal('card' in r.body, false, `403 ${verb} 不应携带卡片`);
    assertNoLeak(r.raw, `D ${verb}`);
  }
  const cDetail = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperC.key);
  assert.equal(cDetail.status, 403, cDetail.raw);
  const cFeedback = await action(helperC.key, card1, 'feedback', 2);
  assert.equal(cFeedback.status, 403, cFeedback.raw);

  // 接手人/旁观者不能执行货主动作
  for (const verb of ['urge', 'withdraw', 'self-pickup', 'confirm', 'close']) {
    const r = await action(helperB.key, card1, verb, 2);
    assert.equal(r.status, 403, `B ${verb} 应 403: ${r.raw}`);
    assert.equal(r.body.error, 'forbidden');
  }

  // 货主详情拥有 owner_context
  const aDetail = await call(app, 'GET', `/api/pickup-cards/${card1}`, owner.key);
  assert.equal(aDetail.status, 200, aDetail.raw);
  assert.equal(aDetail.body.card.owner_context.package_id, pkgMain);
  assert.equal(aDetail.body.card.status, 'accepted');
  assert.equal(aDetail.body.card.version, 2);

  // 货主旧版本撤回：409 version_conflict + 最新结果，不执行写
  const staleWithdraw = await action(owner.key, card1, 'withdraw', 1);
  assert.equal(staleWithdraw.status, 409, staleWithdraw.raw);
  assert.equal(staleWithdraw.body.error, 'version_conflict');
  assert.equal(staleWithdraw.body.card.version, 2);
  assert.equal(staleWithdraw.body.card.status, 'accepted');
  assert.equal(staleWithdraw.body.card.owner_context.package_id, pkgMain);
  assertNoLeak(staleWithdraw.raw, '货主旧版本撤回');
  const stillAccepted = db.prepare('SELECT status, version FROM pickup_cards WHERE id = ?').get(card1);
  assert.equal(stillAccepted.status, 'accepted');
  assert.equal(stillAccepted.version, 2);

  // 正确版本撤回 → withdrawn
  const withdrawn = await action(owner.key, card1, 'withdraw', 2);
  assert.equal(withdrawn.status, 200, withdrawn.raw);
  assertNoLeak(withdrawn.raw, '货主撤回');
  assert.equal(withdrawn.body.card.status, 'withdrawn');
  assert.equal(withdrawn.body.card.version, 3);
  assert.ok(withdrawn.body.card.withdrawn_at);
  assert.equal(withdrawn.body.card.assignee_id, helperB.id, '历史接手人保留以便审计');

  // 撤回后：普通家庭成员不再可见，但历史接手人仍可读到终态（无 owner_context），不能再写
  const bAfterWithdraw = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperB.key);
  assert.equal(bAfterWithdraw.status, 200, bAfterWithdraw.raw);
  assert.equal(bAfterWithdraw.body.card.status, 'withdrawn');
  assert.equal(bAfterWithdraw.body.card.version, 3);
  assert.equal(bAfterWithdraw.body.card.owner_context, undefined);
  assert.equal(bAfterWithdraw.body.card.package_id, undefined);
  assertNoLeak(bAfterWithdraw.raw, '接手人查看撤回终态');
  const cAfterWithdraw = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperC.key);
  assert.equal(cAfterWithdraw.status, 403, cAfterWithdraw.raw);
  const fb = await action(helperB.key, card1, 'feedback', 3);
  assert.equal(fb.status, 409, fb.raw);
  assert.equal(fb.body.error, 'invalid_transition');
  assert.equal(fb.body.card.status, 'withdrawn');
  assertNoLeak(fb.raw, '接手人反馈撤回卡');
  const acceptClosed = await action(helperC.key, card1, 'accept', 3);
  assert.equal(acceptClosed.status, 409, acceptClosed.raw);
  assert.equal(acceptClosed.body.card.status, 'withdrawn');

  // 撤回释放“同一包裹仅一张活动卡”，可重新发起
  const re = await createCard(owner.key, {
    package_id: pkgMain,
    title: '帮拿一下快递',
    note: '放门口',
    pickup_by: future(24),
  });
  assert.equal(re.status, 201, re.raw);
  assert.equal(re.body.card.status, 'open');
  assert.equal(re.body.card.version, 1);
  card1 = String(re.body.card.id);
});

// ===========================================================================
// 2) 阶段提醒（每阶段唯一）、详情已看、催办幂等、“我已取”→确认
// ===========================================================================
test('每阶段最多一条提醒、进入详情标已看、催办幂等、反馈→确认闭环', async () => {
  // --- open 阶段 ---
  const urgeOpen = await action(owner.key, card1, 'urge', 1);
  assert.equal(urgeOpen.status, 200, urgeOpen.raw);
  assertNoLeak(urgeOpen.raw, 'open 催办');
  assert.equal(urgeOpen.body.card.version, 1, '催办不推进卡片版本');
  assert.equal(urgeOpen.body.card.status, 'open');
  assert.equal(urgeOpen.body.deduped, false);
  assert.equal(urgeOpen.body.reminder.stage, 'open');
  assert.equal(urgeOpen.body.reminder.target_member_id, null);
  assert.equal(urgeOpen.body.reminder.pending, true);
  const rOpenId = String(urgeOpen.body.reminder.id);
  assert.equal(reminderCount(card1, 'open'), 1);

  const urgeOpenAgain = await action(owner.key, card1, 'urge', 1);
  assert.equal(urgeOpenAgain.status, 200, urgeOpenAgain.raw);
  assert.equal(urgeOpenAgain.body.deduped, true);
  assert.equal(urgeOpenAgain.body.reminder.id, rOpenId);
  assert.equal(reminderCount(card1, 'open'), 1, '同一对象+阶段只保留一条提醒');

  // B 进入详情 → 标记 open 提醒已看；再次进入不重复产生
  const seenOpenB = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperB.key);
  assert.equal(seenOpenB.status, 200, seenOpenB.raw);
  assert.ok(seenOpenB.body.seen_reminder_ids.includes(rOpenId), seenOpenB.raw);
  const seenOpenB2 = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperB.key);
  assert.equal(seenOpenB2.body.seen_reminder_ids.length, 0);
  const rowOpen = db.prepare('SELECT * FROM pickup_card_reminders WHERE id = ?').get(rOpenId) as Json;
  assert.ok(rowOpen.seen_at);
  assert.equal(rowOpen.seen_by, helperB.id);
  // 再次催办仍幂等，已看的不重新变待办
  const urgeOpenThird = await action(owner.key, card1, 'urge', 1);
  assert.equal(urgeOpenThird.body.deduped, true);
  assert.equal(urgeOpenThird.body.reminder.pending, false);
  assert.equal(reminderCount(card1, 'open'), 1);

  // --- accepted 阶段 ---
  const accept = await action(helperB.key, card1, 'accept', 1);
  assert.equal(accept.status, 200, accept.raw);
  assert.equal(accept.body.card.version, 2);
  assert.equal(accept.body.card.status, 'accepted');
  const oldOpen = db.prepare('SELECT cancelled_at FROM pickup_card_reminders WHERE id = ?').get(rOpenId) as Json;
  assert.ok(oldOpen.cancelled_at, '进入新阶段后旧阶段提醒应失效');

  const urgeAccepted = await action(owner.key, card1, 'urge', 2);
  assert.equal(urgeAccepted.status, 200, urgeAccepted.raw);
  assert.equal(urgeAccepted.body.deduped, false);
  assert.equal(urgeAccepted.body.reminder.stage, 'accepted');
  assert.equal(urgeAccepted.body.reminder.target_member_id, helperB.id);
  const rAcceptedId = String(urgeAccepted.body.reminder.id);
  assert.equal(reminderCount(card1, 'accepted'), 1);
  const urgeAcceptedAgain = await action(owner.key, card1, 'urge', 2);
  assert.equal(urgeAcceptedAgain.body.deduped, true);
  assert.equal(urgeAcceptedAgain.body.reminder.id, rAcceptedId);
  assert.equal(reminderCount(card1, 'accepted'), 1);

  const seenAcceptedB = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperB.key);
  assert.equal(seenAcceptedB.status, 200, seenAcceptedB.raw);
  assert.ok(seenAcceptedB.body.seen_reminder_ids.includes(rAcceptedId), seenAcceptedB.raw);
  // C（非参与者）不能通过详情把 B 的提醒标记为已看
  const cTry = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperC.key);
  assert.equal(cTry.status, 403, cTry.raw);
  const acceptedRow = db.prepare('SELECT seen_by FROM pickup_card_reminders WHERE id = ?').get(rAcceptedId) as Json;
  assert.equal(acceptedRow.seen_by, helperB.id);

  // --- 我已取反馈（物流未签收）：进入 picked_up，只提醒货主核对，不关单 ---
  const feedback = await action(helperB.key, card1, 'feedback', 2);
  assert.equal(feedback.status, 200, feedback.raw);
  assertNoLeak(feedback.raw, 'B 我已取反馈');
  assert.equal(feedback.body.card.status, 'picked_up');
  assert.equal(feedback.body.card.version, 3);
  assert.ok(feedback.body.card.picked_up_at);
  assert.equal(feedback.body.card.closed_at, null);
  assert.equal(feedback.body.card.close_reason, null);
  // 货主视图才会带上 owner_check_required（接手人视图不暴露货主核对位）
  assert.equal(feedback.body.card.owner_check_required, undefined);
  assert.equal(feedback.body.reminder.stage, 'picked_up');
  assert.equal(feedback.body.reminder.target_member_id, owner.id);
  assert.equal(feedback.body.reminder.created_by, helperB.id);
  assert.equal(feedback.body.reminder.reason, 'pickup_feedback');
  assert.equal(feedback.body.reminder.pending, true);
  const rPickedId = String(feedback.body.reminder.id);
  assert.equal(reminderCount(card1, 'picked_up'), 1);
  // 旧阶段提醒全部取消
  assert.ok((db.prepare('SELECT cancelled_at FROM pickup_card_reminders WHERE id = ?').get(rAcceptedId) as Json).cancelled_at);
  // 催办 picked_up：同一阶段已有反馈提醒，去重且不新增
  const urgePicked = await action(owner.key, card1, 'urge', 3);
  assert.equal(urgePicked.status, 200, urgePicked.raw);
  assert.equal(urgePicked.body.deduped, true);
  assert.equal(urgePicked.body.reminder.id, rPickedId);
  assert.equal(reminderCount(card1, 'picked_up'), 1);
  // 接手人不能确认/关闭
  for (const verb of ['confirm', 'close', 'withdraw', 'self-pickup', 'urge']) {
    const r = await action(helperB.key, card1, verb, 3);
    assert.equal(r.status, 403, `B picked_up ${verb} 应 403: ${r.raw}`);
  }

  // 货主详情把 picked_up 提醒标为已看
  const seenPickedA = await call(app, 'GET', `/api/pickup-cards/${card1}`, owner.key);
  assert.equal(seenPickedA.status, 200, seenPickedA.raw);
  assert.ok(seenPickedA.body.seen_reminder_ids.includes(rPickedId), seenPickedA.raw);
  assert.equal(seenPickedA.body.card.status, 'picked_up');
  assert.equal(seenPickedA.body.card.owner_check_required, true);

  // 货主旧版本确认 → 409 最新；正确版本确认 → closed/owner_confirmed
  const staleConfirm = await action(owner.key, card1, 'confirm', 2);
  assert.equal(staleConfirm.status, 409, staleConfirm.raw);
  assert.equal(staleConfirm.body.error, 'version_conflict');
  assert.equal(staleConfirm.body.card.status, 'picked_up');
  assert.equal(staleConfirm.body.card.version, 3);
  assertNoLeak(staleConfirm.raw, '货主旧版本确认');

  const confirmed = await action(owner.key, card1, 'confirm', 3);
  assert.equal(confirmed.status, 200, confirmed.raw);
  assertNoLeak(confirmed.raw, '货主确认取件');
  assert.equal(confirmed.body.card.status, 'closed');
  assert.equal(confirmed.body.card.close_reason, 'owner_confirmed');
  assert.equal(confirmed.body.card.version, 4);
  assert.ok(confirmed.body.card.closed_at);
  assert.equal(confirmed.body.card.owner_check_required, false);
  assert.equal(confirmed.body.card.reminders.every((r: Json) => r.pending === false), true);
  assert.equal(pendingReminderCount(card1), 0, '关单后不应有未看未取消提醒');
  assert.equal(reminderCount(card1, 'open'), 1);
  assert.equal(reminderCount(card1, 'accepted'), 1);
  assert.equal(reminderCount(card1, 'picked_up'), 1);

  // 终止后：催办/反馈/撤回/自取/关闭均 409 invalid_transition，无新提醒、状态不回退
  for (const verb of ['urge', 'withdraw', 'self-pickup', 'confirm', 'close']) {
    const r = await action(owner.key, card1, verb, 4);
    assert.equal(r.status, 409, `closed ${verb} 应 409: ${r.raw}`);
    assert.equal(r.body.error, 'invalid_transition');
    assert.equal(r.body.card.status, 'closed');
    assert.equal(r.body.card.version, 4);
  }
  const lateFeedback = await action(helperB.key, card1, 'feedback', 4);
  assert.equal(lateFeedback.status, 409, lateFeedback.raw);
  assert.equal(lateFeedback.body.error, 'invalid_transition');
  const lateAccept = await action(helperC.key, card1, 'accept', 4);
  assert.equal(lateAccept.status, 409, lateAccept.raw);
  assert.equal(lateAccept.body.card.status, 'closed');
  assert.equal(reminderCount(card1), 3);
  assert.equal(pendingReminderCount(card1), 0);
  // 终止后：曾接手人仍可读到 owner_confirmed 终态（无 owner_context），普通成员不可见
  const bDetailClosed = await call(app, 'GET', `/api/pickup-cards/${card1}`, helperB.key);
  assert.equal(bDetailClosed.status, 200, bDetailClosed.raw);
  assert.equal(bDetailClosed.body.card.status, 'closed');
  assert.equal(bDetailClosed.body.card.close_reason, 'owner_confirmed');
  assert.equal(bDetailClosed.body.card.version, 4);
  assert.equal(bDetailClosed.body.card.owner_context, undefined);
  assert.equal(bDetailClosed.body.card.package_id, undefined);
  assertNoLeak(bDetailClosed.raw, '接手人查看确认终态');
  assert.equal((await call(app, 'GET', `/api/pickup-cards/${card1}`, helperC.key)).status, 403);
});

// ===========================================================================
// 3) 改为自取 / 显式关闭
// ===========================================================================
test('货主改自取（open 与 accepted）和显式 close；终止使提醒失效、接手失效', async () => {
  // --- open → self-pickup ---
  let created = await createCard(owner.key, {
    package_id: pkgMain,
    title: '取快递',
    note: '放门口',
    pickup_by: future(24),
  });
  assert.equal(created.status, 201, created.raw);
  let cardId = String(created.body.card.id);
  assert.equal((await action(owner.key, cardId, 'urge', 1)).status, 200);
  const selfOpen = await action(owner.key, cardId, 'self-pickup', 1);
  assert.equal(selfOpen.status, 200, selfOpen.raw);
  assert.equal(selfOpen.body.card.status, 'closed');
  assert.equal(selfOpen.body.card.close_reason, 'self_pickup');
  assert.equal(selfOpen.body.card.version, 2);
  assert.ok(selfOpen.body.card.closed_at);
  assert.equal(pendingReminderCount(cardId), 0);
  const lateAcceptOpen = await action(helperB.key, cardId, 'accept', 2);
  assert.equal(lateAcceptOpen.status, 409, lateAcceptOpen.raw);
  assert.equal(lateAcceptOpen.body.card.status, 'closed');
  assert.equal((await action(owner.key, cardId, 'urge', 2)).status, 409);
  assert.equal((await call(app, 'GET', `/api/pickup-cards/${cardId}`, helperB.key)).status, 403);

  // --- accepted → self-pickup ---
  created = await createCard(owner.key, {
    package_id: pkgMain,
    title: '取快递',
    pickup_by: future(24),
  });
  assert.equal(created.status, 201, created.raw);
  cardId = String(created.body.card.id);
  assert.equal((await action(helperB.key, cardId, 'accept', 1)).status, 200);
  const urgeAcc = await action(owner.key, cardId, 'urge', 2);
  assert.equal(urgeAcc.status, 200, urgeAcc.raw);
  const selfAcc = await action(owner.key, cardId, 'self-pickup', 2);
  assert.equal(selfAcc.status, 200, selfAcc.raw);
  assert.equal(selfAcc.body.card.status, 'closed');
  assert.equal(selfAcc.body.card.close_reason, 'self_pickup');
  assert.equal(selfAcc.body.card.version, 3);
  assert.equal(pendingReminderCount(cardId), 0);
  const lateFeedback = await action(helperB.key, cardId, 'feedback', 3);
  assert.equal(lateFeedback.status, 409, lateFeedback.raw);
  assert.equal(lateFeedback.body.card.status, 'closed');
  const bFinalSelf = await call(app, 'GET', `/api/pickup-cards/${cardId}`, helperB.key);
  assert.equal(bFinalSelf.status, 200, bFinalSelf.raw);
  assert.equal(bFinalSelf.body.card.status, 'closed');
  assert.equal(bFinalSelf.body.card.close_reason, 'self_pickup');
  assert.equal(bFinalSelf.body.card.version, 3);
  assert.equal(bFinalSelf.body.card.owner_context, undefined);

  // --- accepted → owner close ---
  created = await createCard(owner.key, {
    package_id: pkgMain,
    title: '取快递',
    pickup_by: future(24),
  });
  assert.equal(created.status, 201, created.raw);
  cardId = String(created.body.card.id);
  assert.equal((await action(helperB.key, cardId, 'accept', 1)).status, 200);
  assert.equal((await action(owner.key, cardId, 'urge', 2)).status, 200);
  const closed = await action(owner.key, cardId, 'close', 2);
  assert.equal(closed.status, 200, closed.raw);
  assert.equal(closed.body.card.status, 'closed');
  assert.equal(closed.body.card.close_reason, 'owner_closed');
  assert.equal(closed.body.card.version, 3);
  assert.equal(pendingReminderCount(cardId), 0);
  const fbClosed = await action(helperB.key, cardId, 'feedback', 3);
  assert.equal(fbClosed.status, 409, fbClosed.raw);
  assert.equal(fbClosed.body.card.status, 'closed');
  const closeAgain = await action(owner.key, cardId, 'close', 3);
  assert.equal(closeAgain.status, 409, closeAgain.raw);
  assert.equal(closeAgain.body.error, 'invalid_transition');
});

// ===========================================================================
// 4) 物流签收关单：单调、旧状态绝不重开；签收后反馈直接关单；惰性对账
// ===========================================================================
test('delivered 关单单调不回退；旧物流状态不重开；picked_up 也可由签收关单', async () => {
  const pkgLog = insertPackage(owner.id, {
    title: '取件码A1-2345 快递',
    tracking_no: 'ZT9876543210123',
    status: 'pickup',
    notes: '保密备注',
    pickup_code: '取件码A1-2345',
    pickup_station: '菜鸟驿站 西门',
  });
  const created = await createCard(owner.key, {
    package_id: pkgLog,
    title: '帮取快递',
    station: '菜鸟驿站 西门',
    note: '放门口',
    pickup_by: future(24),
  });
  assert.equal(created.status, 201, created.raw);
  assertNoLeak(created.raw, '物流测试创建卡');
  const cardId = String(created.body.card.id);
  let ver = 1;

  // 物流 in_transit/pickup 只更新 logistics_state，不关单、不推进版本
  let sync = pickupLib.syncPickupCardsFromLogistics(db, {
    ownerId: owner.id,
    packageId: pkgLog,
    status: 'pickup',
  });
  assert.equal(sync.matched, 1);
  assert.deepEqual(sync.closed_card_ids, []);
  let row = db.prepare('SELECT * FROM pickup_cards WHERE id = ?').get(cardId) as Json;
  assert.equal(row.status, 'open');
  assert.equal(row.version, 1);
  assert.equal(row.logistics_state, 'pickup');

  const acc = await action(helperB.key, cardId, 'accept', 1);
  assert.equal(acc.status, 200, acc.raw);
  ver = 2;
  assert.equal((await action(owner.key, cardId, 'urge', ver)).status, 200);

  // 物流签收 → delivered 关单
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('delivered', pkgLog);
  sync = pickupLib.syncPickupCardsFromLogistics(db, {
    ownerId: owner.id,
    packageId: pkgLog,
    status: 'delivered',
  });
  assert.equal(sync.matched, 1);
  assert.deepEqual(sync.closed_card_ids, [cardId]);
  let detail = await call(app, 'GET', `/api/pickup-cards/${cardId}`, owner.key);
  assert.equal(detail.status, 200, detail.raw);
  assert.equal(detail.body.card.status, 'closed');
  assert.equal(detail.body.card.close_reason, 'logistics_delivered');
  assert.equal(detail.body.card.version, ver + 1);
  assert.equal(detail.body.card.owner_check_required, false);
  assert.ok(detail.body.card.closed_at);
  assert.equal(pendingReminderCount(cardId), 0, '签收关单后原催办提醒应失效');
  const terminal = db.prepare('SELECT * FROM pickup_cards WHERE id = ?').get(cardId) as Json;
  assert.equal(terminal.version, ver + 1);

  // 迟到的旧物流状态 + 重复 delivered：终态完全不变，不重开、不重复关单
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('in_transit', pkgLog);
  for (const status of ['in_transit', 'pickup', 'delivered'] as const) {
    const again = pickupLib.syncPickupCardsFromLogistics(db, {
      ownerId: owner.id,
      packageId: pkgLog,
      status,
    });
    if (status === 'delivered') assert.deepEqual(again.closed_card_ids, []);
    detail = await call(app, 'GET', `/api/pickup-cards/${cardId}`, owner.key);
    assert.equal(detail.status, 200, detail.raw);
    assert.equal(detail.body.card.status, 'closed', `迟到的 ${status} 不得重开`);
    assert.equal(detail.body.card.close_reason, 'logistics_delivered');
    assert.equal(detail.body.card.version, terminal.version);
    assert.equal(detail.body.card.closed_at, terminal.closed_at);
  }
  row = db.prepare('SELECT * FROM pickup_cards WHERE id = ?').get(cardId) as Json;
  assert.equal(row.updated_at, terminal.updated_at, '终态行不应被旧物流状态触碰');
  assert.equal(row.status, 'closed');

  // 终态后：普通家庭不再可见，历史接手人只读到终态；不能反馈/接手/催办，包裹已签收不能再建卡
  const bFinalLog = await call(app, 'GET', `/api/pickup-cards/${cardId}`, helperB.key);
  assert.equal(bFinalLog.status, 200, bFinalLog.raw);
  assert.equal(bFinalLog.body.card.status, 'closed');
  assert.equal(bFinalLog.body.card.close_reason, 'logistics_delivered');
  assert.equal(bFinalLog.body.card.version, terminal.version);
  assert.equal(bFinalLog.body.card.owner_context, undefined);
  assert.equal(bFinalLog.body.card.package_id, undefined);
  assertNoLeak(bFinalLog.raw, '接手人查看物流关单终态');
  assert.equal((await call(app, 'GET', `/api/pickup-cards/${cardId}`, helperC.key)).status, 403);
  assert.equal((await action(helperB.key, cardId, 'feedback', terminal.version)).status, 409);
  assert.equal((await action(owner.key, cardId, 'urge', terminal.version)).status, 409);
  assert.equal((await action(helperC.key, cardId, 'accept', terminal.version)).status, 409);
  // 真实物流恢复到“已签收”后，该包裹不能再次发起代取
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('delivered', pkgLog);
  const delCreate = await createCard(owner.key, { package_id: pkgLog, pickup_by: future(24) });
  assert.equal(delCreate.status, 409, delCreate.raw);
  assert.equal(delCreate.body.error, 'package_delivered');
  const delPreview = await call(app, 'POST', '/api/pickup-cards/preview', owner.key, { package_id: pkgLog });
  assert.equal(delPreview.status, 200, delPreview.raw);
  assert.equal(delPreview.body.package_status, 'delivered');
  assert.equal(delPreview.body.can_create, false);
  assertNoLeak(delPreview.raw, '已签收包裹预览');

  // --- picked_up 后物流签收关单 ---
  const pkgPicked = insertPackage(owner.id, { status: 'pickup', title: '普通包裹' });
  const cr2 = await createCard(owner.key, { package_id: pkgPicked, pickup_by: future(24) });
  assert.equal(cr2.status, 201, cr2.raw);
  const card2 = String(cr2.body.card.id);
  assert.equal((await action(helperB.key, card2, 'accept', 1)).status, 200);
  const fb = await action(helperB.key, card2, 'feedback', 2);
  assert.equal(fb.status, 200, fb.raw);
  assert.equal(fb.body.card.status, 'picked_up');
  assert.equal(fb.body.card.version, 3);
  assert.equal(fb.body.card.owner_check_required, undefined);
  assert.equal(fb.body.reminder.stage, 'picked_up');
  const ownerPicked2 = await call(app, 'GET', `/api/pickup-cards/${card2}`, owner.key);
  assert.equal(ownerPicked2.status, 200, ownerPicked2.raw);
  assert.equal(ownerPicked2.body.card.status, 'picked_up');
  assert.equal(ownerPicked2.body.card.owner_check_required, true);
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('delivered', pkgPicked);
  const sync2 = pickupLib.syncPickupCardsFromLogistics(db, {
    ownerId: owner.id,
    packageId: pkgPicked,
    status: 'delivered',
  });
  assert.deepEqual(sync2.closed_card_ids, [card2]);
  const det2 = await call(app, 'GET', `/api/pickup-cards/${card2}`, owner.key);
  assert.equal(det2.body.card.status, 'closed');
  assert.equal(det2.body.card.close_reason, 'logistics_delivered');
  assert.equal(det2.body.card.version, 4);
  assert.equal(det2.body.card.owner_check_required, false);
  assert.equal(pendingReminderCount(card2), 0);
  // 旧状态不能重开 picked_up
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('pickup', pkgPicked);
  pickupLib.syncPickupCardsFromLogistics(db, { ownerId: owner.id, packageId: pkgPicked, status: 'pickup' });
  const det2b = await call(app, 'GET', `/api/pickup-cards/${card2}`, owner.key);
  assert.equal(det2b.body.card.status, 'closed');
  assert.equal(det2b.body.card.version, 4);

  // --- 反馈前包裹已签收：写前对账先关单；反馈拿到 409 + 最新关单结果，无待办提醒 ---
  const pkgFb = insertPackage(owner.id, { status: 'pickup', title: '普通包裹' });
  const cr3 = await createCard(owner.key, { package_id: pkgFb, pickup_by: future(24) });
  assert.equal(cr3.status, 201, cr3.raw);
  const card3 = String(cr3.body.card.id);
  assert.equal((await action(helperB.key, card3, 'accept', 1)).status, 200);
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('delivered', pkgFb);
  const fbDelivered = await action(helperB.key, card3, 'feedback', 2);
  assert.equal(fbDelivered.status, 409, fbDelivered.raw);
  assert.equal(fbDelivered.body.error, 'version_conflict');
  assert.equal(fbDelivered.body.card.status, 'closed');
  assert.equal(fbDelivered.body.card.close_reason, 'logistics_delivered');
  assert.equal(fbDelivered.body.card.version, 3);
  assert.equal(fbDelivered.body.reminder, undefined, '已签收关单不产生货主核对提醒');
  assert.equal(reminderCount(card3), 0);

  // --- 惰性对账：不经 sync，直接 packages.status=delivered，下一个详情即关闭 ---
  const pkgLazy = insertPackage(owner.id, { status: 'pickup', title: '普通包裹' });
  const cr4 = await createCard(owner.key, { package_id: pkgLazy, pickup_by: future(24) });
  assert.equal(cr4.status, 201, cr4.raw);
  const card4 = String(cr4.body.card.id);
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('delivered', pkgLazy);
  const lazyDetail = await call(app, 'GET', `/api/pickup-cards/${card4}`, owner.key);
  assert.equal(lazyDetail.status, 200, lazyDetail.raw);
  assert.equal(lazyDetail.body.card.status, 'closed');
  assert.equal(lazyDetail.body.card.close_reason, 'logistics_delivered');
  assert.equal(lazyDetail.body.card.version, 2);
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('pickup', pkgLazy);
  const lazyDetail2 = await call(app, 'GET', `/api/pickup-cards/${card4}`, owner.key);
  assert.equal(lazyDetail2.body.card.status, 'closed');
  assert.equal(lazyDetail2.body.card.version, 2);
});

// ===========================================================================
// 5) 过期、zod 校验、未知卡、清洗函数单测与可选家庭消息关联
// ===========================================================================
test('过期自动终态；校验错误、未知卡、清洗函数单测与家庭消息关联', async () => {
  // --- 过期 ---
  const pkgExp = insertPackage(owner.id, { status: 'pickup', title: '普通包裹' });
  const expCreate = await createCard(owner.key, {
    package_id: pkgExp,
    pickup_by: past(10),
  });
  assert.equal(expCreate.status, 201, expCreate.raw);
  const expiredCard = String(expCreate.body.card.id);
  assert.equal(expCreate.body.card.status, 'open');
  // 下一读触发 reconcile → expired
  const expDetail = await call(app, 'GET', `/api/pickup-cards/${expiredCard}`, owner.key);
  assert.equal(expDetail.status, 200, expDetail.raw);
  assert.equal(expDetail.body.card.status, 'expired');
  assert.equal(expDetail.body.card.version, 2);
  assert.ok(expDetail.body.card.expired_at);
  assert.equal(expDetail.body.card.close_reason, 'expired');
  // 过期后非参与者不可见，动作 409 invalid_transition
  assert.equal((await call(app, 'GET', `/api/pickup-cards/${expiredCard}`, helperB.key)).status, 403);
  for (const verb of ['accept']) {
    const r = await action(helperB.key, expiredCard, verb, 2);
    assert.equal(r.status, 409, `expired ${verb} 应 409: ${r.raw}`);
    assert.equal(r.body.error, 'invalid_transition');
  }
  for (const verb of ['urge', 'withdraw', 'self-pickup', 'confirm', 'close']) {
    const r = await action(owner.key, expiredCard, verb, 2);
    assert.equal(r.status, 409, `expired ${verb} 应 409: ${r.raw}`);
    assert.equal(r.body.error, 'invalid_transition');
  }
  // 过期卡从未被接手：非接手人反馈属于角色拒绝
  assert.equal((await action(helperB.key, expiredCard, 'feedback', 2)).status, 403);
  // 过期后释放活动卡约束：同一包裹可重新发起
  const recreate = await createCard(owner.key, { package_id: pkgExp, pickup_by: future(48) });
  assert.equal(recreate.status, 201, recreate.raw);
  assert.equal(recreate.body.card.status, 'open');
  assert.notEqual(recreate.body.card.id, expiredCard);

  // --- zod / 鉴权 / 未知卡 ---
  const badPreviewMissing = await call(app, 'POST', '/api/pickup-cards/preview', owner.key, {});
  assert.equal(badPreviewMissing.status, 400, badPreviewMissing.raw);
  assert.equal(badPreviewMissing.body.error, 'invalid_body');
  const badPreviewExtra = await call(app, 'POST', '/api/pickup-cards/preview', owner.key, {
    package_id: pkgMain,
    pickup_code: 'A1-2345',
  });
  assert.equal(badPreviewExtra.status, 400, badPreviewExtra.raw);
  const badCreateNoDeadline = await createCard(owner.key, { package_id: pkgMain });
  assert.equal(badCreateNoDeadline.status, 400, badCreateNoDeadline.raw);
  const badDeadline = await createCard(owner.key, { package_id: pkgMain, pickup_by: '2026-13-40 25:61' });
  assert.equal(badDeadline.status, 400, badDeadline.raw);
  assert.equal(badDeadline.body.error, 'invalid_body');
  const badActionEmpty = await call(app, 'POST', `/api/pickup-cards/${expiredCard}/urge`, owner.key, {});
  assert.equal(badActionEmpty.status, 400, badActionEmpty.raw);
  const badActionString = await call(app, 'POST', `/api/pickup-cards/${expiredCard}/urge`, owner.key, {
    expected_version: '1',
  });
  assert.equal(badActionString.status, 400, badActionString.raw);
  const badActionExtra = await call(app, 'POST', `/api/pickup-cards/${expiredCard}/accept`, helperB.key, {
    expected_version: 2,
    assignee_id: helperB.id,
  });
  assert.equal(badActionExtra.status, 400, badActionExtra.raw);
  const badListRole = await call(app, 'GET', '/api/pickup-cards?role=everyone', owner.key);
  assert.equal(badListRole.status, 400, badListRole.raw);
  assert.equal(badListRole.body.error, 'invalid_query');
  const badListLimit = await call(app, 'GET', '/api/pickup-cards?limit=0', owner.key);
  assert.equal(badListLimit.status, 400, badListLimit.raw);
  const unknownDetail = await call(app, 'GET', '/api/pickup-cards/not-a-card', owner.key);
  assert.equal(unknownDetail.status, 404, unknownDetail.raw);
  const unknownAction = await action(owner.key, 'not-a-card', 'urge', 1);
  assert.equal(unknownAction.status, 404, unknownAction.raw);

  // 货主列表 role 过滤
  const ownerList = await call(app, 'GET', '/api/pickup-cards?role=owner&limit=200', owner.key);
  assert.equal(ownerList.status, 200, ownerList.raw);
  assert.ok(ownerList.body.cards.length >= 1);
  assert.equal(ownerList.body.cards.every((c: Json) => c.owner_id === owner.id), true);
  const bOwnerList = await call(app, 'GET', '/api/pickup-cards?role=owner', helperB.key);
  assert.equal(bOwnerList.body.cards.length, 0);

  // --- 清洗函数单测：题述所有前缀变体与长数字/手机号/完整单号 ---
  const prefixDirty = [
    '取件码 1234',
    '取件密码：884812',
    '取货号 8899',
    '取件码为：A1-2345',
    '凭码 776655',
    '取件码为: 553311',
    '取件码：553311',
    '提货码 123456',
    '验证码 654321',
    '运单号 ZT9876543210123',
    '取 件 码 123456',
    'pickup code 123456',
    'tracking no ZT9876543210123',
  ];
  for (const dirty of prefixDirty) {
    assert.equal(pickupLib.containsPickupSecret(dirty), true, `应识别凭证: ${dirty}`);
    const title = pickupLib.sanitizePickupTitle(dirty);
    assert.equal(title.value, '家人代取包裹', `${dirty} → ${JSON.stringify(title)}`);
    assert.equal(pickupLib.containsPickupSecret(title.value), false);
    const note = pickupLib.sanitizePickupNote(dirty);
    assert.equal(pickupLib.containsPickupSecret(note.value ?? ''), false, `${dirty} note → ${note.value}`);
    const station = pickupLib.sanitizePickupStation(dirty);
    assert.equal(station.value, null, `${dirty} station → ${station.value}`);
  }
  for (const dirty of [
    '电话 13812345678 麻烦带上来',
    '手机号13812345678',
    '+86 138 1234 5678',
    '快递单号 ZT9876543210123',
    '单号ZT9876543210123',
    '取件码 1234567890123456',
    '数字 1234567890123',
    '取货号 8899',
    '取件密码 884812',
    '凭码776655',
  ]) {
    const text = pickupLib.sanitizePickupText(dirty);
    assert.equal(/[0-9]{6,}/.test(text), false, `${dirty} 清洗后仍有长数字: ${text}`);
    assert.equal(text.includes('13812345678'), false, dirty);
    assert.equal(text.includes('ZT9876543210123'), false, dirty);
    assert.equal(pickupLib.containsPickupSecret(text), false, `${dirty} → ${text}`);
  }
  assert.equal(pickupLib.sanitizePickupTitle('快递到了，麻烦帮我拿一下 ZT9876543210123').value.includes('ZT9876543210123'), false);
  assert.equal(pickupLib.sanitizePickupNote('放门口，谢谢').value, '放门口,谢谢');
  assert.equal(pickupLib.sanitizePickupStation('菜鸟驿站 东门').value, '菜鸟驿站 东门');
  assert.equal(pickupLib.sanitizePickupStation('').value, null);
  assert.equal(pickupLib.normalizePickupDeadline('2030-01-01'), '2030-01-01T15:59:59.999Z');
  assert.equal(pickupLib.normalizePickupDeadline('2030-01-01 20:00'), '2030-01-01T12:00:00.000Z');
  assert.equal(pickupLib.normalizePickupDeadline('not-a-date-at-all'), null);
  assert.equal(pickupLib.normalizePickupDeadline('2026-02-30'), null);
  assert.equal(pickupLib.normalizePickupDeadline('2030-01-01T00:00:00+08:00'), '2029-12-31T16:00:00.000Z');

  // --- 可选家庭消息关联：只允许本人消息；只存安全外键 ---
  const msgId = randomUUID();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO family_messages (id, owner_id, author_name, content, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?)`,
  ).run(msgId, owner.id, owner.name, '快递到了，谁方便帮我拿一下', ts, ts);
  const pkgMsg = insertPackage(owner.id, { status: 'pickup', title: '普通包裹' });
  const msgCard = await createCard(owner.key, {
    package_id: pkgMsg,
    pickup_by: future(24),
    family_message_id: msgId,
  });
  assert.equal(msgCard.status, 201, msgCard.raw);
  assert.equal(msgCard.body.card.family_message_id, msgId);
  const msgCardId = String(msgCard.body.card.id);
  // 家庭视图仅能拿到安全外键/卡号，不能拿到包裹或消息正文
  const msgDetailB = await call(app, 'GET', `/api/pickup-cards/${msgCardId}`, helperB.key);
  assert.equal(msgDetailB.status, 200, msgDetailB.raw);
  assert.equal(msgDetailB.body.card.family_message_id, msgId);
  assert.equal(msgDetailB.raw.includes('谁方便帮我拿一下'), false, '卡片不得复制消息正文');
  assert.equal(msgDetailB.body.card.package_id, undefined);

  // 他人消息不能关联
  const bPkg = insertPackage(helperB.id, { status: 'pickup', title: '乙的包裹' });
  const wrongMsg = await createCard(helperB.key, {
    package_id: bPkg,
    pickup_by: future(24),
    family_message_id: msgId,
  });
  assert.equal(wrongMsg.status, 403, wrongMsg.raw);
  assert.equal(wrongMsg.body.error, 'forbidden');
  const missingMsg = await createCard(helperB.key, {
    package_id: bPkg,
    pickup_by: future(24),
    family_message_id: 'not-a-message',
  });
  assert.equal(missingMsg.status, 404, missingMsg.raw);
  // 软删除消息也不能关联
  db.prepare('UPDATE family_messages SET deleted_at = ? WHERE id = ?').run(ts, msgId);
  const pkgMsg2 = insertPackage(owner.id, { status: 'pickup', title: '普通包裹' });
  const deletedMsg = await createCard(owner.key, {
    package_id: pkgMsg2,
    pickup_by: future(24),
    family_message_id: msgId,
  });
  assert.equal(deletedMsg.status, 404, deletedMsg.raw);
  // 关联失败不得留下活动卡
  const activeForPkg2 = db
    .prepare("SELECT COUNT(*) AS n FROM pickup_cards WHERE package_id = ? AND status IN ('open','accepted','picked_up')")
    .get(pkgMsg2) as { n: number };
  assert.equal(activeForPkg2.n, 0);
});

// ===========================================================================
// 8) 家庭代取闭环：按包裹查活动卡 / 只发引用与脱敏摘要 / 幂等重发 / 签收后不重开
// ===========================================================================
test('active 查询：有卡直达，无卡为 null；仅货主可查自己的包裹', async () => {
  const pkg = insertPackage(owner.id, {
    status: 'pickup',
    title: '普通包裹',
    tracking_no: 'ZT0000000000777',
    pickup_code: '884812',
    notes: '原始备注 13812345678',
    phone_tail: '8899',
    pickup_station: '菜鸟驿站 东门',
  });
  const before = await call(app, 'GET', `/api/pickup-cards/active?package_id=${pkg}`, owner.key);
  assert.equal(before.status, 200, before.raw);
  assert.equal(before.body.card, null);
  assert.equal(before.body.package_status, 'pickup');
  assertNoLeak(before.raw, 'active 无卡');

  // 缺参数 / 未知包裹 / 他人包裹
  assert.equal((await call(app, 'GET', '/api/pickup-cards/active', owner.key)).status, 400);
  assert.equal((await call(app, 'GET', '/api/pickup-cards/active?package_id=nope', owner.key)).status, 404);
  const notMine = await call(app, 'GET', `/api/pickup-cards/active?package_id=${pkg}`, helperB.key);
  assert.equal(notMine.status, 404, '家人不能借 active 查货主包裹');
  assert.equal(notMine.body.card, undefined);

  const created = await createCard(owner.key, {
    package_id: pkg,
    pickup_by: future(24),
    title: '降噪耳机',
    station: '菜鸟驿站 东门',
    note: '放门口',
  });
  assert.equal(created.status, 201, created.raw);
  const cardId = String(created.body.card.id);
  const after = await call(app, 'GET', `/api/pickup-cards/active?package_id=${pkg}`, owner.key);
  assert.equal(after.status, 200, after.raw);
  assert.equal(after.body.card.id, cardId);
  assert.equal(after.body.card.status, 'open');
  assertNoLeak(after.raw, 'active 有卡');

  // 重复发起同一包裹 → 409 active_card_exists + 原卡（不再新建）
  const again = await createCard(owner.key, { package_id: pkg, pickup_by: future(48) });
  assert.equal(again.status, 409, again.raw);
  assert.equal(again.body.error, 'active_card_exists');
  assert.equal(again.body.card.id, cardId, '重复发起必须返回原卡');
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM pickup_cards WHERE package_id = ?').get(pkg) as { n: number }).n, 1);

  // 签收关单后 active 为 null，且同一个包裹不能再新建代取卡
  const delivered = pickupLib.syncPickupCardsFromLogistics(db, {
    ownerId: owner.id,
    packageId: pkg,
    status: 'delivered',
  });
  assert.deepEqual(delivered.closed_card_ids, [cardId]);
  db.prepare('UPDATE packages SET status = ? WHERE id = ?').run('delivered', pkg);
  const afterDelivered = await call(app, 'GET', `/api/pickup-cards/active?package_id=${pkg}`, owner.key);
  assert.equal(afterDelivered.status, 200, afterDelivered.raw);
  assert.equal(afterDelivered.body.card, null);
  const reCreate = await createCard(owner.key, { package_id: pkg, pickup_by: future(24) });
  assert.equal(reCreate.status, 409, reCreate.raw);
  assert.equal(reCreate.body.error, 'package_delivered');
});

test('发到家庭群：只发卡片引用与脱敏摘要；幂等重发同一引用；状态回写原消息', async () => {
  const bus = await import('../src/lib/event-bus.js');
  const res = await import('../src/lib/resources.js');
  const pkg = insertPackage(owner.id, {
    status: 'pickup',
    title: '普通包裹',
    tracking_no: 'ZT9876543210123',
    pickup_code: '884812',
    notes: '原始备注：保密备注 13812345678',
    phone_tail: '8899',
    pickup_station: '菜鸟驿站 东门',
  });
  const created = await createCard(owner.key, {
    package_id: pkg,
    pickup_by: future(24),
    title: '降噪耳机',
    station: '菜鸟驿站 东门',
    note: '放门口',
  });
  assert.equal(created.status, 201, created.raw);
  const cardId = String(created.body.card.id);
  const versionBeforeShare = created.body.card.version;

  // 非货主不能分享
  const forbidden = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, helperB.key, {});
  assert.equal(forbidden.status, 403, forbidden.raw);
  assert.equal(forbidden.body.error, 'forbidden');
  // 带任意字段被拒（摘要不能由客户端注入）
  const injected = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {
    content: '取件码 884812',
  });
  assert.equal(injected.status, 400, injected.raw);
  assert.equal(injected.body.error, 'invalid_body');
  // 未知卡
  const unknown = await call(app, 'POST', '/api/pickup-cards/nope/share', owner.key, {});
  assert.equal(unknown.status, 404, unknown.raw);

  const events: Array<Record<string, any>> = [];
  const off = bus.onEvent((e) => {
    if (e.type === 'family_message') events.push(e as unknown as Record<string, any>);
  });
  try {
    const first = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {});
    assert.equal(first.status, 201, first.raw);
    assert.equal(first.body.created, true);
    assert.equal(first.body.card.id, cardId);
    assert.equal(first.body.card.version, versionBeforeShare, '分享不得推进卡片版本');
    const msg = first.body.message;
    assert.equal(msg.linked_entity_type, 'pickup_card');
    assert.equal(msg.linked_entity_id, cardId);
    assert.equal(msg.linked_status, 'open');
    assert.equal(msg.owner_id, owner.id);
    assert.equal(msg.content.includes('菜鸟驿站'), true);
    assert.equal(msg.content.includes('留言：放门口'), true);
    assert.equal(msg.content.includes('取件码'), false);
    assert.equal(msg.content.includes('原始待办'), false);
    assert.equal(msg.content.includes(pkg), false, '家庭群消息不得带包裹 ID');
    // 货主视图允许带本人的 owner_context（包裹关联只给货主），家人视图没有
    const familyView = await call(app, 'GET', `/api/pickup-cards/${cardId}`, helperB.key);
    assert.equal(familyView.status, 200, familyView.raw);
    assert.equal(familyView.body.card.owner_context, undefined);
    assert.equal(familyView.raw.includes(pkg), false, '家人视图不得出现包裹 ID');
    assertNoLeak(first.raw, '分享响应');

    // 落库：仅引用 + 摘要；卡片回填 family_message_id，消息不写入卡片其余字段
    const row = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(msg.id) as Record<string, any>;
    assert.equal(row.linked_entity_type, 'pickup_card');
    assert.equal(row.linked_entity_id, cardId);
    assert.equal(row.content, msg.content);
    assertNoLeak(JSON.stringify(row), '家庭消息行');
    assert.equal(
      (db.prepare('SELECT family_message_id FROM pickup_cards WHERE id = ?').get(cardId) as { family_message_id: string }).family_message_id,
      msg.id,
    );

    // 幂等：再次分享返回同一条消息，不新建
    const second = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {});
    assert.equal(second.status, 200, second.raw);
    assert.equal(second.body.created, false);
    assert.equal(second.body.message.id, msg.id);
    assert.equal(second.body.message.change_seq, msg.change_seq, '幂等重发不应触发变更事件');
    const linkedCount = db
      .prepare("SELECT COUNT(*) AS n FROM family_messages WHERE linked_entity_type = 'pickup_card' AND linked_entity_id = ?")
      .get(cardId) as { n: number };
    assert.equal(linkedCount.n, 1);

    // 家人接手 → 原消息只推 linked_update（不带正文），linked_status 实时变 accepted
    events.length = 0;
    const accepted = await action(helperB.key, cardId, 'accept', 1);
    assert.equal(accepted.status, 200, accepted.raw);
    const afterAccept = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(msg.id) as Record<string, any>;
    assert.ok(Number(afterAccept.change_seq) > Number(row.change_seq), '状态变化应推进消息 change_seq');
    assert.equal(afterAccept.content, msg.content, '状态变化不得改写消息正文');
    const acceptedEvt = events.find((e) => e.payload?.action === 'linked_update' && e.payload?.linked_entity_id === cardId);
    assert.ok(acceptedEvt, '接手后应推送 linked_update 给原消息');
    assert.equal(acceptedEvt.resourceId, msg.id);
    assert.equal(acceptedEvt.payload.linked_status, 'accepted');
    assert.equal('content' in acceptedEvt.payload, false, 'linked_update 不得带正文');
    assert.equal((res.decorateFamilyMessageRow(db, afterAccept, helperB) as Record<string, any>).linked_status, 'accepted');
    assert.equal(res.resolveLinkedStatus(db, 'pickup_card', cardId), 'accepted');
    // 接手后再分享：仍是同一条引用（不新发），created=false
    const afterAcceptedShare = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {});
    assert.equal(afterAcceptedShare.status, 200, afterAcceptedShare.raw);
    assert.equal(afterAcceptedShare.body.created, false);
    assert.equal(afterAcceptedShare.body.message.id, msg.id);

    // 货主撤回 → 原消息 linked_status withdrawn；已结束的卡不能再发群
    events.length = 0;
    const withdrawn = await action(owner.key, cardId, 'withdraw', 2);
    assert.equal(withdrawn.status, 200, withdrawn.raw);
    const afterWithdraw = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(msg.id) as Record<string, any>;
    assert.equal((res.decorateFamilyMessageRow(db, afterWithdraw, helperB) as Record<string, any>).linked_status, 'withdrawn');
    const withdrawEvt = events.find((e) => e.payload?.action === 'linked_update' && e.payload?.linked_status === 'withdrawn');
    assert.ok(withdrawEvt, '撤回后应推送 linked_update(withdrawn)');
    assert.equal('content' in withdrawEvt.payload, false);
    const shareClosed = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {});
    assert.equal(shareClosed.status, 409, shareClosed.raw);
    assert.equal(shareClosed.body.error, 'invalid_transition');
    assert.equal(shareClosed.body.card.status, 'withdrawn');
    assertNoLeak(shareClosed.raw, '已结束卡片分享');
  } finally {
    off();
  }
});

test('旧流程附带 family_message_id 创建：消息只变成卡片引用（不改正文），并推 linked_update', async () => {
  const bus = await import('../src/lib/event-bus.js');
  const events: Array<Record<string, any>> = [];
  const off = bus.onEvent((e) => {
    if (e.type === 'family_message') events.push(e as unknown as Record<string, any>);
  });
  try {
    const ts = new Date().toISOString();
    const msgId = randomUUID();
    const legacyText = '谁能帮拿一下 取件码 884812';
    db.prepare(
      `INSERT INTO family_messages (id, owner_id, author_name, content, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
    ).run(msgId, owner.id, owner.name, legacyText, ts, ts);
    const pkg = insertPackage(owner.id, { status: 'pickup', title: '普通包裹', pickup_code: '884812' });
    const created = await createCard(owner.key, {
      package_id: pkg,
      pickup_by: future(24),
      family_message_id: msgId,
      title: '降噪耳机',
    });
    assert.equal(created.status, 201, created.raw);
    const cardId = String(created.body.card.id);
    const row = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(msgId) as Record<string, any>;
    assert.equal(row.linked_entity_type, 'pickup_card');
    assert.equal(row.linked_entity_id, cardId);
    assert.equal(row.content, legacyText, '旧消息正文不得被改写');
    assert.equal(
      (db.prepare('SELECT family_message_id FROM pickup_cards WHERE id = ?').get(cardId) as { family_message_id: string }).family_message_id,
      msgId,
    );
    const linkedEvt = events.find((e) => e.payload?.action === 'linked_update' && e.payload?.linked_entity_id === cardId);
    assert.ok(linkedEvt, '应推送 linked_update 事件');
    assert.equal(linkedEvt.payload.linked_entity_type, 'pickup_card');
    assert.equal(linkedEvt.payload.linked_status, 'open');
    assert.equal('content' in linkedEvt.payload, false);

    // 卡片创建后客户端调用 share：原样返回同一条已有关联消息，不新发第二条
    const shared = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {});
    assert.equal(shared.status, 200, shared.raw);
    assert.equal(shared.body.created, false);
    assert.equal(shared.body.message.id, msgId);
    assert.equal(
      (db.prepare("SELECT COUNT(*) AS n FROM family_messages WHERE linked_entity_type = 'pickup_card' AND linked_entity_id = ?").get(cardId) as { n: number }).n,
      1,
    );
  } finally {
    off();
  }
});

test('快递签收联动代取卡与待办：签收后停提醒；乱序旧 pickup 不重开待办/卡片', async () => {
  const todoLib = await import('../src/lib/package-todo.js');
  const res = await import('../src/lib/resources.js');
  const trackingNo = 'SF0000000001234';
  const pkg = insertPackage(owner.id, {
    status: 'pickup',
    title: '降噪耳机',
    tracking_no: trackingNo,
    pickup_code: '884812',
    pickup_station: '菜鸟驿站 东门',
    notes: '原始备注',
  });
  const base = {
    ownerId: owner.id,
    packageId: pkg,
    trackingNo,
    packageTitle: '降噪耳机',
    carrier: '顺丰速运',
    pickupStation: '菜鸟驿站 东门',
    pickupCode: '884812',
    todayYmd: '2026-12-27',
  };
  const t1 = todoLib.syncPackagePickupTodo(db, { ...base, status: 'pickup', nowIso: '2026-12-27T02:00:00.000Z' });
  assert.equal(t1.action, 'created');
  const t2 = todoLib.syncPackagePickupTodo(db, { ...base, status: 'pickup', nowIso: '2026-12-27T02:10:00.000Z' });
  assert.equal(t2.action, 'none', '重复查单不重复建待办');

  const created = await createCard(owner.key, {
    package_id: pkg,
    pickup_by: future(24),
    title: '降噪耳机',
    station: '菜鸟驿站 东门',
    note: '放门口',
  });
  assert.equal(created.status, 201, created.raw);
  const cardId = String(created.body.card.id);
  const shared = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {});
  assert.equal(shared.status, 201, shared.raw);
  const msgId = String(shared.body.message.id);

  // 签收（物流 delivered）：待办自动完成 + 代取卡关闭 + 提醒停止 + 原消息引用实时 closed
  const t3 = todoLib.syncPackagePickupTodo(db, { ...base, status: 'delivered', nowIso: '2026-12-27T05:00:00.000Z' });
  assert.equal(t3.action, 'completed');
  const cardRow = db.prepare('SELECT status, close_reason, closed_at FROM pickup_cards WHERE id = ?').get(cardId) as {
    status: string;
    close_reason: string;
    closed_at: string | null;
  };
  assert.equal(cardRow.status, 'closed');
  assert.equal(cardRow.close_reason, 'logistics_delivered');
  assert.ok(cardRow.closed_at);
  assert.equal(pendingReminderCount(cardId), 0, '签收后不应有未看/未取消的提醒');
  assert.equal(
    (db.prepare('SELECT COUNT(*) AS n FROM pickup_card_reminders WHERE card_id = ? AND cancelled_at IS NULL').get(cardId) as { n: number }).n,
    0,
    '签收后相关提醒必须全部取消',
  );
  const msgRow = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(msgId) as Record<string, any>;
  assert.equal(res.resolveLinkedStatus(db, 'pickup_card', cardId), 'closed');
  assert.equal((res.decorateFamilyMessageRow(db, msgRow, helperB) as Record<string, any>).linked_status, 'closed');
  const shareClosed = await call(app, 'POST', `/api/pickup-cards/${cardId}/share`, owner.key, {});
  assert.equal(shareClosed.status, 409, shareClosed.raw);
  assert.equal(shareClosed.body.error, 'invalid_transition');

  // 乱序旧状态：签收后又来一次旧 pickup，不重开待办、不重开卡、不新建提醒
  const t4 = todoLib.syncPackagePickupTodo(db, { ...base, status: 'pickup', nowIso: '2026-12-27T04:00:00.000Z' });
  assert.equal(t4.action, 'none', '签收后乱序 pickup 不得重开待办');
  assert.equal((db.prepare('SELECT is_completed FROM todos WHERE id = ?').get(t1.todo_id) as { is_completed: number }).is_completed, 1);
  const sourceKey = todoLib.packagePickupSourceKey(owner.id, pkg, trackingNo);
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM todos WHERE source_key = ?').get(sourceKey) as { n: number }).n, 1);
  assert.equal((db.prepare('SELECT status FROM pickup_cards WHERE id = ?').get(cardId) as { status: string }).status, 'closed');
  assert.equal(pendingReminderCount(cardId), 0);

  // 待办被用户删除后，旧 pickup 也不能重建
  db.prepare('UPDATE todos SET deleted_at = ? WHERE id = ?').run('2026-12-27T06:00:00.000Z', t1.todo_id);
  const t5 = todoLib.syncPackagePickupTodo(db, { ...base, status: 'pickup', nowIso: '2026-12-27T07:00:00.000Z' });
  assert.equal(t5.action, 'none');
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM todos WHERE source_key = ?').get(sourceKey) as { n: number }).n, 1, '已删除的取件待办不得被重建');
});

// 收尾：清理临时数据库与连接
test('cleanup', async () => {
  await app.close();
  closeDb();
  rmSync(TEST_ROOT, { recursive: true, force: true });
});
