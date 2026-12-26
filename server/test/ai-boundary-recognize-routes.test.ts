/**
 * 截图识别各入口（§2 数据边界，服务端侧）：
 * - 各路由使用允许型固定 kind，并对可选的端侧 OCR 提示 ocr_hint 跑 checkRecognizeBoundary；
 *   提示命中健康/用药、证件、保单、取件凭证等敏感文本时，在调用云端模型前 403，且云端请求数为 0。
 * - 普通提示 / 不传提示时原识别链路照常工作（不误伤普通运动截图、小票、歌单、课表）。
 * - ocr_hint 仅作为不可信输入参与边界检查，不注入提示词（云端请求原文里不出现提示文本）。
 * - 通用 /api/recognize-image 对禁发 kind（medication/certificate）保持 403 且零云端请求。
 *
 * 残留：服务端只能校验「客户端声明的 kind + 客户端提供的 OCR 提示」，无法独立 OCR 验证图片像素内容；
 * 真正兜底仍依赖客户端本机 OCR 预检，需真机/抓包验收。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync } from 'node:fs';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type Json = Record<string, any>;
const captured: string[] = [];
const fakeServer = createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    captured.push(raw);
    const body = JSON.parse(raw || '{}') as Json;
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(
      JSON.stringify({
        model: body['model'] ?? 'fake-main',
        // '{}' 对六条识别链路都是合法空结果：健康字段全 null、歌单空、小票空、课表空、支付事件空。
        choices: [{ index: 0, message: { content: '{}' }, finish_reason: 'stop' }],
        usage: { prompt_tokens: 12, completion_tokens: 4, total_tokens: 16 },
      }),
    );
  });
});
await new Promise<void>((resolve) => fakeServer.listen(0, '127.0.0.1', () => resolve()));
const port = (fakeServer.address() as AddressInfo).port;

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-ai-boundary-recognize-'));
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = 'lof_ai_boundary_recognize_admin_key_0123456789';
process.env.LIFEOS_ADMIN_NAME = '边界管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
process.env.LLM_API_KEY = 'sk-test-key-0123456789';
process.env.LLM_BASE_URL = `http://127.0.0.1:${port}/v1`;
process.env.LLM_MODEL = 'fake-main';
process.env.LLM_PROFILE_MAIN_MAX_CONTEXT = '24000';
process.env.LLM_PROFILES = 'main';
process.env.LLM_STATE_PERSIST = '0';
process.env.AI_WINDOW_TOKEN_LIMIT = '5000000';

const { buildApp } = await import('../src/app.js');
const { bootstrapAdmin } = await import('../src/auth/index.js');
bootstrapAdmin();
const app = await buildApp();
const ADMIN_KEY = process.env.LIFEOS_ADMIN_KEY;

// 1x1 PNG（合法魔数与体积，走正常识别链路用；被拦截的用例在解码前就已 403）
const PNG_B64 =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

type RecognizeCase = {
  name: string;
  url: string;
  /** 路由侧固定 kind（文档性说明） */
  fixedKind: string;
  /** 可选 OCR 提示命中后预期的 403 错误码 */
  blockedHint: string;
  blockedCode: string;
  /** 普通提示（绝不应被误拦，且不得出现在模型请求里） */
  benignHint: string;
  /** 生成请求体；hint 为 undefined 时不带 ocr_hint */
  payload: (hint: string | undefined) => Json;
};

const imageBody = (hint: string | undefined): Json => ({
  image_base64: PNG_B64,
  mime: 'image/png',
  ...(hint === undefined ? {} : { ocr_hint: hint }),
});

const CASES: RecognizeCase[] = [
  {
    name: '健康截图（固定 kind=health）',
    url: '/api/health/recognize',
    fixedKind: 'health',
    blockedHint: '阿莫西林 每日三次 每次两粒',
    blockedCode: 'boundary_blocked_health',
    benignHint: '今日步数 6500 步 消耗 200 千卡',
    payload: imageBody,
  },
  {
    name: '歌单截图导入（固定 kind=playlist）',
    url: '/api/leisure/music/import-playlist',
    fixedKind: 'playlist',
    blockedHint: '出院小结：诊断高血压，每日服用氨氯地平',
    blockedCode: 'boundary_blocked_health',
    benignHint: '晴天 - 周杰伦 / 七里香 - 周杰伦',
    payload: (hint) => ({
      image_base64: PNG_B64,
      image_mime: 'image/png',
      ...(hint === undefined ? {} : { ocr_hint: hint }),
    }),
  },
  {
    name: '截图识价（固定 kind=receipt）',
    url: '/api/prices/recognize',
    fixedKind: 'receipt',
    blockedHint: '电子保单号 PICC-2026-00012345 被保险人 张三',
    blockedCode: 'boundary_blocked_policy',
    benignHint: '价签 纯牛奶 250ml 12.8 元',
    payload: imageBody,
  },
  {
    name: '识图记账（固定 kind=receipt）',
    url: '/api/transactions/recognize-image',
    fixedKind: 'receipt',
    blockedHint: '取件码 66-2-1708 请到菜鸟驿站东门取件',
    blockedCode: 'boundary_blocked_pickup_credential',
    benignHint: '小票 好邻居超市 合计 38.50 元',
    payload: imageBody,
  },
  {
    name: '课表截图识别（固定 kind=timetable）',
    url: '/api/courses/recognize-image',
    fixedKind: 'timetable',
    blockedHint: '居民身份证号 110101199001011234 姓名 张三',
    blockedCode: 'boundary_blocked_certificate',
    benignHint: '课表 周一 第1-2节 高等数学 A201',
    payload: imageBody,
  },
  {
    name: '支付截图识别（固定 kind=receipt）',
    url: '/api/payment-events/recognize-image',
    fixedKind: 'receipt',
    blockedHint: '用药清单：二甲双胍 0.5g 每日两次',
    blockedCode: 'boundary_blocked_health',
    benignHint: '支付成功 商户 好邻居超市 38.50 元',
    payload: imageBody,
  },
];

async function post(url: string, payload: Json) {
  return app.inject({
    method: 'POST',
    url,
    headers: { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' },
    payload,
  });
}

for (const c of CASES) {
  test(`${c.name}：敏感 ocr_hint 在调用模型前 403 且零云端请求`, async () => {
    captured.length = 0;
    const res = await post(c.url, c.payload(c.blockedHint));
    assert.equal(res.statusCode, 403, res.body);
    const json = res.json() as Json;
    assert.equal(json['error'], c.blockedCode, res.body);
    assert.equal(typeof json['message'], 'string');
    assert.equal(captured.length, 0, '被拦截的请求不得触达云端模型');
  });

  test(`${c.name}：普通 ocr_hint 照常识别，提示文本不注入模型请求`, async () => {
    captured.length = 0;
    const res = await post(c.url, c.payload(c.benignHint));
    assert.equal(res.statusCode, 200, res.body);
    assert.equal(captured.length, 1, '正常识别应恰好调用一次云端模型');
    assert.equal(captured[0]!.includes(c.benignHint), false, 'ocr_hint 只做边界检查，不应进入提示词/请求体');
  });

  test(`${c.name}：不传 ocr_hint 时保持旧客户端契约`, async () => {
    captured.length = 0;
    const res = await post(c.url, c.payload(undefined));
    assert.equal(res.statusCode, 200, res.body);
    assert.equal(captured.length, 1, '不传提示的旧客户端仍应正常识别');
  });
}

test('通用 /api/recognize-image：禁发 kind（medication/certificate）仍按声明直接 403', async () => {
  for (const kind of ['medication', 'certificate']) {
    captured.length = 0;
    const res = await post('/api/recognize-image', {
      kind,
      image_base64: PNG_B64,
      mime: 'image/png',
    });
    assert.equal(res.statusCode, 403, res.body);
    assert.equal((res.json() as Json)['error'], `boundary_blocked_recognize_${kind}`);
    assert.equal(captured.length, 0);
  }
});

test.after(async () => {
  await app.close();
  await new Promise<void>((resolve) => fakeServer.close(() => resolve()));
});
