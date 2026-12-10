/**
 * 日志工具（原创实现）
 * 统一封装 HiLog，下载/嗅探/抓取等模块共用。
 *
 * r99 起额外保留一份**内存环形缓冲**：真机上没法看 hilog（没 PC、开发者模式也懒得开），
 * 所以应用内新增“运行日志”页直接读这份缓冲，排查问题（嗅探到哪些地址、哪些请求被广告拦截拦了、
 * 播放器 readyState/错误码是多少）不用再靠猜。
 *
 * r249 起日志**落盘**：内存缓冲进程一崩就全丢（用户 2026-11-24 反馈“崩了重开日志没了”），
 * 所以每次记日志都异步追加写进沙箱里的 runtime-log.txt（不阻塞主线程，写失败静默跳过），
 * 文件超过 2MB 就滚动、只留尾部（最新的行）。启动时把文件里最近 800 条读回内存缓冲，
 * 崩了重开也能看到崩之前的行；导出日志优先读这个落盘文件，不再只导内存里那 400 条。
 */
import hilog from '@ohos.hilog';
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';

const DOMAIN = 0x0001;
const TAG = 'OneDM Lite';
/** 缓冲上限：条目太多会占内存，800 条足够看一轮现象 */
const MAX_LOGS: number = 800;
/** 落盘文件名（应用沙箱 files 目录，崩了文件还在） */
const PERSIST_FILE_NAME: string = 'runtime-log.txt';
/** 落盘文件超过这个大小就滚动，只留尾部（最新的行） */
const MAX_FILE_BYTES: number = 2 * 1024 * 1024;
/** 每追加这么多行才检查一次文件大小（别每行都 stat） */
const ROTATE_CHECK_EVERY: number = 200;

/** 一条日志（运行日志页用）
 * r537：seq = 全局单调发号（remember 时领号；启动恢复的历史条目领负数号，
 * 见 restoreFromFile），只作运行日志页 ForEach 的稳定 key——旧 key 含下标，
 * 新日志一插队全表 key 全变、整表销毁重建（滑动中文字重叠发花的元凶） */
export interface LogEntry {
  time: string;
  level: string;
  msg: string;
  seq: number;
}

/** r537：日志发号器（新条目从 0 递增；恢复条目用负数段，永不相撞） */
let nextLogSeq: number = 0;
let restoreLogSeq: number = -1;

const logBuffer: LogEntry[] = [];
/** 落盘文件完整路径（init 之前为空，记日志只走内存） */
let logFilePath: string = '';
let loggerReady: boolean = false;
/** 串行化落盘写操作（open→写→关），写日志本身绝不能把应用拖垮 */
let writeChain: Promise<void> = Promise.resolve();
let appendedSinceRotateCheck: number = 0;

function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

function timeText(): string {
  const d: Date = new Date();
  return `${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`;
}

/**
 * EntryAbility.onCreate 里最先调一次：定下落盘路径，并把上次运行的日志读回内存。
 * 只调一次有效；重复调直接返回。
 */
export function initLogger(context: common.Context): void {
  if (loggerReady) {
    return;
  }
  loggerReady = true;
  try {
    logFilePath = `${context.filesDir}/${PERSIST_FILE_NAME}`;
  } catch (e) {
    logFilePath = '';
    return;
  }
  restoreFromFile();
}

/** 把落盘文件里最近 MAX_LOGS 条读回内存缓冲（插到最前面，崩之前的行在先）。 */
function restoreFromFile(): void {
  fs.readText(logFilePath).then((text: string): void => {
    const entries: LogEntry[] = [];
    for (const raw of text.split('\n')) {
      const m: RegExpMatchArray | null = raw.match(/^(\d{2}:\d{2}:\d{2}) ([IWE]) (.*)$/);
      if (m) {
        entries.push({ time: m[1], level: m[2], msg: m[3], seq: restoreLogSeq-- });
      }
    }
    if (entries.length === 0) {
      return;
    }
    const kept: LogEntry[] = entries.slice(Math.max(0, entries.length - MAX_LOGS));
    for (let i: number = kept.length - 1; i >= 0; i--) {
      logBuffer.unshift(kept[i]);
    }
    if (logBuffer.length > MAX_LOGS) {
      logBuffer.splice(0, logBuffer.length - MAX_LOGS);
    }
  }).catch((): void => {
    // 没有落盘文件（第一次启动）或读失败，都算没有
  });
}

/** 异步追加一行到落盘文件（串行写，失败静默跳过，绝不阻塞调用方）。 */
function persistLine(line: string): void {
  if (logFilePath.length === 0) {
    return;
  }
  writeChain = writeChain.then(async (): Promise<void> => {
    try {
      const file: fs.File = await fs.open(logFilePath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
      try {
        await fs.write(file.fd, line);
      } finally {
        await fs.close(file);
      }
      appendedSinceRotateCheck++;
      if (appendedSinceRotateCheck >= ROTATE_CHECK_EVERY) {
        appendedSinceRotateCheck = 0;
        await rotateIfNeeded();
      }
    } catch (e) {
      // 写盘失败静默跳过：日志不能反过来把应用拖垮
    }
  }).catch((): void => {
    // 链上任何一步抛错都吞掉，保证后续日志还能继续写
  });
}

/** 落盘文件超过 MAX_FILE_BYTES 就重写一遍，只留后一半（最新的行）。 */
async function rotateIfNeeded(): Promise<void> {
  try {
    const st: fs.Stat = await fs.stat(logFilePath);
    if (st.size <= MAX_FILE_BYTES) {
      return;
    }
    const text: string = await fs.readText(logFilePath);
    const keepFrom: number = Math.floor(text.length / 2);
    let cut: number = text.indexOf('\n', keepFrom);
    if (cut < 0) {
      cut = keepFrom;
    }
    const tail: string = text.substring(cut + 1);
    const file: fs.File = await fs.open(logFilePath, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      await fs.write(file.fd, tail);
    } finally {
      await fs.close(file);
    }
  } catch (e) {
    // 滚动失败就下次再试，不影响记日志
  }
}

function remember(level: string, msg: string): void {
  const t: string = timeText();
  logBuffer.push({ time: t, level: level, msg: msg, seq: nextLogSeq++ });
  if (logBuffer.length > MAX_LOGS) {
    logBuffer.splice(0, logBuffer.length - MAX_LOGS);
  }
  // 落盘：一行一条，换行符抹掉，保证文件里每条占一行
  persistLine(`${t} ${level} ${msg.replace(/\r/g, ' ').replace(/\n/g, ' | ')}\n`);
}

/** 取最近的日志（时间从早到晚），供“运行日志”页展示；默认取满缓冲（r249：400→800）。 */
export function getRecentLogs(limit: number = 800): LogEntry[] {
  const start: number = Math.max(0, logBuffer.length - limit);
  return logBuffer.slice(start);
}

/** 清空缓冲（落盘文件也一起截断，否则下次启动又把旧日志读回来，看起来像没清干净）。 */
export function clearLogs(): void {
  logBuffer.splice(0, logBuffer.length);
  if (logFilePath.length === 0) {
    return;
  }
  writeChain = writeChain.then(async (): Promise<void> => {
    try {
      const file: fs.File = await fs.open(logFilePath, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      await fs.close(file);
    } catch (e) {
      // 忽略
    }
  }).catch((): void => {
  });
}

/**
 * 读落盘日志全文（导出日志用）：崩之前的行也在里面。
 * 先等排队的追加写完再读，避免刚记的几行还没落盘就被漏掉；读不到返回 ''。
 */
export async function readPersistedLogText(): Promise<string> {
  if (logFilePath.length === 0) {
    return '';
  }
  try {
    await writeChain;
  } catch (e) {
    // 忽略
  }
  try {
    return await fs.readText(logFilePath);
  } catch (e) {
    return '';
  }
}

export function logInfo(msg: string): void {
  remember('I', msg);
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

export function logWarn(msg: string): void {
  remember('W', msg);
  hilog.warn(DOMAIN, TAG, '%{public}s', msg);
}

export function logError(msg: string): void {
  remember('E', msg);
  hilog.error(DOMAIN, TAG, '%{public}s', msg);
}
