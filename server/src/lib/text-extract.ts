/**
 * v1.8.1 轻量文本提取（零第三方依赖）：
 *  - HTML → 纯文本 / 标题 / og 元信息（正文阅读、链接追价共用）
 *  - PDF → 纯文本（解析 FlateDecode 内容流中的 Tj / TJ / ' / " 文本操作符；
 *    支持 UTF-16BE/LE 十六进制字符串与 PDF 字面量转义；扫描件无文本时返回空串，由调用方给出中文提示）
 *
 * 所有函数都对坏数据容错：解析失败返回空串/部分结果，不抛异常。
 */
import { inflateRawSync, inflateSync } from 'node:zlib';

/* -------------------------------------------------------------------------- */
/* HTML                                                                        */
/* -------------------------------------------------------------------------- */

const NAMED_ENTITIES: Record<string, string> = {
  amp: '&',
  lt: '<',
  gt: '>',
  quot: '"',
  apos: "'",
  nbsp: ' ',
  ensp: ' ',
  emsp: ' ',
  middot: '·',
  hellip: '…',
  mdash: '—',
  ndash: '–',
  ldquo: '“',
  rdquo: '”',
  lsquo: '‘',
  rsquo: '’',
  copy: '©',
  reg: '®',
  trade: '™',
  yen: '¥',
  times: '×',
  divide: '÷',
};

export function decodeHtmlEntities(input: string): string {
  if (!input) return '';
  return input.replace(/&(#x[0-9a-fA-F]+|#\d+|[a-zA-Z][a-zA-Z0-9]+);/g, (whole, body: string) => {
    if (body.startsWith('#x') || body.startsWith('#X')) {
      const code = Number.parseInt(body.slice(2), 16);
      if (Number.isFinite(code) && code > 0 && code <= 0x10ffff) {
        try {
          return String.fromCodePoint(code);
        } catch {
          return whole;
        }
      }
      return whole;
    }
    if (body.startsWith('#')) {
      const code = Number.parseInt(body.slice(1), 10);
      if (Number.isFinite(code) && code > 0 && code <= 0x10ffff) {
        try {
          return String.fromCodePoint(code);
        } catch {
          return whole;
        }
      }
      return whole;
    }
    const named = NAMED_ENTITIES[body.toLowerCase()];
    return named ?? whole;
  });
}

/** 去除 script/style/注释/标签并解码实体，压缩空白为可读纯文本。 */
export function htmlToText(html: string): string {
  if (!html) return '';
  let s = String(html);
  s = s.replace(/<script\b[\s\S]*?<\/script>/gi, ' ');
  s = s.replace(/<style\b[\s\S]*?<\/style>/gi, ' ');
  s = s.replace(/<noscript\b[\s\S]*?<\/noscript>/gi, ' ');
  s = s.replace(/<!--[\s\S]*?-->/g, ' ');
  s = s.replace(/<(?:br|\/p|\/div|\/li|\/h[1-6]|\/tr|\/section|\/article)\b[^>]*>/gi, '\n');
  s = s.replace(/<[^>]+>/g, ' ');
  s = decodeHtmlEntities(s);
  s = s
    .replace(/\r\n?/g, '\n')
    .replace(/[ \t\u00a0]+/g, ' ')
    .replace(/ *\n */g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
  return s;
}

function cleanTitle(raw: string): string {
  return decodeHtmlEntities(raw).replace(/\s+/g, ' ').trim();
}

export function extractHtmlTitle(html: string): string {
  if (!html) return '';
  const og =
    /<meta[^>]+(?:property|name)\s*=\s*["']og:title["'][^>]*content\s*=\s*["']([^"']*)["']/i.exec(html) ??
    /<meta[^>]+content\s*=\s*["']([^"']*)["'][^>]*(?:property|name)\s*=\s*["']og:title["']/i.exec(html);
  if (og && og[1] && cleanTitle(og[1])) return cleanTitle(og[1]);
  const t = /<title[^>]*>([\s\S]*?)<\/title>/i.exec(html);
  if (t && t[1]) return cleanTitle(t[1]);
  return '';
}

export type HtmlMeta = {
  title: string;
  image: string;
  price: number | null;
};

function readMetaTag(html: string, attr: 'property' | 'name', key: string): string {
  const escaped = key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const re1 = new RegExp(`<meta[^>]+${attr}\\s*=\\s*["']${escaped}["'][^>]*content\\s*=\\s*["']([^"']*)["']`, 'i').exec(html);
  if (re1 && re1[1] !== undefined) return cleanTitle(re1[1]);
  const re2 = new RegExp(`<meta[^>]+content\\s*=\\s*["']([^"']*)["'][^>]*${attr}\\s*=\\s*["']${escaped}["']`, 'i').exec(html);
  if (re2 && re2[1] !== undefined) return cleanTitle(re2[1]);
  return '';
}

/** 解析 og:title / og:image / og:price:amount / product:price:amount / itemprop price 等常见元信息。 */
export function extractHtmlMeta(html: string): HtmlMeta {
  if (!html) return { title: '', image: '', price: null };
  const title = extractHtmlTitle(html);
  let image = '';
  for (const key of ['og:image', 'twitter:image', 'twitter:image:src']) {
    const v = readMetaTag(html, 'property', key) || readMetaTag(html, 'name', key);
    if (v) {
      image = v;
      break;
    }
  }
  let price: number | null = null;
  const priceCandidates: string[] = [];
  for (const key of ['og:price:amount', 'product:price:amount', 'price', 'twitter:data1']) {
    const v = readMetaTag(html, 'property', key) || readMetaTag(html, 'name', key);
    if (v) priceCandidates.push(v);
  }
  const itemprop = /itemprop\s*=\s*["']price["'][^>]*content\s*=\s*["']([^"']+)["']/i.exec(html) ??
    /content\s*=\s*["']([^"']+)["'][^>]*itemprop\s*=\s*["']price["']/i.exec(html);
  if (itemprop && itemprop[1]) priceCandidates.push(itemprop[1]);
  for (const raw of priceCandidates) {
    const cleaned = raw.replace(/[¥￥,，\s]/g, '').replace(/^rmb/i, '').replace(/元$/, '');
    const n = Number(cleaned);
    if (Number.isFinite(n) && n > 0 && n <= 1_000_000_000) {
      price = Math.round((n + Number.EPSILON) * 100) / 100;
      break;
    }
  }
  return { title, image, price };
}

/* -------------------------------------------------------------------------- */
/* PDF（轻量纯 Node 提取）                                                      */
/* -------------------------------------------------------------------------- */

function decodePdfBytes(bytes: number[]): string {
  if (bytes.length === 0) return '';
  // UTF-16BE BOM
  if (bytes.length >= 2 && bytes[0] === 0xfe && bytes[1] === 0xff) {
    let out = '';
    for (let i = 2; i + 1 < bytes.length; i += 2) {
      out += String.fromCharCode(((bytes[i]! << 8) | bytes[i + 1]!) & 0xffff);
    }
    return out;
  }
  // UTF-16LE BOM
  if (bytes.length >= 2 && bytes[0] === 0xff && bytes[1] === 0xfe) {
    let out = '';
    for (let i = 2; i + 1 < bytes.length; i += 2) {
      out += String.fromCharCode(((bytes[i + 1]! << 8) | bytes[i]!) & 0xffff);
    }
    return out;
  }
  const buf = Buffer.from(bytes);
  // 优先按 UTF-8 解码；出现替换字符时回退 latin1（PDF WinAnsi/Latin1 常见）
  const utf8 = buf.toString('utf8');
  if (!utf8.includes('\uFFFD')) return utf8;
  return buf.toString('latin1');
}

/** 解析 PDF 字面量字符串 `( ... )` 的转义（\n \r \t \b \f \( \) \\ \ddd 八进制 行续接）。 */
function decodePdfLiteral(raw: string): string {
  const bytes: number[] = [];
  for (let i = 0; i < raw.length; i += 1) {
    const ch = raw[i]!;
    if (ch !== '\\') {
      bytes.push(ch.charCodeAt(0) & 0xff);
      continue;
    }
    i += 1;
    if (i >= raw.length) break;
    const esc = raw[i]!;
    if (esc === 'n') bytes.push(0x0a);
    else if (esc === 'r') bytes.push(0x0d);
    else if (esc === 't') bytes.push(0x09);
    else if (esc === 'b') bytes.push(0x08);
    else if (esc === 'f') bytes.push(0x0c);
    else if (esc === '(') bytes.push(0x28);
    else if (esc === ')') bytes.push(0x29);
    else if (esc === '\\') bytes.push(0x5c);
    else if (esc === '\r' || esc === '\n') {
      // 行续接：跳过换行（CRLF 视为一个）
      if (esc === '\r' && raw[i + 1] === '\n') i += 1;
    } else if (esc >= '0' && esc <= '7') {
      let oct = esc;
      while (oct.length < 3 && raw[i + 1] !== undefined && raw[i + 1]! >= '0' && raw[i + 1]! <= '7') {
        i += 1;
        oct += raw[i]!;
      }
      bytes.push(Number.parseInt(oct, 8) & 0xff);
    } else {
      bytes.push(esc.charCodeAt(0) & 0xff);
    }
  }
  return decodePdfBytes(bytes);
}

function decodePdfHex(hexRaw: string): string {
  const hex = hexRaw.replace(/[^0-9a-fA-F]/g, '');
  const padded = hex.length % 2 === 1 ? `${hex}0` : hex;
  const bytes: number[] = [];
  for (let i = 0; i < padded.length; i += 2) {
    bytes.push(Number.parseInt(padded.slice(i, i + 2), 16));
  }
  if (bytes.length === 0) return '';
  // 无 BOM 的偶数长度且零字节分布像 UTF-16BE（高位字节为 0）→ 按 UTF-16BE 解码
  const hasBom = (bytes[0] === 0xfe && bytes[1] === 0xff) || (bytes[0] === 0xff && bytes[1] === 0xfe);
  if (!hasBom && bytes.length >= 4 && bytes.length % 2 === 0) {
    let zeroHigh = 0;
    let pairs = 0;
    for (let i = 0; i + 1 < bytes.length; i += 2) {
      pairs += 1;
      if (bytes[i] === 0) zeroHigh += 1;
    }
    if (pairs > 0 && zeroHigh / pairs > 0.5) {
      let out = '';
      for (let i = 0; i + 1 < bytes.length; i += 2) {
        out += String.fromCharCode((bytes[i]! << 8) | bytes[i + 1]!);
      }
      return out;
    }
  }
  return decodePdfBytes(bytes);
}

/** 从一段解码后的内容流文本中提取 Tj/TJ/'/" 文本。 */
function extractTextFromContentStream(content: string): string {
  if (!content) return '';
  const out: string[] = [];
  const operands: Array<{ kind: 'str' | 'arr' | 'num' | 'other'; value: string }> = [];
  let i = 0;
  const n = content.length;
  const emit = (s: string) => {
    if (s) out.push(s);
  };
  const newline = () => {
    if (out.length > 0 && !out[out.length - 1]!.endsWith('\n')) out.push('\n');
  };

  const readLiteral = (): string => {
    // 当前位置在 '('
    let depth = 1;
    let raw = '';
    i += 1;
    while (i < n && depth > 0) {
      const ch = content[i]!;
      if (ch === '\\') {
        raw += ch;
        i += 1;
        if (i < n) {
          raw += content[i]!;
          // 八进制最多再跟两位
          if (content[i]! >= '0' && content[i]! <= '7') {
            for (let k = 0; k < 2 && i + 1 < n && content[i + 1]! >= '0' && content[i + 1]! <= '7'; k += 1) {
              i += 1;
              raw += content[i]!;
            }
          }
          i += 1;
        }
        continue;
      }
      if (ch === '(') depth += 1;
      else if (ch === ')') {
        depth -= 1;
        if (depth === 0) {
          i += 1;
          break;
        }
      }
      raw += ch;
      i += 1;
    }
    return decodePdfLiteral(raw);
  };

  while (i < n) {
    const ch = content[i]!;
    if (ch === '%') {
      // 注释到行尾
      while (i < n && content[i] !== '\n' && content[i] !== '\r') i += 1;
      continue;
    }
    if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n' || ch === '\f' || ch === '\0') {
      i += 1;
      continue;
    }
    if (ch === '(') {
      const s = readLiteral();
      operands.push({ kind: 'str', value: s });
      continue;
    }
    if (ch === '<' && content[i + 1] !== '<') {
      const end = content.indexOf('>', i + 1);
      if (end === -1) break;
      const s = decodePdfHex(content.slice(i + 1, end));
      operands.push({ kind: 'str', value: s });
      i = end + 1;
      continue;
    }
    if (ch === '[') {
      // TJ 数组：收集内部字符串并按大间距插入空格
      i += 1;
      let arrText = '';
      let guard = 0;
      while (i < n && content[i] !== ']' && guard < 100000) {
        guard += 1;
        const c = content[i]!;
        if (c === '(') {
          arrText += readLiteral();
          continue;
        }
        if (c === '<' && content[i + 1] !== '<') {
          const end = content.indexOf('>', i + 1);
          if (end === -1) {
            i = n;
            break;
          }
          arrText += decodePdfHex(content.slice(i + 1, end));
          i = end + 1;
          continue;
        }
        if (c === '-' || (c >= '0' && c <= '9')) {
          let numStr = '';
          while (i < n && /[-+0-9.]/.test(content[i]!)) {
            numStr += content[i]!;
            i += 1;
          }
          const num = Number(numStr);
          if (Number.isFinite(num) && num <= -180 && arrText && !arrText.endsWith(' ')) arrText += ' ';
          continue;
        }
        i += 1;
      }
      if (i < n && content[i] === ']') i += 1;
      operands.push({ kind: 'arr', value: arrText });
      continue;
    }
    if (ch === '<' && content[i + 1] === '<') {
      // 字典片段：跳过
      const end = content.indexOf('>>', i + 2);
      i = end === -1 ? i + 2 : end + 2;
      continue;
    }
    if (ch === '>' || ch === ']' || ch === ')' || ch === '{' || ch === '}') {
      i += 1;
      continue;
    }
    if (ch === '/') {
      // 名字操作数（如 /F1 /DeviceRGB）：读到分隔符并忽略
      let j = i + 1;
      while (j < n && !/[\s()<>[\]{}/%]/.test(content[j]!)) j += 1;
      operands.push({ kind: 'other', value: content.slice(i, j) });
      i = j;
      continue;
    }
    // 普通 token（数字或操作符）
    let j = i;
    while (j < n && !/[\s()<>[\]{}/%]/.test(content[j]!)) j += 1;
    const token = content.slice(i, j);
    i = j;
    if (/^[+-]?(?:\d+\.?\d*|\.\d+)$/.test(token)) {
      operands.push({ kind: 'num', value: token });
      continue;
    }
    if (token === 'Tj' || token === "'" || token === '"') {
      const strOp = [...operands].reverse().find((o) => o.kind === 'str');
      if (token !== 'Tj') newline();
      if (strOp) emit(strOp.value);
      operands.length = 0;
      continue;
    }
    if (token === 'TJ') {
      const arrOp = [...operands].reverse().find((o) => o.kind === 'arr');
      if (arrOp) emit(arrOp.value);
      operands.length = 0;
      continue;
    }
    if (token === 'T*' || token === 'Td' || token === 'TD' || token === 'Tm' || token === 'BT' || token === 'ET') {
      newline();
      operands.length = 0;
      continue;
    }
    // 其它操作符：清空操作数
    operands.length = 0;
  }
  return out.join('').replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
}

function tryInflate(bytes: Buffer): Buffer | null {
  try {
    return inflateSync(bytes);
  } catch {
    /* try raw deflate */
  }
  try {
    return inflateRawSync(bytes);
  } catch {
    return null;
  }
}

/**
 * 从 PDF 字节中提取纯文本（尽力而为）：遍历所有 stream（FlateDecode 先解压），
 * 解析文本操作符并拼接；无文本（扫描件/加密/损坏）返回空串。
 */
export function extractPdfText(buf: Buffer): string {
  if (!buf || buf.length === 0) return '';
  const head = buf.subarray(0, 1024).toString('latin1');
  if (!head.includes('%PDF')) return '';
  const raw = buf.toString('latin1');
  const chunks: string[] = [];
  let pos = 0;
  let guard = 0;
  while (pos < raw.length && guard < 5000) {
    guard += 1;
    const idx = raw.indexOf('stream', pos);
    if (idx === -1) break;
    // 跳过 endstream 中的 stream
    if (idx >= 3 && raw.slice(idx - 3, idx) === 'end') {
      pos = idx + 6;
      continue;
    }
    let start = idx + 6;
    if (raw[start] === '\r') start += 1;
    if (raw[start] === '\n') start += 1;
    const end = raw.indexOf('endstream', start);
    if (end === -1) break;
    pos = end + 9;
    // 往前找该 stream 的字典（最多 800 字符，避免跨对象误判）
    const dictStart = Math.max(0, idx - 800);
    const dict = raw.slice(dictStart, idx);
    const isFlate = /\/FlateDecode|\/Fl(?:ate)?\b/.test(dict);
    const isImage = /\/Subtype\s*\/Image|\/Image\b/.test(dict);
    if (isImage) continue;
    let streamEnd = end;
    const lenMatch = /\/Length\s+(\d+)\b/.exec(dict);
    if (lenMatch && lenMatch[1]) {
      const declared = Number(lenMatch[1]);
      if (Number.isFinite(declared) && declared > 0 && start + declared <= buf.length && start + declared <= end + 4) {
        streamEnd = start + declared;
      }
    }
    let bytes = buf.subarray(start, streamEnd);
    if (isFlate) {
      const inflated = tryInflate(bytes);
      if (!inflated) continue;
      bytes = inflated;
    }
    const content = bytes.toString('latin1');
    // 只处理看起来像内容流的片段（包含文本操作符或 BT）；也已覆盖无 BT 的简单流
    if (content.length === 0) continue;
    if (!/(Tj|TJ|BT)\b/.test(content)) continue;
    const text = extractTextFromContentStream(content);
    if (text) chunks.push(text);
  }
  return chunks.join('\n').replace(/\n{3,}/g, '\n\n').trim();
}
