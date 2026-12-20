/**
 * CSV 账单导入路由（LifeOS 1.5.1）：POST /api/transactions/import，body { csv: string }。
 * 登录成员由全局鉴权钩子注入 req.member；解析/入库细节见 lib/import-csv.ts。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { importTransactions } from '../lib/import-csv.js';
import { HttpError } from '../lib/sync.js';

const importBody = z.object({ csv: z.string() });

export function registerImportRoutes(app: FastifyInstance): void {
  app.post('/api/transactions/import', async (req) => {
    const body = importBody.safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', '请求体需为 {"csv": "..."}');
    }
    if (body.data.csv.replace(/^\uFEFF/, '').trim() === '') {
      throw new HttpError(400, 'invalid_csv', 'CSV 内容为空');
    }
    return importTransactions(getDb(), req.member, body.data.csv);
  });
}
