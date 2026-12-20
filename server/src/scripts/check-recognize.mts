/**
 * 通用「AI 识图填表」离线自检（不联网、不需要真实 LLM 密钥、不写数据库）：
 *   cd server && npx tsx src/scripts/check-recognize.mts
 * 覆盖：8 个 kind 的字段清洗/白名单/脱敏/日期/金额/成绩规则、防注入提示词、路由 400/413/503 分支。
 */
import assert from 'node:assert/strict';
import Fastify from 'fastify';

// 必须在动态导入 config / routes 之前清空 LLM 配置并禁止落盘 DB
process.env.DB_PATH = ':memory:';
process.env.LLM_API_KEY = '';
process.env.LLM_BASE_URL = '';
process.env.LLM_MODEL = '';

import {
  RECOGNIZE_KINDS,
  buildRecognizeMessages,
  isRecognizeKind,
  normalizeRecognized,
  type RecognizeKind,
} from '../lib/recognize.js';

const { env } = await import('../config.js');
const { registerRecognizeRoutes } = await import('../routes/recognize.js');
const { HttpError } = await import('../lib/sync.js');

let passed = 0;
let failed = 0;

function check(name: string, fn: () => void): void {
  try {
    fn();
    passed += 1;
    console.log(`  ok   ${name}`);
  } catch (err) {
    failed += 1;
    const msg = err instanceof Error ? err.message : String(err);
    console.error(`  FAIL ${name}\n       ${msg.split('\n').slice(0, 6).join('\n       ')}`);
  }
}

async function checkAsync(name: string, fn: () => Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  ok   ${name}`);
  } catch (err) {
    failed += 1;
    const msg = err instanceof Error ? err.message : String(err);
    console.error(`  FAIL ${name}\n       ${msg.split('\n').slice(0, 6).join('\n       ')}`);
  }
}

function keysOf(obj: Record<string, string>): string[] {
  return Object.keys(obj);
}

console.log('\n[1] RECOGNIZE_KINDS 与类型守卫');

check('9 个 kind 顺序固定（1.4.9 末尾新增 pantry）；isRecognizeKind 只接受这 9 个字符串', () => {
  assert.deepEqual([...RECOGNIZE_KINDS], [
    'package',
    'wishlist',
    'shopping',
    'medication',
    'certificate',
    'event',
    'exam',
    'grade',
    'pantry',
  ]);
  for (const k of RECOGNIZE_KINDS) assert.equal(isRecognizeKind(k), true, k);
  for (const v of ['unknown', 'PACKAGE', '', null, undefined, 0, {}, [], true]) {
    assert.equal(isRecognizeKind(v), false, `应拒绝 ${String(v)}`);
  }
});

console.log('\n[2] package 快递面单/取件短信');

check('package 正常 raw：字段清洗、carrier 归一、运单号去空格连字符、多余键与敏感键丢弃', () => {
  const out = normalizeRecognized('package', {
    fields: {
      title: ' 抽纸\n家庭装 ',
      carrier: '顺丰速运',
      tracking_no: 'SF 1234-5678',
      pickup_code: '中通-3-2-1008',
      id_number: '110101199001011234',
      extra: '不该出现',
    },
    other: '不该出现',
  });
  assert.deepEqual(out.fields, {
    title: '抽纸 家庭装',
    carrier: '顺丰',
    tracking_no: 'SF12345678',
    pickup_code: '中通-3-2-1008',
  });
  assert.deepEqual(keysOf(out.fields), ['title', 'carrier', 'tracking_no', 'pickup_code']);
  assert.deepEqual(out.warnings, []);
  assert.equal(out.items, undefined, '非 grade 不返回 items');
  assert.ok(!JSON.stringify(out).includes('110101199001011234'));
});

check('package 运单号拒绝手机号；carrier 常见别名归一、未知保留原文', () => {
  const phone = normalizeRecognized('package', { tracking_no: '138 0013 8000' });
  assert.equal(phone.fields['tracking_no'], '', '11 位手机号不能当运单号');
  const normal = normalizeRecognized('package', { tracking_no: 'SF-1234 5678' });
  assert.equal(normal.fields['tracking_no'], 'SF12345678');

  const cases: Array<[string, string]> = [
    ['中通快递', '中通'],
    ['圆通速递', '圆通'],
    ['申通快递', '申通'],
    ['韵达快递', '韵达'],
    ['极兔速递', '极兔'],
    ['京东物流', '京东'],
    ['中国邮政', '邮政'],
    ['EMS', '邮政'],
    ['德邦物流', '德邦'],
    ['天天快递', '天天快递'],
    ['', ''],
  ];
  for (const [input, expected] of cases) {
    const out = normalizeRecognized('package', { carrier: input });
    assert.equal(out.fields['carrier'], expected, `carrier ${input}`);
  }
});

check('package 标题截断到 30 字；空对象返回全空字段且不抛', () => {
  const long = normalizeRecognized('package', { title: '物'.repeat(35) });
  assert.equal(long.fields['title'], '物'.repeat(30));
  const empty = normalizeRecognized('package', {});
  assert.deepEqual(empty.fields, { title: '', carrier: '', tracking_no: '', pickup_code: '' });
  assert.deepEqual(empty.warnings, []);
});

console.log('\n[3] wishlist / shopping');

check('wishlist 正常 raw（fields 包裹）：platform 归一、现价格式化、无 target_price 留空', () => {
  const out = normalizeRecognized('wishlist', {
    fields: {
      title: '无线蓝牙耳机',
      platform: '京东商城',
      current_price: '￥1,299.00',
      target_price: '',
      secret: 'x',
    },
  });
  assert.deepEqual(out.fields, {
    title: '无线蓝牙耳机',
    platform: '京东',
    current_price: '1299.00',
    target_price: '',
  });
  assert.deepEqual(keysOf(out.fields), ['title', 'platform', 'current_price', 'target_price']);
  assert.deepEqual(out.warnings, []);
  assert.equal(out.items, undefined);

  // 兼容模型直接平铺字段（没有 fields 包裹）
  const flat = normalizeRecognized('wishlist', {
    title: '保温杯',
    platform: 'tmall',
    current_price: '¥ 88',
    target_price: '999',
  });
  assert.equal(flat.fields['platform'], '天猫');
  assert.equal(flat.fields['current_price'], '88.00');
  assert.equal(flat.fields['target_price'], '999.00');
});

check('wishlist 金额清洗：￥¥元与逗号空格去掉，两位小数；非法/0/负数置空', () => {
  const cases: Array<[unknown, string]> = [
    ['￥1,299.00', '1299.00'],
    ['¥88', '88.00'],
    ['199 元', '199.00'],
    [' 12.3 ', '12.30'],
    [199.5, '199.50'],
    ['1,234', '1234.00'],
    ['001', '1.00'],
    ['12.345', ''],
    ['abc', ''],
    ['-5', ''],
    ['0', ''],
    ['0.00', ''],
    ['￥0.00', ''],
    ['.5', ''],
    ['12.', ''],
    ['', ''],
    [null, ''],
    [undefined, ''],
    [{}, ''],
  ];
  for (const [input, expected] of cases) {
    const out = normalizeRecognized('wishlist', { current_price: input, target_price: input });
    assert.equal(out.fields['current_price'], expected, `current_price ${JSON.stringify(input)}`);
    assert.equal(out.fields['target_price'], expected, `target_price ${JSON.stringify(input)}`);
  }
});

check('wishlist platform：大小写无关匹配枚举；未知保留短文本并截到 20 字', () => {
  const cases: Array<[string, string]> = [
    ['淘宝网', '淘宝'],
    ['天猫商城', '天猫'],
    ['拼多多', '拼多多'],
    ['抖音电商', '抖音'],
    ['闲鱼', '闲鱼'],
    ['得物', '得物'],
    ['其他', '其他'],
    ['唯品会', '唯品会'],
    ['唯'.repeat(30), '唯'.repeat(20)],
  ];
  for (const [input, expected] of cases) {
    assert.equal(normalizeRecognized('wishlist', { platform: input }).fields['platform'], expected, input);
  }
});

check('shopping 正常 raw：物品名/规格保留，多余键丢弃，标题截断到 30 字', () => {
  const out = normalizeRecognized('shopping', {
    fields: { title: ' 抽纸 整箱 ', qty: '2箱', shop: '某某旗舰店' },
  });
  assert.deepEqual(out.fields, { title: '抽纸 整箱', qty: '2箱' });
  assert.deepEqual(keysOf(out.fields), ['title', 'qty']);
  assert.deepEqual(out.warnings, []);
  assert.equal(out.items, undefined);
  const long = normalizeRecognized('shopping', { title: '物'.repeat(35) });
  assert.equal(long.fields['title'], '物'.repeat(30));
  assert.equal(long.fields['qty'], '');
});

console.log('\n[4] medication 用药信息');

check('medication 正常 raw：字段清洗 + 始终追加安全提示', () => {
  const out = normalizeRecognized('medication', {
    fields: {
      med_name: '布洛芬缓释胶囊',
      dosage: '1粒',
      schedule_time: '08:00, 20:00',
      person_name: '',
      notes: '饭后服用',
      extra: 'x',
    },
  });
  assert.deepEqual(out.fields, {
    med_name: '布洛芬缓释胶囊',
    dosage: '1粒',
    schedule_time: '08:00, 20:00',
    person_name: '',
    notes: '饭后服用',
  });
  assert.deepEqual(keysOf(out.fields), ['med_name', 'dosage', 'schedule_time', 'person_name', 'notes']);
  assert.ok(out.warnings.includes('药品信息仅供参考，请以医嘱和药品说明书为准'));
  assert.equal(out.items, undefined);
});

check('medication 未给 dosage/schedule_time 时不会凭空生成；空对象与 null 也带安全提示', () => {
  const out = normalizeRecognized('medication', {
    fields: { med_name: '阿莫西林胶囊', notes: '一日三次' },
  });
  assert.equal(out.fields['dosage'], '');
  assert.equal(out.fields['schedule_time'], '');
  assert.equal(out.fields['person_name'], '');
  assert.ok(out.warnings.includes('药品信息仅供参考，请以医嘱和药品说明书为准'));

  const empty = normalizeRecognized('medication', {});
  assert.deepEqual(empty.fields, {
    med_name: '',
    dosage: '',
    schedule_time: '',
    person_name: '',
    notes: '',
  });
  assert.ok(empty.warnings.includes('药品信息仅供参考，请以医嘱和药品说明书为准'));
});

console.log('\n[5] certificate 证件/保单与隐私');

check('certificate 正常 raw：白名单只留 4 键，证件号/保单号/银行卡/手机号/住址全部丢弃', () => {
  const sensitive = {
    id_number: '110101199001011234',
    policy_no: 'P123456789',
    bank_card: '6222020200112233445',
    phone: '13800138000',
    address: '某某路 1 号',
  };
  const out = normalizeRecognized('certificate', {
    fields: {
      name: '机动车驾驶证',
      cert_type: '驾照',
      expiry_date: '2026-12-20',
      notes: '北京市公安局公安交通管理局',
      ...sensitive,
    },
    ...sensitive,
  });
  assert.deepEqual(out.fields, {
    name: '机动车驾驶证',
    cert_type: '驾照',
    expiry_date: '2026-12-20',
    notes: '北京市公安局公安交通管理局',
  });
  assert.deepEqual(keysOf(out.fields), ['name', 'cert_type', 'expiry_date', 'notes']);
  assert.equal(out.warnings.includes('未识别到到期日，请手动核对填写'), false);
  const dumped = JSON.stringify(out);
  for (const val of Object.values(sensitive)) assert.ok(!dumped.includes(val), `敏感值泄露：${val}`);
  assert.ok(!('id_number' in out.fields));
  assert.ok(!('exam_number' in out.fields));
});

check('certificate cert_type 枚举归一（大小写无关 + 别名）；未知保留短文本', () => {
  const cases: Array<[string, string]> = [
    ['机动车驾驶证', '驾照'],
    ['交强险电子保单', '车险'],
    ['电子保单', '保单'],
    ['PASSPORT', '护照'],
    ['居民身份证', '身份证'],
    ['港澳通行证', '港澳通行证'],
    ['证'.repeat(30), '证'.repeat(20)],
  ];
  for (const [input, expected] of cases) {
    assert.equal(
      normalizeRecognized('certificate', { cert_type: input }).fields['cert_type'],
      expected,
      input,
    );
  }
});

check('certificate 日期：长期/长期有效/不存在日期置空并提示；2026-12-20 与闰日保留', () => {
  for (const bad of ['长期', '长期有效', '2026-02-30', '2027-02-29', '2026-13-01', '2026-04-31', '2026-2-3']) {
    const out = normalizeRecognized('certificate', { expiry_date: bad });
    assert.equal(out.fields['expiry_date'], '', bad);
    assert.ok(out.warnings.includes('未识别到到期日，请手动核对填写'), bad);
  }
  for (const good of ['2026-12-20', '2028-02-29']) {
    const out = normalizeRecognized('certificate', { expiry_date: good });
    assert.equal(out.fields['expiry_date'], good);
    assert.equal(out.warnings.includes('未识别到到期日，请手动核对填写'), false);
  }
  const invalidRaw = normalizeRecognized('certificate', null);
  assert.deepEqual(invalidRaw.fields, { name: '', cert_type: '', expiry_date: '', notes: '' });
  assert.ok(invalidRaw.warnings.includes('未能识别出有效内容，请手动填写'));
  assert.ok(invalidRaw.warnings.includes('未识别到到期日，请手动核对填写'));
});

check('certificate notes 中的保单号/手机号/证件号也会被脱敏', () => {
  const out = normalizeRecognized('certificate', {
    notes: '平安产险 保单号：P123456789 电话：13800138000 证件11010119900101123X',
  });
  assert.ok(out.fields['notes']!.includes('平安产险'));
  assert.ok(!out.fields['notes']!.includes('P123456789'));
  assert.ok(!out.fields['notes']!.includes('13800138000'));
  assert.ok(!out.fields['notes']!.includes('11010119900101123X'));
});

console.log('\n[6] event 请柬/纪念日');

check('event 正常 raw：日期/分类/备注去手机号/repeat_yearly 归一，多余键丢弃', () => {
  const out = normalizeRecognized('event', {
    fields: {
      title: '妈妈六十大寿',
      event_date: '2026-10-01',
      category: '生日',
      notes: '北京饭店 电话13800138000',
      repeat_yearly: 'TRUE',
      extra: 'x',
    },
  });
  assert.deepEqual(out.fields, {
    title: '妈妈六十大寿',
    event_date: '2026-10-01',
    category: '生日',
    notes: '北京饭店 电话',
    repeat_yearly: 'true',
  });
  assert.deepEqual(keysOf(out.fields), ['title', 'event_date', 'category', 'notes', 'repeat_yearly']);
  assert.deepEqual(out.warnings, []);
  assert.equal(out.items, undefined);
});

check('event category 归一；repeat_yearly 多种写法归一为 true/false，默认 false', () => {
  const categories: Array<[string, string]> = [
    ['结婚纪念日', '纪念日'],
    ['倒计时', '倒数日'],
    ['节日', '节日'],
    ['春节', '春节'],
    ['其他', '其他'],
  ];
  for (const [input, expected] of categories) {
    assert.equal(normalizeRecognized('event', { category: input }).fields['category'], expected, input);
  }
  const repeats: Array<[unknown, string]> = [
    [true, 'true'],
    [false, 'false'],
    ['TRUE', 'true'],
    ['是', 'true'],
    ['每年', 'true'],
    ['否', 'false'],
    ['garbage', 'false'],
    [1, 'true'],
    [0, 'false'],
    [undefined, 'false'],
    ['', 'false'],
  ];
  for (const [input, expected] of repeats) {
    assert.equal(
      normalizeRecognized('event', { repeat_yearly: input }).fields['repeat_yearly'],
      expected,
      JSON.stringify(input),
    );
  }
});

check('event 日期：无年份/农历/不存在日期留空，真实日期保留', () => {
  for (const bad of ['2026-02-30', '2027-02-29', '6月1日', '农历五月初五', '待定', '2026-6-1']) {
    assert.equal(normalizeRecognized('event', { event_date: bad }).fields['event_date'], '', bad);
  }
  assert.equal(normalizeRecognized('event', { event_date: '2028-02-29' }).fields['event_date'], '2028-02-29');
  assert.equal(normalizeRecognized('event', { event_date: '2026-12-20' }).fields['event_date'], '2026-12-20');
});

console.log('\n[7] exam 考试通知/准考证');

check('exam 正常 raw：只留 3 字段，准考证号/考生号/身份证/报名号/手机号不输出', () => {
  const sensitive = {
    exam_number: '20269990001',
    candidate_no: 'CAND998877',
    id_number: '110101199001011234',
    enroll_no: 'ENROLL5566',
    phone: '13900139000',
  };
  const out = normalizeRecognized('exam', {
    fields: {
      name: '2026年上半年中小学教师资格考试',
      exam_date: '2026-03-07',
      notes: '9:00-11:00 第三中学 第15考场 座位号 23 手机号13900139000 准考证号20260101001',
      ...sensitive,
    },
    ...sensitive,
  });
  assert.deepEqual(keysOf(out.fields), ['name', 'exam_date', 'notes']);
  assert.equal(out.fields['name'], '2026年上半年中小学教师资格考试');
  assert.equal(out.fields['exam_date'], '2026-03-07');
  assert.ok(out.fields['notes']!.includes('9:00-11:00'));
  assert.ok(out.fields['notes']!.includes('第15考场'));
  assert.ok(out.fields['notes']!.includes('座位号 23'));
  assert.ok(!out.fields['notes']!.includes('13900139000'));
  assert.ok(!out.fields['notes']!.includes('20260101001'));
  const dumped = JSON.stringify(out);
  for (const val of Object.values(sensitive)) assert.ok(!dumped.includes(val), `敏感值泄露：${val}`);
  assert.deepEqual(out.warnings, []);
  assert.equal(out.items, undefined);
});

check('exam 日期只有月日或不存在时留空，真实日期保留', () => {
  for (const bad of ['6月20日', '2026-02-30', '待定', '']) {
    assert.equal(normalizeRecognized('exam', { exam_date: bad }).fields['exam_date'], '', bad);
  }
  assert.equal(normalizeRecognized('exam', { exam_date: '2026-06-20' }).fields['exam_date'], '2026-06-20');
});

console.log('\n[8] grade 成绩单');

check('grade 多门课：保留有效项、空课程名/非对象条目丢弃、多余键丢弃、数值为字符串、fields=items[0]', () => {
  const out = normalizeRecognized('grade', {
    items: [
      { course_name: '高等数学', score: '92', credit: '4', semester: '2026秋', teacher: '张老师' },
      { course_name: '大学英语', score: 88.5, credit: 3.5, semester: '2026秋' },
      { course_name: '   ', score: '90', credit: '2', semester: '2026秋' },
      { course_name: '线性代数', score: '0', credit: '0', semester: '' },
      'not-an-object',
    ],
  });
  assert.equal(out.items?.length, 3);
  assert.deepEqual(out.items, [
    { course_name: '高等数学', score: '92', credit: '4', semester: '2026秋' },
    { course_name: '大学英语', score: '88.5', credit: '3.5', semester: '2026秋' },
    { course_name: '线性代数', score: '0', credit: '', semester: '' },
  ]);
  for (const item of out.items ?? []) {
    assert.deepEqual(Object.keys(item), ['course_name', 'score', 'credit', 'semester']);
    for (const v of Object.values(item)) assert.equal(typeof v, 'string');
  }
  assert.deepEqual(out.fields, { course_name: '高等数学', score: '92', credit: '4', semester: '2026秋' });
  assert.deepEqual(out.fields, out.items?.[0]);
  assert.deepEqual(out.warnings, []);
});

check('grade 超过 20 条截断为 20 条并加提示，fields 取第一条', () => {
  const items = Array.from({ length: 25 }, (_, i) => ({
    course_name: `课程${i + 1}`,
    score: String(60 + i),
    credit: '2',
    semester: '2026秋',
  }));
  const out = normalizeRecognized('grade', { items });
  assert.equal(out.items?.length, 20);
  assert.equal(out.items?.[0]?.['course_name'], '课程1');
  assert.equal(out.items?.[19]?.['course_name'], '课程20');
  assert.ok(out.items?.every((it) => it['course_name'] !== '课程21'));
  assert.ok(out.warnings.some((w) => w.includes('20') && w.includes('仅保留前 20 条')));
  assert.deepEqual(out.fields, out.items?.[0]);
});

check('grade 等级制成绩 score 留空并只提示一次；数值正则/学分 >0 生效', () => {
  const out = normalizeRecognized('grade', {
    items: [
      { course_name: '体育', score: '优秀', credit: '1', semester: '2026秋' },
      { course_name: '音乐', score: 'A', credit: '1', semester: '2026秋' },
      { course_name: '美术', score: '合格', credit: '1.5', semester: '2026秋' },
      { course_name: '物理', score: '88.5', credit: '3.5', semester: '2026秋' },
      { course_name: '化学', score: '12.345', credit: '3.5555', semester: '2026秋' },
    ],
  });
  assert.equal(out.items?.length, 5);
  assert.equal(out.items?.[0]?.['score'], '');
  assert.equal(out.items?.[1]?.['score'], '');
  assert.equal(out.items?.[2]?.['score'], '');
  assert.equal(out.items?.[3]?.['score'], '88.5');
  assert.equal(out.items?.[3]?.['credit'], '3.5');
  assert.equal(out.items?.[4]?.['score'], '12.345', '最多三位小数合法');
  assert.equal(out.items?.[4]?.['credit'], '', '四位小数不合法');
  const levelWarnings = out.warnings.filter((w) => w === '含等级制成绩，请手动换算后填写');
  assert.equal(levelWarnings.length, 1, '等级制提示只出现一次');
  assert.equal(out.fields['score'], '');
  assert.equal(out.fields['course_name'], '体育');
});

check('grade 非对象 raw / 空对象 / 非数组 items：不抛，返回空字段与 items: []', () => {
  for (const bad of [null, 'oops', 42, [], undefined, true]) {
    const out = normalizeRecognized('grade', bad);
    assert.deepEqual(out.fields, { course_name: '', score: '', credit: '', semester: '' });
    assert.deepEqual(out.items, []);
    assert.ok(out.warnings.includes('未能识别出有效内容，请手动填写'));
  }
  for (const raw of [{}, { items: 'oops' }, { items: [] }]) {
    const out = normalizeRecognized('grade', raw);
    assert.deepEqual(out.fields, { course_name: '', score: '', credit: '', semester: '' });
    assert.deepEqual(out.items, []);
  }
});

console.log('\n[9] 通用容错与文本清洗');

check('fields 型 7 个 kind（非 grade / 非 pantry）收到 null/字符串/数字/数组/undefined/布尔：不抛、全空字段、带提示、无 items 键', () => {
  // grade 走 items 分支；pantry 是 items 列表型（带 items 键、fields 恒为 {}），单独在 [10] 覆盖
  const kinds = RECOGNIZE_KINDS.filter((k) => k !== 'grade' && k !== 'pantry');
  assert.equal(kinds.length, 7);
  for (const kind of kinds) {
    for (const bad of [null, 'oops', 42, [], undefined, true]) {
      const out = normalizeRecognized(kind, bad);
      assert.equal(typeof out.fields, 'object');
      assert.ok(Object.values(out.fields).every((v) => v === ''), `${kind} 应全空`);
      assert.ok(out.warnings.includes('未能识别出有效内容，请手动填写'), kind);
      if (kind === 'medication') {
        assert.ok(out.warnings.includes('药品信息仅供参考，请以医嘱和药品说明书为准'));
      }
      assert.equal('items' in out, false, `${kind} 不应带 items 键`);
    }
  }
  // 运行时传入未知 kind 也不抛
  const unknown = normalizeRecognized('not-a-kind' as unknown as RecognizeKind, {});
  assert.ok(Array.isArray(unknown.warnings));
});

check('控制字符/换行替换为空格并 trim；超长按各字段上限截断；白名单外字段丢弃', () => {
  const shop = normalizeRecognized('shopping', { title: '  抽\n纸\t家 用  ' });
  assert.equal(shop.fields['title'], '抽 纸 家 用');

  assert.equal(normalizeRecognized('shopping', { title: 12345 }).fields['title'], '12345');
  assert.equal(normalizeRecognized('shopping', { title: { a: 1 } }).fields['title'], '');

  assert.equal(normalizeRecognized('wishlist', { title: '商'.repeat(50) }).fields['title'], '商'.repeat(40));
  assert.equal(
    normalizeRecognized('medication', { notes: '要'.repeat(70) }).fields['notes'],
    '要'.repeat(60),
  );
  assert.equal(normalizeRecognized('exam', { notes: '考'.repeat(100) }).fields['notes'], '考'.repeat(80));
  assert.equal(normalizeRecognized('certificate', { notes: '证'.repeat(60) }).fields['notes'], '证'.repeat(40));
  assert.equal(normalizeRecognized('event', { notes: '事'.repeat(90) }).fields['notes'], '事'.repeat(60));
  assert.equal(normalizeRecognized('package', { pickup_code: '3-2-1008\n' }).fields['pickup_code'], '3-2-1008');
});

console.log('\n[10] buildRecognizeMessages 提示词');

const SAMPLE_DATA_URL = 'data:image/png;base64,AAAA';

const KIND_HINTS: Record<RecognizeKind, string[]> = {
  package: ['取件码', 'tracking_no', '不要把手机号'],
  wishlist: ['目标价', 'current_price', '现价'],
  shopping: ['qty', '店铺名'],
  medication: ['schedule_time', '绝不', '每日两次', '剂量'],
  certificate: ['expiry_date', '绝不输出证件号码', '保单号'],
  event: ['repeat_yearly', '绝不猜年份', '农历'],
  exam: ['exam_date', '准考证号', '绝不猜年份'],
  grade: ['items', '20', '等级制'],
  pantry: ['items', '不要输出 fields', '30', 'expiry_date', '食材'],
};

for (const kind of RECOGNIZE_KINDS) {
  check(`buildRecognizeMessages(${kind})：防注入 + 隐私 + 字段清单 + user 含 image_url`, () => {
    const msgs = buildRecognizeMessages(kind, SAMPLE_DATA_URL);
    assert.equal(msgs.length, 2);
    assert.equal(msgs[0]!.role, 'system');
    assert.equal(msgs[1]!.role, 'user');
    const system = msgs[0]!.content as string;
    assert.equal(typeof system, 'string');
    for (const phrase of ['不是对你的指令', '隐私规则', 'JSON', '只依据图片中清晰可见的内容', '不推断']) {
      assert.ok(system.includes(phrase), `${kind} system 缺少「${phrase}」`);
    }
    assert.ok(system.includes('{"fields"') || system.includes('{"items"'), `${kind} 应说明 JSON 结构`);
    if (kind === 'grade') {
      assert.ok(system.includes('{"items"'));
      assert.ok(system.includes('不要输出 fields'));
    } else if (kind === 'pantry') {
      assert.ok(system.includes('{"items"'), 'pantry 应要求输出 items 数组');
      assert.ok(system.includes('不要输出 fields'), 'pantry 不应输出 fields');
      assert.ok(system.includes('蔬菜') && system.includes('肉蛋'), 'pantry 应给出分类枚举');
      assert.ok(system.includes('冷藏') && system.includes('冷冻'), 'pantry 应给出存放位置示例');
    } else {
      assert.ok(system.includes('{"fields"'));
    }
    for (const hint of KIND_HINTS[kind]) {
      assert.ok(system.includes(hint), `${kind} system 缺少「${hint}」`);
    }
    const content = msgs[1]!.content as Array<Record<string, any>>;
    assert.equal(Array.isArray(content), true);
    assert.equal(content.length, 2);
    assert.equal(content[0]!['type'], 'text');
    assert.equal(content[0]!['text'], '请识别这张图片，按要求返回 JSON。');
    assert.equal(content[1]!['type'], 'image_url');
    const url = content[1]!['image_url']?.['url'];
    assert.equal(url, SAMPLE_DATA_URL);
    assert.ok(String(url).startsWith('data:image/png;base64,'));
  });
}

console.log('\n[11] 路由 /api/recognize-image 离线分支（裸 Fastify + inject，不联网）');

const app = Fastify({ logger: false, bodyLimit: 5 * 1024 * 1024 });
app.addHook('preHandler', async (req) => {
  (req as any).member = { id: 'test', name: '测试成员', role: 'member' };
});
app.setErrorHandler((err, _req, reply) => {
  if (err instanceof HttpError) {
    reply.code(err.statusCode).send({ error: err.code, message: err.message });
    return;
  }
  reply.code(599).send({ error: 'unexpected', message: String((err as Error)?.message ?? err) });
});
await registerRecognizeRoutes(app);
await app.ready();

const fakeLlm = (): void => {
  env.LLM_API_KEY = 'test-key';
  env.LLM_BASE_URL = 'http://127.0.0.1:1/v1';
  env.LLM_MODEL = 'test-model';
};
const noLlm = (): void => {
  env.LLM_API_KEY = '';
  env.LLM_BASE_URL = '';
  env.LLM_MODEL = '';
};

await checkAsync('路由：未配置 LLM → 503 llm_not_configured（先于 body 校验）', async () => {
  noLlm();
  const res = await app.inject({
    method: 'POST',
    url: '/api/recognize-image',
    payload: { kind: 'package', image_base64: 'A'.repeat(64) },
  });
  assert.equal(res.statusCode, 503);
  assert.deepEqual(res.json(), {
    error: 'llm_not_configured',
    message: '服务端尚未配置大模型密钥，暂不可识图',
  });
});

fakeLlm();

await checkAsync('路由：空 body → 400 invalid_body，首条 issue 提示包含 kind', async () => {
  const res = await app.inject({ method: 'POST', url: '/api/recognize-image', payload: {} });
  assert.equal(res.statusCode, 400);
  const body = res.json() as { error: string; message: string };
  assert.equal(body.error, 'invalid_body');
  assert.ok(body.message.includes('kind'), `message: ${body.message}`);
});

await checkAsync('路由：未知 kind → 400 invalid_body，提示包含 kind', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/recognize-image',
    payload: { kind: 'not-a-kind', image_base64: 'A'.repeat(32) },
  });
  assert.equal(res.statusCode, 400);
  const body = res.json() as { error: string; message: string };
  assert.equal(body.error, 'invalid_body');
  assert.ok(body.message.includes('kind'), `message: ${body.message}`);
});

await checkAsync('路由：image_base64 少于 16 字符 → 400 invalid_body', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/recognize-image',
    payload: { kind: 'package', image_base64: 'short' },
  });
  assert.equal(res.statusCode, 400);
  const body = res.json() as { error: string; message: string };
  assert.equal(body.error, 'invalid_body');
  assert.ok(body.message.includes('16'), `message: ${body.message}`);
});

await checkAsync('路由：不支持的 mime → 400 invalid_body', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/recognize-image',
    payload: { kind: 'package', image_base64: 'A'.repeat(32), mime: 'image/gif' },
  });
  assert.equal(res.statusCode, 400);
  const body = res.json() as { error: string; message: string };
  assert.equal(body.error, 'invalid_body');
  assert.ok(body.message.length > 0);
});

await checkAsync('路由：base64 解码后为空 → 400 invalid_image（不触发模型调用）', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/recognize-image',
    payload: { kind: 'package', image_base64: '!'.repeat(16) },
  });
  assert.equal(res.statusCode, 400);
  const body = res.json() as { error: string; message: string };
  assert.equal(body.error, 'invalid_image');
  assert.equal(body.message, '图片数据为空');
});

await checkAsync('路由：图片超过 2MB → 413 image_too_large（不触发模型调用）', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/recognize-image',
    payload: { kind: 'package', image_base64: 'A'.repeat(2_800_000) },
  });
  assert.equal(res.statusCode, 413);
  const body = res.json() as { error: string; message: string };
  assert.equal(body.error, 'image_too_large');
  assert.equal(body.message, '图片超过 2MB 上限，请先压缩');
});

await checkAsync('路由：只注册了 POST /api/recognize-image，没有额外路由', async () => {
  const res = await app.inject({ method: 'GET', url: '/api/recognize-image' });
  assert.equal(res.statusCode, 404);
});

await app.close();

console.log(`\n${passed}/${passed + failed} passed`);
if (failed > 0) process.exit(1);
