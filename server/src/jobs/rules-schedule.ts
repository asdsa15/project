/**
 * 定时任务：
 *  - 每日 08:30（东八区）执行自动化规则引擎（订阅/证件临期提醒 + 目标进度重算）
 *  - 每周日 21:00（东八区）为每位活跃成员生成各自的私有 AI 周报
 */
import cron from 'node-cron';
import type { ScheduledTask } from 'node-cron';
import { getDb } from '../db/index.js';
import type { Member } from '../auth/index.js';
import { runAutomationRules } from '../lib/rules.js';
import { generateWeeklyReportForMember } from '../lib/weekly-report.js';

type Logger = { info: (msg: string) => void; error: (err: unknown, msg?: string) => void };

const tasks: ScheduledTask[] = [];

export function startRulesSchedule(log: Logger): void {
  tasks.push(
    cron.schedule(
      '30 8 * * *',
      () => {
        try {
          const res = runAutomationRules();
          log.info(
            `[rules] 规则引擎执行完成 subs=${res.subTodosCreated} certs=${res.certTodosCreated} goals=${res.goalsUpdated}`,
          );
        } catch (err) {
          log.error(err, '[rules] 规则引擎执行失败');
        }
      },
      { timezone: 'Asia/Shanghai' },
    ),
  );

  tasks.push(
    cron.schedule(
      '0 21 * * 0',
      () => {
        void (async () => {
          try {
            const members = getDb()
              .prepare(`SELECT id, name, role FROM members WHERE deleted_at IS NULL AND is_active = 1`)
              .all() as Member[];
            for (const m of members) {
              // 周日 21:00 是本周收官：对当周显式重算一次最新快照（历史周不经过此任务）。
              const r = await generateWeeklyReportForMember(m, { force: true });
              log.info(`[weekly] 已生成 ${m.name} 周报 week=${r.week_start_date} llm=${r.llm_used}`);
            }
          } catch (err) {
            log.error(err, '[weekly] 周报定时任务执行失败');
          }
        })();
      },
      { timezone: 'Asia/Shanghai' },
    ),
  );

  log.info('[rules] 已启用每日 08:30 规则引擎与每周日 21:00 AI 周报任务');
}

export function stopRulesSchedule(): void {
  while (tasks.length > 0) {
    tasks.pop()?.stop();
  }
}
