/**
 * E1 家庭共同空闲时段 服务端专项测试（v2.8.x family-availability）
 *
 * 覆盖：
 * 1) 两位成员周六下午空闲 → 找到候选；未受邀第三人的 availability 始终 unknown 且不参与交集；
 * 2) 冲突班次移除候选；班次名/备注/颜色/模板 id 等私有明细不出现在任何响应里；
 * 3) 选定 → 邀请 → 接受 → 班次变化后 needs_reconfirm → 取消时段 → 重新推荐 → 取消投票；
 * 4) 临时换班：cancel / swap(override) / 软删例外被忽略 / 他人的例外不影响本人；
 * 5) 跨天班次归属开始日；模板改到下一周后当前周六恢复空闲；操作不改动班次表。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-family-availability-test-'));
const ADMIN_KEY = 'lof_family_availability_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'bootstrap.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, hashKey } = await import('../src/auth/index.js');
const { registerFamilyAvailabilityRoutes } = await import('../src/routes/family-availability.js');

const DAY_MS = 24 * 60 * 60 * 1000;
const TZ_MS = 8 * 60 * 60 * 1000;

interface TestMember {
  id: string;
  name: string;
  key: string;
}

interface CallResult {
  status: number;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  body: any;
  text: string;
}

const cleanups: Array<() => Promise<void> | void> = [];
let seq = 0;
const memberKeys = new Map<string, string>();

test.afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop()!;
    try {
      await fn();
    } catch {
      /* ignore */
    }
  }
});

test.after(() => {
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  rmSync(TEST_ROOT, { recursive: true, force: true });
});

// eslint-disable-next-line @typescript-eslint/no-explicit-any
async function setupEnv(): Promise<{ db: any; app: any }> {
  closeDb();
  seq += 1;
  const dir = join(TEST_ROOT, `case-${seq}`);
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'test.db');
  const db = getDb();
  bootstrapAdmin();
  const app = await buildApp();
  if (!app.hasRoute({ method: 'GET', url: '/api/family-availability/polls' })) {
    registerFamilyAvailabilityRoutes(app);
  }
  await app.ready();
  cleanups.push(async () => {
    await app.close();
    closeDb();
  });
  return { db, app };
}

function createMember(db: any, name: string): TestMember {
  const id = randomUUID();
  const key = `lof_fav_${randomUUID().replace(/-/g, '')}${randomUUID().replace(/-/g, '').slice(0, 8)}`;
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO members (id, name, role, api_key_hash, joined_at, is_active, created_at, updated_at)
     VALUES (?, ?, 'member', ?, ?, 1, ?, ?)`,
  ).run(id, name, hashKey(key), now, now, now);
  memberKeys.set(id, key);
  return { id, name, key };
}

async function call(app: any, method: 'GET' | 'POST', url: string, key: string, payload?: unknown): Promise<CallResult> {
  const res = await app.inject({
    method,
    url,
    headers: { 'x-api-key': key },
    ...(payload === undefined ? {} : { payload }),
  });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = null;
  }
  return { status: res.statusCode, body, text: res.body };
}

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

function localDate(ms: number): string {
  const d = new Date(ms + TZ_MS);
  return `${d.getUTCFullYear()}-${pad2(d.getUTCMonth() + 1)}-${pad2(d.getUTCDate())}`;
}

/** 取至少 daysAhead 天之后（同本地时刻）的周六日期 YYYY-MM-DD。 */
function nextSaturday(daysAhead: number): string {
  const now = Date.now();
  for (let offset = daysAhead; offset <= daysAhead + 7; offset += 1) {
    const shiftedLocal = new Date(now + offset * DAY_MS + TZ_MS);
    if (shiftedLocal.getUTCDay() === 6) return localDate(now + offset * DAY_MS);
  }
  throw new Error('找不到未来的周六');
}

function addDaysLocal(ymd: string, delta: number): string {
  const [y, m, d] = ymd.split('-').map(Number);
  const t = new Date(Date.UTC(y!, m! - 1, d! + delta));
  return `${t.getUTCFullYear()}-${pad2(t.getUTCMonth() + 1)}-${pad2(t.getUTCDate())}`;
}

function insertShift(
  db: any,
  ownerId: string,
  date: string,
  startTime: string,
  endTime: string,
  extra: { name?: string; notes?: string; cycle?: number; crossDay?: number; color?: string; isActive?: number } = {},
): string {
  const id = randomUUID();
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO shift_templates
       (id, owner_id, name, start_time, end_time, cross_day, start_date, cycle_days, color, notes, is_active, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    id,
    ownerId,
    extra.name ?? 'SECRET_SHIFT_NAME_默认',
    startTime,
    endTime,
    extra.crossDay ?? 0,
    date,
    extra.cycle ?? 7,
    extra.color ?? '#12ab34',
    extra.notes ?? 'SECRET_NOTE_默认',
    extra.isActive ?? 1,
    now,
    now,
  );
  return id;
}

function insertException(
  db: any,
  ownerId: string,
  templateId: string,
  date: string,
  kind: 'swap' | 'cancel' | 'override',
  overrideStart: string | null = null,
  overrideEnd: string | null = null,
  extra: { deletedAt?: string | null; note?: string } = {},
): string {
  const id = randomUUID();
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO shift_exceptions
       (id, owner_id, template_id, date, kind, override_start, override_end, note, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    id,
    ownerId,
    templateId,
    date,
    kind,
    overrideStart,
    overrideEnd,
    extra.note ?? 'SECRET_EXCEPTION_NOTE_默认',
    now,
    now,
    extra.deletedAt ?? null,
  );
  return id;
}

async function createPoll(
  app: any,
  creator: TestMember,
  memberIds: string[],
  sat: string,
  opts: { duration?: number; earliest?: string; latest?: string; autoConsent?: boolean } = {},
): Promise<CallResult> {
  const created = await call(app, 'POST', '/api/family-availability/polls', creator.key, {
    title: '周末家庭时间',
    member_ids: memberIds,
    date_from: sat,
    date_to: sat,
    duration_minutes: opts.duration ?? 90,
    earliest_time: opts.earliest ?? '13:00',
    latest_time: opts.latest ?? '18:00',
  });
  if (created.status === 201 && opts.autoConsent !== false) {
    const pollId = created.body.poll.id as string;
    for (const id of memberIds) {
      if (id === creator.id) continue;
      const key = memberKeys.get(id);
      if (!key) throw new Error(`测试成员 ${id} 缺少 API Key`);
      const granted = await call(app, 'POST', `/api/family-availability/polls/${pollId}/consent`, key, {
        action: 'grant',
      });
      if (granted.status !== 200) throw new Error(`自动同意参与失败: ${granted.text}`);
    }
  }
  return created;
}

async function grantConsent(
  app: any,
  pollId: string,
  member: TestMember,
  opts: { share_courses?: boolean; share_events?: boolean } = {},
): Promise<CallResult> {
  return call(app, 'POST', `/api/family-availability/polls/${pollId}/consent`, member.key, {
    action: 'grant',
    ...opts,
  });
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
function collectKeys(value: any, acc = new Set<string>()): Set<string> {
  if (Array.isArray(value)) {
    for (const v of value) collectKeys(v, acc);
  } else if (value && typeof value === 'object') {
    for (const [k, v] of Object.entries(value)) {
      acc.add(k);
      collectKeys(v, acc);
    }
  }
  return acc;
}

const FORBIDDEN_KEYS = [
  'shift_name',
  'notes',
  'note',
  'color',
  'template_id',
  'owner_id',
  'shift_fingerprint',
  'reason',
  'employer',
  'course',
  'override_start',
  'override_end',
];

// eslint-disable-next-line @typescript-eslint/no-explicit-any
function assertNoPrivateKeys(value: any): void {
  const keys = collectKeys(value);
  for (const forbidden of FORBIDDEN_KEYS) {
    assert.equal(keys.has(forbidden), false, `响应中不应出现私有字段 ${forbidden}`);
  }
}

test('两位成员周六下午空闲 → 找到候选；未受邀第三人的 availability=unknown、不参与交集、看不到明细', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const carol = createMember(db, '小可');
  const sat = nextSaturday(7);

  // 未受邀的 carol 一整天有班：若被错误纳入交集，候选会被清空。
  insertShift(db, carol.id, sat, '08:00', '22:00', { name: 'SECRET_SHIFT_NAME_药房', notes: 'SECRET_NOTE_carol' });

  const created = await createPoll(app, alice, [alice.id, bob.id], sat, { duration: 90 });
  assert.equal(created.status, 201, created.text);
  const pollId = created.body.poll.id as string;
  assert.equal(created.body.poll.status, 'open');
  assert.equal(created.body.poll.role, 'creator');
  assert.equal(created.body.poll.earliest_time, '13:00');
  assert.equal(created.body.poll.latest_time, '18:00');
  assert.deepEqual([...created.body.poll.member_ids].sort(), [alice.id, bob.id].sort());

  // 未受邀成员看不到、改不了，也收不到列表项
  assert.equal((await call(app, 'GET', `/api/family-availability/polls/${pollId}`, carol.key)).status, 404);
  assert.equal((await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, carol.key)).status, 404);
  assert.equal((await call(app, 'POST', `/api/family-availability/polls/${pollId}/cancel`, carol.key)).status, 404);
  assert.deepEqual((await call(app, 'GET', '/api/family-availability/polls', carol.key)).body.polls, []);

  // 发起人（同时也是参与人）推荐候选
  const proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.equal(proposed.body.known_participant_count, 2);
  assert.equal(proposed.body.candidates.length, 3);
  const c0 = proposed.body.candidates[0];
  assert.equal(c0.date, sat);
  assert.equal(c0.start, '13:00');
  assert.equal(c0.end, '14:30');
  assert.equal(c0.start_minutes, 13 * 60);
  assert.equal(c0.end_minutes, 14 * 60 + 30);
  assert.equal(c0.duration_minutes, 90);
  assert.equal(c0.start_at, `${sat}T13:00:00+08:00`);
  assert.equal(c0.end_at, `${sat}T14:30:00+08:00`);
  assert.equal(c0.participant_count, 2);
  assert.deepEqual(proposed.body.candidates.map((c: any) => c.start), ['13:00', '14:30', '16:00']);
  assert.deepEqual(proposed.body.candidates.map((c: any) => c.end), ['14:30', '16:00', '17:30']);

  // 发起人详情：参与成员 known + 忙/闲；未受邀成员仅 unknown，没有任何区间字段
  const full = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  assert.equal(full.status, 200, full.text);
  const members = full.body.members as any[];
  const carolEntry = members.find((m) => m.member_id === carol.id);
  assert.ok(carolEntry, '发起人应能看到未参与成员的 unknown 状态');
  assert.equal(carolEntry.participant, false);
  assert.equal(carolEntry.availability, 'unknown');
  assert.equal('busy' in carolEntry, false);
  assert.equal('free' in carolEntry, false);
  const aliceEntry = members.find((m) => m.member_id === alice.id);
  assert.equal(aliceEntry.availability, 'known');
  assert.deepEqual(aliceEntry.busy, []);
  assert.deepEqual(aliceEntry.free, [{ date: sat, start: '13:00', end: '18:00' }]);
  const bobEntry = members.find((m) => m.member_id === bob.id);
  assert.equal(bobEntry.availability, 'known');
  assert.equal(bobEntry.consent_status, 'granted');
  assert.equal('busy' in bobEntry, false, '发起人也不能看到他人的个人忙闲区间');
  assert.equal('free' in bobEntry, false);
  // 只返回聚合后的忙闲交集
  assert.equal(full.body.intersection.availability, 'known');
  assert.equal(full.body.intersection.known_participant_count, 2);
  assert.deepEqual(full.body.intersection.busy, []);
  assert.deepEqual(full.body.intersection.free, [{ date: sat, start: '13:00', end: '18:00' }]);

  // 私有班次明细绝不出现在任何响应中
  assert.equal(full.text.includes('SECRET_SHIFT_NAME'), false);
  assert.equal(full.text.includes('SECRET_NOTE'), false);
  assert.equal(full.text.includes('SECRET'), false);
  assert.equal(created.text.includes('SECRET'), false);
  assert.equal(proposed.text.includes('SECRET'), false);
  assertNoPrivateKeys(members);
  assertNoPrivateKeys(full.body);
  assertNoPrivateKeys(proposed.body);

  // 受邀参与人视角：只看到自己的忙闲与参与者，不含未受邀成员、不含候选列表
  const bobView = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  assert.equal(bobView.status, 200, bobView.text);
  assert.equal(bobView.body.poll.role, 'participant');
  const bobSelfEntry = (bobView.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal(bobSelfEntry.availability, 'known');
  assert.deepEqual(bobSelfEntry.free, [{ date: sat, start: '13:00', end: '18:00' }]);
  const aliceForBob = (bobView.body.members as any[]).find((m) => m.member_id === alice.id);
  assert.equal(aliceForBob.availability, 'known');
  assert.equal('busy' in aliceForBob, false, '受邀人也不能看到他人的个人忙闲区间');
  assert.equal('free' in aliceForBob, false);
  assert.equal(bobView.body.intersection.availability, 'known');
  assert.deepEqual(
    (bobView.body.members as any[]).map((m) => m.member_id).sort(),
    [alice.id, bob.id].sort(),
  );
  assert.deepEqual(bobView.body.candidates, []);
  assert.equal(bobView.body.selected, null);
  assert.equal(bobView.text.includes(carol.id), false);
  assert.equal(bobView.text.includes('小可'), false);
  assert.equal(bobView.text.includes('SECRET'), false);

  // 参与人不是发起人：不能推荐/取消
  assert.equal((await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, bob.key)).status, 403);
  assert.equal((await call(app, 'POST', `/api/family-availability/polls/${pollId}/cancel`, bob.key)).status, 403);

  // 列表：发起人 / 参与者各自的角色与摘要
  const aliceList = await call(app, 'GET', '/api/family-availability/polls', alice.key);
  assert.equal(aliceList.status, 200);
  assert.equal(aliceList.body.polls.length, 1);
  assert.equal(aliceList.body.polls[0].role, 'creator');
  assert.equal(aliceList.body.polls[0].selected_slot, null);
  assert.equal(aliceList.body.polls[0].my_invitation, null);
  assert.equal('candidates' in aliceList.body.polls[0], false);
  assert.equal(aliceList.text.includes('SECRET'), false);
  const bobList = await call(app, 'GET', '/api/family-availability/polls', bob.key);
  assert.equal(bobList.body.polls.length, 1);
  assert.equal(bobList.body.polls[0].role, 'participant');
  assert.equal(bobList.text.includes(carol.id), false);
});

test('冲突班次移除候选；私有班次名/备注/颜色不出现在响应；旧候选失效', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const sat = nextSaturday(7);

  const created = await createPoll(app, alice, [alice.id, bob.id], sat, { duration: 90 });
  const pollId = created.body.poll.id as string;

  const first = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(first.status, 200);
  assert.equal(first.body.candidates[0].start, '13:00');
  const oldCandidateId = first.body.candidates[0].id as string;

  // bob 周六 14:00-16:00 有班（敏感名称/备注/颜色）
  const secretName = 'SECRET_SHIFT_NAME_医院夜班';
  const secretNote = 'SECRET_NOTE_科室内部备注';
  insertShift(db, bob.id, sat, '14:00', '16:00', { name: secretName, notes: secretNote, color: '#ab12cd' });

  // 旧候选在排班变化后不能继续使用：直接选定会被拒绝为过期
  const chooseStale = await call(app, 'POST', `/api/family-availability/polls/${pollId}/choose`, alice.key, {
    candidate_id: oldCandidateId,
  });
  assert.equal(chooseStale.status, 409, chooseStale.text);
  assert.equal(chooseStale.body.error, 'slot_stale');
  assert.equal(chooseStale.text.includes('SECRET'), false);

  const second = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(second.status, 200, second.text);
  const candidates = second.body.candidates as any[];
  // 公共空闲仅剩 16:00-18:00，90 分钟只放得下一个候选
  assert.equal(candidates.length, 1);
  assert.equal(candidates[0].start, '16:00');
  assert.equal(candidates[0].end, '17:30');
  for (const c of candidates) {
    assert.ok(c.end_minutes <= 14 * 60 || c.start_minutes >= 16 * 60, '候选不得与 14:00-16:00 班次重叠');
  }
  assert.notEqual(candidates[0].id, oldCandidateId);

  // 旧候选已作废，不能再被选定
  const chooseOld = await call(app, 'POST', `/api/family-availability/polls/${pollId}/choose`, alice.key, {
    candidate_id: oldCandidateId,
  });
  assert.equal(chooseOld.status, 409);
  assert.equal(chooseOld.body.error, 'slot_not_available');

  const detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  assert.equal(detail.status, 200);
  const bobEntry = (detail.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal('busy' in bobEntry, false);
  assert.equal('free' in bobEntry, false);
  assert.deepEqual(detail.body.intersection.busy, [{ date: sat, start: '14:00', end: '16:00' }]);
  assert.deepEqual(detail.body.intersection.free, [
    { date: sat, start: '13:00', end: '14:00' },
    { date: sat, start: '16:00', end: '18:00' },
  ]);

  for (const [label, text] of [
    ['first', first.text],
    ['second', second.text],
    ['detail', detail.text],
    ['chooseOld', chooseOld.text],
    ['chooseStale', chooseStale.text],
  ] as Array<[string, string]>) {
    assert.equal(text.includes(secretName), false, `${label} 泄露了班次名称`);
    assert.equal(text.includes(secretNote), false, `${label} 泄露了班次备注`);
    assert.equal(text.includes('#ab12cd'), false, `${label} 泄露了班次颜色`);
    assert.equal(text.includes('SECRET'), false, `${label} 泄露了敏感串`);
  }
  assertNoPrivateKeys(JSON.parse(first.text));
  assertNoPrivateKeys(JSON.parse(second.text));
  assertNoPrivateKeys(JSON.parse(detail.text));
  assertNoPrivateKeys(JSON.parse(chooseOld.text));

  // 接受/拒绝等响应同样不会带出班次明细（见下一个用例）
});

test('选定→邀请→接受→班次变化后 needs_reconfirm→取消时段→重新推荐→拒绝→取消投票；不改动班次表', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const carol = createMember(db, '小可');
  const sat = nextSaturday(7);

  const created = await createPoll(app, alice, [alice.id, bob.id], sat, { duration: 90 });
  const pollId = created.body.poll.id as string;
  const proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  const candidate = proposed.body.candidates[0] as any;
  assert.equal(candidate.start, '13:00');

  const chosen = await call(app, 'POST', `/api/family-availability/polls/${pollId}/choose`, alice.key, {
    candidate_id: candidate.id,
  });
  assert.equal(chosen.status, 200, chosen.text);
  assert.equal(chosen.body.poll.status, 'selected');
  assert.equal(chosen.body.poll.selected_slot_id, candidate.id);
  assert.equal(chosen.body.selected.slot.id, candidate.id);
  assert.equal(chosen.body.selected.slot.start, '13:00');
  assert.equal(chosen.body.selected.slot.end, '14:30');
  const invitations = chosen.body.selected.invitations as any[];
  assert.equal(invitations.length, 2);
  assert.ok(invitations.every((inv) => inv.status === 'pending' && inv.needs_reconfirm === false));
  assert.deepEqual([...invitations.map((inv) => inv.member_id)].sort(), [alice.id, bob.id].sort());
  assertNoPrivateKeys(chosen.body);
  assert.equal(chosen.text.includes('fingerprint'), false);
  const slotId = candidate.id as string;
  const bobInv = invitations.find((inv) => inv.member_id === bob.id);
  assert.ok(bobInv);

  // 已选定后不能再推荐新候选（先取消已选时段）
  assert.equal((await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key)).status, 409);

  // 非受邀人响应邀请 → 404，不确认邀请存在
  const outsiderRespond = await call(
    app,
    'POST',
    `/api/family-availability/invitations/${bobInv.id}/respond`,
    carol.key,
    { action: 'accept' },
  );
  assert.equal(outsiderRespond.status, 404);

  // bob 视角：只看到选中时段与自己的一条邀请
  const bobBefore = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  assert.equal(bobBefore.body.selected.slot.id, slotId);
  assert.equal(bobBefore.body.selected.my_invitation.id, bobInv.id);
  assert.equal(bobBefore.body.selected.my_invitation.status, 'pending');
  assert.equal(bobBefore.body.selected.my_invitation.needs_reconfirm, false);
  assert.equal(bobBefore.body.selected.invitations, undefined);
  assert.deepEqual(bobBefore.body.candidates, []);

  // bob 接受 → accepted，needs_reconfirm=false
  const accepted = await call(
    app,
    'POST',
    `/api/family-availability/invitations/${bobInv.id}/respond`,
    bob.key,
    { action: 'accept' },
  );
  assert.equal(accepted.status, 200, accepted.text);
  assert.equal(accepted.body.invitation.status, 'accepted');
  assert.equal(accepted.body.invitation.needs_reconfirm, false);
  assertNoPrivateKeys(accepted.body);

  let detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  let bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.status, 'accepted');
  assert.equal(bobInvView.needs_reconfirm, false);
  assert.equal(detail.body.selected.needs_reconfirm_count, 0);

  // 接受后 bob 的排班发生变化（新增 13:00-15:00 班次，敏感名称/备注）→ 需要重新确认
  const secretName = 'SECRET_SHIFT_NAME_新排班';
  const secretNote = 'SECRET_NOTE_变更原因';
  insertShift(db, bob.id, sat, '13:00', '15:00', { name: secretName, notes: secretNote });
  const templatesBeforeActions = db.prepare('SELECT * FROM shift_templates ORDER BY id').all();
  const exceptionsBeforeActions = db.prepare('SELECT * FROM shift_exceptions ORDER BY id').all();

  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  assert.equal(detail.status, 200);
  bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.status, 'accepted');
  assert.equal(bobInvView.needs_reconfirm, true);
  assert.equal(detail.body.selected.needs_reconfirm_count, 1);
  assert.equal(detail.text.includes(secretName), false);
  assert.equal(detail.text.includes(secretNote), false);
  assert.equal(detail.text.includes('SECRET'), false);
  assertNoPrivateKeys(detail.body);

  // bob 自己与列表也能看到 needs_reconfirm，但同样没有班次明细
  const bobStale = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  assert.equal(bobStale.body.selected.my_invitation.status, 'accepted');
  assert.equal(bobStale.body.selected.my_invitation.needs_reconfirm, true);
  assert.equal(bobStale.text.includes('SECRET'), false);
  const bobListStale = await call(app, 'GET', '/api/family-availability/polls', bob.key);
  assert.equal(bobListStale.body.polls[0].my_invitation.status, 'accepted');
  assert.equal(bobListStale.body.polls[0].my_invitation.needs_reconfirm, true);
  assert.equal(bobListStale.text.includes('SECRET'), false);

  // 冲突后再次接受：409 slot_conflict，不暴露班级原因
  const conflict = await call(
    app,
    'POST',
    `/api/family-availability/polls/${pollId}/invitations/${bobInv.id}/respond`,
    bob.key,
    { action: 'accept' },
  );
  assert.equal(conflict.status, 409);
  assert.equal(conflict.body.error, 'slot_conflict');
  assert.equal(conflict.text.includes(secretName), false);
  assert.equal(conflict.text.includes(secretNote), false);

  // 参与者不能取消投票 / 时段
  assert.equal((await call(app, 'POST', `/api/family-availability/polls/${pollId}/cancel`, bob.key)).status, 403);
  assert.equal(
    (await call(app, 'POST', `/api/family-availability/polls/${pollId}/slots/${slotId}/cancel`, bob.key)).status,
    403,
  );

  // 发起人取消选中时段 → poll 回到 open，旧邀请失效
  const cancelledSlot = await call(
    app,
    'POST',
    `/api/family-availability/polls/${pollId}/slots/${slotId}/cancel`,
    alice.key,
  );
  assert.equal(cancelledSlot.status, 200, cancelledSlot.text);
  assert.equal(cancelledSlot.body.poll.status, 'open');
  assert.equal(cancelledSlot.body.poll.selected_slot_id, null);
  assert.equal(cancelledSlot.body.slot.status, 'cancelled');
  const late = await call(
    app,
    'POST',
    `/api/family-availability/invitations/${bobInv.id}/respond`,
    bob.key,
    { action: 'decline' },
  );
  assert.equal(late.status, 409);
  assert.equal(late.body.error, 'slot_cancelled');
  const afterCancel = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  assert.equal(afterCancel.body.selected, null);

  // 重新推荐会按 bob 的新班次（13:00-15:00 忙）避开冲突：候选从 15:00 开始
  const proposed2 = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed2.status, 200, proposed2.text);
  const candidates2 = proposed2.body.candidates as any[];
  assert.ok(candidates2.length >= 1);
  assert.equal(candidates2[0].start, '15:00');
  assert.equal(candidates2[0].end, '16:30');
  for (const c of candidates2) assert.ok(c.start_minutes >= 15 * 60, '新候选应避开 13:00-15:00 冲突班次');

  // 选定第二个候选并邀请（用 /choose 的 slot_id 别名）；bob 拒绝
  const chosen2 = await call(app, 'POST', `/api/family-availability/polls/${pollId}/choose`, alice.key, {
    slot_id: candidates2[0].id,
  });
  assert.equal(chosen2.status, 200, chosen2.text);
  assert.equal(chosen2.body.poll.status, 'selected');
  const invitations2 = chosen2.body.selected.invitations as any[];
  assert.equal(invitations2.length, 2);
  const bobInv2 = invitations2.find((inv) => inv.member_id === bob.id);
  assert.ok(bobInv2);
  const declined = await call(
    app,
    'POST',
    `/api/family-availability/invitations/${bobInv2.id}/respond`,
    bob.key,
    { response: 'decline' },
  );
  assert.equal(declined.status, 200, declined.text);
  assert.equal(declined.body.invitation.status, 'declined');
  assert.equal(declined.body.invitation.needs_reconfirm, false);
  assertNoPrivateKeys(declined.body);

  // 发起人取消整个投票
  const cancelled = await call(app, 'POST', `/api/family-availability/polls/${pollId}/cancel`, alice.key);
  assert.equal(cancelled.status, 200, cancelled.text);
  assert.equal(cancelled.body.poll.status, 'cancelled');
  assert.equal(cancelled.body.poll.selected_slot_id, null);
  const afterPollCancel = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  assert.equal(afterPollCancel.body.poll.status, 'cancelled');
  assert.equal(afterPollCancel.body.selected, null);
  assert.deepEqual(afterPollCancel.body.candidates, []);
  // 取消幂等
  assert.equal((await call(app, 'POST', `/api/family-availability/polls/${pollId}/cancel`, alice.key)).status, 200);

  // 以上所有投票/邀请/取消操作都不改动任何班次模板或例外（只有本测试自己插入的那条）
  assert.deepEqual(db.prepare('SELECT * FROM shift_templates ORDER BY id').all(), templatesBeforeActions);
  assert.deepEqual(db.prepare('SELECT * FROM shift_exceptions ORDER BY id').all(), exceptionsBeforeActions);
});

test('临时换班：swap 覆盖、cancel 释放、软删例外被忽略、别人的例外不影响本人、软删 swap 恢复', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const sat = nextSaturday(7);

  // bob 固定周六 13:00-15:00 上午班
  const tplId = insertShift(db, bob.id, sat, '13:00', '15:00', {
    name: 'SECRET_SHIFT_NAME_上午班',
    notes: 'SECRET_NOTE_原始',
  });
  const created = await call(app, 'POST', '/api/family-availability/polls', alice.key, {
    member_ids: [alice.id, bob.id],
    date_from: sat,
    date_to: sat,
    duration_minutes: 60,
    earliest_time: '13:00',
    latest_time: '18:00',
  });
  assert.equal(created.status, 201, created.text);
  const pollId = created.body.poll.id as string;
  const bobConsent4 = await grantConsent(app, pollId, bob);
  assert.equal(bobConsent4.status, 200, bobConsent4.text);

  const proposeStarts = async (): Promise<string[]> => {
    const r = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
    assert.equal(r.status, 200, r.text);
    assert.equal(r.text.includes('SECRET'), false);
    return (r.body.candidates as any[]).map((c) => c.start);
  };

  // 基线：bob 13-15 忙 → 从 15:00 开始
  assert.deepEqual(await proposeStarts(), ['15:00', '16:00', '17:00']);

  // 1) 软删的 cancel 例外应被忽略（仍按模板 13-15 忙）
  insertException(db, bob.id, tplId, sat, 'cancel', null, null, { deletedAt: new Date().toISOString() });
  assert.deepEqual(await proposeStarts(), ['15:00', '16:00', '17:00']);

  // 2) 生效的 cancel 例外 → 13-15 释放，候选从 13:00 开始
  const pendingCancel = insertException(db, bob.id, tplId, sat, 'cancel');
  assert.deepEqual(await proposeStarts(), ['13:00', '14:00', '15:00']);

  // 3) 将该 cancel 软删（deleted_at 非空）→ 回到模板 13-15 忙
  db.prepare('UPDATE shift_exceptions SET deleted_at = ?, updated_at = ? WHERE id = ?').run(
    new Date().toISOString(),
    new Date().toISOString(),
    pendingCancel,
  );
  assert.deepEqual(await proposeStarts(), ['15:00', '16:00', '17:00']);

  // 4) swap 覆盖为 17:00-19:00 → 13-17 空闲（17-18 忙），候选从 13:00 开始
  const swapId = insertException(db, bob.id, tplId, sat, 'swap', '17:00', '19:00');
  assert.deepEqual(await proposeStarts(), ['13:00', '14:00', '15:00']);
  const detailSwap = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  assert.equal(detailSwap.status, 200);
  const bobSwap = (detailSwap.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal('busy' in bobSwap, false);
  assert.equal('free' in bobSwap, false);
  assert.deepEqual(detailSwap.body.intersection.busy, [{ date: sat, start: '17:00', end: '18:00' }]);
  assert.equal(detailSwap.text.includes('SECRET'), false);
  assertNoPrivateKeys(detailSwap.body);

  // 5) owner 隔离：alice 名下一条引用 bob 模板的 cancel 例外，不影响 bob（也不影响 alice 自己）
  insertException(db, alice.id, tplId, sat, 'cancel');
  assert.deepEqual(await proposeStarts(), ['13:00', '14:00', '15:00']);

  // 6) 软删 swap → 回到 13-15 忙
  db.prepare('UPDATE shift_exceptions SET deleted_at = ?, updated_at = ? WHERE id = ?').run(
    new Date().toISOString(),
    new Date().toISOString(),
    swapId,
  );
  assert.deepEqual(await proposeStarts(), ['15:00', '16:00', '17:00']);

  // 没有固定模板的参与者不会因为别人（含未受邀成员）的班次受影响
  const aliceDetail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  const aliceEntry = (aliceDetail.body.members as any[]).find((m) => m.member_id === alice.id);
  assert.deepEqual(aliceEntry.busy, []);
  assert.deepEqual(aliceEntry.free, [{ date: sat, start: '13:00', end: '18:00' }]);
});

test('跨天班次归属开始日：前一日 22:00-次日 02:00 只占用周六 00:00-02:00；改到下一周则当前周六恢复空闲', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const sat = nextSaturday(7);
  const fri = addDaysLocal(sat, -1);

  // bob 模板开始日周五 22:00 - 次日 02:00（跨天，归属周五；周六凌晨为携带段）
  insertShift(db, bob.id, fri, '22:00', '02:00', { name: 'SECRET_SHIFT_NAME_跨天', notes: 'SECRET_NOTE_跨天' });

  const created = await call(app, 'POST', '/api/family-availability/polls', alice.key, {
    member_ids: [alice.id, bob.id],
    date_from: sat,
    date_to: sat,
    duration_minutes: 60,
    earliest_time: '00:00',
    latest_time: '06:00',
  });
  assert.equal(created.status, 201, created.text);
  const pollId = created.body.poll.id as string;
  const bobConsent5 = await grantConsent(app, pollId, bob);
  assert.equal(bobConsent5.status, 200, bobConsent5.text);

  const proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  // bob 00:00-02:00 被前一晚跨天班次占用 → 公共空闲 02:00-06:00，60 分钟候选：02,03,04 点
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.start), ['02:00', '03:00', '04:00']);

  const detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  const bobEntry = (detail.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal('busy' in bobEntry, false);
  assert.equal('free' in bobEntry, false);
  assert.deepEqual(detail.body.intersection.busy, [{ date: sat, start: '00:00', end: '02:00' }]);
  assert.deepEqual(detail.body.intersection.free, [{ date: sat, start: '02:00', end: '06:00' }]);
  assert.equal(detail.text.includes('SECRET'), false);

  // 仅当前周次：把模板开始日改到下一周周六（cycle=7），本周六不再有该班次
  const now = new Date().toISOString();
  db.prepare('UPDATE shift_templates SET start_date = ?, updated_at = ? WHERE owner_id = ?').run(
    addDaysLocal(sat, 7),
    now,
    bob.id,
  );
  const proposedNext = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposedNext.status, 200, proposedNext.text);
  assert.deepEqual((proposedNext.body.candidates as any[]).map((c) => c.start), ['00:00', '01:00', '02:00']);
  assert.equal((proposedNext.body.candidates[0] as any).end, '01:00');
});

test('输入校验与鉴权：非法参数 400；缺成员 400；无 API Key 401；日期范围/窗口/时长受约束', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const deleted = createMember(db, '已删除');
  const inactive = createMember(db, '已停用');
  db.prepare('UPDATE members SET deleted_at = ? WHERE id = ?').run(new Date().toISOString(), deleted.id);
  db.prepare('UPDATE members SET is_active = 0 WHERE id = ?').run(inactive.id);
  const sat = nextSaturday(7);

  // 无鉴权头
  const noAuth = await call(app, 'GET', '/api/family-availability/polls', '');
  assert.equal(noAuth.status, 401);

  const base = {
    member_ids: [alice.id],
    date_from: sat,
    date_to: sat,
    duration_minutes: 60,
    earliest_time: '13:00',
    latest_time: '18:00',
  };
  // 已删除 / 已停用成员不可被邀请
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, member_ids: [deleted.id] })).status, 400);
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, member_ids: [inactive.id] })).status, 400);
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, member_ids: [] })).status, 400);
  // 窗口校验
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, earliest_time: '18:00', latest_time: '13:00' })).status, 400);
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, duration_minutes: 400 })).status, 400);
  // 日期范围校验：结束早于开始 / 超过 31 天 / 不存在的日期
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, date_from: addDaysLocal(sat, 1), date_to: sat })).status, 400);
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, date_to: addDaysLocal(sat, 40) })).status, 400);
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, date_from: '2027-02-30' })).status, 400);
  // 缺字段 / 非法时长
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, member_ids: undefined })).status, 400);
  assert.equal((await call(app, 'POST', '/api/family-availability/polls', alice.key, { ...base, duration_minutes: 0 })).status, 400);

  // 默认整天窗口：两个成员都空闲且无班次时，候选从 00:00 开始
  const created = await call(app, 'POST', '/api/family-availability/polls', alice.key, {
    member_ids: [alice.id],
    date_from: sat,
    date_to: addDaysLocal(sat, 1),
    duration_minutes: 120,
  });
  assert.equal(created.status, 201, created.text);
  assert.equal(created.body.poll.earliest_time, '00:00');
  assert.equal(created.body.poll.latest_time, '24:00');
  const proposed = await call(app, 'POST', `/api/family-availability/polls/${created.body.poll.id}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  const first = proposed.body.candidates[0];
  assert.equal(first.date, sat);
  assert.equal(first.start, '00:00');
  assert.equal(first.end, '02:00');
  assert.equal(first.start_at, `${sat}T00:00:00+08:00`);
  assert.equal(first.end_at, `${sat}T02:00:00+08:00`);

  // 跨午夜结束（最晚 24:00）候选的 end_at 落在次日 00:00
  const late = await call(app, 'POST', '/api/family-availability/polls', alice.key, {
    member_ids: [alice.id],
    date_from: sat,
    date_to: sat,
    duration_minutes: 60,
    earliest_time: '23:00',
    latest_time: '24:00',
  });
  assert.equal(late.status, 201, late.text);
  const lateProposed = await call(app, 'POST', `/api/family-availability/polls/${late.body.poll.id}/propose`, alice.key);
  assert.equal(lateProposed.status, 200, lateProposed.text);
  const lateSlot = lateProposed.body.candidates[0];
  assert.equal(lateSlot.start, '23:00');
  assert.equal(lateSlot.end, '24:00');
  assert.equal(lateSlot.end_at, `${addDaysLocal(sat, 1)}T00:00:00+08:00`);
});

// ---------------------------------------------------------------------------
// 参与同意、共享范围、节假日/课程/日程占用与失效复验
// ---------------------------------------------------------------------------

function setTermStart(db: any, ownerId: string, termStart: string): void {
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO member_settings (owner_id, term_start_date, created_at, updated_at)
     VALUES (?, ?, ?, ?)
     ON CONFLICT(owner_id) DO UPDATE SET term_start_date = excluded.term_start_date, updated_at = excluded.updated_at`,
  ).run(ownerId, termStart, now, now);
}

function insertCourse(
  db: any,
  ownerId: string,
  weekday: number,
  startPeriod: number,
  endPeriod: number,
  extra: { name?: string; startWeek?: number; endWeek?: number; parity?: string; deletedAt?: string | null } = {},
): string {
  const id = randomUUID();
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO courses
       (id, owner_id, name, teacher, location, weekday, start_period, end_period, start_week, end_week,
        parity, color, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, NULL, NULL, ?, ?, ?, ?, ?, ?, '#123456', ?, ?, ?)`,
  ).run(
    id,
    ownerId,
    extra.name ?? 'SECRET_COURSE_高数',
    weekday,
    startPeriod,
    endPeriod,
    extra.startWeek ?? 1,
    extra.endWeek ?? 18,
    extra.parity ?? 'all',
    now,
    now,
    extra.deletedAt ?? null,
  );
  return id;
}

function insertEvent(
  db: any,
  ownerId: string,
  eventDate: string,
  extra: { title?: string; lunar?: number; repeat?: number; deletedAt?: string | null } = {},
): string {
  const id = randomUUID();
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO family_events
       (id, owner_id, title, event_date, lunar_flag, repeat_yearly, category, notes, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, 'family', 'SECRET_EVENT_NOTE', ?, ?, ?)`,
  ).run(
    id,
    ownerId,
    extra.title ?? 'SECRET_EVENT_家庭聚会',
    eventDate,
    extra.lunar ?? 0,
    extra.repeat ?? 0,
    now,
    now,
    extra.deletedAt ?? null,
  );
  return id;
}

function seedHolidayYear(db: any, year: number): void {
  db.prepare(
    `INSERT INTO family_availability_holiday_years (year, updated_at) VALUES (?, ?)
     ON CONFLICT(year) DO NOTHING`,
  ).run(year, new Date().toISOString());
}

function setHolidayDay(db: any, date: string, kind: 'holiday' | 'workday'): void {
  db.prepare(
    `INSERT INTO family_availability_holiday_days (date, year, kind, updated_at) VALUES (?, ?, ?, ?)
     ON CONFLICT(date) DO UPDATE SET kind = excluded.kind, updated_at = excluded.updated_at`,
  ).run(date, Number(date.slice(0, 4)), kind, new Date().toISOString());
}

test('参与同意：未同意不算有空、不进入交集；仅本人可确认/撤回，不能替他人确认；未受邀/非参与人被拒', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const carol = createMember(db, '小可');
  const sat = nextSaturday(7);

  // 若把未同意的 bob 错误算进交集，他 13:00-18:00 的班次会让所有候选消失。
  insertShift(db, bob.id, sat, '13:00', '18:00', { name: 'SECRET_SHIFT_NAME_未同意', notes: 'SECRET_NOTE_未同意' });

  const created = await createPoll(app, alice, [alice.id, bob.id], sat, { duration: 60, autoConsent: false });
  assert.equal(created.status, 201, created.text);
  const pollId = created.body.poll.id as string;

  const detailPending = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  assert.equal(detailPending.status, 200, detailPending.text);
  const aliceEntry = (detailPending.body.members as any[]).find((m) => m.member_id === alice.id);
  const bobPending = (detailPending.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal(aliceEntry.consent_status, 'granted', '发起人邀请自己时视为本人已知情同意');
  assert.equal(aliceEntry.availability, 'known');
  assert.equal(bobPending.participant, true);
  assert.equal(bobPending.consent_status, 'pending');
  assert.equal(bobPending.availability, 'unknown');
  assert.equal('busy' in bobPending, false);
  assert.equal('free' in bobPending, false);
  assert.equal(detailPending.body.intersection.availability, 'known');
  assert.equal(detailPending.body.intersection.known_participant_count, 1);
  assert.equal(detailPending.text.includes('SECRET'), false);

  // 未同意者不参与交集：只按 alice 一人计算，候选照常从 13:00 开始
  const proposedPending = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposedPending.status, 200, proposedPending.text);
  assert.equal(proposedPending.body.known_participant_count, 1);
  assert.equal(proposedPending.body.unknown_participant_count, 0);
  assert.equal(proposedPending.body.candidates.length, 3);
  assert.equal(proposedPending.body.candidates[0].start, '13:00');
  assert.equal(proposedPending.body.candidates[0].participant_count, 1);
  assert.equal(proposedPending.text.includes('SECRET'), false);
  assertNoPrivateKeys(proposedPending.body);

  // 待同意者视角：不能提前看到聚合交集；只能看到自己的参与状态
  const bobPendingView = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  assert.equal(bobPendingView.status, 200, bobPendingView.text);
  assert.equal(bobPendingView.body.intersection, null, '未同意者看不到交集结果');
  const bobSelfPending = (bobPendingView.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal(bobSelfPending.consent_status, 'pending');
  assert.equal(bobSelfPending.availability, 'unknown');
  assert.equal('busy' in bobSelfPending, false);
  const aliceForBob = (bobPendingView.body.members as any[]).find((m) => m.member_id === alice.id);
  assert.equal('busy' in aliceForBob, false);
  assert.equal(bobPendingView.text.includes('SECRET'), false);

  // 不能替他人同意：带有 member_id 的伪造请求被严格校验拒绝；未受邀者无权确认
  const forged = await call(app, 'POST', `/api/family-availability/polls/${pollId}/consent`, bob.key, {
    action: 'grant',
    member_id: alice.id,
  });
  assert.equal(forged.status, 400, forged.text);
  assert.equal(forged.body.error, 'invalid_input');
  const outsiderConsent = await call(app, 'POST', `/api/family-availability/polls/${pollId}/consent`, carol.key, {
    action: 'grant',
  });
  assert.equal(outsiderConsent.status, 404);

  // 发起人不在参与者列表时也不能替被邀请人同意
  const other = await call(app, 'POST', '/api/family-availability/polls', alice.key, {
    member_ids: [bob.id],
    date_from: sat,
    date_to: sat,
    duration_minutes: 60,
  });
  assert.equal(other.status, 201, other.text);
  const otherId = other.body.poll.id as string;
  const creatorNotParticipant = await call(app, 'POST', `/api/family-availability/polls/${otherId}/consent`, alice.key, {
    action: 'grant',
  });
  assert.equal(creatorNotParticipant.status, 403);
  assert.equal(creatorNotParticipant.body.error, 'not_participant');

  // 本人同意后参与交集：bob 的班次开始生效，共同空闲被清空
  const bobGranted = await grantConsent(app, pollId, bob);
  assert.equal(bobGranted.status, 200, bobGranted.text);
  assert.equal(bobGranted.body.consent.consent_status, 'granted');
  assert.equal(bobGranted.body.consent.share_courses, false);
  assert.equal(bobGranted.body.consent.share_events, false);
  assert.equal(bobGranted.body.intersection.known_participant_count, 2);
  const detailGranted = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  const bobNow = (detailGranted.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal(bobNow.consent_status, 'granted');
  assert.equal(bobNow.availability, 'known');
  assert.equal('busy' in bobNow, false, '即使已同意，发起人也只能看到聚合交集而不是个人忙闲');
  assert.equal('free' in bobNow, false);
  assert.deepEqual(detailGranted.body.intersection.busy, [
    { date: sat, start: '13:00', end: '18:00' },
  ]);
  assert.deepEqual(detailGranted.body.intersection.free, []);
  const proposedGranted = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposedGranted.status, 200, proposedGranted.text);
  assert.equal(proposedGranted.body.known_participant_count, 2);
  assert.equal(proposedGranted.body.candidates.length, 0);
  assert.equal(proposedGranted.text.includes('SECRET'), false);
  // bob 本人可以看到自己的忙闲区间
  const bobGrantedView = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  const bobSelf = (bobGrantedView.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.deepEqual(bobSelf.busy, [{ date: sat, start: '13:00', end: '18:00' }]);
  assert.equal(bobGrantedView.body.intersection.availability, 'known');
  assert.equal(bobGrantedView.body.intersection.known_participant_count, 2);

  // 本人撤回同意后立即退出交集，不再返回其占用；撤回清空共享范围
  const revoked = await call(app, 'POST', `/api/family-availability/polls/${pollId}/consent`, bob.key, {
    action: 'revoke',
  });
  assert.equal(revoked.status, 200, revoked.text);
  assert.equal(revoked.body.consent.consent_status, 'revoked');
  assert.equal(revoked.body.consent.share_courses, false);
  assert.equal(revoked.body.consent.share_events, false);
  assert.equal(revoked.body.intersection, null, '撤回后本人不再看到聚合交集');
  const afterRevokeForCreator = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  assert.equal(afterRevokeForCreator.body.intersection.known_participant_count, 1);
  const bobRevokedEntry = (revoked.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal(bobRevokedEntry.consent_status, 'revoked');
  assert.equal(bobRevokedEntry.availability, 'unknown');
  assert.equal('busy' in bobRevokedEntry, false);
  const proposedAgain = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposedAgain.status, 200, proposedAgain.text);
  assert.equal(proposedAgain.body.known_participant_count, 1);
  assert.equal(proposedAgain.body.candidates.length, 3);
  assert.equal(proposedAgain.body.candidates[0].start, '13:00');
  assert.equal(proposedAgain.text.includes('SECRET'), false);
});

test('改班/新增选用的课程/撤权后已接受的邀请待重确认；旧候选与旧接受不能继续使用', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const date = '2030-01-07'; // 周一
  seedHolidayYear(db, 2030);
  setTermStart(db, bob.id, '2030-01-01');

  const created = await call(app, 'POST', '/api/family-availability/polls', alice.key, {
    title: '周一看医生',
    member_ids: [alice.id, bob.id],
    date_from: date,
    date_to: date,
    duration_minutes: 60,
    earliest_time: '08:00',
    latest_time: '10:00',
  });
  assert.equal(created.status, 201, created.text);
  const pollId = created.body.poll.id as string;
  // bob 明确同意参与，但暂不共享任何课程/日程
  const granted = await grantConsent(app, pollId, bob);
  assert.equal(granted.status, 200, granted.text);

  const proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.equal(proposed.body.known_participant_count, 2);
  const candidate = proposed.body.candidates[0] as any;
  assert.equal(candidate.start, '08:00');
  assert.equal(candidate.end, '09:00');
  const chosen = await call(app, 'POST', `/api/family-availability/polls/${pollId}/choose`, alice.key, {
    candidate_id: candidate.id,
  });
  assert.equal(chosen.status, 200, chosen.text);
  const slotId = candidate.id as string;
  const bobInv = (chosen.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.ok(bobInv);
  const accepted = await call(app, 'POST', `/api/family-availability/invitations/${bobInv.id}/respond`, bob.key, {
    action: 'accept',
  });
  assert.equal(accepted.status, 200, accepted.text);
  assert.equal(accepted.body.invitation.status, 'accepted');
  assert.equal(accepted.body.invitation.needs_reconfirm, false);

  // 1) 班次变化：在 bob 原空闲时段新增 08:00-09:00 班次 → 已接受邀请 stale，无法直接接受
  const shiftId = insertShift(db, bob.id, date, '08:00', '09:00', {
    name: 'SECRET_SHIFT_NAME_临时加班',
    notes: 'SECRET_NOTE_临时加班',
  });
  let detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  let bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.status, 'accepted');
  assert.equal(bobInvView.needs_reconfirm, true);
  assert.equal(detail.body.selected.needs_reconfirm_count, 1);
  assert.equal(detail.text.includes('SECRET'), false);
  const stillConflict = await call(app, 'POST', `/api/family-availability/invitations/${bobInv.id}/respond`, bob.key, {
    action: 'accept',
  });
  assert.equal(stillConflict.status, 409, stillConflict.text);
  assert.equal(stillConflict.body.error, 'slot_conflict');
  assert.equal(stillConflict.text.includes('SECRET'), false);
  // 移除该班次后仍因指纹变化需要重新确认（旧确认不能自动恢复）
  db.prepare('UPDATE shift_templates SET deleted_at = ?, updated_at = ? WHERE id = ?').run(
    new Date().toISOString(),
    new Date().toISOString(),
    shiftId,
  );
  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.needs_reconfirm, true, '班次变化后即使恢复原状，仍需本人重新确认');

  // 2) 新增本人选用的课程：先重新确认至当前状态，再插入课程（08:00-09:40）
  const acceptedAgain = await call(app, 'POST', `/api/family-availability/invitations/${bobInv.id}/respond`, bob.key, {
    action: 'accept',
  });
  assert.equal(acceptedAgain.status, 200, acceptedAgain.text);
  assert.equal(acceptedAgain.body.invitation.needs_reconfirm, false);
  const sharedCourse = await grantConsent(app, pollId, bob, { share_courses: true });
  assert.equal(sharedCourse.status, 200, sharedCourse.text);

  // 共享范围变化本身 → 需重新确认
  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.needs_reconfirm, true, '切换共享范围后需要重新确认');

  const courseId = insertCourse(db, bob.id, 1, 1, 2, { name: 'SECRET_COURSE_数学' });
  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.needs_reconfirm, true);
  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  const bobSelf = (detail.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal(bobSelf.availability, 'known');
  assert.deepEqual(bobSelf.busy, [{ date, start: '08:00', end: '09:40' }]);
  assert.equal(detail.body.intersection.availability, 'known');
  assert.equal(detail.text.includes('SECRET'), false);

  const courseConflict = await call(app, 'POST', `/api/family-availability/invitations/${bobInv.id}/respond`, bob.key, {
    action: 'accept',
  });
  assert.equal(courseConflict.status, 409, courseConflict.text);
  assert.equal(courseConflict.body.error, 'slot_conflict');
  assert.equal(courseConflict.text.includes('SECRET'), false);

  // 3) 撤回同意：旧邀请必须重确认，且本人不能再接受；重新同意后仍需重新确认
  const revoked = await call(app, 'POST', `/api/family-availability/polls/${pollId}/consent`, bob.key, {
    action: 'revoke',
  });
  assert.equal(revoked.status, 200, revoked.text);
  assert.equal(revoked.body.consent.share_courses, false);
  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.needs_reconfirm, true);
  const revokedView = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, bob.key);
  assert.equal(revokedView.body.selected.my_invitation.needs_reconfirm, true);
  assert.equal(revokedView.body.selected.my_invitation.status, 'accepted');
  const blockedAccept = await call(app, 'POST', `/api/family-availability/invitations/${bobInv.id}/respond`, bob.key, {
    action: 'accept',
  });
  assert.equal(blockedAccept.status, 409, blockedAccept.text);
  assert.equal(blockedAccept.body.error, 'consent_required');

  // 重新同意且不共享课程：课程占用不计入，但旧确认仍需重新确认
  const regrant = await grantConsent(app, pollId, bob, { share_courses: false });
  assert.equal(regrant.status, 200, regrant.text);
  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  bobInvView = (detail.body.selected.invitations as any[]).find((inv) => inv.member_id === bob.id);
  assert.equal(bobInvView.needs_reconfirm, true, '重新同意后旧确认仍待本人重新确认');
  const reconfirmed = await call(app, 'POST', `/api/family-availability/invitations/${bobInv.id}/respond`, bob.key, {
    action: 'accept',
  });
  assert.equal(reconfirmed.status, 200, reconfirmed.text);
  assert.equal(reconfirmed.body.invitation.needs_reconfirm, false);

  // 4) 再次分享课程后，确认立即变为待重确认且当前课程冲突使其无法接受
  const reshared = await grantConsent(app, pollId, bob, { share_courses: true });
  assert.equal(reshared.status, 200, reshared.text);
  const staleAfterReshare = await call(
    app,
    'POST',
    `/api/family-availability/invitations/${bobInv.id}/respond`,
    bob.key,
    { action: 'accept' },
  );
  assert.equal(staleAfterReshare.status, 409, staleAfterReshare.text);
  assert.equal(staleAfterReshare.body.error, 'slot_conflict');

  // 取消时段后重新推荐：当前课程占用使 08:00-09:00 不可用，08:00-10:00 窗口内无 60 分钟候选
  const cancelled = await call(
    app,
    'POST',
    `/api/family-availability/polls/${pollId}/slots/${slotId}/cancel`,
    alice.key,
  );
  assert.equal(cancelled.status, 200, cancelled.text);
  const reproposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(reproposed.status, 200, reproposed.text);
  assert.equal(reproposed.body.candidates.length, 0);
  assert.equal(reproposed.body.known_participant_count, 2);
  assert.equal(reproposed.text.includes('SECRET'), false);
  // 软删课程后恢复候选
  db.prepare('UPDATE courses SET deleted_at = ?, updated_at = ? WHERE id = ?').run(
    new Date().toISOString(),
    new Date().toISOString(),
    courseId,
  );
  const afterCourseRemoved = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(afterCourseRemoved.status, 200, afterCourseRemoved.text);
  assert.ok(afterCourseRemoved.body.candidates.length >= 1);
  assert.equal(afterCourseRemoved.body.candidates[0].start, '08:00');
});

test('节假日按实际调休：课程只在工作日发生；资料不全显示未知；只有本人选用后才合并课程/日程且不泄露名称', async () => {
  const { db, app } = await setupEnv();
  const alice = createMember(db, '小艾');
  const bob = createMember(db, '小博');
  const dSat = '2030-01-05';
  const dSun = '2030-01-06';
  const dMon = '2030-01-07';
  setTermStart(db, bob.id, '2030-01-01');
  insertCourse(db, bob.id, 6, 1, 2, { name: 'SECRET_COURSE_周六选修' });
  insertCourse(db, bob.id, 1, 1, 2, { name: 'SECRET_COURSE_周一主课' });

  const created = await call(app, 'POST', '/api/family-availability/polls', alice.key, {
    title: '一起出门',
    member_ids: [alice.id, bob.id],
    date_from: dSat,
    date_to: dMon,
    duration_minutes: 60,
    earliest_time: '08:00',
    latest_time: '10:00',
  });
  assert.equal(created.status, 201, created.text);
  const pollId = created.body.poll.id as string;

  // 先不共享课程：课程不参与，哪怕节假日资料缺失也不影响
  let consented = await grantConsent(app, pollId, bob);
  assert.equal(consented.status, 200, consented.text);
  let proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.equal(proposed.body.candidates.length, 3);
  assert.equal(proposed.body.candidates[0].date, dSat);
  assert.equal(proposed.body.candidates[0].start, '08:00');
  assert.equal(proposed.body.candidates[0].participant_count, 2);
  assert.equal(proposed.text.includes('SECRET'), false);

  // 同意共享课程，但 2030 年节假日资料未录入 → 不能猜「周末没课」，必须返回未知且不产生候选
  consented = await grantConsent(app, pollId, bob, { share_courses: true });
  assert.equal(consented.status, 200, consented.text);
  let detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  let bobEntry = (detail.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal(bobEntry.availability, 'unknown');
  assert.equal('busy' in bobEntry, false);
  assert.equal(detail.body.intersection.availability, 'unknown');
  assert.equal(detail.body.intersection.known_participant_count, 1);
  assert.equal(detail.text.includes('SECRET'), false);
  proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.equal(proposed.body.candidates.length, 0);
  assert.equal(proposed.body.known_participant_count, 1);
  assert.equal(proposed.body.unknown_participant_count, 1);
  assert.equal(proposed.text.includes('SECRET'), false);

  // 录入 2030 年完整日历（普通周末休息、周一工作日）：周六课程因休息日不上课；周一主课 08:00-09:40 占用
  seedHolidayYear(db, 2030);
  proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.equal(proposed.body.known_participant_count, 2);
  assert.equal(proposed.body.unknown_participant_count, 0);
  assert.deepEqual(
    (proposed.body.candidates as any[]).map((c) => c.date),
    [dSat, dSat, dSun],
    '周一 08:00-09:40 有课，不应产生周一候选',
  );
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.start), ['08:00', '09:00', '08:00']);
  assert.equal(proposed.text.includes('SECRET'), false);

  // 实际调休：周六 2030-01-05 上班 → 按周六课表上课，占用 08:00-09:40，周六候选消失
  setHolidayDay(db, dSat, 'workday');
  proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.date), [dSun, dSun]);
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.start), ['08:00', '09:00']);

  // 周一法定假日 → 停课，周一恢复空闲；聚合按「周日两个 + 周一早上」排序
  setHolidayDay(db, dMon, 'holiday');
  proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.date), [dSun, dSun, dMon]);
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.start), ['08:00', '09:00', '08:00']);

  // 本人新增共享家庭日程（周日全天）→ 只在自己选用后才阻断周日；不暴露日程标题
  const eventId = insertEvent(db, bob.id, dSun);
  consented = await grantConsent(app, pollId, bob, { share_courses: true, share_events: true });
  assert.equal(consented.status, 200, consented.text);
  detail = await call(app, 'GET', `/api/family-availability/polls/${pollId}`, alice.key);
  bobEntry = (detail.body.members as any[]).find((m) => m.member_id === bob.id);
  assert.equal('busy' in bobEntry, false);
  assert.equal(detail.body.intersection.availability, 'known');
  assert.ok(
    (detail.body.intersection.busy as any[]).some(
      (b) => b.date === dSun && b.start === '08:00' && b.end === '10:00',
    ),
  );
  assert.equal(detail.text.includes('SECRET'), false);
  proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.date), [dMon, dMon]);
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.start), ['08:00', '09:00']);
  assert.equal(proposed.text.includes('SECRET'), false);

  // 软删日程后不再作为占用；候选恢复含周日
  db.prepare('UPDATE family_events SET deleted_at = ?, updated_at = ? WHERE id = ?').run(
    new Date().toISOString(),
    new Date().toISOString(),
    eventId,
  );
  proposed = await call(app, 'POST', `/api/family-availability/polls/${pollId}/propose`, alice.key);
  assert.equal(proposed.status, 200, proposed.text);
  assert.deepEqual((proposed.body.candidates as any[]).map((c) => c.date), [dSun, dSun, dMon]);
  assert.equal(proposed.text.includes('SECRET'), false);
});
