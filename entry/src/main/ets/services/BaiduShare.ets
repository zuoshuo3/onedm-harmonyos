/**
 * 百度网盘分享链接解析（r881 新增）。
 * 通用嗅探在提取码页加载失败、0 候选；本适配器走分享页同款接口：
 * share/verify 验提取码 → 分享页 locals-data 取 shareid/share_uk →
 * share/list 递归列文件先出候选（名称/大小精确）→ 勾选后
 * gettemplatevariable 取 sign + api/sharedownload 懒取直链。
 * 2026-12-22 本地实测：免登录可验码、列目录（该分享 1 文件
 * NANA Vol_01.pdf 464,284,252 字节）；取直链匿名不行——
 * gettemplatevariable errno=-6、sharedownload errno=2/113，
 * 必须先在浏览器登录百度网盘（BDUSS），未登录明确提示不假装。
 * Cookie/randsk/直链只在内存，日志只记计数/文件名/大小/errno。
 */
import util from '@ohos.util';
import webview from '@ohos.web.webview';
import { CappedProbeResult, HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { logLoginHint, loginHintText } from '../utils/LoginHints';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';
import { CloudConfig } from './CloudConfig';

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
function asString(v: Object | undefined): string {
  if (typeof v === 'string') {
    return v;
  }
  if (typeof v === 'number' && Number.isFinite(v)) {
    return `${v}`;
  }
  return '';
}
function asNumber(v: Object | undefined): number {
  if (typeof v === 'number' && Number.isFinite(v)) {
    return v;
  }
  if (typeof v === 'string') {
    const n: number = parseFloat(v);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}
function bodyText(resp: RawHttpResponse): string {
  try {
    return new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
  } catch (e) {
    return '';
  }
}
function bodyJson(resp: RawHttpResponse): Record<string, Object> | null {
  try {
    return asRecord(JSON.parse(bodyText(resp)) as Object);
  } catch (e) {
    return null;
  }
}
/** 百度 sign 解密（分享页同款 RC4 变体）：sign3 用 sign1 解后 base64 */
function decryptSign(sign3: string, sign1: string): string {
  const p: number[] = [];
  for (let q: number = 0; q < 256; q++) {
    p.push(q);
  }
  let o: number = 0;
  for (let q: number = 0; q < 256; q++) {
    o = (o + p[q] + sign1.charCodeAt(q % sign1.length)) % 256;
    const t: number = p[q];
    p[q] = p[o];
    p[o] = t;
  }
  let j: number = 0;
  o = 0;
  const bytes: number[] = [];
  for (let q: number = 0; q < sign3.length; q++) {
    j = (j + 1) % 256;
    o = (o + p[j]) % 256;
    const t: number = p[j];
    p[j] = p[o];
    p[o] = t;
    bytes.push((sign3.charCodeAt(q) ^ p[(p[j] + p[o]) % 256]) & 0xff);
  }
  return new util.Base64Helper().encodeToStringSync(new Uint8Array(bytes));
}

const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
function host(): string { return CloudConfig.endpoint('baiduHost', 'https://pan.baidu.com'); }
const COMMON_Q: string = 'channel=chunlei&web=1&app_id=250528&clienttype=0';
/** PCS 防盗链反浏览器指纹：桌面 Chrome UA 必 403（真机 r1056 实证），
 *  非浏览器 UA 才放行（官方 SDK 要求 UA 含 pan.baidu.com；BaiduPCS-Go
 *  用 netdisk 客户端 UA；aria2 UA 实测 206）。取到直链后逐档 Range
 *  探活，哪档通就用哪档建任务，不再一档一包试。 */
const PCS_UA_TIERS: string[] = [
  'pan.baidu.com',
  'netdisk;2.2.51.6;netdisk;10.0.63;PC;android-android',
  'aria2/1.37.0'
];
const PCS_UA_LABELS: string[] = ['pan', 'netdisk', 'aria2'];

class SignResult {
  sign: string = '';
  timestamp: string = '';
  errno: number = -1;
}
class LazyResult {
  dlink: string = '';
  errno: number = -1;
  /** 探活通过的 PCS 下载 UA（空=未探/全灭，上层回退第一档） */
  ua: string = '';
  /** 转存到自己网盘的路径（pcs/file 按路径下载回退用） */
  transferredPath: string = '';
}
class QueueItem {
  dir: string = '';
  depth: number = 0;
  prefix: string = '';
}

export class BaiduShare {
  static isShareHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    return h === 'pan.baidu.com' || h.endsWith('.pan.baidu.com');
  }

  private surl: string = '';
  private pwd: string = '';
  private shareId: string = '';
  private shareUk: string = '';
  private randsk: string = '';
  private bdstoken: string = '';
  /** 最近一次懒取直链 errno / 是否真未登录（上层提示口径，113 不报未登录） */
  static lastLazyErrno: number = 0;
  static lastLazyNeedLogin: boolean = false;
  /** 会话 Cookie（name=value 只在内存，含浏览器登录态 BDUSS 若有） */
  private cookies: Map<string, string> = new Map<string, string>();
  lastError: string = '';

  private static sessions: Map<string, BaiduShare> = new Map<string, BaiduShare>();

  static isLazyUrl(url: string): boolean {
    return url.startsWith('baidu://share/');
  }

  private cookieHeader(): string {
    const parts: string[] = [];
    this.cookies.forEach((v: string, k: string) => {
      parts.push(`${k}=${v}`);
    });
    return parts.join('; ');
  }

  private hasCookie(name: string): boolean {
    const v: string | undefined = this.cookies.get(name);
    return v !== undefined && v.length > 0;
  }

  /** 取直链前重读浏览器登录态（普通+无痕两 profile 都读，解析后才登录也能用）；
   *  BDCLND 是本分享验码种下的，不被浏览器旧值覆盖。只记键名存在与否。 */
  private refreshBrowserCookies(): void {
    for (const incognito of [false, true]) {
      try {
        const webCookie: string =
          webview.WebCookieManager.fetchCookieSync(`${host()}/`, incognito) || '';
        for (const part of webCookie.split(';')) {
          const eq: number = part.indexOf('=');
          if (eq > 0) {
            const name: string = part.substring(0, eq).trim();
            if (name === 'BDCLND' && this.hasCookie('BDCLND')) {
              continue;
            }
            this.cookies.set(name, part.substring(eq + 1).trim());
          }
        }
      } catch (e) { /* 该 profile 无登录态继续 */ }
    }
    logInfo(`[baidu] cookie presence BDUSS=${this.hasCookie('BDUSS')} ` +
      `BDUSS_BFESS=${this.hasCookie('BDUSS_BFESS')} ` +
      `STOKEN=${this.hasCookie('STOKEN')} BDCLND=${this.hasCookie('BDCLND')}`);
  }

  private headers(form: boolean = false): Record<string, string> {
    const h: Record<string, string> = {
      'User-Agent': UA,
      'Referer': `${host()}/s/1${this.surl}`
    };
    const cookie: string = this.cookieHeader();
    if (cookie.length > 0) {
      h['Cookie'] = cookie;
    }
    if (form) {
      h['Content-Type'] = 'application/x-www-form-urlencoded';
    }
    return h;
  }

  private absorbCookies(resp: RawHttpResponse): void {
    for (const key of Object.keys(resp.headers)) {
      if (key.toLowerCase() !== 'set-cookie') {
        continue;
      }
      // 多个 Set-Cookie 可能被合并，逐段取 name=value 首段
      const raw: string = resp.headers[key];
      const re: RegExp = /(?:^|,\s*)([A-Za-z0-9_]+)=([^;,]*)/g;
      let m: RegExpExecArray | null = re.exec(raw);
      while (m !== null) {
        if (m[2].length > 0) {
          this.cookies.set(m[1], m[2]);
        }
        m = re.exec(raw);
      }
    }
  }

  private async get(url: string): Promise<RawHttpResponse> {
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      url, 'GET', this.headers(), '', 5);
    this.absorbCookies(resp);
    return resp;
  }

  private async postForm(url: string, body: string): Promise<RawHttpResponse> {
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      url, 'POST', this.headers(true), body, 0);
    this.absorbCookies(resp);
    return resp;
  }

  /** 验提取码 + 读分享页 locals-data 拿 shareid/share_uk */
  private async openShare(): Promise<boolean> {
    this.refreshBrowserCookies();
    await this.get(`${host()}/s/1${this.surl}` +
      (this.pwd.length > 0 ? `?pwd=${encodeURIComponent(this.pwd)}` : ''));
    if (this.pwd.length > 0) {
      const resp: RawHttpResponse = await this.postForm(
        `${host()}/share/verify?surl=${encodeURIComponent(this.surl)}&${COMMON_Q}`,
        `pwd=${encodeURIComponent(this.pwd)}&vcode=&vcode_str=`);
      const data: Record<string, Object> | null = bodyJson(resp);
      const errno: number = data !== null ? asNumber(data['errno']) : -1;
      this.randsk = data !== null ? asString(data['randsk']) : '';
      if (errno !== 0) {
        logWarn(`[r881] baidu verify failed errno=${errno}`);
        this.lastError = '百度网盘提取码不正确或分享已失效，请确认链接后重试';
        return false;
      }
    }
    const page: RawHttpResponse = await this.get(`${host()}/s/1${this.surl}`);
    const html: string = bodyText(page);
    const m: RegExpExecArray | null =
      /id="locals-data"[^>]*>\s*(\{[\s\S]*?\})\s*<\/script>/.exec(html);
    let locals: Record<string, Object> | null = null;
    if (m !== null) {
      try {
        locals = asRecord(JSON.parse(m[1]) as Object);
      } catch (e) {
        locals = null;
      }
    }
    if (locals !== null) {
      this.shareId = asString(locals['shareid']);
      this.shareUk = asString(locals['share_uk']);
      const token: string = asString(locals['bdstoken']);
      if (token.length > 0) {
        this.bdstoken = token;
      }
    }
    if (this.shareId.length === 0 || this.shareUk.length === 0) {
      logWarn('[r881] baidu locals missing shareid/share_uk');
      this.lastError = this.pwd.length === 0 ?
        '该百度分享需要提取码，请把提取码加到链接后重试（如链接后加 ?pwd=提取码）' :
        '百度网盘分享解析失败：链接可能已失效';
      return false;
    }
    return true;
  }

  private async listDir(dir: string, root: boolean):
    Promise<Record<string, Object>[] | null> {
    const q: string = `uk=${encodeURIComponent(this.shareUk)}` +
      `&shareid=${encodeURIComponent(this.shareId)}` +
      (root ? '&root=1' : `&dir=${encodeURIComponent(dir)}`) +
      `&web=1&page=1&num=100&order=time&desc=1&${COMMON_Q}`;
    const resp: RawHttpResponse = await this.get(`${host()}/share/list?${q}`);
    const data: Record<string, Object> | null = bodyJson(resp);
    const errno: number = data !== null ? asNumber(data['errno']) : -1;
    if (data === null || errno !== 0) {
      logWarn(`[r881] baidu list failed HTTP ${resp.code} errno=${errno}`);
      return null;
    }
    const listRaw: Object | undefined = data['list'];
    const list: Object[] = Array.isArray(listRaw) ? listRaw as Object[] : [];
    const out: Record<string, Object>[] = [];
    for (const raw of list) {
      const rec: Record<string, Object> | null = asRecord(raw);
      if (rec !== null) {
        out.push(rec);
      }
    }
    return out;
  }

  static async resolve(shareUrl: string,
    isCancelled: () => boolean = (): boolean => false): Promise<PageMediaResult | null> {
    const m: RegExpExecArray | null = /\/s\/1?([A-Za-z0-9_-]+)/.exec(shareUrl);
    if (m === null) {
      return null;
    }
    const pwdMatch: RegExpExecArray | null = /[?&]pwd=([^&#]+)/.exec(shareUrl);
    const self: BaiduShare = new BaiduShare();
    self.surl = m[1];
    self.pwd = pwdMatch !== null ? decodeURIComponent(pwdMatch[1]) : '';
    try {
      if (!await self.openShare()) {
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        failed.noteText = self.lastError;
        return failed;
      }
      const result: PageMediaResult = new PageMediaResult();
      result.pageUrl = shareUrl;
      const queue: QueueItem[] = [new QueueItem()];
      let requests: number = 0;
      let scanned: number = 0;
      while (!isCancelled() && queue.length > 0 && requests < 60 &&
        scanned < 2000 && result.candidates.length < 200) {
        const current: QueueItem = queue.shift() as QueueItem;
        requests++;
        const list: Record<string, Object>[] | null =
          await self.listDir(current.dir, current.depth === 0);
        if (list === null) {
          return result.candidates.length > 0 ? result : null;
        }
        for (const file of list) {
          scanned++;
          const fsId: string = asString(file['fs_id']);
          const name: string = asString(file['server_filename']);
          if (fsId.length === 0 || name.length === 0) {
            continue;
          }
          if (asNumber(file['isdir']) === 1) {
            if (current.depth < 5) {
              const sub: QueueItem = new QueueItem();
              sub.dir = asString(file['path']);
              sub.depth = current.depth + 1;
              sub.prefix = `${current.prefix}${name}/`;
              if (sub.dir.length > 0) {
                queue.push(sub);
              }
            }
            continue;
          }
          if (result.candidates.length < 200) {
            BaiduShare.pushCandidate(file, self.surl, current.prefix, result);
          }
        }
      }
      if (isCancelled()) {
        logWarn('[r881] baidu resolve cancelled, discard');
        return null;
      }
      BaiduShare.sessions.set(self.surl, self);
      if (result.candidates.length === 0) {
        logWarn(`[r881] baidu no candidates scanned=${scanned}`);
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        failed.noteText = '百度分享里没有可下载文件（可能已失效）';
        return failed;
      }
      result.title = '百度网盘';
      logInfo(`[r881] baidu ok candidates=${result.candidates.length} ` +
        `scanned=${scanned} requests=${requests}`);
      return result;
    } catch (e) {
      logWarn(`[r881] baidu failed: ${(e as Error).message}`);
      return null;
    }
  }

  private static pushCandidate(file: Record<string, Object>, surl: string,
    prefix: string, result: PageMediaResult): void {
    const fsId: string = asString(file['fs_id']);
    const name: string = asString(file['server_filename']);
    const size: number = asNumber(file['size']);
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = `baidu://share/${surl}/${fsId}`;
    candidate.fileName = name;
    candidate.title = name;
    candidate.format = ext;
    candidate.estimatedBytes = size;
    candidate.sizeExact = size > 0;
    candidate.mainVideo = ['mp4', 'mkv', 'mov', 'webm', 'avi', 'flv', 'ts', 'm4v']
      .includes(ext);
    candidate.isAudio = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus']
      .includes(ext);
    candidate.kind = candidate.mainVideo ? 'video' :
      (candidate.isAudio ? 'audio' : '');
    const option: QualityOption = new QualityOption();
    option.key = `${result.candidates.length}`;
    option.groupKey = `baidu:${fsId}`;
    option.estimatedBytes = size;
    option.label = prefix + name;
    option.subLabel = `${ext.length > 0 ? ext.toUpperCase() + ' · ' : ''}` +
      `${size > 0 ? formatSize(size) : '大小待下载时确认'}`;
    result.candidates.push(candidate);
    result.options.push(option);
  }

  /** PCS 下载 Cookie：BDUSS+BDUSS_BFESS+STOKEN 三件（filemetas dlink
   *  缺 BFESS 会 403 error_code=31045）；无 BDUSS 才回退整罐。 */
  private pcsCookieHeader(): string {
    const parts: string[] = [];
    for (const name of ['BDUSS', 'BDUSS_BFESS', 'STOKEN']) {
      const v: string | undefined = this.cookies.get(name);
      if (v !== undefined && v.length > 0) {
        parts.push(`${name}=${v}`);
      }
    }
    return parts.length > 0 && this.hasCookie('BDUSS') ?
      parts.join('; ') : this.cookieHeader();
  }

  private pcsHeaders(ua: string): Record<string, string> {
    const h: Record<string, string> = {
      'User-Agent': ua,
      'Referer': `${host()}/`
    };
    const cookie: string = this.pcsCookieHeader();
    if (cookie.length > 0) {
      h['Cookie'] = cookie;
    }
    return h;
  }

  /** 单档 UA 探活：Range 0-511 封顶收正文判读，不再用 fetchRange 0-0
   *  严格校验——filemetas dlink 回 206 头却塞 77 字节 JSON 错误体时，
   *  旧探活只报 SHORT_READ（期望 1 已收 77），分不清错误体与真短读，
   *  还要再补发一请求读 error_code。现在一发看全：正文是 JSON 错误体
   *  （error_code 非 0）直接判死并记码（31045=Cookie、31362=签名）；
   *  206 验 Content-Range 起点/总大小/Content-Length 与区间一致；
   *  200 无视 Range 但正文非错误体算通（UA 已放行，下载走单流）。
   *  不记直链签名/Cookie 值。 */
  private async probeOnePcsUa(url: string, tier: number,
    knownBytes: number): Promise<boolean> {
    const ua: string = PCS_UA_TIERS[tier];
    const label: string = PCS_UA_LABELS[tier];
    try {
      const headers: Record<string, string> = this.pcsHeaders(ua);
      headers['Range'] = 'bytes=0-511';
      const resp: CappedProbeResult =
        await HttpClient.fetchCapped(url, headers, 512);
      const lower: Record<string, string> = {};
      for (const key of Object.keys(resp.headers)) {
        lower[key.toLowerCase()] = resp.headers[key];
      }
      const contentLength: number = parseInt(lower['content-length'] ?? '', 10);
      const text: string = bodyText({ code: resp.code, headers: resp.headers, body: resp.body });
      let errorCode: string = '';
      const trimmed: string = text.trim();
      if (trimmed.startsWith('{')) {
        const data: Record<string, Object> | null =
          bodyJson({ code: resp.code, headers: resp.headers, body: resp.body });
        if (data !== null) {
          errorCode = asString(data['error_code']);
          // errno 只在非 2xx 时认，避免真 JSON 文件顶层带 errno 被误杀
          if (errorCode.length === 0 && resp.code !== 200 && resp.code !== 206) {
            const errno: number = asNumber(data['errno']);
            if (errno !== 0) {
              errorCode = `${errno}`;
            }
          }
        }
      }
      if (errorCode.length > 0 && errorCode !== '0') {
        logWarn(`[baidu] pcs probe fail ua=${label} HTTP ${resp.code} ` +
          `error_code=${errorCode} bodyBytes=${resp.body.byteLength}`);
        return false;
      }
      if (resp.code === 206) {
        const range: string = lower['content-range'] ?? '';
        const m: RegExpExecArray | null =
          /bytes\s+(\d+)-(\d+)\/(\d+|\*)/i.exec(range);
        if (m === null) {
          logWarn(`[baidu] pcs probe fail ua=${label} 206无Content-Range`);
          return false;
        }
        const rangeStart: number = parseInt(m[1], 10);
        const rangeEnd: number = parseInt(m[2], 10);
        const rangeTotal: number = m[3] !== '*' ? parseInt(m[3], 10) : -1;
        if (rangeStart !== 0 || rangeEnd < 0 || rangeEnd > 511) {
          logWarn(`[baidu] pcs probe fail ua=${label} ` +
            `区间不符 ${rangeStart}-${rangeEnd}`);
          return false;
        }
        if (knownBytes > 0 && rangeTotal > 0 && rangeTotal !== knownBytes) {
          logWarn(`[baidu] pcs probe fail ua=${label} ` +
            `总大小不符 ${rangeTotal}!=${knownBytes}`);
          return false;
        }
        // 头说给 rangeEnd+1 字节、正文却对不上 = 错误体冒充 206
        if (!isNaN(contentLength) && contentLength !== rangeEnd + 1) {
          logWarn(`[baidu] pcs probe fail ua=${label} ` +
            `Content-Length=${contentLength} 区间=${rangeEnd + 1} 错误体`);
          return false;
        }
        if (!resp.truncated && resp.body.byteLength < rangeEnd + 1) {
          logWarn(`[baidu] pcs probe fail ua=${label} ` +
            `正文短读 ${resp.body.byteLength}/${rangeEnd + 1}`);
          return false;
        }
        // 不按 Content-Type JSON 判死：真 JSON 文件也是这个类型，
        // 错误体已由 error_code/长度/总大小三道拦下。
        logInfo(`[baidu] pcs probe ok ua=${label}`);
        return true;
      }
      if (resp.code === 200) {
        // 小正文且大小与已知文件对不上 = 错误页，不是文件本体
        if (knownBytes > 512 && !isNaN(contentLength) &&
          contentLength >= 0 && contentLength <= 512) {
          logWarn(`[baidu] pcs probe fail ua=${label} ` +
            `200小正文 ${contentLength}B 错误体`);
          return false;
        }
        logInfo(`[baidu] pcs probe ok(200无Range) ua=${label}`);
        return true;
      }
      logWarn(`[baidu] pcs probe fail ua=${label} HTTP ${resp.code}` +
        `${errorCode.length > 0 ? ` error_code=${errorCode}` : ''}`);
      return false;
    } catch (e) {
      const msg: string = (e as Error).message ?? '';
      logWarn(`[baidu] pcs probe fail ua=${label} ${msg.substring(0, 60)}`);
      return false;
    }
  }

  /** 三档 UA 并行探活（旧串行逐档+403 补读，最坏 3 轮 RTT 还误报
   *  SHORT_READ）：三档同时发、各自封顶 512 字节，按档位优先序取
   *  第一个通过的（pan>netdisk>aria2 口径不变）。返回 UA，全灭空。 */
  private async probePcsUa(url: string, knownBytes: number = 0): Promise<string> {
    const startedAt: number = Date.now();
    const jobs: Promise<boolean>[] = [];
    for (let i: number = 0; i < PCS_UA_TIERS.length; i++) {
      jobs.push(this.probeOnePcsUa(url, i, knownBytes));
    }
    const results: boolean[] = await Promise.all(jobs);
    for (let i: number = 0; i < results.length; i++) {
      if (results[i]) {
        logInfo(`[baidu] pcs probe parallel ok ua=${PCS_UA_LABELS[i]} ` +
          `costMs=${Date.now() - startedAt}`);
        return PCS_UA_TIERS[i];
      }
    }
    logWarn(`[baidu] pcs probe parallel all failed ` +
      `costMs=${Date.now() - startedAt}`);
    return '';
  }

  /** 经典 PCS 端点按转存路径下载（绕开 filemetas dlink 签名问题） */
  private pcsPathUrl(path: string): string {
    return 'https://d.pcs.baidu.com/rest/2.0/pcs/file?method=download' +
      `&app_id=250528&path=${encodeURIComponent(path)}`;
  }

  /** 新版 sign：share/tplconfig 直给 sign/timestamp（须剥登录态防 passport 死循环）；
   *  失败回退旧 gettemplatevariable + RC4 解密。 */
  private async fetchSign(): Promise<SignResult> {
    const out: SignResult = new SignResult();
    const savedBduss: string | undefined = this.cookies.get('BDUSS');
    const savedStoken: string | undefined = this.cookies.get('STOKEN');
    try {
      this.cookies.delete('BDUSS');
      this.cookies.delete('STOKEN');
      const resp: RawHttpResponse = await this.get(
        `${host()}/share/tplconfig?fields=${encodeURIComponent('sign,timestamp')}&${COMMON_Q}`);
      const data: Record<string, Object> | null = bodyJson(resp);
      const result: Record<string, Object> | null =
        data !== null ? asRecord(data['result']) : null;
      const src: Record<string, Object> | null = result !== null ? result : data;
      if (src !== null) {
        out.sign = asString(src['sign']);
        out.timestamp = asString(src['timestamp']);
        out.errno = data !== null ? asNumber(data['errno']) : -1;
      }
      if (out.sign.length > 0 && out.timestamp.length > 0) {
        return out;
      }
    } catch (e) { /* 落旧路线 */ } finally {
      if (savedBduss !== undefined) { this.cookies.set('BDUSS', savedBduss); }
      if (savedStoken !== undefined) { this.cookies.set('STOKEN', savedStoken); }
    }
    const fields: string = encodeURIComponent('["sign1","sign3","timestamp","bdstoken"]');
    const tpl: RawHttpResponse = await this.get(
      `${host()}/api/gettemplatevariable?fields=${fields}&bdstoken=${encodeURIComponent(this.bdstoken)}&${COMMON_Q}`);
    const tplData: Record<string, Object> | null = bodyJson(tpl);
    const tplResult: Record<string, Object> | null =
      tplData !== null ? asRecord(tplData['result']) : null;
    out.errno = tplData !== null ? asNumber(tplData['errno']) : -1;
    const sign1: string = tplResult !== null ? asString(tplResult['sign1']) : '';
    const sign3: string = tplResult !== null ? asString(tplResult['sign3']) : '';
    out.timestamp = tplResult !== null ? asString(tplResult['timestamp']) : '';
    const token: string = tplResult !== null ? asString(tplResult['bdstoken']) : '';
    if (token.length > 0) { this.bdstoken = token; }
    out.sign = (sign1.length > 0 && sign3.length > 0) ? decryptSign(sign3, sign1) : '';
    return out;
  }

  private async trySharedownload(fsId: string, decodeSekey: boolean): Promise<LazyResult> {
    const out: LazyResult = new LazyResult();
    const sign: SignResult = await this.fetchSign();
    if (sign.sign.length === 0) {
      out.errno = sign.errno;
      return out;
    }
    const rawSekey: string = this.cookies.get('BDCLND') ?? this.randsk;
    let sekey: string = rawSekey;
    if (decodeSekey) {
      try { sekey = decodeURIComponent(rawSekey); } catch (e) { sekey = rawSekey; }
    }
    const extra: string = JSON.stringify({ sekey: sekey });
    const body: string = 'encrypt=0&product=share' +
      `&uk=${encodeURIComponent(this.shareUk)}` +
      `&primaryid=${encodeURIComponent(this.shareId)}` +
      `&fid_list=${encodeURIComponent(`[${fsId}]`)}` +
      `&extra=${encodeURIComponent(extra)}`;
    const resp: RawHttpResponse = await this.postForm(
      `${host()}/api/sharedownload?sign=${encodeURIComponent(sign.sign)}` +
      `&timestamp=${encodeURIComponent(sign.timestamp)}` +
      `&bdstoken=${encodeURIComponent(this.bdstoken)}&${COMMON_Q}`, body);
    const data: Record<string, Object> | null = bodyJson(resp);
    out.errno = data !== null ? asNumber(data['errno']) : -1;
    const listRaw: Object | undefined = data !== null ? data['list'] : undefined;
    const list: Object[] = Array.isArray(listRaw) ? listRaw as Object[] : [];
    const first: Record<string, Object> | null =
      list.length > 0 ? asRecord(list[0]) : null;
    out.dlink = first !== null ? asString(first['dlink']) : '';
    return out;
  }

  /** 113/118 后刷新会话：重读登录态、重验提取码（种新 BDCLND/randsk）、重读分享页 */
  private async refreshShareSession(): Promise<void> {
    this.refreshBrowserCookies();
    if (this.pwd.length > 0) {
      const resp: RawHttpResponse = await this.postForm(
        `${host()}/share/verify?surl=${encodeURIComponent(this.surl)}&${COMMON_Q}`,
        `pwd=${encodeURIComponent(this.pwd)}&vcode=&vcode_str=`);
      const data: Record<string, Object> | null = bodyJson(resp);
      const randsk: string = data !== null ? asString(data['randsk']) : '';
      if (randsk.length > 0) { this.randsk = randsk; }
    }
    const page: RawHttpResponse = await this.get(`${host()}/s/1${this.surl}`);
    const m: RegExpExecArray | null =
      /id="locals-data"[^>]*>\s*(\{[\s\S]*?\})\s*<\/script>/.exec(bodyText(page));
    if (m !== null) {
      try {
        const locals: Record<string, Object> | null =
          asRecord(JSON.parse(m[1]) as Object);
        if (locals !== null) {
          const sid: string = asString(locals['shareid']);
          const uk: string = asString(locals['share_uk']);
          const token: string = asString(locals['bdstoken']);
          if (sid.length > 0) { this.shareId = sid; }
          if (uk.length > 0) { this.shareUk = uk; }
          if (token.length > 0) { this.bdstoken = token; }
        }
      } catch (e) { /* 保留旧值 */ }
    }
    this.refreshBrowserCookies();
  }

  /** 转存回退：转存进自己网盘根目录 → filemetas 取服务端签好的 dlink。
   *  转存副本留在自己网盘（不删，删了直链可能失效）。 */
  private async transferFallback(fsId: string, fileName: string): Promise<LazyResult> {
    const out: LazyResult = new LazyResult();
    if (this.bdstoken.length === 0) {
      await this.fetchSign();
    }
    let sekey: string = this.randsk.length > 0 ? this.randsk :
      (this.cookies.get('BDCLND') ?? '');
    try { sekey = decodeURIComponent(sekey); } catch (e) { /* 原值 */ }
    const logid: string = new util.Base64Helper().encodeToStringSync(
      new util.TextEncoder().encodeInto(`${Date.now()}:FG=1`));
    const resp: RawHttpResponse = await this.postForm(
      `${host()}/share/transfer?shareid=${encodeURIComponent(this.shareId)}` +
      `&from=${encodeURIComponent(this.shareUk)}&sekey=${encodeURIComponent(sekey)}` +
      `&ondup=newcopy&async=1&bdstoken=${encodeURIComponent(this.bdstoken)}` +
      `&logid=${encodeURIComponent(logid)}&${COMMON_Q}`,
      `fsidlist=${encodeURIComponent(`[${fsId}]`)}&path=${encodeURIComponent('/')}`);
    const data: Record<string, Object> | null = bodyJson(resp);
    out.errno = data !== null ? asNumber(data['errno']) : -1;
    logInfo(`[baidu] transfer errno=${out.errno} name=${fileName}`);
    if (out.errno !== 0 && out.errno !== 12) {
      return out;
    }
    out.transferredPath = `/${fileName}`;
    const taskId: string = data !== null ? asString(data['task_id']) : '';
    // 转存等待优化：旧口径先 taskquery 轮询 5×(睡1秒+查询) 才 filemetas，
    // status 口径对不上时白等约 7 秒（真机 17:01:04→17:01:11 实证）。
    // 秒传文件转存完 filemetas 立即可取：先直接取，取不到再 250ms 间隔
    // 交替 taskquery/filemetas，上限约 6 秒，status 成功立即再取。
    const metaDlink = async (path: string): Promise<string> => {
      const target: string = encodeURIComponent(JSON.stringify([path]));
      const meta: RawHttpResponse = await this.get(
        `${host()}/api/filemetas?target=${target}&dlink=1&${COMMON_Q}`);
      const md: Record<string, Object> | null = bodyJson(meta);
      out.errno = md !== null ? asNumber(md['errno']) : -1;
      const infoRaw: Object | undefined = md !== null ? md['info'] : undefined;
      const info: Object[] = Array.isArray(infoRaw) ? infoRaw as Object[] : [];
      const first: Record<string, Object> | null =
        info.length > 0 ? asRecord(info[0]) : null;
      return first !== null ? asString(first['dlink']) : '';
    };
    const transferStartedAt: number = Date.now();
    out.dlink = await metaDlink(`/${fileName}`);
    let lastStatus: string = '';
    let waitRounds: number = 0;
    while (!out.dlink.startsWith('https://') && waitRounds < 10 &&
      Date.now() - transferStartedAt < 6000) {
      waitRounds++;
      await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 250); });
      if (taskId.length > 0) {
        const q: RawHttpResponse = await this.get(
          `${host()}/share/taskquery?taskid=${encodeURIComponent(taskId)}&${COMMON_Q}`);
        const qd: Record<string, Object> | null = bodyJson(q);
        lastStatus = qd !== null ? asString(qd['status']) : '';
        if (lastStatus === 'failed' || lastStatus === 'fail' ||
          lastStatus === 'error') {
          break;
        }
      }
      out.dlink = await metaDlink(`/${fileName}`);
      if (lastStatus === 'success' || lastStatus === '2') {
        break;
      }
    }
    logInfo(`[baidu] transfer wait costMs=${Date.now() - transferStartedAt} ` +
      `status=${lastStatus.length > 0 ? lastStatus : 'immediate'}`);
    if (!out.dlink.startsWith('https://')) {
      // ondup=newcopy 重名会改名：列根目录找同名前缀最新文件再取 dlink
      const dot: number = fileName.lastIndexOf('.');
      const base: string = dot > 0 ? fileName.substring(0, dot) : fileName;
      const listResp: RawHttpResponse = await this.get(
        `${host()}/api/list?dir=${encodeURIComponent('/')}&order=time&desc=1&page=1&num=100&${COMMON_Q}`);
      const ld: Record<string, Object> | null = bodyJson(listResp);
      const lRaw: Object | undefined = ld !== null ? ld['list'] : undefined;
      const lList: Object[] = Array.isArray(lRaw) ? lRaw as Object[] : [];
      for (const raw of lList) {
        const rec: Record<string, Object> | null = asRecord(raw);
        const name: string = rec !== null ? asString(rec['server_filename']) : '';
        const path: string = rec !== null ? asString(rec['path']) : '';
        if (path.length > 0 && name.startsWith(base)) {
          out.transferredPath = path;
          out.dlink = await metaDlink(path);
          if (out.dlink.startsWith('https://')) { break; }
        }
      }
    }
    logInfo(`[baidu] filemetas errno=${out.errno} hasLink=${out.dlink.length > 0}`);
    return out;
  }

  /**
   * 勾选后懒取直链：tplconfig 新 sign + sekey 原值 → 113 直接转存
   * （刷新重试实证无效）、118/2 刷新会话重试（sekey 解码形态）→
   * 仍失败转存自己网盘 filemetas 兜底。
   * 真未登录（errno=-6 或无 BDUSS）才报登录提示，113 是签名过期不误报。
   */
  static async fetchDirectLink(candidate: PageMediaCandidate): Promise<boolean> {
    BaiduShare.lastLazyErrno = 0;
    BaiduShare.lastLazyNeedLogin = false;
    const m: RegExpExecArray | null =
      /^baidu:\/\/share\/([A-Za-z0-9_-]+)\/(\d+)$/.exec(candidate.url);
    if (m === null) {
      return candidate.url.startsWith('https://');
    }
    const surl: string = m[1];
    const fsId: string = m[2];
    let self: BaiduShare | undefined = BaiduShare.sessions.get(surl);
    if (self === undefined || self.shareId.length === 0) {
      const rebuilt: PageMediaResult | null =
        await BaiduShare.resolve(`${host()}/s/1${surl}`);
      self = BaiduShare.sessions.get(surl);
      if (rebuilt === null || self === undefined) {
        logWarn(`[r881] baidu lazy session rebuild failed name=${candidate.fileName}`);
        return false;
      }
    }
    self.refreshBrowserCookies();
    let result: LazyResult = await self.trySharedownload(fsId, false);
    // 113 是签名路线整体失效（真机两轮刷新重试仍 113），不再白等
    // refreshShareSession+二次 sharedownload，直接落转存；118/2 保留刷新重试。
    if (!result.dlink.startsWith('https://') && result.errno === 113) {
      logWarn('[baidu] sharedownload errno=113, skip refresh, direct transfer');
    }
    if (!result.dlink.startsWith('https://') &&
      (result.errno === 118 || result.errno === 2)) {
      logWarn(`[baidu] sharedownload errno=${result.errno}, refresh session retry`);
      await self.refreshShareSession();
      result = await self.trySharedownload(fsId, true);
    }
    let transferred: LazyResult | null = null;
    if (!result.dlink.startsWith('https://') && result.errno !== -6 &&
      self.hasCookie('BDUSS')) {
      logWarn(`[baidu] sharedownload errno=${result.errno}, transfer fallback`);
      transferred = await self.transferFallback(fsId, candidate.fileName);
      if (transferred.dlink.startsWith('https://')) {
        result = transferred;
      } else if (transferred.errno !== 0) {
        result.errno = transferred.errno;
      }
    }
    // 直链到手先三档 UA 探活：浏览器 UA 必 403，哪档通哪档建任务。
    // 全灭且还没转存过 → 转存拿路径；有转存路径 → pcs/file 按路径
    // 下载再探一轮；仍全灭保留原直链+第一档 UA 建任务（最后手段，
    // 下载侧 403 自愈保留身份头重试，不假装已通）。
    if (result.dlink.startsWith('https://')) {
      result.ua = await self.probePcsUa(result.dlink, candidate.estimatedBytes);
    }
    if (result.ua.length === 0 && result.errno !== -6 && self.hasCookie('BDUSS')) {
      if (transferred === null) {
        logWarn('[baidu] pcs probe all failed, transfer for pcs path');
        transferred = await self.transferFallback(fsId, candidate.fileName);
      }
      if (transferred.transferredPath.length > 0) {
        const pcsUrl: string = self.pcsPathUrl(transferred.transferredPath);
        const pcsUa: string = await self.probePcsUa(pcsUrl, candidate.estimatedBytes);
        if (pcsUa.length > 0 || !result.dlink.startsWith('https://')) {
          result.dlink = pcsUrl;
          result.ua = pcsUa;
          result.errno = 0;
          logInfo(`[baidu] pcs path fallback ua=` +
            `${pcsUa.length > 0 ? 'probed' : 'unprobed'}`);
        }
      }
    }
    BaiduShare.lastLazyErrno = result.errno;
    if (!result.dlink.startsWith('https://')) {
      BaiduShare.lastLazyNeedLogin =
        result.errno === -6 || !self.hasCookie('BDUSS');
      logWarn(`[r881] baidu lazy no link errno=${result.errno} ` +
        `needLogin=${BaiduShare.lastLazyNeedLogin} name=${candidate.fileName}`);
      if (BaiduShare.lastLazyNeedLogin) {
        logLoginHint(loginHintText('baidu'));
      }
      return false;
    }
    candidate.url = result.dlink;
    candidate.referer = `${host()}/`;
    // PCS Cookie 三件 BDUSS+BDUSS_BFESS+STOKEN（缺 BFESS 403/31045）；
    // 整罐透传扩大凭据落库面，无 BDUSS 时才回退整罐。
    candidate.cookies = self.pcsCookieHeader();
    // 下载 UA 用探活通过的那档非浏览器 UA（浏览器 UA 必 403）；
    // 全灭回退第一档 pan.baidu.com。HttpClient pcs 内置规则同口径
    // 兜底存量任务重试（存量桌面 UA 会被规则换掉）。
    candidate.headersJson = JSON.stringify({
      'User-Agent': result.ua.length > 0 ? result.ua : PCS_UA_TIERS[0]
    });
    logInfo(`[r881] baidu lazy ok name=${candidate.fileName} size=${candidate.estimatedBytes}`);
    return true;
  }
}
