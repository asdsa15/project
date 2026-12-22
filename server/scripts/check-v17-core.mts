/**
 * LifeOS v1.7 服务端资源契约回归：npx tsx scripts/check-v17-core.mts
 * 覆盖 CONTRACT.md「一、服务端资源契约」：
 *  - messages：seq 递增 / created_at ASC,id ASC / 置顶不改时间线不改作者 / 非 owner 只能置顶 / 非 owner 不得清空 content / 删除仅 owner/admin / 改名不影响历史
 *  - trips：插入绑定 owner / self 对所有人不可见（含 admin）/ family 全员可见 / rev 409 带 row / 仅 owner/admin/legacy 可编辑 / companion 同步与退出
 *  - trip-participants、trip-memories：list/sync/softDelete/restore 跟随父行程可见性
 *  - homework / shift-templates / shift-exceptions 可写可同步；member-settings.home_json；task-handoffs generic 写入被拒、shared 可读
 */
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-v17-core-'));
process.env['DB_PATH'] = join(tmp, 'v17-core.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-v17-core-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '我';
process.env['RATE_LIMIT_PER_MIN'] = '100000';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: unknown): void {
  const d = detail === undefined ? '' : typeof detail === 'string' ? detail : JSON.stringify(detail);
  checks.push({ name, ok: cond, detail: cond ? undefined : d });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + d}`);
}

const ADMIN = 'admin-key-for-v17-core-check-0123456789abcdef';
const H = { 'x-api-key': ADMIN };
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;

type Json = Record<string, any>;
const call = async (method: string, url: string, payload?: unknown, headers: Record<string, string> = H) => {
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as any } : {}) });
  let body: any = null;
  try { body = res.body ? res.json() : null; } catch { body = res.body; }
  return { status: res.statusCode, body: body as Json, raw: res };
};
const get = (url: string, headers = H) => call('GET', url, undefined, headers);
const put = (url: string, payload: unknown, headers = H) => call('PUT', url, payload, headers);
const del = (url: string, headers = H) => call('DELETE', url, undefined, headers);
const post = (url: string, payload: unknown = {}, headers = H) => call('POST', url, payload, headers);
const list = (url: string, headers = H) => get(url, headers);
const rows = (r: { body: Json }) => ((r.body?.rows ?? []) as Json[]);
const ids = (r: { body: Json }) => rows(r).map((x) => String(x['id'] ?? `${x['trip_id']}|${x['member_id']}`));
const dbRow = (table: string, where: string, ...params: unknown[]) =>
  db.prepare(`SELECT * FROM ${table} WHERE ${where}`).get(...params) as Json | undefined;

// ---------- 成员：bob（普通成员）、carol（普通成员） ----------
const bobCreate = await post('/api/members', { name: '小明', role: 'member' });
const bob = { id: String(bobCreate.body.id), key: String(bobCreate.body.api_key) };
const HB = { 'x-api-key': bob.key };
const carolCreate = await post('/api/members', { name: '小红', role: 'member' });
const carol = { id: String(carolCreate.body.id), key: String(carolCreate.body.api_key) };
const HC = { 'x-api-key': carol.key };
expect('准备：创建 bob/carol 两个普通成员', bobCreate.status === 201 && !!bob.id && carolCreate.status === 201 && !!carol.id, { bob: bobCreate.status, carol: carolCreate.status });

// ============================================================
// 1. messages
// ============================================================
const m1 = await put('/api/messages', {
  id: 'msg-a', content: '第一条', author_name: '伪造作者', owner_id: bob.id, seq: 999, created_at: '2000-01-01T00:00:00.000Z', is_pinned: 0,
});
expect('messages：管理员新建 201', m1.status === 201 && m1.body.action === 'inserted', { s: m1.status, b: m1.body });
const r1 = m1.body.row as Json;
expect('messages：创建时 owner_id/author_name/seq/created_at 由服务端绑定（忽略客户端伪造）',
  r1?.['owner_id'] === adminId && r1?.['author_name'] === '我' && r1?.['seq'] === 1 && r1?.['created_at'] !== '2000-01-01T00:00:00.000Z',
  r1);

const bobMsgRes = await put('/api/messages', { content: 'Bob 的消息（服务端生成 id）' }, HB);
const bobMsgId = String(bobMsgRes.body?.id ?? '');
const bobRow = bobMsgRes.body?.row as Json;
expect('messages：无 id 新建由服务端生成 UUID，并绑定 bob 作者/owner',
  bobMsgRes.status === 201 && /^[0-9a-f-]{36}$/.test(bobMsgId) && bobRow?.['owner_id'] === bob.id && bobRow?.['author_name'] === '小明',
  { s: bobMsgRes.status, id: bobMsgId, row: bobRow });

const m3 = await put('/api/messages', { id: 'msg-c', content: '第三条' });
const r3 = m3.body.row as Json;
expect('messages：seq 单调递增（1 < 2 < 3）', r1?.['seq'] === 1 && bobRow?.['seq'] === 2 && r3?.['seq'] === 3, { a: r1?.['seq'], b: bobRow?.['seq'], c: r3?.['seq'] });

// 固定 created_at 以验证排序：bobMsg 09:00，msg-a 10:00，msg-c 10:00（同一时刻按 id ASC）
db.prepare(`UPDATE family_messages SET created_at = ? WHERE id = ?`).run('2026-01-01T09:00:00.000Z', bobMsgId);
const MSG_A_CREATED = '2026-01-01T10:00:00.000Z';
db.prepare(`UPDATE family_messages SET created_at = ? WHERE id = ?`).run(MSG_A_CREATED, 'msg-a');
db.prepare(`UPDATE family_messages SET created_at = ? WHERE id = ?`).run('2026-01-01T10:00:00.000Z', 'msg-c');
const msgBefore = await list('/api/messages');
expect('messages：orderBy created_at ASC, id ASC（同一时刻按 id 升序）',
  JSON.stringify(ids(msgBefore)) === JSON.stringify([bobMsgId, 'msg-a', 'msg-c']), ids(msgBefore));

// 非 owner 置顶
const pinByBob = await put('/api/messages', { id: 'msg-a', is_pinned: 1 }, HB);
const pinRow = pinByBob.body.row as Json;
expect('messages：非 owner(bob) 可置顶 msg-a → 200，写 pinned_by=bob、pinned_at 非空',
  pinByBob.status === 200 && Number(pinRow?.['is_pinned']) === 1 && pinRow?.['pinned_by'] === bob.id && !!pinRow?.['pinned_at'], { s: pinByBob.status, row: pinRow });
expect('messages：非 owner 置顶后作者/owner/content/created_at/seq 不变（仍为原作者“我”）',
  pinRow?.['author_name'] === '我' && pinRow?.['owner_id'] === adminId && pinRow?.['content'] === '第一条' &&
  pinRow?.['created_at'] === MSG_A_CREATED && pinRow?.['seq'] === 1 && pinRow?.['edited_at'] === null,
  pinRow);
const msgAfterPin = await list('/api/messages');
expect('messages：置顶不改变时间线（仍按 created_at ASC, id ASC）',
  JSON.stringify(ids(msgAfterPin)) === JSON.stringify([bobMsgId, 'msg-a', 'msg-c']), ids(msgAfterPin));

// 非 owner 不得改 content / image_url，不得清空 content，不得删除
const editByBob = await put('/api/messages', { id: 'msg-a', content: '篡改' }, HB);
expect('messages：非 owner 修改 content → 403', editByBob.status === 403, { s: editByBob.status, b: editByBob.body });
const clearByBob = await put('/api/messages', { id: 'msg-a', is_pinned: 1, content: '' }, HB);
expect('messages：非 owner 置顶时夹带 content:"" 清空 → 403，内容仍保留', clearByBob.status === 403 && dbRow('family_messages', 'id = ?', 'msg-a')?.['content'] === '第一条', { s: clearByBob.status });
const clearNullByBob = await put('/api/messages', { id: 'msg-a', is_pinned: 1, content: null }, HB);
expect('messages：非 owner 置顶时夹带 content:null → 403', clearNullByBob.status === 403, clearNullByBob.status);
const imgByBob = await put('/api/messages', { id: 'msg-a', is_pinned: 1, image_url: 'http://evil' }, HB);
expect('messages：非 owner 置顶时夹带 image_url → 403', imgByBob.status === 403, imgByBob.status);
const delByBob = await del('/api/messages/msg-a', HB);
expect('messages：非 owner(bob) 删除他人消息 → 403，行仍存在', delByBob.status === 403 && !!dbRow('family_messages', 'id = ? AND deleted_at IS NULL', 'msg-a'), delByBob.status);

// 权限优先级：非 owner 不能通过正确 rev 等绕过；owner/admin 可改
const editByAdmin = await put('/api/messages', { id: 'msg-a', content: '第一条（管理员编辑）' });
const editRow = editByAdmin.body.row as Json;
expect('messages：owner 可改 content → edited_at 写入，作者/seq/created_at 不变',
  editByAdmin.status === 200 && editRow?.['content'] === '第一条（管理员编辑）' && !!editRow?.['edited_at'] &&
  editRow?.['author_name'] === '我' && editRow?.['seq'] === 1 && editRow?.['created_at'] === MSG_A_CREATED,
  { s: editByAdmin.status, row: editRow });
expect('messages：编辑内容不清除置顶状态与 pinned_by', Number(editRow?.['is_pinned']) === 1 && editRow?.['pinned_by'] === bob.id, editRow);

// 非 owner 取消置顶（置顶字段仅操作人写）
const unpinByBob = await put('/api/messages', { id: 'msg-a', is_pinned: 0 }, HB);
expect('messages：非 owner 取消置顶 → pinned_by/pinned_at 清空，content 不变',
  unpinByBob.status === 200 && Number(unpinByBob.body.row?.['is_pinned']) === 0 && unpinByBob.body.row?.['pinned_by'] === null && unpinByBob.body.row?.['pinned_at'] === null && unpinByBob.body.row?.['content'] === '第一条（管理员编辑）',
  unpinByBob.body?.row);

// 他人消息置顶也记录实际操作人：admin 置顶 bob 的消息
const pinByAdmin = await put('/api/messages', { id: bobMsgId, is_pinned: 1 });
expect('messages：admin 置顶 bob 的消息 → pinned_by=admin、作者仍是 bob',
  pinByAdmin.status === 200 && pinByAdmin.body.row?.['pinned_by'] === adminId && pinByAdmin.body.row?.['author_name'] === '小明' && pinByAdmin.body.row?.['owner_id'] === bob.id,
  pinByAdmin.body?.row);

// sync 批量：非 owner 改内容失败；owner 改置顶成功
const msgSync = await post('/api/messages/sync', { rows: [{ id: 'msg-a', content: '批量篡改' }, { id: bobMsgId, content: 'Bob 同步编辑自己的消息' }] }, HB);
const bobMsgAfterSync = (await get('/api/messages', HB)).body.rows.find((x: Json) => x['id'] === bobMsgId);
expect('messages/sync：非 owner 改他人内容项 ok:false code=forbidden（原内容不变）；owner 改自己的消息 ok:true 且 edited_at 写入',
  msgSync.status === 200 && msgSync.body.results?.[0]?.ok === false && msgSync.body.results?.[0]?.code === 'forbidden' &&
  msgSync.body.results?.[1]?.ok === true && dbRow('family_messages', 'id = ?', 'msg-a')?.['content'] === '第一条（管理员编辑）' &&
  bobMsgAfterSync?.['content'] === 'Bob 同步编辑自己的消息' && !!bobMsgAfterSync?.['edited_at'] && bobMsgAfterSync?.['author_name'] === '小明',
  { sync: msgSync.body, bobMsgAfterSync });

// 改名不影响历史作者
const rename = await call('PATCH', `/api/members/${adminId}`, { name: '我改名' });
const oldAfterRename = await get('/api/messages?limit=2000');
const oldMsgAfterRename = rows(oldAfterRename).find((x) => x['id'] === 'msg-a');
expect('messages：owner 改名后历史消息 author_name 仍为旧名“我”', rename.status === 200 && oldMsgAfterRename?.['author_name'] === '我', oldMsgAfterRename);
const m4 = await put('/api/messages', { id: 'msg-d', content: '改名后新消息' });
expect('messages：改名后新消息 author_name 绑定新名“我改名”', m4.status === 201 && m4.body.row?.['author_name'] === '我改名', m4.body?.row);
const seqD = Number(m4.body.row?.['seq'] ?? 0);
expect('messages：seq 继续递增（改名新消息 seq=4）', seqD === 4, seqD);

// 删除仅 owner/admin
const delByOwner = await del('/api/messages/msg-d');
expect('messages：owner 删除自己的消息 → 200，活跃列表不再包含', delByOwner.status === 200 && !ids(await list('/api/messages')).includes('msg-d'), delByOwner.body);
const delBobByCarol = await del(`/api/messages/${bobMsgId}`, HC);
expect('messages：非作者非管理员(carol) 删除 bob 消息 → 403', delBobByCarol.status === 403, delBobByCarol.status);
const delBobByAdmin = await del(`/api/messages/${bobMsgId}`);
expect('messages：admin 可删除任意消息（含 bob 的）→ 200', delBobByAdmin.status === 200 && !ids(await list('/api/messages')).includes(bobMsgId), delBobByAdmin.status);
const delBobSelf = await del('/api/messages/msg-a', HB);
expect('messages：bob 删除管理员消息仍 403', delBobSelf.status === 403, delBobSelf.status);
const m5 = await put('/api/messages', { content: '第五条' });
expect('messages：删除后 seq 仍单调递增（不回收）', m5.status === 201 && Number(m5.body.row?.['seq']) === 5, m5.body?.row?.seq);

// ============================================================
// 2. trips
// ============================================================
const badCompanion = await put('/api/trips', {
  id: 'trip-bad', city_name: '无效', start_date: '2026-10-01', companion_ids_json: JSON.stringify([adminId, 'ghost-member']),
});
expect('trips：companion_ids_json 含不存在成员 → 400', badCompanion.status === 400, { s: badCompanion.status, b: badCompanion.body });

const tripFam = await put('/api/trips', {
  id: 'trip-fam', city_name: '杭州', start_date: '2026-10-01', end_date: '2026-10-03', notes: '家庭旅行',
  companion_ids_json: JSON.stringify([adminId, bob.id]), owner_id: bob.id, rev: 9, visibility: 'family',
});
const tf = tripFam.body.row as Json;
expect('trips：新建 201，owner_id 强制=当前成员(admin)，rev=1，visibility=family',
  tripFam.status === 201 && tf?.['owner_id'] === adminId && Number(tf?.['rev']) === 1 && tf?.['visibility'] === 'family', { s: tripFam.status, row: tf });
expect('trips：companion_ids_json 规范化为 JSON 字符串数组', typeof tf?.['companion_ids_json'] === 'string' && JSON.stringify(JSON.parse(tf['companion_ids_json'])) === JSON.stringify([adminId, bob.id]), tf?.['companion_ids_json']);
const pAfterCreate = await list('/api/trip-participants');
const famParts = rows(pAfterCreate).filter((x) => x['trip_id'] === 'trip-fam');
expect('trips：companion_ids_json 同步创建 trip_participants（2 行，confirmed/hidden=0/updated_by=admin，未删除）',
  famParts.length === 2 && famParts.every((p) => p['status'] === 'confirmed' && Number(p['hidden']) === 0 && p['updated_by'] === adminId && p['deleted_at'] === null) &&
  JSON.stringify(famParts.map((p) => p['member_id']).sort()) === JSON.stringify([adminId, bob.id].sort()),
  famParts);

const bobSeesFam = await get('/api/trips/trip-fam', HB);
expect('trips：family 行程对普通成员 bob 可见（GET 200、列表含）', bobSeesFam.status === 200 && ids(await list('/api/trips', HB)).includes('trip-fam'), bobSeesFam.status);

// self 行程：bob 创建，家人 + admin 不可见
const tripSelf = await put('/api/trips', {
  id: 'trip-self', city_name: '秘密基地', start_date: '2026-10-02', visibility: 'self', companion_ids_json: [bob.id],
}, HB);
const ts = tripSelf.body.row as Json;
expect('trips：bob 新建 self 行程 201（companion 接受 JSON 数组）owner=bob/rev=1/visibility=self',
  tripSelf.status === 201 && ts?.['owner_id'] === bob.id && ts?.['visibility'] === 'self' && Number(ts?.['rev']) === 1 && ts?.['companion_ids_json'] === JSON.stringify([bob.id]),
  { s: tripSelf.status, row: ts, b: tripSelf.body });
const memSelf = await put('/api/trip-memories', { id: 'mem-self', trip_id: 'trip-self', content: '秘密回忆', owner_id: adminId }, HB);
expect('trip-memories：bob 在 self 行程下新建回忆 201，owner_id 强制=bob', memSelf.status === 201 && memSelf.body.row?.['owner_id'] === bob.id, { s: memSelf.status, row: memSelf.body?.row });

const adminTripSelf = await get('/api/trips/trip-self');
const adminListTrips = await list('/api/trips');
expect('trips：self 行程对 admin 也不可见（GET 404、列表不含）',
  adminTripSelf.status === 404 && !ids(adminListTrips).includes('trip-self') && !ids(adminListTrips).includes('mem-none'), { get: adminTripSelf.status, ids: ids(adminListTrips) });
const adminMemList = await list('/api/trip-memories');
const adminMemGet = await get('/api/trip-memories/mem-self');
expect('trip-memories：list 跟随父行程可见性（admin 看不到 self 行程下的回忆，GET 404）',
  adminMemList.status === 200 && !ids(adminMemList).includes('mem-self') && adminMemGet.status === 404, { list: ids(adminMemList), get: adminMemGet.status });
const adminParts = await list('/api/trip-participants');
expect('trip-participants：list 跟随父行程可见性（admin 看不到 self 行程的同行行）',
  adminParts.status === 200 && rows(adminParts).every((p) => p['trip_id'] !== 'trip-self'), rows(adminParts).filter((p) => p['trip_id'] === 'trip-self'));
const adminEditSelfTrip = await put('/api/trips', { id: 'trip-self', notes: 'admin 改', rev: 1 });
const adminEditSelfMem = await put('/api/trip-memories', { id: 'mem-self', content: 'admin 改' });
const adminDelSelfTrip = await del('/api/trips/trip-self');
const adminRestoreSelfTrip = await post('/api/trips/trip-self/restore');
expect('trips/trip-memories：admin 对他人 self 行程/回忆的改、删、恢复一律不可见（404）',
  adminEditSelfTrip.status === 404 && adminEditSelfMem.status === 404 && adminDelSelfTrip.status === 404 && adminRestoreSelfTrip.status === 404,
  { e: adminEditSelfTrip.status, em: adminEditSelfMem.status, d: adminDelSelfTrip.status, r: adminRestoreSelfTrip.status });
const adminAddPartSelf = await put('/api/trip-participants', { trip_id: 'trip-self', member_id: carol.id, status: 'confirmed' });
const adminSyncMemSelf = await post('/api/trip-memories/sync', { rows: [{ id: 'mem-self', content: 'sync 篡改' }] });
expect('trip-memories/sync：不可见父行程的回忆项 ok:false（404），原内容不变',
  adminSyncMemSelf.status === 200 && adminSyncMemSelf.body.results?.[0]?.ok === false && adminSyncMemSelf.body.results?.[0]?.code === 'not_found' && dbRow('trip_memories', 'id = ?', 'mem-self')?.['content'] === '秘密回忆',
  adminSyncMemSelf.body);
expect('trip-participants：admin 也不能向他人的 self 行程写同行行（403）', adminAddPartSelf.status === 403, adminAddPartSelf.status);
const bobSeesSelf = await get('/api/trips/trip-self', HB);
expect('trips：bob 自己可见 self 行程（GET 200、回忆/同行列表含）',
  bobSeesSelf.status === 200 && ids(await list('/api/trip-memories'.replace('_', '-'), HB)).includes('mem-self') && ids(await list('/api/trip-participants', HB)).includes('trip-self|' + bob.id),
  { s: bobSeesSelf.status });

// admin 自建 self 行程 + 回忆，bob/carol 不可见
const tripAdminSelf = await put('/api/trips', { id: 'trip-admin-self', city_name: '管理员私密', start_date: '2026-10-04', visibility: 'self' });
const memAdminSelf = await put('/api/trip-memories', { id: 'mem-admin-self', trip_id: 'trip-admin-self', content: '管理员秘密' });
const bobSeesAdminSelf = await get('/api/trips/trip-admin-self', HB);
const carolMemList = await list('/api/trip-memories', HC);
expect('trips：admin 的 self 行程对 bob/carol 不可见（GET 404、回忆/同行列表不含）',
  tripAdminSelf.status === 201 && memAdminSelf.status === 201 && bobSeesAdminSelf.status === 404 &&
  !ids(carolMemList).includes('mem-admin-self') && !ids(await list('/api/trip-memories', HB)).includes('mem-admin-self') &&
  rows(await list('/api/trip-participants', HB)).every((p) => p['trip_id'] !== 'trip-admin-self'),
  { ts: tripAdminSelf.status, ms: memAdminSelf.status, get: bobSeesAdminSelf.status });
expect('trips：admin 的 self 行程对自己可见（回忆列表含 mem-admin-self）', ids(await list('/api/trip-memories')).includes('mem-admin-self'), ids(await list('/api/trip-memories')));

// rev 乐观锁
const famEdit = await put('/api/trips', { id: 'trip-fam', notes: '改备注', rev: 1 });
expect('trips：owner 携带正确 rev=1 编辑 → 200，rev 自增为 2，owner/visibility/companions 保持',
  famEdit.status === 200 && Number(famEdit.body.row?.['rev']) === 2 && famEdit.body.row?.['owner_id'] === adminId && famEdit.body.row?.['visibility'] === 'family' &&
  JSON.stringify(JSON.parse(famEdit.body.row?.['companion_ids_json'] ?? '[]')) === JSON.stringify([adminId, bob.id]),
  { s: famEdit.status, row: famEdit.body?.row });
const staleEdit = await put('/api/trips', { id: 'trip-fam', notes: '过期写', rev: 1 });
expect('trips：rev 不一致 → 409 code=rev_conflict 且带最新 row(rev=2)，notes 未被覆盖',
  staleEdit.status === 409 && staleEdit.body?.error === 'rev_conflict' && Number(staleEdit.body?.row?.['rev']) === 2 && staleEdit.body?.row?.['id'] === 'trip-fam' && dbRow('trips', 'id = ?', 'trip-fam')?.['notes'] === '改备注',
  { s: staleEdit.status, b: staleEdit.body });
const staleSync = await post('/api/trips/sync', { rows: [{ id: 'trip-fam', notes: '批量过期写', rev: 1 }] });
expect('trips/sync：rev 冲突项 ok:false code=rev_conflict，附 row.rev=2',
  staleSync.status === 200 && staleSync.body.results?.[0]?.ok === false && staleSync.body.results?.[0]?.code === 'rev_conflict' && Number(staleSync.body.results?.[0]?.row?.['rev']) === 2,
  staleSync.body);

// 非 owner 改 family 行程 → 403（即使 rev 正确）
const bobOwnFam = await put('/api/trips', { id: 'trip-bobfam', city_name: '苏州', start_date: '2026-10-05', companion_ids_json: JSON.stringify([bob.id]) }, HB);
expect('trips：bob 新建 family 行程 201（owner=bob, rev=1）', bobOwnFam.status === 201 && bobOwnFam.body.row?.['owner_id'] === bob.id && bobOwnFam.body.row?.['visibility'] === 'family' && Number(bobOwnFam.body.row?.['rev']) === 1, bobOwnFam.body?.row);
const nonOwnerEdit = await put('/api/trips', { id: 'trip-bobfam', notes: 'carol 改', rev: 1 }, HC);
const nonOwnerAdminless = await put('/api/trips', { id: 'trip-fam', notes: 'bob 改管理员行程', rev: 2 }, HB);
expect('trips：非 owner 普通成员编辑 family 行程 → 403（correct rev 也不行）',
  nonOwnerEdit.status === 403 && nonOwnerAdminless.status === 403, { carol: nonOwnerEdit.status, bob: nonOwnerAdminless.status });
const adminEditBobsFam = await put('/api/trips', { id: 'trip-bobfam', notes: '管理员代改', rev: 1 });
expect('trips：admin（非 owner）可编辑 family 行程 → 200，rev=2，owner 仍为 bob',
  adminEditBobsFam.status === 200 && Number(adminEditBobsFam.body.row?.['rev']) === 2 && adminEditBobsFam.body.row?.['owner_id'] === bob.id && adminEditBobsFam.body.row?.['notes'] === '管理员代改',
  { s: adminEditBobsFam.status, row: adminEditBobsFam.body?.row });
const ownerEditBack = await put('/api/trips', { id: 'trip-bobfam', notes: 'bob 自己改', rev: 2 }, HB);
expect('trips：owner bob 用 rev=2 编辑 → 200，rev=3', ownerEditBack.status === 200 && Number(ownerEditBack.body.row?.['rev']) === 3, { s: ownerEditBack.status, rev: ownerEditBack.body?.row?.rev });

// 普通编辑缺少 visibility 沿用原值
const selfEditNoVis = await put('/api/trips', { id: 'trip-self', notes: '仍私密', rev: 1 }, HB);
expect('trips：普通编辑缺少 visibility 字段沿用原值 self，rev=2', selfEditNoVis.status === 200 && selfEditNoVis.body.row?.['visibility'] === 'self' && Number(selfEditNoVis.body.row?.['rev']) === 2 && selfEditNoVis.body.row?.['owner_id'] === bob.id, { s: selfEditNoVis.status, row: selfEditNoVis.body?.row });
const selfVisNull = await put('/api/trips', { id: 'trip-self', notes: 'visibility=null 仍私密', rev: 2, visibility: null }, HB);
expect('trips：visibility 显式 null 也沿用原值 self', selfVisNull.status === 200 && selfVisNull.body.row?.['visibility'] === 'self' && Number(selfVisNull.body.row?.['rev']) === 3, { s: selfVisNull.status, row: selfVisNull.body?.row });

// legacy 行（owner_id NULL，历史家庭行程）
const legacyTs = '2026-01-01T00:00:00.000Z';
db.prepare(`INSERT INTO trips (id, city_name, start_date, created_at, updated_at) VALUES (?, ?, ?, ?, ?)`).run('trip-legacy', '老行程', '2025-05-01', legacyTs, legacyTs);
const legacyRowBefore = dbRow('trips', 'id = ?', 'trip-legacy');
expect('trips：legacy 直接插入行 owner_id=NULL, visibility=family, rev=1', legacyRowBefore?.['owner_id'] === null && legacyRowBefore?.['visibility'] === 'family' && Number(legacyRowBefore?.['rev']) === 1, legacyRowBefore);
const legacyGetByBob = await get('/api/trips/trip-legacy', HB);
const legacyEditByBob = await put('/api/trips', { id: 'trip-legacy', notes: 'bob 改历史行', rev: 1 }, HB);
expect('trips：legacy 行全员可见（bob GET 200），普通成员可编辑 → 200 rev=2，owner_id 仍 NULL',
  legacyGetByBob.status === 200 && legacyEditByBob.status === 200 && Number(legacyEditByBob.body.row?.['rev']) === 2 && legacyEditByBob.body.row?.['owner_id'] === null,
  { get: legacyGetByBob.status, s: legacyEditByBob.status, row: legacyEditByBob.body?.row });
const legacyEditByCarol = await put('/api/trips', { id: 'trip-legacy', notes: 'carol 改历史行', rev: 2 }, HC);
expect('trips：legacy 行任意成员可继续编辑（carol rev=2 → 200 rev=3）', legacyEditByCarol.status === 200 && Number(legacyEditByCarol.body.row?.['rev']) === 3, legacyEditByCarol.status);

// companion 同步：保留已有成员状态、新增成员、移除软删并走增量
const bobSetOwn = await put('/api/trip-participants', { trip_id: 'trip-fam', member_id: bob.id, status: 'declined', hidden: 1 }, HB);
expect('trip-participants：普通成员可 upsert 自己行（declined/hidden=1）→ 200，updated_by=bob',
  bobSetOwn.status === 200 && bobSetOwn.body.row?.['status'] === 'declined' && Number(bobSetOwn.body.row?.['hidden']) === 1 && bobSetOwn.body.row?.['updated_by'] === bob.id,
  { s: bobSetOwn.status, row: bobSetOwn.body?.row });
const seqBeforeAdd = Number((await list('/api/trip-participants')).body?.next_seq ?? 0);
const addCarol = await put('/api/trips', { id: 'trip-fam', rev: 2, companion_ids_json: JSON.stringify([adminId, bob.id, carol.id]) });
const partsAfterAdd = rows(await list('/api/trip-participants')).filter((p) => p['trip_id'] === 'trip-fam');
const bobPart = partsAfterAdd.find((p) => p['member_id'] === bob.id);
const carolPart = partsAfterAdd.find((p) => p['member_id'] === carol.id);
expect('trips：companion 新增 carol → 新行 confirmed/hidden=0/updated_by=admin；已有 bob 行保留 declined/hidden=1 且 updated_by=bob',
  addCarol.status === 200 && Number(addCarol.body.row?.['rev']) === 3 && partsAfterAdd.length === 3 &&
  carolPart?.['status'] === 'confirmed' && Number(carolPart?.['hidden']) === 0 && carolPart?.['updated_by'] === adminId &&
  bobPart?.['status'] === 'declined' && Number(bobPart?.['hidden']) === 1 && bobPart?.['updated_by'] === bob.id,
  { s: addCarol.status, parts: partsAfterAdd });
const removeBob = await put('/api/trips', { id: 'trip-fam', rev: 3, companion_ids_json: JSON.stringify([adminId, carol.id]) });
const partsAfterRemove = rows(await list('/api/trip-participants')).filter((p) => p['trip_id'] === 'trip-fam');
const incAfterRemove = await list(`/api/trip-participants?after_seq=${seqBeforeAdd}`);
const incBobRow = rows(incAfterRemove).find((p) => p['trip_id'] === 'trip-fam' && p['member_id'] === bob.id);
expect('trips：companion 移除 bob（成员退出）→ bob 行软删（deleted_at 非空），活跃同行仅 admin+carol',
  removeBob.status === 200 && Number(removeBob.body.row?.['rev']) === 4 && partsAfterRemove.length === 2 && !partsAfterRemove.some((p) => p['member_id'] === bob.id) &&
  rows(await list('/api/trip-participants?includeDeleted=1')).find((p) => p['trip_id'] === 'trip-fam' && p['member_id'] === bob.id)?.['deleted_at'] !== null,
  { s: removeBob.status, parts: partsAfterRemove });
expect('trip-participants：退出软删行可通过 after_seq 增量同步拉到（带 deleted_at 与新 change_seq）',
  incAfterRemove.status === 200 && !!incBobRow && incBobRow['deleted_at'] !== null && Number(incBobRow['change_seq']) > seqBeforeAdd,
  { incBobRow, seqBeforeAdd });
const reAddBob = await put('/api/trips', { id: 'trip-fam', rev: 4, companion_ids_json: [adminId, carol.id, bob.id] });
const revivedBob = dbRow('trip_participants', 'trip_id = ? AND member_id = ?', 'trip-fam', bob.id);
expect('trips：重新加入 bob → 复活原行（deleted_at NULL），保留历史 status/hidden，updated_by=admin',
  reAddBob.status === 200 && Number(reAddBob.body.row?.['rev']) === 5 && revivedBob?.['deleted_at'] === null && revivedBob?.['status'] === 'declined' && Number(revivedBob?.['hidden']) === 1 && revivedBob?.['updated_by'] === adminId,
  { s: reAddBob.status, revivedBob });
const badCompanionEdit = await put('/api/trips', { id: 'trip-fam', rev: 5, companion_ids_json: JSON.stringify(['ghost']) });
expect('trips：编辑时 companion 含不存在成员 → 400，rev 仍为 5', badCompanionEdit.status === 400 && Number(dbRow('trips', 'id = ?', 'trip-fam')?.['rev']) === 5, { s: badCompanionEdit.status, rev: dbRow('trips', 'id = ?', 'trip-fam')?.['rev'] });

// trip delete/restore 权限
const delFamByBob = await del('/api/trips/trip-fam', HB);
expect('trips：非 owner 普通成员 bob 删除 admin 的 family 行程 → 403', delFamByBob.status === 403, delFamByBob.status);
const delSelfByAdmin = await del('/api/trips/trip-self');
expect('trips：admin 删除他人 self 行程 → 404（不可见）', delSelfByAdmin.status === 404, delSelfByAdmin.status);
const delBobFam = await del('/api/trips/trip-bobfam', HB);
expect('trips：owner bob 删除自己的行程 → 200，活跃列表不含', delBobFam.status === 200 && !ids(await list('/api/trips', HB)).includes('trip-bobfam'), delBobFam.body);
const carolRestoreTrip = await post('/api/trips/trip-bobfam/restore', {}, HC);
expect('trips：非 owner 普通成员 carol 恢复 bob 的已删行程 → 404', carolRestoreTrip.status === 404, carolRestoreTrip.status);
const bobRestoreTrip = await post('/api/trips/trip-bobfam/restore', {}, HB);
expect('trips：owner bob 恢复自己的行程 → 200 restored:true', bobRestoreTrip.status === 200 && bobRestoreTrip.body.restored === true, bobRestoreTrip.body);
await del('/api/trips/trip-bobfam', HB);
const adminRestoreTrip = await post('/api/trips/trip-bobfam/restore', {});
expect('trips：admin 恢复任意可见已删行程 → 200 restored:true', adminRestoreTrip.status === 200 && adminRestoreTrip.body.restored === true, { s: adminRestoreTrip.status, b: adminRestoreTrip.body });
const bobRestoreHidden = await post('/api/trips/trip-admin-self/restore', {}, HB);
expect('trips：bob 恢复 admin 的 self 行程 → 404', bobRestoreHidden.status === 404, bobRestoreHidden.status);

// ============================================================
// 3. trip-memories 权限 + 软删/恢复跟随父行程
// ============================================================
const bobFamMem = await put('/api/trip-memories', { id: 'mem-fam', trip_id: 'trip-fam', content: '家庭回忆', owner_id: adminId }, HB);
expect('trip-memories：bob 在可见 family 行程创建回忆 201，owner_id 强制=bob（忽略伪造）', bobFamMem.status === 201 && bobFamMem.body.row?.['owner_id'] === bob.id && bobFamMem.body.row?.['content'] === '家庭回忆', { s: bobFamMem.status, row: bobFamMem.body?.row });
const carolFamList = ids(await list('/api/trip-memories', HC));
expect('trip-memories：carol 可见 family 行程的回忆', carolFamList.includes('mem-fam'), carolFamList);
const carolEditBobMem = await put('/api/trip-memories', { id: 'mem-fam', content: 'carol 篡改' }, HC);
const carolDelBobMem = await del('/api/trip-memories/mem-fam', HC);
const carolRestoreBobMem = await post('/api/trip-memories/mem-fam/restore', {}, HC);
expect('trip-memories：非 owner 非 admin(carol) 改/删 bob 的回忆 → 403；恢复他人回忆 → 404',
  carolEditBobMem.status === 403 && carolDelBobMem.status === 403 && carolRestoreBobMem.status === 404 && dbRow('trip_memories', 'id = ?', 'mem-fam')?.['content'] === '家庭回忆',
  { e: carolEditBobMem.status, d: carolDelBobMem.status, r: carolRestoreBobMem.status });
const adminEditBobMem = await put('/api/trip-memories', { id: 'mem-fam', content: '管理员润色' });
expect('trip-memories：admin 可编辑任意可见回忆 → 200，owner 仍为 bob', adminEditBobMem.status === 200 && adminEditBobMem.body.row?.['content'] === '管理员润色' && adminEditBobMem.body.row?.['owner_id'] === bob.id, { s: adminEditBobMem.status, row: adminEditBobMem.body?.row });

// bob 自建回忆页上尝试迁移到不可见行程
const carolFamMem = await put('/api/trip-memories', { id: 'mem-carol', trip_id: 'trip-fam', content: 'carol 的回忆' }, HC);
const carolMoveToSelf = await put('/api/trip-memories', { id: 'mem-carol', trip_id: 'trip-admin-self', content: '逃逸' }, HC);
const carolMoveToBobSelf = await put('/api/trip-memories', { id: 'mem-carol', trip_id: 'trip-self', content: '逃逸2' }, HC);
expect('trip-memories：把回忆迁移到不可见父行程（admin self / bob self）→ 403，trip_id 不变',
  carolFamMem.status === 201 && carolMoveToSelf.status === 403 && carolMoveToBobSelf.status === 403 && dbRow('trip_memories', 'id = ?', 'mem-carol')?.['trip_id'] === 'trip-fam',
  { c: carolFamMem.status, a: carolMoveToSelf.status, b: carolMoveToBobSelf.status });
const bobAddMemToAdminSelf = await put('/api/trip-memories', { id: 'mem-escape', trip_id: 'trip-admin-self', content: '越权写入' }, HB);
expect('trip-memories：bob 向不可见的 admin self 行程添加回忆 → 403', bobAddMemToAdminSelf.status === 403 && !dbRow('trip_memories', 'id = ?', 'mem-escape'), bobAddMemToAdminSelf.status);

// 软删/恢复
const delMemByBob = await del('/api/trip-memories/mem-fam', HB);
expect('trip-memories：owner bob 删除自己的回忆 → 200，活跃列表不含', delMemByBob.status === 200 && !ids(await list('/api/trip-memories')).includes('mem-fam') && !ids(await list('/api/trip-memories', HC)).includes('mem-fam'), delMemByBob.status);
expect('trip-memories：includeDeleted 下 admin 可见该软删行',
  rows(await list('/api/trip-memories?includeDeleted=1')).some((x) => x['id'] === 'mem-fam' && x['deleted_at'] !== null), ids(await list('/api/trip-memories?includeDeleted=1')));
const carolRestoreNow = await post('/api/trip-memories/mem-fam/restore', {}, HC);
expect('trip-memories：carol 恢复 bob 的回忆 → 404', carolRestoreNow.status === 404, carolRestoreNow.status);
const adminRestoreMem = await post('/api/trip-memories/mem-fam/restore', {});
expect('trip-memories：admin 恢复 bob 的回忆 → 200 restored:true，重新可见',
  adminRestoreMem.status === 200 && adminRestoreMem.body.restored === true && ids(await list('/api/trip-memories', HC)).includes('mem-fam'), { s: adminRestoreMem.status, b: adminRestoreMem.body });
await del('/api/trip-memories/mem-fam', HB);
const bobRestoreMem = await post('/api/trip-memories/mem-fam/restore', {}, HB);
expect('trip-memories：owner bob 恢复自己的回忆 → 200 restored:true，内容保留', bobRestoreMem.status === 200 && bobRestoreMem.body.restored === true && dbRow('trip_memories', 'id = ?', 'mem-fam')?.['content'] === '管理员润色', { s: bobRestoreMem.status, b: bobRestoreMem.body });

// bob 删除自己 self 行程下的回忆：admin 回收站不可见，bob 回收站可见且可恢复
const delSelfMem = await del('/api/trip-memories/mem-self', HB);
const adminRecycle = await get('/api/recycle');
const bobRecycle = await get('/api/recycle', HB);
const recycleIds = (r: { body: Json }) => ((r.body?.items ?? []) as Json[]).map((x) => `${x['resource']}:${x['id']}`);
expect('trip-memories：self 行程下的已删回忆不进 admin 回收站，bob 回收站可见',
  delSelfMem.status === 200 && !recycleIds(adminRecycle).includes('trip-memories:mem-self') && recycleIds(bobRecycle).includes('trip-memories:mem-self'),
  { admin: recycleIds(adminRecycle), bob: recycleIds(bobRecycle) });
const bobRestoreSelfMem = await post('/api/trip-memories/mem-self/restore', {}, HB);
expect('trip-memories：bob 可恢复自己 self 行程下的回忆 → 200', bobRestoreSelfMem.status === 200 && bobRestoreSelfMem.body.restored === true, { s: bobRestoreSelfMem.status, b: bobRestoreSelfMem.body });

// ============================================================
// 4. trip-participants 权限、软删/恢复、同步
// ============================================================
const carolPartSelf = await put('/api/trip-participants', { trip_id: 'trip-bobfam', member_id: carol.id, status: 'confirmed', hidden: 0 }, HC);
expect('trip-participants：普通成员 carol 可 upsert 自己在可见行程的同行行 → 200/201，updated_by=carol',
  (carolPartSelf.status === 200 || carolPartSelf.status === 201) && carolPartSelf.body.row?.['updated_by'] === carol.id && carolPartSelf.body.row?.['status'] === 'confirmed' && carolPartSelf.body.row?.['member_id'] === carol.id,
  { s: carolPartSelf.status, row: carolPartSelf.body?.row });
const carolPartOthers = await put('/api/trip-participants', { trip_id: 'trip-bobfam', member_id: bob.id, status: 'declined' }, HC);
expect('trip-participants：普通成员 carol 改他人(bob)同行行 → 403', carolPartOthers.status === 403 && dbRow('trip_participants', 'trip_id = ? AND member_id = ?', 'trip-bobfam', bob.id)?.['status'] === 'confirmed', carolPartOthers.status);
const carolPartInvisible = await put('/api/trip-participants', { trip_id: 'trip-self', member_id: carol.id, status: 'confirmed' }, HC);
expect('trip-participants：普通成员 carol 向不可见 self 行程写同行行 → 403', carolPartInvisible.status === 403, carolPartInvisible.status);
const noTripPart = await put('/api/trip-participants', { trip_id: 'no-such-trip', member_id: bob.id }, HB);
expect('trip-participants：行程不存在 → 404', noTripPart.status === 404, noTripPart.status);
const bobPartForOthers = await put('/api/trip-participants', { trip_id: 'trip-bobfam', member_id: adminId, status: 'confirmed' }, HB);
expect('trip-participants：行程 owner bob 可 upsert 任意成员行（admin）→ 200/201，updated_by=bob',
  (bobPartForOthers.status === 200 || bobPartForOthers.status === 201) && bobPartForOthers.body.row?.['member_id'] === adminId && bobPartForOthers.body.row?.['updated_by'] === bob.id,
  { s: bobPartForOthers.status, row: bobPartForOthers.body?.row });
const adminPartOthers = await put('/api/trip-participants', { trip_id: 'trip-bobfam', member_id: carol.id, status: 'declined', hidden: 1 });
expect('trip-participants：admin 可 upsert 任意行程的任意成员行 → 200，updated_by=admin',
  adminPartOthers.status === 200 && adminPartOthers.body.row?.['status'] === 'declined' && Number(adminPartOthers.body.row?.['hidden']) === 1 && adminPartOthers.body.row?.['updated_by'] === adminId,
  { s: adminPartOthers.status, row: adminPartOthers.body?.row });

// 删除权限：普通成员只能删自己的行；owner/admin 可删任意行
const adminPartId = encodeURIComponent('trip-bobfam|' + adminId);
const carolPartId = encodeURIComponent('trip-bobfam|' + carol.id);
const delCarolPartByAdminMember = await del(`/api/trip-participants/${adminPartId}`, HC);
expect('trip-participants：普通成员 carol 删除他人(admin)同行行 → 403', delCarolPartByAdminMember.status === 403, delCarolPartByAdminMember.status);
const delOwnPartByCarol = await del(`/api/trip-participants/${carolPartId}`, HC);
expect('trip-participants：普通成员 carol 可删除自己的同行行 → 200', delOwnPartByCarol.status === 200 && dbRow('trip_participants', 'trip_id = ? AND member_id = ?', 'trip-bobfam', carol.id)?.['deleted_at'] !== null, { s: delOwnPartByCarol.status, b: delOwnPartByCarol.body });
const bobRestoreCarolPart = await post(`/api/trip-participants/${carolPartId}/restore`, {}, HB);
expect('trip-participants：行程 owner bob 可恢复 carol 的已删同行行 → 200', bobRestoreCarolPart.status === 200 && bobRestoreCarolPart.body.restored === true, { s: bobRestoreCarolPart.status, b: bobRestoreCarolPart.body });
const delAdminPartByBob = await del(`/api/trip-participants/${adminPartId}`, HB);
expect('trip-participants：行程 owner bob 可删除 admin 的同行行 → 200', delAdminPartByBob.status === 200 && dbRow('trip_participants', 'trip_id = ? AND member_id = ?', 'trip-bobfam', adminId)?.['deleted_at'] !== null, delAdminPartByBob.status);
const bobRestoreAdminPart = await post(`/api/trip-participants/${adminPartId}/restore`, {}, HB);
expect('trip-participants：bob 恢复 admin 的同行行 → 200', bobRestoreAdminPart.status === 200 && bobRestoreAdminPart.body.restored === true, bobRestoreAdminPart.status);
const carolRestoreAdminPart = await post(`/api/trip-participants/${adminPartId}/restore`, {}, HC);
expect('trip-participants：carol 恢复他人(admin)同行行 → 404（非本人行且非 manager）', carolRestoreAdminPart.status === 404, carolRestoreAdminPart.status);

// 同步：批量 upsert 权限
const partSync = await post('/api/trip-participants/sync', {
  rows: [
    { trip_id: 'trip-bobfam', member_id: carol.id, status: 'declined' },
    { trip_id: 'trip-bobfam', member_id: adminId, hidden: 1 },
  ],
}, HC);
expect('trip-participants/sync：carol 改自己行 ok:true；改他人行 ok:false code=forbidden',
  partSync.status === 200 && partSync.body.results?.[0]?.ok === true && partSync.body.results?.[0]?.row?.['status'] === 'declined' && partSync.body.results?.[0]?.row?.['updated_by'] === carol.id &&
  partSync.body.results?.[1]?.ok === false && partSync.body.results?.[1]?.code === 'forbidden',
  partSync.body);

// 访问 self 行程的同行行
const bobSelfPartBefore = dbRow('trip_participants', 'trip_id = ? AND member_id = ?', 'trip-self', bob.id);
const adminDelSelfPart = await del(`/api/trip-participants/${encodeURIComponent('trip-self|' + bob.id)}`);
expect('trip-participants：admin 删除 bob self 行程下的同行行 → 404，原行未变',
  adminDelSelfPart.status === 404 && dbRow('trip_participants', 'trip_id = ? AND member_id = ?', 'trip-self', bob.id)?.['deleted_at'] === null && bobSelfPartBefore?.['deleted_at'] === null,
  adminDelSelfPart.status);

// ============================================================
// 5. homework / shift-templates / shift-exceptions / member-settings
// ============================================================
const hw1 = await put('/api/homework', {
  id: 'hw-1', title: '数学练习册', course_id: 'course-math', due_date: '2026-12-22', due_time: '20:00', owner_id: bob.id,
}, HB);
const hw1Row = (await get('/api/homework/hw-1', HB)).body?.row as Json;
expect('homework：bob 新建 201，owner_id=bob，默认 submit_status=pending，作业字段完整落库',
  hw1.status === 201 && hw1Row?.['owner_id'] === bob.id && hw1Row?.['title'] === '数学练习册' && hw1Row?.['submit_status'] === 'pending' &&
  hw1Row?.['course_id'] === 'course-math' && hw1Row?.['due_date'] === '2026-12-22' && hw1Row?.['due_time'] === '20:00',
  { s: hw1.status, row: hw1Row, b: hw1.body });
const hwHijack = await put('/api/homework', { id: 'hw-hijack', title: '冒充 admin', owner_id: adminId }, HB);
expect('homework：普通成员指定他人 owner_id → 403（不落库）', hwHijack.status === 403 && !dbRow('homework', 'id = ?', 'hw-hijack'), hwHijack.status);
expect('homework：hybrid 私有作业他人不可见（admin 列表不含 hw-1、GET 404）',
  !ids(await list('/api/homework')).includes('hw-1') && (await get('/api/homework/hw-1')).status === 404, ids(await list('/api/homework')));
const hwNullByBob = await put('/api/homework', { id: 'hw-1', title: '数学练习册', owner_id: null }, HB);
expect('homework：普通成员把 owner_id 置空（变共享）→ 403', hwNullByBob.status === 403, hwNullByBob.status);
const hwSync = await post('/api/homework/sync', { rows: [{ id: 'hw-1', title: '数学练习册（改）', submit_status: 'submitted', owner_id: bob.id }] }, HB);
const hw1Synced = (await get('/api/homework/hw-1', HB)).body?.row as Json;
expect('homework/sync：bob 可同步更新自己的作业（title/submit_status）ok:true',
  hwSync.status === 200 && hwSync.body.results?.[0]?.ok === true && hw1Synced?.['title'] === '数学练习册（改）' && hw1Synced?.['submit_status'] === 'submitted' && hw1Synced?.['owner_id'] === bob.id,
  { sync: hwSync.body, row: hw1Synced });
const hwBadEnum = await put('/api/homework', { id: 'hw-1', title: '数学练习册（改）', submit_status: 'weird', owner_id: bob.id }, HB);
expect('homework：非法 submit_status → 400', hwBadEnum.status === 400, hwBadEnum.status);
const hwDel = await del('/api/homework/hw-1', HB);
const hwRestore = await post('/api/homework/hw-1/restore', {}, HB);
expect('homework：bob 软删后恢复 → 列表重新包含 hw-1', hwDel.status === 200 && hwRestore.status === 200 && hwRestore.body.restored === true && ids(await list('/api/homework', HB)).includes('hw-1'), { d: hwDel.status, r: hwRestore.status });
const hwShared = await put('/api/homework', { id: 'hw-shared', title: '家庭共享作业', owner_id: null });
const hwSharedRow = (await get('/api/homework/hw-shared', HB)).body?.row as Json;
const bobHwList = ids(await list('/api/homework', HB));
expect('homework：admin 创建 family 共享作业（owner_id NULL）201，bob 可读且列表同时可见 hw-1 与 hw-shared',
  hwShared.status === 201 && hwSharedRow?.['owner_id'] === null && bobHwList.includes('hw-1') && bobHwList.includes('hw-shared'),
  { s: hwShared.status, row: hwSharedRow, bobHwList });

const st1 = await put('/api/shift-templates', { id: 'st-1', name: '早班', start_time: '08:00', end_time: '16:00', cross_day: 0 }, HB);
const st1Row = (await get('/api/shift-templates/st-1', HB)).body?.row as Json;
expect('shift-templates：bob 新建 201，owner_id=bob，cycle_days 默认 7，is_active 默认 1',
  st1.status === 201 && st1Row?.['owner_id'] === bob.id && st1Row?.['name'] === '早班' && st1Row?.['start_time'] === '08:00' && st1Row?.['end_time'] === '16:00' && Number(st1Row?.['cycle_days']) === 7 && Number(st1Row?.['is_active']) === 1,
  { s: st1.status, row: st1Row });
expect('shift-templates：private 仅本人可见（admin 列表不含 st-1、GET 404、bob 列表含）',
  !ids(await list('/api/shift-templates')).includes('st-1') && (await get('/api/shift-templates/st-1')).status === 404 && ids(await list('/api/shift-templates', HB)).includes('st-1'),
  ids(await list('/api/shift-templates')));
const stMissing = await put('/api/shift-templates', { id: 'st-bad', name: '缺时间' }, HB);
expect('shift-templates：缺必填 start_time/end_time → 400', stMissing.status === 400, stMissing.status);
const stSync = await post('/api/shift-templates/sync', { rows: [{ id: 'st-1', name: '早班', start_time: '07:30', end_time: '15:30', cross_day: 1 }] }, HB);
const st1Synced = (await get('/api/shift-templates/st-1', HB)).body?.row as Json;
expect('shift-templates/sync：bob 同步更新 ok:true（start_time 07:30、cross_day=1）',
  stSync.status === 200 && stSync.body.results?.[0]?.ok === true && st1Synced?.['start_time'] === '07:30' && st1Synced?.['end_time'] === '15:30' && Number(st1Synced?.['cross_day']) === 1,
  { sync: stSync.body, row: st1Synced });
const stDelByAdmin = await del('/api/shift-templates/st-1');
expect('shift-templates：他人（含 admin）不能删除 bob 的私有模板 → 404', stDelByAdmin.status === 404, stDelByAdmin.status);
const stDel = await del('/api/shift-templates/st-1', HB);
const stRestore = await post('/api/shift-templates/st-1/restore', {}, HB);
expect('shift-templates：bob 删除并恢复 → 200 restored:true，列表重新包含', stDel.status === 200 && stRestore.status === 200 && stRestore.body.restored === true && ids(await list('/api/shift-templates', HB)).includes('st-1'), { d: stDel.status, r: stRestore.status });

const se1 = await put('/api/shift-exceptions', { id: 'se-1', template_id: 'st-1', date: '2026-12-21', kind: 'swap', note: '和同事换班' }, HB);
const se1Row = (await get('/api/shift-exceptions/se-1', HB)).body?.row as Json;
expect('shift-exceptions：bob 新建 201，owner_id=bob，kind=swap，date 正确',
  se1.status === 201 && se1Row?.['owner_id'] === bob.id && se1Row?.['kind'] === 'swap' && se1Row?.['date'] === '2026-12-21' && se1Row?.['template_id'] === 'st-1',
  { s: se1.status, row: se1Row });
const seDefault = await put('/api/shift-exceptions', { id: 'se-2', template_id: 'st-1', date: '2026-12-25' }, HB);
const se2Row = (await get('/api/shift-exceptions/se-2', HB)).body?.row as Json;
expect('shift-exceptions：kind 缺省默认 override', seDefault.status === 201 && se2Row?.['kind'] === 'override' && se2Row?.['owner_id'] === bob.id, { s: seDefault.status, row: se2Row });
const seBad = await put('/api/shift-exceptions', { id: 'se-bad', template_id: 'st-1', date: '2026-12-26', kind: 'holiday' }, HB);
expect('shift-exceptions：非法 kind → 400', seBad.status === 400, seBad.status);
const seMissing = await put('/api/shift-exceptions', { id: 'se-miss', template_id: 'st-1' }, HB);
expect('shift-exceptions：缺必填 date → 400', seMissing.status === 400, seMissing.status);
expect('shift-exceptions：private 仅本人可见（admin 列表不含 se-1/se-2）', !ids(await list('/api/shift-exceptions')).includes('se-1') && !ids(await list('/api/shift-exceptions')).includes('se-2'), ids(await list('/api/shift-exceptions')));
const seSync = await post('/api/shift-exceptions/sync', { rows: [{ id: 'se-1', template_id: 'st-1', date: '2026-12-21', kind: 'cancel', note: '取消' }, { id: 'se-2', template_id: 'st-1', date: '2026-12-25', kind: 'override', override_start: '10:00', override_end: '18:00' }] }, HB);
const se1Synced = (await get('/api/shift-exceptions/se-1', HB)).body?.row as Json;
const se2Synced = (await get('/api/shift-exceptions/se-2', HB)).body?.row as Json;
expect('shift-exceptions/sync：批量更新 ok:true（swap→cancel；override_start/end 写入）',
  seSync.status === 200 && seSync.body.results?.every((x: Json) => x.ok === true) &&
  se1Synced?.['kind'] === 'cancel' && se1Synced?.['note'] === '取消' && se2Synced?.['override_start'] === '10:00' && se2Synced?.['override_end'] === '18:00',
  { sync: seSync.body, se1: se1Synced, se2: se2Synced });
const seSyncBad = await post('/api/shift-exceptions/sync', { rows: [{ id: 'se-1', template_id: 'st-1', date: '2026-12-21', kind: 'bogus' }] }, HB);
expect('shift-exceptions/sync：非法 kind 项 ok:false code=invalid', seSyncBad.status === 200 && seSyncBad.body.results?.[0]?.ok === false && seSyncBad.body.results?.[0]?.code === 'invalid', seSyncBad.body);

// member-settings.home_json
const homeJson = JSON.stringify({ order: ['weather', 'todo', 'chat'], hidden: ['oil'], density: 'compact' });
const ms1 = await put('/api/member-settings', { owner_id: bob.id, home_json: homeJson, weather_city: '杭州' }, HB);
const msRow1 = (await list('/api/member-settings', HB)).body.rows.find((x: Json) => x['owner_id'] === bob.id);
expect('member-settings：bob 写入 home_json → 200/201，读取返回原样 JSON 字符串',
  (ms1.status === 200 || ms1.status === 201) && msRow1?.['home_json'] === homeJson && msRow1?.['weather_city'] === '杭州',
  { s: ms1.status, row: msRow1 });
const ms2 = await put('/api/member-settings', { owner_id: bob.id, weather_city: '苏州' }, HB);
const msBob = await list('/api/member-settings', HB);
const msBobRow = rows(msBob).find((x) => x['owner_id'] === bob.id);
expect('member-settings：局部更新（不带 home_json）后 home_json 保留',
  ms2.status === 200 && msBobRow?.['home_json'] === homeJson && msBobRow?.['weather_city'] === '苏州',
  { s: ms2.status, row: msBobRow });
expect('member-settings：private 仅本人可见（admin 列表不含 bob 行）',
  rows(await list('/api/member-settings')).every((x) => x['owner_id'] !== bob.id), rows(await list('/api/member-settings')).map((x) => x['owner_id']));

// ============================================================
// 6. task-handoffs（shared 只读；generic 写拒绝）
// ============================================================
const hoList = await list('/api/task-handoffs', HB);
expect('task-handoffs：GET 列表 200（shared 任何成员可读）', hoList.status === 200 && Array.isArray(hoList.body.rows), { s: hoList.status, b: hoList.body });
const hoSeed = '2026-02-01T00:00:00.000Z';
db.prepare(
  `INSERT INTO task_handoffs (id, owner_id, assignee_id, title, source_type, status, version, created_at, updated_at)
   VALUES (?, ?, ?, ?, 'task', 'offered', 1, ?, ?)`,
).run('ho-seed-1', adminId, bob.id, '交接收支核对', hoSeed, hoSeed);
const hoList2 = await list('/api/task-handoffs', HC);
expect('task-handoffs：直接落库的共享交接行对普通成员 carol 可读（shared 可读）',
  rows(hoList2).some((x) => x['id'] === 'ho-seed-1' && x['title'] === '交接收支核对' && x['status'] === 'offered'), rows(hoList2));
const hoPut = await put('/api/task-handoffs', { id: 'ho-x', owner_id: adminId, assignee_id: bob.id, title: 'x' });
const hoSync = await post('/api/task-handoffs/sync', { rows: [{ id: 'ho-seed-1', title: 'generic 篡改' }] });
const hoDel = await del('/api/task-handoffs/ho-seed-1');
const hoRestore = await post('/api/task-handoffs/ho-seed-1/restore', {});
expect('task-handoffs：generic PUT / sync / DELETE / restore 一律被拒（405 readonly）',
  hoPut.status === 405 && hoSync.status === 405 && hoDel.status === 405 && hoRestore.status === 405,
  { put: hoPut.status, sync: hoSync.status, del: hoDel.status, restore: hoRestore.status });
expect('task-handoffs：被拒后数据未被修改（title 仍原值、未软删）',
  dbRow('task_handoffs', 'id = ?', 'ho-seed-1')?.['title'] === '交接收支核对' && dbRow('task_handoffs', 'id = ?', 'ho-seed-1')?.['deleted_at'] === null,
  dbRow('task_handoffs', 'id = ?', 'ho-seed-1'));

// ============================================================
// 7. /api 资源目录 + 迁移幂等（重启后 seq 继续递增）
// ============================================================
const dir = await get('/api');
const dirPaths = ((dir.body?.resources ?? []) as Json[]).map((r) => r['path']);
const newPaths = ['homework', 'shift-templates', 'shift-exceptions', 'task-handoffs', 'trip-participants', 'trip-memories'];
expect('/api 目录包含全部 6 个新资源，task-handoffs writable=false，其余可写', newPaths.every((p) => dirPaths.includes(p)) && ((dir.body.resources as Json[]).find((r) => r['path'] === 'task-handoffs')?.['writable'] === false) && newPaths.filter((p) => p !== 'task-handoffs').every((p) => (dir.body.resources as Json[]).find((r) => r['path'] === p)?.['writable'] === true), dirPaths);
const msgDir = ((dir.body?.resources ?? []) as Json[]).find((r) => r['path'] === 'messages');
expect('/api 目录：messages 含 seq/pinned_by/pinned_at/edited_at 字段', ['seq', 'pinned_by', 'pinned_at', 'edited_at'].every((f) => (msgDir?.['fields'] ?? []).includes(f)), msgDir?.['fields']);
const tripDir = ((dir.body?.resources ?? []) as Json[]).find((r) => r['path'] === 'trips');
expect('/api 目录：trips 含 owner_id/visibility/rev/companion_ids_json 字段，homework 含作业字段',
  ['owner_id', 'visibility', 'rev', 'companion_ids_json'].every((f) => (tripDir?.['fields'] ?? []).includes(f)) &&
  ['course_id', 'due_date', 'due_time', 'submit_status', 'resource_url', 'attachment_url', 'submitted_at', 'grade'].every((f) => (((dir.body.resources as Json[]).find((r) => r['path'] === 'homework')?.['fields']) ?? []).includes(f)),
  { trip: tripDir?.['fields'], hw: (dir.body.resources as Json[]).find((r) => r['path'] === 'homework')?.['fields'] });
const msDir = ((dir.body?.resources ?? []) as Json[]).find((r) => r['path'] === 'member-settings');
expect('/api 目录：member-settings 含 home_json 字段', (msDir?.['fields'] ?? []).includes('home_json'), msDir?.['fields']);

closeDb();
getDb();
const mAfterReopen = await put('/api/messages', { id: 'msg-reopen', content: '重启后消息' });
const reopenSeq = Number(mAfterReopen.body?.row?.['seq'] ?? 0);
expect('迁移幂等：closeDb 后重新 getDb 不重置消息 seq 计数器，新消息 seq 继续递增（>5）', mAfterReopen.status === 201 && reopenSeq === 6, { s: mAfterReopen.status, seq: reopenSeq, row: mAfterReopen.body?.row });

await app.close();
closeDb();

const failed = checks.filter((c) => !c.ok);
console.log(`\n总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
