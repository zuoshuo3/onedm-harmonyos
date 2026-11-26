/**
 * Cookie 导入（原创实现）
 * 对应原 1DM 的“导入 Cookies”：把浏览器导出的 Cookie 文本（Netscape cookies.txt 格式
 * 或 JSON 数组）写进 WebView 的 Cookie 管理器，之后浏览器和下载器都能用这套登录态
 * 去拉需要登录才能下载的资源。
 */
import webview from '@ohos.web.webview';
import { logInfo, logWarn } from '../utils/Logger';

/** 一条 Cookie */
export class CookieEntry {
  domain: string = '';
  name: string = '';
  value: string = '';
  path: string = '/';
  secure: boolean = false;

  constructor(domain: string, name: string, value: string) {
    this.domain = domain;
    this.name = name;
    this.value = value;
  }
}

export class CookieImporter {
  /**
   * 从文本导入 Cookie，返回成功导入的条数。
   * 支持两种格式：
   * - Netscape cookies.txt：每行 `域名 \t TRUE/FALSE \t 路径 \t TRUE/FALSE \t 过期时间 \t 名字 \t 值`
   * - JSON 数组：[{"domain": "...", "name": "...", "value": "...", "path": "/"}]
   */
  static importFromText(text: string): number {
    const trimmed: string = text.trim();
    if (trimmed.length === 0) {
      return 0;
    }
    let entries: CookieEntry[] = [];
    if (trimmed.startsWith('[')) {
      entries = CookieImporter.parseJson(trimmed);
    } else {
      entries = CookieImporter.parseNetscape(trimmed);
    }
    let imported = 0;
    for (const entry of entries) {
      try {
        const host: string = entry.domain.startsWith('.') ? entry.domain.substring(1) : entry.domain;
        const url: string = `https://${host}${entry.path}`;
        const cookieValue: string =
          `${entry.name}=${entry.value}; Domain=${entry.domain}; Path=${entry.path}` +
          (entry.secure ? '; Secure' : '');
        webview.WebCookieManager.configCookieSync(url, cookieValue);
        imported++;
      } catch (e) {
        logWarn(`导入 Cookie 失败: ${entry.name} - ${(e as Error).message}`);
      }
    }
    logInfo(`Cookie 导入完成: ${imported} 条`);
    return imported;
  }

  /** 解析 Netscape cookies.txt 格式 */
  private static parseNetscape(text: string): CookieEntry[] {
    const entries: CookieEntry[] = [];
    const lines: string[] = text.split('\n');
    for (const line of lines) {
      const t: string = line.trim();
      if (t.length === 0 || t.startsWith('#')) {
        continue;
      }
      const parts: string[] = t.split('\t');
      if (parts.length < 7) {
        continue;
      }
      const entry: CookieEntry = new CookieEntry(parts[0], parts[5], parts[6]);
      entry.path = parts[2].length > 0 ? parts[2] : '/';
      entry.secure = parts[3].toUpperCase() === 'TRUE';
      entries.push(entry);
    }
    return entries;
  }

  /** 解析 JSON 数组格式 */
  private static parseJson(text: string): CookieEntry[] {
    const entries: CookieEntry[] = [];
    try {
      const arr = JSON.parse(text) as Array<Record<string, string>>;
      if (!Array.isArray(arr)) {
        return entries;
      }
      for (const o of arr) {
        const domain: string = (o.domain ?? o.host ?? '') as string;
        const name: string = (o.name ?? '') as string;
        const value: string = (o.value ?? '') as string;
        if (domain.length === 0 || name.length === 0) {
          continue;
        }
        const entry: CookieEntry = new CookieEntry(domain, name, value);
        entry.path = (o.path ?? '/') as string;
        entry.secure = (o.secure ?? 'false') === 'true';
        entries.push(entry);
      }
    } catch (e) {
      logWarn(`Cookie JSON 解析失败: ${(e as Error).message}`);
    }
    return entries;
  }
}
