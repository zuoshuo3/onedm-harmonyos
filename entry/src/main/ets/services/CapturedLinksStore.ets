/**
 * 已捕获链接库（原创实现）
 * 对应原 1DM 的“Captured links”：浏览器嗅探到的全部视频/媒体地址，持久化保存，
 * 随时可以在“已捕获链接”页里查看、下载或清理。换页面也不丢，应用重启也不丢。
 *
 * r583：同一视频的签名地址会随刷新变化，旧签名过期后下载必 403。按 mediaKey
 * （host + 去 query 的 path）对清单/单文件去重：同一视频只留最新捕获的地址，
 * 并记录失败次数，过期候选可在页面上提示“回源页重抓”。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';
import { hostOf } from '../utils/UrlUtils';

const PREFS_NAME = 'onedm_lite_captured';

/** 一条已捕获的链接 */
export class CapturedLink {
  url: string = '';
  pageUrl: string = '';
  /** m3u8 / video */
  type: string = '';
  /** 捕获时间（毫秒时间戳） */
  capturedAt: number = 0;
  /** 页面原请求头（JSON） */
  headersJson: string = '';
  /** 嗅探到的 m3u8 清单正文 */
  playlistText: string = '';
  /** 归一化媒体键（host + path，去 query），用于签名刷新去重 */
  mediaKey: string = '';
  /** 最近一次下载成功时间（毫秒），0 表示未验证 */
  lastSuccessAt: number = 0;
  /** 连续失败次数（下载 403/过期时累加） */
  failureCount: number = 0;

  constructor(url: string, pageUrl: string, type: string, headersJson: string = '', playlistText: string = '') {
    this.url = url;
    this.pageUrl = pageUrl;
    this.type = type;
    this.capturedAt = Date.now();
    this.headersJson = headersJson;
    this.playlistText = playlistText;
    this.mediaKey = CapturedLinksStore.mediaKeyOf(url);
  }
}

const MAX_STORED = 200;
/** 签名地址大致存活时间：超过 6 小时且从未验证成功的，标为“疑似过期” */
const EXPIRE_HINT_MS = 6 * 60 * 60 * 1000;
/** 连续失败达到这个次数，标为“疑似过期” */
const EXPIRE_FAIL_COUNT = 2;

export class CapturedLinksStore {
  private static instance: CapturedLinksStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private links: CapturedLink[] = [];

  static getInstance(): CapturedLinksStore {
    if (!CapturedLinksStore.instance) {
      CapturedLinksStore.instance = new CapturedLinksStore();
    }
    return CapturedLinksStore.instance;
  }

  /**
   * 归一化媒体键：host + 去 query 的 pathname。
   * 只对“清单/单文件”有意义；分片路径（a0.ts 之类）返回空串，表示不去重。
   */
  static mediaKeyOf(url: string): string {
    const raw: string = (url ?? '').trim();
    if (raw.length === 0) {
      return '';
    }
    const noQuery: string = raw.split('?')[0].split('#')[0];
    const lower: string = noQuery.toLowerCase();
    // 清单/单文件才做签名去重；分片（末尾纯编号或 /seg123.ts）不合并
    if (!/\.(m3u8|mpd|mp4|webm|mov)(\?|#|$)/i.test(noQuery)) {
      return '';
    }
    const host: string = hostOf(raw);
    if (host.length === 0) {
      return '';
    }
    return `${host}${noQuery.substring(noQuery.indexOf(host) + host.length)}`;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('links', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string | number>>;
      this.links = Array.isArray(arr)
        ? arr.map((o) => {
          const l: CapturedLink = new CapturedLink(
            (o.url ?? '') as string, (o.pageUrl ?? '') as string, (o.type ?? '') as string,
            (o.headersJson ?? '') as string, (o.playlistText ?? '') as string);
          l.capturedAt = (o.capturedAt ?? 0) as number;
          l.mediaKey = (o.mediaKey ?? CapturedLinksStore.mediaKeyOf(l.url)) as string;
          l.lastSuccessAt = (o.lastSuccessAt ?? 0) as number;
          l.failureCount = (o.failureCount ?? 0) as number;
          return l;
        })
        : [];
    } catch (e) {
      this.links = [];
    }
    logInfo(`CapturedLinksStore 初始化完成，已存 ${this.links.length} 条`);
  }

  /** r577：保存合并——嗅探密集时每条 add 都全量 JSON 序列化 200 条 + flush，
   * 在浏览滚动期抢主线程。改 800ms 窗口合并落盘，内存数据即时可用，
   * 进程被杀最多丢最后一窗的捕获记录（可接受）。 */
  private saveTimer: number = -1;

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    if (this.saveTimer !== -1) {
      return;
    }
    this.saveTimer = setTimeout(() => {
      this.saveTimer = -1;
      const prefs = this.prefs;
      if (!prefs) {
        return;
      }
      prefs.put('links', JSON.stringify(this.links)).then(() => prefs.flush()).catch(() => {
        // 忽略保存失败
      });
    }, 800);
  }

  /** 记一条捕获（同地址已存在时只补记新信息；同 mediaKey 的旧签名被新签名替换） */
  async add(url: string, pageUrl: string, type: string, headersJson: string = '', playlistText: string = ''): Promise<void> {
    const existing: CapturedLink | undefined = this.links.find((l) => l.url === url);
    if (existing) {
      if (headersJson.length > 0 && existing.headersJson.length === 0) {
        existing.headersJson = headersJson;
      }
      if (playlistText.length > 0 && existing.playlistText.length === 0) {
        existing.playlistText = playlistText;
      }
      await this.save();
      return;
    }
    // r583：同 mediaKey 的旧签名地址移除，只保留最新捕获的一条
    const key: string = CapturedLinksStore.mediaKeyOf(url);
    if (key.length > 0) {
      const idx: number = this.links.findIndex((l) => l.mediaKey === key);
      if (idx >= 0) {
        this.links.splice(idx, 1);
      }
    }
    this.links.unshift(new CapturedLink(url, pageUrl, type, headersJson, playlistText));
    if (this.links.length > MAX_STORED) {
      this.links = this.links.slice(0, MAX_STORED);
    }
    await this.save();
  }

  /** 标记某条下载成功（重置失败计数，更新成功时间） */
  async markSuccess(url: string): Promise<void> {
    const link: CapturedLink | undefined = this.links.find((l) => l.url === url);
    if (!link) {
      return;
    }
    link.failureCount = 0;
    link.lastSuccessAt = Date.now();
    await this.save();
  }

  /** 标记某条下载失败（累加失败计数，用于过期判断） */
  async markFailure(url: string): Promise<void> {
    const link: CapturedLink | undefined = this.links.find((l) => l.url === url);
    if (!link) {
      return;
    }
    link.failureCount++;
    await this.save();
  }

  /** 疑似过期：连续失败 >= 2，或超过 6 小时且从未成功验证过 */
  static isLikelyExpired(link: CapturedLink, now: number = Date.now()): boolean {
    if (link.failureCount >= EXPIRE_FAIL_COUNT) {
      return true;
    }
    return link.lastSuccessAt === 0 && (now - link.capturedAt) > EXPIRE_HINT_MS;
  }

  getAll(): CapturedLink[] {
    return this.links.slice();
  }

  async remove(url: string): Promise<void> {
    this.links = this.links.filter((l) => l.url !== url);
    await this.save();
  }

  async clear(): Promise<void> {
    this.links = [];
    await this.save();
  }
}
