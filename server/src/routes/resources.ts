import type { FastifyInstance, FastifyReply } from 'fastify';
import { createHash } from 'node:crypto';
import { z } from 'zod';
import { RESOURCES, findResource, pkColumns } from '../lib/resources.js';
import { HttpError, findRow, listRecycle, listRows, restoreRow, softDelete, upsertRow } from '../lib/sync.js';

const SyncQuery = z.object({
  since: z.string().datetime({ offset: true }).optional(),
  offset: z.coerce.number().int().nonnegative().safe().default(0),
  limit: z.coerce.number().int().positive().max(2000).optional(),
  includeDeleted: z
    .union([z.literal('1'), z.literal('true'), z.literal('0'), z.literal('false')])
    .optional(),
  // 新协议（keyset）：cursor=上一页 next_cursor；after_seq=从某变更序号之后开始（首次增量可传已有的游标序号）
  cursor: z.string().min(1).max(2048).optional(),
  after_seq: z.coerce.number().int().nonnegative().safe().optional(),
});

// daily_metrics / member_settings 无 id 列，upsertRow 内会按资源主键做严格校验
const UpsertBody = z
  .object({ id: z.string().min(1).optional() })
  .passthrough();

export async function registerResourceRoutes(app: FastifyInstance): Promise<void> {
  // 回收站：登录后只看当前成员可见的已软删行（private / owner_write_family_read 只看自己的，shared 全部），
  // 按 deleted_at DESC，最多 200 条。单资源缺表/查询失败时跳过该资源，不影响其他资源。
  app.get('/api/recycle', async (req) => ({ items: listRecycle(req.member) }));

  for (const def of RESOURCES) {
    const base = `/api/${def.path}`;

    app.get(base, async (req, reply) => {
      const q = SyncQuery.safeParse(req.query);
      if (!q.success) {
        throw new HttpError(400, 'invalid_query', q.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '));
      }
      const keyset = q.data.cursor !== undefined || q.data.after_seq !== undefined;
      if (keyset && (q.data.cursor !== undefined && q.data.after_seq !== undefined)) {
        throw new HttpError(400, 'invalid_query', 'cursor 与 after_seq 不能同时传入');
      }
      if (keyset && q.data.since !== undefined) {
        throw new HttpError(400, 'invalid_query', '旧协议 since 不能与新协议 cursor/after_seq 混用');
      }
      const includeDeleted = q.data.includeDeleted === '1' || q.data.includeDeleted === 'true';
      let result: ReturnType<typeof listRows>;
      try {
        result = listRows(def, req.member, {
          since: q.data.since,
          offset: q.data.offset,
          limit: q.data.limit,
          includeDeleted,
          cursor: q.data.cursor,
          afterSeq: q.data.after_seq,
        });
      } catch (err) {
        if (err instanceof HttpError) throw err;
        // 单资源不可用（缺表/缺列/旧库半升级等）：503 resource_unavailable，不返回 500 裸错，也不影响其他资源
        return sendResourceUnavailable(reply, def.path, err);
      }
      const { rows, cursor } = result;

      reply.header('x-lifeos-cursor', cursor ?? '');
      // 旧协议（since/offset）在原有字段基础上追加 next_seq；新协议额外返回 next_cursor / has_more / next_seq，
      // 并在 rows 中附带 change_seq 供客户端逐条比对版本。next_cursor 总是最后一条已返回行的
      // 游标（最后页也返回），客户端应在整批成功后再原子落盘并保存它；空页时为 null。
      // next_seq 为响应时刻的全局 sync_counter 值（>= 本页所有行的 change_seq），客户端整批成功后可保存为下次的 after_seq。
      const page = result.mode === 'keyset'
        ? {
            resource: def.path,
            count: rows.length,
            cursor: result.next_cursor ?? null,
            rows,
            next_cursor: result.next_cursor ?? null,
            has_more: result.has_more ?? false,
            next_seq: result.next_seq,
          }
        : {
            resource: def.path,
            count: rows.length,
            cursor,
            rows,
            next_offset: rows.length === (q.data.limit ?? 2000) ? q.data.offset + rows.length : null,
            next_seq: result.next_seq,
          };
      const tag = '"' + createHash('sha256').update(req.member.id).update(JSON.stringify(page)).digest('hex') + '"';
      reply.header('etag', tag).header('cache-control','private, no-cache').header('vary','X-API-Key');
      if (req.headers['if-none-match'] === tag) return reply.code(304).send();
      return page;
    });

    app.get(`${base}/:id`, async (req, reply) => {
      const { id } = req.params as { id: string };
      try {
        return { row: findRow(def, req.member, id) };
      } catch (err) {
        if (err instanceof HttpError) throw err;
        return sendResourceUnavailable(reply, def.path, err);
      }
    });

    if (!def.writable) {
      // v1.7：task-handoffs 仅允许自定义路由写入；通用 upsert/sync/delete/restore 一律 405
      if (def.path === 'task-handoffs') {
        const rejectReadonly = async () => {
          throw new HttpError(405, 'readonly', `${def.path} 仅支持自定义接口写入，通用资源写入已禁用`);
        };
        app.put(base, rejectReadonly);
        app.post(`${base}/sync`, rejectReadonly);
        app.delete(`${base}/:id`, rejectReadonly);
        app.post(`${base}/:id/restore`, rejectReadonly);
      }
      continue;
    }

    app.put(base, async (req, reply) => {
      const body = UpsertBody.safeParse(req.body);
      if (!body.success) {
        throw new HttpError(400, 'invalid_body', body.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '));
      }
      let result: ReturnType<typeof upsertRow>;
      try {
        result = upsertRow(def, req.member, body.data as Record<string, unknown>);
      } catch (err) {
        if (err instanceof HttpError) throw err;
        return sendResourceUnavailable(reply, def.path, err);
      }
      reply.code(result.action === 'inserted' ? 201 : 200);
      return { resource: def.path, ...result };
    });

    app.post(`${base}/sync`, async (req, reply) => {
      const payload = z
        .object({ rows: z.array(UpsertBody).max(500) })
        .safeParse(req.body);
      if (!payload.success) {
        throw new HttpError(400, 'invalid_body', payload.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '));
      }

      const results: Array<Record<string, unknown>> = [];
      for (const row of payload.data.rows) {
        try {
          // 先展开结果再写 id/ok，避免被 upsertRow 返回的同名 id 覆盖掉
          results.push({ ...upsertRow(def, req.member, row as Record<string, unknown>), id: row.id, ok: true });
        } catch (err) {
          if (err instanceof HttpError) {
            results.push({ ...(err.extra ?? {}), id: row.id, ok: false, code: err.code, message: err.message });
          } else {
            return sendResourceUnavailable(reply, def.path, err);
          }
        }
      }
      reply.code(200);
      return { resource: def.path, applied: results.filter((r) => r['ok']).length, results };
    });

    app.delete(`${base}/:id`, async (req, reply) => {
      const { id } = req.params as { id: string };
      try {
        const result = softDelete(def, req.member, id);
        return { resource: def.path, ...result, deleted: true };
      } catch (err) {
        if (err instanceof HttpError) throw err;
        return sendResourceUnavailable(reply, def.path, err);
      }
    });

    // 恢复软删记录（1.5.0）：成功 {restored:true,item}；已活跃幂等 {restored:false,item}；
    // 不存在/无权 404；唯一约束冲突 409 unique_conflict；校验可见性与 owner（见 sync.restoreRow）。
    app.post(`${base}/:id/restore`, async (req, reply) => {
      const { id } = req.params as { id: string };
      try {
        const result = restoreRow(def, req.member, id);
        return { resource: def.path, ...result };
      } catch (err) {
        if (err instanceof HttpError) throw err;
        return sendResourceUnavailable(reply, def.path, err);
      }
    });
  }

  // 资源目录，便于客户端发现；附带必填与枚举约束，客户端可本地校验
  app.get('/api', async () => ({
    resources: RESOURCES.map((r) => ({
      path: r.path,
      visibility: r.visibility,
      writable: r.writable,
      fields: r.fields,
      required: r.required ?? [],
      enums: r.enums ?? {},
    })),
  }));
}

export { findResource };

/** 单资源不可用（缺表/缺列/查询异常）统一响应：503 + code/resource，不冒成 500。 */
function sendResourceUnavailable(reply: FastifyReply, resource: string, err: unknown) {
  reply.request.log.warn(
    { resource, err: err instanceof Error ? err.message : String(err) },
    'resource unavailable',
  );
  return reply.code(503).send({
    error: 'resource_unavailable',
    code: 'resource_unavailable',
    resource,
    message: `资源 ${resource} 暂不可用，请稍后再试`,
  });
}
