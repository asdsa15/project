/**
 * LifeOS v2.0 验收脚本：npx tsx scripts/check-announcements.mts
 *
 * 覆盖（方案 §4.5.7 D 管理员公告）：
 *  - 管理员 CRUD：创建 / 列表（pinned 优先）/ 更新 / 软删 / include_deleted；
 *  - 权限：普通成员访问 /api/admin/announcements* 返回 403；
 *  - 客户端：时间窗过滤、目标 all / role / members、已读 / 关闭幂等与状态回传；
 *  - 校验：title 必填、时间窗口倒置 400。
 *
 * 全程使用 mkdtempSync 创建的临时 SQLite 文件，绝不触碰真实 server/data/lifeos.db。
 */
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-announcements-'));
process.env['DB_PATH'] = join(tmp, 'ann.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-ann-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb } = await import('../src/db/index.js');

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

let app: any; // eslint-disable-line @typescript-eslint/no-explicit-any
const J = (s: string): any => {
  try {
    return JSON.parse(s);
  } catch {
    return null;
  }
}; // eslint-disable-line @typescript-eslint/no-explicit-any

const req = async (method: string, url: string, key?: string, payload?: unknown) => {
  const headers: Record<string, string> = {};
  if (key) headers['x-api-key'] = key;
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload } : {}) });
  return { status: res.statusCode, body: J(res.body) ?? {} };
};
const iso = (ms: number): string => new Date(Date.now() + ms).toISOString();
const HOUR = 3_600_000;

try {
  bootstrapAdmin();
  app = await buildApp();
  const adminKey = process.env['LIFEOS_ADMIN_KEY']!;

  const createdMember = await req('POST', '/api/members', adminKey, { name: '成员乙', role: 'member' });
  expect('管理员创建普通成员', createdMember.status === 201, JSON.stringify(createdMember.body));
  const memberId = String(createdMember.body?.id ?? '');
  const memberKey = String(createdMember.body?.api_key ?? '');

  // 权限
  const forbidden = await req('GET', '/api/admin/announcements', memberKey);
  expect('普通成员访问管理端公告返回 403', forbidden.status === 403 && forbidden.body?.error === 'forbidden', JSON.stringify(forbidden.body));

  // 校验
  const bad = await req('POST', '/api/admin/announcements', adminKey, { title: '' });
  expect('空标题返回 400', bad.status === 400, JSON.stringify(bad.body));
  const badWindow = await req('POST', '/api/admin/announcements', adminKey, {
    title: '窗口倒置',
    starts_at: iso(HOUR),
    ends_at: iso(0),
  });
  expect('结束早于开始返回 400', badWindow.status === 400, JSON.stringify(badWindow.body));

  // CRUD
  const normal = await req('POST', '/api/admin/announcements', adminKey, {
    title: '系统公告',
    body: '欢迎使用',
    kind: 'info',
    display_mode: 'banner',
    target_scope: 'all',
  });
  expect('创建全体公告 201', normal.status === 201 && !!normal.body?.announcement?.id, JSON.stringify(normal.body));
  const normalId = String(normal.body?.announcement?.id ?? '');

  const pinned = await req('POST', '/api/admin/announcements', adminKey, {
    title: '维护通知',
    body: '今晚升级',
    kind: 'maintenance',
    display_mode: 'banner',
    target_scope: 'all',
    pinned: true,
  });
  const pinnedId = String(pinned.body?.announcement?.id ?? '');

  const roleOnly = await req('POST', '/api/admin/announcements', adminKey, {
    title: '管理员内部',
    target_scope: 'role',
    target_roles_json: '["admin"]',
  });
  const roleOnlyId = String(roleOnly.body?.announcement?.id ?? '');

  const memberOnly = await req('POST', '/api/admin/announcements', adminKey, {
    title: '成员专属',
    target_scope: 'members',
    target_member_ids_json: JSON.stringify([memberId]),
  });
  const memberOnlyId = String(memberOnly.body?.announcement?.id ?? '');

  const future = await req('POST', '/api/admin/announcements', adminKey, {
    title: '未来公告',
    starts_at: iso(HOUR),
    ends_at: iso(2 * HOUR),
  });
  const expired = await req('POST', '/api/admin/announcements', adminKey, {
    title: '过期公告',
    ends_at: iso(-HOUR),
  });

  const list = await req('GET', '/api/admin/announcements', adminKey);
  const listRows: any[] = list.body?.announcements ?? [];
  expect('管理端列表返回全部公告', list.status === 200 && listRows.length >= 6 && listRows.some((a) => a.id === String(future.body?.announcement?.id)) && listRows.some((a) => a.id === String(expired.body?.announcement?.id)), `count=${listRows.length}`);
  expect('管理端列表置顶优先', listRows[0]?.id === pinnedId && listRows[0]?.pinned === 1, `first=${listRows[0]?.id}`);

  const patch = await req('PATCH', `/api/admin/announcements/${normalId}`, adminKey, { title: '系统公告（修订）', pinned: true });
  expect('更新公告字段并保留未传字段', patch.status === 200 && patch.body?.announcement?.title === '系统公告（修订）' && patch.body?.announcement?.body === '欢迎使用', JSON.stringify(patch.body));

  const del = await req('DELETE', `/api/admin/announcements/${normalId}`, adminKey);
  expect('软删公告', del.status === 200 && del.body?.ok === true, JSON.stringify(del.body));
  const listAfterDel = await req('GET', '/api/admin/announcements', adminKey);
  const rowsAfterDel: any[] = listAfterDel.body?.announcements ?? [];
  expect('默认列表不含已删', !rowsAfterDel.some((a) => a.id === normalId));
  const withDeleted = await req('GET', '/api/admin/announcements?include_deleted=1', adminKey);
  const rowsWithDeleted: any[] = withDeleted.body?.announcements ?? [];
  expect('include_deleted=1 含软删', rowsWithDeleted.some((a) => a.id === normalId && !!a.deleted_at));

  // 客户端
  const client = await req('GET', '/api/announcements', memberKey);
  const clientRows: any[] = client.body?.announcements ?? [];
  const ids = clientRows.map((a) => String(a.id));
  expect('客户端返回 server_time', client.status === 200 && typeof client.body?.server_time === 'string');
  expect('全体公告命中普通成员', ids.includes(pinnedId) && ids.includes(memberOnlyId));
  expect('role=admin 不对普通成员展示', !ids.includes(roleOnlyId));
  expect('未来/过期/已删公告不返回', !ids.includes(String(future.body?.announcement?.id)) && !ids.includes(String(expired.body?.announcement?.id)) && !ids.includes(normalId));
  expect('客户端置顶优先', clientRows[0]?.id === pinnedId);

  const adminClient = await req('GET', '/api/announcements', adminKey);
  const adminClientRows: any[] = adminClient.body?.announcements ?? [];
  const adminClientIds = adminClientRows.map((a) => String(a.id));
  expect('role=admin 命中管理员', adminClientIds.includes(roleOnlyId) && !adminClientIds.includes(memberOnlyId));

  // 已读 / 关闭
  const read1 = await req('POST', `/api/announcements/${pinnedId}/read`, memberKey, {});
  expect('标记已读', read1.status === 200 && read1.body?.is_read === true && read1.body?.is_dismissed === false, JSON.stringify(read1.body));
  const read2 = await req('POST', `/api/announcements/${pinnedId}/read`, memberKey, {});
  expect('重复标记已读幂等', read2.status === 200 && read2.body?.is_read === true);
  const dismiss = await req('POST', `/api/announcements/${memberOnlyId}/dismiss`, memberKey);
  expect('关闭公告', dismiss.status === 200 && dismiss.body?.is_dismissed === true && dismiss.body?.is_read === true, JSON.stringify(dismiss.body));
  const dismiss2 = await req('POST', `/api/announcements/${memberOnlyId}/dismiss`, memberKey);
  expect('重复关闭幂等', dismiss2.status === 200 && dismiss2.body?.dismissed_at === dismiss.body?.dismissed_at);
  const clientAfter = await req('GET', '/api/announcements', memberKey);
  const pinnedAfter = (clientAfter.body?.announcements ?? []).find((a: any) => a.id === pinnedId);
  const memberAfter = (clientAfter.body?.announcements ?? []).find((a: any) => a.id === memberOnlyId);
  expect('客户端状态回传已读/已关闭', pinnedAfter?.is_read === true && pinnedAfter?.is_dismissed === false && memberAfter?.is_dismissed === true);
  const missingRead = await req('POST', '/api/announcements/no-such-id/read', memberKey, {});
  expect('不存在公告标记已读返回 404', missingRead.status === 404);
} catch (e) {
  expect('脚本执行无异常', false, e instanceof Error ? e.message : String(e));
} finally {
  if (app) await app.close();
  closeDb();
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}

const failed = checks.filter((c) => !c.ok);
console.log(`\n共 ${checks.length} 项，通过 ${checks.length - failed.length}，失败 ${failed.length}`);
if (failed.length > 0) process.exit(1);
