/**
 * r1021：云端配置（规则包 cloud 字段）——服务器目录/开关公告/平台识别/
 * YouTube 配方/本地接口端点/下载策略/候选过滤/登录文案/浏览器默认/
 * 文件类型表全部声明式下发，改云端递增 version 即生效，不用更新软件。
 * 只下发数据不下发代码；凭据类键永不接受；数值全部钳制在安全围栏；
 * 校验失败整段丢弃（cloud 置空），各处回退内置兜底。
 */
import { hostnameOf } from '../utils/UrlUtils';

export interface CloudServer {
  name: string;
  base: string;
  enabled: boolean;
  weight: number;
  timeoutMs: number;
  platforms: string[];
  tokenKind: string;
}

export interface CloudNotice {
  id: string;
  title: string;
  body: string;
  minVersionCode: number;
}

export interface CloudPlatform {
  key: string;
  label: string;
  hosts: string[];
  contentPatterns: string[];
}

export interface CloudYoutubeProfile {
  name: string;
  clientName: string;
  clientVersion: string;
  userAgent: string;
  endpoint: string;
  timeoutMs: number;
  clientFields: Record<string, string>;
}

export interface CloudDownloadPolicy {
  hostPatterns: string[];
  maxConcurrency: number;
  segmentSizeMb: number;
  retryDelaySec: number;
  retryCapSec: number;
  probeMode: string;
  aria2MinSplitMb: number;
}

export interface CloudSearchEngine {
  name: string;
  searchUrl: string;
  suggestUrl: string;
}

export interface CloudShortcut {
  title: string;
  url: string;
}

export interface CloudConfigData {
  servers: CloudServer[];
  flags: Record<string, boolean>;
  notice: CloudNotice;
  platforms: CloudPlatform[];
  youtubeAnonymousOrder: string[];
  youtubeAuthOrder: string[];
  youtubeProfiles: CloudYoutubeProfile[];
  localEndpoints: Record<string, string>;
  downloadPolicies: CloudDownloadPolicy[];
  candidateRejectPatterns: string[];
  qualityHoldMs: number;
  qualityHoldManyImagesMs: number;
  candidateLabels: Record<string, string>;
  loginHints: Record<string, string>;
  searchEngines: CloudSearchEngine[];
  dohUrl: string;
  mobileUserAgent: string;
  desktopUserAgent: string;
  filterSources: CloudShortcut[];
  shortcuts: CloudShortcut[];
  fileMime: Record<string, string>;
  fileCategories: Record<string, string[]>;
}

export function emptyCloudConfig(): CloudConfigData {
  return {
    servers: [], flags: {}, notice: { id: '', title: '', body: '', minVersionCode: 0 },
    platforms: [], youtubeAnonymousOrder: [], youtubeAuthOrder: [],
    youtubeProfiles: [], localEndpoints: {}, downloadPolicies: [],
    candidateRejectPatterns: [], qualityHoldMs: 900, qualityHoldManyImagesMs: 3500,
    candidateLabels: {}, loginHints: {}, searchEngines: [], dohUrl: '',
    mobileUserAgent: '', desktopUserAgent: '', filterSources: [], shortcuts: [],
    fileMime: {}, fileCategories: {}
  };
}

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
function asStr(v: Object | undefined, maxLen: number): string | null {
  if (v === undefined || v === null) {
    return '';
  }
  if (typeof v !== 'string' || (v as string).length > maxLen) {
    return null;
  }
  return v as string;
}
function asNum(v: Object | undefined, def: number, lo: number, hi: number): number {
  if (typeof v !== 'number' || !Number.isFinite(v as number)) {
    return def;
  }
  return Math.max(lo, Math.min(hi, v as number));
}
function asStrArray(v: Object | undefined, maxItems: number, maxLen: number): string[] | null {
  if (v === undefined || v === null) {
    return [];
  }
  if (!Array.isArray(v) || (v as Object[]).length > maxItems) {
    return null;
  }
  const out: string[] = [];
  for (const item of v as Object[]) {
    if (typeof item !== 'string' || (item as string).length > maxLen) {
      return null;
    }
    out.push(item as string);
  }
  return out;
}
function asStrRecord(v: Object | undefined, maxItems: number, maxVal: number,
  allowSensitiveKeyNames: boolean = false): Record<string, string> | null {
  if (v === undefined || v === null) {
    return {};
  }
  const rec: Record<string, Object> | null = asRecord(v);
  if (!rec || Object.keys(rec).length > maxItems) {
    return null;
  }
  const out: Record<string, string> = {};
  for (const k of Object.keys(rec)) {
    const lk: string = k.toLowerCase();
    if (k.length > 128 || (!allowSensitiveKeyNames &&
      (lk.includes('token') || lk.includes('cookie') ||
      lk.includes('password') || lk.includes('secret') || lk.includes('auth') ||
      lk.includes('apikey') || lk.includes('api-key') || lk.includes('session')))) {
      return null;
    }
    const val: Object = rec[k];
    if (typeof val !== 'string' || (val as string).length > maxVal) {
      return null;
    }
    out[k] = val as string;
  }
  return out;
}
function isHttps(v: string): boolean {
  return v.toLowerCase().startsWith('https://') && hostnameOf(v).includes('.') &&
    !v.includes('\r') && !v.includes('\n');
}
function hostAllowed(url: string, suffixes: string[]): boolean {
  const host: string = hostnameOf(url).toLowerCase();
  for (const suf of suffixes) {
    if (host === suf || host.endsWith('.' + suf)) {
      return true;
    }
  }
  return false;
}
/** 本地端点 key → 允许域名后缀（防规则源失陷把登录凭据引到陌生主机） */
const ENDPOINT_HOSTS: Record<string, string[]> = {
  'twitterSyndication': ['twimg.com'], 'twitterFx': ['fxtwitter.com'],
  'twitterGraphql': ['x.com', 'twitter.com'],
  'bilibiliApi': ['bilibili.com'], 'bilibiliHome': ['bilibili.com'],
  'baiduHost': ['baidu.com'], 'quarkApi': ['quark.cn'],
  'quarkPreview': ['quark.cn'], 'yuanbaoHome': ['tencent.com'],
  'weixinFeedApi': ['weixin.qq.com'], 'weixinReferer': ['weixin.qq.com'],
  'yuanbaoParseApi': ['tencent.com'], 'douyinLive': ['douyin.com'],
  'douyinReflow': ['amemv.com'], 'douyinReflowInfo': ['amemv.com'],
  'douyuHome': ['douyu.com'], 'douyuRoomApi': ['douyucdn.cn'],
  'douyuEncryption': ['douyu.com'], 'douyuPlay': ['douyu.com'],
  'huyaHome': ['huya.com'], 'huyaProfile': ['huya.com'],
  'onedriveToken': ['svc.ms'], 'onedriveApi': ['microsoftpersonalcontent.com'],
  'pikpakCaptcha': ['mypikpak.com'], 'pikpakDrive': ['mypikpak.com']
};
const SERVER_HOSTS: string[] = ['workers.dev', 'gcorecdn.com', 'wispbyte.app',
  'helioho.st', 'altare.global'];
// r1036：ReadyServer 香港 VPS（yt-dlp 年龄门车道）只放行确切主机，
// 不放行整个 sslip.io 后缀（防规则源失陷把令牌/cookie 引到陌生 VPS）
const READY_SERVER_BASE: string = 'https://38-225-101-59.sslip.io';
// r1037：Cloady 日本小机 YouTube 备胎车道同样只放行确切主机，
// 不放行整个 cloady.io 后缀（防规则源失陷把令牌/cookie 引到陌生租户）
const CLOADY_SERVER_BASE: string =
  'https://cloady-yt-zip-wwsmhxdf-workspace-5pd2hp.cloady.io';
function validRegex(v: string): boolean {
  if (v.length === 0 || v.length > 512) {
    return false;
  }
  // 防灾难回溯：拒绝嵌套量词形态
  if (/(\([^)]*[+*][^)]*\))[+*]/.test(v)) {
    return false;
  }
  try {
    new RegExp(v, 'i');
    return true;
  } catch (e) {
    return false;
  }
}

/** 解析 cloud 字段；任一子段非法返回 null（整段丢弃、回退内置） */
export function parseCloudConfig(value: Object | undefined): CloudConfigData | null {
  if (value === undefined || value === null) {
    return emptyCloudConfig();
  }
  const root: Record<string, Object> | null = asRecord(value);
  if (!root) {
    return null;
  }
  const out: CloudConfigData = emptyCloudConfig();
  // 1 服务器目录
  const rawServers: Object | undefined = root['servers'];
  if (rawServers !== undefined && rawServers !== null) {
    if (!Array.isArray(rawServers) || (rawServers as Object[]).length > 16) {
      return null;
    }
    for (const item of rawServers as Object[]) {
      const rec: Record<string, Object> | null = asRecord(item);
      if (!rec) {
        return null;
      }
      const name: string | null = asStr(rec['name'], 32);
      const base: string | null = asStr(rec['base'], 256);
      const platforms: string[] | null = asStrArray(rec['platforms'], 16, 32);
      const tokenKind: string | null = asStr(rec['tokenKind'], 16);
      if (name === null || name.length === 0 || base === null || !isHttps(base) ||
        (!hostAllowed(base, SERVER_HOSTS) &&
          base.replace(/\/+$/, '') !== READY_SERVER_BASE &&
          base.replace(/\/+$/, '') !== CLOADY_SERVER_BASE) ||
        platforms === null || tokenKind === null ||
        (tokenKind !== '' && tokenKind !== 'shared' && tokenKind !== 'altare' &&
          tokenKind !== 'none')) {
        return null;
      }
      out.servers.push({
        name: name, base: base.replace(/\/+$/, ''),
        enabled: rec['enabled'] !== false,
        weight: asNum(rec['weight'], 1, 0, 100),
        timeoutMs: asNum(rec['timeoutMs'], 15000, 3000, 60000),
        platforms: platforms, tokenKind: tokenKind
      });
    }
  }
  // 2 开关与公告
  const rawFlags: Record<string, Object> | null = asRecord(root['flags']);
  if (root['flags'] !== undefined && root['flags'] !== null) {
    if (!rawFlags || Object.keys(rawFlags).length > 64) {
      return null;
    }
    for (const k of Object.keys(rawFlags)) {
      if (!/^(parse|server|local)\.[a-z0-9_-]+$/.test(k) ||
        typeof rawFlags[k] !== 'boolean') {
        return null;
      }
      out.flags[k] = rawFlags[k] as boolean;
    }
  }
  const rawNotice: Record<string, Object> | null = asRecord(root['notice']);
  if (root['notice'] !== undefined && root['notice'] !== null) {
    if (!rawNotice) {
      return null;
    }
    const id: string | null = asStr(rawNotice['id'], 64);
    const title: string | null = asStr(rawNotice['title'], 80);
    const body: string | null = asStr(rawNotice['body'], 500);
    if (id === null || title === null || body === null ||
      body.toLowerCase().includes('http://') || body.toLowerCase().includes('https://') ||
      title.includes('\r') || title.includes('\n') || body.includes('\r')) {
      return null;
    }
    out.notice = {
      id: id, title: title, body: body,
      minVersionCode: asNum(rawNotice['minVersionCode'], 0, 0, 100000)
    };
  }
  // 3 平台识别表
  const rawPlatforms: Object | undefined = root['platforms'];
  if (rawPlatforms !== undefined && rawPlatforms !== null) {
    if (!Array.isArray(rawPlatforms) || (rawPlatforms as Object[]).length > 32) {
      return null;
    }
    for (const item of rawPlatforms as Object[]) {
      const rec: Record<string, Object> | null = asRecord(item);
      if (!rec) {
        return null;
      }
      const key: string | null = asStr(rec['key'], 32);
      const label: string | null = asStr(rec['label'], 32);
      const hosts: string[] | null = asStrArray(rec['hosts'], 16, 128);
      const patterns: string[] | null = asStrArray(rec['contentPatterns'], 16, 512);
      if (key === null || !/^[a-z0-9_-]+$/.test(key) || label === null ||
        hosts === null || hosts.length === 0 || patterns === null) {
        return null;
      }
      for (const h of hosts) {
        if (!h.includes('.') || h.includes('/') || h.includes(':')) {
          return null;
        }
      }
      for (const p of patterns) {
        if (!validRegex(p)) {
          return null;
        }
      }
      out.platforms.push({ key: key, label: label, hosts: hosts, contentPatterns: patterns });
    }
  }
  // 4 YouTube 配方
  const yt: Record<string, Object> | null = asRecord(root['youtube']);
  if (root['youtube'] !== undefined && root['youtube'] !== null) {
    if (!yt) {
      return null;
    }
    const anon: string[] | null = asStrArray(yt['anonymousOrder'], 16, 32);
    const auth: string[] | null = asStrArray(yt['authOrder'], 16, 32);
    if (anon === null || auth === null) {
      return null;
    }
    const knownProfiles: string[] = ['VISIONOS', 'TV_DOWNGRADED', 'ANDROID_VR',
      'MWEB', 'WEB_EMBEDDED', 'ANDROID', 'IOS', 'TV', 'WEB', 'TV_AUTH',
      'ANDROID_VR_AUTH', 'IOS_AUTH'];
    for (const name of anon.concat(auth)) {
      if (!knownProfiles.includes(name)) {
        return null;
      }
    }
    out.youtubeAnonymousOrder = anon.filter((x: string, i: number): boolean =>
      anon.indexOf(x) === i && !x.endsWith('_AUTH'));
    out.youtubeAuthOrder = auth.filter((x: string, i: number): boolean =>
      auth.indexOf(x) === i);
    const rawProfiles: Object | undefined = yt['profiles'];
    if (rawProfiles !== undefined && rawProfiles !== null) {
      if (!Array.isArray(rawProfiles) || (rawProfiles as Object[]).length > 16) {
        return null;
      }
      for (const item of rawProfiles as Object[]) {
        const rec: Record<string, Object> | null = asRecord(item);
        if (!rec) {
          return null;
        }
        const name: string | null = asStr(rec['name'], 32);
        const clientName: string | null = asStr(rec['clientName'], 64);
        const clientVersion: string | null = asStr(rec['clientVersion'], 64);
        const ua: string | null = asStr(rec['userAgent'], 512);
        const endpoint: string | null = asStr(rec['endpoint'], 512);
        const fields: Record<string, string> | null =
          asStrRecord(rec['clientFields'], 24, 256);
        if (name === null || name.length === 0 || clientName === null ||
          clientVersion === null || ua === null || endpoint === null ||
          fields === null || ua.includes('\r') || ua.includes('\n') ||
          clientName.includes('\r') || clientVersion.includes('\r') ||
          (endpoint.length > 0 && (!isHttps(endpoint) ||
            !hostAllowed(endpoint, ['youtube.com', 'googleapis.com'])))) {
          return null;
        }
        out.youtubeProfiles.push({
          name: name, clientName: clientName, clientVersion: clientVersion,
          userAgent: ua, endpoint: endpoint,
          timeoutMs: asNum(rec['timeoutMs'], 10000, 2000, 30000),
          clientFields: fields
        });
      }
    }
  }
  // 5 本地接口端点模板（键→https 地址/模板）
  // 端点键名是固定白名单（onedriveToken 含 token 字样但只是端点名、
  // 不是凭据值），敏感键名过滤会误杀整包；此处放行键名，紧接着的
  // ENDPOINT_HOSTS 白名单逐 key 校验仍把未知 key 全部拒掉
  const endpoints: Record<string, string> | null =
    asStrRecord(root['localEndpoints'], 64, 512, true);
  if (endpoints === null) {
    return null;
  }
  for (const k of Object.keys(endpoints)) {
    const allowed: string[] | undefined = ENDPOINT_HOSTS[k];
    if (allowed === undefined || !isHttps(endpoints[k]) ||
      !hostAllowed(endpoints[k], allowed)) {
      return null;
    }
  }
  out.localEndpoints = endpoints;
  // 6 按站下载策略（数值围栏）
  const rawPolicies: Object | undefined = root['downloadPolicies'];
  if (rawPolicies !== undefined && rawPolicies !== null) {
    if (!Array.isArray(rawPolicies) || (rawPolicies as Object[]).length > 32) {
      return null;
    }
    for (const item of rawPolicies as Object[]) {
      const rec: Record<string, Object> | null = asRecord(item);
      if (!rec) {
        return null;
      }
      const hosts: string[] | null = asStrArray(rec['hostPatterns'], 16, 128);
      const probeMode: string | null = asStr(rec['probeMode'], 16);
      if (hosts === null || hosts.length === 0 || probeMode === null ||
        (probeMode !== '' && probeMode !== 'head' && probeMode !== 'range' &&
          probeMode !== 'none')) {
        return null;
      }
      for (const h of hosts) {
        if (!h.includes('.')) {
          return null;
        }
      }
      out.downloadPolicies.push({
        hostPatterns: hosts,
        maxConcurrency: asNum(rec['maxConcurrency'], 0, 0, 16),
        segmentSizeMb: asNum(rec['segmentSizeMb'], 0, 0, 64),
        retryDelaySec: asNum(rec['retryDelaySec'], 0, 0, 300),
        retryCapSec: asNum(rec['retryCapSec'], 0, 0, 1800),
        probeMode: probeMode,
        aria2MinSplitMb: asNum(rec['aria2MinSplitMb'], 0, 0, 64)
      });
    }
  }
  // 7 候选过滤与质量门控
  const cand: Record<string, Object> | null = asRecord(root['candidate']);
  if (root['candidate'] !== undefined && root['candidate'] !== null) {
    if (!cand) {
      return null;
    }
    const rejects: string[] | null = asStrArray(cand['rejectPatterns'], 32, 512);
    const labels: Record<string, string> | null = asStrRecord(cand['labels'], 32, 64);
    if (rejects === null || labels === null) {
      return null;
    }
    for (const p of rejects) {
      if (!validRegex(p)) {
        return null;
      }
    }
    out.candidateRejectPatterns = rejects;
    out.candidateLabels = labels;
    out.qualityHoldMs = asNum(cand['qualityHoldMs'], 900, 0, 10000);
    out.qualityHoldManyImagesMs = asNum(cand['qualityHoldManyImagesMs'], 3500, 0, 15000);
  }
  // 8 登录文案（纯文本，禁链接防钓鱼）
  const hints: Record<string, string> | null = asStrRecord(root['loginHints'], 32, 500);
  if (hints === null) {
    return null;
  }
  for (const k of Object.keys(hints)) {
    const v: string = hints[k].toLowerCase();
    if (v.includes('http://') || v.includes('https://')) {
      return null;
    }
  }
  out.loginHints = hints;
  // 9 浏览器默认项
  const browser: Record<string, Object> | null = asRecord(root['browser']);
  if (root['browser'] !== undefined && root['browser'] !== null) {
    if (!browser) {
      return null;
    }
    const doh: string | null = asStr(browser['dohUrl'], 256);
    const mua: string | null = asStr(browser['mobileUserAgent'], 512);
    const dua: string | null = asStr(browser['desktopUserAgent'], 512);
    if (doh === null || mua === null || dua === null ||
      mua.includes('\r') || mua.includes('\n') || dua.includes('\r') || dua.includes('\n') ||
      (doh.length > 0 && (!isHttps(doh) ||
        !hostAllowed(doh, ['alidns.com', 'cloudflare-dns.com', 'dns.google', 'doh.pub'])))) {
      return null;
    }
    out.dohUrl = doh;
    out.mobileUserAgent = mua;
    out.desktopUserAgent = dua;
    const rawEngines: Object | undefined = browser['searchEngines'];
    if (rawEngines !== undefined && rawEngines !== null) {
      if (!Array.isArray(rawEngines) || (rawEngines as Object[]).length > 16) {
        return null;
      }
      for (const item of rawEngines as Object[]) {
        const rec: Record<string, Object> | null = asRecord(item);
        if (!rec) {
          return null;
        }
        const name: string | null = asStr(rec['name'], 32);
        const searchUrl: string | null = asStr(rec['searchUrl'], 512);
        const suggestUrl: string | null = asStr(rec['suggestUrl'], 512);
        if (name === null || name.length === 0 || searchUrl === null ||
          suggestUrl === null || !isHttps(searchUrl) || !searchUrl.includes('%s') ||
          (suggestUrl.length > 0 && !isHttps(suggestUrl))) {
          return null;
        }
        out.searchEngines.push({ name: name, searchUrl: searchUrl, suggestUrl: suggestUrl });
      }
    }
    const parseShortcuts = (v: Object | undefined): CloudShortcut[] | null => {
      if (v === undefined || v === null) {
        return [];
      }
      if (!Array.isArray(v) || (v as Object[]).length > 32) {
        return null;
      }
      const list: CloudShortcut[] = [];
      for (const item of v as Object[]) {
        const rec: Record<string, Object> | null = asRecord(item);
        if (!rec) {
          return null;
        }
        const title: string | null = asStr(rec['title'], 64);
        const url: string | null = asStr(rec['url'], 512);
        if (title === null || title.length === 0 || url === null || !isHttps(url)) {
          return null;
        }
        list.push({ title: title, url: url });
      }
      return list;
    };
    const filters: CloudShortcut[] | null = parseShortcuts(browser['filterSources']);
    const shortcuts: CloudShortcut[] | null = parseShortcuts(browser['shortcuts']);
    if (filters === null || shortcuts === null) {
      return null;
    }
    for (const item of filters) {
      if (!hostAllowed(item.url, ['easylist.to', 'adtidy.org',
        'raw.githubusercontent.com', 'fanboy.co.nz'])) {
        return null;
      }
    }
    out.filterSources = filters;
    out.shortcuts = shortcuts;
  }
  // 10 文件类型表
  const fileTypes: Record<string, Object> | null = asRecord(root['fileTypes']);
  if (root['fileTypes'] !== undefined && root['fileTypes'] !== null) {
    if (!fileTypes) {
      return null;
    }
    const mime: Record<string, string> | null = asStrRecord(fileTypes['mime'], 128, 128);
    if (mime === null) {
      return null;
    }
    for (const k of Object.keys(mime)) {
      if (!/^[a-z0-9]{1,16}$/.test(k) || !/^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/.test(mime[k])) {
        return null;
      }
    }
    out.fileMime = mime;
    const cats: Record<string, Object> | null = asRecord(fileTypes['categories']);
    if (fileTypes['categories'] !== undefined && fileTypes['categories'] !== null) {
      if (!cats || Object.keys(cats).length > 32) {
        return null;
      }
      for (const k of Object.keys(cats)) {
        const exts: string[] | null = asStrArray(cats[k], 128, 16);
        if (exts === null || k.length > 32) {
          return null;
        }
        for (const e of exts) {
          if (!/^[a-z0-9]{1,16}$/.test(e)) {
            return null;
          }
        }
        out.fileCategories[k] = exts;
      }
    }
  }
  return out;
}

/** 落缓存时还原输入结构，重启读回不丢段 */
export function cloudToJson(data: CloudConfigData): Record<string, Object> {
  const youtube: Record<string, Object> = {};
  youtube['anonymousOrder'] = data.youtubeAnonymousOrder;
  youtube['authOrder'] = data.youtubeAuthOrder;
  youtube['profiles'] = data.youtubeProfiles;
  const candidate: Record<string, Object> = {};
  candidate['rejectPatterns'] = data.candidateRejectPatterns;
  candidate['qualityHoldMs'] = data.qualityHoldMs;
  candidate['qualityHoldManyImagesMs'] = data.qualityHoldManyImagesMs;
  candidate['labels'] = data.candidateLabels;
  const browser: Record<string, Object> = {};
  browser['searchEngines'] = data.searchEngines;
  browser['dohUrl'] = data.dohUrl;
  browser['mobileUserAgent'] = data.mobileUserAgent;
  browser['desktopUserAgent'] = data.desktopUserAgent;
  browser['filterSources'] = data.filterSources;
  browser['shortcuts'] = data.shortcuts;
  const fileTypes: Record<string, Object> = {};
  fileTypes['mime'] = data.fileMime;
  fileTypes['categories'] = data.fileCategories;
  const out: Record<string, Object> = {};
  out['servers'] = data.servers;
  out['flags'] = data.flags;
  out['notice'] = data.notice;
  out['platforms'] = data.platforms;
  out['youtube'] = youtube;
  out['localEndpoints'] = data.localEndpoints;
  out['downloadPolicies'] = data.downloadPolicies;
  out['candidate'] = candidate;
  out['loginHints'] = data.loginHints;
  out['browser'] = browser;
  out['fileTypes'] = fileTypes;
  return out;
}

export class CloudConfig {
  private static current: CloudConfigData = emptyCloudConfig();

  static setCurrent(data: CloudConfigData): void {
    CloudConfig.current = data;
  }

  static get(): CloudConfigData {
    return CloudConfig.current;
  }

  static flag(name: string, def: boolean): boolean {
    const v: boolean | undefined = CloudConfig.current.flags[name];
    return v === undefined ? def : v;
  }

  static endpoint(key: string, fallback: string): string {
    const v: string | undefined = CloudConfig.current.localEndpoints[key];
    return v !== undefined && v.length > 0 ? v : fallback;
  }

  static loginHint(key: string, fallback: string): string {
    const v: string | undefined = CloudConfig.current.loginHints[key];
    return v !== undefined && v.length > 0 ? v : fallback;
  }

  static platformForHost(host: string): CloudPlatform | null {
    const h: string = host.toLowerCase();
    for (const p of CloudConfig.current.platforms) {
      for (const pat of p.hosts) {
        const lp: string = pat.toLowerCase().replace(/^\*\./, '');
        if (h === lp || h.endsWith('.' + lp)) {
          return p;
        }
      }
    }
    return null;
  }

  static youtubeProfile(name: string): CloudYoutubeProfile | null {
    for (const p of CloudConfig.current.youtubeProfiles) {
      if (p.name === name) {
        return p;
      }
    }
    return null;
  }

  static policyForUrl(url: string): CloudDownloadPolicy | null {
    const host: string = hostnameOf(url).toLowerCase();
    if (host.length === 0) {
      return null;
    }
    for (const policy of CloudConfig.current.downloadPolicies) {
      for (const pat of policy.hostPatterns) {
        const lp: string = pat.toLowerCase().replace(/^\*\./, '');
        if (host === lp || host.endsWith('.' + lp)) {
          return policy;
        }
      }
    }
    return null;
  }

  static candidateRejected(url: string): boolean {
    for (const p of CloudConfig.current.candidateRejectPatterns) {
      try {
        if (new RegExp(p, 'i').test(url)) {
          return true;
        }
      } catch (e) {
        // 校验期已预编译
      }
    }
    return false;
  }

  static fileCategoryHas(category: string, ext: string): boolean {
    const list: string[] | undefined = CloudConfig.current.fileCategories[category];
    return list !== undefined && list.includes(ext.toLowerCase());
  }
}
