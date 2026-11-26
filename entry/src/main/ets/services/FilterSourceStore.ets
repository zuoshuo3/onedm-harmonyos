/**
 * 拦截规则源与 Hosts 管理（原创实现）
 * 对应原 1DM 的 AdblockerSourceManagementActivity / ManualFilterSourceActivity /
 * HostsManagement / HostsSourceManagement / HostsWhitelistManagement：
 * - 规则源订阅：填一个过滤规则列表地址（如 EasyList/AdGuard 的域名规则），定期拉取更新，
 *   规则里的域名加进拦截库。
 * - Hosts 管理：用户自己维护一份 hosts 拦截清单（域名 → 拦截），另有白名单。
 * 规则格式：支持常见的“||域名^”（AdBlock 风格）和纯域名每行一条。
 */
import preferences from '@ohos.data.preferences';
import http from '@ohos.net.http';
import { AdBlocker } from './AdBlocker';
import { parseNetworkFilter, extractCosmeticSelectors, NetworkFilter } from './FilterEngine';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_filter_sources';

/** 一个规则源订阅 */
export class FilterSource {
  url: string = '';
  /** 显示名（不填就用地址） */
  name: string = '';
  /** 是否启用；禁用的源不参与拦截 */
  enabled: boolean = true;
  /** 上次更新时间（毫秒时间戳） */
  lastUpdated: number = 0;
  /** 本源提供的规则数 */
  ruleCount: number = 0;
  /** 本源拉下来的域名 */
  domains: string[] = [];
  /** r197：本源提供的网络过滤规则原文（解析后进 FilterEngine，持久化） */
  rules: string[] = [];
  /** r197：本源提供的化妆品 ## 选择器（进 M-06 化妆品过滤器） */
  cosmetic: string[] = [];

  constructor(url: string, name: string = '') {
    this.url = url;
    this.name = name.length > 0 ? name : url;
  }
}

/** 内置种子规则源（对应原 1DM 建库时预置的订阅源） */
export const SEED_FILTER_SOURCES: FilterSource[] = [
  new FilterSource('https://easylist.to/easylist/easylist.txt', 'EasyList'),
  new FilterSource('https://easylist.to/easylist/easyprivacy.txt', 'EasyPrivacy'),
  new FilterSource('https://filters.adtidy.org/windows/filters/2.txt', 'AdGuard Base'),
  new FilterSource('https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt', 'uBlock filters'),
  new FilterSource('https://secure.fanboy.co.nz/fanboy-annoyance.txt', "Fanboy's Annoyance")
];

export class FilterSourceStore {
  private static instance: FilterSourceStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private sources: FilterSource[] = [];
  /** 用户自维护的 hosts 拦截域名 */
  private hostsBlocked: Set<string> = new Set<string>();
  /** 手写过滤规则（对应原 1DM 的手动规则源 MFSU）：域名或 ||域名^ 格式 */
  private manualRules: Set<string> = new Set<string>();

  static getInstance(): FilterSourceStore {
    if (!FilterSourceStore.instance) {
      FilterSourceStore.instance = new FilterSourceStore();
    }
    return FilterSourceStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    const seeded: boolean = (await this.prefs.get('seeded', false)) as boolean;
    try {
      const text: string = (await this.prefs.get('sources', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string | number | boolean | string[]>>;
      this.sources = Array.isArray(arr)
        ? arr.map((o) => {
          const s: FilterSource = new FilterSource(
            (o.url ?? '') as string, (o.name ?? '') as string);
          s.enabled = (o.enabled ?? true) as boolean;
          s.lastUpdated = (o.lastUpdated ?? 0) as number;
          s.ruleCount = (o.ruleCount ?? 0) as number;
          const doms: string[] = (o.domains ?? []) as string[];
          s.domains = Array.isArray(doms) ? doms : [];
          const rules: string[] = (o.rules ?? []) as string[];
          s.rules = Array.isArray(rules) ? rules : [];
          const cosmetic: string[] = (o.cosmetic ?? []) as string[];
          s.cosmetic = Array.isArray(cosmetic) ? cosmetic : [];
          return s;
        })
        : [];
    } catch (e) {
      this.sources = [];
    }
    if (!seeded && this.sources.length === 0) {
      // 首次使用：写入内置种子源（只记订阅，不立即拉取，点“更新全部规则源”时拉）
      this.sources = SEED_FILTER_SOURCES.map((s) => new FilterSource(s.url, s.name));
      await this.prefs.put('seeded', true);
      await this.prefs.flush();
    }
    try {
      const text: string = (await this.prefs.get('manual_rules', '[]')) as string;
      const arr = JSON.parse(text) as string[];
      this.manualRules = new Set<string>(Array.isArray(arr) ? arr : []);
    } catch (e) {
      this.manualRules = new Set<string>();
    }
    try {
      const text: string = (await this.prefs.get('hosts_blocked', '[]')) as string;
      const arr = JSON.parse(text) as string[];
      this.hostsBlocked = new Set<string>(Array.isArray(arr) ? arr : []);
    } catch (e) {
      this.hostsBlocked = new Set<string>();
    }
    logInfo(`FilterSourceStore 初始化完成，规则源 ${this.sources.length} 个，手动规则 ${this.manualRules.size} 条，hosts ${this.hostsBlocked.size} 条`);
    // r197：持久化的规则进过滤引擎（AdBlocker.init 未必已跑，rebuildEngine 是幂等的、会取当前状态）
    AdBlocker.getInstance().rebuildEngine();
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('sources', JSON.stringify(this.sources));
    await this.prefs.put('manual_rules', JSON.stringify(Array.from(this.manualRules)));
    await this.prefs.put('hosts_blocked', JSON.stringify(Array.from(this.hostsBlocked)));
    await this.prefs.flush();
  }

  /** 全部已启用源的域名并集（每次查拦截时现算） */
  private enabledDomains(): Set<string> {
    const out: Set<string> = new Set<string>();
    for (const s of this.sources) {
      if (!s.enabled) {
        continue;
      }
      for (const d of s.domains) {
        out.add(d);
      }
    }
    return out;
  }

  /** 启用/禁用一个规则源 */
  async setSourceEnabled(url: string, enabled: boolean): Promise<void> {
    const s: FilterSource | undefined = this.sources.find((x) => x.url === url);
    if (s) {
      s.enabled = enabled;
      await this.save();
      AdBlocker.getInstance().rebuildEngine();
    }
  }

  /** 添加一个规则源并立即拉取 */
  async addSource(url: string): Promise<number> {
    const clean: string = url.trim();
    if (clean.length === 0 || this.sources.some((s) => s.url === clean)) {
      return 0;
    }
    const source: FilterSource = new FilterSource(clean);
    this.sources.push(source);
    const count: number = await this.updateSource(source);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
    return count;
  }

  async removeSource(url: string): Promise<void> {
    this.sources = this.sources.filter((s) => s.url !== url);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
  }

  getSources(): FilterSource[] {
    return this.sources.slice();
  }

  /** 更新全部规则源，返回新增的规则域名数 */
  async updateAllSources(): Promise<number> {
    let total = 0;
    for (const source of this.sources) {
      total += await this.updateSource(source);
    }
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
    return total;
  }

  /** 拉取一个规则源，解析域名并入拦截库 */
  private async updateSource(source: FilterSource): Promise<number> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(source.url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const domains: string[] = FilterSourceStore.parseRules(response.result as string);
      source.domains = domains;
      // r197：同时解析完整网络规则与化妆品选择器，进过滤引擎
      const text: string = response.result as string;
      source.rules = [];
      for (const raw of text.split('\n')) {
        const f: NetworkFilter | null = parseNetworkFilter(raw);
        if (f) {
          source.rules.push(raw.trim());
        }
      }
      source.cosmetic = extractCosmeticSelectors(text);
      source.lastUpdated = Date.now();
      source.ruleCount = domains.length;
      logInfo(`规则源更新完成: ${source.url}，${domains.length} 条规则`);
      return domains.length;
    } catch (e) {
      logWarn(`规则源更新失败 ${source.url}: ${(e as Error).message}`);
      return 0;
    } finally {
      request.destroy();
    }
  }

  /** 某域名是否被规则源、手动规则或 hosts 拦截 */
  isBlockedBySourceOrHosts(host: string): boolean {
    const h: string = host.toLowerCase();
    if (this.hostsBlocked.has(h)) {
      return true;
    }
    const domains: Set<string> = this.enabledDomains();
    if (domains.has(h)) {
      return true;
    }
    for (const rule of this.manualRules) {
      const d: string = FilterSourceStore.ruleToDomain(rule);
      if (d.length > 0 && (h === d || h.endsWith(`.${d}`))) {
        return true;
      }
    }
    // 子域名继承：ads.example.com 命中 example.com 的规则
    const parts: string[] = h.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      const parent: string = parts.slice(i).join('.');
      if (domains.has(parent) || this.hostsBlocked.has(parent)) {
        return true;
      }
    }
    return false;
  }

  /** r197：全部已启用源的网络规则原文（去重），供 AdBlocker 重建过滤引擎 */
  getEnabledRules(): string[] {
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const s of this.sources) {
      if (!s.enabled) {
        continue;
      }
      for (const r of s.rules) {
        if (!seen.has(r)) {
          seen.add(r);
          out.push(r);
        }
      }
    }
    return out;
  }

  /** r197：全部已启用源的化妆品 ## 选择器（去重，上限 5000 条防注入过长） */
  getEnabledCosmeticSelectors(): string[] {
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const s of this.sources) {
      if (!s.enabled) {
        continue;
      }
      for (const sel of s.cosmetic) {
        if (!seen.has(sel)) {
          seen.add(sel);
          out.push(sel);
          if (out.length >= 5000) {
            return out;
          }
        }
      }
    }
    return out;
  }

  /** r197：某域名是否被 hosts 拦截（只查 hosts，不查规则源域名——规则源走过滤引擎） */
  isHostBlocked(host: string): boolean {
    const h: string = host.toLowerCase();
    if (this.hostsBlocked.has(h)) {
      return true;
    }
    const parts: string[] = h.split('.');
    for (let i = 1; i < parts.length - 1; i++) {
      if (this.hostsBlocked.has(parts.slice(i).join('.'))) {
        return true;
      }
    }
    return false;
  }

  /** 手写过滤规则：增删查（一条规则就是一个域名或 ||域名^） */
  getManualRules(): string[] {
    return Array.from(this.manualRules).sort();
  }

  async addManualRule(rule: string): Promise<boolean> {
    const r: string = rule.trim().toLowerCase();
    if (r.length === 0 || this.manualRules.has(r)) {
      return false;
    }
    if (FilterSourceStore.ruleToDomain(r).length === 0) {
      return false;
    }
    this.manualRules.add(r);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
    return true;
  }

  async removeManualRule(rule: string): Promise<void> {
    this.manualRules.delete(rule);
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
  }

  async clearManualRules(): Promise<void> {
    this.manualRules.clear();
    await this.save();
    AdBlocker.getInstance().rebuildEngine();
  }

  /** 一条手动规则转成域名（||example.com^ → example.com） */
  private static ruleToDomain(rule: string): string {
    const r: string = rule.trim();
    if (r.startsWith('||')) {
      const rest: string = r.substring(2);
      const end: number = rest.search(/[\^\/\$]/);
      return end >= 0 ? rest.substring(0, end) : rest;
    }
    if (/^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$/.test(r)) {
      return r;
    }
    return '';
  }

  /** Hosts 拦截：添加/删除一个域名 */
  async addHostsDomain(domain: string): Promise<void> {
    const d: string = domain.trim().toLowerCase();
    if (d.length === 0) {
      return;
    }
    this.hostsBlocked.add(d);
    await this.save();
  }

  async removeHostsDomain(domain: string): Promise<void> {
    this.hostsBlocked.delete(domain);
    await this.save();
  }

  getHostsDomains(): string[] {
    return Array.from(this.hostsBlocked).sort();
  }

  /** 解析规则文本：支持“||域名^”和纯域名每行一条，返回域名列表 */
  private static parseRules(text: string): string[] {
    const domains: string[] = [];
    const lines: string[] = text.split('\n');
    for (const raw of lines) {
      const line: string = raw.trim();
      if (line.length === 0 || line.startsWith('!') || line.startsWith('#') || line.startsWith('[')) {
        continue;
      }
      let domain: string = '';
      if (line.startsWith('||')) {
        // AdBlock 风格：||example.com^
        const rest: string = line.substring(2);
        const end: number = rest.search(/[\^\/\$]/);
        domain = end >= 0 ? rest.substring(0, end) : rest;
      } else if (/^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$/.test(line)) {
        domain = line;
      } else if (line.startsWith('0.0.0.0 ') || line.startsWith('127.0.0.1 ')) {
        // hosts 风格：0.0.0.0 example.com
        const parts: string[] = line.split(/\s+/);
        if (parts.length >= 2) {
          domain = parts[1];
        }
      }
      domain = domain.toLowerCase().trim();
      if (domain.length > 0 && !domain.includes('*') && domains.indexOf(domain) < 0) {
        domains.push(domain);
      }
    }
    return domains;
  }
}
