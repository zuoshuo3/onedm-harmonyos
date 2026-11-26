/**
 * 媒体转码（原创实现）
 * 对应原 1DM 的 FFmpeg 转码功能（convert_ts_files / merge_video / 提取音频）：
 * - TS 转 MP4：先走 FFmpeg 流复制重封装（不重编码，快且无损）；失败再退回系统
 *   AVTranscoder（重编码）。FFmpeg 模块不可用（.so 缺失/加载失败）时也直接走系统转码。
 *   r156 诊断结论：.so 加载没问题（“模块已加载”出现），r156 无新崩溃，系统转码成功；
 *   闪退在 FFmpeg 重封装执行里。r157 重新启用重封装，native 加里程碑追踪（写进
 *   ffmpeg-trace.txt，启动时倒进日志）定位崩溃点。
 * - 提取音频：系统 AVTranscoder（只留音轨，转成 M4A），不变。
 * - 音视频合并：FFmpeg（流复制），之前明确不支持，系统转码做不了，没有兜底。
 * 注意：FFmpeg 重封装是无损的（流复制），画质/音质与原文件一致；系统转码是重新编码，
 * 画质/音质取决于码率设置。
 */
import fs from '@ohos.file.fs';
import media from '@ohos.multimedia.media';
import { logInfo, logWarn } from '../utils/Logger';

/** 转码进度回调：已写出字节数、源文件字节数、已用毫秒（用输出文件大小轮询估算） */
export type TranscodeProgress = (dstSize: number, srcSize: number, elapsedMs: number) => void;

/** FFmpeg 桥接的函数形状（与 services/FfmpegBridge.ets 对应）。 */
interface FfmpegBridge {
  remux: (input: string, output: string) => Promise<void>;
  merge: (video: string, audio: string, output: string) => Promise<void>;
  downloadHls: (url: string, output: string, headers: string) => Promise<void>;
  setTracePath: (path: string) => void;
}

export class MediaConverter {
  /** r157：重新启用，native 里程碑追踪定位崩溃点。 */
  private static readonly FFMPEG_REMUX_ENABLED = true;
  /** FFmpeg 桥接：undefined=还没试过加载，null=加载失败（走系统转码），对象=可用。 */
  private static ffmpegBridge: FfmpegBridge | null | undefined = undefined;
  /** r157 native 追踪文件路径（filesDir/ffmpeg-trace.txt），EntryAbility.onCreate 里设。 */
  private static tracePath: string = '';

  /** r157：记下 native 追踪文件路径（只存路径，不触发 .so 加载；getFfmpeg 加载成功后才传给 native）。 */
  static setTracePath(path: string): void {
    MediaConverter.tracePath = path;
  }

  /** r157：启动时把上次 FFmpeg 重封装留下的 native 里程碑倒进内存日志，然后清空文件（照着 MountTrace.loadIntoMemory 的做法）。 */
  static loadTraceIntoMemory(): void {
    if (MediaConverter.tracePath.length === 0) {
      return;
    }
    try {
      if (!fs.accessSync(MediaConverter.tracePath)) {
        return;
      }
      const text: string = fs.readTextSync(MediaConverter.tracePath);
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
      logInfo(`发现 ${lines.length} 条 FFmpeg 追踪记录（下面逐条列出）`);
      for (const l of lines) {
        logInfo(`上次 FFmpeg 追踪: ${l}`);
      }
      const file = fs.openSync(MediaConverter.tracePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.closeSync(file);
    } catch (e) {
      // 读不到算空
    }
  }

  /** 懒加载 FFmpeg 桥接（动态 import，.so 缺失/加载失败时返回 null，不抛错）。 */
  private static async getFfmpeg(): Promise<FfmpegBridge | null> {
    if (MediaConverter.ffmpegBridge !== undefined) {
      return MediaConverter.ffmpegBridge;
    }
    try {
      logInfo('FFmpeg: 开始加载模块');
      // 动态 import 的返回类型就是 FfmpegBridge 模块的命名空间类型
      // （remux/merge 签名与 FfmpegBridge 接口一致），直接赋值，不用 as unknown
      //（ArkTS 禁 unknown）。
      const mod: FfmpegBridge = await import('./FfmpegBridge');
      logInfo('FFmpeg: 模块已加载');
      if (MediaConverter.tracePath.length > 0) {
        try {
          mod.setTracePath(MediaConverter.tracePath);
        } catch (e) {
          // 设不上就算了，不影响重封装
        }
      }
      MediaConverter.ffmpegBridge = mod;
      return mod;
    } catch (e) {
      logWarn(`FFmpeg 模块不可用，走系统转码: ${(e as Error).message}`);
      MediaConverter.ffmpegBridge = null;
      return null;
    }
  }

  /** 把一个 TS（或其它视频）文件转成 MP4，返回输出路径。
   * 先试 FFmpeg 流复制重封装（快、无损），失败再退回系统 AVTranscoder（重编码）。 */
  static async convertToMp4(srcPath: string, dstPath: string, onProgress?: TranscodeProgress): Promise<string> {
    const bridge: FfmpegBridge | null = await MediaConverter.getFfmpeg();
    if (bridge && MediaConverter.FFMPEG_REMUX_ENABLED) {
      try {
        await MediaConverter.remuxWithProgress(bridge, srcPath, dstPath, onProgress);
        logInfo(`FFmpeg 重封装完成: ${srcPath} -> ${dstPath}`);
        return dstPath;
      } catch (e) {
        logWarn(`FFmpeg 重封装失败，退回系统转码: ${(e as Error).message}`);
        // 删掉 FFmpeg 可能留下的半截输出，系统转码会 TRUNC 重写
        try {
          fs.unlinkSync(dstPath);
        } catch (err) {
          // 忽略
        }
      }
    } else if (bridge) {
      logWarn('FFmpeg 重封装已临时禁用（r156 诊断），走系统转码');
    }
    return await MediaConverter.transcode(srcPath, dstPath, false, onProgress);
  }


  /** 从视频里只提取音频，转成 M4A，返回输出路径（系统转码，不变） */
  static async extractAudio(srcPath: string, dstPath: string, onProgress?: TranscodeProgress): Promise<string> {
    return await MediaConverter.transcode(srcPath, dstPath, true, onProgress);
  }

  /** FFmpeg 重封装（带输出文件大小轮询进度）。 */
  private static async remuxWithProgress(bridge: FfmpegBridge, srcPath: string, dstPath: string,
    onProgress?: TranscodeProgress): Promise<void> {
    const srcSize: number = MediaConverter.fileSize(srcPath);
    const startMs: number = Date.now();
    let timerId = -1;
    try {
      if (onProgress) {
        timerId = setInterval(() => {
          try {
            const dstSize: number = fs.statSync(dstPath).size;
            onProgress(dstSize, srcSize, Date.now() - startMs);
          } catch (e) {
            // 读不到就跳过这一次
          }
        }, 500);
      }
      await bridge.remux(srcPath, dstPath);
    } finally {
      if (timerId >= 0) {
        clearInterval(timerId);
      }
    }
  }

  private static fileSize(path: string): number {
    try {
      return fs.statSync(path).size;
    } catch (e) {
      return 0;
    }
  }

  private static async transcode(srcPath: string, dstPath: string, audioOnly: boolean,
    onProgress?: TranscodeProgress): Promise<string> {
    const srcFile: fs.File = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
    const dstFile: fs.File = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    const transcoder: media.AVTranscoder = await media.createAVTranscoder();
    let srcSize = 0;
    try {
      srcSize = fs.statSync(srcPath).size;
    } catch (e) {
      srcSize = 0;
    }
    const startMs: number = Date.now();
    let timerId = -1;
    try {
      transcoder.fdSrc = { fd: srcFile.fd };
      transcoder.fdDst = dstFile.fd;
      const config: media.AVTranscoderConfig = {
        fileFormat: media.ContainerFormatType.CFT_MPEG_4,
        audioCodec: media.CodecMimeType.AUDIO_AAC,
        audioBitrate: 128000
      };
      if (!audioOnly) {
        config.videoCodec = media.CodecMimeType.VIDEO_AVC;
        // 2 Mbps：手机端重新编码 4 Mbps 会长时间满载（明显发热），2 Mbps 在手机屏幕上画质差别很小
        config.videoBitrate = 2000000;
      }
      await transcoder.prepare(config);
      const done: Promise<void> = new Promise<void>((resolve: (v: void) => void, reject: (e: Error) => void) => {
        transcoder.on('complete', () => {
          resolve();
        });
        transcoder.on('error', (err: BusinessError) => {
          reject(new Error(`转码失败: ${err.message}`));
        });
      });
      await transcoder.start();
      // 每 500ms 读一次输出文件大小，推给调用方显示进度
      if (onProgress) {
        timerId = setInterval(() => {
          try {
            const dstSize: number = fs.statSync(dstPath).size;
            onProgress(dstSize, srcSize, Date.now() - startMs);
          } catch (e) {
            // 读不到就跳过这一次
          }
        }, 500);
      }
      await done;
      logInfo(`转码完成: ${srcPath} -> ${dstPath}`);
      return dstPath;
    } catch (e) {
      const msg: string = (e as Error).message;
      logWarn(`转码失败: ${msg}`);
      throw new Error(msg);
    } finally {
      if (timerId >= 0) {
        clearInterval(timerId);
      }
      await transcoder.release();
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
    }
  }
}
