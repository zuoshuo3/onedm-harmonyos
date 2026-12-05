/**
 * 限速器（原创实现）
 * 对应原 1DM 的限速：全局限速 + 按站点限速。
 *
 * 3.1.80 起改成“全局令牌桶”：
 * - 原来的实现按 taskId 各开一个 1 秒窗口，所以设置 100 KB/s 时开 3 个任务实际能跑到 300 KB/s，
 *   和“全局限速”这个名称不符。现在全局限速共用一个桶，所有任务一起受限。
 * - 按站点限速仍然按站点各用一个桶（域名维度），优先级高于全局。
 * - 下载引擎在有速度限制时会缩小分段粒度，让每块的数据量对应约 3 秒的额度，
 *   这样桶是平滑消耗的，暂停响应也更快（不需要等 4 MB 下完）。
 */
import { SettingsStore } from './SettingsStore';
import { hostOf } from '../utils/UrlUtils';

const GLOBAL_KEY: string = 'global';
/** 单次等待上限，避免极端小限速 + 大分块时长时间卡住（配合引擎缩小分块，正常不会触发） */
const MAX_WAIT_MS: number = 10000;

export class SpeedLimiter {
  private static instance: SpeedLimiter | null = null;
  /** 各桶的下一个可用时间点（毫秒时间戳）：实现“平均速度不超过限额” */
  private nextAt: Map<string, number> = new Map<string, number>();
  /** r491：单任务限速覆盖表（taskId → KB/s，>0 才有项）；引擎在启动任务时按
   * 任务记录写入、任务收尾时随 clear() 一并摘除。优先级：单任务 > 站点 > 全局 */
  private taskLimits: Map<string, number> = new Map<string, number>();

  static getInstance(): SpeedLimiter {
    if (!SpeedLimiter.instance) {
      SpeedLimiter.instance = new SpeedLimiter();
    }
    return SpeedLimiter.instance;
  }

  /** r491：登记/清除某任务的单任务限速（KB/s，<=0 表示清除覆盖） */
  setTaskLimit(taskId: string, kbps: number): void {
    if (kbps > 0) {
      this.taskLimits.set(taskId, kbps);
    } else {
      this.taskLimits.delete(taskId);
    }
  }

  /**
   * 某任务本轮下载了 bytes 字节后按限额等待。
   * 全局限速与站点限速共用同一套桶逻辑，只是 key 不同。
   * r491：单任务限速优先（每任务独立桶），未设置时才走站点/全局口径。
   */
  async throttle(taskId: string, url: string, bytes: number): Promise<void> {
    if (bytes <= 0) {
      return;
    }
    const taskLimit: number = this.taskLimits.get(taskId) ?? 0;
    if (taskLimit > 0) {
      await this.consume(`task:${taskId}`, taskLimit * 1024, bytes);
      return;
    }
    const settings: SettingsStore = SettingsStore.getInstance();
    const siteLimit: number = settings.getSiteSpeedLimitForUrl(url);
    if (siteLimit > 0) {
      const host: string = hostOf(url);
      await this.consume(`site:${host.length > 0 ? host : url}`, siteLimit * 1024, bytes);
      return;
    }
    const globalLimit: number = settings.speedLimitKBps;
    if (globalLimit > 0) {
      await this.consume(GLOBAL_KEY, globalLimit * 1024, bytes);
    }
  }

  /** 从桶里“预支” bytes 字节的额度，不够就等 */
  private async consume(key: string, limitBytesPerSec: number, bytes: number): Promise<void> {
    if (limitBytesPerSec <= 0) {
      return;
    }
    const now: number = Date.now();
    const stored: number = this.nextAt.get(key) ?? 0;
    const start: number = Math.max(now, stored);
    const cost: number = (bytes / limitBytesPerSec) * 1000;
    const finish: number = start + cost;
    this.nextAt.set(key, finish);
    const wait: number = finish - now;
    if (wait > 0) {
      const capped: number = Math.min(wait, MAX_WAIT_MS);
      await SpeedLimiter.sleep(capped);
      // 等不完的部分顺延（被上限截断时保持平均速度仍然趋近限额）
      if (wait > capped) {
        this.nextAt.set(key, Date.now() + (wait - capped));
      }
    }
  }

  /** 任务结束/取消时清掉它占用的桶（全局桶保留，避免每次重新攒额度导致突发） */
  clear(taskId: string): void {
    // r491：单任务限速覆盖随任务收尾摘除（引擎下次启动会按任务记录重新登记）
    this.taskLimits.delete(taskId);
    // 全局/站点桶与任务无关，这里只做兜底：把明显过期的桶清掉，防止 Map 无限增长
    const now: number = Date.now();
    const expired: string[] = [];
    this.nextAt.forEach((v: number, k: string) => {
      if (v + 60000 < now) {
        expired.push(k);
      }
    });
    for (const key of expired) {
      this.nextAt.delete(key);
    }
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }
}
