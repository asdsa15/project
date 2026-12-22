/**
 * §10.3.5：复合任务批量提交（batch group id/status）、批内去重、部分失败重试、批量撤销与重复撤销幂等。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-actions-batch-v21-'));
const ADMIN_KEY = 'lof_actions_batch_v21_admin_key_0123456789';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '批处理管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES']) process.env[k] = '';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin } = await import('../src/auth/index.js');

bootstrapAdmin();
const app = await buildApp();
const db = getDb();

async function call(method: 'GET' | 'POST' | 'PUT' | 'DELETE', url: string, key: string, payload?: unknown) {
  const headers: Record<string, string> = { 'x-api-key': key };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload } : {}) });
  let body: any = {};
  try {
    body = res.json();
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body, raw: res.body };
}

const adminRow0 = db.prepare(`SELECT id FROM members WHERE role = 'admin' LIMIT 1`).get() as { id: string } | undefined;
const adminId = adminRow0?.id ?? '';

function insertAssistantMessage(ownerId: string, id: string, conversation: string, action: string): void {
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, tokens_used, feature, created_at, updated_at)
     VALUES (?, ?, ?, 'assistant', ?, 0, 'chat', ?, ?)`,
  ).run(id, ownerId, conversation, `:::action ${action}:::`, ts, ts);
}

test.after(async () => {
  await app.close();
  closeDb();
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

test('批量提交：返回 batch_id/status；批内重复条目去重；部分失败隔离并记录', async () => {
  assert.ok(adminId);
  insertAssistantMessage(adminId, 'msg-todo', 'conv-b1', '{"type":"todo","title":"批内待办一","due_date":"2026-12-30"}');
  insertAssistantMessage(adminId, 'msg-handoff', 'conv-b1', '{"type":"handoff","title":"交接给新成员","assignee_name_or_id":"还没创建的成员"}');

  const todoItem = {
    kind: 'ai',
    id: 'msg-todo',
    conversation: 'conv-b1',
    action: { type: 'todo', title: '批内待办一', due_date: '2026-12-30' },
  };
  const handoffItem = {
    kind: 'ai',
    id: 'msg-handoff',
    conversation: 'conv-b1',
    action: { type: 'handoff', title: '交接给新成员', assignee_name_or_id: '还没创建的成员', source_type: 'ai' },
  };
  const res = await call('POST', '/api/actions/commit', ADMIN_KEY, { items: [todoItem, handoffItem, todoItem] });
  assert.equal(res.status, 200, res.raw);
  assert.equal(typeof res.body.batch_id, 'string');
  assert.equal(res.body.status, 'partial');
  assert.equal(res.body.succeeded, 2);
  assert.equal(res.body.failed, 1);
  const [r0, r1, r2] = res.body.results;
  assert.equal(r0.ok, true);
  assert.equal(r0.status, 'committed');
  assert.equal(r1.ok, false);
  assert.equal(r1.status, 'failed');
  assert.equal(r1.error.code, 'assignee_not_found');
  assert.equal(r2.ok, true);
  assert.equal(r2.repeated, true);
  assert.equal(r2.deduped, true);
  assert.equal(r2.duplicate_of, 0);
  assert.equal(r2.id, r0.id, '重复条目返回同一结果 id，不重复创建');
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM todos WHERE title = '批内待办一' AND deleted_at IS NULL`).get() as { c: number }).c, 1);

  // 创建缺失的成员后重试失败子集：仅重试失败项，成功项不重复
  const memberRes = await call('POST', '/api/members', ADMIN_KEY, { name: '还没创建的成员', role: 'member' });
  assert.equal(memberRes.status, 201, memberRes.raw);
  const retry = await call('POST', `/api/actions/batch/${res.body.batch_id}/retry`, ADMIN_KEY, {});
  assert.equal(retry.status, 200, retry.raw);
  assert.equal(retry.body.retried, 1);
  assert.equal(retry.body.status, 'committed');
  assert.equal(retry.body.succeeded, 3);
  assert.equal(retry.body.failed, 0);
  assert.equal(retry.body.results[1].ok, true);
  assert.equal(retry.body.results[0].id, r0.id, '已成功项保持原结果 id');
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE title = '交接给新成员' AND deleted_at IS NULL`).get() as { c: number }).c, 1);

  const retryAgain = await call('POST', `/api/actions/batch/${res.body.batch_id}/retry`, ADMIN_KEY, {});
  assert.equal(retryAgain.body.retried, 0);

  // 批量撤销：软删该批次创建物；重复批量撤销幂等
  const undo = await call('POST', `/api/actions/batch/${res.body.batch_id}/undo`, ADMIN_KEY, {});
  assert.equal(undo.status, 200, undo.raw);
  assert.equal(undo.body.status, 'undone');
  assert.equal(undo.body.failed, 0);
  assert.ok(undo.body.undone >= 2);
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM todos WHERE title = '批内待办一' AND deleted_at IS NULL`).get() as { c: number }).c, 0);
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE title = '交接给新成员' AND deleted_at IS NULL`).get() as { c: number }).c, 0);
  const undoAgain = await call('POST', `/api/actions/batch/${res.body.batch_id}/undo`, ADMIN_KEY, {});
  assert.equal(undoAgain.status, 200);
  assert.equal(undoAgain.body.undone, 0);
  assert.ok(undoAgain.body.repeated >= 2);
});

test('批量提交：全部失败 status=failed；未知批次重试/撤销 404', async () => {
  insertAssistantMessage(adminId, 'msg-bad', 'conv-b2', '{"type":"todo","title":"不会成功","due_date":"2026-12-30"}');
  const res = await call('POST', '/api/actions/commit', ADMIN_KEY, {
    items: [{ kind: 'ai', id: 'msg-bad', conversation: 'conv-b2', action: { type: 'shift_exception', date: '2026-12-30', kind: 'cancel' } }],
  });
  assert.equal(res.status, 200, res.raw);
  assert.equal(res.body.status, 'failed');
  assert.equal(res.body.succeeded, 0);
  assert.equal(res.body.results[0].error.code, 'invalid');

  const missing = await call('POST', '/api/actions/batch/no-such-batch/retry', ADMIN_KEY, {});
  assert.equal(missing.status, 404);
  const missingUndo = await call('POST', '/api/actions/batch/no-such-batch/undo', ADMIN_KEY, {});
  assert.equal(missingUndo.status, 404);
});
