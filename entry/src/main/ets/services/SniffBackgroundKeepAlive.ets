/**
 * r522：旁听会话的后台保活（媒体后台播放正门，华为官方 FAQ/最佳实践口径）。
 *
 * 背景：旁听靠宿主 WebView 里的播放器持续取片，应用一进后台播放器就被
 * 系统强制暂停（2026-12-05 12:57 真机：onBackground 后心跳转 paused）。
 * 官方口径：音视频退后台被暂停是因没接 AVSession + 没申请 AUDIO_PLAYBACK
 * 长时任务——正门三件套：module.json5 声明 backgroundModes audioPlayback
 * （已补）、激活的 AVSession、AUDIO_PLAYBACK 长时任务。本服务只管后两件，
 * 且只在旁听会话期间持有，会话结束（CdpPassiveSniffer.endSession 统一
 * 出口）成对释放，不长期占用。
 *
 * 要点：
 * - AVSession 实例由本类的静态字段长驻持有——官方 FAQ 明示本地变量持有
 *   会被系统回收、会话随之失效并强制暂停；
 * - 类型 video 必须显式 setBackgroundPlayMode(ENABLE_BACKGROUND_PLAY)
 *   （video 会话默认 DISENABLE，SDK 注释明示），并上报 PLAY 播放态；
 * - 长时任务同应用同时只许一条（r524 修正，r522 口径已被真机证伪）：
 *   r522 曾在 BackgroundRunner 的 DATA_TRANSFER 在持时另行申请 AUDIO_PLAYBACK，
 *   真机回 9800005「应用已申请长时任务」。r524 改单任务多模式：先
 *   getAllContinuousTasks 查在持任务，有（通常是 BackgroundRunner 的
 *   dataTransfer）就 updateBackgroundRunning 原地升级为
 *   [dataTransfer, audioPlayback]（零空窗、任务不中断）；没有才
 *   startBackgroundRunning(['dataTransfer','audioPlayback']) 新建。释放
 *   对称：升级来的任务只降级回 ['dataTransfer'] 交还 BackgroundRunner
 *   （绝不按 id 停、那会误杀普通下载的保活）；自建任务在 BackgroundRunner
 *   仍需保活时同样降级交还、无人需要时才按 id 停；
 * - 尊重设置里的「后台保活」开关（与 BackgroundRunner 同口径）：关了不申请；
 * - 全部失败只记日志降级（前台可下、后台暂停，回到 r521 行为），绝不让
 *   旁听会话本身因此失败——acquire/release 经静态串行队列执行且不抛错。
 *
 * 已知风险（留真机判读，本轮不预判）：官方未明说该套机制覆盖 WebView 内
 * 的媒体播放；播放器是静音播（旁听口径），系统对 AUDIO_PLAYBACK 的一致性
 * 检查是否认「静音的 video 会话」未知——判读靠旁听心跳：切后台/锁屏数
 * 分钟后覆盖仍涨、播放器仍 playing 即通；转 paused 即此路不通，如实记录。
 */
import common from '@ohos.app.ability.common';
import avSession from '@ohos.multimedia.avsession';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import wantAgent from '@ohos.app.ability.wantAgent';
import { SettingsStore } from './SettingsStore';
import { BackgroundRunner } from './BackgroundRunner';
import { logInfo, logWarn } from '../utils/Logger';

export class SniffBackgroundKeepAlive {
  /** 应用上下文（DownloadEngine.init 时绑定，与 BackgroundRunner 同一个） */
  private static context: common.Context | null = null;
  /** AVSession 实例的长驻持有（静态字段，防本地变量回收连带会话被回收） */
  private static session: avSession.AVSession | null = null;
  /** 合并长时任务 id（升级在持任务时为该任务的 id；新建时为新任务的 id） */
  private static taskId: number = -1;
  /** 合并长时任务是否已生效（升级或新建成功过，释放口径用） */
  private static taskHeld: boolean = false;
  /** true = 把在持任务（BackgroundRunner 的）原地升级了：释放只能降级、不能停；
   *  false = 本会话新建的合并任务：释放时按 BackgroundRunner 状态降级交还或按 id 停 */
  private static taskUpgraded: boolean = false;
  private static held: boolean = false;
  /** acquire/release 串行队列：会话极速失败时 release 紧跟 acquire，两者不许交错 */
  private static tail: Promise<void> = Promise.resolve();

  static bindContext(context: common.Context): void {
    SniffBackgroundKeepAlive.context = context;
  }

  /** 旁听会话建立成功后调（fire-and-forget，内部不抛错）。 */
  static acquire(): void {
    SniffBackgroundKeepAlive.enqueue(async (): Promise<void> => {
      await SniffBackgroundKeepAlive.acquireLocked();
    });
  }

  /** 旁听会话结束时调（endSession 统一出口，fire-and-forget，内部不抛错）。 */
  static release(): void {
    SniffBackgroundKeepAlive.enqueue(async (): Promise<void> => {
      await SniffBackgroundKeepAlive.releaseLocked();
    });
  }

  private static enqueue(fn: () => Promise<void>): void {
    SniffBackgroundKeepAlive.tail = SniffBackgroundKeepAlive.tail
      .then(fn)
      .catch((e: Error) => {
        logWarn(`后台保活：队列执行异常: ${e.message}`);
      });
  }

  private static async acquireLocked(): Promise<void> {
    if (SniffBackgroundKeepAlive.held) {
      return;
    }
    if (!SettingsStore.getInstance().backgroundKeepAlive) {
      logInfo('后台保活：设置里的后台保活已关，本会话不申请（切后台会被暂停）');
      return;
    }
    const ctx: common.Context | null = SniffBackgroundKeepAlive.context;
    if (!ctx) {
      logWarn('后台保活：应用上下文未绑定，跳过申请（降级为前台运行）');
      return;
    }
    // ① AVSession（video + 显式后台播放 + PLAY 态 + 激活）
    try {
      const s: avSession.AVSession = await avSession.createAVSession(ctx, 'onedm-sniff', 'video');
      SniffBackgroundKeepAlive.session = s;
      await s.setAVMetadata({ assetId: 'onedm-sniff', title: 'OneDM 后台下载' });
      await s.setBackgroundPlayMode(avSession.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
      await s.setAVPlaybackState({ state: avSession.PlaybackState.PLAYBACK_STATE_PLAY });
      await s.activate();
      logInfo('后台保活：AVSession 已创建并激活（video + ENABLE_BACKGROUND_PLAY）');
    } catch (e) {
      logWarn(`后台保活：AVSession 创建/激活失败（降级，不影响会话）: ${(e as Error).message}`);
      const s: avSession.AVSession | null = SniffBackgroundKeepAlive.session;
      SniffBackgroundKeepAlive.session = null;
      if (s) {
        try {
          await s.destroy();
        } catch (err) {
          // 销毁失败不阻塞
        }
      }
    }
    // ② 合并长时任务（单任务多模式：dataTransfer + audioPlayback 一次到位）。
    // 同应用同时只许一条长时任务：在持时再 start 必撞 9800005（r522 真机实证），
    // 故先查在持任务——有就 updateBackgroundRunning 原地升级（SDK 明示该 API 可
    // 更新旧式单模式/数组形式申请的任务、无在持任务时更新才失败），全程零空窗；
    // 一条都没有才新建合并任务。查询本身失败则退回 BackgroundRunner 的状态判断。
    try {
      let existing: backgroundTaskManager.ContinuousTaskInfo[] = [];
      let queryOk: boolean = true;
      try {
        existing = await backgroundTaskManager.getAllContinuousTasks(ctx);
      } catch (qe) {
        queryOk = false;
        logWarn(`后台保活：查询在持长时任务失败，改按 BackgroundRunner 状态判断: ${(qe as Error).message}`);
      }
      const hasExisting: boolean = queryOk ? existing.length > 0 : BackgroundRunner.isRunning();
      if (hasExisting) {
        const notif: backgroundTaskManager.ContinuousTaskNotification =
          await backgroundTaskManager.updateBackgroundRunning(ctx, ['dataTransfer', 'audioPlayback']);
        SniffBackgroundKeepAlive.taskId = notif.continuousTaskId === undefined
          ? (queryOk && existing.length > 0 ? existing[0].continuousTaskId : -1)
          : notif.continuousTaskId;
        SniffBackgroundKeepAlive.taskUpgraded = true;
        SniffBackgroundKeepAlive.taskHeld = true;
        BackgroundRunner.setNotificationId(notif.notificationId);
        logInfo(`后台保活：合并长时任务已生效（dataTransfer + audioPlayback，在持任务原地升级，任务 id=${SniffBackgroundKeepAlive.taskId}，系统通知 id=${notif.notificationId}）`);
      } else {
        const agent = await wantAgent.getWantAgent({
          wants: [{
            bundleName: ctx.applicationInfo.name,
            abilityName: 'EntryAbility'
          }],
          operationType: wantAgent.OperationType.START_ABILITY,
          requestCode: 0,
          wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        });
        const notif: backgroundTaskManager.ContinuousTaskNotification =
          await backgroundTaskManager.startBackgroundRunning(ctx, ['dataTransfer', 'audioPlayback'], agent);
        SniffBackgroundKeepAlive.taskId =
          notif.continuousTaskId === undefined ? -1 : notif.continuousTaskId;
        SniffBackgroundKeepAlive.taskUpgraded = false;
        SniffBackgroundKeepAlive.taskHeld = true;
        BackgroundRunner.setNotificationId(notif.notificationId);
        logInfo(`后台保活：合并长时任务已生效（dataTransfer + audioPlayback，本会话新建，任务 id=${SniffBackgroundKeepAlive.taskId}，系统通知 id=${notif.notificationId}）`);
      }
    } catch (e) {
      logWarn(`后台保活：合并长时任务申请失败（降级，不影响会话）: ${(e as Error).message}`);
    }
    SniffBackgroundKeepAlive.held = true;
  }

  private static async releaseLocked(): Promise<void> {
    const ctx: common.Context | null = SniffBackgroundKeepAlive.context;
    const s: avSession.AVSession | null = SniffBackgroundKeepAlive.session;
    SniffBackgroundKeepAlive.session = null;
    if (s) {
      try {
        await s.deactivate();
      } catch (e) {
        // 已失效的会话停用失败不阻塞销毁
      }
      try {
        await s.destroy();
        logInfo('后台保活：AVSession 已释放');
      } catch (e) {
        logWarn(`后台保活：AVSession 释放失败: ${(e as Error).message}`);
      }
    }
    // 合并长时任务释放（与 acquire 对称）：升级来的、或普通下载仍需保活的，
    // 一律降级回 ['dataTransfer'] 交还 BackgroundRunner——按 id 停会误杀普通
    // 下载的保活；只有本会话新建且无人再需要时才按 id 停。降级失败只留痕
    // 不硬停：合并模式暂留，待 BackgroundRunner 将来 stop 时随无 id 形式
    // 一并停掉，自行收口。
    const taskId: number = SniffBackgroundKeepAlive.taskId;
    const taskUpgraded: boolean = SniffBackgroundKeepAlive.taskUpgraded;
    SniffBackgroundKeepAlive.taskId = -1;
    SniffBackgroundKeepAlive.taskUpgraded = false;
    if (SniffBackgroundKeepAlive.taskHeld) {
      if (!ctx) {
        logWarn('后台保活：应用上下文未绑定，跳过合并长时任务释放');
      } else if (taskUpgraded || BackgroundRunner.isRunning()) {
        try {
          const notif: backgroundTaskManager.ContinuousTaskNotification =
            await backgroundTaskManager.updateBackgroundRunning(ctx, ['dataTransfer']);
          BackgroundRunner.setNotificationId(notif.notificationId);
          logInfo(`后台保活：合并长时任务已降级回 dataTransfer（交还 BackgroundRunner，系统通知 id=${notif.notificationId}）`);
        } catch (e) {
          logWarn(`后台保活：合并长时任务降级失败（暂留合并模式，待 BackgroundRunner 释放时一并停）: ${(e as Error).message}`);
        }
      } else if (taskId >= 0) {
        try {
          await backgroundTaskManager.stopBackgroundRunning(ctx, taskId);
          logInfo('后台保活：合并长时任务已释放');
        } catch (e) {
          logWarn(`后台保活：合并长时任务释放失败: ${(e as Error).message}`);
        }
      } else {
        // 新建成功但系统没给任务 id（理论上不应发生）：无从按 id 精准释放，
        // 又不许用无 id 形式误杀其他任务，只能留痕——真机若出现此行需另议。
        logWarn('后台保活：合并长时任务已申请但无任务 id 记录，跳过释放');
      }
    }
    SniffBackgroundKeepAlive.taskHeld = false;
    SniffBackgroundKeepAlive.held = false;
  }
}
