/**
 * 广告拦截器（原创实现）
 * 对应原 1DM 的广告拦截（assets/adblocker/ 的 uBlock 风格规则 + 域名拦截 + 白名单 + 弹窗拦截）。
 * 鸿蒙上用 Web 的 onInterceptRequest 做域名级拦截：请求地址的域名命中内置/自定义拦截规则
 * 且当前站不在白名单里，就返回空响应（广告资源加载不到）；弹窗拦截靠注入脚本封掉 window.open。
 * 内置规则是常见的广告/追踪域名清单（EasyList/AdGuard 类公开规则里常见的域名），
 * 用户可在设置里加自定义规则和白名单。
 */
import preferences from '@ohos.data.preferences';
import { SettingsStore } from './SettingsStore';
import { FilterSourceStore } from './FilterSourceStore';
import { SiteSettingsStore, SiteSettings } from './SiteSettingsStore';
import { FilterEngine, RedirectResources, FilterMatch, ResourceType } from './FilterEngine';
import { logInfo } from '../utils/Logger';

/** 内置拦截域名（广告/追踪服务常见域名，子域名也命中） */
const BUILTIN_BLOCKED_DOMAINS: string[] = [
  'doubleclick.net', 'googlesyndication.com', 'googleadservices.com', 'google-analytics.com',
  'googletagmanager.com', 'googletagservices.com', 'adservice.google.com', 'ads.google.com',
  'pagead2.googlesyndication.com', 'tpc.googlesyndication.com', 'adsense.google.com',
  'amazon-adsystem.com', 'ads.yahoo.com', 'ads.yandex.ru', 'yandexadexchange.net',
  'connect.facebook.net', 'graph.facebook.com',
  'ads.twitter.com', 'analytics.twitter.com', 'ads.linkedin.com',
  'scorecardresearch.com', 'quantserve.com', 'hotjar.com', 'mixpanel.com',
  'segment.com', 'amplitude.com', 'fullstory.com', 'crazyegg.com',
  'adnxs.com', 'adsrvr.org', 'criteo.com', 'criteo.net', 'outbrain.com',
  'taboola.com', 'mgid.com', 'revcontent.com', 'zemanta.com',
  'popads.net', 'popcash.net', 'adcash.com', 'propellerads.com',
  'exoclick.com', 'trafficjunky.com', 'juicyads.com', 'adsterra.com',
  'a-ads.com', 'coinzilla.com', 'bitmedia.io', 'adbit.co',
  'adskeeper.com', 'advertising.com', 'smartadserver.com', 'pubmatic.com',
  'rubiconproject.com', 'openx.net', 'moatads.com', 'adsafeprotected.com',
  'adcolony.com', 'unityads.unity3d.com', 'applovin.com',
  'vungle.com', 'ironsrc.com', 'chartboost.com', 'tapjoy.com',
  'flurry.com', 'appsflyer.com', 'adjust.com', 'branch.io',
  'onesignal.com', 'pushwoosh.com', 'cleverpush.com',
  '2mdn.net', 'adsystem.com', 'adform.net', 'adnxs.net',
  'liadm.com', 'mathtag.com', 'bluekai.com', 'rlcdn.com',
  'demdex.net', 'everesttech.net', 'krxd.net', 'contextweb.com',
  'simpli.fi', 'bidswitch.net', 'smaato.com', 'inmobi.com',
  'leadbolt.com', 'airpush.com', 'startapp.com', 'appnext.com'
];

/**
 * 站点“基础资源 CDN”白名单：这些域承载门户/搜索/视频站的 CSS/JS/图片骨架，
 * 被规则源误杀会让整站样式与脚本全挂（实机日志里百度 ms.bdstatic.com 的 css/js 被拦，
 * 页面直接白板 + 一堆 ERR_FAILED）。它们确实也会挂广告，但拦了代价更大。
 */
const BUILTIN_ALLOW_DOMAINS: string[] = [
  'bdstatic.com', 'bcebos.com', 'bdimg.com', 'bdurl.net',
  'gtimg.com', 'qpic.cn', 'myqcloud.com', 'tencent-cloud.com',
  'alicdn.com', 'aliyun.com', 'taobao.com', 'tmall.com',
  'byteimg.com', 'pstatp.com', 'bytednsdoc.com', 'bytecdn.cn',
  'sinaimg.cn', 'weibo.com', 'sina.com.cn', 'zhimg.com', 'hdslb.com',
  'gstatic.com', 'googleusercontent.com', 'ggpht.com'
];

/** 白名单 Set（与拦截表同样的“查 host 及各级父域”逻辑） */
const ALLOW_SET: Set<string> = new Set<string>();
for (const d of BUILTIN_ALLOW_DOMAINS) {
  ALLOW_SET.add(d);
}

const PREFS_NAME = 'onedm_lite_adblock';

/** 拦截统计（本次启动） */
export interface AdBlockStats {
  blockedCount: number;
  blockedDomains: string[];
}

export class AdBlocker {
  private static instance: AdBlocker | null = null;
  private prefs: preferences.Preferences | null = null;
  /** 用户自定义拦截域名 */
  customBlockedDomains: string[] = [];
  private blockedCount: number = 0;
  private blockedDomains: Set<string> = new Set<string>();
  /** r197：uBlock 风格过滤引擎（原版 AdBlock 三引擎的等价实现：订阅+手动+临时走同一个引擎查） */
  private engine: FilterEngine = new FilterEngine();
  private engineBuilt: boolean = false;

  static getInstance(): AdBlocker {
    if (!AdBlocker.instance) {
      AdBlocker.instance = new AdBlocker();
    }
    return AdBlocker.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('custom_blocked', '[]')) as string;
      const arr = JSON.parse(text) as string[];
      this.customBlockedDomains = Array.isArray(arr) ? arr : [];
    } catch (e) {
      this.customBlockedDomains = [];
    }
    this.rebuildEngine();
    logInfo(`AdBlocker 初始化完成，内置规则 ${BUILTIN_BLOCKED_DOMAINS.length} 条，自定义 ${this.customBlockedDomains.length} 条`);
  }

  /**
   * r197：重建过滤引擎（幂等，随时可调）。
   * 规则来源（按原版三引擎的查表顺序合并进一个引擎，例外规则在引擎内优先）：
   * 内置域名 → ||域名^；用户自定义域名 → ||域名^；手动规则原文；已启用订阅源的规则原文。
   * hosts 拦截不进引擎（它是单独的域名集，由 checkRequest 另行查）。
   */
  rebuildEngine(): void {
    const next: FilterEngine = new FilterEngine();
    const lines: string[] = [];
    for (const d of BUILTIN_BLOCKED_DOMAINS) {
      lines.push(`||${d}^`);
    }
    for (const d of this.customBlockedDomains) {
      const clean: string = d.toLowerCase().trim();
      if (clean.length > 0) {
        lines.push(`||${clean}^`);
      }
    }
    for (const r of FilterSourceStore.getInstance().getManualRules()) {
      lines.push(r);
    }
    for (const r of FilterSourceStore.getInstance().getEnabledRules()) {
      lines.push(r);
    }
    next.addText(lines.join('\n'));
    this.engine = next;
    this.engineBuilt = true;
  }

  private ensureEngine(): void {
    if (!this.engineBuilt) {
      this.rebuildEngine();
    }
  }

  async save(): Promise<void> {
    this.rebuildEngine();
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('custom_blocked', JSON.stringify(this.customBlockedDomains));
    await this.prefs.flush();
  }

  /**
   * host 是否命中规则集：依次查 example.com、com 这类父域，
   * 命中任意一级就算命中（等价于原来的 endsWith 判断，但只查几次）。
   */
  private static matchesSet(host: string, set: Set<string>): boolean {
    let rest: string = host;
    while (rest.length > 0) {
      if (set.has(rest)) {
        return true;
      }
      const dot: number = rest.indexOf('.');
      if (dot < 0) {
        return false;
      }
      rest = rest.substring(dot + 1);
    }
    return false;
  }

  /**
   * r197：按原版逻辑判定一个请求（导航或子资源）的处置。
   * 豁免（原版没有“同站豁免”——引擎的规则精度足够，删掉了；同站广告域也该拦）：
   * 总开关关 / 当前页在白名单 / 媒体流 / Cloudflare 验证流量 / 基础资源 CDN 白名单。
   * 然后查 hosts，再查过滤引擎（例外规则优先，$redirect 返回 redirect）。
   * 返回 null = 不拦（放行）。
   */
  checkRequest(requestUrl: string, pageUrl: string, resourceType: ResourceType): FilterMatch | null {
    const settings: SettingsStore = SettingsStore.getInstance();
    // r372 开关普查：本站设置的“广告拦截”三态此前无人消费（这里只看全局开关
    // 与白名单，本站设了关也照拦、全局关着本站设开也不拦）。接上：本站显式关
    // → 本站不拦；本站显式开 → 全局关着也拦；跟随全局（null）→ 看全局开关。
    // 白名单是用户显式的放行名单，仍优先于本站开。
    let siteAdblock: boolean | null = null;
    if (pageUrl.length > 0) {
      try {
        const site: SiteSettings | null = SiteSettingsStore.getInstance().getForUrl(pageUrl);
        siteAdblock = site ? site.adblock : null;
      } catch (e) {
        // 忽略，按跟随全局走
      }
    }
    if (siteAdblock === false) {
      return null;
    }
    if (siteAdblock === null && !settings.adblockEnabled) {
      return null;
    }
    if (pageUrl.length > 0 && settings.isWhitelisted(pageUrl)) {
      return null;
    }
    const host: string = AdBlocker.hostOf(requestUrl);
    if (host.length === 0) {
      return null;
    }
    // 媒体流永远不拦：规则源里偶尔把视频域名当广告域（拦掉就是播放器黑屏、下载 0 字节），
    // 而广告本来也很少是 .m3u8/.ts 这种分片地址。
    if (/\.(m3u8|mp4|ts|m4s|mp3|m4a|aac|webm|flv|mov)(\?|#|$)/i.test(requestUrl)) {
      return null;
    }
    // Cloudflare 的人机验证流量永远不拦：拦了验证脚本/挑战页，站点就永远停在“Just a moment…”，
    // 页面进不去（用户订阅的规则源里常把 challenges.cloudflare.com 当追踪域名拦掉）。
    const lowerUrl: string = requestUrl.toLowerCase();
    if (lowerUrl.includes('/cdn-cgi/') || host === 'challenges.cloudflare.com' ||
      host === 'cloudflare.com' || host.endsWith('.cloudflare.com')) {
      return null;
    }
    // 基础资源 CDN 白名单：拦了会把门户/搜索站的 css/js 一起打掉，整页白板
    if (AdBlocker.matchesSet(host, ALLOW_SET)) {
      return null;
    }
    // hosts 拦截（单独的域名集，不进引擎）
    if (FilterSourceStore.getInstance().isHostBlocked(host)) {
      this.recordBlocked(host);
      return { action: 'block', redirect: '' };
    }
    // 过滤引擎（内置+自定义+手动+订阅规则，例外优先）
    this.ensureEngine();
    const m: FilterMatch | null = this.engine.match(requestUrl, pageUrl, resourceType);
    if (m) {
      if (m.action === 'block' || m.action === 'redirect') {
        this.recordBlocked(host);
      }
      return m;
    }
    return null;
  }

  /** 某请求地址是否应被拦截（导航门调用；子资源走 checkRequest 拿 redirect 细节） */
  shouldBlock(requestUrl: string, pageUrl: string): boolean {
    const m: FilterMatch | null = this.checkRequest(requestUrl, pageUrl, 'document');
    return m !== null && m.action !== 'allow';
  }

  /** $redirect 规则的替换响应（原版 assets/adblocker/ 的同名资源） */
  static redirectResponse(name: string): WebResourceResponse | null {
    const res: [ArrayBuffer, string] | null = RedirectResources.resolve(name);
    if (!res) {
      return null;
    }
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseData(res[0]);
    response.setResponseCode(200);
    response.setResponseMimeType(res[1]);
    response.setResponseEncoding('utf-8');
    return response;
  }

  /** 构造一个空响应（拦截时返回，广告资源加载不到） */
  static emptyResponse(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseData(new ArrayBuffer(0));
    response.setResponseCode(200);
    response.setResponseMimeType('text/plain');
    response.setResponseEncoding('utf-8');
    return response;
  }

  /** 弹窗拦截注入脚本（封掉 window.open，只允许用户手势触发的打开） */
  static get popupBlockScript(): string {
    return `(function () {
  if (window.__onedmPopupBlocked) return;
  window.__onedmPopupBlocked = true;
  var origOpen = window.open;
  function regDomain(h) {
    var parts = (h || '').toLowerCase().split('.');
    if (parts.length <= 2) return h.toLowerCase();
    return parts.slice(-2).join('.');
  }
  window.open = function (url) {
    try {
      // 只放行明确由用户点击触发、且同站的打开；跨站弹窗（点播放跳广告站）一律拦掉。
      // 以前只认手势不认域，点播放本身就是一次点击，广告借着手势放行了。
      var e = window.event;
      if (e && (e.type === 'click' || e.type === 'touchend') && url) {
        var a = document.createElement('a');
        a.href = String(url);
        if (regDomain(a.hostname) === regDomain(location.hostname)) {
          return origOpen.apply(this, arguments);
        }
      }
    } catch (err) {}
    return null;
  };
})();`;
  }

  getStats(): AdBlockStats {
    return {
      blockedCount: this.blockedCount,
      blockedDomains: Array.from(this.blockedDomains).slice(0, 20)
    };
  }

  private recordBlocked(host: string): void {
    this.blockedCount++;
    this.blockedDomains.add(host);
  }

  private static hostOf(url: string): string {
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
}
