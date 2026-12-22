/* eslint-disable no-console */
/**
 * §13.5 每周维护报告 CLI（可由 cron / 计划任务调用；不访问网络，除非配置了 LLM 且显式 --ai）
 *
 * 用法：
 *   npx tsx scripts/weekly-report.mts --run [--week YYYY-MM-DD] [--ai]
 *   npx tsx scripts/weekly-report.mts --export [--week YYYY-MM-DD]
 *
 * 说明：
 *  - 数据库遵循 LIFEOS_DB_PATH > DB_PATH > env.DB_PATH，与主服务一致；测试/演练请指向临时 DB_PATH；
 *  - --run：生成并落库一份周报（默认当周周一，Asia/Shanghai）；--ai 需要已配置 LLM 且未暂停，失败自动回退确定性统计；
 *  - --export：把已落库的最新一份（或指定周的）报告以脱敏 Markdown 输出到 stdout；报告不自动写入代码仓库；
 *  - 暂停 (maintenance_settings.paused=1) 时 --ai 会跳过 AI 分析，仅生成确定性统计并写明原因。
 */
import { closeDb, getDb } from '../src/db/index.js';
import {
  generateWeeklyReport,
  getMaintenanceReport,
  listMaintenanceReports,
  normalizeWeekStart,
  presentMaintenanceReport,
  renderWeeklyReportMarkdown,
} from '../src/lib/weekly-maintenance.js';

type Args = { mode: 'run' | 'export' | null; week: string | null; ai: boolean; help: boolean };

function parseArgs(argv: string[]): Args {
  const args: Args = { mode: null, week: null, ai: false, help: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]!;
    if (a === '--run') args.mode = 'run';
    else if (a === '--export') args.mode = 'export';
    else if (a === '--ai') args.ai = true;
    else if (a === '--help' || a === '-h') args.help = true;
    else if (a === '--week') {
      const v = argv[i + 1];
      if (!v || v.startsWith('--')) throw new Error('--week 需要一个 YYYY-MM-DD 日期');
      args.week = v;
      i++;
    } else if (a.startsWith('--week=')) {
      args.week = a.slice('--week='.length);
    } else {
      throw new Error(`未知参数：${a}`);
    }
  }
  return args;
}

function usage(): string {
  return [
    'LifeOS 每周维护报告 CLI',
    '用法：',
    '  tsx scripts/weekly-report.mts --run [--week YYYY-MM-DD] [--ai]',
    '  tsx scripts/weekly-report.mts --export [--week YYYY-MM-DD]',
    '',
    '环境变量：',
    '  LIFEOS_DB_PATH / DB_PATH  指向目标数据库（默认 ./data/lifeos.db；测试请使用临时目录）',
    '说明：--export 输出脱敏 Markdown 到 stdout；报告保存于数据库 maintenance_reports，不写入代码仓库。',
  ].join('\n');
}

async function main(): Promise<number> {
  let args: Args;
  try {
    args = parseArgs(process.argv.slice(2));
  } catch (err) {
    console.error(err instanceof Error ? err.message : String(err));
    console.error(usage());
    return 2;
  }
  if (args.help || !args.mode) {
    console.log(usage());
    return args.help ? 0 : 2;
  }

  const db = getDb();
  try {
    if (args.mode === 'run') {
      let weekStart: string | null = null;
      if (args.week !== null) {
        try {
          weekStart = normalizeWeekStart(args.week);
        } catch (err) {
          console.error(err instanceof Error ? err.message : 'week 不合法');
          return 2;
        }
      }
      const result = await generateWeeklyReport(db, {
        weekStart,
        useAi: args.ai,
        generatedBy: 'cli:weekly-report',
      });
      const r = result.report;
      console.log(
        JSON.stringify(
          {
            ok: true,
            report_id: r.id,
            week_start: r.week_start,
            week_end: r.week_end,
            generated_at: r.generated_at,
            paused: result.paused,
            ai_used: r.ai_used,
            ai_error: r.ai_error,
            ai_skipped_reason: result.ai_skipped_reason,
            sample_sufficient: r.stats.sample?.sufficient ?? false,
            sample_note: r.stats.sample?.sample_note ?? '',
          },
          null,
          2,
        ),
      );
      return 0;
    }

    // export
    let row;
    if (args.week !== null) {
      let weekStart: string;
      try {
        weekStart = normalizeWeekStart(args.week);
      } catch (err) {
        console.error(err instanceof Error ? err.message : 'week 不合法');
        return 2;
      }
      row = listMaintenanceReports(db, { weekStart, limit: 1 })[0];
      if (!row) {
        console.error(`未找到 ${weekStart} 的周报，请先执行 --run --week ${weekStart}`);
        return 1;
      }
    } else {
      row = listMaintenanceReports(db, { limit: 1 })[0];
      if (!row) {
        console.error('尚无已生成的周报，请先执行 --run');
        return 1;
      }
    }
    const full = getMaintenanceReport(db, row.id)!;
    process.stdout.write(renderWeeklyReportMarkdown(presentMaintenanceReport(full)));
    return 0;
  } finally {
    closeDb();
  }
}

main()
  .then((code) => {
    process.exitCode = code;
  })
  .catch((err) => {
    console.error('[weekly-report] 失败：', err instanceof Error ? err.message : String(err));
    process.exitCode = 1;
  });
