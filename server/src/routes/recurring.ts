/**
 * 周期账路由：POST /api/recurring/run —— 立即为“今天（北京时间）”幂等生成周期账。
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../db/index.js';
import { runRecurringGeneration } from '../lib/recurring.js';

export function registerRecurringRoutes(app: FastifyInstance): void {
  app.post('/api/recurring/run', async () => runRecurringGeneration(getDb()));
}
