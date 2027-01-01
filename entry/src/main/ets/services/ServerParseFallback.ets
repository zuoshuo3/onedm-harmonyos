/**
 * r928 建、r930 改顺序：抖音 / 小红书 / 推特 / B站服务器解析优先，
 * 本地解析做兜底（ShareParseSession 先调本类，失败/无候选/未配置
 * 再走本地）。B站本地无解析（platform=bilibili，候选含视频/音频/
 * 封面图，DASH 分离音频经 audioUrl 透传引擎合并、note 附到候选标签）。
 * POST {解析服务器}/parse-any {url} + Bearer
 * 令牌（复用 r927 视频号解析服务器设置 wxsphServerUrl/Token，
 * 设置里清空任一即停用服务器、直走本地），15 秒封顶。
 * 响应候选按本地口径组装成 ShareParseResult/ShareCandidate：
 * 抖音候选带桌面 UA 请求头防 CDN 403；实况图+视频配对标 isLive
 * （服务器以 *_live.mp4 紧跟静图下发，标签/文件名对齐本地展开
 * 口径「图片 N」+「视频 N」同主名）；推特变体按高度序列恢复
 * twGroup/twTop 分组（服务器未下发媒体分组，变体同组内高度
 * 降序、新媒体重新升序，据此切组）；抖音/小红书不收背景音乐。
 * 失败返回 null，由会话层转本地兜底；本地也失败保留本地原始错误，不掩盖。
 * 令牌不进日志，只记 platform/ok/counts。
 */
import util from '@ohos.util';
import webview from '@ohos.web.webview';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';
import { ShareCandidate, ShareCaptionTrack, ShareParseResult, ShareParser } from './ShareParser';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';
import { formatSize } from '../utils/UrlUtils';
import { SettingsStore } from './SettingsStore';
import { hostnameOf, isSensitiveHeaderName } from '../utils/UrlUtils';
import { CloudConfig } from './CloudConfig';
import { ParseProgress } from './ParseProgress';

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
function asString(v: Object | undefined): string {
  return typeof v === 'string' ? v : '';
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
function safeName(raw: string, fallback: string): string {
  const cleaned: string = raw.replace(/[\\/:*?"<>|#\s]+/g, '_')
    .replace(/_{2,}/g, '_').replace(/^[._]+|[._]+$/g, '');
  return cleaned.length > 0 ? cleaned.substring(0, 50) : fallback;
}
function extOfUrl(url: string, fallback: string): string {
  const path: string = url.split('?')[0].split('#')[0].toLowerCase();
  const m: RegExpExecArray | null = /\.([a-z0-9]{2,5})$/.exec(path);
  return m !== null ? m[1] : fallback;
}
/** 文件名去重：撞了在扩展名前加 -2、-3（与 ShareParser 推特口径一致） */
function dedupeFileName(name: string, used: string[]): string {
  if (used.indexOf(name) < 0) {
    used.push(name);
    return name;
  }
  const dot: number = name.lastIndexOf('.');
  const stem: string = dot > 0 ? name.substring(0, dot) : name;
  const ext: string = dot > 0 ? name.substring(dot) : '';
  let n: number = 2;
  let candidate: string = `${stem}-${n}${ext}`;
  while (used.indexOf(candidate) >= 0) {
    n++;
    candidate = `${stem}-${n}${ext}`;
  }
  used.push(candidate);
  return candidate;
}

/** r948 竞速服务器端点：name 进日志区分胜出来源 */
export class ParseServerEndpoint {
  name: string = '';
  base: string = '';
  // r957：单台专属令牌（Altare 面板令牌与三台统一令牌不同）；
  // 空表示用设置里的统一令牌
  token: string = '';
  timeoutMs: number = 15000;
  noToken: boolean = false;
}

export class ServerParseFallback {
  // r957：Altare 专属令牌，自用包构建时注入、构建后还原为空，
  // 不进仓库/公开版（公开版 altare 走免令牌通道）
  static readonly ALTARE_TOKEN: string = '';

  /**
   * r948 三台竞速列表、r956 加 Altare 第四台（用户改定）：地址为
   * 内置默认时按平台分工——B站直连 Wispbyte+HelioHost+Altare
   * （Cloudflare 出口被 B站 412 拦，不再经它转发）；
   * 抖音/小红书/推特/斗鱼/虎牙四台全上；视频号不走本类
   * （WeixinChannelsShare 只用 Cloudflare，它挂元宝 cookie，
   * Altare 无 cookie 不加入视频号）。
   * 用户改了地址只返回其填的那台（name=server）；清空返回空。
   * cf/wisp/helio 用设置里的统一令牌；altare 面板令牌不同，
   * r957 起单独带专属令牌（自用包构建注入，仓库内为空；
   * 公开版无令牌时 altare 走免令牌通道、B站不走服务器）。
   */
  static endpointsFor(platformKey: string): ParseServerEndpoint[] {
    const settings: SettingsStore = SettingsStore.getInstance();
    const base: string = settings.parseServerBase();
    if (base.length === 0) {
      return [];
    }
    // 免令牌通道：无令牌时仅免登录平台走服务器，B站只走本地
    if (settings.wxsphServerToken.trim().length === 0 &&
      (platformKey === 'bilibili' || platformKey === 'youtube')) {
      // r1025：YouTube 服务器直链绑出口 IP 须中转、中转须令牌，
      // 无令牌走服务器只会拿到手机直连 403 的候选并挤掉本地录制。
      return [];
    }
    const mk = (name: string, url: string,
      token: string = ''): ParseServerEndpoint => {
      const ep: ParseServerEndpoint = new ParseServerEndpoint();
      ep.name = name;
      ep.base = url;
      ep.token = token;
      return ep;
    };
    // r1032：YouTube 车道 cf+wisp+altare。直链绑解析出口 IP，中转
    // 必须与解析同一台；CF 出口轮换靠 relay 有界分片+换连接重试
    // 落回（实测 138MB 深段全 206），且 CF 出口不限段；Wispbyte
    // 出口直链只给前约60秒（8MiB 断），靠服务器深探认输不下发
    // 坏候选。Gcore 是 CDN 缓存中转会坏、HelioHost 月流量小，
    // 都不参加；即使云端规则把 youtube 分给它们，App 也硬过滤。
    const fixedNode = (url: string): boolean => {
      const host: string = hostnameOf(url).toLowerCase();
      return host === 'workers.dev' || host.endsWith('.workers.dev') ||
        host === 'wispbyte.app' || host.endsWith('.wispbyte.app') ||
        host === 'altare.global' || host.endsWith('.altare.global') ||
        // r1036：ReadyServer 香港 VPS yt-dlp 车道（确切主机）
        url.replace(/\/+$/, '') === 'https://38-225-101-59.sslip.io' ||
        // r1037：Cloady 日本备胎车道（确切主机，不放行 cloady.io 后缀）
        url.replace(/\/+$/, '') ===
          'https://cloady-yt-zip-wwsmhxdf-workspace-5pd2hp.cloady.io';
    };
    if (!settings.isDefaultParseServer()) {
      return platformKey === 'youtube' && !fixedNode(base) ? [] :
        [mk('server', base)];
    }
    // r1021：云端服务器目录优先（启停/平台分工/超时云端改，免更新）；
    // 名单为空或全被停用时回退内置四台+Gcore
    const cloudServers = CloudConfig.get().servers;
    if (cloudServers.length > 0) {
      const out: ParseServerEndpoint[] = [];
      for (const srv of cloudServers) {
        if (!srv.enabled || srv.weight <= 0) {
          continue;
        }
        if (srv.platforms.length > 0 && !srv.platforms.includes(platformKey) &&
          !srv.platforms.includes('*')) {
          continue;
        }
        if (platformKey === 'youtube' &&
          (!fixedNode(srv.base) || srv.tokenKind === 'none')) {
          // 免令牌台中转不了，候选会以直链下发手机直连 403
          continue;
        }
        if (platformKey === 'generic' &&
          settings.wxsphServerToken.trim().length === 0 &&
          srv.base.replace(/\/+$/, '') ===
            'https://38-225-101-59.sslip.io') {
          // r1038：ready 台 yt-dlp 通用解析须令牌，公开版不白跑一枪
          continue;
        }
        if (out.some((x: ParseServerEndpoint): boolean => x.base === srv.base)) {
          continue;
        }
        const ep: ParseServerEndpoint = mk(srv.name, srv.base,
          srv.tokenKind === 'altare' ? ServerParseFallback.ALTARE_TOKEN : '');
        // r1036：ready 台 yt-dlp 解析约 6 秒、年龄门带 cookie 两轮约
        // 10 秒；r1046 yt-dlp 失败还有 gallery-dl/cobalt 备胎；
        // r1049 用户定图集抓完一次性全出，ready 通用解析等 300 秒
        // （youtube 维持 45 秒），cloady 维持 30 秒，其余台 15 秒
        ep.timeoutMs = (platformKey === 'youtube' ||
          platformKey === 'generic') ?
          (srv.name === 'ready' ?
            (platformKey === 'generic' ? 300000 :
              Math.min(45000, Math.max(30000, srv.timeoutMs))) :
            (srv.name === 'cloady' ?
              Math.min(30000, Math.max(15000, srv.timeoutMs)) :
              Math.min(15000, Math.max(10000, srv.timeoutMs)))) :
          srv.timeoutMs;
        ep.noToken = srv.tokenKind === 'none';
        out.push(ep);
      }
      // 云端名单存在即以云端为准：全停用/该平台无台 = 不走服务器，
      // 不回退内置（否则停用不生效）
      return out;
    }
    const cf: ParseServerEndpoint =
      mk('cf', SettingsStore.DEFAULT_PARSE_SERVER_URL);
    const gcore: ParseServerEndpoint =
      mk('gcore', 'https://wxsph-zuoshuo3.gcorecdn.com');
    const wisp: ParseServerEndpoint =
      mk('wisp', 'https://onedm-parse.wispbyte.app');
    const helio: ParseServerEndpoint =
      mk('helio', 'https://zuoshuo3.helioho.st');
    const altare: ParseServerEndpoint =
      mk('altare', 'https://onedm-parse.go.altare.global',
        ServerParseFallback.ALTARE_TOKEN);
    if (platformKey === 'youtube') {
      // r1036 内置兜底：ready 台 yt-dlp 带 cookie 过年龄门主力
      const ready: ParseServerEndpoint =
        mk('ready', 'https://38-225-101-59.sslip.io');
      ready.timeoutMs = 45000;
      // r1037 内置兜底：cloady 日本备胎（统一令牌、只跑 youtube）
      const cloady: ParseServerEndpoint = mk('cloady',
        'https://cloady-yt-zip-wwsmhxdf-workspace-5pd2hp.cloady.io');
      cloady.timeoutMs = 30000;
      return [ready, cf, wisp, cloady, altare];
    }
    // r1038 内置兜底：ready 台 worker.js 平台解析 + yt-dlp 通用解析，
    // 全平台竞速（云端名单在时以云端为准，见上）
    const ready: ParseServerEndpoint =
      mk('ready', 'https://38-225-101-59.sslip.io');
    ready.timeoutMs = platformKey === 'generic' ? 300000 : 15000;
    if (platformKey === 'bilibili') {
      return [wisp, helio, ready, altare];
    }
    return [cf, gcore, wisp, helio, ready, altare];
  }

  /** r947：解析服务器是否已配置（清空地址即停用，竞速层据此决定
   * 只走本地还是服务器与本地并行） */
  static isConfigured(): boolean {
    return SettingsStore.getInstance().parseServerBase().length > 0;
  }

  /**
   * 服务器优先解析一枪：成功且有候选返回组装好的结果；
   * 未配置/超时/失败/无候选返回 null（调用方转本地兜底）。
   * platformKey 为 ShareParser.detectPlatform 的返回值
   * （douyin / xhs / twitter / bilibili / douyu / huya）。
   */
  static async tryResolve(url: string, platformKey: string,
    endpoint: ParseServerEndpoint | null = null): Promise<ShareParseResult | null> {
    const settings: SettingsStore = SettingsStore.getInstance();
    // r929：根地址统一口径（剥 /parse 后缀、清空停用）见 SettingsStore
    // r948：竞速时由调用方传端点（cf/wisp/helio/altare），未传走设置单台
    const base: string = endpoint !== null ? endpoint.base :
      settings.parseServerBase();
    const serverName: string = endpoint !== null ? endpoint.name : 'server';
    const settingsToken: string = settings.wxsphServerToken.trim();
    // r957：altare 专属令牌仅在用户已填统一令牌（自用）时启用；
    // 公开版无令牌时不带专属令牌，走免令牌通道
    const token: string = endpoint !== null && endpoint.noToken ? '' :
      ((endpoint !== null && endpoint.token.length > 0 &&
        settingsToken.length > 0) ? endpoint.token : settingsToken);
    if (base.length === 0) {
      return null;
    }
    let timerId: number = -1;
    const cap: Promise<null> = new Promise<null>((resolve: (v: null) => void) => {
      timerId = setTimeout(() => resolve(null),
        endpoint !== null ? endpoint.timeoutMs : 15000);
    });
    const channel: string = token.length > 0 ? 'token' : 'free';
    logInfo(`[r952] server platform=${platformKey} server=${serverName} channel=${channel}` +
      (channel === 'free' ? '（免令牌通道，每IP限流）' : '（令牌通道）'));
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'Accept': 'application/json'
    };
    if (token.length > 0) {
      headers['Authorization'] = `Bearer ${token}`;
    }
    // r1034：用户批准本地 YouTube 登录 cookie 传自有解析服务器过年龄门。
    // 只在 youtube+令牌通道附带（免令牌/其他平台绝不带），服务器只在
    // 匿名档被年龄门/机器人挡下时才用它试登录档，不落盘不进日志；
    // 本地未登录（无 LOGIN_INFO+SAPISID）不带，行为与此前一致。
    let ytCookie: string = '';
    // r1034 审查 P1：cookie 只发确切自有 https 主机（后缀匹配不够，
    // 自定义地址/http 一律不带）
    const ytCookieHostOk: boolean =
      base === 'https://wxsph.zuoshuo3.workers.dev' ||
      base === 'https://onedm-parse.wispbyte.app' ||
      base === 'https://onedm-parse.go.altare.global' ||
      base === 'https://38-225-101-59.sslip.io' ||
      base ===
        'https://cloady-yt-zip-wwsmhxdf-workspace-5pd2hp.cloady.io';
    if (platformKey === 'youtube' && token.length > 0 && ytCookieHostOk) {
      try {
        ytCookie = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
        if (ytCookie.length === 0) {
          ytCookie = webview.WebCookieManager.fetchCookieSync('https://m.youtube.com/');
        }
      } catch (e) {
        ytCookie = '';
      }
      // 只保留登录必要键再发送，不把 fetchCookieSync 全量键都给服务器
      const keepKeys: string[] = ['LOGIN_INFO', 'SAPISID', '__Secure-3PAPISID',
        '__Secure-1PAPISID', 'HSID', 'SSID', 'APISID', 'SID', '__Secure-1PSID',
        '__Secure-3PSID', 'SIDCC', '__Secure-1PSIDCC', '__Secure-3PSIDCC',
        '__Secure-1PSIDTS', '__Secure-3PSIDTS', 'PREF'];
      const kept: string[] = [];
      for (const part of ytCookie.split(';')) {
        const idx: number = part.indexOf('=');
        if (idx > 0 && keepKeys.includes(part.substring(0, idx).trim()) &&
          part.substring(idx + 1).trim().length > 0) {
          kept.push(part.trim());
        }
      }
      ytCookie = kept.join('; ');
      if (!ytCookie.includes('LOGIN_INFO=') || !ytCookie.includes('SAPISID=')) {
        ytCookie = '';
      }
      if (ytCookie.length > 0) {
        logInfo(`[r1034] youtube 登录cookie随令牌通道传服务器 server=${serverName} len=${ytCookie.length}`);
      }
    }
    // r1038：通用站登录 cookie 只发 ready 台确切主机+令牌通道，
    // 并标明确切页面主机（服务器校验逐字相等、匿名失败才用、
    // 临时文件用完删）；其他通用服务器不收 cookie。
    let siteCookie: string = '';
    let siteCookieHost: string = '';
    if (platformKey === 'generic' && token.length > 0 &&
      base === 'https://38-225-101-59.sslip.io') {
      siteCookieHost = hostnameOf(url).toLowerCase();
      if (siteCookieHost.length > 0) {
        try {
          siteCookie = webview.WebCookieManager
            .fetchCookieSync(`https://${siteCookieHost}/`);
        } catch (e) {
          siteCookie = '';
        }
        if (siteCookie.length > 8192) {
          siteCookie = '';
        }
        if (siteCookie.length > 0) {
          logInfo(`[r1038] generic 登录cookie随令牌通道传 ready ` +
            `host=${siteCookieHost} len=${siteCookie.length}`);
        }
      }
    }
    // r1049 解析进度：通用站 ready 车道轮询服务器阶段/已抓张数，
    // 弹窗每秒读 ParseProgress 显示；其余平台只报阶段
    ParseProgress.begin(platformKey === 'generic' ? '通用解析中' : '解析中');
    let progressTimer: number = -1;
    if (platformKey === 'generic' && token.length > 0 &&
      base === 'https://38-225-101-59.sslip.io') {
      progressTimer = setInterval(() => {
        HttpClient.fetchRaw(`${base}/parse-progress`, 'GET',
          { 'Authorization': `Bearer ${token}` }, '', 0, '', 5000)
          .then((pr: RawHttpResponse) => {
            try {
              const root: Record<string, Object> | null = asRecord(
                JSON.parse(new util.TextDecoder()
                  .decodeToString(new Uint8Array(pr.body))) as Object);
              if (root !== null && root['ok'] === true) {
                const st: string = typeof root['stage'] === 'string' ?
                  root['stage'] as string : '';
                const ct: number = typeof root['count'] === 'number' ?
                  root['count'] as number : 0;
                if (st.length > 0) {
                  ParseProgress.update(st, ct);
                }
              }
            } catch (e) { /* 进度轮询失败不影响解析 */ }
          }, () => {});
      }, 2000);
    }
    let resp: RawHttpResponse | null = null;
    try {
      resp = await Promise.race([
        HttpClient.fetchRaw(`${base}/parse-any`, 'POST', headers,
          JSON.stringify(ytCookie.length > 0 ?
            { url: url, ytCookie: ytCookie } :
            (siteCookie.length > 0 ?
              { url: url, cookie: siteCookie,
                cookieHost: siteCookieHost } : { url: url })), 0, '',
          (endpoint !== null ? endpoint.timeoutMs : 15000) + 5000),
        cap
      ]);
    } catch (e) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false network`);
      return null;
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
      if (progressTimer !== -1) {
        clearInterval(progressTimer);
      }
    }
    if (resp === null) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false timeout`);
      return null;
    }
    let root: Record<string, Object> | null = null;
    try {
      const text: string =
        new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
      root = asRecord(JSON.parse(text) as Object);
    } catch (e) {
      root = null;
    }
    if (root === null || root['ok'] !== true) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false http=${resp.code}`);
      return null;
    }
    const result: ShareParseResult | null =
      ServerParseFallback.buildResult(root, platformKey,
        platformKey === 'youtube' && token.length > 0 ? base : '', token);
    if (result === null) {
      logWarn(`[r948] server platform=${platformKey} server=${serverName} ok=false candidates=0`);
      return null;
    }
    let nV: number = 0;
    let nI: number = 0;
    let nA: number = 0;
    for (const c of result.candidates) {
      if (c.kind === 'video') {
        nV++;
      } else if (c.kind === 'image') {
        nI++;
      } else if (c.kind === 'audio') {
        nA++;
      }
    }
    logInfo(`[r948] server platform=${platformKey} server=${serverName} ok=true ` +
      `video=${nV} image=${nI} audio=${nA}`);
    return result;
  }


  /** r958 封面代理：已知防盗链图片 CDN 走解析服务器 /cover，
   * 其余原样返回；服务器未配置时原样返回。 */
  static coverProxyUrl(raw: string): string {
    if (!raw.startsWith('https://')) {
      return raw;
    }
    const m: RegExpExecArray | null = /^https:\/\/([^/?#]+)/i.exec(raw);
    if (m === null) {
      return raw;
    }
    const host: string = m[1].toLowerCase();
    const hosts: string[] = ['hdslb.com', 'douyinpic.com', 'byteimg.com',
      'xhscdn.com', 'sinaimg.cn', 'twimg.com', 'biliimg.com'];
    let hit: boolean = false;
    for (const d of hosts) {
      if (host === d || host.endsWith('.' + d)) {
        hit = true;
      }
    }
    if (!hit) {
      return raw;
    }
    const base: string = SettingsStore.getInstance().parseServerBase();
    if (base.length === 0) {
      return raw;
    }
    return `${base}/cover?u=${encodeURIComponent(raw)}`;
  }


  /** r958 下载中转地址：设置开启且大小已知 ≤200MB 时把直链改走
   * 服务器 /relay（带令牌头由调用方合并）；否则返回空串走直连。
   * 大文件/直播/大小未知不走中转，避免吃服务器流量。 */
  static relayUrlFor(url: string, sizeBytes: number, referer: string = ''): string {
    // r972：用户定全部下载不走中转（解析竞速保留），一律直连。
    return '';
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.relayDownload || !url.startsWith('https://') ||
      sizeBytes <= 0 || sizeBytes > 200 * 1024 * 1024) {
      return '';
    }
    const base: string = settings.parseServerBase();
    if (base.length === 0 || settings.wxsphServerToken.trim().length === 0) {
      return '';
    }
    const ref: string = referer.startsWith('https://') ?
      `&r=${encodeURIComponent(referer)}` : '';
    return `${base}/relay?u=${encodeURIComponent(url)}${ref}`;
  }

  static relayHeaders(existingJson: string): string {
    const token: string =
      SettingsStore.getInstance().wxsphServerToken.trim();
    let rec: Record<string, string> = {};
    if (existingJson.length > 0) {
      try {
        const parsed: Object = JSON.parse(existingJson) as Object;
        const asRec: Record<string, Object> | null = asRecord(parsed);
        if (asRec !== null) {
          for (const k of Object.keys(asRec)) {
            const v: Object = asRec[k];
            if (typeof v === 'string') {
              rec[k] = v as string;
            }
          }
        }
      } catch (e) {
        rec = {};
      }
    }
    rec['Authorization'] = `Bearer ${token}`;
    return JSON.stringify(rec);
  }

  /** r1044 云端合并：分离流（视频+audioUrl）优先 Ready 服务器
   * 并行下两轨 ffmpeg 合并后传手机，免本地音频 CDN 567 没声音。
   * 无令牌/非 mp4/超 1GB 返回空串走本地合并回落。候选若已是
   * /relay 中转地址先解出原始直链再送合并。 */
  static cloudMergeUrl(videoUrl: string, audioUrl: string,
    referer: string, sizeBytes: number): string {
    const token: string =
      SettingsStore.getInstance().wxsphServerToken.trim();
    if (token.length === 0 || audioUrl.length === 0 ||
      sizeBytes > 1024 * 1024 * 1024) {
      return '';
    }
    const unwrap = (u: string): string => {
      const i: number = u.indexOf('/relay?u=');
      if (i < 0) {
        return u;
      }
      const rest: string = u.substring(i + 9);
      const amp: number = rest.indexOf('&');
      try {
        return decodeURIComponent(amp >= 0 ? rest.substring(0, amp) : rest);
      } catch (e) {
        return '';
      }
    };
    const v: string = unwrap(videoUrl);
    const a: string = unwrap(audioUrl);
    if (!v.startsWith('https://') || !a.startsWith('https://')) {
      return '';
    }
    const ref: string = referer.startsWith('https://') ?
      `&r=${encodeURIComponent(referer)}` : '';
    return `https://38-225-101-59.sslip.io/merge?v=${encodeURIComponent(v)}` +
      `&a=${encodeURIComponent(a)}${ref}`;
  }

  private static tokenFor(ep: ParseServerEndpoint): string {
    const settingsToken: string =
      SettingsStore.getInstance().wxsphServerToken.trim();
    return (ep.token.length > 0 && settingsToken.length > 0) ?
      ep.token : settingsToken;
  }

  /** r958 字幕抓取：四台 /subtitle 竞速，先出轨道者胜；
   * B站免登录多为空轨（如实返回空），YouTube 服务器抓 captionTracks。 */
  static async fetchCaptions(url: string,
    platformKey: string): Promise<ShareCaptionTrack[]> {
    const endpoints: ParseServerEndpoint[] =
      ServerParseFallback.endpointsFor(platformKey);
    if (endpoints.length === 0) {
      return [];
    }
    const one = async (ep: ParseServerEndpoint):
      Promise<ShareCaptionTrack[]> => {
      const token: string = ServerParseFallback.tokenFor(ep);
      const headers: Record<string, string> = {
        'Content-Type': 'application/json'
      };
      if (token.length > 0) {
        headers['Authorization'] = `Bearer ${token}`;
      }
      let timerId: number = -1;
      const cap: Promise<null> = new Promise<null>(
        (resolve: (v: null) => void) => {
          timerId = setTimeout(() => resolve(null), 8000);
        });
      let resp: RawHttpResponse | null = null;
      try {
        resp = await Promise.race([
          HttpClient.fetchRaw(`${ep.base}/subtitle`, 'POST', headers,
            JSON.stringify({ url: url }), 0),
          cap
        ]);
      } catch (e) {
        return [];
      } finally {
        if (timerId !== -1) {
          clearTimeout(timerId);
        }
      }
      if (resp === null) {
        return [];
      }
      let root: Record<string, Object> | null = null;
      try {
        const text: string =
          new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
        root = asRecord(JSON.parse(text) as Object);
      } catch (e) {
        return [];
      }
      if (root === null || root['ok'] !== true) {
        return [];
      }
      const raw: Object | undefined = root['tracks'];
      const items: Object[] = Array.isArray(raw) ? raw as Object[] : [];
      const tracks: ShareCaptionTrack[] = [];
      for (const itemRaw of items) {
        const item: Record<string, Object> | null = asRecord(itemRaw);
        if (item === null || asString(item['baseUrl']).length === 0) {
          continue;
        }
        const track: ShareCaptionTrack = new ShareCaptionTrack();
        track.languageCode = asString(item['languageCode']);
        track.displayName = asString(item['displayName']).length > 0 ?
          asString(item['displayName']) : track.languageCode;
        track.isAsr = item['isAsr'] === true;
        track.baseUrl = asString(item['baseUrl']);
        tracks.push(track);
      }
      if (tracks.length > 0) {
        logInfo(`[r958] subtitle platform=${platformKey} server=${ep.name} tracks=${tracks.length}`);
      }
      return tracks;
    };
    return await new Promise<ShareCaptionTrack[]>(
      (resolve: (v: ShareCaptionTrack[]) => void) => {
        let done: number = 0;
        let settled: boolean = false;
        for (const ep of endpoints) {
          const lane: ParseServerEndpoint = ep;
          one(lane).then((tracks: ShareCaptionTrack[]): void => {
            done++;
            if (!settled && tracks.length > 0) {
              settled = true;
              resolve(tracks);
            } else if (!settled && done >= endpoints.length) {
              settled = true;
              resolve([]);
            }
          }, (): void => {
            done++;
            if (!settled && done >= endpoints.length) {
              settled = true;
              resolve([]);
            }
          });
        }
      });
  }

  /** r958 网盘服务器竞速：四台 /parse-any + 本地并行，
   * 先出候选者胜；百度候选为 baidu:// 懒链接（本地登录取直链），
   * 夸克候选多为服务器已取的直链。localFn 为本地 Quark/Baidu resolve。 */
  static async resolveNetdiskRace(url: string, platformKey: string,
    localFn: () => Promise<PageMediaResult | null>):
    Promise<PageMediaResult | null> {
    const endpoints: ParseServerEndpoint[] =
      ServerParseFallback.endpointsFor(platformKey);
    const serverOne = async (ep: ParseServerEndpoint):
      Promise<PageMediaResult | null> => {
      const token: string = ServerParseFallback.tokenFor(ep);
      const headers: Record<string, string> = {
        'Content-Type': 'application/json'
      };
      if (token.length > 0) {
        headers['Authorization'] = `Bearer ${token}`;
      }
      let timerId: number = -1;
      const cap: Promise<null> = new Promise<null>(
        (resolve: (v: null) => void) => {
          timerId = setTimeout(() => resolve(null), 20000);
        });
      let resp: RawHttpResponse | null = null;
      try {
        resp = await Promise.race([
          HttpClient.fetchRaw(`${ep.base}/parse-any`, 'POST', headers,
            JSON.stringify({ url: url }), 0),
          cap
        ]);
      } catch (e) {
        return null;
      } finally {
        if (timerId !== -1) {
          clearTimeout(timerId);
        }
      }
      if (resp === null) {
        return null;
      }
      let root: Record<string, Object> | null = null;
      try {
        const text: string =
          new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
        root = asRecord(JSON.parse(text) as Object);
      } catch (e) {
        return null;
      }
      if (root === null || root['ok'] !== true) {
        logWarn(`[r958] netdisk platform=${platformKey} server=${ep.name} ok=false http=${resp.code}`);
        return null;
      }
      const result: PageMediaResult | null =
        ServerParseFallback.buildNetdiskResult(root, url, platformKey);
      if (result !== null) {
        logInfo(`[r958] netdisk platform=${platformKey} server=${ep.name} ok=true candidates=${result.candidates.length}`);
      }
      return result;
    };
    const lanes: Promise<PageMediaResult | null>[] = [];
    for (const ep of endpoints) {
      lanes.push(serverOne(ep));
    }
    lanes.push(localFn());
    return await new Promise<PageMediaResult | null>(
      (resolve: (v: PageMediaResult | null) => void) => {
        let done: number = 0;
        let settled: boolean = false;
        let noteResult: PageMediaResult | null = null;
        for (const lane of lanes) {
          lane.then((r: PageMediaResult | null): void => {
            done++;
            if (settled) {
              return;
            }
            if (r !== null && r.candidates.length > 0) {
              settled = true;
              resolve(r);
              return;
            }
            if (r !== null && r.noteText.length > 0 && noteResult === null) {
              noteResult = r;
            }
            if (done >= lanes.length) {
              settled = true;
              resolve(noteResult);
            }
          }, (): void => {
            done++;
            if (!settled && done >= lanes.length) {
              settled = true;
              resolve(noteResult);
            }
          });
        }
      });
  }

  private static buildNetdiskResult(root: Record<string, Object>,
    pageUrl: string, platformKey: string): PageMediaResult | null {
    const raw: Object | undefined = root['candidates'];
    const items: Object[] = Array.isArray(raw) ? raw as Object[] : [];
    const result: PageMediaResult = new PageMediaResult();
    result.pageUrl = pageUrl;
    result.title = platformKey === 'quark' ? '夸克网盘' :
      (platformKey === 'ali' ? '阿里云盘' : '百度网盘');
    const note: string = asString(root['note']).trim();
    if (note.length > 0 && (platformKey === 'baidu' || platformKey === 'ali')) {
      result.noteText = note;
    }
    for (const itemRaw of items) {
      const item: Record<string, Object> | null = asRecord(itemRaw);
      if (item === null) {
        continue;
      }
      const url: string = asString(item['url']);
      const name: string = asString(item['fileName']);
      if (url.length === 0 || name.length === 0) {
        continue;
      }
      const ext: string = asString(item['format']).toLowerCase();
      const size: number = asNumber(item['size']);
      const candidate: PageMediaCandidate = new PageMediaCandidate();
      candidate.url = url;
      // 百度懒链接本地注入用户原链接的提取码：服务器胜出时本地
      // session 可能没建，勾选下载靠它重建。提取码不经服务器
      // 回传、randsk 不下发；候选只在内存，建任务前换直链不落库
      if (platformKey === 'baidu' && url.startsWith('baidu://share/') &&
        url.indexOf('?pwd=') < 0) {
        const pm: RegExpExecArray | null = /[?&]pwd=([^&#]+)/.exec(pageUrl);
        if (pm !== null && pm[1].length > 0) {
          candidate.url = `${url}?pwd=${pm[1]}`;
        }
      }
      candidate.fileName = name;
      candidate.title = name;
      candidate.format = ext;
      candidate.estimatedBytes = size;
      candidate.sizeExact = size > 0;
      candidate.durationSec = asNumber(item['durationSec']);
      candidate.mainVideo = asString(item['kind']) === 'video';
      candidate.isAudio = asString(item['kind']) === 'audio';
      candidate.kind = asString(item['kind']) === 'file' ? '' :
        asString(item['kind']);
      candidate.referer = asString(item['referer']);
      const option: QualityOption = new QualityOption();
      option.key = `${result.candidates.length}`;
      option.groupKey = `${platformKey}:${result.candidates.length}`;
      option.estimatedBytes = size;
      option.label = asString(item['label']).length > 0 ?
        asString(item['label']) : name;
      option.subLabel = `${ext.length > 0 ? ext.toUpperCase() + ' · ' : ''}` +
        `${size > 0 ? formatSize(size) : '大小待下载时确认'}`;
      result.candidates.push(candidate);
      result.options.push(option);
    }
    return result.candidates.length > 0 ? result : null;
  }

  /** 服务器响应 → ShareParseResult（候选口径对齐本地各平台组装） */
  private static buildResult(root: Record<string, Object>,
    platformKey: string, relayBase: string = '',
    relayToken: string = ''): ShareParseResult | null {
    const isBili: boolean = platformKey === 'bilibili';
    const isYt: boolean = platformKey === 'youtube';
    const isGeneric: boolean = platformKey === 'generic';
    const extractorName: string = asString(root['extractor']).trim();
    // r933：斗鱼/虎牙直播服务器候选与抖音直播同口径透传
    const display: string = platformKey === 'douyin' ? '抖音' :
      platformKey === 'xhs' ? '小红书' :
      isBili ? 'B站' :
      platformKey === 'douyu' ? '斗鱼' :
      platformKey === 'huya' ? '虎牙' :
      isYt ? 'YouTube' :
      isGeneric ? (extractorName.length > 0 ? extractorName : '网页视频') :
      '推特';
    const fallbackTitle: string = platformKey === 'douyin' ? '抖音作品' :
      platformKey === 'xhs' ? '小红书笔记' :
      isBili ? 'B站视频' :
      platformKey === 'douyu' ? '斗鱼直播' :
      platformKey === 'huya' ? '虎牙直播' :
      isYt ? 'YouTube视频' : isGeneric ? '网页视频' : '推特推文';
    const defaultReferer: string = platformKey === 'douyin' ?
      'https://www.douyin.com/' :
      platformKey === 'xhs' ? 'https://www.xiaohongshu.com/' :
      isBili ? 'https://www.bilibili.com/' :
      platformKey === 'douyu' ? 'https://www.douyu.com/' :
      platformKey === 'huya' ? 'https://www.huya.com/' :
      isYt ? 'https://www.youtube.com/' :
      isGeneric ? asString(root['referer']) : 'https://x.com/';
    const title: string = asString(root['title']).trim().length > 0 ?
      asString(root['title']).trim() : fallbackTitle;
    const baseName: string = safeName(title, fallbackTitle);
    const candRaw: Object | undefined = root['candidates'];
    const items: Object[] = Array.isArray(candRaw) ? candRaw as Object[] : [];

    // 预数非实况视频个数，定「视频」还是「视频 N」标签口径；
    // B站另预数图片/音频个数，定「封面」与「音频」标签口径
    let plainVideoTotal: number = 0;
    let imageTotal: number = 0;
    let audioTotal: number = 0;
    for (const itemRaw of items) {
      const item: Record<string, Object> | null = asRecord(itemRaw);
      if (item === null) {
        continue;
      }
      const itemKind: string = asString(item['kind']);
      if (itemKind === 'video' &&
        asString(item['fileName']).indexOf('_live.') < 0) {
        plainVideoTotal++;
      } else if (itemKind === 'image') {
        imageTotal++;
      } else if (itemKind === 'audio') {
        audioTotal++;
      }
    }

    const result: ShareParseResult = new ShareParseResult();
    result.platform = display;
    result.title = title;
    result.referer = asString(root['referer']).length > 0 ?
      asString(root['referer']) : defaultReferer;
    const seen: Set<string> = new Set<string>();
    const usedNames: string[] = [];
    const heights: number[] = [];
    const groups: number[] = [];
    let imageIdx: number = 0;
    let plainVideoIdx: number = 0;
    let audioIdx: number = 0;
    let lastImage: ShareCandidate | null = null;
    let lastImageIdx: number = 0;
    for (const itemRaw of items) {
      const item: Record<string, Object> | null = asRecord(itemRaw);
      if (item === null) {
        continue;
      }
      const kind: string = asString(item['kind']);
      const url: string = asString(item['url']);
      // 抖音/小红书不要背景音乐（用户定），推特无音频候选：audio 不收；
      // 仅 B站收音频候选（DASH 分离音轨/纯音频，r929）
      if ((kind !== 'video' && kind !== 'image' &&
        !((isBili || isYt || isGeneric) && kind === 'audio')) ||
        !url.startsWith('http') || seen.has(url)) {
        continue;
      }
      seen.add(url);
      const serverName: string = asString(item['fileName']);
      const isLiveVideo: boolean = kind === 'video' &&
        serverName.indexOf('_live.') >= 0;
      // r931：抖音直播候选（服务器 liveStream 标记；旧服务器无标记
      // 时按 label「直播 」/文件名「抖音直播」兜底认）
      const serverLabel: string = asString(item['label']).trim();
      const isLiveStream: boolean = kind === 'video' &&
        (item['liveStream'] === true || serverLabel.startsWith('直播 ') ||
          serverName.startsWith('抖音直播') ||
          serverName.startsWith('斗鱼直播') ||
          serverName.startsWith('虎牙直播'));
      const fallbackExt: string = kind === 'video' ? 'mp4' :
        (kind === 'audio' ? 'm4a' : 'jpg');
      const format: string = asString(item['format']).length > 0 ?
        asString(item['format']) : extOfUrl(url, fallbackExt);
      // 扩展名只留字母数字，服务器 format 异常时不拼出带路径的文件名
      const ext: string = format.replace(/[^A-Za-z0-9]/g, '').length > 0 ?
        format.replace(/[^A-Za-z0-9]/g, '') : fallbackExt;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = kind;
      c.url = url;
      // 小红书图片换无水印原图：旧版解析台仍下发带水印展示图，
      // 候选进 App 时统一改写（与服务器/本地同口径，抠不到保持原样）
      if (platformKey === 'xhs' && kind === 'image') {
        const orig: string = ShareParser.xhsOriginalImageUrl(url);
        if (orig.length > 0) {
          c.url = orig;
        }
      }
      c.platform = display;
      c.referer = asString(item['referer']).length > 0 ?
        asString(item['referer']) : defaultReferer;
      c.thumbnailUrl = asString(item['thumbnail']).length > 0 ?
        asString(item['thumbnail']) :
        (asString(item['thumbnailUrl']).length > 0 ?
          asString(item['thumbnailUrl']) : asString(item['cover']));
      // r1041：通用站 HLS 候选标记（分片中转加速，仅此来源）
      if (isGeneric && kind === 'video' && !isLiveStream &&
        (ext === 'm3u8' ||
          url.split('?')[0].toLowerCase().endsWith('.m3u8'))) {
        c.genericHlsRelay = true;
      }
      // r1045：服务器候选宽高透传（B站竞速质量门控比最高档用，
      // 此前只拼标签没填字段，本地/服务器无法同口径比较）
      c.width = asNumber(item['width']);
      c.height = asNumber(item['height']);
      const size: number = asNumber(item['size']);
      if (size > 0) {
        c.sizeBytes = size;
        // 推特大小是码率×时长估算，展示带「约」且可被直链探测覆盖
        c.sizeEstimated = platformKey === 'twitter' ||
          item['sizeEstimated'] === true;
      }
      if (platformKey === 'douyin') {
        c.headers = ShareParser.DOUYIN_DL_HEADERS;
      }
      if (isBili || isYt || isGeneric) {
        // r929：B站候选附加字段——DASH 分离音频 audioUrl 透传派发层
        // （引擎下完视频拉音频合并，同 YouTube 分离流口径；audioSize
        // 为分离音频轨大小、size 为成品总大小，同 ShareCandidate 约定），
        // 服务器下发的 headers 过滤凭据类后透传（CDN 防盗链靠 referer，
        // 已在上方逐候选透传）
        const audioUrl: string = asString(item['audioUrl']).length > 0 ?
          asString(item['audioUrl']) : asString(item['audio_url']);
        if (kind === 'video' && audioUrl.startsWith('http')) {
          c.audioUrl = audioUrl;
          const audioSize: number = asNumber(item['audioSize']) > 0 ?
            asNumber(item['audioSize']) : asNumber(item['audio_size']);
          if (audioSize > 0) {
            c.audioSizeBytes = audioSize;
          }
        }
        c.headers = ServerParseFallback.safeHeadersJson(item['headers']);
        if (isYt && relayBase.length > 0 && relayToken.length > 0 &&
          (kind === 'video' || kind === 'audio')) {
          // r1025：googlevideo 直链绑解析出口 IP，手机直连 403（真机
          // 证实），改走解析胜出台 /relay 中转（同台出口才通）；
          // 音频轨同改，鉴权头随候选 headers 进任务（音频合并同头）。
          const ua: string =
            ServerParseFallback.headerValue(c.headers, 'User-Agent');
          const relayed: string =
            ServerParseFallback.ytRelayUrl(relayBase, c.url, ua);
          if (relayed !== c.url) {
            c.url = relayed;
            if (c.audioUrl.length > 0) {
              const relayedAudio: string =
                ServerParseFallback.ytRelayUrl(relayBase, c.audioUrl, ua);
              // 非 googlevideo 音频不带鉴权头去第三方，宁可无声合并失败
              c.audioUrl = relayedAudio !== c.audioUrl ? relayedAudio : '';
            }
            c.headers = ServerParseFallback.withAuthHeader(c.headers,
              relayToken);
          }
          logInfo(`[r1025] youtube relay via=${relayBase} kind=${kind}`);
        }
      }
      if (isLiveStream) {
        // r933：直播直链统一 https（虎牙/抖音明文 FLV 鸿蒙端 0B，
        // 服务器已升、旧缓存候选在此兜底；斗鱼同口径）
        if (c.url.startsWith('http://')) {
          c.url = 'https://' + c.url.substring(7);
        }
        // r931：直播四档同一路流不同画质，透传服务器档位标签
        // （此前被「视频 N」覆盖、看不出档位），不探大小
        c.liveStream = true;
        c.sizeBytes = 0;
        c.sizeEstimated = false;
        c.label = serverLabel.length > 0 ? serverLabel : '直播';
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          `${baseName}.flv`, usedNames);
      } else if (kind === 'image') {
        imageIdx++;
        // B站单张图片即视频封面，标「封面」；多图仍「图片 N」
        c.label = (isBili || isYt || isGeneric) && imageTotal === 1 ?
          '封面' : `图片 ${imageIdx}`;
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          ((isBili || isYt || isGeneric) && imageTotal === 1 ?
            `${baseName}_cover.${ext}` :
            `${baseName}_${imageIdx}.${format}`), usedNames);
        lastImage = c;
        lastImageIdx = imageIdx;
      } else if (kind === 'audio') {
        audioIdx++;
        c.label = audioTotal > 1 ? `音频 ${audioIdx}` : '音频';
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          (audioTotal > 1 ? `${baseName}_audio_${audioIdx}.${ext}` :
            `${baseName}_audio.${ext}`), usedNames);
      } else if (isLiveVideo) {
        // 实况配对：与紧邻的上一张静图同序号、同主名，标 isLive
        c.isLive = true;
        if (lastImage !== null) {
          lastImage.isLive = true;
          c.label = `视频 ${lastImageIdx}`;
          const dot: number = lastImage.fileName.lastIndexOf('.');
          const stem: string = dot > 0 ?
            lastImage.fileName.substring(0, dot) : lastImage.fileName;
          c.fileName = dedupeFileName(`${stem}.mp4`, usedNames);
        } else {
          c.label = '视频';
          c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
            `${baseName}_live.mp4`, usedNames);
        }
      } else {
        plainVideoIdx++;
        const height: number = asNumber(item['height']);
        if ((isYt || isGeneric) && serverLabel.length > 0) {
          // r1024：YouTube 服务器档位标签（1080p60/720p 单文件）原样透传；
          // r1038 通用站 yt-dlp 档位标签（1080p 等）同口径
          c.label = serverLabel;
        } else if (isBili && height > 0) {
          // B站多档是同一视频的画质变体，标画质不标序号
          c.label = `视频 ${Math.round(height)}P`;
        } else {
          c.label = plainVideoTotal > 1 && platformKey !== 'twitter' ?
            `视频 ${plainVideoIdx}` : '视频';
        }
        c.fileName = dedupeFileName(serverName.length > 0 ? serverName :
          (isBili ? (height > 0 ? `${baseName}_${Math.round(height)}P.${ext}` :
            `${baseName}.${ext}`) : `${baseName}.mp4`), usedNames);
      }
      // r929：服务器 note（如 DASH 分离说明）附到标签尾，用户勾选前可见
      const note: string = asString(item['note']).trim();
      const cloudLabel: string | undefined =
        CloudConfig.get().candidateLabels[c.kind];
      if (cloudLabel !== undefined && cloudLabel.length > 0 &&
        c.label.startsWith(c.kind === 'video' ? '视频' :
          (c.kind === 'image' ? '图片' : '音频'))) {
        c.label = c.label.replace(/^(视频|图片|音频)/, cloudLabel);
      }
      if (note.length > 0) {
        c.label = `${c.label} · ${note.substring(0, 30)}`;
      }
      result.candidates.push(c);
      heights.push(asNumber(item['height']));
      groups.push(asNumber(item['group']));
    }
    if (result.candidates.length === 0) {
      return null;
    }
    // r1024：YouTube 服务器字幕轨透传（同本地 player captions 口径）
    const capRaw: Object | undefined = root['captions'];
    if (Array.isArray(capRaw)) {
      for (const capItem of capRaw as Object[]) {
        const cap: Record<string, Object> | null = asRecord(capItem);
        if (cap === null || !asString(cap['baseUrl']).startsWith('http')) {
          continue;
        }
        const track: ShareCaptionTrack = new ShareCaptionTrack();
        track.languageCode = asString(cap['languageCode']);
        track.displayName = asString(cap['displayName']).length > 0 ?
          asString(cap['displayName']) : track.languageCode;
        track.isAsr = cap['isAsr'] === true;
        track.baseUrl = asString(cap['baseUrl']);
        result.captions.push(track);
      }
    }
    if (platformKey === 'twitter') {
      ServerParseFallback.applyTwitterGroups(result, heights, baseName);
    }
    if (isYt || isGeneric) {
      // 多档同一视频分组折叠（同本地口径），默认最高档；
      // r1038 通用站按服务器 group（多条目各一组）折叠
      const topGroups: Set<number> = new Set<number>();
      for (let i: number = 0; i < result.candidates.length; i++) {
        const c: ShareCandidate = result.candidates[i];
        if (c.kind === 'video') {
          const g: number = isGeneric ? groups[i] : 0;
          c.twGroup = g;
          c.twTop = !topGroups.has(g);
          topGroups.add(g);
        }
      }
    }
    return result;
  }

  /** r1025：googlevideo 直链 → 解析台中转地址（非 googlevideo 原样） */
  private static ytRelayUrl(base: string, url: string, ua: string): string {
    if (!/^https:\/\/[^/?#]*\.googlevideo\.com\//i.test(url)) {
      return url;
    }
    const uaPart: string = ua.length > 0 ?
      `&ua=${encodeURIComponent(ua)}` : '';
    return `${base}/relay?u=${encodeURIComponent(url)}${uaPart}`;
  }

  private static headerValue(headersJson: string, name: string): string {
    if (headersJson.length === 0) {
      return '';
    }
    try {
      const rec: Record<string, Object> | null =
        asRecord(JSON.parse(headersJson) as Object);
      if (rec === null) {
        return '';
      }
      for (const k of Object.keys(rec)) {
        if (k.toLowerCase() === name.toLowerCase() &&
          typeof rec[k] === 'string') {
          return rec[k] as string;
        }
      }
    } catch (e) {
      return '';
    }
    return '';
  }

  private static withAuthHeader(headersJson: string,
    token: string): string {
    let rec: Record<string, string> = {};
    if (headersJson.length > 0) {
      try {
        const parsed: Record<string, Object> | null =
          asRecord(JSON.parse(headersJson) as Object);
        if (parsed !== null) {
          for (const k of Object.keys(parsed)) {
            if (typeof parsed[k] === 'string') {
              rec[k] = parsed[k] as string;
            }
          }
        }
      } catch (e) {
        rec = {};
      }
    }
    rec['Authorization'] = `Bearer ${token}`;
    return JSON.stringify(rec);
  }

  /**
   * 服务器候选 headers（对象或 JSON 字符串）→ 候选 headers JSON：
   * 只留字符串值的非敏感头（Cookie/Authorization 等凭据类一律剥掉，
   * 同 SniffRuleManager extraHeaders 口径），无可用头返回空串。
   */
  private static safeHeadersJson(raw: Object | undefined): string {
    let rec: Record<string, Object> | null = asRecord(raw);
    if (rec === null && typeof raw === 'string' && (raw as string).length > 0) {
      try {
        rec = asRecord(JSON.parse(raw as string) as Object);
      } catch (e) {
        rec = null;
      }
    }
    if (rec === null) {
      return '';
    }
    const kept: Record<string, string> = {};
    for (const k of Object.keys(rec)) {
      const v: Object = rec[k];
      if (typeof v === 'string' && k.length <= 128 &&
        (v as string).length <= 1024 &&
        !isSensitiveHeaderName(k.trim().toLowerCase())) {
        kept[k] = v as string;
      }
    }
    return Object.keys(kept).length > 0 ? JSON.stringify(kept) : '';
  }

  /**
   * 推特变体分组恢复：服务器候选视频在前、同媒体变体按码率
   * （高度）降序相邻下发，但不带媒体分组。高度回升（>= 上一
   * 变体）即新媒体一组；组首标 twTop，标签/文件名对齐本地
   * twitterResultFromData 口径（最高档纯标题、多档带画质后缀、
   * 多视频带序号）。
   */
  private static applyTwitterGroups(result: ShareParseResult, heights: number[],
    baseName: string): void {
    const groupOf: number[] = [];
    let group: number = 0;
    let prevHeight: number = 0;
    for (let i: number = 0; i < result.candidates.length; i++) {
      const c: ShareCandidate = result.candidates[i];
      if (c.kind !== 'video') {
        groupOf.push(-1);
        continue;
      }
      const h: number = heights[i];
      if (group === 0 || (h > 0 && prevHeight > 0 && h >= prevHeight)) {
        group++;
      }
      groupOf.push(group);
      if (h > 0) {
        prevHeight = h;
      }
    }
    const groupSizes: Map<number, number> = new Map<number, number>();
    for (const g of groupOf) {
      if (g > 0) {
        groupSizes.set(g, (groupSizes.get(g) ?? 0) + 1);
      }
    }
    const usedNames: string[] = [];
    const seenGroup: Set<number> = new Set<number>();
    for (let i: number = 0; i < result.candidates.length; i++) {
      const c: ShareCandidate = result.candidates[i];
      if (c.kind !== 'video') {
        c.fileName = dedupeFileName(c.fileName, usedNames);
        continue;
      }
      const g: number = groupOf[i];
      const isTop: boolean = !seenGroup.has(g);
      seenGroup.add(g);
      c.twGroup = g;
      c.twTop = isTop;
      const h: number = heights[i];
      const q: string = h > 0 ? `${Math.round(h)}P` : '';
      let label: string = group > 1 ? `视频 ${g}` : '视频';
      if (q.length > 0) {
        label += ` ${q}`;
      }
      if (isTop && (groupSizes.get(g) ?? 0) > 1) {
        label += ' ★';
      }
      c.label = label;
      let fileName: string;
      if (isTop) {
        fileName = group > 1 ? `${baseName}_${g}.mp4` : `${baseName}.mp4`;
      } else {
        const suffix: string = q.length > 0 ? q : `${g}`;
        fileName = group > 1 ? `${baseName}_${g}-${suffix}.mp4` :
          `${baseName}-${suffix}.mp4`;
      }
      c.fileName = dedupeFileName(fileName, usedNames);
    }
  }
}
