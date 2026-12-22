/**
 * LifeOS 独立监控探针（v1.6 §13.4 V7）：合并告警、去重冷却、恢复只报一次、每月试发。
 *
 * 用法（在 server/ 目录下执行）：
 *   npx tsx scripts/monitor-probe.mts --once [--json] [--state <file>] [--config <file>]
 *   npx tsx scripts/monitor-probe.mts --test [--json] [--state <file>] [--config <file>]
 *   npx tsx scripts/monitor-probe.mts --help
 *
 * 计划任务示例（独立于应用容器，建议每分钟一次；连续 3 次不可用才告警）：
 *   * * * * * cd /opt/lifeos && MONITOR_HEALTH_URL=http://127.0.0.1:3000/healthz \
 *     MONITOR_DISK_PATHS=/data MONITOR_FAILURE_THRESHOLD=3 \
 *     node /opt/lifeos/server/dist/scripts/monitor-probe.mjs --once >> /var/log/lifeos-monitor.log 2>&1
 * 每月试发一次（验证 webhook/ntfy/邮件通道）：
 *   0 9 1 * * cd /opt/lifeos && node /opt/lifeos/server/dist/scripts/monitor-probe.mjs --test >> /var/log/lifeos-monitor.log 2>&1
 *
 * 环境变量见 src/lib/monitor.ts 顶部说明（健康 URL/API Key、磁盘阈值、备份状态文件、异地状态文件、
 * 冷却分钟数、ALERT_WEBHOOK_URL/MONITOR_WEBHOOKS/NTFY_TOPIC/NTFY_SERVER/NTFY_TOKEN/ALERT_EMAIL_TO、状态文件）。
 * 安全：健康 API Key / webhook / ntfy 令牌不会出现在输出、JSON 或状态文件中；通知里的目标地址已脱敏。
 *
 * 退出码：0 正常（探测完成且无活跃告警，或 --test 发送成功）；1 有活跃告警 / 发送失败 / 执行出错；2 参数错误。
 */
import { config as loadEnv } from 'dotenv';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadMonitorConfig, runMonitorProbe, sendTestNotification } from '../src/lib/monitor.js';

const HERE = dirname(fileURLToPath(import.meta.url));
loadEnv({ path: resolve(HERE, '..', '.env') });

const USAGE = `LifeOS 独立监控探针

用法:
  npx tsx scripts/monitor-probe.mts --once [--json] [--state <file>] [--config <file>]
  npx tsx scripts/monitor-probe.mts --test [--json] [--state <file>] [--config <file>]
  npx tsx scripts/monitor-probe.mts --help

动作（缺省 --once）:
  --once    执行一次探测：健康 URL（连续 3 次失败告警）、磁盘 >85% 且增长、备份失败、
            本地/异地备份超 30 小时无成功；合并告警、冷却去重、恢复只报一次
  --test    向已配置通道发送一条测试通知（每月试发）
  --json    以 JSON 输出结果（不含密钥/令牌/原始 webhook）
  --state   指定状态文件（覆盖 MONITOR_STATE_FILE）
  --config  指定 JSON 配置文件（等价 MONITOR_CONFIG_FILE）

告警通道（至少配置一个才会真正发送）:
  ALERT_WEBHOOK_URL / MONITOR_WEBHOOKS（逗号分隔的通用 JSON webhook）
  NTFY_TOPIC（+ NTFY_SERVER 默认 https://ntfy.sh，可选 NTFY_TOKEN）
  ALERT_EMAIL_TO（本机 sendmail 命令，可用 MONITOR_SENDMAIL 指定路径）

退出码: 0 正常/发送成功；1 有活跃告警或发送失败；2 参数错误。`;

type CliArgs = { mode: 'once' | 'test' | 'help'; json: boolean; state: string | null; config: string | null; errors: string[] };

function parseArgs(argv: string[]): CliArgs {
  const out: CliArgs = { mode: 'once', json: false, state: null, config: null, errors: [] };
  let modeSet = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === '--once' || arg === '--test') {
      if (modeSet && out.mode !== (arg === '--test' ? 'test' : 'once')) out.errors.push('一次只能执行一个动作（--once / --test）');
      out.mode = arg === '--test' ? 'test' : 'once';
      modeSet = true;
    } else if (arg === '--json') {
      out.json = true;
    } else if (arg === '--help' || arg === '-h') {
      out.mode = 'help';
    } else if (arg === '--state' || arg === '--config') {
      const v = argv[++i];
      if (!v || v.startsWith('--')) {
        out.errors.push(`${arg} 缺少取值`);
      } else if (arg === '--state') {
        out.state = resolve(v);
      } else {
        out.config = resolve(v);
      }
    } else {
      out.errors.push(`未知参数：${arg}`);
    }
  }
  return out;
}

async function main(): Promise<number> {
  const args = parseArgs(process.argv.slice(2));
  if (args.errors.length > 0) {
    for (const e of args.errors) console.error(`参数错误：${e}`);
    console.error('');
    console.error(USAGE);
    return 2;
  }
  if (args.mode === 'help') {
    console.log(USAGE);
    return 0;
  }
  if (args.config) process.env['MONITOR_CONFIG_FILE'] = args.config;
  if (args.state) process.env['MONITOR_STATE_FILE'] = args.state;
  const config = loadMonitorConfig();

  try {
    if (args.mode === 'test') {
      const channels = config.webhooks.length + (config.ntfy_topic ? 1 : 0) + (config.email_to ? 1 : 0);
      if (channels === 0) {
        const msg = '未配置告警通道（ALERT_WEBHOOK_URL / MONITOR_WEBHOOKS / NTFY_TOPIC / ALERT_EMAIL_TO）';
        if (args.json) console.log(JSON.stringify({ ok: false, errors: [msg] }, null, 2));
        console.error(`[monitor] 测试告警失败：${msg}`);
        return 1;
      }
      const res = await sendTestNotification(config);
      if (args.json) console.log(JSON.stringify({ ok: res.ok, event: res.event, results: res.results }, null, 2));
      else if (res.ok) console.log(`[monitor] 测试告警已发送：${res.results.filter((r) => r.ok).map((r) => `${r.channel}:${r.target}`).join('、')}`);
      else for (const r of res.results) console.error(`[monitor] 通道失败 ${r.channel}:${r.target}：${r.error ?? '未知错误'}`);
      return res.ok ? 0 : 1;
    }

    const result = await runMonitorProbe(config);
    if (args.json) {
      console.log(JSON.stringify(result, null, 2));
    } else {
      console.log(
        `[monitor] ${result.checked_at} 健康=${result.health.ok ? 'ok' : 'fail'}（连续失败 ${result.health.consecutive_failures} 次）告警=${result.alerts.length} 恢复=${result.recovered.length} 通知=${result.notified ? '已发送' : '未发送'}`,
      );
      for (const a of result.alerts) console.log(`  [${a.severity}] ${a.key}: ${a.message}`);
      if (result.recovered.length > 0) console.log(`  已恢复：${result.recovered.join(', ')}`);
      for (const n of result.notifications) console.log(`  通知 ${n.channel}:${n.target} ${n.ok ? '成功' : `失败（${n.error ?? '未知'}）`}`);
      if (result.warning) console.log(`  提示：${result.warning}`);
    }
    return result.ok ? 0 : 1;
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    if (args.json) console.log(JSON.stringify({ ok: false, error: msg }, null, 2));
    console.error(`[monitor] 执行失败：${msg}`);
    return 1;
  }
}

process.exitCode = await main();
