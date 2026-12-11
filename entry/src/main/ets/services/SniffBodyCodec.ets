/**
 * r537：旁听正文的提取/解码纯函数（SniffBodyWorker 专用，独立成模块是因为
 * @Concurrent 函数只能引用 import 进来的函数，不能调同文件的模块级函数）。
 * 与 CdpPassiveSniffer 内的同名实现逐字同口径（那边还要给其他小消息用，
 * 保留不动；这边是纯函数复刻，不共享任何状态）。
 *
 * r548：新增流式原语（findBodyRange / decodeBase64Block / unescapeBlock），
 * worker 改走「定位正文区间 → 分块解码 → 逐块写盘」，
 * 不再把多 MB 正文全量提取成串、全量解码。动因（2026-12-10 真机六次
 * APP_CRASH 定案）：旧 decodeBody 在 worker 内同时持有 msg 原文、提取出的
 * body 全串、解码输出与 slice 拷贝四份大对象，文本支的 unescapeJsonString
 * 又逐字 += 拼接、数百万次分配翻搅 TaskPool 共享堆，最终在 unescape 内
 * 连 32 字节都分不出来（SharedHeap OOM）。流式原语的输出字节与旧
 * decodeBody 逐字一致（unescapeBlock 是 unescapeJsonString 的分块等价
 * 实现，含 \u 残缺、parseInt 前缀解析、孤代理等边角口径），旧三件套保留
 * 在本文件作口径基准，不再被 worker 调用。
 */
import util from '@ohos.util';
import fs from '@ohos.file.fs';

/** r548：流式处理的原始块大小（字符数）。131072 是 4 的倍数——base64 按
 * 本块长切片时中间块恒 4 字符对齐，padding 只会出现在最后一块。 */
export const BODY_BLOCK_CHARS: number = 131072;

export function extractString(json: string, key: string): string {
  const pattern: string = '"' + key + '":\\s*"((?:[^"\\\\]|\\\\.)*)"';
  const re: RegExp = new RegExp(pattern);
  const m: RegExpExecArray | null = re.exec(json);
  return m ? m[1] : '';
}

export function extractBool(json: string, key: string): boolean {
  return json.indexOf('"' + key + '":true') >= 0;
}

export function unescapeJsonString(s: string): string {
  let out: string = '';
  let i: number = 0;
  while (i < s.length) {
    const ch: string = s.charAt(i);
    if (ch === '\\' && i + 1 < s.length) {
      const next: string = s.charAt(i + 1);
      if (next === 'n') {
        out += '\n';
        i += 2;
      } else if (next === 'r') {
        out += '\r';
        i += 2;
      } else if (next === 't') {
        out += '\t';
        i += 2;
      } else if (next === '"') {
        out += '"';
        i += 2;
      } else if (next === '\\') {
        out += '\\';
        i += 2;
      } else if (next === '/') {
        out += '/';
        i += 2;
      } else if (next === 'b') {
        out += '\b';
        i += 2;
      } else if (next === 'f') {
        out += '\f';
        i += 2;
      } else if (next === 'u' && i + 5 < s.length) {
        const code: number = parseInt(s.substring(i + 2, i + 6), 16);
        if (!isNaN(code)) {
          out += String.fromCharCode(code);
          i += 6;
        } else {
          out += next;
          i += 2;
        }
      } else {
        out += next;
        i += 2;
      }
    } else {
      out += ch;
      i += 1;
    }
  }
  return out;
}

export function decodeBody(body: string, base64Encoded: boolean): ArrayBuffer {
  if (base64Encoded) {
    if (body.length === 0) {
      return new ArrayBuffer(0);
    }
    const u8: Uint8Array = new util.Base64Helper().decodeSync(body);
    return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
  }
  const text: string = unescapeJsonString(body);
  if (text.length === 0) {
    return new ArrayBuffer(0);
  }
  // r569：文本支是 cp1252 解码串，逆映射回原始字节（勿 UTF-8 编码）
  return encodeCp1252Block(text);
}

/**
 * r548：在 CDP 响应原文里定位 "body" 字符串值的原始区间（仍是 JSON 转义
 * 形态），返回 [内容起始下标, 结束引号下标]（内容 = [start, end)）；
 * 找不到合式字段返回 [-1, -1]（调用方按空正文处理，与 extractString
 * 返回 '' 的旧口径等价）。与 extractString 的正则逐项同语义：找
 * `"body":` + 可选空白 + `"`，内容按反斜杠转义感知扫到第一个未转义的
 * `"`；第一处 `"body":` 不合式时继续找下一处（正则的全局重试语义）。
 * 全程只移下标、不产出子串——多 MB 正文不再被整体拷一份出来。
 */
export function findBodyRange(msg: string): number[] {
  const key: string = '"body":';
  let from: number = 0;
  while (from < msg.length) {
    const at: number = msg.indexOf(key, from);
    if (at < 0) {
      return [-1, -1];
    }
    let i: number = at + key.length;
    while (i < msg.length) {
      const c: string = msg.charAt(i);
      if (c === ' ' || c === '\t' || c === '\n' || c === '\r' || c === '\f' || c === '\v') {
        i++;
      } else {
        break;
      }
    }
    if (i < msg.length && msg.charAt(i) === '"') {
      const start: number = i + 1;
      let j: number = start;
      while (j < msg.length) {
        const ch: string = msg.charAt(j);
        if (ch === '\\') {
          j += 2;
        } else if (ch === '"') {
          return [start, j];
        } else {
          j++;
        }
      }
      return [-1, -1];
    }
    from = at + key.length;
  }
  return [-1, -1];
}

/** r548：写盘一小块：fs 错误在此拼上「落盘失败: 」前缀再抛，与解码的
 * 原始错误区分（SniffBodyWorker 的失败口径）。放本模块是因为
 * @Concurrent 函数只能调用 import 进来的函数。 */
export function writeBodyBlock(fd: number, buf: ArrayBuffer): void {
  try {
    fs.writeSync(fd, buf);
  } catch (e) {
    throw new Error(`落盘失败: ${(e as Error).message}`);
  }
}

/** r548：解码一小块 base64（块长恒为 4 的倍数或整段的最后一块），返回
 * 精确大小的 ArrayBuffer。非法输入由 decodeSync 原样抛错（口径不变）。 */
export function decodeBase64Block(block: string): ArrayBuffer {
  if (block.length === 0) {
    return new ArrayBuffer(0);
  }
  const u8: Uint8Array = new util.Base64Helper().decodeSync(block);
  return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
}

/**
 * r569：Windows-1252 码点 → 原始字节（无对应返回 -1）。
 * CDP Network.getResponseBody 在 base64Encoded=false 时，正文是浏览器把
 * 原始字节按 windows-1252（无 charset 时的默认文本解码）解成的字符串：
 * 0xff→U+00FF、0x80→U+20AC（€）、0x93→U+201C 等。把这种字符串再按
 * UTF-8 编码写盘，高位字节全部膨胀变形（0xff→c3bf、0x80→e282ac）——
 * 2026-12-11 FC2 成品文件头定性实证，旁听抄取的分片整片如此损坏
 * （首片原 610248 B、抄到 951871 B）。逆映射逐字还原原始字节：
 * U+0000–U+00FF 恒等（含 cp1252 未定义位 0x81/0x8D/0x8F/0x90/0x9D
 * 按 WHATWG 口径映射到同值 C1 码点），0x80–0x9F 的可打印字形按下表。
 */
export function cp1252ByteForCodePoint(cp: number): number {
  if (cp >= 0 && cp <= 0xFF) {
    return cp;
  }
  switch (cp) {
    case 0x20AC: return 0x80;
    case 0x201A: return 0x82;
    case 0x0192: return 0x83;
    case 0x201E: return 0x84;
    case 0x2026: return 0x85;
    case 0x2020: return 0x86;
    case 0x2021: return 0x87;
    case 0x02C6: return 0x88;
    case 0x2030: return 0x89;
    case 0x0160: return 0x8A;
    case 0x2039: return 0x8B;
    case 0x0152: return 0x8C;
    case 0x017D: return 0x8E;
    case 0x2018: return 0x91;
    case 0x2019: return 0x92;
    case 0x201C: return 0x93;
    case 0x201D: return 0x94;
    case 0x2022: return 0x95;
    case 0x2013: return 0x96;
    case 0x2014: return 0x97;
    case 0x02DC: return 0x98;
    case 0x2122: return 0x99;
    case 0x0161: return 0x9A;
    case 0x203A: return 0x9B;
    case 0x0153: return 0x9C;
    case 0x017E: return 0x9E;
    case 0x0178: return 0x9F;
    default: return -1;
  }
}

/**
 * r569：把 getResponseBody 文本支的字符串逐字逆映射回原始字节。
 * 无法映射的码点（不应出现在 cp1252 解码串里，如服务端真声明了
 * charset=utf-8 的文本）退回 UTF-8 编码该字，保底不丢内容。
 */
export function encodeCp1252Block(text: string): ArrayBuffer {
  const bytes: number[] = [];
  for (let i: number = 0; i < text.length; i++) {
    const cp: number = text.charCodeAt(i);
    const b: number = cp1252ByteForCodePoint(cp);
    if (b >= 0) {
      bytes.push(b);
    } else {
      const u8: Uint8Array = new util.TextEncoder().encodeInto(text.charAt(i));
      for (let k: number = 0; k < u8.length; k++) {
        bytes.push(u8[k]);
      }
    }
  }
  const out: Uint8Array = new Uint8Array(bytes.length);
  for (let i: number = 0; i < bytes.length; i++) {
    out[i] = bytes[i];
  }
  return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
}

/**
 * r548：unescapeJsonString 的分块等价实现。输入是一块原始（JSON 转义
 * 形态）文本，返回 [本块解出的文本, 尾部未完整转义的原始残段]：残段只
 * 可能是块尾的一个孤反斜杠或一条截断的 \uXXXX（< 6 字符），调用方把它
 * 拼到下一块开头再调本函数。isFinal=true 时不留残段——残缺转义按旧口径
 * 当普通字符处理（孤反斜杠原样、\u 不足 4 位时先出 'u' 再把残字当普通
 * 字符扫）。内部用「切片 + join」拼装（普通段整段 slice、转义逐个入列），
 * 分配量与块长同阶，不再逐字 +=。逐项口径与 unescapeJsonString 一致，
 * 含 parseInt 的前缀解析（如 "12G4" → 0x12）与 NaN 时出 'u' 的边角。
 */
export function unescapeBlock(raw: string, isFinal: boolean): string[] {
  const pieces: string[] = [];
  const len: number = raw.length;
  let segStart: number = 0;
  let i: number = 0;
  let carry: string = '';
  while (i < len) {
    if (raw.charAt(i) !== '\\') {
      i++;
      continue;
    }
    if (i > segStart) {
      pieces.push(raw.slice(segStart, i));
    }
    if (i + 1 >= len) {
      // 孤反斜杠在块尾：非最终块留给下一块配对；最终块按旧口径原样输出
      if (isFinal) {
        pieces.push('\\');
        i += 1;
        segStart = i;
      } else {
        carry = raw.slice(i);
        segStart = len;
        i = len;
      }
      break;
    }
    const next: string = raw.charAt(i + 1);
    if (next === 'u') {
      if (i + 5 >= len) {
        // \u 后不足 4 位：非最终块整段留残；最终块按旧口径先出 'u'，
        // 余下残字回到主循环当普通字符扫
        if (!isFinal) {
          carry = raw.slice(i);
          segStart = len;
          i = len;
          break;
        }
        pieces.push('u');
        i += 2;
        segStart = i;
        continue;
      }
      const code: number = parseInt(raw.slice(i + 2, i + 6), 16);
      if (!isNaN(code)) {
        pieces.push(String.fromCharCode(code));
        i += 6;
      } else {
        pieces.push('u');
        i += 2;
      }
      segStart = i;
      continue;
    }
    let rep: string = '';
    if (next === 'n') {
      rep = '\n';
    } else if (next === 'r') {
      rep = '\r';
    } else if (next === 't') {
      rep = '\t';
    } else if (next === '"') {
      rep = '"';
    } else if (next === '\\') {
      rep = '\\';
    } else if (next === '/') {
      rep = '/';
    } else if (next === 'b') {
      rep = '\b';
    } else if (next === 'f') {
      rep = '\f';
    } else {
      rep = next;
    }
    pieces.push(rep);
    i += 2;
    segStart = i;
  }
  if (segStart < len) {
    pieces.push(raw.slice(segStart));
  }
  return [pieces.join(''), carry];
}
