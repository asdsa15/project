/**
 * LifeOS v1.7 自定义路由汇总注册（由 app.ts 末尾调用）。
 *  - handoffs.ts    POST /api/task-handoffs、POST /api/task-handoffs/:id/respond
 *  - fixedCosts.ts  GET  /api/fixed-costs/upcoming
 *  - reconcile.ts   GET  /api/reconcile/today
 */
import type { FastifyInstance } from 'fastify';
import { registerHandoffRoutes } from './handoffs.js';
import { registerFixedCostRoutes } from './fixedCosts.js';
import { registerReconcileRoutes } from './reconcile.js';

export function registerV17Routes(app: FastifyInstance): void {
  registerHandoffRoutes(app);
  registerFixedCostRoutes(app);
  registerReconcileRoutes(app);
}
