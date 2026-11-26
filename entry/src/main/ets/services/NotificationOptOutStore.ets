/**
 * 通知退订（原创实现）
 * 对应原 1DM 的 NotificationOptOutActivity：某类通知不想再收到时，
 * 记一次退订（noo_<code>=true），之后这类通知永久不再弹出。
 */
import preferences from '@ohos.data.preferences';
import { logInfo } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_notification_optout';

/** 通知类型：下载完成 / 下载失败 / 有新版本 */
export class NotificationType {
  static readonly DOWNLOAD_COMPLETE: string = 'download_complete';
  static readonly DOWNLOAD_FAILED: string = 'download_failed';
  static readonly UPDATE_AVAILABLE: string = 'update_available';

  static label(code: string): string {
    if (code === NotificationType.DOWNLOAD_COMPLETE) {
      return '下载完成通知';
    }
    if (code === NotificationType.DOWNLOAD_FAILED) {
      return '下载失败通知';
    }
    if (code === NotificationType.UPDATE_AVAILABLE) {
      return '新版本提醒';
    }
    return code;
  }

  static all(): string[] {
    return [
      NotificationType.DOWNLOAD_COMPLETE,
      NotificationType.DOWNLOAD_FAILED,
      NotificationType.UPDATE_AVAILABLE
    ];
  }
}

export class NotificationOptOutStore {
  private static instance: NotificationOptOutStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private optedOut: Set<string> = new Set<string>();

  static getInstance(): NotificationOptOutStore {
    if (!NotificationOptOutStore.instance) {
      NotificationOptOutStore.instance = new NotificationOptOutStore();
    }
    return NotificationOptOutStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('opted_out', '[]')) as string;
      const arr = JSON.parse(text) as string[];
      this.optedOut = new Set<string>(Array.isArray(arr) ? arr : []);
    } catch (e) {
      this.optedOut = new Set<string>();
    }
    logInfo(`NotificationOptOutStore 初始化完成，已退订 ${this.optedOut.size} 类通知`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('opted_out', JSON.stringify(Array.from(this.optedOut)));
    await this.prefs.flush();
  }

  /** 这类通知是否已退订 */
  isOptedOut(code: string): boolean {
    return this.optedOut.has(code);
  }

  async setOptedOut(code: string, optedOut: boolean): Promise<void> {
    if (optedOut) {
      this.optedOut.add(code);
    } else {
      this.optedOut.delete(code);
    }
    await this.save();
  }

  getAllCodes(): string[] {
    return NotificationType.all();
  }
}
