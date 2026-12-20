/**
 * 简报准确性与去重离线自检（npx tsx scripts/check-briefing.mts）
 * 纯函数 + 注入 mock：不碰数据库/构建产物；仅末尾有一条可选现网冒烟（失败只提示、不计失败）。
 */
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { canonicalizeUrl, dedupeNews, isSameEventTitle, normalizeTitle, titleJaccard } from '../src/lib/news-dedupe.js';
import {
  decodeHtmlBuffer,
  fetchWeather,
  fetchOilPrice,
  mapOpenMeteoWeather,
  mapWttrWeather,
  OPEN_METEO_TIMEOUT_MS,
  type RawWeather,
} from '../src/lib/briefing-sources.js';
import { normalizeProvinceName, OilRegionUnresolvedError, resolveOilRegion } from '../src/lib/region.js';
import {
  buildWeatherMeta,
  extractOilBatch,
  parseEffectiveAt,
  parseOilPrice,
  searchTopicFocus,
  shouldCreateOilTodo,
  oilTodoSourceKey,
  type OilPriceInfo,
  type TopicFocusGroup,
} from '../src/lib/briefing.js';

let passed = 0;
let failed = 0;
const results: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    results.push(`  ✓ ${name}`);
  } catch (err) {
    failed++;
    const msg = err instanceof Error ? err.message : String(err);
    results.push(`  ✗ ${name}\n      ${msg.split('\n').slice(0, 4).join('\n      ')}`);
  }
}

const NOW = new Date('2026-12-20T02:00:00.000Z'); // 东八区 2026-12-20 10:00

/* ============================ 新闻去重 ============================ */
await check('去重：同一事件 5 家转载只算 1 条，保留最早/原始发布方并标 4 家转载', () => {
  const items = [
    { title: '某市发布2026年寒假放假安排通知 中小学1月20日起放假', link: 'https://www.example.gov.cn/notice/123?utm_source=wechat&spm=a1.b2', source: '某市教育局官网', published_at: '2026-12-20T08:00:00+08:00' },
    { title: '某市发布2026年寒假放假安排通知：中小学1月20日起放假', link: 'https://news.portal.cn/a/999?from=timeline', source: '城市快讯转载', published_at: '2026-12-20T08:30:00+08:00' },
    { title: '某市发布2026年寒假放假安排通知 中小学1月20日起放假！', link: 'https://www.portal2.com/read/888', source: '门户综合', published_at: '2026-12-20T08:45:00+08:00' },
    { title: '某市发布2026年寒假放假安排通知 中小学1月20日起放假（组图）', link: 'https://m.portal3.com/read/777', source: '资讯聚合', published_at: '2026-12-20T09:00:00+08:00' },
    { title: '某市发布2026年寒假放假安排通知 中小学1月20日起放假', link: 'https://www.example.gov.cn/notice/123/?utm_medium=social&utm_campaign=x#top', source: '某市教育局官网', published_at: '2026-12-20T09:10:00+08:00' },
  ];
  const out = dedupeNews(items);
  assert.equal(out.length, 1, `应只保留 1 条，实际 ${out.length}`);
  assert.equal(out[0]!.origin_source, '某市教育局官网');
  assert.equal(out[0]!.source, '某市教育局官网');
  assert.equal(out[0]!.repost_count, 4);
  assert.equal(out[0]!.repost_label, '4 家转载');
  assert.equal(out[0]!.event_size, 5);
  assert.equal(out[0]!.url, 'https://www.example.gov.cn/notice/123?utm_source=wechat&spm=a1.b2');
  assert.equal(out[0]!.published_at, '2026-12-20T08:00:00+08:00');
  assert.ok(out[0]!.merged_sources.length >= 2);
});

await check('去重：规范 URL 去 utm_*/ref/spm、统一协议主机大小写、去尾斜杠、参数排序', () => {
  assert.equal(
    canonicalizeUrl('HTTPS://WWW.Example.COM:443/news/123/?utm_source=x&spm=y&ref=z&b=2&a=1#h'),
    'https://www.example.com/news/123?a=1&b=2',
  );
  assert.equal(canonicalizeUrl('https://example.com/news/123/'), canonicalizeUrl('https://example.com/news/123'));
  assert.equal(canonicalizeUrl('https://example.com/?utm_medium=a&utm_campaign=b'), 'https://example.com');
  assert.equal(canonicalizeUrl('https://example.com/a?id=7&utm_term=t'), 'https://example.com/a?id=7');
});

await check('去重：标题归一化/相似度阈值；不同日期同一标题不合并；不同事件不合并', () => {
  assert.equal(normalizeTitle('【快讯】某市发布通知 - 新浪财经'), normalizeTitle('某市发布通知'));
  assert.ok(titleJaccard('苹果发布新款手机', '苹果发布新款手机') === 1);
  assert.ok(isSameEventTitle('国家发改委：明晚24时油价上调', '国家发改委：明晚24时油价上调 92号汽油每升涨0.1元'));
  assert.ok(!isSameEventTitle('某地发布寒潮蓝色预警', '某高校图书馆寒假开放时间通知'));
  const sameTitleDifferentDay = dedupeNews([
    { title: '周一早报：十大财经新闻汇总', url: 'https://a.com/1', source: 'A', published_at: '2026-12-19T08:00:00+08:00' },
    { title: '周一早报：十大财经新闻汇总', url: 'https://b.com/2', source: 'B', published_at: '2026-12-20T08:00:00+08:00' },
  ]);
  assert.equal(sameTitleDifferentDay.length, 2, '不同日期不应按事件合并');
});

await check('去重：空输入/空标题安全；相同规范 URL 跨日期也只算一条', () => {
  assert.deepEqual(dedupeNews([]), []);
  assert.deepEqual(dedupeNews([{ title: '  ', url: 'https://a.com', source: 'A' }]), []);
  const out = dedupeNews([
    { title: '标题甲', url: 'https://a.com/p/1?utm_source=wx', source: 'A', published_at: '2026-12-19' },
    { title: '标题完全改写', url: 'HTTPS://A.COM/p/1/', source: 'B', published_at: '2026-12-20' },
  ]);
  assert.equal(out.length, 1);
  assert.equal(out[0]!.origin_source, 'A');
});

/* ============================ 油价 ============================ */
const oilRegion = { province: '四川', city: '成都' };
const FULL_RAW = (extra: string) =>
  `四川92#汽油 8.11元/升 四川95#汽油 8.67元/升 四川98#汽油 9.89元/升 四川0#柴油 7.73元/升 ${extra}`;

await check('油价：吨价被拒——元/吨 即使带标号也不当升价；无单位无「最高零售价」上下文也不接受', () => {
  const ton = parseOilPrice(
    { province: '四川', rawText: '四川92号汽油 8120元/吨 95号汽油 8600元/吨 0号柴油 7400元/吨 下次调价预计下调', source: 'mock://ton', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.ok(ton.items.every((i) => i.price === null), `吨价不应被解析为升价：${JSON.stringify(ton.items)}`);
  assert.equal(ton.prices['92'], '');
  assert.ok(!ton.summary.includes('8120'));
  assert.ok(ton.summary.includes('未获取到'));

  const bare = parseOilPrice(
    { province: '四川', rawText: '四川92#汽油 8.11 四川95#汽油 8.67 以上油价仅供参考', source: 'mock://bare', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.ok(bare.items.every((i) => i.price === null), '无单位且非最高零售价上下文：应拒绝');

  const gov = parseOilPrice(
    { province: '四川', rawText: '四川省发改委公告 最高零售价：92号汽油 8.11 95号汽油 8.67 0号柴油 7.73 自2026年12月10日24时起执行', source: 'mock://gov', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.equal(gov.items[0]?.price, 8.11);
  assert.equal(gov.items[1]?.price, 8.67);
  assert.equal(gov.items[3]?.price, 7.73);
  assert.equal(gov.price_type, '最高零售价');
  assert.equal(gov.status, 'effective');
});

await check('油价：只有「预计上涨/上涨」文字 → status=forecast、is_rising=null、不建待办', () => {
  const info = parseOilPrice(
    { province: '四川', rawText: FULL_RAW('下次油价12月24日24时调整 目前预计上调120元/吨(0.09元/升-0.10元/升) 大家相互转告 以上四川油价仅供参考'), source: 'mock://forecast', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.equal(info.items[0]?.price, 8.11);
  assert.equal(info.items[1]?.price, 8.67);
  assert.equal(info.status, 'forecast');
  assert.equal(info.is_rising, null, '预计上涨未公告，不得确认 is_rising=true');
  assert.equal(info.effective_at, '12月24日24时', '旧字段保持原文格式');
  assert.equal(info.effective_at_iso, '2026-12-25T00:00:00+08:00');
  assert.equal(info.price_type, '参考价');
  assert.equal(shouldCreateOilTodo(info, NOW), false);

  const onlyText = parseOilPrice(
    { province: '四川', rawText: '业内预计下周油价将上涨，具体幅度待定，以上仅供参考', source: 'mock://text', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.equal(onlyText.status, 'forecast');
  assert.equal(onlyText.is_rising, null);
  assert.ok(onlyText.items.every((i) => i.price === null));
  assert.equal(shouldCreateOilTodo(onlyText, NOW), false);
});

await check('油价：已公告即将上调（可信价格+有效生效时刻）→ status=announced、is_rising=true、可建待办且同一公告批次键稳定', () => {
  const raw =
    '四川省发展和改革委员会 已公告 2026年第12批 自2026年12月24日24时起 92号汽油最高零售价8.14元/升 95号汽油最高零售价8.62元/升 0号柴油最高零售价7.80元/升 调整后92号汽油每升上调0.03元';
  const info = parseOilPrice(
    { province: '四川', rawText: raw, source: 'mock://ndrc', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.equal(info.items[0]?.price, 8.14);
  assert.equal(info.items[1]?.price, 8.62);
  assert.equal(info.status, 'announced');
  assert.equal(info.is_rising, true);
  assert.equal(info.effective_at_iso, '2026-12-25T00:00:00+08:00');
  assert.equal(info.price_type, '最高零售价');
  assert.equal(info.unit, '元/升');
  assert.equal(info.batch, '2026年第12批');
  assert.ok(info.published_at === null || /^\d{4}-\d{2}-\d{2}$/.test(info.published_at));
  assert.equal(extractOilBatch(raw), '2026年第12批');
  assert.equal(shouldCreateOilTodo(info, NOW), true);
  // 同一公告批次重复生成：source_key 完全一致（配合 todos.source_key 唯一索引只建一次）
  const key1 = oilTodoSourceKey('member-1', info.effective_at_iso!, info.batch!);
  const key2 = oilTodoSourceKey('member-1', info.effective_at_iso!, info.batch!);
  assert.equal(key1, key2);
  assert.equal(key1, 'oil-member-1-2026-12-25T00:00:00+08:00-2026年第12批');
  assert.notEqual(oilTodoSourceKey('member-2', info.effective_at_iso!, info.batch!), key1);
  // 已过生效时刻 → effective，不再建待办
  assert.equal(info.status, 'announced');
  const later = new Date('2026-12-26T00:00:00+08:00');
  const afterEffective = parseOilPrice(
    { province: '四川', rawText: raw, source: 'mock://ndrc', isNational: false },
    oilRegion,
    '四川 成都',
    later,
  );
  assert.equal(afterEffective.status, 'effective');
  assert.equal(shouldCreateOilTodo(afterEffective, later), false);
});

await check('油价：缺 92 号只标 null 不编造；公告无生效时刻/无可信价格不确认；下调为 false', () => {
  const partial = parseOilPrice(
    { province: '四川', rawText: '四川95#汽油 8.67元/升 98#汽油 9.89元/升 0#柴油 7.73元/升 下次油价12月24日24时调整 目前预计下调330元/吨(0.25元/升-0.30元/升) 以上仅供参考', source: 'mock://partial', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.equal(partial.items[0]?.price, null, '缺 92 号必须是 null');
  assert.equal(partial.items[0]?.label, '92号汽油');
  assert.equal(partial.items[1]?.price, 8.67);
  assert.equal(partial.prices['92'], '');
  assert.equal(partial.items[2]?.price, 9.89);
  assert.equal(partial.is_rising, false);
  assert.equal(partial.status, 'forecast');
  assert.equal(shouldCreateOilTodo(partial, NOW), false);

  const noTime = parseOilPrice(
    { province: '四川', rawText: '已公告 92号汽油 8.14元/升 95号汽油 8.62元/升 即将上调', source: 'mock://no-time', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.equal(noTime.is_rising, null, '缺有效生效时刻不确认');
  assert.equal(shouldCreateOilTodo(noTime, NOW), false);

  const noPrice = parseOilPrice(
    { province: '四川', rawText: '已公告 自2026年12月24日24时起 92号汽油价格即将上调 具体幅度待公布', source: 'mock://no-price', isNational: false },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.ok(noPrice.items.every((i) => i.price === null));
  assert.equal(noPrice.is_rising, null, '无可信价格不确认');
  assert.equal(shouldCreateOilTodo(noPrice, NOW), false);
});

await check('油价：生效时刻解析（24时进位/跨年推断）；全国页/空数据保持兜底', () => {
  assert.equal(parseEffectiveAt('12月24日24时', NOW), '2026-12-25T00:00:00+08:00');
  assert.equal(parseEffectiveAt('2026年1月3日24时', NOW), '2026-01-04T00:00:00+08:00');
  assert.equal(parseEffectiveAt('1月3日24时', NOW), '2027-01-04T00:00:00+08:00');
  assert.equal(parseEffectiveAt('无日期', NOW), null);
  const national = parseOilPrice(
    { province: '全国', isNational: true, rawText: '地区 92号汽油 95号汽油 北京 8.02元/升 8.54元/升', source: 'mock://national' },
    oilRegion,
    '四川 成都',
    NOW,
  );
  assert.ok(national.items.every((i) => i.price === null));
  assert.ok(national.summary.includes('未获取到'));
  const noOil = parseOilPrice(null, oilRegion, '四川 成都', NOW);
  assert.equal(noOil.status, null);
  assert.equal(noOil.is_rising, false);
});

/* ============================ 地区解析 / GBK 解码 / 按地区抓油价 ============================ */
// 夹具：四川油价页的 GBK 字节（<meta charset="gb2312">，原始字节用 .NET codepage 936 生成；
// 内容结构对齐 qiyoujiage.com 省份页：单位:元/升 + <dt>四川92#汽油</dt><dd>8.11</dd> …）
const OIL_GBK_BYTES = new Uint8Array(readFileSync(new URL('./fixtures/oil-sichuan-gbk.html', import.meta.url)));

await check('地区解析：省/地级市/县级市/拼音 → 正确省份与省份页 slug；同名跨省无提示、未知、港澳台 → null', () => {
  const prov = (input: string | Parameters<typeof resolveOilRegion>[0], city?: string) => resolveOilRegion(input, city);
  for (const p of ['四川', '四川省', 'Sichuan', 'sichuan']) {
    const r = prov(p);
    assert.equal(r?.province, '四川', `${p} → 四川`);
    assert.equal(r?.slug, 'sichuan', `${p} → sichuan.shtml`);
  }
  for (const c of ['成都', '成都市', 'Chengdu', 'chengdu', 'CHENGDU']) {
    const r = prov(c);
    assert.equal(r?.province, '四川', `${c} → 四川`);
    assert.equal(r?.slug, 'sichuan', `${c} → sichuan.shtml`);
  }
  for (const c of ['简阳', '简阳市', '绵阳', '绵阳市', '乐山', '乐山市', '都江堰', '金堂县']) {
    const r = prov(c);
    assert.equal(r?.province, '四川', `${c} → 四川`);
    assert.equal(r?.slug, 'sichuan', `${c} → sichuan.shtml`);
  }
  // 结构化入参：city/district 组合、「省字段里是市名」旧口径
  assert.equal(prov({ city: '成都', district: '简阳' })?.province, '四川');
  assert.equal(prov({ district: '简阳市' })?.province, '四川');
  assert.equal(prov({ province: '成都' })?.province, '四川');
  assert.equal(prov({ province: '四川省', city: '成都' })?.province, '四川');
  // 同名区县：无省份提示不猜；有合法省份提示时按提示消歧
  assert.equal(prov('朝阳区'), null, '朝阳区（北京/吉林）无提示不得乱选');
  assert.equal(prov({ province: '吉林', city: '朝阳区' })?.province, '吉林');
  assert.equal(prov({ province: '北京', city: '朝阳区' })?.province, '北京');
  // 无法定位：未知地名、港澳台（无省份油价页）→ null
  for (const x of ['未知地名', '火星', '香港', '澳门', '台湾', '']) {
    assert.equal(prov(x), null, `${x || '(空)'} 应为 null`);
  }
  assert.equal(normalizeProvinceName('四川省'), '四川');
  assert.equal(normalizeProvinceName('广西壮族自治区'), '广西');
  assert.equal(normalizeProvinceName('Sichuan'), '四川');
  assert.equal(normalizeProvinceName('成都市'), null);
});

await check('GBK 解码：按 meta/响应头 charset 解码；声明为 utf-8 的 GBK 页回退到 gbk；UTF-8 页不受影响', () => {
  // 夹具里是 GBK 字节，首部还有 <meta ... charset=gb2312>
  const byMeta = decodeHtmlBuffer(OIL_GBK_BYTES);
  assert.ok(byMeta.includes('四川92#汽油'), '按 meta charset 解出中文');
  assert.ok(byMeta.includes('四川95#汽油') && byMeta.includes('下次油价12月24日24时调整'));
  assert.ok(!byMeta.includes('\uFFFD'), '不应有替换符');
  const byHeader = decodeHtmlBuffer(OIL_GBK_BYTES, 'text/html; charset=gbk');
  assert.ok(byHeader.includes('四川92#汽油'));
  const byGb2312 = decodeHtmlBuffer(OIL_GBK_BYTES, 'text/html; charset=GB2312');
  assert.ok(byGb2312.includes('四川92#汽油'));
  // 声明错成 utf-8（部分 CDN/代理会改写响应头）：严格 UTF-8 解码失败后回退 gbk
  const misdeclared = decodeHtmlBuffer(OIL_GBK_BYTES, 'text/html; charset=utf-8');
  assert.ok(misdeclared.includes('四川92#汽油'), '错标 utf-8 的 GBK 页仍应解出中文');
  assert.ok(!misdeclared.includes('\uFFFD'));
  // UTF-8 页（当前奇游四川页实为 utf-8 + meta charset=utf-8）正常解码
  const utf8 = new TextEncoder().encode('<!doctype html><html><head><meta charset="utf-8"></head><body>四川92#汽油 8.11元/升</body></html>');
  assert.ok(decodeHtmlBuffer(utf8, 'text/html; charset=utf-8').includes('四川92#汽油'));
  assert.ok(decodeHtmlBuffer(utf8).includes('四川92#汽油'));
});

await check('按地区抓油价：成都/简阳/绵阳 → 请求四川页并解析 92=8.11 95=8.67 98=9.89 0=7.73；region 为当前地区而非 Beijing', async () => {
  const requested: string[] = [];
  const deps = {
    fetchBuffer: async (url: string) => {
      requested.push(url);
      return { bytes: OIL_GBK_BYTES, contentType: 'text/html' };
    },
  };
  const sichuan = await fetchOilPrice('四川', undefined, deps);
  assert.equal(sichuan.province, '四川');
  assert.equal(sichuan.isNational, false);
  assert.ok(sichuan.source.endsWith('/sichuan.shtml'), sichuan.source);

  const chengdu = await fetchOilPrice('成都', undefined, deps);
  const jianyang = await fetchOilPrice('简阳', undefined, deps);
  const mianyang = await fetchOilPrice('绵阳市', undefined, deps);
  const pinyin = await fetchOilPrice('Chengdu', undefined, deps);
  for (const o of [chengdu, jianyang, mianyang, pinyin]) {
    assert.equal(o.province, '四川');
    assert.equal(o.isNational, false);
  }
  assert.equal(requested.length, 5);
  assert.ok(requested.every((u) => u === 'http://www.qiyoujiage.com/sichuan.shtml'), `只应请求四川页：${JSON.stringify(requested)}`);

  // 结构化入参 → fetchAllSources 的调用形态：fetchOilPrice(provinceInput || city, city, { district })
  const viaAll = await fetchOilPrice('成都', '成都', { ...deps, district: '简阳' });
  assert.equal(viaAll.province, '四川');

  const info = parseOilPrice(chengdu, { province: '四川', city: '成都', district: '简阳' }, '四川 成都 简阳', NOW);
  assert.equal(info.region, '四川 成都 简阳', 'region 跟随当前地区标签');
  assert.ok(!/Beijing|北京/.test(info.region + info.summary), '不得出现 Beijing/北京');
  assert.equal(info.items.find((i) => i.label === '92号汽油')?.price, 8.11);
  assert.equal(info.items.find((i) => i.label === '95号汽油')?.price, 8.67);
  assert.equal(info.items.find((i) => i.label === '98号汽油')?.price, 9.89);
  assert.equal(info.items.find((i) => i.label === '0号柴油')?.price, 7.73);
  assert.equal(info.prices['92'], '8.11元/升');
  assert.equal(info.prices['95'], '8.67元/升');
  assert.equal(info.prices['98'], '9.89元/升');
  assert.equal(info.prices['0'], '7.73元/升');
  assert.equal(info.unit, '元/升');
  assert.equal(info.effective_at, '12月24日24时');
  assert.equal(info.effective_at_iso, '2026-12-25T00:00:00+08:00');
  assert.ok(info.summary.includes('92号汽油 8.11元/升'), info.summary);
  assert.ok(info.summary.includes('0号柴油 7.73元/升'), info.summary);
  assert.ok(info.next_adjust?.includes('下次油价12月24日24时调整'), String(info.next_adjust));
  assert.ok(info.next_adjust?.includes('预计下调330元/吨'), String(info.next_adjust));
  assert.equal(info.status, 'forecast');
  assert.equal(info.source, 'http://www.qiyoujiage.com/sichuan.shtml');

  // 只给市级标签（老调用方）：region 也是当前城市，不是 Beijing
  const cityOnly = parseOilPrice(jianyang, { city: '简阳' }, '简阳', NOW);
  assert.equal(cityOnly.region, '简阳');
  assert.equal(cityOnly.items[0]?.price, 8.11);
});

await check('未知地名不冒充：不发起全国页/其他省份页请求；parseOilPrice 明示未获取到，不解析混入的外省价格', async () => {
  let calls = 0;
  const spyDeps = {
    fetchBuffer: async () => {
      calls += 1;
      return { bytes: OIL_GBK_BYTES, contentType: 'text/html' };
    },
  };
  for (const bad of ['未知地名', '火星', '香港', '朝阳区']) {
    await assert.rejects(
      () => fetchOilPrice(bad, undefined, spyDeps),
      (err: unknown) => err instanceof OilRegionUnresolvedError && err.message.includes('未识别'),
      `${bad} 应抛 OilRegionUnresolvedError`,
    );
  }
  assert.equal(calls, 0, '无法定位省份时不得发起任何抓取（尤其全国首页/北京页）');

  const unres = parseOilPrice(
    { province: '', rawText: '', source: '', isNational: false, error: '未识别的地区「未知地名」' },
    { province: '未知地名' },
    '未知地名',
    NOW,
  );
  assert.ok(unres.summary.includes('未获取到'), unres.summary);
  assert.ok(unres.summary.includes('未知地名'), unres.summary);
  assert.ok(unres.items.every((i) => i.price === null));
  assert.equal(unres.prices['92'], '');
  assert.ok(!/8\.02|8\.54|7\.74/.test(unres.summary + JSON.stringify(unres.items)));
  assert.equal(unres.region, '未知地名');

  // 即使错误占位行里混入其它省份/全国页文本，也绝不解析成价格
  const poisoned = parseOilPrice(
    { province: '', rawText: '地区 92号汽油 95号汽油 北京 8.02元/升 8.54元/升 北京0#柴油 7.74元/升', source: '', isNational: false, error: '未识别的地区「火星」' },
    { province: '火星' },
    '火星',
    NOW,
  );
  assert.ok(poisoned.items.every((i) => i.price === null));
  assert.ok(poisoned.summary.includes('未获取到'), poisoned.summary);
  assert.ok(!/8\.02|8\.54|7\.74|北京/.test(poisoned.summary), poisoned.summary);
});

// 可选现网冒烟（非硬断言）：网络不可达/站点限流只打印提示，不计失败；可达时只校验结构性事实。
{
  let live: Awaited<ReturnType<typeof fetchOilPrice>> | null = null;
  try {
    live = await fetchOilPrice('成都');
  } catch (err) {
    results.push(`  ○ 现网冒烟（非硬断言，跳过）：${err instanceof Error ? err.message : String(err)}`);
  }
  if (live) {
    const p = parseOilPrice(live, { province: live.province, city: '成都' }, `四川 成都`, new Date());
    assert.equal(live.province, '四川', `现网：成都应解析到四川页（实际 ${live.province} / ${live.source}）`);
    assert.ok(live.source.endsWith('/sichuan.shtml'), live.source);
    assert.equal(p.region, '四川 成都');
    assert.ok(!/Beijing|北京/.test(p.region + p.summary), `现网文案不得出现 Beijing：${p.summary}`);
    assert.equal(p.items[0]?.price !== null, true, `现网四川页应解析出 92 号价格：${p.summary}`);
    results.push(
      `  ○ 现网冒烟（非硬断言）：fetchOilPrice('成都') → ${live.source}；92=${p.items[0]?.price} 95=${p.items[1]?.price} 98=${p.items[2]?.price} 0=${p.items[3]?.price}；生效=${p.effective_at}；region=${p.region}`,
    );
  }
}

/* ============================ 天气 ============================ */
const geo = {
  name: '成都市',
  latitude: 30.6667,
  longitude: 104.0667,
  country_code: 'CN',
  admin1: '四川省',
  timezone: 'Asia/Shanghai',
};
const forecast = {
  timezone: 'Asia/Shanghai',
  current: {
    time: '2026-12-20T10:00',
    temperature_2m: 9.4,
    apparent_temperature: 7.1,
    relative_humidity_2m: 71,
    precipitation_probability: 20,
    weather_code: 3,
    wind_speed_10m: 2.5,
  },
  daily: {
    time: ['2026-12-20'],
    weather_code: [3],
    temperature_2m_max: [12.1],
    temperature_2m_min: [5.2],
    precipitation_probability_max: [35],
    precipitation_sum: [0.4],
  },
};

await check('天气映射（Open-Meteo 纯函数）：来源/生成时刻/有效时刻/时区/坐标/预报与体感分列', () => {
  const w = mapOpenMeteoWeather(geo, forecast, {
    fetchedAt: '2026-12-20T02:00:00.000Z',
    requested: '成都市',
    geocodeQuery: '成都',
    locationSource: 'city',
    districtFallback: false,
  });
  assert.equal(w.source, 'open-meteo');
  assert.equal(w.degraded, false);
  assert.equal(w.fetched_at, '2026-12-20T02:00:00.000Z');
  assert.equal(w.valid_at, '2026-12-20');
  assert.equal(w.timezone, 'Asia/Shanghai');
  assert.equal(w.lat, 30.6667);
  assert.equal(w.lon, 104.0667);
  assert.equal(w.tempC, '9.4');
  assert.equal(w.feelsLikeC, '7.1');
  assert.equal(w.feels_like_kind, 'apparent_temperature');
  assert.equal(w.humidity, '71');
  assert.equal(w.desc, '阴');
  assert.equal(w.rainChance, '20%');
  assert.equal(w.data_kind, 'forecast');
  assert.equal(w.current_kind, 'model_current');
  assert.equal(w.city, '成都市');
  const meta = buildWeatherMeta(w, NOW)!;
  assert.equal(meta.source, 'open-meteo');
  assert.equal(meta.timezone, 'Asia/Shanghai');
  assert.equal(meta.district_fallback, false);
  assert.equal(meta.district_fallback, false);
});

await check('天气映射：区县回退市级时明示地点（district_fallback=true + 文案含区县未定位/市级参考）', () => {
  const w = mapOpenMeteoWeather({ ...geo, name: '成都市' }, forecast, {
    fetchedAt: '2026-12-20T02:00:00.000Z',
    requested: '成都双流区',
    geocodeQuery: '成都',
    locationSource: 'city',
    districtFallback: true,
  });
  assert.equal(w.district_fallback, true);
  assert.equal(w.location_source, 'city');
  assert.ok(w.city.includes('区县未定位') && w.city.includes('市级参考'), w.city);
  assert.equal(buildWeatherMeta(w, NOW)!.district_fallback, true);
});

await check('天气降级：Open-Meteo 失败 → wttr.in，标 source=wttr.in / degraded=true / 实况；全区县明示', async () => {
  const calls: string[] = [];
  const wttrJson = JSON.stringify({
    current_condition: [{ temp_C: '8', FeelsLikeC: '6', humidity: '75', windspeedKmph: '9', lang_zh: [{ value: '多云' }] }],
    weather: [{ hourly: [{ chanceofrain: '10' }, { chanceofrain: '40' }] }],
  });
  const w = await fetchWeather('成都', '成都', {
    province: '四川',
    district: '双流区',
    now: () => NOW,
    fetchText: async (url) => {
      calls.push(url);
      if (url.includes('open-meteo.com')) throw new Error('mock timeout');
      return wttrJson;
    },
  });
  assert.equal(w.source, 'wttr.in');
  assert.equal(w.degraded, true);
  assert.equal(w.data_kind, 'observation');
  assert.equal(w.current_kind, 'observation');
  assert.equal(w.fetched_at, NOW.toISOString());
  assert.ok((w.degradation_reason ?? '').includes('Open-Meteo'));
  assert.ok(w.city.includes('区县未定位'), w.city);
  assert.equal(w.district_fallback, true);
  assert.equal(w.tempC, '8');
  assert.equal(w.feelsLikeC, '6');
  assert.equal(w.rainChance, '40%');
  assert.equal(calls.filter((u) => u.includes('open-meteo')).length, 1);
  assert.equal(calls.filter((u) => u.includes('wttr.in')).length, 1);
  const meta = buildWeatherMeta(w, NOW)!;
  assert.equal(meta.degraded, true);
  assert.equal(meta.source, 'wttr.in');
});

await check('天气降级：首选源成功时不调用 wttr.in；全部失败给出明确双源错误', async () => {
  // 先约定超时 5s
  assert.equal(OPEN_METEO_TIMEOUT_MS, 5000);
  const urls: string[] = [];
  const w = await fetchWeather('成都', undefined, {
    province: '四川',
    now: () => NOW,
    fetchText: async (url) => {
      urls.push(url);
      if (url.startsWith('https://geocoding-api.open-meteo.com/v1/search')) return JSON.stringify({ results: [geo] });
      if (url.startsWith('https://api.open-meteo.com/v1/forecast')) return JSON.stringify(forecast);
      throw new Error('不应调用');
    },
  });
  assert.equal(w.source, 'open-meteo');
  assert.equal(w.degraded, false);
  assert.equal(urls.length, 2);
  assert.ok(urls[0]!.includes('count=1') && urls[0]!.includes('language=zh'));
  assert.ok(urls[1]!.includes('current=temperature_2m,apparent_temperature,relative_humidity_2m,precipitation_probability'));
  assert.ok(urls[1]!.includes('timezone=auto') && urls[1]!.includes('forecast_days=1'));

  await assert.rejects(
    () =>
      fetchWeather('成都', undefined, {
        now: () => NOW,
        fetchText: async (url) => {
          if (url.includes('wttr.in')) throw new Error('mock wttr 503');
          throw new Error('mock openmeteo timeout');
        },
      }),
    (err: unknown) => {
      const msg = err instanceof Error ? err.message : String(err);
      return msg.includes('天气获取失败') && msg.includes('Open-Meteo') && msg.includes('wttr.in') && msg.includes('503');
    },
  );
  const wttr = mapWttrWeather('北京', {
    current_condition: [{ temp_C: '5', FeelsLikeC: '2', humidity: '30', windspeedKmph: '12', weatherDesc: [{ value: '晴' }] }],
  }, { fetchedAt: NOW.toISOString() });
  assert.equal(wttr.source, 'wttr.in');
  assert.equal(wttr.degraded, true);
  assert.equal(wttr.data_kind, 'observation');
});

/* ============================ topic_focus 状态 ============================ */
await check('topic_focus：ok/empty/error 状态字段；同事件转载合并计数；失败保留旧结果并标 stale', async () => {
  const errors: Record<string, string> = {};
  const previous = new Map<string, TopicFocusGroup>([
    [
      '旧主题',
      {
        topic: '旧主题',
        items: [{ title: '上次成功的旧结果', url: 'https://old.example.com/1', source: '旧来源', published_at: '2026-12-19' }],
        status: 'ok',
        fetched_at: '2026-12-19T00:00:00.000Z',
        last_success_at: '2026-12-19T00:00:00.000Z',
        count: 1,
      },
    ],
  ]);
  const stamp = new Date();
  const groups = await searchTopicFocus(
    ['图书馆开放', '冷门空主题', '旧主题', '从未成功主题'],
    async (topic) => {
      if (topic === '图书馆开放') {
        return [
          { title: '某高校图书馆2027年寒假开放时间通知', url: 'https://lib.example.edu/news/1?utm_source=wx', source: '某高校官网', published_at: '2026-12-20T08:00:00+08:00', snippet: '每日9:00-17:00' },
          { title: '某高校图书馆2027年寒假开放时间通知（转载）', url: 'https://news.example.com/a/2', source: '教育资讯网', published_at: '2026-12-20T09:00:00+08:00' },
          { title: '某高校图书馆2027年寒假开放时间通知', url: 'https://www.example.edu/news/1?spm=xx', source: '转载号', published_at: '2026-12-20T09:10:00+08:00' },
        ];
      }
      if (topic === '冷门空主题') return [];
      if (topic === '旧主题') throw new Error('mock search 502');
      throw new Error('mock network down');
    },
    errors,
    undefined,
    previous,
  );
  const byTopic = new Map(groups.map((g) => [g.topic, g]));
  const ok = byTopic.get('图书馆开放')!;
  assert.equal(ok.status, 'ok');
  assert.equal(ok.count, 1, '同事件 3 条只计 1');
  assert.equal(ok.items.length, 1);
  assert.equal(ok.items[0]!.source, '某高校官网');
  assert.equal(ok.items[0]!.repost_count, 2);
  assert.equal(ok.items[0]!.repost_label, '2 家转载');
  assert.ok(ok.fetched_at && ok.last_success_at === ok.fetched_at);
  assert.ok(Date.parse(ok.fetched_at!) >= stamp.getTime() - 2000);
  assert.equal(ok.error, undefined);
  assert.equal(ok.stale, undefined);

  const empty = byTopic.get('冷门空主题')!;
  assert.equal(empty.status, 'empty');
  assert.equal(empty.count, 0);
  assert.deepEqual(empty.items, []);
  assert.ok(empty.last_success_at);
  assert.equal(errors['topic:冷门空主题'], undefined, '空结果不是错误');

  const stale = byTopic.get('旧主题')!;
  assert.equal(stale.status, 'error');
  assert.equal(stale.stale, true);
  assert.equal(stale.error, 'mock search 502');
  assert.equal(stale.items.length, 1, '失败不清空上次成功结果');
  assert.equal(stale.items[0]!.title, '上次成功的旧结果');
  assert.equal(stale.last_success_at, '2026-12-19T00:00:00.000Z');
  assert.equal(stale.count, 1);
  assert.ok(stale.fetched_at);
  assert.equal(errors['topic:旧主题'], 'mock search 502');

  const never = byTopic.get('从未成功主题')!;
  assert.equal(never.status, 'error');
  assert.equal(never.stale, false);
  assert.deepEqual(never.items, []);
  assert.equal(never.last_success_at, null);
  assert.equal(never.count, 0);
  assert.equal(never.error, 'mock network down');

  assert.deepEqual(await searchTopicFocus([], async () => [], errors), []);
});

/* ============================ 输出 ============================ */
console.log('\n简报准确性离线自检（scripts/check-briefing.mts）');
for (const r of results) console.log(r);
console.log(`\n合计：${passed} 通过 / ${failed} 失败`);
if (failed > 0) process.exit(1);
