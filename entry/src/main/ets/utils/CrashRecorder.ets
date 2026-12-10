/**
 * 崩溃记录（r123 新增）
 *
 * 目的：真机崩溃后往往只能看到“应用闪退”，没有任何线索。这里把两类崩溃写进应用目录下的
 * crash-log.txt（并同步进内存日志缓冲），下次打开“运行日志”页就能直接看到。
 *
 * 1. 进程崩溃 —— hiAppEvent 的 APP_CRASH 事件（JS 未捕获异常把进程干掉、native 崩溃都算这一类），
 *    系统在下次启动时回调，带上崩溃原因和进程名。
 * 2. 卡死无响应 —— hiAppEvent 的 APP_FREEZE 事件。
 *
 * 注：不再用 errorManager.registerErrorObserver —— API 26 里没有这个接口了（编译报 10505001）。
 * 进程崩溃的场景已经由 APP_CRASH 覆盖。
 *
 * 只记自己进程的事件，不需要任何系统权限；文件最多保留 60 行，不会越写越大。
 *
 * r547（崩溃取证补强，用户批准顺带件）：2026-12-10 一晨五崩，历史记录
 * 却只有「APP_CRASH + time」一行——旧实现只从事件参数里摘 reason /
 * app_process / time 三个字段，crash_type、异常对象（含 stack）等定案
 * 材料全被丢掉。本轮两处补强：
 * 1. 系统事件改全参数落盘：onReceive 里把 params 全部键值原样序列化
 *    （对象走 JSON.stringify），详情上限单独放宽到 MAX_EVENT_DETAIL，
 *    系统实际下发了什么就记什么，不再预设字段名。
 * 2. JS 未捕获异常自捕获：用 errorManager.setDefaultErrorHandler
 *    （API 21+；不用 on('error') 观察者——它捕获后应用不自动退出，
 *    还得自己补退出动作）链式注册：先把错误 name/message/stack 经
 *    record() 同步落盘，再把异常交回注册前的原 handler，崩溃行为与
 *    不装捕获时逐字一致。native 崩溃走不到这里，仍靠 APP_CRASH 全参
 *    数兜底。
 */
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import hiAppEvent from '@ohos.hiviewdfx.hiAppEvent';
import errorManager from '@ohos.app.ability.errorManager';
import { logError, logWarn } from './Logger';

const FILE_NAME: string = 'crash-log.txt';
/** 文件里最多留多少行（超了就重写成最后的 MAX_LINES 行） */
const MAX_LINES: number = 60;
/** 单条详情最长多少字符（堆栈可能很长） */
const MAX_DETAIL: number = 600;
/** r547：系统崩溃事件 / JS 异常记录的详情上限（全参数 + 堆栈比摘要长得多） */
const MAX_EVENT_DETAIL: number = 4000;

export class CrashRecorder {
  private static started: boolean = false;
  private static path: string = '';
  private static loaded: boolean = false;

  /** 在 Ability.onCreate 里调一次 */
  static init(context: common.Context): void {
    if (CrashRecorder.started) {
      return;
    }
    CrashRecorder.started = true;
    try {
      CrashRecorder.path = `${context.filesDir}/${FILE_NAME}`;
    } catch (e) {
      CrashRecorder.path = '';
    }
    CrashRecorder.registerSystemCrash();
    CrashRecorder.registerJsErrorTrap();
  }

  /**
   * r547：JS 未捕获异常自捕获——setDefaultErrorHandler 链式注册：先把
   * 错误名/消息/堆栈同步落盘（record 写文件是同步的，赶在进程死前），
   * 再交回注册前的原 handler 走默认崩溃流程，行为与未注册时一致。
   * 注册失败只记一行警告，绝不影响启动。
   */
  private static registerJsErrorTrap(): void {
    try {
      let prevHandler: errorManager.ErrorHandler | undefined = undefined;
      prevHandler = errorManager.setDefaultErrorHandler((err: Error): void => {
        try {
          const stack: string = err.stack !== undefined && err.stack !== null ? err.stack : '';
          CrashRecorder.record('JS 未捕获异常',
            `name=${err.name} message=${err.message} stack=${stack}`, MAX_EVENT_DETAIL);
        } catch (e) {
          // 记不下来也不能拦住原 handler
        }
        if (prevHandler) {
          prevHandler(err);
        }
      });
    } catch (e) {
      logWarn(`注册 JS 错误捕获失败: ${(e as Error).message}`);
    }
  }

  /** 进程崩溃 / 卡死：由系统在下次启动时回调，参数里带原因和进程名 */
  private static registerSystemCrash(): void {
    try {
      hiAppEvent.addWatcher({
        name: 'onedm_crash_watcher',
        appEventFilters: [
          // OS 域的崩溃/卡死事件按 **名字** 过滤（names），不是 eventTypes：
          // EventType 枚举只有 FAULT / STATISTIC / SECURITY / BEHAVIOR，没有 APP_CRASH；
          // APP_CRASH / APP_FREEZE 是 hiAppEvent.event 下的字符串常量。
          // 用字面量最稳：names 的类型就是 string[]，不依赖 hiAppEvent.event 常量在各版本里叫什么
          { domain: hiAppEvent.domain.OS, names: ['APP_CRASH', 'APP_FREEZE'] }
        ],
        onReceive: (domain: string, appEventGroups: Array<hiAppEvent.AppEventGroup>): void => {
          try {
            for (const group of appEventGroups) {
              for (const info of group.appEventInfos) {
                // r547：全参数原样落盘——系统下发什么记什么（crash_type /
                // reason / 异常对象含 stack 都在其中），不再只摘三个字段；
                // 值是对象的走 JSON.stringify，序列化失败退占位符
                const params = info.params as Record<string, Object>;
                let detail: string = '';
                for (const k of Object.keys(params)) {
                  const v: Object | undefined = params[k];
                  if (v === undefined || v === null) {
                    continue;
                  }
                  let vs: string = '';
                  if (typeof v === 'string') {
                    vs = v as string;
                  } else if (typeof v === 'object') {
                    try {
                      vs = JSON.stringify(v);
                    } catch (e) {
                      vs = '[不可序列化]';
                    }
                  } else {
                    vs = `${v}`;
                  }
                  detail += ` ${k}=${vs}`;
                }
                // 事件类型在 AppEventInfo 上（AppEventGroup 没有 eventType 字段），name 就是事件名
                CrashRecorder.record(`系统事件 ${info.name}`, detail, MAX_EVENT_DETAIL);
              }
            }
          } catch (e) {
            // 参数结构拿不到就算了，不能因为记日志再崩一次
          }
        }
      });
    } catch (e) {
      logWarn(`注册系统崩溃监听失败: ${(e as Error).message}`);
    }
  }

  private static fullTime(): string {
    const d: Date = new Date();
    const p2 = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())} ` +
      `${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}`;
  }

  /** 写一条崩溃记录：文件（跨启动保留）+ 内存日志（当场可见）。
   * r547：cap 可放宽详情上限（系统事件全参数 / JS 异常堆栈用），默认仍 600。 */
  static record(title: string, detail: string, cap: number = MAX_DETAIL): void {
    let text: string = detail.replace(/\r/g, ' ').replace(/\n/g, ' | ');
    if (text.length > cap) {
      text = `${text.substring(0, cap)}…`;
    }
    const line: string = `${CrashRecorder.fullTime()} | ${title} | ${text}`;
    CrashRecorder.appendLine(line);
    logError(`崩溃: ${title} — ${text}`);
  }

  private static appendLine(line: string): void {
    if (CrashRecorder.path.length === 0) {
      return;
    }
    try {
      const file = fs.openSync(CrashRecorder.path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
      try {
        fs.writeSync(file.fd, `${line}\n`);
      } finally {
        fs.closeSync(file);
      }
      CrashRecorder.trimIfNeeded();
    } catch (e) {
      // 写不进去就只留内存里那条
    }
  }

  /** 文件超过 MAX_LINES 行就重写一遍，只留最后 MAX_LINES 行 */
  private static trimIfNeeded(): void {
    try {
      const lines: string[] = CrashRecorder.readLines();
      if (lines.length <= MAX_LINES) {
        return;
      }
      const kept: string[] = lines.slice(lines.length - MAX_LINES);
      const file = fs.openSync(CrashRecorder.path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, kept.join('\n') + '\n');
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      // 忽略
    }
  }

  private static readLines(): string[] {
    const out: string[] = [];
    if (CrashRecorder.path.length === 0) {
      return out;
    }
    try {
      if (!fs.accessSync(CrashRecorder.path)) {
        return out;
      }
      const text: string = fs.readTextSync(CrashRecorder.path);
      for (const raw of text.split('\n')) {
        const l: string = raw.trim();
        if (l.length > 0) {
          out.push(l);
        }
      }
    } catch (e) {
      // 读不到算空
    }
    return out;
  }

  /**
   * 把历史崩溃记录倒进内存日志（启动时调一次，别重复调，否则会看到两份）。
   * 每条前面标「上次运行崩溃」，并保留当时的时间，方便和这份日志对比。
   */
  static loadIntoMemory(): void {
    if (CrashRecorder.loaded) {
      return;
    }
    CrashRecorder.loaded = true;
    const lines: string[] = CrashRecorder.readLines();
    if (lines.length === 0) {
      return;
    }
    logError(`发现 ${lines.length} 条历史崩溃记录（下面逐条列出）`);
    for (const l of lines) {
      logError(`上次运行崩溃: ${l}`);
    }
  }

  /** 清空崩溃记录文件（运行日志页点“清空”时一起清） */
  static clearFile(): void {
    if (CrashRecorder.path.length === 0) {
      return;
    }
    try {
      const file = fs.openSync(CrashRecorder.path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.closeSync(file);
    } catch (e) {
      // 忽略
    }
  }

  /** 崩溃记录文件路径（供日志页显示/导出） */
  static filePath(): string {
    return CrashRecorder.path;
  }
}
