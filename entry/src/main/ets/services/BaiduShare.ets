/**
 * 百度网盘分享链接解析（r881 新增）。
 * 通用嗅探在提取码页加载失败、0 候选；本适配器走分享页同款接口：
 * share/verify 验提取码 → 分享页 locals-data（缺失时正则抠、
 * 再 share/init 兜底）取 shareid/share_uk →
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
/** locatedownload 客户端通道 UA（安卓客户端口径，自己拼的通用串，
 *  不用任何第三方抓包的设备标识/签名常量）。 */
const LOCATE_UA: string = 'netdisk;12.24.6;netdisk;android-android';
/** 候选竞速探活封顶字节：32KB 在约 50KB/s 限速下约 0.65 秒，
 *  够测出通道间速度差，又不至于探活本身吃掉太多流量/时间。 */
const CHANNEL_PROBE_BYTES: number = 32768;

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
class ProbeOutcome {
  ok: boolean = false;
  bytes: number = 0;
  costMs: number = 0;
  kbps: number = 0;
}
/** 转存后一条取链候选（filemetas / locate / pcs-path）竞速结果 */
class ChannelCandidate {
  channel: string = '';
  url: string = '';
  ua: string = '';
  ok: boolean = false;
  kbps: number = 0;
  costMs: number = 0;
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
  /** 最近一次懒取直链可读错误（提取码错/风控/失效分开报，上层 toast 用） */
  static lastLazyError: string = '';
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
      // BDCLND 可能被合并 Set-Cookie 解析吞掉/写坏，用 randsk 显式种回；
      // list 再带 sekey 双保险（缺两者百度回 -9/9013）
      if (this.randsk.length > 0) {
        this.cookies.set('BDCLND', this.randsk);
      }
      if (errno !== 0) {
        logWarn(`[r881] baidu verify failed errno=${errno}`);
        this.lastError = '百度网盘提取码不正确，请确认提取码后重试';
        return false;
      }
    }
    const page: RawHttpResponse = await this.get(`${host()}/s/1${this.surl}`);
    this.extractShareIds(bodyText(page));
    if (this.shareId.length === 0 || this.shareUk.length === 0) {
      // 风控/验证页不带 locals-data（r1072 真机必现）：与云端
      // worker.js 同口径，share/init 页仍含 shareid/share_uk
      logWarn('[r881] baidu locals missing, try share/init');
      const init: RawHttpResponse = await this.get(
        `${host()}/share/init?surl=${encodeURIComponent(this.surl)}`);
      this.extractShareIds(bodyText(init));
    }
    if (this.shareId.length === 0 || this.shareUk.length === 0) {
      logWarn('[r881] baidu locals+init missing shareid/share_uk');
      // 提取码已验过（verify errno=0）却拿不到分享标识，是风控拦截
      // 或链接失效，与提取码错分开报，不混报
      this.lastError = this.pwd.length === 0 ?
        '该百度分享需要提取码，请把提取码加到链接后重试（如链接后加 ?pwd=提取码）' :
        '百度网盘暂时拦截了本地解析（风控）或链接已失效，请稍后重试';
      return false;
    }
    return true;
  }

  /** 从分享页/init 页 HTML 抠 shareid/share_uk/bdstoken：
   *  先 locals-data JSON，缺字段再正则抠（与云端 worker.js 同口径）。
   *  只填空缺，不覆盖已有值。 */
  private extractShareIds(html: string): void {
    const m: RegExpExecArray | null =
      /id="locals-data"[^>]*>\s*(\{[\s\S]*?\})\s*<\/script>/.exec(html);
    if (m !== null) {
      try {
        const locals: Record<string, Object> | null =
          asRecord(JSON.parse(m[1]) as Object);
        if (locals !== null) {
          if (this.shareId.length === 0) {
            this.shareId = asString(locals['shareid']);
          }
          if (this.shareUk.length === 0) {
            this.shareUk = asString(locals['share_uk']);
          }
          const token: string = asString(locals['bdstoken']);
          if (token.length > 0) {
            this.bdstoken = token;
          }
        }
      } catch (e) { /* 落正则抠 */ }
    }
    if (this.shareId.length === 0) {
      const sm: RegExpExecArray | null =
        /shareid"?\s*[:=]\s*"?([0-9]+)/.exec(html);
      if (sm !== null) {
        this.shareId = sm[1];
      }
    }
    if (this.shareUk.length === 0) {
      const um: RegExpExecArray | null =
        /share_uk"?\s*[:=]\s*"?([0-9]+)/.exec(html);
      if (um !== null) {
        this.shareUk = um[1];
      }
    }
  }

  private async listDir(dir: string, root: boolean):
    Promise<Record<string, Object>[] | null> {
    const q: string = `uk=${encodeURIComponent(this.shareUk)}` +
      `&shareid=${encodeURIComponent(this.shareId)}` +
      (root ? '&root=1' : `&dir=${encodeURIComponent(dir)}`) +
      `&web=1&page=1&num=100&order=time&desc=1&${COMMON_Q}` +
      (this.randsk.length > 0 ? `&sekey=${encodeURIComponent(this.randsk)}` : '');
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
      // openShare 一成功就登记 session：本地车道列目录被风控
      // （9013）时服务器候选胜出，勾选下载仍能用这份
      // shareid/uk/randsk/pwd 取直链，不必从零重建
      BaiduShare.sessions.set(self.surl, self);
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
            BaiduShare.pushCandidate(file, self.surl, self.pwd,
              current.prefix, result);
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
    pwd: string, prefix: string, result: PageMediaResult): void {
    const fsId: string = asString(file['fs_id']);
    const name: string = asString(file['server_filename']);
    const size: number = asNumber(file['size']);
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    // 懒链接带用户自己提供的提取码：服务器竞速胜出/杀进程后
    // session 不在时，勾选下载靠它重建会话（verify+init）。
    // 候选只在内存，建任务前 url 已换成直链，提取码不落任务库；
    // randsk/sekey 是凭据，绝不进候选/不经服务器下发。
    candidate.url = `baidu://share/${surl}/${fsId}` +
      (pwd.length > 0 ? `?pwd=${encodeURIComponent(pwd)}` : '');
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
  private async probeUrl(url: string, ua: string, logTag: string,
    knownBytes: number, capBytes: number): Promise<ProbeOutcome> {
    const out: ProbeOutcome = new ProbeOutcome();
    const startedAt: number = Date.now();
    try {
      const headers: Record<string, string> = this.pcsHeaders(ua);
      headers['Range'] = `bytes=0-${capBytes - 1}`;
      const resp: CappedProbeResult =
        await HttpClient.fetchCapped(url, headers, capBytes);
      out.bytes = resp.body.byteLength;
      out.costMs = Math.max(1, Date.now() - startedAt);
      out.kbps = Math.round(out.bytes * 1000 / out.costMs / 1024);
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
        logWarn(`[baidu] probe fail ${logTag} HTTP ${resp.code} ` +
          `error_code=${errorCode} bodyBytes=${resp.body.byteLength} ` +
          `costMs=${out.costMs}`);
        return out;
      }
      if (resp.code === 206) {
        const range: string = lower['content-range'] ?? '';
        const m: RegExpExecArray | null =
          /bytes\s+(\d+)-(\d+)\/(\d+|\*)/i.exec(range);
        if (m === null) {
          logWarn(`[baidu] probe fail ${logTag} 206无Content-Range`);
          return out;
        }
        const rangeStart: number = parseInt(m[1], 10);
        const rangeEnd: number = parseInt(m[2], 10);
        const rangeTotal: number = m[3] !== '*' ? parseInt(m[3], 10) : -1;
        if (rangeStart !== 0 || rangeEnd < 0 || rangeEnd > capBytes - 1) {
          logWarn(`[baidu] probe fail ${logTag} ` +
            `区间不符 ${rangeStart}-${rangeEnd}`);
          return out;
        }
        if (knownBytes > 0 && rangeTotal > 0 && rangeTotal !== knownBytes) {
          logWarn(`[baidu] probe fail ${logTag} ` +
            `总大小不符 ${rangeTotal}!=${knownBytes}`);
          return out;
        }
        // 头说给 rangeEnd+1 字节、正文却对不上 = 错误体冒充 206
        if (!isNaN(contentLength) && contentLength !== rangeEnd + 1) {
          logWarn(`[baidu] probe fail ${logTag} ` +
            `Content-Length=${contentLength} 区间=${rangeEnd + 1} 错误体`);
          return out;
        }
        if (!resp.truncated && resp.body.byteLength < rangeEnd + 1) {
          logWarn(`[baidu] probe fail ${logTag} ` +
            `正文短读 ${resp.body.byteLength}/${rangeEnd + 1}`);
          return out;
        }
        // 不按 Content-Type JSON 判死：真 JSON 文件也是这个类型，
        // 错误体已由 error_code/长度/总大小三道拦下。
        out.ok = true;
        logInfo(`[baidu] probe ok ${logTag} bytes=${out.bytes} ` +
          `costMs=${out.costMs} kbps=${out.kbps}`);
        return out;
      }
      if (resp.code === 200) {
        // 小正文且大小与已知文件对不上 = 错误页，不是文件本体
        if (knownBytes > 512 && !isNaN(contentLength) &&
          contentLength >= 0 && contentLength <= 512) {
          logWarn(`[baidu] probe fail ${logTag} ` +
            `200小正文 ${contentLength}B 错误体`);
          return out;
        }
        out.ok = true;
        logInfo(`[baidu] probe ok(200无Range) ${logTag} bytes=${out.bytes} ` +
          `costMs=${out.costMs} kbps=${out.kbps}`);
        return out;
      }
      logWarn(`[baidu] probe fail ${logTag} HTTP ${resp.code}` +
        `${errorCode.length > 0 ? ` error_code=${errorCode}` : ''} ` +
        `costMs=${out.costMs}`);
      return out;
    } catch (e) {
      out.costMs = Math.max(1, Date.now() - startedAt);
      const msg: string = (e as Error).message ?? '';
      logWarn(`[baidu] probe fail ${logTag} ${msg.substring(0, 60)} ` +
        `costMs=${out.costMs}`);
      return out;
    }
  }

  /** 三档 UA 并行探活（旧串行逐档+403 补读，最坏 3 轮 RTT 还误报
   *  SHORT_READ）：三档同时发、各自封顶 512 字节，按档位优先序取
   *  第一个通过的（pan>netdisk>aria2 口径不变）。返回 UA，全灭空。 */
  private async probePcsUa(url: string, knownBytes: number = 0): Promise<string> {
    const startedAt: number = Date.now();
    const jobs: Promise<ProbeOutcome>[] = [];
    for (let i: number = 0; i < PCS_UA_TIERS.length; i++) {
      jobs.push(this.probeUrl(url, PCS_UA_TIERS[i],
        `ua=${PCS_UA_LABELS[i]}`, knownBytes, 512));
    }
    const results: ProbeOutcome[] = await Promise.all(jobs);
    for (let i: number = 0; i < results.length; i++) {
      if (results[i].ok) {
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

  /** locatedownload 设备标识：本机随机生成、进程内稳定，不用任何
   *  第三方抓包的固定 deviceid/psign/rand（AGPL 参考只借接口口径）。 */
  private static locateDeviceId: string = '';
  private static deviceId(): string {
    if (BaiduShare.locateDeviceId.length === 0) {
      BaiduShare.locateDeviceId =
        util.generateRandomUUID(true).split('-').join('');
    }
    return BaiduShare.locateDeviceId;
  }

  /** locatedownload 客户端通道取链：转存后按路径 POST pcs/file
   *  method=locatedownload（clienttype=17、vip=0、客户端 UA），
   *  响应 urls[] 只挑 encrypt=0 明文 https（加密通道需 AES 解密，
   *  不接）。最小参数集：不带 psign/rand 等无法生成的签名参数，
   *  待真机验证百度是否接受；失败只让本候选出局，不影响其他候选。
   *  日志只记 errno/候选数，不记直链 query/Cookie。 */
  private async locateDownload(path: string): Promise<string> {
    try {
      const devuid: string = BaiduShare.deviceId();
      const url: string = 'https://d.pcs.baidu.com/rest/2.0/pcs/file' +
        '?method=locatedownload&app_id=250528&clienttype=17&vip=0' +
        `&path=${encodeURIComponent(path)}` +
        `&time=${Math.floor(Date.now() / 1000)}` +
        `&devuid=${devuid}&cuid=${devuid}`;
      const headers: Record<string, string> = {
        'User-Agent': LOCATE_UA,
        'Referer': `${host()}/`,
        'Content-Type': 'application/x-www-form-urlencoded'
      };
      const cookie: string = this.pcsCookieHeader();
      if (cookie.length > 0) {
        headers['Cookie'] = cookie;
      }
      const resp: RawHttpResponse =
        await HttpClient.fetchRaw(url, 'POST', headers, '0', 0);
      const data: Record<string, Object> | null = bodyJson(resp);
      const errno: number = data !== null ? asNumber(data['errno']) : -1;
      const urlsRaw: Object | undefined = data !== null ? data['urls'] : undefined;
      const urls: Object[] = Array.isArray(urlsRaw) ? urlsRaw as Object[] : [];
      for (const raw of urls) {
        const rec: Record<string, Object> | null = asRecord(raw);
        if (rec === null) {
          continue;
        }
        const link: string = asString(rec['url']);
        if (link.startsWith('https://') && asNumber(rec['encrypt']) === 0) {
          logInfo(`[baidu] locatedownload ok candidates=${urls.length}`);
          return link;
        }
      }
      logWarn(`[baidu] locatedownload no plain link HTTP ${resp.code} ` +
        `errno=${errno} candidates=${urls.length}`);
      return '';
    } catch (e) {
      const msg: string = (e as Error).message ?? '';
      logWarn(`[baidu] locatedownload failed ${msg.substring(0, 60)}`);
      return '';
    }
  }

  private async filemetasCandidate(dlink: string,
    knownBytes: number): Promise<ChannelCandidate> {
    const out: ChannelCandidate = new ChannelCandidate();
    out.channel = 'filemetas';
    out.url = dlink;
    out.ua = await this.probePcsUa(dlink, knownBytes);
    if (out.ua.length === 0) {
      return out;
    }
    const probe: ProbeOutcome = await this.probeUrl(dlink, out.ua,
      'channel=filemetas', knownBytes, CHANNEL_PROBE_BYTES);
    out.ok = probe.ok;
    out.kbps = probe.kbps;
    out.costMs = probe.costMs;
    return out;
  }

  private async pcsPathCandidate(path: string,
    knownBytes: number): Promise<ChannelCandidate> {
    const out: ChannelCandidate = new ChannelCandidate();
    out.channel = 'pcs-path';
    out.url = this.pcsPathUrl(path);
    out.ua = await this.probePcsUa(out.url, knownBytes);
    if (out.ua.length === 0) {
      return out;
    }
    const probe: ProbeOutcome = await this.probeUrl(out.url, out.ua,
      'channel=pcs-path', knownBytes, CHANNEL_PROBE_BYTES);
    out.ok = probe.ok;
    out.kbps = probe.kbps;
    out.costMs = probe.costMs;
    return out;
  }

  private async locateCandidate(path: string,
    knownBytes: number): Promise<ChannelCandidate> {
    const out: ChannelCandidate = new ChannelCandidate();
    out.channel = 'locate';
    out.ua = LOCATE_UA;
    out.url = await this.locateDownload(path);
    if (!out.url.startsWith('https://')) {
      return out;
    }
    const probe: ProbeOutcome = await this.probeUrl(out.url, out.ua,
      'channel=locate', knownBytes, CHANNEL_PROBE_BYTES);
    out.ok = probe.ok;
    out.kbps = probe.kbps;
    out.costMs = probe.costMs;
    return out;
  }

  /** 转存后三候选并行取链+探活选快：filemetas dlink、locatedownload
   *  客户端链、pcs 按路径链同时跑，各探活封顶 32KB 按实测 kbps 选
   *  最高；locate 与最高差在 15% 探活噪声内时优先 locate（新通道
   *  待真机验证其持续速度，探活小段分不出高下时给它机会）。
   *  任一失败只出局自己；全灭返回 null，上层保持旧回落行为。
   *  注意三路并行探活共享账号聚合限速，kbps 是相对值不是真实下载速。 */
  private async raceTransferredCandidates(transferred: LazyResult,
    knownBytes: number): Promise<ChannelCandidate | null> {
    const jobs: Promise<ChannelCandidate>[] = [];
    if (transferred.dlink.startsWith('https://')) {
      jobs.push(this.filemetasCandidate(transferred.dlink, knownBytes));
    }
    if (transferred.transferredPath.length > 0) {
      jobs.push(this.locateCandidate(transferred.transferredPath, knownBytes));
      jobs.push(this.pcsPathCandidate(transferred.transferredPath, knownBytes));
    }
    if (jobs.length === 0) {
      return null;
    }
    const startedAt: number = Date.now();
    const results: ChannelCandidate[] = await Promise.all(jobs);
    let best: ChannelCandidate | null = null;
    for (const r of results) {
      logInfo(`[baidu] channel race ${r.channel} ok=${r.ok} ` +
        `kbps=${r.kbps} costMs=${r.costMs}`);
      if (r.ok && (best === null || r.kbps > best.kbps)) {
        best = r;
      }
    }
    if (best !== null && best.channel !== 'locate') {
      for (const r of results) {
        if (r.channel === 'locate' && r.ok && r.kbps >= best.kbps * 0.85) {
          best = r;
          break;
        }
      }
    }
    if (best === null) {
      logWarn(`[baidu] channel race all failed ` +
        `costMs=${Date.now() - startedAt}`);
      return null;
    }
    logInfo(`[baidu] channel race winner=${best.channel} kbps=${best.kbps} ` +
      `costMs=${Date.now() - startedAt}`);
    return best;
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
      if (randsk.length > 0) {
        this.randsk = randsk;
        this.cookies.set('BDCLND', randsk);
      }
    }
    const page: RawHttpResponse = await this.get(`${host()}/s/1${this.surl}`);
    this.extractShareIds(bodyText(page));
    if (this.shareId.length === 0 || this.shareUk.length === 0) {
      const init: RawHttpResponse = await this.get(
        `${host()}/share/init?surl=${encodeURIComponent(this.surl)}`);
      this.extractShareIds(bodyText(init));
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
    BaiduShare.lastLazyError = '';
    const m: RegExpExecArray | null =
      /^baidu:\/\/share\/([A-Za-z0-9_-]+)\/(\d+)(?:\?pwd=([^&#]+))?$/
        .exec(candidate.url);
    if (m === null) {
      return candidate.url.startsWith('https://');
    }
    const surl: string = m[1];
    const fsId: string = m[2];
    const pwd: string = m[3] !== undefined && m[3].length > 0 ?
      decodeURIComponent(m[3]) : '';
    let self: BaiduShare | undefined = BaiduShare.sessions.get(surl);
    // session 不在（服务器竞速胜出/杀进程）、标识缺失、或提取码
    // 与存量 session 对不上时，带提取码重建：resolve 内
    // verify+locals/init 兜底，不再只靠分享页 locals（r1072 必现）
    if (self === undefined || self.shareId.length === 0 ||
      self.shareUk.length === 0 ||
      (pwd.length > 0 && self.pwd !== pwd)) {
      const rebuilt: PageMediaResult | null = await BaiduShare.resolve(
        `${host()}/s/1${surl}` +
        (pwd.length > 0 ? `?pwd=${encodeURIComponent(pwd)}` : ''));
      self = BaiduShare.sessions.get(surl);
      if (self === undefined || self.shareId.length === 0 ||
        self.shareUk.length === 0) {
        BaiduShare.lastLazyError = rebuilt !== null &&
          rebuilt.noteText.length > 0 ? rebuilt.noteText :
          '百度网盘分享解析失败，请稍后重试';
        logWarn(`[r881] baidu lazy session rebuild failed ` +
          `name=${candidate.fileName} err=${BaiduShare.lastLazyError}`);
        return false;
      }
      // 重建时列目录被风控也无妨：session 标识已齐，继续取直链
      logInfo(`[baidu] lazy session rebuilt name=${candidate.fileName}`);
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
      if (!transferred.dlink.startsWith('https://') &&
        transferred.errno !== 0) {
        result.errno = transferred.errno;
      }
    }
    // sharedownload 成功先三档 UA 探活：浏览器 UA 必 403，哪档通哪档
    // 建任务，通了不转存（避免为新通道多转存触发风控/占空间）。
    if (result.dlink.startsWith('https://')) {
      result.ua = await self.probePcsUa(result.dlink, candidate.estimatedBytes);
    }
    // 没拿到可用链（sharedownload 失败已转存，或其链探活全灭需转存）：
    // 转存后 filemetas / locatedownload / pcs-path 三候选并行探活选快。
    // 竞速全灭保持旧回落：有 sharedownload 链保留它；否则保留
    // filemetas 链、再否则 pcs 按路径链，UA 回退第一档建任务
    // （下载侧 403 自愈保留身份头重试，不假装已通）。
    if (result.ua.length === 0 && result.errno !== -6 && self.hasCookie('BDUSS')) {
      if (transferred === null) {
        logWarn('[baidu] pcs probe all failed, transfer for channel race');
        transferred = await self.transferFallback(fsId, candidate.fileName);
      }
      const winner: ChannelCandidate | null =
        await self.raceTransferredCandidates(transferred,
          candidate.estimatedBytes);
      if (winner !== null) {
        result.dlink = winner.url;
        result.ua = winner.ua;
        result.errno = 0;
      } else if (!result.dlink.startsWith('https://')) {
        if (transferred.dlink.startsWith('https://')) {
          result.dlink = transferred.dlink;
          result.ua = '';
        } else if (transferred.transferredPath.length > 0) {
          result.dlink = self.pcsPathUrl(transferred.transferredPath);
          result.ua = '';
          result.errno = 0;
          logInfo('[baidu] pcs path fallback ua=unprobed');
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
