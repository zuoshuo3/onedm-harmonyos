/**
 * 浏览器历史（原创实现）
 * 对应原 1DM 的浏览器历史：记录访问过的地址（标题 + 时间），支持列表、删除单条、
 * 清空、按标题/地址搜索。隐私模式不记录。退出时清除历史走设置。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_history';
const MAX_HISTORY = 500;

/** 一条历史记录 */
export class HistoryEntry {
  url: string = '';
  title: string = '';
  /** 访问时间（毫秒时间戳） */
  visitedAt: number = 0;

  constructor(url: string, title: string) {
    this.url = url;
    this.title = title;
    this.visitedAt = Date.now();
  }
}

export class HistoryStore {
  private static instance: HistoryStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private entries: HistoryEntry[] = [];

  static getInstance(): HistoryStore {
    if (!HistoryStore.instance) {
      HistoryStore.instance = new HistoryStore();
    }
    return HistoryStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('entries', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string | number>>;
      this.entries = Array.isArray(arr)
        ? arr.map((o) => {
          const e: HistoryEntry = new HistoryEntry(
            (o.url ?? '') as string, (o.title ?? '') as string);
          e.visitedAt = (o.visitedAt ?? 0) as number;
          return e;
        })
        : [];
    } catch (e) {
      this.entries = [];
    }
    logInfo(`HistoryStore 初始化完成，${this.entries.length} 条历史`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('entries', JSON.stringify(this.entries));
    await this.prefs.flush();
  }

  /** 记一条访问（同地址重复访问时只更新时间，不重复记） */
  async add(url: string, title: string): Promise<void> {
    if (url.length === 0 || url.startsWith('about:') || url.startsWith('data:')) {
      return;
    }
    this.entries = this.entries.filter((e) => e.url !== url);
    this.entries.unshift(new HistoryEntry(url, title.length > 0 ? title : url));
    if (this.entries.length > MAX_HISTORY) {
      this.entries = this.entries.slice(0, MAX_HISTORY);
    }
    await this.save();
  }

  /** 搜索历史（标题或地址包含关键字） */
  search(keyword: string): HistoryEntry[] {
    const k: string = keyword.trim().toLowerCase();
    if (k.length === 0) {
      return this.entries.slice();
    }
    return this.entries.filter((e) =>
      e.title.toLowerCase().includes(k) || e.url.toLowerCase().includes(k));
  }

  getAll(): HistoryEntry[] {
    return this.entries.slice();
  }

  async remove(url: string): Promise<void> {
    this.entries = this.entries.filter((e) => e.url !== url);
    await this.save();
  }

  /** 按日期范围清除历史（startMs <= visitedAt < endMs） */
  async clearRange(startMs: number, endMs: number): Promise<number> {
    const before: number = this.entries.length;
    this.entries = this.entries.filter((e) => e.visitedAt < startMs || e.visitedAt >= endMs);
    await this.save();
    return before - this.entries.length;
  }

  /** 清除 N 天前的历史 */
  async clearOlderThan(days: number): Promise<number> {
    const cutoff: number = Date.now() - days * 24 * 60 * 60 * 1000;
    const before: number = this.entries.length;
    this.entries = this.entries.filter((e) => e.visitedAt >= cutoff);
    await this.save();
    return before - this.entries.length;
  }

  async clear(): Promise<void> {
    this.entries = [];
    await this.save();
  }
}
