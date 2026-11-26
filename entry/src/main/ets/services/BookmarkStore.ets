/**
 * 书签（原创实现）
 * 对应原 1DM 的书签系统：添加/列表/编辑/删除/文件夹/导出/导入/书签小程序（bookmarklet）。
 * 书签存在偏好里，支持文件夹分组、按文件夹筛选、导出为 HTML（浏览器通用格式）与从 HTML 导入。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_bookmarks';

/** 一条书签 */
export class Bookmark {
  id: string = '';
  title: string = '';
  url: string = '';
  /** 所属文件夹（空 = 默认） */
  folder: string = '';
  /** 创建时间（毫秒时间戳） */
  createdAt: number = 0;

  constructor(title: string, url: string, folder: string = '') {
    this.id = `${Date.now()}_${Math.floor(Math.random() * 100000)}`;
    this.title = title;
    this.url = url;
    this.folder = folder;
    this.createdAt = Date.now();
  }
}

/** 一个书签小程序（bookmarklet：一段 JS，点书签时在当前页执行） */
export class Bookmarklet {
  name: string = '';
  script: string = '';

  constructor(name: string, script: string) {
    this.name = name;
    this.script = script;
  }
}

export class BookmarkStore {
  private static instance: BookmarkStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private bookmarks: Bookmark[] = [];
  private bookmarklets: Bookmarklet[] = [];

  static getInstance(): BookmarkStore {
    if (!BookmarkStore.instance) {
      BookmarkStore.instance = new BookmarkStore();
    }
    return BookmarkStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('bookmarks', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string | number>>;
      this.bookmarks = Array.isArray(arr)
        ? arr.map((o) => {
          const b: Bookmark = new Bookmark(
            (o.title ?? '') as string, (o.url ?? '') as string, (o.folder ?? '') as string);
          b.id = (o.id ?? b.id) as string;
          b.createdAt = (o.createdAt ?? 0) as number;
          return b;
        })
        : [];
    } catch (e) {
      this.bookmarks = [];
    }
    try {
      const text: string = (await this.prefs.get('bookmarklets', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string>>;
      this.bookmarklets = Array.isArray(arr)
        ? arr.map((o) => new Bookmarklet((o.name ?? '') as string, (o.script ?? '') as string))
        : [];
    } catch (e) {
      this.bookmarklets = [];
    }
    logInfo(`BookmarkStore 初始化完成，书签 ${this.bookmarks.length} 条，小程序 ${this.bookmarklets.length} 个`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('bookmarks', JSON.stringify(this.bookmarks));
    await this.prefs.put('bookmarklets', JSON.stringify(this.bookmarklets));
    await this.prefs.flush();
  }

  /** 添加书签（同地址已存在时不重复） */
  async add(title: string, url: string, folder: string = ''): Promise<boolean> {
    if (this.bookmarks.some((b) => b.url === url)) {
      return false;
    }
    this.bookmarks.unshift(new Bookmark(title, url, folder));
    await this.save();
    return true;
  }

  async update(id: string, title: string, url: string, folder: string): Promise<void> {
    const b: Bookmark | undefined = this.bookmarks.find((x) => x.id === id);
    if (b) {
      b.title = title;
      b.url = url;
      b.folder = folder;
      await this.save();
    }
  }

  async remove(id: string): Promise<void> {
    this.bookmarks = this.bookmarks.filter((b) => b.id !== id);
    await this.save();
  }

  async removeFolder(folder: string): Promise<void> {
    this.bookmarks = this.bookmarks.filter((b) => b.folder !== folder);
    await this.save();
  }

  async renameFolder(oldName: string, newName: string): Promise<void> {
    for (const b of this.bookmarks) {
      if (b.folder === oldName) {
        b.folder = newName;
      }
    }
    await this.save();
  }

  getAll(folder: string = ''): Bookmark[] {
    if (folder.length === 0) {
      return this.bookmarks.slice();
    }
    return this.bookmarks.filter((b) => b.folder === folder);
  }

  getFolders(): string[] {
    const set: Set<string> = new Set<string>();
    for (const b of this.bookmarks) {
      if (b.folder.length > 0) {
        set.add(b.folder);
      }
    }
    return Array.from(set).sort();
  }

  /** 导出为浏览器通用书签 HTML */
  exportHtml(): string {
    let html: string = '<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">\n<TITLE>Bookmarks</TITLE>\n<H1>Bookmarks</H1>\n<DL><p>\n';
    for (const b of this.bookmarks) {
      html += `    <DT><A HREF="${BookmarkStore.escapeHtml(b.url)}">${BookmarkStore.escapeHtml(b.title)}</A>\n`;
    }
    html += '</DL><p>\n';
    return html;
  }

  /** 从书签 HTML 导入，返回导入条数 */
  async importHtml(html: string): Promise<number> {
    const re: RegExp = /<A\s+HREF="([^"]+)"[^>]*>([^<]*)<\/A>/gi;
    let count = 0;
    let m: RegExpExecArray | null;
    while ((m = re.exec(html)) !== null) {
      const url: string = m[1];
      const title: string = m[2].trim().length > 0 ? m[2].trim() : url;
      if (await this.add(title, url)) {
        count++;
      }
    }
    return count;
  }

  /** 添加书签小程序 */
  async addBookmarklet(name: string, script: string): Promise<void> {
    this.bookmarklets = this.bookmarklets.filter((b) => b.name !== name);
    this.bookmarklets.push(new Bookmarklet(name, script));
    await this.save();
  }

  async removeBookmarklet(name: string): Promise<void> {
    this.bookmarklets = this.bookmarklets.filter((b) => b.name !== name);
    await this.save();
  }

  getBookmarklets(): Bookmarklet[] {
    return this.bookmarklets.slice();
  }

  private static escapeHtml(text: string): string {
    return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }
}
