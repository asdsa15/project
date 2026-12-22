/**
 * v1.7 §4.1 分享偏好 / 历史分享按年收回 路由：
 *   GET   /api/sharing/preferences        读取当前成员分享偏好（默认值 + 已存偏好，深合并）
 *   PATCH /api/sharing/preferences        局部更新（深合并、version+1、expected_version 乐观锁）
 *   POST  /api/sharing/reclaim/preview    历史分享按年预览统计（只读）
 *   POST  /api/sharing/reclaim            按年收回本人的 family 行程（confirm=true + operation_id 幂等）
 *
 * 未登录（无有效 X-API-Key）→ 401，由 app.ts 的 onRequest authenticate 统一拦截。
 * 错误统一走 app.ts 的 error handler：HttpError(statusCode, code, message, extra) →
 *   { error: code, message, ...extra }。
 *   - 校验失败：400 { error: 'validation_error', message }
 *   - 非 trips 资源：400 { error: 'unsupported_resource', message }
 *   - 偏好版本冲突：409 { error: 'version_conflict', message, version, preferences }
 *   - operation_id 冲突：409 { error: 'operation_conflict', message, operation_id }
 * 详细契约见 docs/v17/sharing.md。
 */
import type { FastifyInstance } from 'fastify';
import { getDb, nowIso } from '../db/index.js';
import {
  buildSharingPreferencesResponse,
  normalizeOperationId,
  normalizeReclaimYears,
  patchSharingPreferences,
  previewTripReclaim,
  reclaimTrips,
  requireReclaimResource,
  validatePreferencesPatch,
} from '../lib/sharing.js';
import { HttpError } from '../lib/sync.js';

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

export async function registerSharingRoutes(app: FastifyInstance): Promise<void> {
  app.get('/api/sharing/preferences', async (req) => {
    return buildSharingPreferencesResponse(getDb(), req.member.id);
  });

  app.patch('/api/sharing/preferences', async (req) => {
    if (!isPlainObject(req.body)) throw new HttpError(400, 'validation_error', '请求体必须是 JSON 对象');
    const body = req.body;
    let expectedVersion: number | undefined;
    if (body.expected_version !== undefined) {
      const ev = body.expected_version;
      if (typeof ev !== 'number' || !Number.isInteger(ev) || ev < 0) {
        throw new HttpError(400, 'validation_error', 'expected_version 必须是非负整数');
      }
      expectedVersion = ev;
    }
    // patch 必须存在且为对象；{} 为空补丁（内容不变，version 仍 +1）。
    const patch = validatePreferencesPatch(body.patch);
    return patchSharingPreferences(getDb(), req.member.id, patch, expectedVersion);
  });

  app.post('/api/sharing/reclaim/preview', async (req) => {
    if (!isPlainObject(req.body)) throw new HttpError(400, 'validation_error', '请求体必须是 JSON 对象');
    const body = req.body;
    requireReclaimResource(body.resource);
    const years = normalizeReclaimYears(body.years);
    return previewTripReclaim(getDb(), req.member.id, years);
  });

  app.post('/api/sharing/reclaim', async (req) => {
    if (!isPlainObject(req.body)) throw new HttpError(400, 'validation_error', '请求体必须是 JSON 对象');
    const body = req.body;
    requireReclaimResource(body.resource);
    const years = normalizeReclaimYears(body.years);
    if (body.confirm !== true) throw new HttpError(400, 'validation_error', 'confirm 必须显式为 true');
    const operationId = normalizeOperationId(body.operation_id);
    return reclaimTrips(getDb(), req.member.id, years, operationId);
  });

  // -------------------------------------------------------------------------
  // v1.7 §4.1 账单显式共享开关：PATCH /api/transactions/:id/sharing  { "shared": true | false }
  //   - 仅交易记录所有者本人可切换（管理员也不能代改）：非本人 → 403 forbidden；不存在/已删 → 404 not_found；
  //   - shared 必须是布尔值，否则 400 validation_error；
  //   - 成功 → 200 { id, is_shared: 0|1, shared, updated_at }；更新 updated_at（change_seq 由触发器自增）。
  //   - 也可在通用的 PUT /api/transactions、POST /api/transactions/sync 中直接携带 is_shared（布尔或 0/1），
  //     新建缺省为 0（私有）。
  // -------------------------------------------------------------------------
  app.patch('/api/transactions/:id/sharing', async (req) => {
    if (!isPlainObject(req.body)) throw new HttpError(400, 'validation_error', '请求体必须是 JSON 对象');
    const shared = req.body.shared;
    if (typeof shared !== 'boolean') throw new HttpError(400, 'validation_error', 'shared 必须是布尔值 true/false');
    const db = getDb();
    const { id } = req.params as { id: string };
    const row = db.prepare('SELECT id, owner_id FROM transactions WHERE id = ? AND deleted_at IS NULL').get(id) as
      | { id: string; owner_id: string }
      | undefined;
    if (!row) throw new HttpError(404, 'not_found', '交易不存在或无权访问');
    if (row.owner_id !== req.member.id) {
      throw new HttpError(403, 'forbidden', '仅交易记录所有者本人可切换共享状态');
    }
    const ts = nowIso();
    db.prepare('UPDATE transactions SET is_shared = ?, updated_at = ? WHERE id = ? AND owner_id = ? AND deleted_at IS NULL').run(
      shared ? 1 : 0,
      ts,
      id,
      req.member.id,
    );
    return { id, is_shared: shared ? 1 : 0, shared, updated_at: ts };
  });
}
