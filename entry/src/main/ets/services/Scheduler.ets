/**
 * 定时下载（原创实现）
 * 对应原 1DM 的定时任务：到指定时间自动开始下载（支持一次/每天重复）。
 * 鸿蒙无 Android 的 AlarmManager 等价物，定时靠应用启动时检查 + 前台运行时每分钟轮询；
 * 配合“启动时自动继续未完成下载”，能覆盖大多数定时场景。
 * 定时任务存在偏好里，应用重启也不丢。
 */
import preferences from '@ohos.data.preferences';
import { DownloadEngine } from './DownloadEngine';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_scheduler';

/** 一条定时任务 */
export class ScheduledTask {
  id: string = '';
  url: string = '';
  fileName: string = '';
  /** 执行时间（毫秒时间戳） */
  runAt: number = 0;
  /** 重复：once 一次，daily 每天 */
  repeat: string = 'once';
  enabled: boolean = true;

  constructor(url: string, fileName: string, runAt: number, repeat: string = 'once') {
    this.id = `${Date.now()}_${Math.floor(Math.random() * 100000)}`;
    this.url = url;
    this.fileName = fileName;
    this.runAt = runAt;
    this.repeat = repeat;
  }
}

export class Scheduler {
  private static instance: Scheduler | null = null;
  private prefs: preferences.Preferences | null = null;
  private tasks: ScheduledTask[] = [];
  private timerId: number = -1;
  /** 正在检查中的标志：setInterval 不等待上一轮，没这个锁会重复建任务重复下载 */
  private checking: boolean = false;

  static getInstance(): Scheduler {
    if (!Scheduler.instance) {
      Scheduler.instance = new Scheduler();
    }
    return Scheduler.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    try {
      const text: string = (await this.prefs.get('tasks', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string | number | boolean>>;
      this.tasks = Array.isArray(arr)
        ? arr.map((o) => {
          const t: ScheduledTask = new ScheduledTask(
            (o.url ?? '') as string, (o.fileName ?? '') as string,
            (o.runAt ?? 0) as number, (o.repeat ?? 'once') as string);
          t.id = (o.id ?? t.id) as string;
          t.enabled = (o.enabled ?? true) as boolean;
          return t;
        })
        : [];
    } catch (e) {
      this.tasks = [];
    }
    logInfo(`Scheduler 初始化完成，${this.tasks.length} 条定时任务`);
  }

  private async save(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    await this.prefs.put('tasks', JSON.stringify(this.tasks));
    await this.prefs.flush();
  }

  /** 新建一条定时任务 */
  async addTask(url: string, fileName: string, runAt: number, repeat: string = 'once'): Promise<ScheduledTask> {
    const task: ScheduledTask = new ScheduledTask(url, fileName, runAt, repeat);
    this.tasks.push(task);
    await this.save();
    return task;
  }

  async removeTask(id: string): Promise<void> {
    this.tasks = this.tasks.filter((t) => t.id !== id);
    await this.save();
  }

  async setEnabled(id: string, enabled: boolean): Promise<void> {
    const t: ScheduledTask | undefined = this.tasks.find((x) => x.id === id);
    if (t) {
      t.enabled = enabled;
      await this.save();
    }
  }

  getAllTasks(): ScheduledTask[] {
    return this.tasks.slice().sort((a, b) => a.runAt - b.runAt);
  }

  /** 启动轮询：每 60 秒检查一次到期的定时任务（应用在前台时） */
  startPolling(): void {
    if (this.timerId >= 0) {
      return;
    }
    this.timerId = setInterval(() => {
      this.checkDue().catch((e: Error) => {
        logWarn(`定时检查失败: ${e.message}`);
      });
    }, 60000);
  }

  stopPolling(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  /**
   * 检查并执行到期的定时任务（启动时也要调一次）。
   * 关键：不 await startTask——一个任务要下几十分钟，await 会把整个检查卡住，
   * 而在下载期间（每 60 秒一次的）下一轮检查又会跑一遍，把同一个定时任务重复建出来。
   * 现在的做法是：先把到期的任务从待执行集合里摘掉并落库，再异步启动下载。
   */
  async checkDue(): Promise<number> {
    if (this.checking) {
      return 0;
    }
    this.checking = true;
    try {
      const now: number = Date.now();
      const engine: DownloadEngine = DownloadEngine.getInstance();
      let started = 0;
      const remaining: ScheduledTask[] = [];
      const dueNow: ScheduledTask[] = [];
      for (const task of this.tasks) {
        if (!task.enabled || task.runAt > now) {
          remaining.push(task);
          continue;
        }
        dueNow.push(task);
        // 每天重复的：推到明天同一时间；一次性的直接丢弃
        if (task.repeat === 'daily') {
          const next: ScheduledTask = new ScheduledTask(task.url, task.fileName,
            task.runAt + 24 * 60 * 60 * 1000, task.repeat);
          next.id = task.id;
          next.enabled = task.enabled;
          remaining.push(next);
        }
      }
      // 先把“待执行集合”落库，再做网络/建任务动作：中途失败也不会重复触发
      if (dueNow.length > 0) {
        this.tasks = remaining;
        await this.save();
      }
      for (const task of dueNow) {
        try {
          const dl = await engine.addTask(task.url, task.fileName);
          // 不 await：startTask 会跑完整下载（可能几十分钟），这里只负责把它排进队列
          engine.startTask(dl.id).catch((e: Error) => {
            logWarn(`定时任务下载失败: ${e.message}`);
          });
          started++;
          logInfo(`定时任务已开始: ${task.url}`);
        } catch (e) {
          logWarn(`定时任务启动失败: ${(e as Error).message}`);
          // 建任务失败就把这条放回去，下次再试
          this.tasks.push(task);
          await this.save();
        }
      }
      return started;
    } finally {
      this.checking = false;
    }
  }
}
