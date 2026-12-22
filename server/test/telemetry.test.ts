/**
 * 可观测性单测（v1.6 §13.4 V7）：可选 OTLP/Sentry 导出（默认关闭、失败隔离、脱敏/熔断）、
 * Prometheus /metrics 鉴权、/healthz 最小化、查询令牌不落日志/指标。
 * 运行：cd server && npx tsx --test test/telemetry.test.ts
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createTelemetry, parseSentryDsn, resetTelemetryForTests } from '../src/lib/telemetry.js';
import { MetricsRegistry } from '../src/lib/metrics.js';
import { maskSecretUrl, scrubText, scrubUrl } from '../src/lib/redact.js';

const APP_VERSION_FOR_TEST = (readFileSync(new URL('../../app/pubspec.yaml', import.meta.url), 'utf8').match(/^version:\s*([^+\s]+)/m)?.[1] ?? '');

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-telemetry-test-'));
process.env['DB_PATH'] = join(TEST_ROOT, 'lifeos.db');
process.env['BACKUP_DIR'] = join(TEST_ROOT, 'backups');
process.env['LOG_LEVEL'] = 'info';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-telemetry-test-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['OTEL_EXPORTER_OTLP_ENDPOINT', 'OTEL_SDK_DISABLED', 'GLITCHTIP_DSN', 'SENTRY_DSN', 'METRICS_TOKEN']) {
  delete process.env[k];
}

test.after(() => {
  resetTelemetryForTests();
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

type FetchCall = { url: string; headers: Record<string, string>; body: string };
function fakeFetch(handler: (url: string) => { ok: boolean; status: number } | Error) {
  const calls: FetchCall[] = [];
  const f = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    const headers: Record<string, string> = {};
    if (init?.headers && typeof init.headers === 'object') {
      for (const [k, v] of Object.entries(init.headers as Record<string, string>)) headers[k.toLowerCase()] = String(v);
    }
    calls.push({ url, headers, body: typeof init?.body === 'string' ? init.body : '' });
    const out = handler(url);
    if (out instanceof Error) throw out;
    return out as unknown as Response;
  }) as unknown as typeof fetch;
  return { f, calls };
}

test('脱敏工具：查询 token / 凭据文本 / webhook URL', () => {
  assert.equal(scrubUrl('/api/export/ics?token=lof_secret123&member=m1'), '/api/export/ics?token=[REDACTED]&member=m1');
  assert.equal(scrubUrl('/healthz'), '/healthz');
  assert.equal(scrubUrl('/dashboard?foo=1&api_key=abc'), '/dashboard?foo=1&api_key=[REDACTED]');
  assert.equal(scrubText('failed token=lof_abcdefgh12345&x=1'), 'failed token=[REDACTED]&x=1');
  assert.equal(scrubText('Authorization: Bearer abcdefghijklmnop'), 'Authorization: Bearer [REDACTED]');
  assert.equal(scrubText('url https://user:pass@example.com/x').includes('pass'), false);
  assert.equal(scrubText('key lof_abcdefgh12345 here').includes('lof_abcdefgh12345'), false);
  assert.equal(maskSecretUrl('https://hooks.example.com/services/SECRET?token=abc').includes('SECRET'), false);
  assert.equal(maskSecretUrl('https://hooks.example.com/services/SECRET?token=abc').includes('hooks.example.com'), true);
});

test('遥测默认关闭：未配置 env 时 no-op，不发起任何请求', async () => {
  const { f, calls } = fakeFetch(() => ({ ok: true, status: 200 }));
  const t = createTelemetry({ env: {}, fetchImpl: f, flushIntervalMs: 0 });
  t.recordHttpRequest({ requestId: 'r1', method: 'GET', route: '/healthz', status: 200, durationMs: 3 });
  t.captureError(new Error('boom token=SECRET'));
  await t.flush();
  await t.close();
  assert.equal(calls.length, 0);
  const st = t.status();
  assert.equal(st.otel.enabled, false);
  assert.equal(st.error_reporter.enabled, false);
  assert.equal(st.otel.exported_spans, 0);
});

test('OTLP 导出：成功发送脱敏 span，端点自动补 /v1/traces', async () => {
  const { f, calls } = fakeFetch(() => ({ ok: true, status: 200 }));
  const t = createTelemetry({
    env: { OTEL_EXPORTER_OTLP_ENDPOINT: 'http://collector.example:4318/', OTEL_SERVICE_NAME: 'lifeos-test', OTEL_SAMPLING_RATIO: '1' },
    fetchImpl: f,
    flushIntervalMs: 0,
    batchSize: 1,
  });
  t.recordHttpRequest({ requestId: 'req-1', method: 'get', route: '/api/export/ics', status: 200, durationMs: 12 });
  await t.flush();
  assert.equal(calls.length, 1);
  assert.equal(calls[0]?.url, 'http://collector.example:4318/v1/traces');
  const payload = JSON.parse(calls[0]!.body) as any;
  const span = payload.resourceSpans[0].scopeSpans[0].spans[0];
  assert.equal(span.name, 'GET /api/export/ics');
  assert.equal(span.attributes.some((a: any) => String(a.value.stringValue ?? '').includes('token=')), false);
  assert.equal(calls[0]!.body.includes('SECRET'), false);
  const st = t.status();
  assert.equal(st.otel.enabled, true);
  assert.equal(st.otel.exported_spans, 1);
  assert.equal(st.otel.failures, 0);
  await t.close();
});

test('导出失败隔离与熔断：观测端不可用不影响调用方，连续失败后暂停请求', async () => {
  const { f, calls } = fakeFetch(() => new Error('collector down'));
  const t = createTelemetry({
    env: { OTEL_EXPORTER_OTLP_ENDPOINT: 'http://collector.example:4318', OTEL_SAMPLING_RATIO: '1' },
    fetchImpl: f,
    flushIntervalMs: 0,
    batchSize: 1,
    failureThreshold: 2,
  });
  // 记录请求从不抛错
  t.recordHttpRequest({ requestId: 'r1', method: 'GET', route: '/a', status: 500, durationMs: 5 });
  await t.flush();
  t.recordHttpRequest({ requestId: 'r2', method: 'GET', route: '/b', status: 200, durationMs: 5 });
  await t.flush();
  const afterFailures = calls.length;
  assert.equal(afterFailures, 2);
  const st1 = t.status();
  assert.equal(st1.otel.failures, 2);
  assert.equal(st1.otel.circuit_open, true);
  // 熔断期间：新 span 被丢弃，不再发起网络请求
  t.recordHttpRequest({ requestId: 'r3', method: 'GET', route: '/c', status: 200, durationMs: 5 });
  await t.flush();
  assert.equal(calls.length, afterFailures);
  assert.ok(t.status().otel.dropped_spans >= 3);
  await t.close();
});

test('Sentry/GlitchTip 兼容错误上报：DSN 解析、信封格式、脱敏、失败静默', async () => {
  assert.deepEqual(parseSentryDsn('https://pubkey@glitchtip.example.com/42'), { url: 'https://glitchtip.example.com/api/42/envelope/', key: 'pubkey' });
  assert.equal(parseSentryDsn('not-a-dsn'), null);

  const { f, calls } = fakeFetch(() => ({ ok: true, status: 200 }));
  const t = createTelemetry({
    env: { GLITCHTIP_DSN: 'https://pubkey@glitchtip.example.com/42' },
    fetchImpl: f,
    flushIntervalMs: 0,
  });
  t.captureError(new Error('failed token=SECRETVALUE'), { route: '/api/export/ics?token=SECRETVALUE', requestId: 'req-9' });
  await t.close(); // 等待在途发送完成
  assert.equal(calls.length, 1);
  assert.equal(calls[0]?.url, 'https://glitchtip.example.com/api/42/envelope/');
  assert.ok(calls[0]?.headers['x-sentry-auth']?.includes('sentry_key=pubkey'));
  const lines = calls[0]!.body.trim().split('\n');
  assert.equal(lines.length, 3);
  const event = JSON.parse(lines[2]!) as any;
  assert.equal(event.level, 'error');
  assert.ok(event.message.formatted.includes('[REDACTED]'));
  assert.equal(calls[0]!.body.includes('SECRETVALUE'), false);
  // route 标签只保留路径模板（不含查询串）
  assert.equal(event.tags.route.includes('?'), false);
  assert.equal(t.status().error_reporter.sent, 1);

  // 发送失败时静默且计数
  const failF = fakeFetch(() => new Error('sentry down'));
  const t2 = createTelemetry({ env: { SENTRY_DSN: 'https://k@errors.example.com/7' }, fetchImpl: failF.f, flushIntervalMs: 0 });
  t2.captureError(new Error('x'));
  await t2.close();
  assert.equal(failF.calls.length, 1);
  assert.equal(t2.status().error_reporter.failures, 1);
});

test('MetricsRegistry：计数器/仪表/直方图 Prometheus 文本与标签转义', () => {
  const m = new MetricsRegistry();
  m.inc('lifeos_http_requests_total', { route: '/api/sync/pull', method: 'POST', status: '200' });
  m.inc('lifeos_http_requests_total', { route: '/api/sync/pull', method: 'POST', status: '200' });
  m.inc('lifeos_errors_total', { route: '/x', status: '500' }, 2);
  m.setGauge('lifeos_backup_last_success_timestamp_seconds', {}, 1700000000);
  m.observe('lifeos_http_request_duration_ms', { route: '/a' }, 15);
  const text = m.render();
  assert.ok(text.includes('# TYPE lifeos_http_requests_total counter'));
  assert.ok(text.includes('lifeos_http_requests_total{method="POST",route="/api/sync/pull",status="200"} 2'));
  assert.ok(text.includes('lifeos_errors_total{route="/x",status="500"} 2'));
  assert.ok(text.includes('lifeos_backup_last_success_timestamp_seconds 1700000000'));
  assert.ok(text.includes('lifeos_http_request_duration_ms_bucket{le="10",route="/a"} 0'));
  assert.ok(text.includes('lifeos_http_request_duration_ms_bucket{le="25",route="/a"} 1'));
  assert.ok(text.includes('lifeos_http_request_duration_ms_bucket{le="+Inf",route="/a"} 1'));
  assert.ok(text.includes('lifeos_http_request_duration_ms_count{route="/a"} 1'));
});

test('HTTP 契约：/healthz 最小化、/metrics 鉴权、日志与指标不泄露查询令牌、诊断端仅管理员', async () => {
  const { buildApp } = await import('../src/app.js');
  const { bootstrapAdmin } = await import('../src/auth/index.js');
  bootstrapAdmin();
  const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
  let logs = '';
  const app = await buildApp({
    loggerStream: {
      write: (msg: string) => {
        logs += msg;
      },
    },
  });
  try {
    // 1) /healthz 只给必要状态
    const hz = await app.inject({ method: 'GET', url: '/healthz' });
    assert.equal(hz.statusCode, 200);
    const hzBody = hz.json() as Record<string, unknown>;
    assert.deepEqual(Object.keys(hzBody).sort(), ['status', 'time']);
    assert.equal(hzBody['status'], 'ok');
    const ver = await app.inject({ method: 'GET', url: '/api/app/version' });
    assert.equal((ver.json() as any).version, APP_VERSION_FOR_TEST);

    // 2) 查询令牌不落日志：带 ?token= 的日历订阅请求（无效令牌 → 401），日志只出现脱敏值
    const secret = 'lof_SUPERSECRETTOKEN1234567890';
    const ics = await app.inject({ method: 'GET', url: `/api/export/ics?token=${secret}&member=m1` });
    assert.equal(ics.statusCode, 401);
    // 合法令牌：日志同样不含令牌
    const icsOk = await app.inject({ method: 'GET', url: `/dashboard?token=${ADMIN_KEY}` });
    assert.equal(icsOk.statusCode, 200);
    assert.equal(logs.includes(secret), false, '日志不得包含查询令牌原值');
    assert.equal(logs.includes(ADMIN_KEY), false, '日志不得包含 API Key 原值');
    assert.ok(logs.includes('[REDACTED]'), '日志 URL 应脱敏为 [REDACTED]');

    // 3) /metrics：配置 METRICS_TOKEN 后必须带私有令牌；查询串 token 不可用
    process.env['METRICS_TOKEN'] = 'metrics-private-token-xyz';
    const noAuth = await app.inject({ method: 'GET', url: '/metrics' });
    assert.equal(noAuth.statusCode, 403);
    const wrong = await app.inject({ method: 'GET', url: '/metrics', headers: { 'x-metrics-token': 'wrong' } });
    assert.equal(wrong.statusCode, 403);
    const queryToken = await app.inject({ method: 'GET', url: '/metrics?token=metrics-private-token-xyz' });
    assert.equal(queryToken.statusCode, 403, '/metrics 不接受查询串令牌');
    const ok = await app.inject({ method: 'GET', url: '/metrics', headers: { 'x-metrics-token': 'metrics-private-token-xyz' } });
    assert.equal(ok.statusCode, 200);
    assert.match(String(ok.headers['content-type']), /text\/plain/);
    assert.ok(ok.body.includes('lifeos_http_requests_total'));
    assert.ok(ok.body.includes('route="/api/export/ics"'));
    assert.equal(ok.body.includes(secret), false, '指标标签不得包含查询令牌值');
    assert.equal(ok.body.includes('metrics-private-token-xyz'), false);
    // Bearer 也可以
    const okBearer = await app.inject({ method: 'GET', url: '/metrics', headers: { authorization: 'Bearer metrics-private-token-xyz' } });
    assert.equal(okBearer.statusCode, 200);

    // 4) 未配置 METRICS_TOKEN：仅回环地址可访问（inject 默认 127.0.0.1）；带令牌的请求不记录原值
    delete process.env['METRICS_TOKEN'];
    const loopback = await app.inject({ method: 'GET', url: '/metrics' });
    assert.equal(loopback.statusCode, 200);
    assert.ok(loopback.body.includes('lifeos_http_requests_total'));
    // 非回环地址被拒绝
    const remote = await app.inject({ method: 'GET', url: '/metrics', remoteAddress: '203.0.113.9' });
    assert.equal(remote.statusCode, 403);

    // 5) 鉴权诊断端：管理员 200 且含备份状态/遥测开关；普通成员 403；未认证 401
    const anon = await app.inject({ method: 'GET', url: '/api/diagnostics/health' });
    assert.equal(anon.statusCode, 401);
    const created = await app.inject({
      method: 'POST',
      url: '/api/members',
      headers: { 'x-api-key': ADMIN_KEY },
      payload: { name: '成员甲' },
    });
    assert.equal(created.statusCode, 201);
    const memberKey = (created.json() as { api_key: string }).api_key;
    const member = await app.inject({ method: 'GET', url: '/api/diagnostics/health', headers: { 'x-api-key': memberKey } });
    assert.equal(member.statusCode, 403);
    const diag = await app.inject({ method: 'GET', url: '/api/diagnostics/health', headers: { 'x-api-key': ADMIN_KEY } });
    assert.equal(diag.statusCode, 200);
    const body = diag.json() as any;
    assert.equal(body.status, 'ok');
    assert.equal(body.db, 'ok');
    assert.equal(body.version, APP_VERSION_FOR_TEST);
    assert.equal(typeof body.instance, 'string');
    assert.equal(body.generation, 1);
    assert.equal(typeof body.members, 'number');
    assert.equal(typeof body.uptime_ms, 'number');
    assert.ok(body.backup && body.backup.timezone === 'Asia/Shanghai');
    assert.equal(typeof body.backup.effective_keep, 'number');
    assert.equal(body.telemetry.otel.enabled, false);
    assert.equal(body.metrics.token_required, false);

    // 6) 备份状态接口 GET /api/admin/backup：管理员可读（有效保留份数/时区/下次计划/最近备份），成员 403
    const backupMember = await app.inject({ method: 'GET', url: '/api/admin/backup', headers: { 'x-api-key': memberKey } });
    assert.equal(backupMember.statusCode, 403);
    const backupStatus = await app.inject({ method: 'GET', url: '/api/admin/backup', headers: { 'x-api-key': ADMIN_KEY } });
    assert.equal(backupStatus.statusCode, 200);
    const bs = backupStatus.json() as any;
    assert.equal(typeof bs.effective_keep, 'number');
    assert.equal(bs.timezone, 'Asia/Shanghai');
    assert.equal(bs.schedule, '0 3 * * *');
    assert.equal(typeof bs.next_run_at, 'string');
    assert.equal(typeof bs.next_run_local, 'string');
    assert.equal(typeof bs.count, 'number');
    assert.ok('last_backup' in bs);
    assert.ok('last_attempt' in bs);
  } finally {
    await app.close();
  }
});
