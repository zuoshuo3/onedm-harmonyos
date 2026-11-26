/**
 * 挂载里程碑（r143 临时诊断）
 *
 * 点浏览器就闪退，但内存日志随进程一起丢，崩溃前走到了哪一步永远看不到。
 * 这里把浏览器页挂载的关键节点写进应用目录下的 mount-trace.txt（跨启动保留），
 * 下次启动时由 EntryAbility.onCreate 倒进内存日志，打开“运行日志”页就能看到。
 * 找到原因后删掉。
 */
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import { logInfo } from './Logger';

const FILE_NAME: string = 'mount-trace.txt';

export class MountTrace {
  private static path: string = '';

  /** 在 Ability.onCreate 里调一次（和 CrashRecorder.init 一起） */
  static init(context: common.Context): void {
    try {
      MountTrace.path = `${context.filesDir}/${FILE_NAME}`;
    } catch (e) {
      MountTrace.path = '';
    }
  }

  /** 写一条里程碑：文件（跨启动保留）+ 内存日志（当场可见） */
  static append(step: string): void {
    const line: string = `${MountTrace.fullTime()} | ${step}`;
    if (MountTrace.path.length > 0) {
      try {
        const file = fs.openSync(MountTrace.path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
        try {
          fs.writeSync(file.fd, `${line}\n`);
        } finally {
          fs.closeSync(file);
        }
      } catch (e) {
        // 写不进去就算了，不能因为记日志再崩一次
      }
    }
    logInfo(`挂载: ${step}`);
  }

  /**
   * 启动时把上次留下的里程碑倒进内存日志，然后清空文件（下次挂载从头记）。
   * 在 EntryAbility.onCreate 里、CrashRecorder.loadIntoMemory 之后调一次。
   */
  static loadIntoMemory(): void {
    if (MountTrace.path.length === 0) {
      return;
    }
    try {
      if (!fs.accessSync(MountTrace.path)) {
        return;
      }
      const text: string = fs.readTextSync(MountTrace.path);
      const lines: string[] = [];
      for (const raw of text.split('\n')) {
        const l: string = raw.trim();
        if (l.length > 0) {
          lines.push(l);
        }
      }
      if (lines.length === 0) {
        return;
      }
      logInfo(`发现 ${lines.length} 条挂载里程碑（下面逐条列出）`);
      for (const l of lines) {
        logInfo(`上次挂载: ${l}`);
      }
      const file = fs.openSync(MountTrace.path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.closeSync(file);
    } catch (e) {
      // 读不到算空
    }
  }

  private static fullTime(): string {
    const d: Date = new Date();
    const p2 = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())} ` +
      `${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}`;
  }
}
