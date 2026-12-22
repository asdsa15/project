import test from 'node:test';
import assert from 'node:assert/strict';
import {
  buildSubsonicAuthParams,
  htmlToPlainText,
  isAllowedRemoteBookUrl,
  parseOpdsFeed,
  searchBooks,
  searchMusic,
} from '../src/lib/leisure-sources.js';

test('buildSubsonicAuthParams generates standard salted md5 token', () => {
  const params = buildSubsonicAuthParams('alice', 'secret', 'deadbeef');
  assert.equal(params.get('u'), 'alice');
  assert.equal(params.get('s'), 'deadbeef');
  assert.equal(params.get('v'), '1.16.1');
  assert.equal(params.get('f'), 'json');
  assert.equal(params.get('t')?.length, 32);
});

test('parseOpdsFeed extracts entries and prefers text/plain acquisition links', () => {
  const xml = `<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <id>urn:book:1</id>
    <title>三体</title>
    <author><name>刘慈欣</name></author>
    <summary>科幻经典</summary>
    <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/dl/1.epub"/>
    <link rel="http://opds-spec.org/acquisition" type="text/plain; charset=utf-8" href="/dl/1.txt"/>
  </entry>
</feed>`;
  const items = parseOpdsFeed(xml, 'https://books.example.com/opds');
  assert.equal(items.length, 1);
  assert.equal(items[0].title, '三体');
  assert.equal(items[0].author, '刘慈欣');
  assert.equal(items[0].format, 'txt');
  assert.equal(items[0].text_url, 'https://books.example.com/dl/1.txt');
});

test('htmlToPlainText strips scripts/styles and preserves paragraphs', () => {
  const html = '<html><style>body{color:red}</style><body><h1>第一章</h1><p>你好 &amp; 世界</p><script>alert(1)</script></body></html>';
  assert.equal(htmlToPlainText(html), '第一章\n\n你好 & 世界');
});

test('isAllowedRemoteBookUrl blocks loopback and private IPs by default', () => {
  assert.equal(isAllowedRemoteBookUrl('https://www.gutenberg.org/cache/epub/1/pg1.txt'), true);
  assert.equal(isAllowedRemoteBookUrl('http://127.0.0.1:8080/secret'), false);
  assert.equal(isAllowedRemoteBookUrl('http://192.168.1.5/book.txt'), false);
  assert.equal(isAllowedRemoteBookUrl('file:///etc/passwd'), false);
});

test('searchMusic falls back to radio_browser when unconfigured', async () => {
  const fakeFetch = (async () =>
    new Response(
      JSON.stringify([
        {
          stationuuid: 'st-1',
          name: 'LoFi Beats Radio',
          url_resolved: 'https://stream.example.com/lofi.mp3',
          country: 'China',
          tags: 'lofi,chill',
        },
      ]),
      { status: 200, headers: { 'content-type': 'application/json' } },
    )) as unknown as typeof fetch;
  const res = await searchMusic('lofi', { fetchImpl: fakeFetch });
  assert.equal(res.provider, 'radio_browser');
  assert.equal(res.items.length, 1);
  assert.equal(res.items[0].is_live, true);
  assert.equal(res.items[0].stream_url, 'https://stream.example.com/lofi.mp3');
});

test('searchBooks falls back to gutendex when unconfigured', async () => {
  const fakeFetch = (async () =>
    new Response(
      JSON.stringify({
        results: [
          {
            id: 23950,
            title: '三国演义',
            authors: [{ name: '罗贯中' }],
            subjects: ['Chinese fiction'],
            formats: { 'text/plain; charset=utf-8': 'https://www.gutenberg.org/ebooks/23950.txt.utf-8' },
          },
        ],
      }),
      { status: 200, headers: { 'content-type': 'application/json' } },
    )) as unknown as typeof fetch;
  const res = await searchBooks('三国', { fetchImpl: fakeFetch });
  assert.equal(res.provider, 'gutendex');
  assert.equal(res.items.length, 1);
  assert.equal(res.items[0].title, '三国演义');
  assert.equal(res.items[0].author, '罗贯中');
});
