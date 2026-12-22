/**
 * LifeOS v2.0 管理员公告回归测试（自包含临时 SQLite，不触碰真实 data/lifeos.db）
 *
 * 覆盖：
 *  - 管理端权限：普通成员访问 /api/admin/announcements* 一律 403 forbidden；未登录 401；
 *  - 校验：title 必填、kind / display_mode / target_scope 枚举、起止时间窗口（ends_at > starts_at）、JSON 数组归一；
 *  - 管理端 CRUD：创建(201) / 列表排序（pinned DESC, created_at DESC）/ 部分更新 / 软删 / include_deleted；
 *  - 客户端 GET /api/announcements：时间窗过滤、目标 all / role / members 命中、已删不返回、
 *    返回 server_time 与 is_read / is_dismissed；
 *  - 已读 / 关闭：POST read（幂等、dismissed true/false 切换）、POST dismiss（幂等）、404、read_count。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---------------------------------------------------------------------------
// 1) 环境隔离：必须在任何服务端模块被 import 之前设置
// ---------------------------------------------------------------------------
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-announcements-test-'));
const ADMIN_KEY = 'lof_ann_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '公告管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');

type Json = Record<string, any>;

async function call(
  app: any,
  method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE',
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

const iso = (offsetMs: number): string => new Date(Date.now() + offsetMs).toISOString();
const HOUR = 3_600_000;

bootstrapAdmin();
const app = await buildApp();

try {
  const adminRow = findMemberByKey(ADMIN_KEY);
  assert.ok(adminRow, 'bootstrapAdmin 应创建 admin');

  const addB = await call(app, 'POST', '/api/members', ADMIN_KEY, { name: '小满', role: 'member' });
  assert.equal(addB.status, 201, addB.raw);
  const memberBId = String(addB.body.id);
  const memberBKey = String(addB.body.api_key);

  // -------------------------------------------------------------------------
  // 1) 权限：未登录 401；普通成员访问管理端公告 403
  // -------------------------------------------------------------------------
  for (const [method, url, payload] of [
    ['GET', '/api/announcements', undefined],
    ['POST', '/api/announcements/does-not-exist/read', {}],
    ['POST', '/api/announcements/does-not-exist/dismiss', undefined],
  ] as Array<[('GET' | 'POST'), string, unknown]>) {
    const r = await call(app, method, url, undefined, payload);
    assert.equal(r.status, 401, `${method} ${url} 未登录应 401: ${r.raw}`);
  }

  for (const [method, url, payload] of [
    ['GET', '/api/admin/announcements', undefined],
    ['POST', '/api/admin/announcements', { title: '越权公告' }],
    ['PATCH', '/api/admin/announcements/x', { title: '越权修改' }],
    ['DELETE', '/api/admin/announcements/x', undefined],
  ] as Array<[('GET' | 'POST' | 'PATCH' | 'DELETE'), string, unknown]>) {
    const r = await call(app, method, url, memberBKey, payload);
    assert.equal(r.status, 403, `${method} ${url} 普通成员应 403: ${r.raw}`);
    assert.equal(r.body.error, 'forbidden');
  }

  // -------------------------------------------------------------------------
  // 2) 创建校验
  // -------------------------------------------------------------------------
  const invalidPayloads: Array<Record<string, unknown>> = [
    { title: '   ' },
    { title: '坏类型', kind: 'urgent' },
    { title: '坏展示', display_mode: 'toast' },
    { title: '坏范围', target_scope: 'everyone' },
    { title: '坏数组', target_roles_json: '{not-json' },
    { title: '坏数组2', target_roles_json: '{"a":1}' },
    { title: '坏时间', starts_at: 'not-a-date' },
    { title: '窗口倒置', starts_at: iso(HOUR), ends_at: iso(0) },
  ];
  for (const payload of invalidPayloads) {
    const r = await call(app, 'POST', '/api/admin/announcements', ADMIN_KEY, payload);
    assert.equal(r.status, 400, `非法载荷应 400: ${JSON.stringify(payload)} -> ${r.raw}`);
    assert.equal(r.body.error, 'invalid_body');
  }

  // -------------------------------------------------------------------------
  // 3) 管理端 CRUD
  // -------------------------------------------------------------------------
  const create = async (payload: Record<string, unknown>): Promise<Json> => {
    const r = await call(app, 'POST', '/api/admin/announcements', ADMIN_KEY, payload);
    assert.equal(r.status, 201, r.raw);
    assert.equal(r.body.ok, true);
    return r.body.announcement as Json;
  };

  const allInfo = await create({
    title: '欢迎使用新版',
    body: '这是普通信息公告',
    kind: 'info',
    display_mode: 'banner',
    target_scope: 'all',
    dismissible: true,
    pinned: false,
  });
  assert.equal(allInfo.created_by, adminRow!.id);
  assert.equal(allInfo.target_roles_json, '[]');
  assert.equal(allInfo.target_member_ids_json, '[]');
  assert.equal(allInfo.dismissible, 1);
  assert.equal(allInfo.pinned, 0);
  assert.equal(allInfo.deleted_at, null);

  const pinnedImportant = await create({
    title: '重要：今晚维护',
    body: '23:00 升级服务器，预计 10 分钟',
    kind: 'important',
    display_mode: 'popup',
    target_scope: 'all',
    dismissible: false,
    pinned: true,
  });
  assert.equal(pinnedImportant.pinned, 1);
  assert.equal(pinnedImportant.dismissible, 0);
  assert.equal(pinnedImportant.display_mode, 'popup');

  const adminRoleOnly = await create({
    title: '管理员内部通知',
    body: '仅管理员可见',
    kind: 'info',
    display_mode: 'message',
    target_scope: 'role',
    target_roles_json: '["admin"]',
  });
  assert.equal(adminRoleOnly.target_roles_json, '["admin"]');
  assert.deepEqual(adminRoleOnly.target_roles, ['admin']);

  const memberTargeted = await create({
    title: '给小满的提醒',
    body: '记得更新资料',
    kind: 'maintenance',
    display_mode: 'banner',
    target_scope: 'members',
    target_member_ids_json: JSON.stringify([memberBId, memberBId, ' ', 'm-other']),
  });
  assert.deepEqual(memberTargeted.target_member_ids, [memberBId, 'm-other']);

  // 时间窗：未来未开始 / 已结束 / 当前生效（带边界）
  const future = await create({
    title: '未来公告',
    starts_at: iso(HOUR),
    ends_at: iso(2 * HOUR),
  });
  const expired = await create({
    title: '过期公告',
    starts_at: iso(-2 * HOUR),
    ends_at: iso(-HOUR),
  });
  const nowWindow = await create({
    title: '当前窗口公告',
    starts_at: iso(-HOUR),
    ends_at: iso(HOUR),
  });

  // 列表：默认不含已删；pinned DESC 首位；包含未来/过期
  const adminList = await call(app, 'GET', '/api/admin/announcements', ADMIN_KEY);
  assert.equal(adminList.status, 200, adminList.raw);
  const adminRows = adminList.body.announcements as Json[];
  assert.equal(adminRows[0].id, pinnedImportant.id, '置顶公告应排第一');
  assert.ok(adminRows.some((a) => a.id === future.id));
  assert.ok(adminRows.some((a) => a.id === expired.id));
  assert.ok(adminRows.every((a) => typeof a.read_count === 'number'));
  // pinned 降序：第一项 pinned=1，后续 pinned=0
  assert.equal(adminRows[0].pinned, 1);
  assert.ok(adminRows.slice(1).every((a) => a.pinned === 0));

  // 部分更新（保留未传字段）
  const patch1 = await call(app, 'PATCH', `/api/admin/announcements/${String(allInfo.id)}`, ADMIN_KEY, {
    title: '欢迎使用新版（修订）',
    pinned: 1,
  });
  assert.equal(patch1.status, 200, patch1.raw);
  assert.equal(patch1.body.announcement.title, '欢迎使用新版（修订）');
  assert.equal(patch1.body.announcement.pinned, 1);
  assert.equal(patch1.body.announcement.body, '这是普通信息公告', '未传 body 应保持原值');
  assert.equal(patch1.body.announcement.kind, 'info');

  // PATCH 校验：窗口倒置 / 不存在 404
  const patchBad = await call(app, 'PATCH', `/api/admin/announcements/${String(nowWindow.id)}`, ADMIN_KEY, {
    ends_at: iso(-3 * HOUR),
  });
  assert.equal(patchBad.status, 400, patchBad.raw);
  const patchMissing = await call(app, 'PATCH', '/api/admin/announcements/no-such-id', ADMIN_KEY, { title: 'x' });
  assert.equal(patchMissing.status, 404, patchMissing.raw);
  const patchClear = await call(app, 'PATCH', `/api/admin/announcements/${String(nowWindow.id)}`, ADMIN_KEY, {
    ends_at: '',
  });
  assert.equal(patchClear.status, 200, patchClear.raw);
  assert.equal(patchClear.body.announcement.ends_at, null);
  // 恢复窗口，供后续客户端测试
  await call(app, 'PATCH', `/api/admin/announcements/${String(nowWindow.id)}`, ADMIN_KEY, { ends_at: iso(HOUR) });

  // 软删
  const toDelete = await create({ title: '待删除公告', target_scope: 'all' });
  const del = await call(app, 'DELETE', `/api/admin/announcements/${String(toDelete.id)}`, ADMIN_KEY);
  assert.equal(del.status, 200, del.raw);
  assert.equal(del.body.ok, true);
  const delAgain = await call(app, 'DELETE', `/api/admin/announcements/${String(toDelete.id)}`, ADMIN_KEY);
  assert.equal(delAgain.status, 200, delAgain.raw);
  const delMissing = await call(app, 'DELETE', '/api/admin/announcements/no-such-id', ADMIN_KEY);
  assert.equal(delMissing.status, 404, delMissing.raw);

  const afterDelete = await call(app, 'GET', '/api/admin/announcements', ADMIN_KEY);
  assert.ok(!(afterDelete.body.announcements as Json[]).some((a) => a.id === toDelete.id), '默认列表不含已删');
  const withDeleted = await call(app, 'GET', '/api/admin/announcements?include_deleted=1', ADMIN_KEY);
  const deletedRow = (withDeleted.body.announcements as Json[]).find((a) => a.id === toDelete.id);
  assert.ok(deletedRow && typeof deletedRow.deleted_at === 'string', 'include_deleted=1 应包含软删公告');

  // -------------------------------------------------------------------------
  // 4) 客户端时间窗 + 目标范围 + 排序
  // -------------------------------------------------------------------------
  const listAsMember = await call(app, 'GET', '/api/announcements', memberBKey);
  assert.equal(listAsMember.status, 200, listAsMember.raw);
  assert.equal(typeof listAsMember.body.server_time, 'string');
  const memberIds = (listAsMember.body.announcements as Json[]).map((a) => String(a.id));
  assert.ok(memberIds.includes(String(allInfo.id)), '全体公告应对成员可见');
  assert.ok(memberIds.includes(String(pinnedImportant.id)));
  assert.ok(memberIds.includes(String(memberTargeted.id)), '指定成员公告命中');
  assert.ok(memberIds.includes(String(nowWindow.id)), '窗口内公告可见');
  assert.ok(!memberIds.includes(String(adminRoleOnly.id)), 'role=admin 公告普通成员不可见');
  assert.ok(!memberIds.includes(String(future.id)), '未开始公告不可见');
  assert.ok(!memberIds.includes(String(expired.id)), '已过期公告不可见');
  assert.ok(!memberIds.includes(String(toDelete.id)), '已删除公告不可见');

  const listAsAdmin = await call(app, 'GET', '/api/announcements', ADMIN_KEY);
  assert.equal(listAsAdmin.status, 200, listAsAdmin.raw);
  const adminIds = (listAsAdmin.body.announcements as Json[]).map((a) => String(a.id));
  assert.ok(adminIds.includes(String(adminRoleOnly.id)), 'role=admin 命中管理员');
  assert.ok(!adminIds.includes(String(memberTargeted.id)), '指定成员公告不命中管理员');

  // 客户端排序：pinned DESC
  const first = (listAsMember.body.announcements as Json[])[0];
  assert.equal(first.pinned, 1);
  assert.equal(first.id, pinnedImportant.id);
  assert.equal(first.is_read, false);
  assert.equal(first.is_dismissed, false);
  assert.equal(first.read_at, null);
  assert.equal(first.dismissed_at, null);

  // -------------------------------------------------------------------------
  // 5) 已读 / 已关闭（幂等、切换、404、read_count）
  // -------------------------------------------------------------------------
  const read1 = await call(app, 'POST', `/api/announcements/${String(allInfo.id)}/read`, memberBKey, {});
  assert.equal(read1.status, 200, read1.raw);
  assert.equal(read1.body.is_read, true);
  assert.equal(read1.body.is_dismissed, false);
  assert.equal(typeof read1.body.read_at, 'string');
  assert.equal(read1.body.dismissed_at, null);

  const read2 = await call(app, 'POST', `/api/announcements/${String(allInfo.id)}/read`, memberBKey, {});
  assert.equal(read2.status, 200, read2.raw);
  assert.equal(read2.body.is_read, true);
  assert.equal(read2.body.is_dismissed, false);

  const readDismiss = await call(app, 'POST', `/api/announcements/${String(allInfo.id)}/read`, memberBKey, {
    dismissed: true,
  });
  assert.equal(readDismiss.status, 200, readDismiss.raw);
  assert.equal(readDismiss.body.is_dismissed, true);
  assert.equal(typeof readDismiss.body.dismissed_at, 'string');

  // dismissed:false 应清除关闭状态
  const undismiss = await call(app, 'POST', `/api/announcements/${String(allInfo.id)}/read`, memberBKey, {
    dismissed: false,
  });
  assert.equal(undismiss.status, 200, undismiss.raw);
  assert.equal(undismiss.body.is_dismissed, false);
  assert.equal(undismiss.body.dismissed_at, null);

  // dismiss 接口：幂等，且已读
  const dis1 = await call(app, 'POST', `/api/announcements/${String(pinnedImportant.id)}/dismiss`, memberBKey);
  assert.equal(dis1.status, 200, dis1.raw);
  assert.equal(dis1.body.is_read, true);
  assert.equal(dis1.body.is_dismissed, true);
  const dis2 = await call(app, 'POST', `/api/announcements/${String(pinnedImportant.id)}/dismiss`, memberBKey);
  assert.equal(dis2.status, 200, dis2.raw);
  assert.equal(dis2.body.is_dismissed, true);
  assert.equal(dis2.body.dismissed_at, dis1.body.dismissed_at, '重复 dismiss 幂等，不改变 dismissed_at');

  // 客户端列表反映状态（含不同成员隔离）
  const listAfter = await call(app, 'GET', '/api/announcements', memberBKey);
  const rowsAfter = listAfter.body.announcements as Json[];
  const allInfoRow = rowsAfter.find((a) => a.id === allInfo.id)!;
  assert.equal(allInfoRow.is_read, true);
  assert.equal(allInfoRow.is_dismissed, false);
  const pinnedRow = rowsAfter.find((a) => a.id === pinnedImportant.id)!;
  assert.equal(pinnedRow.is_read, true);
  assert.equal(pinnedRow.is_dismissed, true);

  const adminListAfter = await call(app, 'GET', '/api/announcements', ADMIN_KEY);
  const adminPinned = (adminListAfter.body.announcements as Json[]).find((a) => a.id === pinnedImportant.id)!;
  assert.equal(adminPinned.is_read, false, '成员已读不应影响管理员状态');

  // read_count：小满读/关闭了 2 条不同公告 → 各自 read_count >= 1
  const adminRowsAfter = await call(app, 'GET', '/api/admin/announcements', ADMIN_KEY);
  const adminAllInfo = (adminRowsAfter.body.announcements as Json[]).find((a) => a.id === allInfo.id)!;
  const adminPinnedRow = (adminRowsAfter.body.announcements as Json[]).find((a) => a.id === pinnedImportant.id)!;
  assert.ok(Number(adminAllInfo.read_count) >= 1, 'read_count 应统计已读人数');
  assert.ok(Number(adminPinnedRow.read_count) >= 1);

  // 不存在 / 已删除公告 → 404
  const readMissing = await call(app, 'POST', '/api/announcements/no-such-id/read', memberBKey, {});
  assert.equal(readMissing.status, 404, readMissing.raw);
  const dismissMissing = await call(app, 'POST', '/api/announcements/no-such-id/dismiss', memberBKey);
  assert.equal(dismissMissing.status, 404, dismissMissing.raw);
  const readDeleted = await call(app, 'POST', `/api/announcements/${String(toDelete.id)}/read`, memberBKey, {});
  assert.equal(readDeleted.status, 404, readDeleted.raw);

  // 临时 DB 断言（防止误写真实库）
  const dbPath = String(getDb().name ?? '');
  assert.ok(dbPath.includes('lifeos-announcements-test-'), `必须使用临时 DB：${dbPath}`);
} finally {
  await app.close();
  closeDb();
}

test.after(() => {
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});
