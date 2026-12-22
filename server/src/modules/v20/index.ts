/**
 * LifeOS v1.8 → v2.0 · server-v20 路由聚合入口
 *
 * 在 app.ts 中（鉴权 onRequest 钩子注册之后、与其它 registerXxxRoutes 并列）调用一次：
 *   import { registerV20Routes } from './modules/v20/index.js';
 *   registerV20Routes(app);
 *
 * 注册的全部端点：
 *   资产周期维护：GET/POST /api/assets/:assetId/maintenance(-plans)、PUT/PATCH/DELETE /api/assets/maintenance-plans/:planId、
 *                 POST /api/assets/maintenance-plans/:planId/complete
 *   资产票据文档：GET/POST /api/assets/:assetId/documents、DELETE /api/assets/documents/:id
 *   家庭共同回忆：GET /api/family/memories/feed
 *   家庭公共周报：GET /api/reports/family/weekly
 *   管理员公告：GET/POST /api/admin/announcements、PATCH/DELETE /api/admin/announcements/:id、
 *               GET /api/announcements、POST /api/announcements/:id/read|dismiss
 */
import type { FastifyInstance } from 'fastify';
import { registerAnnouncementRoutes } from './announcements.js';
import { registerAssetMaintenanceRoutes } from './asset-maintenance.js';
import { registerFamilyMemoriesRoutes } from './family-memories.js';
import { registerFamilyWeeklyReportRoutes } from './family-weekly.js';

export function registerV20Routes(app: FastifyInstance): void {
  registerAssetMaintenanceRoutes(app);
  registerFamilyMemoriesRoutes(app);
  registerFamilyWeeklyReportRoutes(app);
  registerAnnouncementRoutes(app);
}

export {
  runAssetMaintenanceDue,
  reconcileAssetDocumentsFts,
  ASSET_MAINTENANCE_RULE_NAME,
  ASSET_MAINTENANCE_DEFAULT_THRESHOLD_DAYS,
  isAssetVisibleToMember,
  registerAssetMaintenanceRoutes,
} from './asset-maintenance.js';
export type {
  AssetMaintenanceDueOptions,
  AssetMaintenanceDueReminder,
  AssetMaintenanceDueResult,
  AssetRow,
  AssetDocumentRow,
  MaintenancePlanRow,
  MaintenanceLogRow,
} from './asset-maintenance.js';
export { buildFamilyMemoriesFeed, registerFamilyMemoriesRoutes } from './family-memories.js';
export type {
  FamilyMemoriesFeed,
  OnThisDayItem,
  YearMapEntry,
  SameCityEntry,
} from './family-memories.js';
export { registerAnnouncementRoutes } from './announcements.js';
export { buildFamilyWeeklyReport, registerFamilyWeeklyReportRoutes } from './family-weekly.js';
export type {
  FamilyWeeklyReport,
  SharedExpensesReport,
  FamilyHandoffsReport,
  FamilyFootprintReport,
} from './family-weekly.js';
