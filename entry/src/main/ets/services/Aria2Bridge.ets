/**
 * Aria2 NAPI 桥接的 ArkTS 侧入口（r247）。
 * 静态 import 'libentry.so'：如果 .so 缺失/加载失败，import 抛错；
 * 调用方（HlsDownloader/DownloadEngine）用动态 import 加载本模块，
 * 捕获失败后退回原有下载路径，应用不会因此起不来。
 *
 * r253：NAPI 侧的配置不再写死，调用方只传 url/outPath/请求头/可选 Range，
 * 会话选项每次下载都按 SettingsStore 里的 Aria2 设置现拼（aria2OptionsString）
 * 当第 5 个参数传给 native；默认值 = 用户实测能下通的那套（奇妙下载截图，2026-11-24）：
 * User-Agent Transmission/2.94，16 线程，最小分片 20MB，单服务器 16 连接，
 * 超时 60s，重试 5 次，预分配 none，磁盘缓存 16MB，断点续传开。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import aria2 from 'libentry.so';
import { SettingsStore } from './SettingsStore';
import { logWarn } from '../utils/Logger';

/** 把请求头 Record 转成 "Key: Value\r\n..." 串（native 侧按行拆）。 */
function headersToString(headers: Record<string, string>): string {
  let s: string = '';
  for (const k of Object.keys(headers)) {
    const v: string = headers[k] ?? '';
    if (v.length > 0) {
      s += `${k}: ${v}\r\n`;
    }
  }
  return s;
}

/** Aria2 下载进度回调：completed 已下载字节，total 总字节（未知为 0）。 */
export type Aria2ProgressCallback = (completed: number, total: number) => void;

/** Aria2 下载单个文件到 outPath（outPath 父目录须已存在）。成功 resolve，失败 reject。
 *  r253：可选 onProgress，下载进行中约每 200ms 报一次进度。 */
export async function download(url: string, outPath: string,
  headers: Record<string, string>, range?: string,
  onProgress?: Aria2ProgressCallback): Promise<void> {
  await downloadOrThrow(url, outPath, headers, range, onProgress);
}

/**
 * r250：下载失败时，把 native 侧留下的 aria2.log 尾部（约 2KB）记进运行日志，再删掉
 * 日志文件。native 侧失败时不删 aria2.log（成功时才删），所以这里能读到 Aria2 底层
 * 的失败原文；下次用户发来的日志里直接有真原因，不用再猜。读不到/删不掉都不阻塞。
 * 注意：下载是全局锁串行的，这里在同一轮调用里同步读完就删，不会和下一轮的日志撞上。
 */
function dumpAria2LogTail(outPath: string): void {
  const slash: number = outPath.lastIndexOf('/');
  const dir: string = slash > 0 ? outPath.substring(0, slash) : '.';
  const logPath: string = dir + '/aria2.log';
  try {
    const text: string = fs.readTextSync(logPath);
    if (text.length > 0) {
      const tail: string = text.length > 2048 ? text.substring(text.length - 2048) : text;
      const lines: string[] = tail.split('\n')
        .map((l: string): string => l.trim())
        .filter((l: string): boolean => l.length > 0);
      const kept: string[] = lines.slice(Math.max(0, lines.length - 5));
      for (const line of kept) {
        const shown: string = line.length > 200 ? '...' + line.substring(line.length - 197) : line;
        logWarn('Aria2 日志: ' + shown);
      }
    }
  } catch (e) {
    // 读不到（文件不存在/已被删）也不阻塞
  }
  try {
    fs.unlinkSync(logPath);
  } catch (e) {
    // 删不掉也不阻塞
  }
}

/** 调 native 下载；失败时先把 aria2.log 尾部记进运行日志、删掉日志文件，再把原错抛回。 */
async function downloadOrThrow(url: string, outPath: string,
  headers: Record<string, string>, range?: string,
  onProgress?: Aria2ProgressCallback): Promise<void> {
  try {
    await aria2.downloadAria2(url, outPath, headersToString(headers), range ?? '',
      SettingsStore.getInstance().aria2OptionsString(), onProgress);
  } catch (e) {
    dumpAria2LogTail(outPath);
    // ArkTS 不允许 throw 任意类型：是 Error 就原样抛，否则包成 Error（HlsDownloader 同款写法）。
    throw e instanceof Error ? e : new Error(`${e}`);
  }
}

/** Aria2 拉文本（清单）：下到 tmpPath，读成字符串，删临时文件。 */
export async function fetchText(url: string, headers: Record<string, string>,
  tmpPath: string): Promise<string> {
  try {
    await downloadOrThrow(url, tmpPath, headers, '');
    const stat: fs.Stat = fs.statSync(tmpPath);
    if (stat.size <= 0) {
      throw new Error('Aria2 拉到的文件是空的');
    }
    return fs.readTextSync(tmpPath);
  } finally {
    try {
      fs.unlinkSync(tmpPath);
    } catch (e) {
      // 临时文件删不掉也不阻塞
    }
  }
}

/**
 * Aria2 拉二进制（分片/密钥/初始化分片）：下到 tmpPath，读成 ArrayBuffer，删临时文件。
 * range 为 "start-end" 时只取该区间（BYTERANGE 分片用；aria2 内部发 Range 请求头）。
 * r253：可选 onProgress，下载进行中约每 200ms 报一次进度。
 */
export async function fetchArrayBuffer(url: string, headers: Record<string, string>,
  tmpPath: string, range?: string, onProgress?: Aria2ProgressCallback): Promise<ArrayBuffer> {
  try {
    await downloadOrThrow(url, tmpPath, headers, range, onProgress);
    const stat: fs.Stat = fs.statSync(tmpPath);
    if (stat.size <= 0) {
      throw new Error('Aria2 拉到的文件是空的');
    }
    const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
    try {
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      fs.readSync(f.fd, buf);
      return buf;
    } finally {
      fs.closeSync(f);
    }
  } finally {
    try {
      fs.unlinkSync(tmpPath);
    } catch (e) {
      // 临时文件删不掉也不阻塞
    }
  }
}

/** Aria2 拉文本并返回字节（解密密钥等要原始字节时用，不经过 TextDecoder）。 */
export async function fetchBytes(url: string, headers: Record<string, string>,
  tmpPath: string, range?: string): Promise<Uint8Array> {
  const buf: ArrayBuffer = await fetchArrayBuffer(url, headers, tmpPath, range);
  return new Uint8Array(buf);
}
