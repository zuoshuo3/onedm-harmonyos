/**
 * uBlock / Adblock Plus 风格网络过滤引擎（原创实现）
 * 对应原 1DM 的广告拦截引擎（C0585Ok + C1440iJ + 订阅源 + assets/adblocker/ 重定向资源）：
 * 原版是完整规则引擎——通配符/锚点/分隔符/正则、@@ 例外、$domain/$third-party/资源类型、
 * $redirect（返回中性化资源防页面报错）、## 化妆品过滤。移植版之前只有域名级拦截
 * （parseRules 只抽 ||域名^/纯域名/hosts），EasyList 里大量带路径、带 $ 选项的规则
 * 全被丢掉。本文件实现网络过滤部分；化妆品 ## 规则由 FilterSourceStore 解析后
 * 交给化妆品过滤器（M-06），$redirect 资源见 RedirectResources。
 *
 * 匹配性能：||域名^ 规则按域名建索引（查 host 及各级父域），其余规则用“必含子串”
 * 预筛（先看 URL 里有没有规则里最长的一段字面量，没有直接跳过，不跑正则）；
 * 大量 ||域名^ 规则（无通配符/分隔符）不用正则，用 host + 路径前缀直接比。
 */
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';

/** 资源类型（ABP/uBlock 的 $ 选项名） */
export type ResourceType = 'script' | 'image' | 'stylesheet' | 'xmlhttprequest' | 'subdocument' |
  'object' | 'media' | 'font' | 'other' | 'document' | 'popup' | 'websocket';

const ALL_TYPES: ResourceType[] = ['script', 'image', 'stylesheet', 'xmlhttprequest', 'subdocument',
  'object', 'media', 'font', 'other', 'document', 'popup', 'websocket'];

/** 一条解析后的网络过滤规则 */
export interface NetworkFilter {
  raw: string;
  isException: boolean;
  /** 模式原文（去掉 @@ 与 $ 选项后），小写（正则除外） */
  pattern: string;
  /** 是否 /正则/ 规则 */
  isRegex: boolean;
  /** 编译后的正则（简单域名规则为 null，走 host + 路径前缀比） */
  regex: RegExp | null;
  /** 简单域名规则：||域名^ 或 ||域名/路径，无通配符/分隔符/锚点 */
  simpleDomain: string;
  /** 简单域名规则的路径前缀（'' 表示只拦域名本身） */
  simplePath: string;
  /** 域名锚点 || 的域名（索引用），无锚点为空 */
  anchorDomain: string;
  /** 必含子串（通用规则预筛用，最长一段字面量，'' 表示无） */
  mustContain: string;
  /** $domain= 允许的页面域名（空 = 不限） */
  domains: string[];
  /** $domain=~ 排除的页面域名 */
  notDomains: string[];
  /** $third-party：true 只第三方，false 只第一方，null 不限 */
  thirdParty: boolean | null;
  /** 允许的资源类型（空 = 不限） */
  types: string[];
  /** 排除的资源类型（$~script 等） */
  notTypes: string[];
  /** $redirect= 资源名（'' = 无） */
  redirect: string;
  /** $document（导航） */
  isDocument: boolean;
  /** $popup */
  isPopup: boolean;
}

/** 匹配结果 */
export interface FilterMatch {
  /** 'block' 拦掉，'redirect' 返回中性化资源，'allow' 例外放行 */
  action: 'block' | 'redirect' | 'allow';
  redirect: string;
}

const SEPARATOR_CLASS = '[^a-zA-Z0-9_\\-.%]';

/** 把 ABP 模式转成正则源码（不含 ^$ 锚点，由调用方按锚点包） */
function patternToRegexSource(pattern: string): string {
  let out: string = '';
  for (let i = 0; i < pattern.length; i++) {
    const ch: string = pattern.charAt(i);
    if (ch === '*') {
      out += '.*';
    } else if (ch === '^') {
      out += `(?:${SEPARATOR_CLASS}|$)`;
    } else if ('.+?()|[]{} \\'.includes(ch)) {
      out += '\\' + ch;
    } else {
      out += ch;
    }
  }
  return out;
}

/** 从模式里抽最长一段字面量（不含 * ^ | 等），供通用规则预筛 */
function longestLiteral(pattern: string): string {
  let best: string = '';
  let cur: string = '';
  for (let i = 0; i < pattern.length; i++) {
    const ch: string = pattern.charAt(i);
    if ('*^|/'.includes(ch)) {
      if (cur.length > best.length) {
        best = cur;
      }
      cur = '';
    } else {
      cur += ch;
    }
  }
  if (cur.length > best.length) {
    best = cur;
  }
  return best.length >= 3 ? best.toLowerCase() : '';
}

/** 解析一条网络过滤规则；不是网络规则（注释/化妆品/空行）返回 null */
export function parseNetworkFilter(line: string): NetworkFilter | null {
  let s: string = line.trim();
  if (s.length === 0 || s.startsWith('!') || s.startsWith('[')) {
    return null;
  }
  // 化妆品过滤（## / #@# / #$#）不是网络规则，走另一条路
  if (s.includes('##') || s.includes('#@#') || s.includes('#$#')) {
    return null;
  }
  // 元素隐藏的旧式 $ 写法里带 # 的也不是网络规则
  if (s.includes('#')) {
    return null;
  }
  let isException: boolean = false;
  if (s.startsWith('@@')) {
    isException = true;
    s = s.substring(2);
  }
  if (s.length === 0) {
    return null;
  }
  // 切 $ 选项：正则 /.../ 里的 $ 是正文的一部分，选项在闭合 / 之后
  let pattern: string = s;
  let optionsPart: string = '';
  if (s.startsWith('/')) {
    const close: number = s.indexOf('/', 1);
    if (close > 0) {
      pattern = s.substring(0, close + 1);
      const rest: string = s.substring(close + 1);
      if (rest.startsWith('$')) {
        optionsPart = rest.substring(1);
      } else if (rest.length > 0) {
        return null;
      }
    }
  } else {
    const dollar: number = s.indexOf('$');
    if (dollar >= 0) {
      pattern = s.substring(0, dollar);
      optionsPart = s.substring(dollar + 1);
    }
  }
  if (pattern.length === 0) {
    return null;
  }
  const f: NetworkFilter = {
    raw: line.trim(), isException, pattern: '', isRegex: false, regex: null,
    simpleDomain: '', simplePath: '', anchorDomain: '', mustContain: '',
    domains: [], notDomains: [], thirdParty: null, types: [], notTypes: [],
    redirect: '', isDocument: false, isPopup: false
  };
  // 解析 $ 选项
  if (optionsPart.length > 0) {
    const opts: string[] = optionsPart.split(',');
    for (const rawOpt of opts) {
      const opt: string = rawOpt.trim().toLowerCase();
      if (opt.length === 0) {
        continue;
      }
      if (opt.startsWith('domain=')) {
        const list: string[] = opt.substring('domain='.length).split('|');
        for (const d of list) {
          const dd: string = d.trim();
          if (dd.length === 0) {
            continue;
          }
          if (dd.startsWith('~')) {
            f.notDomains.push(dd.substring(1));
          } else {
            f.domains.push(dd);
          }
        }
      } else if (opt === 'third-party') {
        f.thirdParty = true;
      } else if (opt === '~third-party' || opt === 'first-party') {
        f.thirdParty = false;
      } else if (opt.startsWith('redirect=')) {
        f.redirect = opt.substring('redirect='.length).trim();
      } else if (opt === 'document') {
        f.isDocument = true;
      } else if (opt === 'popup') {
        f.isPopup = true;
      } else if (opt.startsWith('~') && (ALL_TYPES as string[]).includes(opt.substring(1))) {
        f.notTypes.push(opt.substring(1));
      } else if ((ALL_TYPES as string[]).includes(opt)) {
        f.types.push(opt);
      }
      // 其余选项（csp=、important、match-case、badfilter 等）暂不支持，忽略
    }
  }
  // 解析模式
  if (pattern.startsWith('/') && pattern.endsWith('/') && pattern.length >= 2) {
    // /正则/ 规则
    f.isRegex = true;
    f.pattern = pattern;
    try {
      f.regex = new RegExp(pattern.substring(1, pattern.length - 1), 'i');
    } catch (e) {
      return null;
    }
    f.mustContain = '';
    return f;
  }
  let p: string = pattern.toLowerCase();
  let domainAnchor: boolean = false;
  let leftAnchor: boolean = false;
  let rightAnchor: boolean = false;
  if (p.startsWith('||')) {
    domainAnchor = true;
    p = p.substring(2);
  } else if (p.startsWith('|')) {
    leftAnchor = true;
    p = p.substring(1);
  }
  if (p.endsWith('|')) {
    rightAnchor = true;
    p = p.substring(0, p.length - 1);
  }
  f.pattern = p;
  // 锚点域名（索引用）：|| 后到第一个 / * ^ 为止的那段
  if (domainAnchor) {
    const end: number = p.search(/[\/\*\^]/);
    f.anchorDomain = end >= 0 ? p.substring(0, end) : p;
  }
  // 简单域名规则：||域名^ 或 ||域名/路径，无通配符/分隔符/锚点之外的结构
  const hasWildcard: boolean = p.includes('*') || p.includes('^');
  if (domainAnchor && !hasWildcard && f.anchorDomain.length > 0) {
    f.simpleDomain = f.anchorDomain;
    const slash: number = p.indexOf('/');
    f.simplePath = slash >= 0 ? p.substring(slash) : '';
    f.mustContain = '';
    return f;
  }
  // 通用规则：转正则
  let src: string = patternToRegexSource(p);
  if (domainAnchor) {
    src = `^[a-zA-Z][a-zA-Z0-9+.-]*://(?:[^/]*\\.)?` + src;
  } else if (leftAnchor) {
    src = '^' + src;
  }
  if (rightAnchor) {
    src = src + '$';
  }
  try {
    f.regex = new RegExp(src, 'i');
  } catch (e) {
    return null;
  }
  f.mustContain = longestLiteral(p);
  return f;
}

/** 从一整份规则文本里抽化妆品 ## 选择器（交给 M-06 化妆品过滤器） */
export function extractCosmeticSelectors(text: string): string[] {
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  const lines: string[] = text.split('\n');
  for (const raw of lines) {
    const line: string = raw.trim();
    if (line.length === 0 || line.startsWith('!') || line.startsWith('[')) {
      continue;
    }
    // domain##selector / ##selector（#@# 是例外，不收）
    const idx: number = line.indexOf('##');
    if (idx < 0 || line.includes('#@#')) {
      continue;
    }
    const sel: string = line.substring(idx + 2).trim();
    if (sel.length > 0 && !seen.has(sel)) {
      seen.add(sel);
      out.push(sel);
    }
  }
  return out;
}

/** host 的可注册域名（example.com） */
function registrableOf(host: string): string {
  const parts: string[] = (host ?? '').toLowerCase().split('.').filter((p: string) => p.length > 0);
  if (parts.length <= 2) {
    return parts.join('.');
  }
  return parts.slice(-2).join('.');
}

function hostOf(url: string): string {
  try {
    const parts: string[] = url.split('/');
    if (parts.length >= 3) {
      return parts[2].split(':')[0].toLowerCase();
    }
  } catch (e) {
    // 忽略
  }
  return '';
}

/** 域名 d 是否等于 host 或是 host 的父域（子域名继承） */
function domainMatches(host: string, d: string): boolean {
  const h: string = host.toLowerCase();
  const dd: string = d.toLowerCase();
  return h === dd || h.endsWith('.' + dd);
}

export class FilterEngine {
  /** ||域名^ 规则按锚点域名索引 */
  private byDomain: Map<string, NetworkFilter[]> = new Map<string, NetworkFilter[]>();
  /** 其余通用规则 */
  private generic: NetworkFilter[] = [];
  /** 规则总数 */
  ruleCount: number = 0;

  /** 清空全部规则 */
  clear(): void {
    this.byDomain.clear();
    this.generic = [];
    this.ruleCount = 0;
  }

  /** 加入一批已解析规则 */
  addRules(rules: NetworkFilter[]): void {
    for (const r of rules) {
      if (r.anchorDomain.length > 0 && r.regex === null) {
        // 简单域名规则也进索引（simpleDomain == anchorDomain）
        let arr: NetworkFilter[] | undefined = this.byDomain.get(r.anchorDomain);
        if (!arr) {
          arr = [];
          this.byDomain.set(r.anchorDomain, arr);
        }
        arr.push(r);
      } else if (r.anchorDomain.length > 0) {
        let arr: NetworkFilter[] | undefined = this.byDomain.get(r.anchorDomain);
        if (!arr) {
          arr = [];
          this.byDomain.set(r.anchorDomain, arr);
        }
        arr.push(r);
      } else {
        this.generic.push(r);
      }
      this.ruleCount++;
    }
  }

  /** 从规则文本解析并加入一批规则，返回加入的规则数 */
  addText(text: string): number {
    let added: number = 0;
    const lines: string[] = text.split('\n');
    for (const raw of lines) {
      const f: NetworkFilter | null = parseNetworkFilter(raw);
      if (f) {
        this.addRules([f]);
        added++;
      }
    }
    return added;
  }

  /** 某条规则是否适用于这次请求（域名/第三方/资源类型选项） */
  private optionsOk(f: NetworkFilter, pageHost: string, isThirdParty: boolean, type: ResourceType): boolean {
    if (f.thirdParty !== null && f.thirdParty !== isThirdParty) {
      return false;
    }
    if (f.types.length > 0 && !f.types.includes(type)) {
      return false;
    }
    if (f.notTypes.includes(type)) {
      return false;
    }
    if (f.domains.length > 0) {
      let ok: boolean = false;
      for (const d of f.domains) {
        if (domainMatches(pageHost, d)) {
          ok = true;
          break;
        }
      }
      if (!ok) {
        return false;
      }
    }
    for (const d of f.notDomains) {
      if (domainMatches(pageHost, d)) {
        return false;
      }
    }
    return true;
  }

  /** 某条规则的模式是否命中请求 URL */
  private patternOk(f: NetworkFilter, url: string, host: string): boolean {
    if (f.simpleDomain.length > 0) {
      // ||域名^ 或 ||域名/路径：host 是该域或其子域，且路径前缀对得上
      if (!domainMatches(host, f.simpleDomain)) {
        return false;
      }
      if (f.simplePath.length === 0) {
        return true;
      }
      const idx: number = url.indexOf('://');
      const afterHost: number = idx >= 0 ? url.indexOf('/', idx + 3) : -1;
      const path: string = afterHost >= 0 ? url.substring(afterHost) : '/';
      return path.toLowerCase().startsWith(f.simplePath);
    }
    if (f.regex) {
      if (f.mustContain.length > 0 && !url.toLowerCase().includes(f.mustContain)) {
        return false;
      }
      return f.regex.test(url);
    }
    return false;
  }

  /**
   * 匹配一次请求。返回 null 表示无规则命中；命中例外返回 allow；
   * 命中拦截返回 block，带 $redirect 的返回 redirect。
   * 优先级：@@ 例外 > 拦截（含 $redirect）。
   */
  match(requestUrl: string, pageUrl: string, type: ResourceType): FilterMatch | null {
    const host: string = hostOf(requestUrl);
    if (host.length === 0) {
      return null;
    }
    const pageHost: string = hostOf(pageUrl);
    const isThirdParty: boolean = pageHost.length > 0 && registrableOf(host) !== registrableOf(pageHost);
    // 候选规则：锚点域名索引（host 及各级父域）+ 通用规则
    const candidates: NetworkFilter[] = [];
    let rest: string = host;
    while (rest.length > 0) {
      const arr: NetworkFilter[] | undefined = this.byDomain.get(rest);
      if (arr) {
        for (const r of arr) {
          candidates.push(r);
        }
      }
      const dot: number = rest.indexOf('.');
      if (dot < 0) {
        break;
      }
      rest = rest.substring(dot + 1);
    }
    for (const r of this.generic) {
      candidates.push(r);
    }
    let blocked: NetworkFilter | null = null;
    for (const f of candidates) {
      if (!this.patternOk(f, requestUrl, host)) {
        continue;
      }
      if (!this.optionsOk(f, pageHost, isThirdParty, type)) {
        continue;
      }
      if (f.isException) {
        return { action: 'allow', redirect: '' };
      }
      if (!blocked) {
        blocked = f;
      }
    }
    if (blocked) {
      if (blocked.redirect.length > 0) {
        return { action: 'redirect', redirect: blocked.redirect };
      }
      return { action: 'block', redirect: '' };
    }
    return null;
  }
}

/**
 * $redirect 中性化资源（原创最小实现，不抄原版 assets/adblocker/ 的文件）：
 * 被拦的脚本/样式/图片换成无害的空内容，页面不会因为脚本 404/空响应而报错。
 * 只覆盖最常见的几个名字；没列出的 redirect 名返回空响应（安全兜底）。
 */
export class RedirectResources {
  /** 1x1 透明 GIF（43 字节，base64） */
  private static readonly GIF_1X1_B64: string = 'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';
  /** 1x1 透明 PNG（67 字节，base64） */
  private static readonly PNG_1X1_B64: string =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';

  private static b64ToBuffer(b64: string): ArrayBuffer {
    const bytes: Uint8Array = new util.Base64Helper().decodeSync(b64);
    const buf: ArrayBuffer = new ArrayBuffer(bytes.length);
    new Uint8Array(buf).set(bytes);
    return buf;
  }

  private static textBuffer(s: string): ArrayBuffer {
    const buf: ArrayBuffer = new ArrayBuffer(s.length);
    const view: Uint8Array = new Uint8Array(buf);
    for (let i = 0; i < s.length; i++) {
      view[i] = s.charCodeAt(i) & 0xff;
    }
    return buf;
  }

  /**
   * 按 redirect 名返回 [数据, MIME]；不认识的名字返回 null（调用方改回空响应）。
   * 名字按 uBlock 的 redirect 资源名归一化（去 .js 后缀、去下划线/连字符差异）。
   */
  static resolve(name: string): [ArrayBuffer, string] | null {
    const n: string = name.toLowerCase().replace(/[-_]/g, '').replace(/\.js$/, '').replace(/\.css$/, '')
      .replace(/\.txt$/, '').replace(/\.html$/, '').replace(/\.xml$/, '').replace(/\.gif$/, '')
      .replace(/\.png$/, '').replace(/\.mp3$/, '').replace(/\.mp4$/, '');
    // 空脚本 / 空样式 / 空文本 / 空页面
    if (n === 'noop' || n === 'noopjs' || n === 'empty' || n === 'blank') {
      return [RedirectResources.textBuffer(''), 'text/javascript'];
    }
    if (n === 'noopcss' || n === 'noopstyle') {
      return [RedirectResources.textBuffer(''), 'text/css'];
    }
    if (n === 'nooptext' || n === 'nooptxt') {
      return [RedirectResources.textBuffer(''), 'text/plain'];
    }
    if (n === 'noophtml' || n === 'nooppage') {
      return [RedirectResources.textBuffer(''), 'text/html'];
    }
    // 1x1 占位图
    if (n === '1x1' || n === '1x1gif' || n === 'transparentgif' || n === '1x1transparentgif') {
      return [RedirectResources.b64ToBuffer(RedirectResources.GIF_1X1_B64), 'image/gif'];
    }
    if (n === '1x1png' || n === '2x2png' || n === '32x32png' || n === '3x2png' || n === '2x2' || n === '32x32' || n === '3x2') {
      return [RedirectResources.b64ToBuffer(RedirectResources.PNG_1X1_B64), 'image/png'];
    }
    // 常见追踪脚本的中性化桩：只定义同名空函数/空对象，页面调用不报错
    if (n === 'googleanalyticsga' || n === 'googleanalyticsanalytics' || n === 'googletagmanagergtm' ||
      n === 'googletagservicesgpt' || n === 'googlesyndicationadsbygoogle' || n === 'googletagmanager' ||
      n === 'googleanalytics' || n === 'googletagservices' || n === 'googlesyndication') {
      const stub: string = '(function(){window.ga=function(){};window.gtag=function(){};' +
        'window.dataLayer=window.dataLayer||[];window.googletag=window.googletag||{cmd:[]};' +
        'window.adsbygoogle=window.adsbygoogle||[];})();';
      return [RedirectResources.textBuffer(stub), 'text/javascript'];
    }
    if (n === 'amazonapstag' || n === 'amazonads') {
      return [RedirectResources.textBuffer('(function(){window.apstag={fetchBids:function(){},setDisplayBids:function(){}};})();'), 'text/javascript'];
    }
    if (n === 'addthiswidget') {
      return [RedirectResources.textBuffer('(function(){window.addthis={};})();'), 'text/javascript'];
    }
    if (n === 'chartbeat') {
      return [RedirectResources.textBuffer('(function(){window._sf_async_config={};})();'), 'text/javascript'];
    }
    if (n === 'scorecardresearchbeacon') {
      return [RedirectResources.textBuffer('(function(){window.COMSCORE={beacon:function(){}};})();'), 'text/javascript'];
    }
    if (n === 'disqusembed' || n === 'disqusforumsembed') {
      return [RedirectResources.textBuffer('(function(){window.DISQUS={};})();'), 'text/javascript'];
    }
    if (n === 'outbrainwidget') {
      return [RedirectResources.textBuffer('(function(){window.OUTBRAIN={};})();'), 'text/javascript'];
    }
    if (n === 'noopmp3' || n === 'noop01smp3') {
      return [RedirectResources.textBuffer(''), 'audio/mpeg'];
    }
    if (n === 'noop1smp4' || n === 'noopmp4') {
      return [RedirectResources.textBuffer(''), 'video/mp4'];
    }
    if (n === 'noopvast02xml' || n === 'noopvast03xml' || n === 'noopvmap01xml' || n === 'noopvmap10xml' ||
      n === 'noopxml' || n === 'noopvast' || n === 'noopvmap') {
      return [RedirectResources.textBuffer('<?xml version="1.0" encoding="UTF-8"?>'), 'text/xml'];
    }
    return null;
  }
}
