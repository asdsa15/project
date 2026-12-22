/**
 * 独立监控探针 / 告警合并单测（v1.6 §13.4 V7）：假 fetch + 注入 statfs + 临时状态文件，不联网。
 * 运行：cd server && npx tsx --test test/monitor.test.ts
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  loadMonitorConfig,
  readMonitorState,
  runMonitorProbe,
  sendTestNotification,
  type MonitorConfig,
} from '../src/lib/monitor.js';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-monitor-test-'));
test.after(() => {
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

type FakeResponse = { ok: boolean; status: number; json: () => Promise<unknown> };
function jsonRes(status: number, body: unknown): FakeResponse {
  return { ok: status >= 200 && status < 300, status, json: async () => body };
}
type FetchCall = { url: string; method: string; headers: Record<string, string>; body: string | null };
function makeFetch(handler: (url: string) => FakeResponse | Error) {
  const calls: FetchCall[] = [];
  const fetchImpl = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    const headers: Record<string, string> = {};
    if (init?.headers && typeof init.headers === 'object') {
      for (const [k, v] of Object.entries(init.headers as Record<string, string>)) headers[k.toLowerCase()] = String(v);
    }
    calls.push({ url, method: init?.method ?? 'GET', headers, body: typeof init?.body === 'string' ? init.body : null });
    const out = handler(url);
    if (out instanceof Error) throw out;
    return out as unknown as Response;
  }) as unknown as typeof fetch;
  return { fetchImpl, calls };
}

function baseConfig(name: string, overrides: Partial<MonitorConfig> = {}): MonitorConfig {
  return {
    health_url: 'http://127.0.0.1:3000/healthz',
    health_api_key: 'SECRET-HEALTH-API-KEY-0123456789',
    timeout_ms: 1000,
    failure_threshold: 3,
    disk_paths: [],
    disk_usage_threshold: 0.85,
    disk_growth_min_bytes: 1000,
    backup_state_file: join(tmp, `${name}-backup-state.json`),
    offsite_state_file: null,
    backup_max_age_hours: 30,
    cooldown_minutes: 60,
    webhooks: ['https://hooks.example.com/services/SECRET-WEBHOOK-PATH?token=hook-secret'],
    ntfy_server: 'https://ntfy.example.com',
    ntfy_topic: null,
    ntfy_token: null,
    email_to: null,
    sendmail_bin: 'sendmail',
    state_file: join(tmp, `${name}-monitor-state.json`),
    service_name: 'lifeos-test',
    ...overrides,
  };
}

test('配置解析：环境变量/JSON 文件/默认值，保留敏感字段不进入输出', () => {
  const cfgFile = join(tmp, 'monitor-config.json');
  writeFileSync(cfgFile, JSON.stringify({ health_url: 'http://file-health/healthz', failure_threshold: 5, webhooks: ['https://file-hook/x'] }));
  const env: NodeJS.ProcessEnv = {
    MONITOR_CONFIG_FILE: cfgFile,
    MONITOR_HEALTH_API_KEY: 'k-123',
    MONITOR_FAILURE_THRESHOLD: '3',
    MONITOR_DISK_PATHS: '/data,/var',
    MONITOR_WEBHOOKS: 'https://a.example/hook, https://b.example/hook',
    ALERT_WEBHOOK_URL: 'https://single.example/hook',
    NTFY_TOPIC: 'lifeos-alerts',
    LIFEOS_BACKUP_STATE_FILE: join(tmp, 'env-backup-state.json'),
    LIFEOS_BACKUP_DIR: join(tmp, 'bk'),
    LIFEOS_DB_PATH: join(tmp, 'db', 'lifeos.db'),
  };
  const cfg = loadMonitorConfig(env);
  assert.equal(cfg.health_url, 'http://file-health/healthz'); // 文件提供，env 未覆盖
  assert.equal(cfg.health_api_key, 'k-123');
  assert.equal(cfg.failure_threshold, 3); // env 优先于文件 5
  assert.deepEqual(cfg.disk_paths, ['/data', '/var']);
  assert.equal(cfg.webhooks.length, 3);
  assert.equal(cfg.ntfy_topic, 'lifeos-alerts');
  assert.equal(cfg.backup_state_file, join(tmp, 'env-backup-state.json'));
  assert.equal(cfg.cooldown_minutes, 60);
  const defaults = loadMonitorConfig({});
  assert.equal(defaults.health_url, 'http://127.0.0.1:3000/healthz');
  assert.equal(defaults.failure_threshold, 3);
  assert.equal(defaults.cooldown_minutes, 60);
  assert.equal(defaults.state_file.endsWith('.lifeos-monitor-state.json'), true);
});

test('健康探测：连续 3 次失败才告警；合并去重与冷却；恢复只报一次；不泄露密钥', async () => {
  const cfg = baseConfig('health');
  let nowMs = Date.parse('2026-12-21T00:00:00.000Z');
  let healthOk = false;
  const { fetchImpl, calls } = makeFetch((url) => {
    if (url.includes('/healthz')) return healthOk ? jsonRes(200, { status: 'ok', time: 't' }) : jsonRes(503, { status: 'error' });
    return jsonRes(200, { ok: true });
  });
  const deps = { fetchImpl, now: () => nowMs };

  // 第 1、2 次失败：未到阈值不告警
  for (let i = 0; i < 2; i++) {
    const r = await runMonitorProbe(cfg, deps);
    assert.equal(r.ok, true, '未到阈值不应有活跃告警');
    assert.equal(r.health.consecutive_failures, i + 1);
    assert.equal(r.alerts.length, 0);
    assert.equal(r.notifications.length, 0);
  }
  // 第 3 次失败：触发 health_down 并发送合并通知
  const r3 = await runMonitorProbe(cfg, deps);
  assert.equal(r3.ok, false);
  assert.equal(r3.health.consecutive_failures, 3);
  assert.deepEqual(r3.alerts.map((a) => a.key), ['health_down']);
  assert.equal(r3.notifications.length, 1);
  assert.equal(r3.notifications[0]?.ok, true);
  assert.equal(r3.notifications[0]?.channel, 'webhook');
  // 通知目标脱敏：不暴露 webhook 路径/查询串
  assert.equal(r3.notifications[0]?.target.includes('SECRET-WEBHOOK-PATH'), false);
  assert.equal(r3.notifications[0]?.target.includes('hook-secret'), false);
  assert.equal(r3.notified, true);
  // 请求头带了 API Key，但结果/状态里不出现
  const healthCall = calls.find((c) => c.url.includes('/healthz'));
  assert.equal(healthCall?.headers['x-api-key'], cfg.health_api_key);
  assert.equal(JSON.stringify(r3).includes(cfg.health_api_key), false);
  const hookCall = calls.find((c) => c.url.includes('SECRET-WEBHOOK-PATH'));
  assert.ok(hookCall?.body);
  assert.equal(hookCall!.body!.includes(cfg.health_api_key), false);
  assert.ok(hookCall!.body!.includes('health_down'));
  assert.equal(JSON.stringify(readMonitorState(cfg.state_file)).includes(cfg.health_api_key), false);

  // 冷却期内重复失败：不重复发送
  nowMs += 10 * 60_000;
  calls.length = 0;
  const r4 = await runMonitorProbe(cfg, deps);
  assert.equal(r4.ok, false);
  assert.equal(r4.notifications.length, 0);
  assert.equal(r4.notified, false);
  assert.equal(calls.some((c) => c.url.includes('SECRET-WEBHOOK-PATH')), false);

  // 超过冷却期：再次提醒
  nowMs += 61 * 60_000;
  const r5 = await runMonitorProbe(cfg, deps);
  assert.equal(r5.notifications.length, 1);
  assert.equal(r5.notified, true);

  // 恢复：发送一次恢复通知；之后不再重复
  healthOk = true;
  nowMs += 60_000;
  const r6 = await runMonitorProbe(cfg, deps);
  assert.equal(r6.ok, true);
  assert.deepEqual(r6.recovered, ['health_down']);
  assert.equal(r6.notifications.length, 1);
  assert.equal(r6.notifications[0]?.ok, true);
  const stateAfter = readMonitorState(cfg.state_file);
  assert.equal(stateAfter.alerts['health_down']?.active, false);
  assert.equal(stateAfter.health.consecutive_failures, 0);
  const hookCalls = calls.filter((c) => c.url.includes('SECRET-WEBHOOK-PATH'));
  assert.ok(hookCalls[hookCalls.length - 1]?.body?.includes('已恢复'));

  calls.length = 0;
  const r7 = await runMonitorProbe(cfg, deps);
  assert.equal(r7.ok, true);
  assert.deepEqual(r7.recovered, []);
  assert.equal(r7.notifications.length, 0);
  assert.equal(calls.some((c) => c.url.includes('SECRET-WEBHOOK-PATH')), false);
});

test('磁盘：>85% 且增长才告警；首次采样不告警', async () => {
  const cfg = baseConfig('disk', { disk_paths: ['/mock'], failure_threshold: 5 });
  let used = 90 * 1024 * 1024 * 1024;
  const total = 100 * 1024 * 1024 * 1024;
  let nowMs = Date.parse('2026-12-21T00:00:00.000Z');
  const { fetchImpl } = makeFetch(() => jsonRes(200, { status: 'ok' }));
  const deps = {
    fetchImpl,
    now: () => nowMs,
    statfs: () => ({ usedBytes: used, totalBytes: total }),
  };
  const r1 = await runMonitorProbe(cfg, deps);
  assert.deepEqual(r1.alerts.map((a) => a.key).includes('disk_pressure:/mock'), false, '首次采样未增长不告警');
  // 小幅增加（< 最小增长阈值）不告警
  used += 100;
  const r2 = await runMonitorProbe(cfg, deps);
  assert.equal(r2.alerts.some((a) => a.key === 'disk_pressure:/mock'), false);
  // 超过阈值且增长 ≥ 1MiB（默认配置值）→ 告警
  used += 2 * 1024 * 1024;
  nowMs += 60_000;
  const r3 = await runMonitorProbe(cfg, deps);
  assert.ok(r3.alerts.some((a) => a.key === 'disk_pressure:/mock' && a.severity === 'warning'));
  assert.equal(r3.notifications.length, 1);
  // 使用率下降 → 恢复
  used = 40 * 1024 * 1024 * 1024;
  nowMs += 60_000;
  const r4 = await runMonitorProbe(cfg, deps);
  assert.equal(r4.alerts.length, 0);
  assert.deepEqual(r4.recovered, ['disk_pressure:/mock']);
});

test('备份状态：本地备份失败/过期、异地备份过期/失败合并告警', async () => {
  const cfg = baseConfig('backup');
  const nowMs = Date.parse('2026-12-21T12:00:00.000Z');
  const { fetchImpl, calls } = makeFetch(() => jsonRes(200, { status: 'ok' }));
  const backupState = join(tmp, 'local-backup-state.json');
  const offsiteState = join(tmp, 'offsite-state.json');
  writeFileSync(backupState, JSON.stringify({ last_status: 'error', last_error: 'disk full token=TOPSECRET', last_success_at: new Date(nowMs - 5 * 3600_000).toISOString() }));
  writeFileSync(offsiteState, JSON.stringify({ last_status: 'ok', last_success_at: new Date(nowMs - 40 * 3600_000).toISOString() }));
  const cfg2 = { ...cfg, backup_state_file: backupState, offsite_state_file: offsiteState };
  const r = await runMonitorProbe(cfg2, { fetchImpl, now: () => nowMs });
  const keys = r.alerts.map((a) => a.key).sort();
  assert.deepEqual(keys, ['backup_failed', 'offsite_backup_stale']);
  assert.equal(r.notifications.length, 1, '多个告警合并为一次通知');
  const body = calls.find((c) => c.url.includes('SECRET-WEBHOOK'))?.body ?? '';
  assert.ok(body.includes('backup_failed') && body.includes('offsite_backup_stale'));
  assert.equal(body.includes('TOPSECRET'), false);
  assert.ok(body.includes('[REDACTED]'));
  // 恢复：本地成功且异地刚成功 → 两条恢复合并一次
  writeFileSync(backupState, JSON.stringify({ last_status: 'ok', last_success_at: new Date(nowMs - 60_000).toISOString() }));
  writeFileSync(offsiteState, JSON.stringify({ last_status: 'ok', last_success_at: new Date(nowMs - 60_000).toISOString() }));
  const r2 = await runMonitorProbe(cfg2, { fetchImpl, now: () => nowMs + 60_000 });
  assert.equal(r2.alerts.length, 0);
  assert.deepEqual(r2.recovered.sort(), ['backup_failed', 'offsite_backup_stale']);
  assert.equal(r2.notifications.length, 1);
  // 异地状态文件缺失（配置了监控）→ offsite_backup_stale
  const cfg3 = { ...cfg2, backup_state_file: join(tmp, 'none.json'), offsite_state_file: join(tmp, 'no-offsite-state.json') };
  const r3 = await runMonitorProbe(cfg3, { fetchImpl, now: () => nowMs + 120_000 });
  assert.deepEqual(r3.alerts.map((a) => a.key), ['offsite_backup_stale']);
});

test('无告警通道：告警仍记录状态并给出提示；--test 发送测试通知', async () => {
  const cfg = baseConfig('nochannel', { webhooks: [], failure_threshold: 1, state_file: join(tmp, 'nc-state.json'), backup_state_file: null });
  const { fetchImpl } = makeFetch(() => jsonRes(503, { status: 'error' }));
  const r = await runMonitorProbe(cfg, { fetchImpl });
  assert.equal(r.ok, false);
  assert.equal(r.notifications.length, 0);
  assert.ok(r.warning?.includes('未配置任何告警通道'));
  assert.equal(readMonitorState(cfg.state_file).alerts['health_down']?.active, true);

  const cfg2 = baseConfig('test-send', { backup_state_file: null });
  const { fetchImpl: f2, calls } = makeFetch(() => jsonRes(200, { ok: true }));
  const t = await sendTestNotification(cfg2, { fetchImpl: f2, now: () => Date.parse('2026-12-21T00:00:00Z') });
  assert.equal(t.ok, true);
  assert.equal(t.results.length, 1);
  assert.equal(t.results[0]?.ok, true);
  const sent = calls.find((c) => c.url.includes('SECRET-WEBHOOK'));
  assert.ok(sent?.body?.includes('"type":"test"'));
  assert.equal(readMonitorState(cfg2.state_file).last_test_at, '2026-12-21T00:00:00.000Z');

  // 所有通道失败不抛错，且不推进冷却（下一轮重试）
  const cfg3 = baseConfig('failing-channel', { backup_state_file: null, failure_threshold: 1 });
  const failFetch = makeFetch(() => new Error('network down'));
  const r3 = await runMonitorProbe(cfg3, { fetchImpl: failFetch.fetchImpl });
  assert.equal(r3.ok, false);
  assert.equal(r3.notifications[0]?.ok, false);
  assert.ok(r3.warning?.includes('告警通道发送失败'));
  assert.equal(readMonitorState(cfg3.state_file).alerts['health_down'] ?? null, null, '发送失败时保留状态供下一轮重试');
});
