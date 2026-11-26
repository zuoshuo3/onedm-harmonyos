/**
 * 后台下载常驻任务（原创实现）
 * 对应原 1DM 的后台下载：下载进行时向系统申请 DATA_TRANSFER 常驻任务，
 * 应用退到后台后进程不被回收，下载继续跑；没有活动下载时释放。
 * 注意系统规则：数据传输常驻任务要求持续更新进度，超过 10 分钟无进度
 * 会被回收——本应用下载时每秒都在发进度通知，正常下载不会触发；
 * 若网络卡住长时间没进度被回收，回来后应用会自动续传。
 */
import common from '@ohos.app.ability.common';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import wantAgent from '@ohos.app.ability.wantAgent';
import promptAction from '@ohos.promptAction';
import { SettingsStore } from './SettingsStore';
import { logInfo, logWarn } from '../utils/Logger';

export class BackgroundRunner {
  private static running: boolean = false;

  /** 有下载在跑就申请常驻任务（重复调用无副作用） */
  /** 当前是否持有后台常驻任务（通知栏那条系统“数据传输任务”通知就是它带来的） */
  static isRunning(): boolean {
    return BackgroundRunner.running;
  }

  static async start(context: common.Context): Promise<void> {
    if (BackgroundRunner.running) {
      return;
    }
    // 用户关掉“后台保活”就不申请长时任务：通知栏不会出现系统那条，
    // 代价是切后台一段时间后系统可能冻结进程（回前台会自动续传）
    if (!SettingsStore.getInstance().backgroundKeepAlive) {
      return;
    }
    try {
      const agent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: context.applicationInfo.name,
          abilityName: 'EntryAbility'
        }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      await backgroundTaskManager.startBackgroundRunning(context,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      BackgroundRunner.running = true;
      logInfo('已申请后台数据传输常驻任务');
    } catch (e) {
      // 申请失败必须让用户看见（之前只写日志，失败了也看不出来，后台一退就停下载）
      const msg: string = (e as Error).message;
      logWarn(`申请后台常驻任务失败: ${msg}`);
      promptAction.showToast({ message: `后台下载保活失败: ${msg}` });
    }
  }

  /** 没有活动下载就释放常驻任务 */
  static async stop(context: common.Context): Promise<void> {
    if (!BackgroundRunner.running) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      logInfo('已释放后台常驻任务');
    } catch (e) {
      logWarn(`释放后台常驻任务失败: ${(e as Error).message}`);
    } finally {
      // 释放失败也把标志清掉，否则下次 start() 以为还在运行直接返回，后台就再也保不住了
      BackgroundRunner.running = false;
    }
  }
}
