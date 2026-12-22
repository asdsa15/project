/**
 * 地点搜索 / 代表图片路由单测：解析函数 + 用 mock fetch 验证多源降级与缓存（不依赖外网）。
 * 运行：cd server && npx tsx --test test/places.test.ts
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import Fastify from 'fastify';
import {
  buildPlaceSearchUrl,
  fetchPlacePhoto,
  parseBaikeImage,
  parseBingImages,
  parseOpenMeteoPlaces,
  parseWikipediaSummary,
  registerPlaceRoutes,
  resetPlaceCaches,
} from '../src/routes/places.js';

const realFetch = globalThis.fetch;

test.afterEach(() => {
  globalThis.fetch = realFetch;
  resetPlaceCaches();
});

test('parseOpenMeteoPlaces: 中国优先、省名归一、过滤缺坐标与重复', () => {
  const items = parseOpenMeteoPlaces({
    results: [
      {
        name: 'Springfield',
        admin1: 'Illinois',
        country: 'United States',
        country_code: 'US',
        latitude: 39.8,
        longitude: -89.6,
        population: 110000,
        feature_code: 'PPLA2',
      },
      {
        name: '成都',
        admin1: '四川省',
        country: '中国',
        country_code: 'CN',
        latitude: 30.67,
        longitude: 104.06,
        population: 9000000,
        feature_code: 'PPLA',
      },
      {
        name: '成都',
        admin1: '四川省',
        country: '中国',
        country_code: 'CN',
        latitude: 30.67,
        longitude: 104.06,
        population: 9000000,
        feature_code: 'PPLA',
      },
      {
        name: '成都镇',
        admin1: '贵州省',
        country: '中国',
        country_code: 'CN',
        latitude: 27.1,
        longitude: 107.1,
        population: 1000,
        feature_code: 'PPL',
      },
      { name: 'bad', latitude: 999 },
      { latitude: 30, longitude: 104 },
    ],
  });
  assert.deepEqual(
    items.map((i) => i.name),
    ['成都', '成都镇', 'Springfield'],
  );
  assert.equal(items[0]?.province, '四川');
  assert.equal(items[0]?.country_code, 'CN');
  assert.equal(items[2]?.province, 'Illinois');
});

test('parseOpenMeteoPlaces: 空/异常负载安全返回空数组', () => {
  assert.deepEqual(parseOpenMeteoPlaces(null), []);
  assert.deepEqual(parseOpenMeteoPlaces({}), []);
  assert.deepEqual(parseOpenMeteoPlaces({ results: 'oops' }), []);
});

test('buildPlaceSearchUrl: 关键词与 limit 编码正确', () => {
  const url = new URL(buildPlaceSearchUrl('成都 宽窄巷子', 8));
  assert.equal(url.hostname, 'geocoding-api.open-meteo.com');
  assert.equal(url.searchParams.get('name'), '成都 宽窄巷子');
  assert.equal(url.searchParams.get('language'), 'zh');
  assert.equal(url.searchParams.get('format'), 'json');
  assert.equal(url.searchParams.get('count'), '24');
});

test('parseBingImages: 解析 &quot; 转义的 m 属性，取原图/来源页/标题', () => {
  const html =
    '<a class="iusc" m="{&quot;murl&quot;:&quot;https://img.example.com/chengdu.jpg&quot;,&quot;turl&quot;:&quot;https://tse.example.com/th.jpg&quot;,&quot;purl&quot;:&quot;https://travel.example.com/cd&quot;,&quot;t&quot;:&quot;成都 宽窄巷子&quot;}"></a>' +
    '<a class="iusc" m="{&quot;murl&quot;:&quot;https://img.example.com/second.png&quot;,&quot;purl&quot;:&quot;https://travel.example.com/2&quot;,&quot;t&quot;:&quot;第二张&quot;}"></a>';
  const hits = parseBingImages(html);
  assert.equal(hits.length, 2);
  assert.equal(hits[0]?.image_url, 'https://img.example.com/chengdu.jpg');
  assert.equal(hits[0]?.page_url, 'https://travel.example.com/cd');
  assert.equal(hits[0]?.title, '成都 宽窄巷子');
  assert.equal(hits[1]?.image_url, 'https://img.example.com/second.png');
  assert.deepEqual(parseBingImages('<html>no results</html>'), []);
});

test('parseWikipediaSummary: originalimage 优先，其次 thumbnail；消歧义页返回 null', () => {
  const page = {
    title: '成都市',
    originalimage: { source: 'https://upload.wikimedia.org/chengdu.jpg' },
    thumbnail: { source: 'https://upload.wikimedia.org/chengdu-thumb.jpg' },
    content_urls: { desktop: { page: 'https://zh.wikipedia.org/wiki/成都市' } },
  };
  const photo = parseWikipediaSummary(page, '成都市');
  assert.equal(photo?.image_url, 'https://upload.wikimedia.org/chengdu.jpg');
  assert.equal(photo?.source, 'wikipedia');
  assert.equal(photo?.page_url, 'https://zh.wikipedia.org/wiki/成都市');

  const thumbOnly = parseWikipediaSummary(
    { title: '成都', thumbnail: { source: 'https://upload.wikimedia.org/t.jpg' } },
    '成都',
  );
  assert.equal(thumbOnly?.image_url, 'https://upload.wikimedia.org/t.jpg');
  assert.equal(thumbOnly?.page_url, 'https://zh.wikipedia.org/wiki/%E6%88%90%E9%83%BD');

  assert.equal(parseWikipediaSummary({ type: 'disambiguation' }, '成都'), null);
  assert.equal(parseWikipediaSummary({ title: '成都' }, '成都'), null);
  assert.equal(parseWikipediaSummary(null, '成都'), null);
});

test('parseBaikeImage: 兼容 og:image 的两种属性顺序，过滤非 http 地址', () => {
  const a = parseBaikeImage(
    '<meta content="https://bkimg.cdn.bcebos.com/pic/abc.jpg" property="og:image"/>',
    '成都',
  );
  assert.equal(a?.image_url, 'https://bkimg.cdn.bcebos.com/pic/abc.jpg');
  assert.equal(a?.source, 'baike');
  const b = parseBaikeImage(
    '<meta property="og:image" content="https://bkimg.cdn.bcebos.com/pic/def.png">',
    '成都',
  );
  assert.equal(b?.image_url, 'https://bkimg.cdn.bcebos.com/pic/def.png');
  assert.equal(parseBaikeImage('<meta property="og:image" content="javascript:alert(1)">', 'x'), null);
  assert.equal(parseBaikeImage('<html>验证码</html>', 'x'), null);
});

function mockFetch(handler: (url: string) => Response | Promise<Response>): string[] {
  const calls: string[] = [];
  globalThis.fetch = (async (input: string | URL | Request) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    calls.push(url);
    return handler(url);
  }) as typeof fetch;
  return calls;
}

test('fetchPlacePhoto: 必应优先（不先等维基超时）；全部失败返回 image_url=null 不抛错', async () => {
  const calls = mockFetch((url) => {
    if (url.includes('bing.com')) {
      return new Response(
        '<a m="{&quot;murl&quot;:&quot;https://img.example.com/cd.jpg&quot;,&quot;purl&quot;:&quot;https://example.com/cd&quot;,&quot;t&quot;:&quot;成都风景&quot;}"></a>',
        { status: 200 },
      );
    }
    return new Response('unexpected', { status: 500 });
  });
  const photo = await fetchPlacePhoto('成都', '四川');
  assert.equal(photo.image_url, 'https://img.example.com/cd.jpg');
  assert.equal(photo.source, 'bing');
  assert.equal(photo.title, '成都风景');
  assert.ok(calls.some((u) => u.includes('cn.bing.com/images/search')));
  assert.ok(calls.some((u) => u.includes(encodeURIComponent('成都 四川 风景'))));
  assert.ok(!calls.some((u) => u.startsWith('https://zh.wikipedia.org/')), '必应命中时不应先等维基超时');
  assert.ok(!calls.some((u) => u.includes('baike.baidu.com')));

  resetPlaceCaches();
  const allCalls = mockFetch(() => new Response('down', { status: 500 }));
  const missing = await fetchPlacePhoto('不存在的地方', '');
  assert.equal(missing.image_url, null);
  assert.equal(missing.source, null);
  assert.ok(allCalls.length >= 3, '应依次尝试必应/百科/维基');
  assert.ok(allCalls.some((u) => u.includes('baike.baidu.com')));
  assert.ok(allCalls.some((u) => u.startsWith('https://zh.wikipedia.org/')));
});

test('路由：搜索返回 400/502/200，结果缓存命中；图片路由 200 + image_url=null 降级', async () => {
  resetPlaceCaches();
  const app = Fastify();
  await registerPlaceRoutes(app);
  await app.ready();

  mockFetch(async () => new Response(JSON.stringify({ results: [] }), { status: 200 }));
  const bad = await app.inject({ method: 'GET', url: '/api/places/search?q=' });
  assert.equal(bad.statusCode, 400);

  globalThis.fetch = (async () => new Response('bad gateway', { status: 502 })) as typeof fetch;
  const down = await app.inject({ method: 'GET', url: '/api/places/search?q=成都' });
  assert.equal(down.statusCode, 502);
  // 说明：裸 Fastify 实例没有 app.ts 的 HttpError → {error, message} 映射，这里只断言 502 状态码。

  const calls = mockFetch(
    async () =>
      new Response(
        JSON.stringify({
          results: [
            {
              name: '成都',
              admin1: '四川省',
              country: '中国',
              country_code: 'CN',
              latitude: 30.67,
              longitude: 104.06,
              population: 9000000,
              feature_code: 'PPLA',
            },
          ],
        }),
        { status: 200 },
      ),
  );
  const ok = await app.inject({ method: 'GET', url: '/api/places/search?q=成都&limit=8' });
  assert.equal(ok.statusCode, 200);
  assert.equal(ok.json().cached, false);
  assert.equal(ok.json().items[0].name, '成都');
  assert.equal(ok.json().items[0].province, '四川');
  const again = await app.inject({ method: 'GET', url: '/api/places/search?q=成都&limit=8' });
  assert.equal(again.json().cached, true);
  assert.equal(calls.length, 1, '第二次应命中缓存不发上游请求');

  const photoMiss = await app.inject({ method: 'GET', url: '/api/place-photo?name=成都&province=四川' });
  assert.equal(photoMiss.statusCode, 200);
  assert.equal(photoMiss.json().image_url, null);
  const photoBad = await app.inject({ method: 'GET', url: '/api/place-photo' });
  assert.equal(photoBad.statusCode, 400);

  await app.close();
});
