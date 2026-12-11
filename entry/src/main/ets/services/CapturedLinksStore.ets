/**
 * 已捕获链接库（原创实现）
 * 对应原 1DM 的“Captured links”：浏览器嗅探到的全部视频/媒体地址，持久化保存，
 * 随时可以在“已捕获链接”页里查看、下载或清理。换页面也不丢，应用重启也不丢。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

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

  constructor(url: string, pageUrl: string, type: string, headersJson: string = '', playlistText: string = '') {
    this.url = url;
    this.pageUrl = pageUrl;
    this.type = type;
    this.capturedAt = Date.now();
    this.headersJson = headersJson;
    this.playlistText = playlistText;
  }
}

const MAX_STORED = 200;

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

  /** 记一条捕获（同地址已存在时只补记新信息） */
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
    this.links.unshift(new CapturedLink(url, pageUrl, type, headersJson, playlistText));
    if (this.links.length > MAX_STORED) {
      this.links = this.links.slice(0, MAX_STORED);
    }
    await this.save();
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
