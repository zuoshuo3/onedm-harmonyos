/**
 * 快捷菜单条（原创实现）
 * 对应原 1DM 的 ShortcutMenuStripSettingsActivity：浏览器底部一条可自定义的快捷方式栏，
 * 快捷方式可增删改、上下调序；每项是标题 + 链接 + 颜色。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_shortcuts';

/** 一个快捷方式 */
export class ShortcutItem {
  id: string = '';
  title: string = '';
  url: string = '';
  color: string = '#1A73E8';

  constructor(title: string, url: string, color: string) {
    this.id = `${Date.now()}_${Math.floor(Math.random() * 100000)}`;
    this.title = title;
    this.url = url;
    this.color = color;
  }
}

export class ShortcutStore {
  private static instance: ShortcutStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private items: ShortcutItem[] = [];

  static getInstance(): ShortcutStore {
    if (!ShortcutStore.instance) {
      ShortcutStore.instance = new ShortcutStore();
    }
    return ShortcutStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('items', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string>>;
      this.items = Array.isArray(arr)
        ? arr.map((o) => {
          const it: ShortcutItem = new ShortcutItem(
            (o.title ?? '') as string, (o.url ?? '') as string, (o.color ?? '#1A73E8') as string);
          it.id = (o.id ?? it.id) as string;
          return it;
        })
        : [];
    } catch (e) {
      this.items = [];
    }
    logInfo(`ShortcutStore 初始化完成，${this.items.length} 个快捷方式`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('items', JSON.stringify(this.items));
    await this.prefs.flush();
  }

  getAll(): ShortcutItem[] {
    return this.items.slice();
  }

  async add(title: string, url: string, color: string): Promise<boolean> {
    const t: string = title.trim();
    let u: string = url.trim();
    if (t.length === 0 || u.length === 0) {
      return false;
    }
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      u = `https://${u}`;
    }
    const item: ShortcutItem = new ShortcutItem(t, u, color.length > 0 ? color : '#1A73E8');
    this.items.push(item);
    await this.save();
    return true;
  }

  async remove(id: string): Promise<void> {
    this.items = this.items.filter((x) => x.id !== id);
    await this.save();
  }

  /** 上移/下移一位 */
  async move(id: string, up: boolean): Promise<void> {
    const idx: number = this.items.findIndex((x) => x.id === id);
    if (idx < 0) {
      return;
    }
    const target: number = up ? idx - 1 : idx + 1;
    if (target < 0 || target >= this.items.length) {
      return;
    }
    const tmp: ShortcutItem = this.items[idx];
    this.items[idx] = this.items[target];
    this.items[target] = tmp;
    await this.save();
  }
}
