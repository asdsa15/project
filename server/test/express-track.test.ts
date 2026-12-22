import test from 'node:test';
import assert from 'node:assert/strict';
import Database from 'better-sqlite3';
import {
  formatTraceTime,
  mapLogisticsStatus,
  queryAlicloudExpress,
  trackExpress,
} from '../src/lib/express-track.js';
import { syncPackagePickupTodo } from '../src/lib/package-todo.js';

test('formatTraceTime formats 13-digit ms timestamp in Asia/Shanghai', () => {
  // 2021-09-20 15:32:26 +08:00 -> 1632123146000
  assert.equal(formatTraceTime(1632123146000), '2021-09-20 15:32:26');
  assert.equal(formatTraceTime('2021-11-23 12:24:58'), '2021-11-23 12:24:58');
});

test('mapLogisticsStatus maps SIGN / pickup keywords / transit', () => {
  assert.equal(mapLogisticsStatus('SIGN', '已签收', ''), 'delivered');
  assert.equal(mapLogisticsStatus('DELIVERING', '派送中', '快件已存入丰巢快递柜，请凭取件码123456取件'), 'pickup');
  assert.equal(mapLogisticsStatus('TRANSPORT', '运输中', '离开杭州分拨中心'), 'in_transit');
});

test('queryAlicloudExpress sends APPCODE + form-urlencoded and parses traces descending', async () => {
  let capturedUrl = '';
  let capturedHeaders: Record<string, string> = {};
  let capturedBody = '';

  const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    capturedUrl = String(input);
    capturedHeaders = (init?.headers ?? {}) as Record<string, string>;
    capturedBody = String(init?.body ?? '');
    return new Response(
      JSON.stringify({
        code: 200,
        msg: '成功',
        taskNo: '30853523396532582768',
        data: {
          expressCode: 'ZTO',
          expressCompanyName: '中通快递',
          number: '73171992000001',
          logisticsStatus: 'SIGN',
          logisticsStatusDesc: '已签收',
          theLastMessage: '快件已在金华孝顺签收 签收人：本人',
          theLastTime: '2021-11-23 12:24:58',
          courier: '张三',
          courierPhone: '15888000000',
          logisticsTraceDetails: [
            {
              time: 1632123146000,
              logisticsStatus: 'ACCEPT',
              desc: '【杭州电商仓配揽投部】已收寄',
            },
            {
              time: 1632140994000,
              logisticsStatus: 'TRANSPORT',
              desc: '离开【杭州电商仓配揽投部】',
            },
          ],
        },
      }),
      { status: 200, headers: { 'Content-Type': 'application/json' } },
    );
  }) as typeof fetch;

  const res = await queryAlicloudExpress(
    { trackingNo: '73171992000001', mobile: '1234', expressCode: 'ZTO' },
    { appCode: 'test-appcode', fetchImpl: mockFetch },
  );

  assert.equal(capturedUrl, 'https://jmexpresv2.market.alicloudapi.com/express/query-v2');
  assert.equal(capturedHeaders['Authorization'], 'APPCODE test-appcode');
  assert.equal(capturedHeaders['Content-Type'], 'application/x-www-form-urlencoded; charset=UTF-8');
  const sp = new URLSearchParams(capturedBody);
  assert.equal(sp.get('number'), '73171992000001');
  assert.equal(sp.get('mobile'), '1234');
  assert.equal(sp.get('expressCode'), 'ZTO');

  assert.equal(res.source, 'alicloud');
  assert.equal(res.com_code, 'ZTO');
  assert.equal(res.carrier, '中通快递');
  assert.equal(res.status, 'delivered');
  assert.equal(res.courier, '张三');
  assert.equal(res.traces.length, 2);
  // 时间倒序：1632140994000 (20:29:54) 在前
  assert.equal(res.traces[0]!.time, '2021-09-20 20:29:54');
  assert.equal(res.traces[0]!.context, '离开【杭州电商仓配揽投部】');
  assert.equal(res.traces[1]!.time, '2021-09-20 15:32:26');
});

test('queryAlicloudExpress handles API error code 701 gracefully', async () => {
  const mockFetch = (async () =>
    new Response(JSON.stringify({ code: 701, msg: '未查询到快递物流数据' }), {
      status: 200,
      headers: { 'Content-Type': 'application/json' },
    })) as typeof fetch;

  const res = await trackExpress(
    { trackingNo: '73171992000002' },
    { appCode: 'test-appcode', fetchImpl: mockFetch },
  );
  assert.equal(res.source, 'alicloud');
  assert.equal(res.api_code, 701);
  assert.equal(res.traces.length, 0);
  assert.equal(res.latest_info, '未查询到快递物流数据');
});

test('trackExpress falls back to kuaidi100 when appCode is not configured', async () => {
  let calledAuto = false;
  const mockFetch = (async (input: RequestInfo | URL) => {
    const url = String(input);
    if (url.includes('autoComNum')) {
      calledAuto = true;
      return new Response(JSON.stringify({ auto: [{ comCode: 'zhongtong' }] }), { status: 200 });
    }
    return new Response(
      JSON.stringify({
        state: '0',
        data: [{ ftime: '2026-12-22 10:00:00', context: '快件已发出' }],
      }),
      { status: 200 },
    );
  }) as typeof fetch;

  const res = await trackExpress({ trackingNo: '73171992000003' }, { fetchImpl: mockFetch });
  assert.equal(calledAuto, true);
  assert.equal(res.source, 'kuaidi100');
  assert.equal(res.carrier, '中通快递');
  assert.equal(res.traces.length, 1);
});

test('syncPackagePickupTodo: pickup 自动生成/更新取件待办，delivered 自动完成', () => {
  const db = new Database(':memory:');
  db.exec(`
    CREATE TABLE packages (id TEXT PRIMARY KEY, owner_id TEXT, title TEXT, deleted_at TEXT);
    CREATE TABLE todos (
      id TEXT PRIMARY KEY, owner_id TEXT, title TEXT NOT NULL,
      source_type TEXT NOT NULL DEFAULT 'manual' CHECK (source_type IN ('manual','auto_oil','auto_sub','auto_cert','auto_bill')),
      source_key TEXT, is_top_focus INTEGER NOT NULL DEFAULT 0, due_date TEXT,
      is_completed INTEGER NOT NULL DEFAULT 0, completed_at TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT
    );
    CREATE UNIQUE INDEX ux_todos_source_key ON todos(source_key) WHERE source_key IS NOT NULL AND deleted_at IS NULL;
  `);
  db.prepare(`INSERT INTO packages (id, owner_id, title) VALUES ('pkg1', 'm1', '降噪耳机')`).run();

  // 1) pickup → 生成今日待办（带驿站和取件码）
  const c1 = syncPackagePickupTodo(db, {
    ownerId: 'm1',
    packageId: 'pkg1',
    trackingNo: 'SF1234567890',
    carrier: '顺丰速运',
    status: 'pickup',
    pickupStation: '菜鸟驿站',
    pickupCode: '3-2-104',
    todayYmd: '2026-12-22',
    nowIso: '2026-12-22T02:00:00.000Z',
  });
  assert.equal(c1.action, 'created');
  assert.ok(c1.title?.includes('降噪耳机'));
  assert.ok(c1.title?.includes('菜鸟驿站'));
  assert.ok(c1.title?.includes('3-2-104'));

  // 2) 重复查单不重复建待办
  const c2 = syncPackagePickupTodo(db, {
    ownerId: 'm1',
    packageId: 'pkg1',
    trackingNo: 'SF1234567890',
    carrier: '顺丰速运',
    status: 'pickup',
    pickupStation: '菜鸟驿站',
    pickupCode: '3-2-104',
    todayYmd: '2026-12-22',
    nowIso: '2026-12-22T02:10:00.000Z',
  });
  assert.equal(c2.action, 'none');
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM todos`).get() as { c: number }).c, 1);

  // 3) delivered → 自动完成该待办
  const c3 = syncPackagePickupTodo(db, {
    ownerId: 'm1',
    packageId: 'pkg1',
    trackingNo: 'SF1234567890',
    status: 'delivered',
    nowIso: '2026-12-22T05:00:00.000Z',
  });
  assert.equal(c3.action, 'completed');
  const row = db.prepare(`SELECT is_completed, completed_at FROM todos WHERE id = ?`).get(c1.todo_id) as { is_completed: number; completed_at: string | null };
  assert.equal(row.is_completed, 1);
  assert.equal(row.completed_at, '2026-12-22T05:00:00.000Z');
  db.close();
});
