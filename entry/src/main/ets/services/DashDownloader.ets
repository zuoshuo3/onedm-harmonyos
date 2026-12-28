/**
 * r587/r751：DASH（MPD 静态 VOD）双轨下载。
 *
 * 流程：拉清单 → MpdParser 选轨（所选画质或最高码率视频/音频轨）→
 * 分片流式落到批次 part 文件、按序拼进稳定轨文件 → MediaConverter
 * 流复制合并到独立临时输出 → 校验后原子提交到成品路径。
 *
 * r751 机制（593 审查带回）：
 * - 运行代次：每次 download 分配 generation，旧实例的迟到回调/收尾
 *   只认当前代次，恢复同任务不会与旧实例同时写同一临时文件；
 *   pause/cancel 只登记在跑任务，实例退出统一清除登记不积累。
 * - 分片级续传：稳定轨文件 + 续传元数据（version 3，含轨道指纹/
 *   画质/时长）记录已完成分片数与字节数，暂停/失败保留、恢复校验
 *   指纹后截断到记录字节续下，清单或画质变化整轨重下。
 * - 双轨完整缓存：双轨下完但合并失败/暂停时发布 ready 缓存，
 *   下次认领后只重试合并，不重下分片；认领/发布都逐文件 rename
 *   并可回滚，元数据含完整轨道信息逐字节对账。
 * - 分片请求头按分片域名重新生成，跨站剥离 Cookie 等敏感凭据；
 *   整文件/大范围分片走 streamToFile 流式写盘不整段进内存；
 *   零长度/Range 长度不符在重试范围内校验；拼轨短写循环补齐。
 * - 合并/单轨复制都先落独立临时文件，返回后复查暂停/取消，
 *   仅正常运行时提交成品，取消清理输出不留半成品。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { HttpClient, StreamResult, StreamStopDecision } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';
import { DashManifest, DashSegment, DashTrack, looksLikeMpdText, parseMpd } from './MpdParser';
import { MediaConverter } from './MediaConverter';
import { TempDirs } from './TempDirs';
import { readFully, writeFully } from '../utils/FsIo';
import { copyFileChunked } from '../utils/ChunkedFileCopy';
import { isSensitiveHeaderName, sameSiteUrl } from '../utils/UrlUtils';

const BATCH: number = 8; // r974 DASH 总配额 8（视频 6 + 音频 2）
const DASH_WINDOW: number = 12; // r971 乱序缓冲窗口上限，防队头阻塞膨胀
const SEG_RETRIES: number = 3;
const DASH_TAIL_RACE_MS: number = 3000; // r973 尾片慢竞速阈值
const DASH_TAIL_RACE_MAX: number = 2; // r973 同时竞速的尾片上限

/** r973 音视频并行共享配额：总在途 <=6，单轨 <=4（双轨时保另一轨
 * 至少 2 路，音频小片不再等视频整轨下完）；任一轨终局失败置 failure，
 * 另一轨在途分片随即中止，检查点保留已拼轨进度。 */
class DashSharedPool {
  limit: number = BATCH;
  perTrackLimit: number = BATCH;
  trackLimits: Map<string, number> = new Map<string, number>();
  inFlight: number = 0;
  perTrack: Map<string, number> = new Map<string, number>();
  failure: string = '';

  tryAcquire(trackKey: string): boolean {
    if (this.failure.length > 0 || this.inFlight >= this.limit) {
      return false;
    }
    const mine: number = this.perTrack.get(trackKey) ?? 0;
    const cap: number = this.trackLimits.get(trackKey) ?? this.perTrackLimit;
    if (mine >= cap) {
      return false;
    }
    this.inFlight++;
    this.perTrack.set(trackKey, mine + 1);
    return true;
  }

  /** 尾片竞速可突破单轨上限（尾部在途已满单轨额时仍能起竞速），
   * 但不突破总配额，防连接数失控发烫 */
  tryAcquireRace(trackKey: string): boolean {
    if (this.failure.length > 0 || this.inFlight >= this.limit) {
      return false;
    }
    this.inFlight++;
    this.perTrack.set(trackKey, (this.perTrack.get(trackKey) ?? 0) + 1);
    return true;
  }

  release(trackKey: string): void {
    this.inFlight = Math.max(0, this.inFlight - 1);
    const mine: number = this.perTrack.get(trackKey) ?? 0;
    this.perTrack.set(trackKey, Math.max(0, mine - 1));
  }
}

/** r973 双轨并行进度记账：base=续传已完成字节，appended/received 按轨
 * 分开记，downloadedSize = base + 已拼 + 在途已收（竞速重复片取大不双计） */
class DashProgressState {
  base: number = 0;
  appended: Map<string, number> = new Map<string, number>();
  received: Map<string, number> = new Map<string, number>();

  downloaded(): number {
    let total: number = this.base;
    this.appended.forEach((v: number): void => { total += v; });
    this.received.forEach((v: number): void => { total += v; });
    return total;
  }

  settledDownloaded(): number {
    let total: number = this.base;
    this.appended.forEach((v: number): void => { total += v; });
    return total;
  }
}

/** r973 尾片竞速令牌：先完成的一路置另一路 aborted，败者中止并丢弃 */
class DashRaceToken {
  aborted: boolean = false;
}

/** 双轨文件三件套路径（ready 缓存与续传稳定轨共用形状） */
interface DashTrackPaths {
  video: string;
  audio: string;
  meta: string;
}

/** 续传状态：与 tracks 同序的已完成分片数/字节数 */
interface DashResumeState {
  completedSegments: number[];
  completedBytes: number[];
  /** 每轨首分片源站版本标识（ETag/总长），续传可验证才续 */
  validatorEtags: string[];
  validatorTotals: number[];
  validatorModified: string[];
}

/** 双轨缓存认领结果：两轨字节数 */
interface DashClaimedCache {
  video: number;
  audio: number;
}

/** 双轨完整缓存元数据（version 1，含完整轨道信息逐字节对账） */
interface DashCacheMeta {
  version: number;
  taskId: string;
  url: string;
  videoSegments: number;
  audioSegments: number;
  videoBytes: number;
  audioBytes: number;
  videoTrack: DashTrack;
  audioTrack: DashTrack;
}

/** 续传元数据单轨记录（version 3） */
interface DashResumeTrackMeta {
  kind: string;
  completedSegments: number;
  completedBytes: number;
  trackHash: string;
  segmentCount: number;
  validatorEtag: string;
  validatorTotal: number;
  validatorModified: string;
}

/** 续传元数据（version 3；version 2 旧格式读时按完整轨道 JSON 对账） */
interface DashValidators {
  etags: string[];
  totals: number[];
  modified: string[];
  probeOk: boolean[];
}

interface DashResumeMeta {
  version: number;
  taskId: string;
  url: string;
  qualityKey: string;
  qualityBandwidth: number;
  qualityHeight: number;
  durationSec: number;
  tracks: DashResumeTrackMeta[];
}

export class DashDownloader {
  private static paused: Set<string> = new Set<string>();
  private static canceled: Set<string> = new Set<string>();
  /** 在跑实例代次（taskId → generation），单实例互斥与迟到回调隔离 */
  private static generations: Map<string, number> = new Map<string, number>();
  private static nextGeneration: number = 1;
  /** 已登记的双轨完整缓存路径（取消时据此清理） */
  private static cachePaths: Map<string, DashTrackPaths> =
    new Map<string, DashTrackPaths>();
  /** 暂停/失败保留的续传文件路径（取消时据此清理） */
  private static pausedPaths: Map<string, string[]> = new Map<string, string[]>();

  static pause(taskId: string): void {
    // 只登记在跑任务，无活动实例的暂停不长期积累
    if (DashDownloader.generations.has(taskId)) {
      DashDownloader.paused.add(taskId);
    }
    HttpClient.destroyByTask(taskId);
  }

  static cancel(taskId: string): void {
    if (DashDownloader.generations.has(taskId)) {
      DashDownloader.canceled.add(taskId);
      DashDownloader.paused.add(taskId);
    }
    HttpClient.destroyByTask(taskId);
    DashDownloader.clearRegisteredCache(taskId);
    DashDownloader.clearPausedPaths(taskId);
  }

  /**
   * 本代次是否被要求停止：代次已被新实例取代按 cancel 处理（旧实例
   * 立刻收尾且不碰新实例文件），其次看任务标志与登记表。
   */
  private static stopped(task: DownloadTaskInfo, generation: number): string {
    if (DashDownloader.generations.get(task.id) !== generation) {
      return 'cancel';
    }
    if (task.isCanceled || DashDownloader.canceled.has(task.id)) {
      return 'cancel';
    }
    if (task.isPaused || DashDownloader.paused.has(task.id)) {
      return 'pause';
    }
    return '';
  }

  /** 成品扩展名（合并临时输出保留容器后缀供 FFmpeg 识别，非法回退 .mp4）。 */
  private static outputExtension(filePath: string): string {
    const slash: number = Math.max(filePath.lastIndexOf('/'),
      filePath.lastIndexOf('\\'));
    const dot: number = filePath.lastIndexOf('.');
    if (dot <= slash) {
      return '.mp4';
    }
    const ext: string = filePath.substring(dot);
    return /^\.[a-zA-Z0-9]+$/.test(ext) ? ext : '.mp4';
  }

  private static makeCachePaths(dir: string, taskId: string): DashTrackPaths {
    const prefix: string = `${dir}/.dash_${taskId}_ready`;
    return {
      video: `${prefix}_video.tmp`,
      audio: `${prefix}_audio.tmp`,
      meta: `${prefix}.json`
    };
  }

  private static clearCacheFiles(paths: DashTrackPaths): void {
    DashDownloader.cleanup([paths.meta, paths.video, paths.audio]);
  }

  private static clearRegisteredCache(taskId: string): void {
    const paths: DashTrackPaths | undefined =
      DashDownloader.cachePaths.get(taskId);
    if (paths) {
      DashDownloader.clearCacheFiles(paths);
    }
    DashDownloader.cachePaths.delete(taskId);
  }

  private static clearPausedPaths(taskId: string): void {
    const paths: string[] | undefined = DashDownloader.pausedPaths.get(taskId);
    if (paths) {
      DashDownloader.cleanup(paths);
    }
    DashDownloader.pausedPaths.delete(taskId);
  }

  private static cacheMetaText(task: DownloadTaskInfo, video: DashTrack,
    audio: DashTrack, videoBytes: number, audioBytes: number): string {
    const meta: DashCacheMeta = {
      version: 1,
      taskId: task.id,
      url: task.url,
      videoSegments: video.segments.length,
      audioSegments: audio.segments.length,
      videoBytes: videoBytes,
      audioBytes: audioBytes,
      videoTrack: video,
      audioTrack: audio
    };
    return JSON.stringify(meta);
  }

  /** 缓存元数据文件与期望文本逐字节一致（大小先对账再读内容比对）。 */
  private static matchesCacheMeta(metaPath: string, expectedText: string): boolean {
    try {
      const expected: Uint8Array = new util.TextEncoder().encodeInto(expectedText);
      if (fs.statSync(metaPath).size !== expected.byteLength) {
        return false;
      }
      const buffer: ArrayBuffer = new ArrayBuffer(expected.byteLength);
      const file: fs.File = fs.openSync(metaPath, fs.OpenMode.READ_ONLY);
      let read: number = 0;
      try {
        read = readFully(file.fd, buffer, expected.byteLength, 0);
      } finally {
        try {
          fs.closeSync(file.fd);
        } catch (e) {
          // 忽略
        }
      }
      if (read !== expected.byteLength) {
        return false;
      }
      const actual: Uint8Array = new Uint8Array(buffer);
      for (let i: number = 0; i < expected.length; i++) {
        if (actual[i] !== expected[i]) {
          return false;
        }
      }
      return true;
    } catch (e) {
      return false;
    }
  }

  /** 写元数据文本并校验落盘大小（短写补齐，大小不符抛错）。 */
  private static writeCacheMeta(path: string, text: string): void {
    const encoded: Uint8Array = new util.TextEncoder().encodeInto(text);
    if (encoded.byteLength === 0) {
      throw new Error('DASH 双轨缓存元数据为空');
    }
    const buffer: ArrayBuffer = encoded.buffer.slice(encoded.byteOffset,
      encoded.byteOffset + encoded.byteLength);
    const file: fs.File = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      writeFully(file.fd, buffer);
    } finally {
      try {
        fs.closeSync(file.fd);
      } catch (e) {
        // 忽略
      }
    }
    if (fs.statSync(path).size !== encoded.byteLength) {
      throw new Error('DASH 双轨缓存元数据大小校验失败');
    }
  }

  /**
   * 认领双轨完整缓存：三件套齐全、大小与元数据逐字节对账通过后，
   * 逐文件 rename 到续传稳定轨位置（失败回滚已移动文件）。
   * 不匹配/残缺清掉缓存整轨重下，返回 null。
   */
  private static claimTrackCache(task: DownloadTaskInfo, tracks: DashTrack[],
    cache: DashTrackPaths, resume: DashTrackPaths,
    generation: number): DashClaimedCache | null {
    if (tracks.length !== 2 ||
      DashDownloader.stopped(task, generation).length > 0) {
      return null;
    }
    let hasMeta: boolean = false;
    let hasVideo: boolean = false;
    let hasAudio: boolean = false;
    try {
      hasMeta = fs.accessSync(cache.meta);
    } catch (e) {
      hasMeta = false;
    }
    try {
      hasVideo = fs.accessSync(cache.video);
    } catch (e) {
      hasVideo = false;
    }
    try {
      hasAudio = fs.accessSync(cache.audio);
    } catch (e) {
      hasAudio = false;
    }
    if (!hasMeta || !hasVideo || !hasAudio) {
      if (hasMeta || hasVideo || hasAudio) {
        DashDownloader.clearCacheFiles(cache);
      }
      return null;
    }
    let videoBytes: number = 0;
    let audioBytes: number = 0;
    try {
      videoBytes = fs.statSync(cache.video).size;
      audioBytes = fs.statSync(cache.audio).size;
    } catch (e) {
      DashDownloader.clearCacheFiles(cache);
      return null;
    }
    if (videoBytes <= 0 || audioBytes <= 0 ||
      tracks[0].segments.length === 0 || tracks[1].segments.length === 0) {
      DashDownloader.clearCacheFiles(cache);
      return null;
    }
    const expected: string = DashDownloader.cacheMetaText(
      task, tracks[0], tracks[1], videoBytes, audioBytes);
    if (!DashDownloader.matchesCacheMeta(cache.meta, expected)) {
      logWarn(`DASH 双轨缓存清单或大小不匹配，整轨重下: ${task.fileName}`);
      DashDownloader.clearCacheFiles(cache);
      return null;
    }
    const moved: string[] = [];
    try {
      DashDownloader.cleanup([resume.meta]);
      fs.renameSync(cache.meta, resume.meta);
      moved.push(resume.meta);
      DashDownloader.cleanup([resume.video, resume.audio]);
      fs.renameSync(cache.video, resume.video);
      moved.push(resume.video);
      fs.renameSync(cache.audio, resume.audio);
      moved.push(resume.audio);
      return { video: videoBytes, audio: audioBytes };
    } catch (e) {
      // 回滚已移动文件到缓存位置，回滚也失败就清掉残缺缓存整轨重下
      try {
        if (moved.indexOf(resume.audio) >= 0) {
          fs.renameSync(resume.audio, cache.audio);
        }
        if (moved.indexOf(resume.video) >= 0) {
          fs.renameSync(resume.video, cache.video);
        }
        if (moved.indexOf(resume.meta) >= 0) {
          fs.renameSync(resume.meta, cache.meta);
        }
      } catch (e2) {
        DashDownloader.clearCacheFiles(cache);
        DashDownloader.cleanup([resume.meta, resume.video, resume.audio]);
      }
      logWarn(`DASH 双轨缓存认领失败，整轨重下: ${(e as Error).message}`);
      return null;
    }
  }

  /**
   * 发布双轨完整缓存：稳定轨三件套逐文件 rename 到 ready 缓存位置
   * 并登记，失败回滚。取消状态不发布。
   */
  private static publishTrackCache(task: DownloadTaskInfo, tracks: DashTrack[],
    trackBytes: number[], cache: DashTrackPaths, resume: DashTrackPaths,
    generation: number): boolean {
    if (DashDownloader.stopped(task, generation) === 'cancel') {
      return false;
    }
    const moved: string[] = [];
    try {
      // 认领时缓存元数据已被清掉，发布前按当前轨道/大小重新生成
      if (tracks.length === 2 && trackBytes.length === 2) {
        DashDownloader.writeCacheMeta(resume.meta,
          DashDownloader.cacheMetaText(
            task, tracks[0], tracks[1], trackBytes[0], trackBytes[1]));
      }
      if (fs.statSync(resume.video).size <= 0 ||
        fs.statSync(resume.audio).size <= 0 ||
        fs.statSync(resume.meta).size <= 0) {
        return false;
      }
      DashDownloader.clearCacheFiles(cache);
      fs.renameSync(resume.video, cache.video);
      moved.push(cache.video);
      fs.renameSync(resume.audio, cache.audio);
      moved.push(cache.audio);
      fs.renameSync(resume.meta, cache.meta);
      moved.push(cache.meta);
      DashDownloader.cachePaths.set(task.id, cache);
      return true;
    } catch (e) {
      try {
        if (moved.indexOf(cache.meta) >= 0) {
          fs.renameSync(cache.meta, resume.meta);
        }
        if (moved.indexOf(cache.audio) >= 0) {
          fs.renameSync(cache.audio, resume.audio);
        }
        if (moved.indexOf(cache.video) >= 0) {
          fs.renameSync(cache.video, resume.video);
        }
      } catch (e2) {
        DashDownloader.clearCacheFiles(cache);
      }
      logWarn(`DASH 双轨缓存发布失败: ${(e as Error).message}`);
      return false;
    }
  }

  private static makeResumePaths(dir: string, taskId: string): DashTrackPaths {
    return {
      video: `${dir}/.dash_${taskId}_resume_video.tmp`,
      audio: `${dir}/.dash_${taskId}_resume_audio.tmp`,
      meta: `${dir}/.dash_${taskId}_resume.json`
    };
  }

  private static resumePathFor(resume: DashTrackPaths, kind: string): string {
    return kind === 'audio' ? resume.audio : resume.video;
  }

  /**
   * 轨道指纹：双哈希（FNV-1a + djb 变体）喂入轨道属性与每个分片的
   * URL/范围/类型，清单或画质一变指纹就变，续传整轨重下不拼错流。
   */
  private static trackFingerprint(track: DashTrack): string {
    let h1: number = 2166136261;
    let h2: number = 5381;
    const feed = (s: string): void => {
      const text: string = `${s.length}:${s}|`;
      for (let i: number = 0; i < text.length; i++) {
        const code: number = text.charCodeAt(i);
        h1 = Math.imul(h1 ^ code, 16777619);
        h2 = Math.imul(h2, 33) ^ code;
      }
    };
    feed(track.kind);
    feed(track.mimeType);
    feed(track.codecs);
    feed(`${track.bandwidth}`);
    feed(track.repId);
    feed(`${track.width}x${track.height}`);
    feed(`${track.segments.length}`);
    for (const seg of track.segments) {
      feed(`${seg.url}\n${seg.rangeStart}-${seg.rangeEnd}\n` +
        `${seg.isInit ? 'init' : (seg.isWholeFile ? 'whole' : 'media')}`);
    }
    const hex = (value: number): string => {
      let s: string = (value >>> 0).toString(16);
      while (s.length < 8) {
        s = `0${s}`;
      }
      return s;
    };
    return `${hex(h1)}${hex(h2)}`;
  }

  /**
   * 写续传元数据（version 3）：先写临时文件再 rename 提交，
   * 写一半被杀不留半截元数据。取消状态不写（不复活已清理的断点）。
   */
  private static writeResumeMeta(task: DownloadTaskInfo, tracks: DashTrack[],
    state: DashResumeState, durationSec: number, resume: DashTrackPaths,
    generation: number): void {
    if (DashDownloader.stopped(task, generation) === 'cancel') {
      return;
    }
    const meta: DashResumeMeta = {
      version: 4,
      taskId: task.id,
      url: task.url,
      qualityKey: task.qualityKey,
      qualityBandwidth: task.qualityBandwidth,
      qualityHeight: task.qualityHeight,
      durationSec: durationSec,
      tracks: tracks.map((track: DashTrack, index: number): DashResumeTrackMeta => {
        return {
          kind: track.kind,
          completedSegments: state.completedSegments[index] ?? 0,
          completedBytes: state.completedBytes[index] ?? 0,
          trackHash: DashDownloader.trackFingerprint(track),
          segmentCount: track.segments.length,
          validatorEtag: state.validatorEtags[index] ?? '',
          validatorTotal: state.validatorTotals[index] ?? -1,
          validatorModified: state.validatorModified[index] ?? ''
        };
      })
    };
    const tmpPath: string = `${resume.meta}.tmp_${generation}`;
    try {
      DashDownloader.writeCacheMeta(tmpPath, JSON.stringify(meta));
      fs.renameSync(tmpPath, resume.meta);
    } catch (e) {
      DashDownloader.cleanup([tmpPath]);
      throw e instanceof Error ? e : new Error(`${e}`);
    }
  }

  /**
   * 恢复续传状态：读元数据并逐轨校验（版本/任务/画质/时长/指纹/
   * 计数/轨文件长度），可信的截断到记录字节续下，不可信的整轨重下；
   * 元数据读不出（状态未知）抛错保留断点下轮重试，不删数据。
   */
  private static prepareResume(task: DownloadTaskInfo, tracks: DashTrack[],
    durationSec: number, resume: DashTrackPaths,
    generation: number,
    validators: DashValidators):
    DashResumeState {
    const state: DashResumeState = {
      completedSegments: tracks.map((): number => 0),
      completedBytes: tracks.map((): number => 0),
      validatorEtags: validators.etags.slice(),
      validatorTotals: validators.totals.slice(),
      validatorModified: validators.modified.slice()
    };
    let metaExists: boolean = false;
    try {
      metaExists = fs.accessSync(resume.meta);
    } catch (e) {
      metaExists = false;
    }
    if (!metaExists) {
      let hadTrackFile: boolean = false;
      for (const track of tracks) {
        const path: string = DashDownloader.resumePathFor(resume, track.kind);
        try {
          if (fs.accessSync(path)) {
            hadTrackFile = true;
          }
        } catch (e) {
          // 不存在忽略
        }
      }
      DashDownloader.cleanup([resume.video, resume.audio]);
      if (hadTrackFile) {
        logWarn(`DASH 续传元数据缺失，整轨重下: ${task.fileName}`);
      }
      return state;
    }
    let metaText: string = '';
    try {
      const size: number = fs.statSync(resume.meta).size;
      if (size <= 0 || size > 128 * 1024) {
        throw new Error('元数据大小非法');
      }
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      const file: fs.File = fs.openSync(resume.meta, fs.OpenMode.READ_ONLY);
      let read: number = 0;
      try {
        read = readFully(file.fd, buffer, size, 0);
      } finally {
        try {
          fs.closeSync(file.fd);
        } catch (e) {
          // 忽略
        }
      }
      if (read !== size) {
        throw new Error('元数据读取不完整');
      }
      metaText = new util.TextDecoder().decodeToString(new Uint8Array(buffer));
    } catch (e) {
      throw new Error(
        `DASH 续传元数据读取失败，保留断点下轮重试: ${(e as Error).message}`);
    }
    let parsed: Record<string, Object> | null = null;
    try {
      const raw: Object = JSON.parse(metaText) as Object;
      if (raw !== null && typeof raw === 'object' && !Array.isArray(raw)) {
        parsed = raw as Record<string, Object>;
      }
    } catch (e) {
      parsed = null;
    }
    const versionRaw: Object | undefined = parsed ? parsed['version'] : undefined;
    const version: number = typeof versionRaw === 'number' ? versionRaw : -1;
    const metaTaskIdRaw: Object | undefined =
      parsed ? parsed['taskId'] : undefined;
    const metaTaskId: string =
      typeof metaTaskIdRaw === 'string' ? metaTaskIdRaw : '';
    const metaUrlRaw: Object | undefined = parsed ? parsed['url'] : undefined;
    const metaUrl: string = typeof metaUrlRaw === 'string' ? metaUrlRaw : '';
    const metaQualityKeyRaw: Object | undefined =
      parsed ? parsed['qualityKey'] : undefined;
    const metaQualityKey: string =
      typeof metaQualityKeyRaw === 'string' ? metaQualityKeyRaw : '';
    const metaQualityBandwidthRaw: Object | undefined =
      parsed ? parsed['qualityBandwidth'] : undefined;
    const metaQualityBandwidth: number =
      typeof metaQualityBandwidthRaw === 'number' ? metaQualityBandwidthRaw : -1;
    const metaQualityHeightRaw: Object | undefined =
      parsed ? parsed['qualityHeight'] : undefined;
    const metaQualityHeight: number =
      typeof metaQualityHeightRaw === 'number' ? metaQualityHeightRaw : -1;
    const metaDurationRaw: Object | undefined =
      parsed ? parsed['durationSec'] : undefined;
    const metaDuration: number =
      typeof metaDurationRaw === 'number' ? metaDurationRaw : -1;
    const metaTracks: Object | undefined = parsed ? parsed['tracks'] : undefined;
    if (!parsed || (version !== 2 && version !== 3 && version !== 4) ||
      metaTaskId !== task.id ||
      typeof metaUrlRaw !== 'string' ||
      typeof metaQualityKeyRaw !== 'string' ||
      metaQualityBandwidth < 0 || metaQualityHeight < 0 || metaDuration < 0 ||
      !Array.isArray(metaTracks)) {
      DashDownloader.cleanup([resume.meta, resume.video, resume.audio]);
      logWarn(`DASH 续传失效全部重下: ${task.fileName} 原因=元数据损坏/版本不符`);
      return state;
    }
    if (metaUrl !== task.url || metaQualityKey !== task.qualityKey ||
      metaQualityBandwidth !== task.qualityBandwidth ||
      metaQualityHeight !== task.qualityHeight ||
      Math.abs(metaDuration - durationSec) > 0.001) {
      DashDownloader.cleanup([resume.meta, resume.video, resume.audio]);
      logWarn(`DASH 续传失效全部重下: ${task.fileName} 原因=清单或画质变化`);
      return state;
    }
    const trackMetas: Object[] = metaTracks as Object[];
    for (let index: number = 0; index < tracks.length; index++) {
      const track: DashTrack = tracks[index];
      const path: string = DashDownloader.resumePathFor(resume, track.kind);
      let entry: Record<string, Object> | null = null;
      for (const item of trackMetas) {
        if (item !== null && typeof item === 'object' && !Array.isArray(item)) {
          const record: Record<string, Object> = item as Record<string, Object>;
          if (record['kind'] === track.kind) {
            entry = record;
            break;
          }
        }
      }
      let reason: string = '';
      let completedSegments: number = 0;
      let completedBytes: number = 0;
      if (!entry) {
        reason = '无记录';
      } else {
        const segValue: Object | undefined = entry['completedSegments'];
        const byteValue: Object | undefined = entry['completedBytes'];
        if (typeof segValue !== 'number' || typeof byteValue !== 'number' ||
          !Number.isFinite(segValue) || !Number.isFinite(byteValue) ||
          segValue < 0 || byteValue < 0 ||
          Math.floor(segValue) !== segValue ||
          Math.floor(byteValue) !== byteValue ||
          segValue > track.segments.length ||
          (segValue === 0) !== (byteValue === 0)) {
          reason = '计数非法';
        } else {
          completedSegments = segValue as number;
          completedBytes = byteValue as number;
          if (version >= 3) {
            const hash: Object | undefined = entry['trackHash'];
            const count: Object | undefined = entry['segmentCount'];
            if (typeof hash !== 'string' ||
              hash !== DashDownloader.trackFingerprint(track) ||
              count !== track.segments.length) {
              reason = '清单或画质变化';
            }
          } else {
            const oldTrack: Object | undefined = entry['track'];
            if (oldTrack === null || typeof oldTrack !== 'object' ||
              Array.isArray(oldTrack) ||
              JSON.stringify(oldTrack) !== JSON.stringify(track)) {
              reason = '清单或画质变化';
            }
          }
          if (reason.length === 0 && completedSegments > 0) {
            const storedEtagRaw: Object | undefined = entry['validatorEtag'];
            const storedTotalRaw: Object | undefined = entry['validatorTotal'];
            const storedEtag: string =
              typeof storedEtagRaw === 'string' ? storedEtagRaw : '';
            const storedTotal: number =
              typeof storedTotalRaw === 'number' ? storedTotalRaw : -1;
            if (!validators.probeOk[index]) {
              throw new Error(
                'DASH 续传版本探测失败（网络），保留断点下轮重试');
            }
            const curEtag: string = validators.etags[index] ?? '';
            const curTotal: number = validators.totals[index] ?? -1;
            const storedModRaw: Object | undefined =
              entry['validatorModified'];
            const storedMod: string =
              typeof storedModRaw === 'string' ? storedModRaw : '';
            const curMod: string = validators.modified[index] ?? '';
            const etagOk: boolean = storedEtag.length > 0 &&
              curEtag.length > 0 && storedEtag === curEtag;
            // 无 ETag 时须总长+Last-Modified 双一致，单总长等长替换防不住
            const totalOk: boolean = storedTotal > 0 && curTotal > 0 &&
              storedTotal === curTotal && storedMod.length > 0 &&
              curMod.length > 0 && storedMod === curMod;
            if (!etagOk && !totalOk) {
              reason = '源站版本不可验证或已变化';
            } else if ((storedEtag.length > 0 && curEtag.length > 0 &&
              storedEtag !== curEtag) ||
              (storedTotal > 0 && curTotal > 0 && storedTotal !== curTotal) ||
              (storedMod.length > 0 && curMod.length > 0 &&
              storedMod !== curMod)) {
              reason = '源站版本已变化';
            }
          }
        }
      }
      if (reason.length === 0 && completedSegments > 0) {
        let fileSize: number = -1;
        try {
          if (fs.accessSync(path)) {
            fileSize = fs.statSync(path).size;
          }
        } catch (e) {
          throw new Error(
            `DASH 续传轨文件状态未知，保留断点下轮重试: ${(e as Error).message}`);
        }
        if (fileSize < completedBytes) {
          reason = '轨文件缺失或短于记录';
        } else if (fileSize > completedBytes) {
          try {
            fs.truncateSync(path, completedBytes);
          } catch (e) {
            throw new Error(
              `DASH 续传轨文件截断失败，保留断点下轮重试: ${(e as Error).message}`);
          }
        }
      }
      if (reason.length > 0) {
        state.completedSegments[index] = 0;
        state.completedBytes[index] = 0;
        try {
          if (fs.accessSync(path)) {
            fs.truncateSync(path, 0);
          }
        } catch (e) {
          DashDownloader.cleanup([path]);
        }
        logWarn(
          `DASH 续传失效整轨重下: ${task.fileName} ${track.kind} 原因=${reason}`);
      } else {
        state.completedSegments[index] = completedSegments;
        state.completedBytes[index] = completedBytes;
        if (completedSegments > 0) {
          logInfo(`DASH 续传命中: ${task.fileName} ${track.kind} ` +
            `${completedSegments}/${track.segments.length}片 ${completedBytes}B`);
        }
      }
    }
    try {
      DashDownloader.writeResumeMeta(task, tracks, state, durationSec, resume,
        generation);
    } catch (e) {
      logWarn(`DASH 续传元数据写回失败: ${task.fileName} ${(e as Error).message}`);
    }
    return state;
  }

  static async download(task: DownloadTaskInfo,
    onProgress: (task: DownloadTaskInfo) => void): Promise<void> {
    const generation: number = DashDownloader.nextGeneration++;
    try {
      await DashDownloader.downloadInner(task, onProgress, generation);
    } finally {
      // 只清自己代次的登记，新实例已接管时不动它的状态
      if (DashDownloader.generations.get(task.id) === generation) {
        if (task.isCanceled || DashDownloader.canceled.has(task.id)) {
          DashDownloader.clearRegisteredCache(task.id);
          DashDownloader.clearPausedPaths(task.id);
        }
        DashDownloader.generations.delete(task.id);
        DashDownloader.paused.delete(task.id);
        DashDownloader.canceled.delete(task.id);
      }
    }
  }

  private static async downloadInner(task: DownloadTaskInfo,
    onProgress: (task: DownloadTaskInfo) => void,
    generation: number): Promise<void> {
    DashDownloader.generations.set(task.id, generation);
    DashDownloader.paused.delete(task.id);
    DashDownloader.canceled.delete(task.id);
    task.isPaused = false;
    task.isCanceled = false;
    const headers: Record<string, string> = HttpClient.downloadHeaders(
      task.referer, task.cookies, task.additionalHeaders, task.url);
    const dir: string = TempDirs.taskTempDir(task);
    const cache: DashTrackPaths = DashDownloader.makeCachePaths(dir, task.id);
    const resume: DashTrackPaths = DashDownloader.makeResumePaths(dir, task.id);
    const registered: DashTrackPaths | undefined =
      DashDownloader.cachePaths.get(task.id);
    if (registered && registered.meta !== cache.meta) {
      DashDownloader.clearCacheFiles(registered);
    }
    DashDownloader.cachePaths.set(task.id, cache);
    DashDownloader.cleanup([`${dir}/.dash_${task.id}_tracks.json`]);

    let tracks: DashTrack[] = [];
    let resumeState: DashResumeState = { completedSegments: [], completedBytes: [],
      validatorEtags: [], validatorTotals: [], validatorModified: [] };
    let trackBytes: number[] = [];
    let outputTmp: string = '';
    let committed: boolean = false;
    let tracksComplete: boolean = false;
    try {
      let xml: string = task.playlistText;
      if (!looksLikeMpdText(xml)) {
        xml = await HttpClient.fetchText(task.url, headers, task.id);
      }
      if (DashDownloader.stopped(task, generation).length > 0) {
        return;
      }
      const manifest: DashManifest = parseMpd(
        xml, task.url, task.qualityKey, task.qualityBandwidth);
      tracks = [];
      if (manifest.video) {
        tracks.push(manifest.video);
      }
      if (manifest.audio) {
        tracks.push(manifest.audio);
      }
      if (tracks.length === 0) {
        DashDownloader.clearRegisteredCache(task.id);
        throw new Error('DASH 清单中没有可下载的音视频轨');
      }
      // r973：总大小不再用峰值码率×时长估算（BBB 虚高 700 多 MB、实际
      // 629MB）；下载中按已拼分片真实字节外推校准，见 trackProgress。
      logInfo(`DASH 开始: ${task.fileName} 时长 ${Math.round(manifest.durationSec)}s ` +
        tracks.map((t: DashTrack): string =>
          `${t.kind} ${t.codecs} ${Math.round(t.bandwidth / 1000)}kbps ${t.segments.length}片`).join(' + ') +
        ` qualityKey=${task.qualityKey} qualityBandwidth=${task.qualityBandwidth}`);
      const trackProgress = (): void => {
        if (DashDownloader.stopped(task, generation).length > 0) {
          return;
        }
        // r973：按每轨已拼分片真实字节外推总大小（已拼字节/已拼片数×总片数），
        // 随下载推进收敛到真实值；未开拼的轨只计其续传已完成字节。
        if (!tracksComplete && tracks.length > 0) {
          let extrapolated: number = 0;
          let anyExtrapolated: boolean = false;
          for (let i: number = 0; i < tracks.length; i++) {
            const doneSegs: number = resumeState.completedSegments[i] ?? 0;
            const doneBytes: number = resumeState.completedBytes[i] ?? 0;
            if (doneSegs > 0 && tracks[i].segments.length > doneSegs) {
              extrapolated += Math.round(doneBytes / doneSegs * tracks[i].segments.length);
              anyExtrapolated = true;
            } else {
              extrapolated += doneBytes;
            }
          }
          if (anyExtrapolated && extrapolated > 0) {
            task.totalSize = Math.max(extrapolated, task.downloadedSize);
          }
        }
        if (task.downloadedSize > task.totalSize) {
          task.totalSize = task.downloadedSize;
        }
        onProgress(task);
      };
      const claimed: DashClaimedCache | null = tracks.length === 2 ?
        DashDownloader.claimTrackCache(task, tracks, cache, resume, generation) :
        null;
      if (claimed) {
        DashDownloader.cleanup([resume.meta]);
        trackBytes = [claimed.video, claimed.audio];
        tracksComplete = true;
        task.totalSize = claimed.video + claimed.audio;
        task.downloadedSize = task.totalSize;
        logInfo(`DASH 复用完整双轨，仅重试合并: ${task.fileName} ` +
          `视频 ${claimed.video}B 音频 ${claimed.audio}B`);
        trackProgress();
      } else {
        // 可验证才续传：探每轨首分片 ETag/总长，与断点元数据比对；
        // 同 URL 内容被源站替换时整轨重下，绝不拼新旧流
        const vEtags: string[] = [];
        const vTotals: number[] = [];
        const vModified: string[] = [];
        const vProbeOk: boolean[] = [];
        for (const track of tracks) {
          let etag: string = '';
          let total: number = -1;
          let modified: string = '';
          let ok: boolean = false;
          if (track.segments.length > 0) {
            try {
              const probe = await HttpClient.probe(track.segments[0].url,
                DashDownloader.segmentHeaders(task, track.segments[0]));
              etag = probe.etag;
              total = probe.totalSize;
              modified = probe.lastModified;
              ok = probe.statusCode === 200 || probe.statusCode === 206;
            } catch (e) {
              ok = false;
            }
          }
          vEtags.push(etag);
          vTotals.push(total);
          vModified.push(modified);
          vProbeOk.push(ok);
        }
        if (DashDownloader.stopped(task, generation).length > 0) {
          return;
        }
        resumeState = DashDownloader.prepareResume(
          task, tracks, manifest.durationSec, resume, generation,
          { etags: vEtags, totals: vTotals, modified: vModified, probeOk: vProbeOk });
        let completedBytes: number = 0;
        for (const bytes of resumeState.completedBytes) {
          completedBytes += bytes;
        }
        task.downloadedSize = completedBytes;
        task.totalSize = completedBytes; // r973 探明前不露虚高估算，随分片校准
        trackProgress();
        // r973：音视频并行下载、共享 6 路配额（单轨上限 4 保另一轨），
        // 音频不再等视频整轨下完（BBB 音频尾等 27 秒）；一轨失败另一轨
        // 中止，Promise 全部落定后才抛错，防清理时另一轨还在写文件。
        const pool: DashSharedPool = new DashSharedPool();
        // r974：视频 6 路 + 音频 2 路 = 总 8，视频不再被音频分走并发；
        // 单轨（纯视频/纯音频）用满 8
        pool.perTrackLimit = BATCH;
        if (tracks.length > 1) {
          for (const t of tracks) {
            pool.trackLimits.set(t.kind, t.kind === 'audio' ? 2 : 6);
          }
        }
        const progressState: DashProgressState = new DashProgressState();
        progressState.base = completedBytes;
        logInfo(`[r974] dash parallel tracks=${tracks.length} quota=${pool.limit} video=6 audio=2`);
        let trackFailure: string = '';
        await Promise.all(tracks.map(async (track: DashTrack, index: number): Promise<void> => {
          try {
            await DashDownloader.downloadTrack(task, track,
              DashDownloader.resumePathFor(resume, track.kind), generation,
              resumeState.completedSegments[index] ?? 0,
              resumeState.completedBytes[index] ?? 0,
              (completedSegments: number, completedTrackBytes: number): void => {
                resumeState.completedSegments[index] = completedSegments;
                resumeState.completedBytes[index] = completedTrackBytes;
                try {
                  DashDownloader.writeResumeMeta(task, tracks, resumeState,
                    manifest.durationSec, resume, generation);
                } catch (e) {
                  logWarn(`DASH 续传元数据更新失败: ${task.fileName} ` +
                    `${(e as Error).message}`);
                }
              },
              trackProgress, pool, progressState, `${index}:${track.kind}`);
          } catch (e) {
            if (trackFailure.length === 0) {
              trackFailure = e instanceof Error ? e.message : `${e}`;
            }
          }
        }));
        if (DashDownloader.stopped(task, generation).length > 0) {
          return;
        }
        if (trackFailure.length > 0) {
          throw new Error(trackFailure);
        }
        trackBytes = [];
        for (const track of tracks) {
          const size: number = fs.statSync(
            DashDownloader.resumePathFor(resume, track.kind)).size;
          if (size <= 0) {
            throw new Error(`DASH ${track.kind} 轨文件为空`);
          }
          if (track.segments.length === 0) {
            throw new Error(`DASH ${track.kind} 轨没有有效分片`);
          }
          trackBytes.push(size);
        }
        if (tracks.length === 2) {
          try {
            DashDownloader.writeCacheMeta(resume.meta,
              DashDownloader.cacheMetaText(
                task, tracks[0], tracks[1], trackBytes[0], trackBytes[1]));
            tracksComplete = true;
          } catch (e) {
            logWarn(`DASH 双轨元数据写入失败，本次不启用合并重试缓存: ` +
              `${(e as Error).message}`);
          }
        }
        let totalBytes: number = 0;
        for (const bytes of trackBytes) {
          totalBytes += bytes;
        }
        task.totalSize = totalBytes;
        task.downloadedSize = totalBytes;
        trackProgress();
      }
      if (DashDownloader.stopped(task, generation).length > 0) {
        return;
      }
      outputTmp = `${task.filePath}.dashout_${generation}.tmp` +
        DashDownloader.outputExtension(task.filePath);
      DashDownloader.cleanup([outputTmp]);
      if (tracks.length === 2) {
        logInfo(`DASH 双轨齐，FFmpeg 流复制合并 → ${task.fileName}`);
        await MediaConverter.mergeAudioVideo(resume.video, resume.audio, outputTmp);
      } else {
        const sourcePath: string =
          DashDownloader.resumePathFor(resume, tracks[0].kind);
        await copyFileChunked(sourcePath, outputTmp);
        if (fs.statSync(outputTmp).size !== fs.statSync(sourcePath).size) {
          throw new Error('DASH 单轨复制大小校验失败');
        }
      }
      // 合并/复制期间暂停或取消：不提交成品，finally 按状态发布缓存或清理
      if (DashDownloader.stopped(task, generation).length > 0) {
        return;
      }
      if (fs.statSync(outputTmp).size <= 0) {
        throw new Error('DASH 合并/复制产物为空，不判完成');
      }
      DashDownloader.commitFile(outputTmp, task.filePath, generation);
      outputTmp = '';
      committed = true;
      const finalSize: number = fs.statSync(task.filePath).size;
      if (finalSize <= 0) {
        throw new Error('DASH 成品文件为空，不判完成');
      }
      DashDownloader.clearRegisteredCache(task.id);
      DashDownloader.clearPausedPaths(task.id);
      DashDownloader.cleanup([resume.video, resume.audio, resume.meta]);
      task.totalSize = finalSize;
      task.downloadedSize = finalSize;
      onProgress(task);
      logInfo(`DASH 完成: ${task.fileName} ${task.downloadedSize}B`);
    } catch (e) {
      if (DashDownloader.stopped(task, generation).length > 0) {
        return;
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    } finally {
      // 统一退出清理只认当前代次，旧实例不删新实例的文件
      if (DashDownloader.generations.get(task.id) === generation) {
        const stop: string = DashDownloader.stopped(task, generation);
        if (outputTmp.length > 0) {
          DashDownloader.cleanup([outputTmp]);
        }
        if (stop === 'cancel') {
          DashDownloader.cleanup([resume.video, resume.audio, resume.meta]);
          DashDownloader.clearRegisteredCache(task.id);
          DashDownloader.clearPausedPaths(task.id);
        } else if (!committed && tracks.length === 2 && tracksComplete) {
          // 双轨已完整但未提交（合并失败/暂停）：发布 ready 缓存，
          // 下次只重试合并；发布失败保留稳定轨并登记暂停路径。
          if (DashDownloader.publishTrackCache(task, tracks, trackBytes, cache, resume, generation)) {
            DashDownloader.cleanup([resume.meta]);
            let totalBytes: number = 0;
            for (const bytes of trackBytes) {
              totalBytes += bytes;
            }
            logInfo(`DASH 已保留完整双轨缓存: ${task.fileName} ${totalBytes}B`);
          } else {
            DashDownloader.pausedPaths.set(task.id,
              [resume.video, resume.audio, resume.meta]);
            logWarn(`DASH 完整双轨缓存发布失败，保留稳定轨及续传进度: ${task.fileName}`);
          }
        } else if (!committed && tracks.length > 0) {
          DashDownloader.pausedPaths.set(task.id,
            [resume.video, resume.audio, resume.meta]);
          let completedSegments: number = 0;
          let completedBytes: number = 0;
          for (const count of resumeState.completedSegments) {
            completedSegments += count;
          }
          for (const bytes of resumeState.completedBytes) {
            completedBytes += bytes;
          }
          const detail: string =
            `已完成 ${completedSegments}片 ${completedBytes}B`;
          if (stop === 'pause') {
            logInfo(`DASH 暂停保留续传进度: ${task.fileName} ${detail}`);
          } else {
            logInfo(`DASH 失败保留续传进度待重试: ${task.fileName} ${detail}`);
          }
        }
        if (stop === 'cancel') {
          let cacheExists: boolean = false;
          try {
            cacheExists = fs.accessSync(cache.meta) ||
              fs.accessSync(cache.video) || fs.accessSync(cache.audio);
          } catch (e) {
            cacheExists = false;
          }
          if (!cacheExists) {
            DashDownloader.cachePaths.delete(task.id);
          }
        }
      }
    }
  }

  /**
   * 原子提交成品：目标已存在先 rename 到备份，临时输出 rename 到
   * 目标成功后删备份；提交失败回滚备份，不丢原文件。
   */
  private static commitFile(srcPath: string, dstPath: string,
    generation: number): void {
    let backupPath: string = '';
    let dstExists: boolean = false;
    try {
      dstExists = fs.accessSync(dstPath);
    } catch (e) {
      dstExists = false;
    }
    if (dstExists) {
      backupPath = `${dstPath}.dashbak_${generation}.tmp`;
      DashDownloader.cleanup([backupPath]);
      fs.renameSync(dstPath, backupPath);
    }
    try {
      fs.renameSync(srcPath, dstPath);
    } catch (e) {
      if (backupPath.length > 0) {
        try {
          DashDownloader.cleanup([dstPath]);
          fs.renameSync(backupPath, dstPath);
        } catch (e2) {
          // 回滚失败保留备份文件，不再掩盖原错误
        }
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    }
    if (backupPath.length > 0) {
      DashDownloader.cleanup([backupPath]);
    }
  }

  private static cleanup(paths: string[]): void {
    for (const p of paths) {
      try {
        fs.unlinkSync(p);
      } catch (e) {
        // 不存在忽略
      }
    }
  }

  /**
   * 流式拉一个分片到 part 文件（整文件/大范围不进内存）。
   * 请求头按分片域名重新生成：与清单同站才带 Cookie，跨站剥离
   * 敏感凭据头。Range/长度/非空在重试范围内校验，暂停/取消即停。
   */
  /** 分片请求头：与清单同站才带 Cookie，跨站剥离敏感凭据头。 */
  private static segmentHeaders(task: DownloadTaskInfo,
    seg: DashSegment): Record<string, string> {
    const sameSite: boolean = sameSiteUrl(seg.url, task.url);
    let headers: Record<string, string> = HttpClient.downloadHeaders(
      task.referer, sameSite ? task.cookies : '', task.additionalHeaders, seg.url);
    if (!sameSite) {
      const stripped: Record<string, string> = {};
      for (const key of Object.keys(headers)) {
        if (!isSensitiveHeaderName(key)) {
          stripped[key] = headers[key];
        }
      }
      headers = stripped;
    }
    headers['Accept-Encoding'] = 'identity';
    return headers;
  }

  private static async fetchSegmentToFile(task: DownloadTaskInfo,
    seg: DashSegment, partPath: string, generation: number,
    onReceived: (received: number) => void,
    shouldAbort: () => boolean = (): boolean => false): Promise<number> {
    const headers: Record<string, string> =
      DashDownloader.segmentHeaders(task, seg);
    if (seg.rangeStart >= 0) {
      headers['Range'] = seg.rangeEnd >= seg.rangeStart ?
        `bytes=${seg.rangeStart}-${seg.rangeEnd}` : `bytes=${seg.rangeStart}-`;
    }
    let lastErr: Error = new Error('DASH 分片拉取失败');
    for (let attempt: number = 0; attempt < SEG_RETRIES; attempt++) {
      if (DashDownloader.stopped(task, generation).length > 0 || shouldAbort()) {
        throw new Error('DASH 下载已暂停/取消');
      }
      try {
        const result: StreamResult = await HttpClient.streamToFile(
          seg.url, partPath, headers,
          (_chunkBytes: number, received: number, _total: number): void => {
            onReceived(received);
          },
          (): StreamStopDecision => {
            if (shouldAbort()) {
              return 'cancel';
            }
            const stop: string = DashDownloader.stopped(task, generation);
            if (stop === 'pause') {
              return 'pause';
            }
            if (stop === 'cancel') {
              return 'cancel';
            }
            return 'continue';
          }, undefined, { resumeFrom: 0, taskId: task.id });
        if (seg.rangeStart > 0 && result.responseCode !== 206) {
          throw new Error(
            `DASH 分片 Range 未被接受（HTTP ${result.responseCode}，期望 206）`);
        }
        if (seg.rangeStart >= 0 && seg.rangeEnd >= seg.rangeStart &&
          result.written !== seg.rangeEnd - seg.rangeStart + 1) {
          throw new Error(`DASH 分片长度不符: 期望 ` +
            `${seg.rangeEnd - seg.rangeStart + 1}，实际 ${result.written}`);
        }
        if (result.written === 0) {
          throw new Error('DASH 分片为空（0 字节）');
        }
        return result.written;
      } catch (e) {
        lastErr = e instanceof Error ? e : new Error(`${e}`);
        if (DashDownloader.stopped(task, generation).length > 0 || shouldAbort()) {
          throw lastErr;
        }
        if (attempt + 1 < SEG_RETRIES) {
          await new Promise<void>((resolve: () => void): void => {
            setTimeout(resolve, 500 * (attempt + 1));
          });
        }
      }
    }
    throw lastErr;
  }

  /** 把 part 文件分块追加进轨文件（短读短写补齐），返回追加字节数。 */
  private static appendPartFile(outFd: number, partPath: string): number {
    const file: fs.File = fs.openSync(partPath, fs.OpenMode.READ_ONLY);
    let total: number = 0;
    try {
      const buffer: ArrayBuffer = new ArrayBuffer(1024 * 1024);
      while (true) {
        const read: number = readFully(file.fd, buffer);
        if (read === 0) {
          break;
        }
        writeFully(outFd, buffer, read);
        total += read;
        if (read < buffer.byteLength) {
          break;
        }
      }
    } finally {
      try {
        fs.closeSync(file.fd);
      } catch (e) {
        // 忽略
      }
    }
    return total;
  }

  /**
   * 下载一轨：从续传分片处续写稳定轨文件，批内并发拉 part、
   * 按序拼轨后才推进续传检查点；批次失败/暂停不推进进度，
   * part 文件清理，轨文件靠检查点截断对齐。
   */
  private static async downloadTrack(task: DownloadTaskInfo, track: DashTrack,
    tmpPath: string, generation: number, startSegment: number,
    startBytes: number,
    onCheckpoint: (completedSegments: number, completedBytes: number) => void,
    onProgress: () => void, pool: DashSharedPool,
    progressState: DashProgressState, trackKey: string): Promise<void> {
    if (startSegment >= track.segments.length) {
      logInfo(`DASH ${track.kind} 轨完成: ${track.segments.length} 片`);
      return;
    }
    const file: fs.File = fs.openSync(tmpPath,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE |
        (startSegment > 0 ? fs.OpenMode.APPEND : fs.OpenMode.TRUNC));
    let idx: number = startSegment;
    let appendedTotal: number = 0;
    // r971 滚动并发池 + r973 音视频共享配额（pool）+ 尾片慢竞速：
    // 拼轨与检查点严格按序号水位推进，乱序 part 只暂存文件不进内存，
    // 窗口封顶 12 防队头阻塞时 part 无限堆积。失败/暂停不推进水位。
    const total: number = track.segments.length;
    const partOf = (i: number): string => `${tmpPath}.gen${generation}.part${i}`;
    const racePartOf = (i: number): string => `${partOf(i)}.race`;
    const done: Set<number> = new Set<number>();
    const donePart: Map<number, string> = new Map<number, string>();
    const receivedByIdx: Map<number, number> = new Map<number, number>();
    const startedAt: Map<number, number> = new Map<number, number>();
    const attempts: Map<number, number> = new Map<number, number>();
    const tokens: Map<number, DashRaceToken[]> = new Map<number, DashRaceToken[]>();
    const raced: Set<number> = new Set<number>();
    let nextDispatch: number = idx;
    let inFlight: number = 0;
    let raceInFlight: number = 0;
    let failure: string = '';

    const publishProgress = (): void => {
      if (DashDownloader.generations.get(task.id) !== generation) {
        return;
      }
      let receivedSum: number = 0;
      receivedByIdx.forEach((v: number): void => { receivedSum += v; });
      progressState.appended.set(trackKey, appendedTotal);
      progressState.received.set(trackKey, receivedSum);
      task.downloadedSize = progressState.downloaded();
      onProgress();
    };

    const dispatch = (segIdx: number, partPath: string, isRace: boolean): void => {
      const token: DashRaceToken = new DashRaceToken();
      const list: DashRaceToken[] = tokens.get(segIdx) ?? [];
      list.push(token);
      tokens.set(segIdx, list);
      attempts.set(segIdx, (attempts.get(segIdx) ?? 0) + 1);
      if (!isRace) {
        startedAt.set(segIdx, Date.now());
      } else {
        raceInFlight++;
      }
      inFlight++;
      DashDownloader.fetchSegmentToFile(task, track.segments[segIdx],
        partPath, generation, (received: number): void => {
          const prev: number = receivedByIdx.get(segIdx) ?? 0;
          if (received > prev) {
            receivedByIdx.set(segIdx, received);
          }
          publishProgress();
        },
        (): boolean => token.aborted || pool.failure.length > 0)
        .then((): void => {
          if (token.aborted || done.has(segIdx)) {
            return;
          }
          done.add(segIdx);
          donePart.set(segIdx, partPath);
          // 胜者出，败者中止丢弃
          for (const other of tokens.get(segIdx) ?? []) {
            if (other !== token) {
              other.aborted = true;
            }
          }
          if (isRace) {
            logInfo(`[r973] dash tail race won kind=${track.kind} seg=${segIdx}`);
          }
        }).catch((e: Error): void => {
          if (token.aborted || done.has(segIdx) ||
            DashDownloader.stopped(task, generation).length > 0 ||
            pool.failure.length > 0) {
            return;
          }
          // 还有另一路在跑（竞速/原路）就等它，不判整轨失败
          if ((attempts.get(segIdx) ?? 0) > 1) {
            logInfo(`[r973] dash tail race attempt failed kind=${track.kind} seg=${segIdx} race=${isRace}`);
            return;
          }
          if (failure.length === 0) {
            failure = e.message;
            pool.failure = e.message;
          }
        }).finally((): void => {
          inFlight--;
          if (isRace) {
            raceInFlight--;
          }
          attempts.set(segIdx, Math.max(0, (attempts.get(segIdx) ?? 1) - 1));
          pool.release(trackKey);
        });
    };

    try {
      while (idx < total) {
        if (DashDownloader.stopped(task, generation).length > 0) {
          break;
        }
        if (failure.length > 0 || pool.failure.length > 0) {
          break;
        }
        while (nextDispatch < total && nextDispatch - idx < DASH_WINDOW &&
          failure.length === 0 && pool.failure.length === 0 &&
          pool.tryAcquire(trackKey)) {
          const segIdx: number = nextDispatch;
          nextDispatch++;
          dispatch(segIdx, partOf(segIdx), false);
        }
        // r973 尾片慢竞速：剩余片数进入尾部且某片在途超 3 秒，另起一路
        // 新连接竞速同一片（共享配额有空位才起），先完成者拼轨、败者中止。
        if (total - idx <= BATCH && raceInFlight < DASH_TAIL_RACE_MAX) {
          for (let i: number = idx; i < nextDispatch; i++) {
            if (raceInFlight >= DASH_TAIL_RACE_MAX) {
              break;
            }
            if (done.has(i) || raced.has(i) || track.segments[i].isInit) {
              continue;
            }
            const started: number = startedAt.get(i) ?? 0;
            if (started <= 0 || Date.now() - started < DASH_TAIL_RACE_MS) {
              continue;
            }
            if (!pool.tryAcquireRace(trackKey)) {
              break;
            }
            raced.add(i);
            logInfo(`[r973] dash tail race start kind=${track.kind} seg=${i} ` +
              `elapsedMs=${Date.now() - started} remain=${total - idx}`);
            dispatch(i, racePartOf(i), true);
          }
        }
        if (done.has(idx)) {
          const winnerPart: string = donePart.get(idx) ?? partOf(idx);
          const appended: number = DashDownloader.appendPartFile(file.fd, winnerPart);
          DashDownloader.cleanup([partOf(idx), racePartOf(idx)]);
          receivedByIdx.delete(idx);
          done.delete(idx);
          donePart.delete(idx);
          idx++;
          appendedTotal += appended;
          publishProgress();
          onCheckpoint(idx, startBytes + appendedTotal);
          onProgress();
          continue;
        }
        if (inFlight === 0 && !done.has(idx)) {
          // 配额被另一轨占满时 inFlight 可为 0，等它释放再派发；
          // 只有无在途、无可派发（窗口/配额都不是原因）才算卡死退出
          if (nextDispatch < total && pool.failure.length === 0 &&
            DashDownloader.stopped(task, generation).length === 0) {
            await new Promise<void>((resolve: () => void): void => {
              setTimeout(resolve, 30);
            });
            continue;
          }
          break;
        }
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 30);
        });
      }
      // 等在途落定再清理 part，防删正在写的文件
      while (inFlight > 0) {
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 30);
        });
      }
      const leftovers: string[] = [];
      for (let i: number = idx; i < nextDispatch; i++) {
        leftovers.push(partOf(i));
        leftovers.push(racePartOf(i));
      }
      DashDownloader.cleanup(leftovers);
      progressState.received.set(trackKey, 0);
      progressState.appended.set(trackKey, appendedTotal);
      if (DashDownloader.generations.get(task.id) === generation) {
        task.downloadedSize = progressState.settledDownloaded();
      }
      if (failure.length > 0 &&
        DashDownloader.stopped(task, generation).length === 0) {
        throw new Error(failure);
      }
      if (pool.failure.length > 0 && failure.length === 0 &&
        DashDownloader.stopped(task, generation).length === 0) {
        throw new Error(pool.failure);
      }
    } catch (e) {
      while (inFlight > 0) {
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 30);
        });
      }
      const leftovers2: string[] = [];
      for (let i: number = idx; i < nextDispatch; i++) {
        leftovers2.push(partOf(i));
        leftovers2.push(racePartOf(i));
      }
      DashDownloader.cleanup(leftovers2);
      throw e instanceof Error ? e : new Error(`${e}`);
    } finally {
      try {
        fs.closeSync(file.fd);
      } catch (e) {
        // 忽略
      }
    }
    if (idx >= track.segments.length) {
      logInfo(`DASH ${track.kind} 轨完成: ${track.segments.length} 片`);
    }
  }
}
