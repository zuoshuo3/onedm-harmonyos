/**
 * 下载通知（原创实现）
 * 对应原 1DM 的下载通知（进度 + 完成/失败通知 + 常驻）。
 *
 * 3.1.80 起的两处关键修正：
 * - 换掉已废弃的 @ohos.notification，改用 @ohos.notificationManager，不带 slot 字段（见 publish 处注释）；
 * - 首次使用前主动检查/申请通知授权（requestEnableNotification）。之前全工程没有任何申请入口，
 *   新装设备上通知发不出来，错误还被日志吞掉，用户和开发者都看不到原因。
 */
import notificationManager from '@ohos.notificationManager';
import vibrator from '@ohos.vibrator';
import wantAgent from '@ohos.app.ability.wantAgent';
import common from '@ohos.app.ability.common';
import { SettingsStore } from './SettingsStore';
import { BackgroundRunner } from './BackgroundRunner';
import { NotificationOptOutStore, NotificationType } from './NotificationOptOutStore';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';

/** 通知 ID 段：1000 起按任务序号分 */
const NOTIFICATION_ID_BASE = 1000;

export class DownloadNotifier {
  private static instance: DownloadNotifier | null = null;
  /** 上次更新通知的时间（任务 ID → 毫秒），用于节流 */
  private lastUpdate: Map<string, number> = new Map<string, number>();
  /** 任务 ID → 通知 ID */
  private notificationIds: Map<string, number> = new Map<string, number>();
  private nextId: number = NOTIFICATION_ID_BASE;
  /** 通知授权状态：null = 还没查过 */
  private authorized: boolean | null = null;
  /** 已经提示过“通知没授权”的用户，避免每次下载都弹 */
  private warned: boolean = false;

  static getInstance(): DownloadNotifier {
    if (!DownloadNotifier.instance) {
      DownloadNotifier.instance = new DownloadNotifier();
    }
    return DownloadNotifier.instance;
  }

  /**
   * 确保通知可用：没授权就向用户申请一次（系统弹窗）。
   * 在 EntryAbility 启动时调用；申请被拒也不影响下载，只是没有通知。
   */
  async ensureEnabled(context: common.UIAbilityContext): Promise<boolean> {
    try {
      let enabled: boolean = await notificationManager.isNotificationEnabled();
      if (!enabled) {
        await notificationManager.requestEnableNotification(context);
        enabled = await notificationManager.isNotificationEnabled();
      }
      this.authorized = enabled;
      if (!enabled) {
        logWarn('通知未授权：下载通知将不可用（用户可在系统设置里开启）');
      }
      return enabled;
    } catch (e) {
      this.authorized = false;
      logWarn(`检查/申请通知授权失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 下载进度通知（每秒最多更新一次） */
  async notifyProgress(taskId: string, fileName: string, downloaded: number, total: number,
    speed: number = 0): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled || !settings.showPersistentNotification) {
      return;
    }
    // 后台保活开着时，系统已经挂了一条“正在运行数据传输任务”的通知，
    // 再发我们这条就是通知栏两条重复，所以这里直接跳过（进度看应用内）。
    if (BackgroundRunner.isRunning()) {
      return;
    }
    const now: number = Date.now();
    const last: number = this.lastUpdate.get(taskId) ?? 0;
    // 2 秒一次（原来 1 秒）：频繁 publish 会让系统反复唤醒通知面板，
    // 部分机型还会跟着响铃/振动，既是打扰也是耗电
    if (now - last < 2000) {
      return;
    }
    this.lastUpdate.set(taskId, now);
    const percent: number = total > 0 ? Math.floor((downloaded / total) * 100) : 0;
    const speedText: string = speed > 0 ? ` · ${formatSize(speed)}/s` : '';
    const text: string = total > 0
      ? `下载中 ${percent}% · ${formatSize(downloaded)}/${formatSize(total)}${speedText}`
      : `下载中 · ${formatSize(downloaded)}${speedText}`;
    await this.publish(taskId, fileName, text, true);
  }

  /** 下载完成通知 */
  async notifyComplete(taskId: string, fileName: string): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled) {
      return;
    }
    if (NotificationOptOutStore.getInstance().isOptedOut(NotificationType.DOWNLOAD_COMPLETE)) {
      return;
    }
    this.lastUpdate.delete(taskId);
    // 先把常驻的进度通知撤掉，再发结果通知，避免两条同时挂着
    await this.cancel(taskId);
    // r194：接线 playSoundOnComplete / vibrateOnComplete（原 1DM 的完成提醒）。
    // 提示音走通知槽 SERVICE_INFORMATION（LEVEL_HIGH，带系统默认提示音 + 横幅）；
    // 震动直接调 vibrator（通知槽的震动开关本版 API 改不了，只能走这个）。
    await this.publish(taskId, fileName, '下载完成', false, settings.playSoundOnComplete, 'openFile');
    if (settings.vibrateOnComplete) {
      try {
        await vibrator.startVibration({ type: 'time', duration: 200 }, { usage: 'notification' });
      } catch (e) {
        // 忽略：无振动马达或振动不可用
      }
    }
    this.notificationIds.delete(taskId);
  }

  /** r491：定时任务到点自动开始的提醒（点击进任务详情，口径同失败通知） */
  async notifyScheduledStart(taskId: string, fileName: string): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled) {
      return;
    }
    await this.publish(taskId, fileName, '定时下载已开始', false, false, 'openDetails');
    this.notificationIds.delete(taskId);
  }

  /** 下载失败通知 */
  async notifyFailed(taskId: string, fileName: string, reason: string): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (!settings.notificationsEnabled) {
      return;
    }
    if (NotificationOptOutStore.getInstance().isOptedOut(NotificationType.DOWNLOAD_FAILED)) {
      return;
    }
    this.lastUpdate.delete(taskId);
    await this.cancel(taskId);
    await this.publish(taskId, fileName, `下载失败：${reason}`, false, false, 'openDetails');
    this.notificationIds.delete(taskId);
  }

  /** 取消某任务的通知 */
  async cancel(taskId: string): Promise<void> {
    const id: number | undefined = this.notificationIds.get(taskId);
    if (id === undefined) {
      return;
    }
    try {
      await notificationManager.cancel(id);
    } catch (e) {
      // 忽略：通知可能已被系统清掉
    }
    this.notificationIds.delete(taskId);
    this.lastUpdate.delete(taskId);
  }

  private async publish(taskId: string, title: string, text: string, ongoing: boolean,
    playSound: boolean = false, action: string = ''): Promise<void> {
    let id: number | undefined = this.notificationIds.get(taskId);
    if (id === undefined) {
      id = this.nextId++;
      this.notificationIds.set(taskId, id);
    }
    // r194：要提示音时用 SERVICE_INFORMATION 槽（LEVEL_HIGH，系统默认提示音 + 横幅）；
    // 不用提示音时不指定槽（默认安静）。先确保该槽已创建（已存在会抛错，忽略）。
    // 注意用 notificationManager.SlotType，不要用 @ohos.notification 的 SlotType（两套枚举类型对不上，见旧注释）。
    let slotType: notificationManager.SlotType | undefined = undefined;
    if (playSound) {
      slotType = notificationManager.SlotType.SERVICE_INFORMATION;
      try {
        await notificationManager.addSlot(slotType);
      } catch (e) {
        // 忽略：槽已存在
      }
    }
    const request: notificationManager.NotificationRequest = {
      id: id,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: text,
          additionalText: '1DM'
        }
      },
      // r194：notificationSlotType 只在要提示音时才写（上面已按需赋值）。
      // 注意：这里用的是 notificationManager.SlotType，不要用 @ohos.notification 的
      // SlotType——两套枚举类型对不上，旧版就是在这里报
      // Type 'SlotType.SERVICE_INFORMATION' is not assignable to type 'SlotType'。
      // 不带槽时用系统默认（安静）；3.1.79 起的发布逻辑就是不带槽，能编能跑。
      isOngoing: ongoing
    };
    if (slotType !== undefined) {
      request.notificationSlotType = slotType;
    }
    // r382：终态通知（完成/失败）挂 WantAgent——此前 request 完全没带 wantAgent，
    // 点通知毫无反应（用户 2026-11-26 报）。点完成通知应打开已下载文件、点失败
    // 通知应进任务详情：Want 只带 notifyAction + taskId 两个参数回 EntryAbility，
    // 由 EntryAbility 暂存、首页消费（见 EntryAbility.captureNotifyAction 与
    // HomeTab.consumePendingNotifyAction）。进度通知 action 为空，不挂，保持原样。
    // 创建失败只降级为“通知照发、点击无动作”，不能让通知本身发不出去。
    if (action.length > 0) {
      try {
        request.wantAgent = await wantAgent.getWantAgent({
          wants: [{
            bundleName: 'com.example.onedm.lite',
            abilityName: 'EntryAbility',
            parameters: { notifyAction: action, taskId: taskId }
          }],
          operationType: wantAgent.OperationType.START_ABILITY,
          requestCode: id,
          wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        });
      } catch (e) {
        logWarn(`创建通知 WantAgent 失败（通知照发，点击将无动作）: ${(e as Error).message}`);
      }
    }
    try {
      await notificationManager.publish(request);
      this.authorized = true;
    } catch (e) {
      this.authorized = false;
      logWarn(`发送下载通知失败: ${(e as Error).message}`);
      if (!this.warned) {
        this.warned = true;
        logInfo('通知发送失败通常是没有通知权限：可在系统设置 → 通知里开启本应用');
      }
    }
  }
}
