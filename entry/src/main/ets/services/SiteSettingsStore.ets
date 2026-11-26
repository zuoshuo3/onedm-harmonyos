/**
 * 按站点设置（原创实现）
 * 对应原 1DM 的 WebSiteSettingsActivity / WebsiteSettingsListActivity：
 * 每个网站可以单独设：广告拦截开/关、桌面模式、JavaScript 开/关、自定义 UA。
 * 没单独设过的站走全局设置。存在偏好里，按域名匹配（子域名继承主域名设置）。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_site_settings';

/** 一个站点的设置（null 的字段表示“跟随全局”） */
export class SiteSettings {
  domain: string = '';
  /** 广告拦截：true 开，false 关，null 跟随全局 */
  adblock: boolean | null = null;
  /** 桌面模式：true 桌面，false 移动，null 跟随全局 */
  desktopMode: boolean | null = null;
  /** JavaScript：true 开，false 关，null 跟随全局 */
  javascript: boolean | null = null;
  /** 自定义 UA（空 = 跟随全局） */
  userAgent: string = '';
  /** 弹窗拦截 */
  popupBlock: boolean | null = null;
  /** 捕获音视频（嗅探）：false = 本站不抓 */
  captureAudioVideo: boolean | null = null;
  /** 屏蔽整个网站：true = 打开本站直接拦截 */
  blockWebsite: boolean | null = null;
  /** 强制允许缩放 */
  forceZoom: boolean | null = null;
  /** 强制允许文本选择复制 */
  forceTextSelection: boolean | null = null;
  /** 强制允许右键菜单 */
  forceContextMenu: boolean | null = null;
  /** 省流量 */
  saveData: boolean | null = null;
  /** 忽略 SSL 错误（鸿蒙 Web 不支持忽略，本项只记录，不生效） */
  ignoreSslErrors: boolean | null = null;
  /** 发送 Do Not Track */
  doNotTrack: boolean | null = null;
  /** 移除识别头（Referer 等） */
  removeIdentifyingHeaders: boolean | null = null;
  /** 第三方 Cookie */
  thirdPartyCookies: boolean | null = null;

  constructor(domain: string) {
    this.domain = domain;
  }
}

/** 序列化用的站点设置（存偏好时用） */
export interface SiteSettingsJson {
  adblock: boolean | null;
  desktopMode: boolean | null;
  javascript: boolean | null;
  userAgent: string | null;
  popupBlock: boolean | null;
  captureAudioVideo: boolean | null;
  blockWebsite: boolean | null;
  forceZoom: boolean | null;
  forceTextSelection: boolean | null;
  forceContextMenu: boolean | null;
  saveData: boolean | null;
  ignoreSslErrors: boolean | null;
  doNotTrack: boolean | null;
  removeIdentifyingHeaders: boolean | null;
  thirdPartyCookies: boolean | null;
}

export class SiteSettingsStore {
  private static instance: SiteSettingsStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private settings: Map<string, SiteSettings> = new Map<string, SiteSettings>();

  static getInstance(): SiteSettingsStore {
    if (!SiteSettingsStore.instance) {
      SiteSettingsStore.instance = new SiteSettingsStore();
    }
    return SiteSettingsStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('sites', '{}')) as string;
      const obj = JSON.parse(text) as Record<string, Record<string, string | boolean | null>>;
      this.settings.clear();
      for (const domain of Object.keys(obj)) {
        const o = obj[domain];
        const s: SiteSettings = new SiteSettings(domain);
        s.adblock = (o.adblock ?? null) as boolean | null;
        s.desktopMode = (o.desktopMode ?? null) as boolean | null;
        s.javascript = (o.javascript ?? null) as boolean | null;
        s.userAgent = (o.userAgent ?? '') as string;
        s.popupBlock = (o.popupBlock ?? null) as boolean | null;
        s.captureAudioVideo = (o.captureAudioVideo ?? null) as boolean | null;
        s.blockWebsite = (o.blockWebsite ?? null) as boolean | null;
        s.forceZoom = (o.forceZoom ?? null) as boolean | null;
        s.forceTextSelection = (o.forceTextSelection ?? null) as boolean | null;
        s.forceContextMenu = (o.forceContextMenu ?? null) as boolean | null;
        s.saveData = (o.saveData ?? null) as boolean | null;
        s.ignoreSslErrors = (o.ignoreSslErrors ?? null) as boolean | null;
        s.doNotTrack = (o.doNotTrack ?? null) as boolean | null;
        s.removeIdentifyingHeaders = (o.removeIdentifyingHeaders ?? null) as boolean | null;
        s.thirdPartyCookies = (o.thirdPartyCookies ?? null) as boolean | null;
        this.settings.set(domain, s);
      }
    } catch (e) {
      this.settings.clear();
    }
    logInfo(`SiteSettingsStore 初始化完成，${this.settings.size} 个站点有单独设置`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    const obj: Record<string, SiteSettingsJson> = {};
    this.settings.forEach((s: SiteSettings, domain: string) => {
      const item: SiteSettingsJson = {
        adblock: s.adblock, desktopMode: s.desktopMode,
        javascript: s.javascript, userAgent: s.userAgent,
        popupBlock: s.popupBlock, captureAudioVideo: s.captureAudioVideo,
        blockWebsite: s.blockWebsite, forceZoom: s.forceZoom,
        forceTextSelection: s.forceTextSelection, forceContextMenu: s.forceContextMenu,
        saveData: s.saveData, ignoreSslErrors: s.ignoreSslErrors,
        doNotTrack: s.doNotTrack, removeIdentifyingHeaders: s.removeIdentifyingHeaders,
        thirdPartyCookies: s.thirdPartyCookies
      };
      obj[domain] = item;
    });
    await this.prefs.put('sites', JSON.stringify(obj));
    await this.prefs.flush();
  }

  /** 取某地址的站点设置（按域名匹配，子域名继承主域名） */
  getForUrl(url: string): SiteSettings | null {
    const host: string = SiteSettingsStore.hostOf(url);
    if (host.length === 0) {
      return null;
    }
    if (this.settings.has(host)) {
      return this.settings.get(host) ?? null;
    }
    // 子域名继承：a.b.example.com 继承 example.com 的设置
    const parts: string[] = host.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      const parent: string = parts.slice(i).join('.');
      if (this.settings.has(parent)) {
        return this.settings.get(parent) ?? null;
      }
    }
    return null;
  }

  /** 取或新建某域名的站点设置 */
  getOrCreate(domain: string): SiteSettings {
    let s: SiteSettings | undefined = this.settings.get(domain);
    if (!s) {
      s = new SiteSettings(domain);
      this.settings.set(domain, s);
    }
    return s;
  }

  async set(domain: string, settings: SiteSettings): Promise<void> {
    this.settings.set(domain, settings);
    await this.save();
  }

  async remove(domain: string): Promise<void> {
    this.settings.delete(domain);
    await this.save();
  }

  getAll(): SiteSettings[] {
    return Array.from(this.settings.values());
  }

  static hostOf(url: string): string {
    try {
      const parts: string[] = url.split('/');
      return parts.length >= 3 ? parts[2].split(':')[0].toLowerCase() : '';
    } catch (e) {
      return '';
    }
  }
}
