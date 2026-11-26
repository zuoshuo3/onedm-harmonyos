/**
 * 域名→App 映射（原创实现）
 * 对应原 1DM 的 UrlToAppMappingActivity：给域名配一个要打开它的 App，
 * 浏览器遇到匹配的域名时，提示用对应 App 打开。
 * 映射值是目标应用的包名（可多个，逗号分隔）；鸿蒙上用 startAbility 按包名拉起，
 * 拉不起时退回系统默认打开方式。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_url_mapping';

/** 一条映射：域名 → 应用包名（逗号分隔可多个） */
export class UrlAppMapping {
  domain: string = '';
  mapping: string = '';

  constructor(domain: string, mapping: string) {
    this.domain = domain;
    this.mapping = mapping;
  }
}

/** 内置默认映射（对应原 1DM assets/domain_app_mapping.txt 的做法） */
const BUILTIN_MAPPINGS: UrlAppMapping[] = [
  new UrlAppMapping('*.youtube.com', 'com.google.android.youtube,com.google.android.apps.youtube.music'),
  new UrlAppMapping('play.google.com', 'com.android.vending'),
  new UrlAppMapping('*.reddit.com', 'com.reddit.frontpage'),
  new UrlAppMapping('*.twitter.com', 'com.twitter.android'),
  new UrlAppMapping('*.x.com', 'com.twitter.android'),
  new UrlAppMapping('*.instagram.com', 'com.instagram.android'),
  new UrlAppMapping('*.facebook.com', 'com.facebook.katana'),
  new UrlAppMapping('*.tiktok.com', 'com.zhiliaoapp.musically')
];

export class UrlAppMappingStore {
  private static instance: UrlAppMappingStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private mappings: UrlAppMapping[] = [];

  static getInstance(): UrlAppMappingStore {
    if (!UrlAppMappingStore.instance) {
      UrlAppMappingStore.instance = new UrlAppMappingStore();
    }
    return UrlAppMappingStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('mappings', '')) as string;
      if (text.length === 0) {
        // 首次使用：写入内置默认映射
        this.mappings = BUILTIN_MAPPINGS.map((m) => new UrlAppMapping(m.domain, m.mapping));
        await this.save();
      } else {
        const arr = JSON.parse(text) as Array<Record<string, string>>;
        this.mappings = Array.isArray(arr)
          ? arr.map((o) => new UrlAppMapping((o.domain ?? '') as string, (o.mapping ?? '') as string))
          : [];
      }
    } catch (e) {
      this.mappings = [];
    }
    logInfo(`UrlAppMappingStore 初始化完成，${this.mappings.length} 条映射`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('mappings', JSON.stringify(this.mappings));
    await this.prefs.flush();
  }

  getAll(): UrlAppMapping[] {
    return this.mappings.slice();
  }

  /** 新增或更新一条映射（同域名覆盖） */
  async set(domain: string, mapping: string): Promise<boolean> {
    const d: string = UrlAppMappingStore.normalizeDomain(domain);
    const m: string = mapping.trim();
    if (d.length === 0 || m.length === 0 || d === 'intent') {
      return false;
    }
    const idx: number = this.mappings.findIndex((x) => x.domain === d);
    if (idx >= 0) {
      this.mappings[idx].mapping = m;
    } else {
      this.mappings.push(new UrlAppMapping(d, m));
    }
    await this.save();
    return true;
  }

  async remove(domain: string): Promise<void> {
    this.mappings = this.mappings.filter((x) => x.domain !== domain);
    await this.save();
  }

  /** 恢复内置默认映射 */
  async resetToDefaults(): Promise<void> {
    this.mappings = BUILTIN_MAPPINGS.map((m) => new UrlAppMapping(m.domain, m.mapping));
    await this.save();
  }

  /** 按域名查找映射：精确匹配优先，其次 *.通配与子域名继承 */
  findForUrl(url: string): UrlAppMapping | null {
    const host: string = UrlAppMappingStore.hostOf(url);
    if (host.length === 0) {
      return null;
    }
    for (const m of this.mappings) {
      if (m.domain === host) {
        return m;
      }
    }
    for (const m of this.mappings) {
      if (m.domain.startsWith('*.')) {
        const base: string = m.domain.substring(2);
        if (host === base || host.endsWith(`.${base}`)) {
          return m;
        }
      }
    }
    // 子域名继承：a.b.example.com 命中 example.com 的映射
    const parts: string[] = host.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      const parent: string = parts.slice(i).join('.');
      for (const m of this.mappings) {
        if (m.domain === parent) {
          return m;
        }
      }
    }
    return null;
  }

  /** 导出为文本：每行“域名 映射”，空格分隔（对应原 1DM 的导入导出格式） */
  exportText(): string {
    return this.mappings.map((m) => `${m.domain} ${m.mapping}`).join('\n');
  }

  /** 从文本导入：每行“域名 映射”，返回成功条数 */
  async importText(text: string): Promise<number> {
    let count = 0;
    for (const raw of text.split('\n')) {
      const line: string = raw.trim();
      if (line.length === 0) {
        continue;
      }
      const sp: number = line.search(/\s/);
      if (sp <= 0) {
        continue;
      }
      const domain: string = line.substring(0, sp).trim();
      const mapping: string = line.substring(sp).trim();
      if (await this.set(domain, mapping)) {
        count++;
      }
    }
    return count;
  }

  static normalizeDomain(domain: string): string {
    let d: string = domain.trim().toLowerCase();
    d = d.replace(/^https?:\/\//, '').replace(/^www\./, '');
    const slash: number = d.indexOf('/');
    if (slash >= 0) {
      d = d.substring(0, slash);
    }
    return d;
  }

  static hostOf(url: string): string {
    try {
      const noScheme: string = url.replace(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, '');
      const host: string = noScheme.split('/')[0].split(':')[0].toLowerCase();
      return host.startsWith('www.') ? host.substring(4) : host;
    } catch (e) {
      return '';
    }
  }
}
