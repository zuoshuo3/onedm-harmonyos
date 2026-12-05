/**
 * HLS（m3u8）下载器（原创实现）
 * 复刻原 1DM 的 HLS 逻辑：解析播放列表（支持主播放列表自动选最高码率变体）、
 * 并发拉取 TS 分片、AES-128-CBC 解密、按顺序合并成一个 .ts 文件。
 *
 * r154（1DM 的做法）：分片地址是签过名、有时效的，旧清单里的地址过期后分片就 403。
 * 原 1DM 把会话（Cookie/Referer/UA）和清单地址（initial_url）都存进任务，下载引擎
 * 拿着这套会话重新拉清单，拿到新签名的分片地址接着下。r154 照做：续传时和分片 403 时，
 * 用任务存的会话重拉一次清单（task.url），新地址替换旧地址再续下；重拉失败才退回旧清单。
 * 之前“用嗅探到的清单正文、永不重拉”是绕路：链接过期后重试的还是旧地址，死循环 403。
 *
 * 3.1.80 起：
 * - 输出文件每次开始都 TRUNC，并把 downloadedSize 归零：之前注释写着“先清空”但没截断，
 *   暂停后恢复会留下上次的尾巴，进度还会累加成 200%；
 * - 不支持的加密方式直接报错，不再静默产出坏文件；
 *   r186 起支持 AES-256（密钥 32 字节）和媒体分片 #EXT-X-BYTERANGE（按区间拉取）；
 *   r188 M-31 起支持 SAMPLE-AES：fMP4 分片按样本 AES-128-CTR 解密（moof/trun 定位样本，
 *   senc 有则按子样本，未指定 IV 时用分片序号；每样本 IV = 分片 IV + 样本序号）。
 *   r189 M-31 起支持 TS 的 SAMPLE-AES：188 字节 TS 包解析 PES，PES 头后载荷 AES-128-CTR 解密，
 *   IV = 分片 IV + PES 包序号（每 PID 各自计数）；IV 按 PES 包递增是假设，待 Mux 测试流真机验证。
 * - 清单正文不是 m3u8（被 CDN 换成 HTML 错误页）时明确报错；
 * - 分片并发数跟随设置里的 maxThreads。
 * r61 起支持 fMP4：清单里有 #EXT-X-MAP 时，先拉初始化分片写到文件头，再依次写媒体分片，
 * 拼出来就是一个能播的 MP4（成品改叫 .mp4）。MAP 自带 BYTERANGE 时按区间拉取。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import cryptoFramework from '@ohos.security.cryptoFramework';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { DownloadStore } from './DownloadStore';
import { SettingsStore, DEFAULT_USER_AGENT } from './SettingsStore';
import { SpeedLimiter } from './SpeedLimiter';
import webview from '@ohos.web.webview';
import { HttpClient } from '../utils/HttpClient';
import { WebViewFetcher } from './WebViewFetcher';
import { WebViewDownloader } from './WebViewDownloader';
import { NavWebFetcher } from './NavWebFetcher';
import { CdpFetcher } from './CdpFetcher';
import { resolveUrl } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';

/** 一个 HLS 分片 */
class HlsSegment {
  /** 分片地址（绝对） */
  uri: string = '';
  /** 分片时长（秒） */
  duration: number = 0;
  /** 加密密钥地址（绝对），空表示不加密 */
  keyUri: string = '';
  /** 加密 IV（十六进制），空表示用分片序号 */
  keyIv: string = '';
  /** r188 M-31：加密方式：''=不加密，'AES-128' / 'AES-256' / 'SAMPLE-AES' */
  keyMethod: string = '';
  /** 分片在播放列表中的序号（从 0 开始） */
  index: number = 0;
  /** r186 M-32：#EXT-X-BYTERANGE 区间（"长度@偏移"，空 = 整文件就是一个分片） */
  byteRange: string = '';
}

/** r189 M-31：TS 载荷 span（分片缓冲里的 [起始偏移, 长度]） */
interface TsSpan {
  off: number;
  len: number;
}

/** r189 M-31：TS 里的一个 PES 包（加密载荷 spans 拼起来是一段 CTR 流） */
interface TsPesPacket {
  pid: number;
  spans: TsSpan[];
  /** 本 PES 包在该 PID 里的序号（IV 递增用） */
  index: number;
}

/** r188 M-31：senc 子样本加密分段（clear 字节数 / encrypted 字节数） */
interface Fmp4Subsample {
  clear: number;
  encrypted: number;
}

/** r188 M-31：SAMPLE-AES 的一个媒体样本（fMP4 moof/trun 定位） */
interface Fmp4Sample {
  /** 样本数据在分片缓冲里的起始偏移 */
  start: number;
  /** 样本数据长度（字节） */
  length: number;
  /** 本样本的 CTR 初始向量（16 字节） */
  iv: Uint8Array;
  /** 子样本加密分段：[clear 字节数, encrypted 字节数]；空 = 整样本加密 */
  subsamples: Fmp4Subsample[];
}

/** r188 M-31：fMP4 盒子（size + type + 内容区间） */
interface Fmp4Box {
  type: string;
  start: number;
  contentStart: number;
  end: number;
}

/** r188 M-31：trun 盒子解析结果 */
interface Fmp4Trun {
  hasDataOffset: boolean;
  dataOffset: number;
  sizes: number[];
}

/** r188 M-31：senc 盒子里的一个样本加密条目 */
interface Fmp4SencEntry {
  iv: Uint8Array;
  subsamples: Fmp4Subsample[];
}

/** 分片进度（供列表页显示“分片 x/y”） */
interface SegmentProgress {
  done: number;
  total: number;
}

/** r463：Aria2 批量下载项（与 Aria2Bridge.Aria2BatchItem 同形状；桥是动态
 * import 的，不静态引类型，避免提前触发 libentry.so 加载）。 */
interface HlsAria2BatchItem {
  url: string;
  outPath: string;
  headers: Record<string, string>;
  /** "" 表示整文件，否则 "start-end" */
  range: string;
}

/** r463：Aria2 批量下载逐项结果（与 Aria2Bridge.Aria2BatchItemResult 同形状）。 */
interface HlsAria2BatchResult {
  ok: boolean;
  error: string;
  cancelled: boolean;
}

/** 一份解析好的播放列表：媒体分片 + fMP4 初始化分片（#EXT-X-MAP）。
 *  initUri 为空 = 传统 TS 流；非空 = fMP4 流，下载时先写初始化分片再写媒体分片。 */
interface HlsPlaylist {
  segments: HlsSegment[];
  /** 初始化分片地址（绝对），空表示 TS 流 */
  initUri: string;
  /** 初始化分片的字节区间（"长度@起点"，如 "720@0"），空表示拉整个文件 */
  initByteRange: string;
}

/** r154 刷新清单的结果：新清单 + 正文（调用方把正文和指纹写回任务并落库） */
interface RefreshedPlaylist {
  playlist: HlsPlaylist;
  text: string;
}

/** 下载器回调 */
interface HlsHooks {
  /** 分片进度（已下载/总数） */
  onProgress: (task: DownloadTaskInfo, done: number, total: number) => void;
  /** r473：等 aria2 会话状态（已按轮聚合：本轮只报一次 true、首次出数据报 false） */
  onSessionWait?: (task: DownloadTaskInfo, waiting: boolean) => void;
  /** 全部完成 */
  onComplete: (task: DownloadTaskInfo) => void;
  /** 失败（带原因） */
  onFailed: (task: DownloadTaskInfo, err: string) => void;
}

/** r473：会话等待按轮聚合状态（HlsDownloader.start 内用，见 sessionWaitCb） */
interface SessionWaitAgg {
  /** 本轮已上报过等待中 */
  shown: boolean;
  /** 已出数据封口，后续批的等待不再上报 */
  sealed: boolean;
}

const MAX_RETRY = 3;
/** 并发上限（还要跟设置里的 maxThreads 取小一点，避免和分段下载抢带宽抢太狠） */
const MAX_CONCURRENCY_HL: number = 6;

export class HlsDownloader {
  private static instance: HlsDownloader | null = null;
  private cancelFlags: Set<string> = new Set<string>();
  private pauseFlags: Set<string> = new Set<string>();
  // r456：每个任务当前运行代次的 Aria2 取消键（任务id → “任务id#代次”）。
  // start() 每开一轮换新键：暂停/取消按当前键调 native 取消，只断这一代次的
  // 在途分片；续传是新代次、新键，旧代次的取消不会误伤。条目不主动删——
  // 键带代次全局唯一，残留条目指向的键永远不会再有下载登记，是惰性的；
  // 无运行在跑时按它取消也只是 native 侧空操作。
  private runKeys: Map<string, string> = new Map<string, string>();
  private runCounter: number = 0;
  private keyCache: Map<string, Uint8Array> = new Map<string, Uint8Array>();
  private segmentProgress: Map<string, SegmentProgress> = new Map();
  // r247：Aria2 桥接模块缓存（动态 import，.so 缺失/加载失败时为 null，不抛错）。
  private static aria2Bridge: typeof import('./Aria2Bridge') | null | undefined = undefined;

  /** r247：懒加载 Aria2 桥接（动态 import；失败返回 null，调用方落回原有路径）。 */
  private static async getAria2(): Promise<typeof import('./Aria2Bridge') | null> {
    if (HlsDownloader.aria2Bridge !== undefined) {
      return HlsDownloader.aria2Bridge;
    }
    try {
      HlsDownloader.aria2Bridge = await import('./Aria2Bridge');
    } catch (e) {
      logWarn(`Aria2 桥接加载失败，HLS 全程走原有路径: ${(e as Error).message}`);
      HlsDownloader.aria2Bridge = null;
    }
    return HlsDownloader.aria2Bridge;
  }

  static getInstance(): HlsDownloader {
    if (!HlsDownloader.instance) {
      HlsDownloader.instance = new HlsDownloader();
    }
    return HlsDownloader.instance;
  }

  cancel(taskId: string): void {
    this.cancelFlags.add(taskId);
    // r456：与 pause 同口径，立刻掐断在途 Aria2 分片——删任务/取消时别让
    // worker 还把整批下完（写进已 unlink 的 fd 纯耗流量，见引擎 deleteTask 注）。
    this.cancelAria2Run(taskId);
  }

  /** 暂停（r456 起不止批次边界：同时调 native 取消，在途 Aria2 分片 ≲1 秒内
   * 被摘除、本批立即结算，worker 随即走暂停对账退出——不等用户点继续） */
  pause(taskId: string): void {
    this.pauseFlags.add(taskId);
    this.cancelAria2Run(taskId);
  }

  /**
   * r456：按任务当前运行代次的取消键调 Aria2 桥的 native 取消（fire-and-forget）。
   * 桥模块在任务运行期间必然已加载（分片正经它下），getAria2 走缓存、微任务内
   * 就能发出；没有键（任务没在跑）或桥不可用时静默跳过——pauseFlags 仍会在
   * 分片边界兜底停下，只是回到旧节奏。
   */
  private cancelAria2Run(taskId: string): void {
    const key: string | undefined = this.runKeys.get(taskId);
    if (!key) {
      return;
    }
    HlsDownloader.getAria2().then((bridge: typeof import('./Aria2Bridge') | null): void => {
      if (bridge) {
        bridge.cancelDownload(key);
      }
    }).catch((): void => {
      // 桥加载失败也不影响暂停标志兜底
    });
  }

  /** r456：这个错误是不是 Aria2 被取消（native 原因串带 ARIA2_CANCELLED 标记）。
   * 取消不是失败：分片层不许拿它走兜底/重试链（否则暂停会被重试越拖越久）。 */
  private static isAria2Cancelled(e: Object | string): boolean {
    return HlsDownloader.errorText(e).indexOf('ARIA2_CANCELLED') >= 0;
  }

  getSegmentProgress(taskId: string): SegmentProgress | undefined {
    return this.segmentProgress.get(taskId);
  }

  /** 每个任务开始前清理标志（之前暂停/取消过的任务重跑时必须复位） */
  private resetFlags(taskId: string): void {
    this.cancelFlags.delete(taskId);
    this.pauseFlags.delete(taskId);
  }

  private static concurrency(): number {
    let threads = 4;
    try {
      threads = SettingsStore.getInstance().maxThreads;
    } catch (e) {
      threads = 4;
    }
    // 直接跟设置里的线程数走（原来乘 2，默认 4 线程会跑到 8 并发）：
    // 分片本身很小，8 并发对速度提升有限，但网络+解码缓冲会明显增加功耗与发热。
    const want: number = Math.max(2, Math.min(MAX_CONCURRENCY_HL, threads));
    return want;
  }

  /**
   * 按“这次要拉的地址”现拼请求头：先取该地址所在域的 Cookie（浏览器在拉分片时
   * 自动带这个域的 Cookie；入队时只取了清单域 + 页面主域，分片如果在另一个 CDN 域上，
   * 那个域的 Cookie 从来没取过，段一拉就 403），再和任务自带的 Cookie 合并（分片域的优先）。
   * Sec-Fetch-Site 也按这个地址算（r75）。
   */
  private headersFor(task: DownloadTaskInfo, url: string): Record<string, string> {
    let cookies: string = task.cookies;
    try {
      const urlCookies: string = webview.WebCookieManager.fetchCookieSync(url);
      if (urlCookies.length > 0) {
        cookies = HlsDownloader.mergeCookies(cookies, urlCookies);
      }
    } catch (e) {
      // 取不到就用任务自带的 Cookie
    }
    return HttpClient.buildDownloadHeaders(task.referer, cookies, task.additionalHeaders, url);
  }

  /** 合并两份 Cookie（同名以后者为准）。与 Grabber.mergeCookies 同逻辑，就地写一份以免成环。 */
  private static mergeCookies(first: string, second: string): string {
    const map: Map<string, string> = new Map<string, string>();
    for (const part of (first + ';' + second).split(';')) {
      const trimmed: string = part.trim();
      if (trimmed.length === 0) {
        continue;
      }
      const eq: number = trimmed.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const name: string = trimmed.substring(0, eq).trim();
      const value: string = trimmed.substring(eq + 1).trim();
      if (name.length > 0) {
        map.set(name, value);
      }
    }
    const out: string[] = [];
    map.forEach((v: string, k: string) => {
      out.push(`${k}=${v}`);
    });
    return out.join('; ');
  }

  /** 走过一次 WebView 兜底的任务 id：CDN 拦原生是确定的，后面分片直接走 WebView，不再浪费时间原生重试。 */
  private webViewPreferredTasks: Set<string> = new Set<string>();
  /** 出现 403 之后进“慢速模式”的任务：并发降到 1、批间加延时，避免把 CDN 的限速/风控越惹越凶 */
  private slowTasks: Set<string> = new Set<string>();
  /** 每条任务只记一次“限速/风控”日志，别把日志刷满 */
  private rateLimitLogged: Set<string> = new Set<string>();

  /** 是不是 HTTP 403（CDN 按 TLS 指纹拦原生客户端的症状）。 */
  private static is403(e: Error): boolean {
    return e.message.indexOf('HTTP 403') >= 0;
  }

  /** 把抛出的东西转成可读字符串：Error 取 message；字符串直接用；其余对象 JSON.stringify。
   * 避免日志里出现 [object Object]。ArkTS 不许用 unknown、也不许用对象字面量当类型，
   * 所以不去抠对象的 message 字段，只分这三档。 */
  private static errorText(e: Object | string): string {
    if (e instanceof Error) {
      return e.message;
    }
    if (typeof e === 'string') {
      return e;
    }
    try {
      return JSON.stringify(e);
    } catch (err) {
      return '未知错误';
    }
  }

  /** 签名地址是不是可能过期了：403，或者分片下到一半被掐断（Transferred a partial file）。
   * 有些站 auth_key 过期后不回 403，而是直接掐断连接——只认 403 的话，重拉清单拿新地址的
   * 兜底就永远触发不了，3 次重试用的全是同一条旧地址。 */
  private static isStaleUrlError(e: Error): boolean {
    if (HlsDownloader.is403(e)) {
      return true;
    }
    const m: string = e.message.toLowerCase();
    return m.indexOf('partial file') >= 0 || m.indexOf('unexpected eof') >= 0 ||
      m.indexOf('transfer closed') >= 0 || m.indexOf('connection closed') >= 0;
  }

  /** 执行一个 HLS 任务：解析 → 下载 → 解密 → 合并 */
  async start(task: DownloadTaskInfo, hooks: HlsHooks): Promise<void> {
    const store: DownloadStore = DownloadStore.getInstance();
    // r456：开一轮先换新的 Aria2 取消键（任务id#代次）。本轮所有 Aria2 分片
    // 都带此键，暂停/取消按它一键全断；上一轮残留的在途调用带的是旧键，
    // 只会被旧键的取消命中（暂停时已发过），不会误伤本轮。
    this.runCounter++;
    this.runKeys.set(task.id, `${task.id}#${this.runCounter}`);
    this.resetFlags(task.id);
    // r390：按用户决定去掉 r228 的 FFmpeg 整流预检——该路线在实际站点上必失败
    //（网络输入补完 extradata 后无法 seek 回开头，且另见 4XX/数据无效），每次
    // 起步/续传白耗约 20 秒；起步直接走分段流程（成品经本地重封装转 MP4，与原
    // 路线一致）。tryFfmpegHls 本体一并删除，FfmpegBridge.downloadHls 保留未动、
    // 随时可恢复。
    // r89：不断点续传了。每次重跑不再无条件截断：先解析清单，再看库里记的
    // hlsDoneSegments——有已完成分片且文件还在，就跳过已下分片、续写文件；
    // 否则才从头写。挂后台回来、应用被杀、断网重连都不再丢已下的几十 MB。
    try {
      let playlist: HlsPlaylist;
      let usedStoredBody: boolean = false;
      if (task.playlistText.length > 0) {
        // 嗅探时浏览器已经拉到清单正文：先用它解析（下面续传时会重拉一次拿新地址）
        logInfo('HLS：使用嗅探到的清单正文解析');
        playlist = await this.parsePlaylistContent(task.playlistText, task.url, task);
        usedStoredBody = true;
      } else {
        playlist = await this.parsePlaylist(task.url, task);
      }
      // r154（1DM 的做法）：续传时清单正文是旧的，分片地址可能已过期。
      // 先用存的会话重拉一次清单拿新地址；分片数一致就是同一份内容、只是重新签名，
      // 直接换新地址续下，并把新正文和新指纹写回任务。重拉失败就用旧清单继续。
      if (task.hlsDoneSegments > 0 && usedStoredBody) {
        const refreshed = await this.refreshPlaylist(task);
        if (refreshed && refreshed.playlist.segments.length === playlist.segments.length) {
          playlist = refreshed.playlist;
          task.playlistText = refreshed.text;
          task.hlsPlaylistKey = HlsDownloader.playlistKey(playlist);
          await store.updateTask(task);
          logInfo(`HLS 续传：清单已刷新，分片地址更新（${playlist.segments.length} 个分片），从第 ${task.hlsDoneSegments} 个续下`);
        } else if (refreshed) {
          logWarn(`HLS 续传：新清单分片数变了（${playlist.segments.length} → ${refreshed.playlist.segments.length}），放弃刷新、用旧清单`);
        }
      }
      let segments: HlsSegment[] = playlist.segments;
      if (segments.length === 0) {
        throw new Error('播放列表中没有分片');
      }
      // fMP4：成品是 MP4 不是 TS，文件名改叫 .mp4（建任务时清单还没拉到、不知道是 fMP4 的，在这里改）。
      if (playlist.initUri.length > 0 && task.filePath.toLowerCase().endsWith('.ts')) {
        // 改名也要查重：同名 .mp4 可能是别的任务或上一轮的残留，直接覆盖会把别人的文件写掉
        let mp4Name: string = task.fileName.substring(0, task.fileName.length - 3) + '.mp4';
        let mp4Path: string = task.filePath.substring(0, task.filePath.length - 3) + '.mp4';
        const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
        const base: string = mp4Name.substring(0, mp4Name.length - 4);
        let n: number = 1;
        while (HlsDownloader.fileExists(mp4Path) && mp4Path !== task.filePath && n <= 999) {
          mp4Name = `${base} (${n}).mp4`;
          mp4Path = `${dir}/${mp4Name}`;
          n++;
        }
        task.fileName = mp4Name;
        task.filePath = mp4Path;
        await store.updateTask(task);
        logInfo(`fMP4 流，成品改叫 .mp4: ${mp4Path}`);
      }
      // 记下是否加密（列表页/诊断用；密钥本身只留在内存 keyCache 里，不落库）
      task.isM3u8Encrypted = segments.some((seg: HlsSegment) => seg.keyUri.length > 0);
      // 续传点（r91 起）：
      // 1) 清单指纹要和库里记的一致——换变体 / 换 CDN / 插广告分片都算换了内容，必须整任务重来，
      //    否则会把另一条流的分片追加到旧文件后面，产出花屏文件却显示“完成”。
      // 2) 文件还在时，按库里记的“已落盘字节”把文件截断到该长度：
      //    分片是整段写盘的，上一次可能在 writeSync 与落库之间被杀，文件末尾留着半截分片，
      //    不截断就续写会把这段重复数据夹在中间。
      // 3) 分片数已经等于清单长度（写完最后一片就挂了）直接算完成，不再重下几十 MB。
      const playlistKey: string = HlsDownloader.playlistKey(playlist);
      const samePlaylist: boolean = task.hlsPlaylistKey.length === 0 || task.hlsPlaylistKey === playlistKey;
      let resumeFrom: number = 0;
      let existingSize: number = 0;
      let alreadyDone: boolean = false;
      if (task.hlsDoneSegments > 0 && samePlaylist) {
        try {
          const st: fs.Stat = fs.statSync(task.filePath);
          if (st.size > 0) {
            if (task.hlsDoneSegments >= segments.length) {
              alreadyDone = true;
              existingSize = st.size;
            } else {
              // 记录比文件大说明记录不可信（文件被外部动过），按文件大小算
              const bytes: number = (task.hlsBytesDone > 0 && task.hlsBytesDone <= st.size)
                ? task.hlsBytesDone : st.size;
              if (bytes < st.size) {
                fs.truncateSync(task.filePath, bytes);
                logWarn(`HLS 续传：清掉文件末尾半截分片，截到 ${bytes} B（原 ${st.size} B）`);
              }
              resumeFrom = task.hlsDoneSegments;
              existingSize = bytes;
            }
          }
        } catch (e) {
          // 文件不在了，从头来
        }
      }
      if (alreadyDone) {
        // 分片已全部落盘，只是没走到收尾（被杀/断电）：按文件大小直接算完成
        task.downloadedSize = existingSize;
        task.totalSize = existingSize;
        task.hlsDoneSegments = segments.length;
        task.hlsBytesDone = existingSize;
        await store.updateTask(task);
        logInfo(`HLS 分片已全部落盘（${existingSize} B），跳过下载直接收尾`);
        return;
      }
      if (task.hlsDoneSegments > 0 && !samePlaylist) {
        logWarn('HLS 清单内容已变化（指纹不符），放弃续传、整任务重下');
      }
      if (resumeFrom > 0) {
        task.downloadedSize = existingSize;
        logInfo(`HLS 断点续传：跳过已下 ${resumeFrom}/${segments.length} 个分片，文件已有 ${existingSize} B`);
      } else {
        // 从头写：进度归零 + 截断，保证“文件内容”和“进度”始终一致
        task.downloadedSize = 0;
        task.hlsDoneSegments = 0;
        task.hlsBytesDone = 0;
        try {
          fs.truncateSync(task.filePath, 0);
        } catch (e) {
          // 文件还不存在，下面 open 时创建
        }
      }
      if (task.hlsPlaylistKey !== playlistKey) {
        task.hlsPlaylistKey = playlistKey;
        await store.updateTask(task);
      }
      this.segmentProgress.set(task.id, { done: resumeFrom, total: segments.length });
      // r392（用户授权的定点例外）：分片总数落库——内存进度表重启即失，
      // 进度条/分块图靠它兜底（已下 ÷ 总数），暂停态重启后不再显示空条
      if (task.hlsTotalSegments !== segments.length) {
        task.hlsTotalSegments = segments.length;
        await store.updateTask(task);
      }
      const file: fs.File = fs.openSync(task.filePath,
        resumeFrom > 0
          ? (fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND)
          : (fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC));
      const fd: number = file.fd;
      // 真实已落盘字节（= 续传起点 + 本次写入量），落库和截断都以它为准
      let written: number = existingSize;
      // 续传用 APPEND 模式：写自动追加到文件末尾，不会从头覆盖已下的内容。
      // fMP4：先把初始化分片（#EXT-X-MAP）写到文件头，再写媒体分片，拼出来才是能播的 MP4。
      // 续传时初始化分片已在文件里，不重写。
      if (playlist.initUri.length > 0 && resumeFrom === 0) {
        const initBuf: ArrayBuffer = await this.fetchInitSegment(playlist.initUri,
          playlist.initByteRange, task);
        fs.writeSync(fd, new Uint8Array(initBuf).buffer);
        written += initBuf.byteLength;
        logInfo(`fMP4 初始化分片已写入: ${initBuf.byteLength} B`);
      }
      const slow: boolean = this.slowTasks.has(task.id);
      const batchSize: number = slow ? 1 : HlsDownloader.concurrency();
      // r473：会话等待按轮聚合——桥的 downloadBatch 每批各报一次等待/进度，
      // 直接透传会让卡面在「下载中/等待中」之间逐批闪烁。本轮第一次出现
      // 等待才上报 true、第一次出数据（桥报 false 或任何字节进度）即上报
      // false 并封口，后续批的等待不再上报。
      const sessionWaitAgg: SessionWaitAgg = { shown: false, sealed: false };
      const sessionWaitCb = (waiting: boolean): void => {
        if (waiting) {
          if (!sessionWaitAgg.shown && !sessionWaitAgg.sealed) {
            sessionWaitAgg.shown = true;
            if (hooks.onSessionWait) {
              hooks.onSessionWait(task, true);
            }
          }
        } else if (sessionWaitAgg.shown && !sessionWaitAgg.sealed) {
          sessionWaitAgg.sealed = true;
          if (hooks.onSessionWait) {
            hooks.onSessionWait(task, false);
          }
        }
      };
      // r154：每轮最多刷新 2 次清单，避免 CDN 一直 403 时无限重拉
      let refreshCount: number = 0;
      try {
        let done = resumeFrom;
        for (let i = resumeFrom; i < segments.length; i += batchSize) {
          if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
            // 暂停/取消：保持已经写下去的字节。进度对齐到“真实落盘字节”——
            // 预取但还没写下去的段不算，否则列表里的体积比文件大，续传时又对不上。
            task.downloadedSize = written;
            return;
          }
          const batch: HlsSegment[] = segments.slice(i, i + batchSize);
          let bufs: ArrayBuffer[];
          // r456：本批写盘后是否按暂停/取消收尾（见下面逐片结算的说明）
          let stopAfterBatch: boolean = false;
          try {
            // r456：逐片结算，不再 Promise.all 一损俱损。暂停的 native 取消会让
            // 本批在途 Aria2 分片立刻报错；整批等齐后看第一处失败：
            // - 是暂停/取消（标志已置，或错误本身就是取消）：失败点之前的成功
            //   前缀照常走下面的写盘流程（已下的不白下），缺口及之后的分片不写、
            //   续传时按 hlsDoneSegments 重下，文件不会留洞；
            // - 不是（真实失败）：抛第一处错误，走下面 catch 的既有逻辑
            //   （stale-url 刷清单重试 / 失败收尾），与旧版行为逐字一致。
            // 非 Aria2 兜底路线的在途分片不受 native 取消影响，按自身结果结算：
            // 成功且在失败点之前就进前缀，仍在跑的会等它自己结束才结算本批。
            const settledBufs: (ArrayBuffer | null)[] = [];
            const settledErrs: (Error | null)[] = [];
            for (let k = 0; k < batch.length; k++) {
              settledBufs.push(null);
              settledErrs.push(null);
            }
            // r463：整批改走 fetchBatchSettled（Aria2 单会话批量下载 + 逐片
            // 结算），结算口径与此前逐片 Promise.all 调 fetchSegment 完全一致：
            // 成功前缀、第一处失败、暂停/取消的“停止”判定都在下面原样走。
            await this.fetchBatchSettled(task, batch, settledBufs, settledErrs,
              () => hooks.onProgress(task, done, segments.length), sessionWaitCb);
            let failIdx: number = -1;
            for (let k = 0; k < batch.length; k++) {
              if (settledErrs[k]) {
                failIdx = k;
                break;
              }
            }
            if (failIdx < 0) {
              bufs = settledBufs.map((b: ArrayBuffer | null): ArrayBuffer => b as ArrayBuffer);
            } else {
              const firstErr: Error = settledErrs[failIdx] as Error;
              const stopping: boolean = this.cancelFlags.has(task.id) ||
                this.pauseFlags.has(task.id) || HlsDownloader.isAria2Cancelled(firstErr);
              if (!stopping) {
                throw firstErr;
              }
              bufs = settledBufs.slice(0, failIdx)
                .map((b: ArrayBuffer | null): ArrayBuffer => b as ArrayBuffer);
              stopAfterBatch = true;
            }
          } catch (e) {
            // r154：分片 403 可能是地址过期了（不是限速），重拉一次清单拿新地址再试。
            // r216：auth_key 过期后有些站不回 403、而是掐断连接（partial file），同样重拉清单。
            // 只有分片数一致（同一份内容）才换地址；重拉失败或次数用完就按原错误失败。
            if (!HlsDownloader.isStaleUrlError(e as Error) || refreshCount >= 2) {
              throw e instanceof Error ? e : new Error(`${e}`);
            }
            const refreshed = await this.refreshPlaylist(task);
            if (!refreshed || refreshed.playlist.segments.length !== segments.length) {
              if (refreshed) {
                logWarn(`HLS：新清单分片数变了（${segments.length} → ${refreshed.playlist.segments.length}），放弃刷新`);
              }
              throw e instanceof Error ? e : new Error(`${e}`);
            }
            refreshCount++;
            segments = refreshed.playlist.segments;
            playlist = refreshed.playlist;
            task.playlistText = refreshed.text;
            task.hlsPlaylistKey = HlsDownloader.playlistKey(playlist);
            await store.updateTask(task);
            logInfo(`HLS：分片 403，清单已刷新（第 ${refreshCount} 次），新地址续下第 ${done + 1}/${segments.length} 个分片`);
            // 重试同一批：for 的 i += batchSize 会把它加回去，这里先减掉
            i -= batchSize;
            continue;
          }
          if (slow) {
            // 慢速模式：每批之间歇一下，给 CDN 的限速留出恢复窗口
            await HlsDownloader.sleep(600);
          }
          // r385：本批已拉到内存的总字节（原始缓冲长度）；写盘时逐片从 unwritten
          // 扣减、把计数从「未写」挪到「已写」，见循环内的 downloadedSize 说明。
          let unwritten: number = 0;
          for (const b of bufs) {
            unwritten += b.byteLength;
          }
          // r456：全批成功时 bufs 与 batch 等长（同旧版）；暂停/取消的前缀路径下
          // bufs 只含失败点之前的成功分片，写盘只跑这截，batch[j] 仍按原下标取。
          for (let j = 0; j < bufs.length; j++) {
            const seg: HlsSegment = batch[j];
            let data: Uint8Array = new Uint8Array(bufs[j]);
            if (seg.keyUri.length > 0) {
              // r188 M-31：SAMPLE-AES 走按样本 CTR 解密，其他走整分片 CBC 解密
              // r189：SAMPLE-AES 内部分流——TS（0x47 开头）与 fMP4（moof）各走各的解密
              if (seg.keyMethod === 'SAMPLE-AES') {
                data = await this.decryptSampleAes(data, seg, task);
              } else {
                data = await this.decryptSegment(data, seg, task);
              }
            }
            fs.writeSync(fd, data.buffer);
            written += data.byteLength;
            done++;
            task.hlsDoneSegments = done;
            task.hlsBytesDone = written;
            // r385：下载计数 = 已落盘 written + 本批已拉到但还没写盘的 unwritten，全程单调
            // 不回跳（各拉取路线在拉取期已按到达字节累加过一遍，写盘期只是把计数从「未写」
            // 挪到「已写」，总数不变）；落盘真值仍是 written（hlsBytesDone 与
            // updateHlsProgress 不变）。unwritten 按原始缓冲长度扣减、written 按解密后
            // 长度累加，几字节的差由完成时按 stat 大小重新锚定。
            unwritten -= bufs[j].byteLength;
            task.downloadedSize = written + unwritten;
            this.segmentProgress.set(task.id, { done, total: segments.length });
            hooks.onProgress(task, done, segments.length);
            // 每写完一个分片就落库一次（只更新分片数 / 落盘字节 / 已下载，不带清单正文）：
            // 批中间被杀/挂后台回来时，落库数和文件里已写分片数一致，续传不会重复下、也不会漏下。
            await store.updateHlsProgress(task.id, done, written);
          }
          if (stopAfterBatch) {
            // r456：暂停/取消收尾——与批次边界暂停同口径：进度对齐真实落盘
            // 字节后退出（fetch 期按到达字节累加过的计数在这里收敛回真值，
            // 被取消分片和缺口后的分片都不算已下），引擎 startTask 的尾巴
            // 随后走 onTaskPaused 对账；点继续就是全新一轮 start 续下。
            task.downloadedSize = written;
            return;
          }
        }
      } finally {
        fs.closeSync(fd);
      }
      // 合并完成后大小即最终大小：写进 totalSize，列表显示才不会“大小未知”
      let finalSize = task.downloadedSize;
      try {
        const stat: fs.Stat = fs.statSync(task.filePath);
        finalSize = stat.size;
      } catch (e) {
        // 读不到就用累计值
      }
      task.downloadedSize = finalSize;
      task.totalSize = finalSize;
      this.segmentProgress.delete(task.id);
      hooks.onComplete(task);
    } catch (e) {
      this.segmentProgress.delete(task.id);
      // r216：别直接取 (e as Error).message——有些错误不是 Error 实例、或 message 本身是对象，
      // 拼进日志就变成 “[object Object]”，真实原因全丢了。先转成可读字符串。
      let msg: string = HlsDownloader.errorText(e);
      // 403 到这里还没恢复：签名地址已过期（重拉清单也 403）或 CDN 拦住了所有客户端——
      // 重新抓一条新链接才有机会下，别让用户对着一句干巴巴的“HTTP 403”猜。
      // r225：别只写“已过期”——08:40 日志的 403 不是签名过期（签名还有效），
      // 是 CDN 把下载器当成非浏览器客户端拦了；只写过期会让用户以为重抓就行。
      const hinted: boolean = msg.indexOf('HTTP 403') >= 0;
      if (hinted) {
        msg = `${msg}（服务器拒绝了请求：链接可能已过期，或下载器被识别为非浏览器客户端，请回页面重新抓取）`;
      }
      logWarn(`HLS 下载失败: ${msg}`);
      hooks.onFailed(task, msg);
      throw hinted ? new Error(msg) : (e instanceof Error ? e : new Error(msg));
    }
  }

  /** 文件是否存在（改名查重、续传判定用） */
  private static fileExists(path: string): boolean {
    try {
      return fs.accessSync(path);
    } catch (e) {
      return false;
    }
  }

  /**
   * 清单指纹：分片数 + 首/尾分片地址 + 首个密钥地址 + 初始化分片地址。
   * 换变体、换 CDN、插广告分片都会让指纹变化，续传前比对它，不一致就整任务重下，
   * 避免把另一条流的段追加到旧文件后面拼出坏文件。
   */
  private static playlistKey(playlist: HlsPlaylist): string {
    const segs: HlsSegment[] = playlist.segments;
    if (segs.length === 0) {
      return '';
    }
    const first: HlsSegment = segs[0];
    const last: HlsSegment = segs[segs.length - 1];
    const raw: string = `${segs.length}|${first.uri}|${last.uri}|${first.keyUri}|${playlist.initUri}`;
    // 简单多项式哈希（模 2^31-1）：只用来判断“是不是同一份清单”，不需要抗碰撞
    let h: number = 5381;
    for (let i = 0; i < raw.length; i++) {
      h = (h * 33 + raw.charCodeAt(i)) % 2147483647;
    }
    return `${segs.length}_${h.toString(16)}`;
  }

  /** 拉一个 m3u8 清单的正文：原生先拉（带任务存的会话），403 再走 WebView。 */
  private async fetchPlaylistText(playlistUrl: string, task: DownloadTaskInfo): Promise<string> {
    const headers: Record<string, string> = this.headersFor(task, playlistUrl);
    // r247：先试 Aria2（实测能过 CDN 的传输；失败就落回原有链路，不改下面任何逻辑）。
    try {
      return await this.fetchPlaylistViaAria2(playlistUrl, headers, task);
    } catch (e) {
      logWarn(`清单 Aria2 拉取失败，改试原生: ${(e as Error).message}`);
    }
    try {
      return await HttpClient.fetchText(playlistUrl, headers);
    } catch (e) {
      // 原生被 CDN 按 TLS 指纹 403：改走浏览器（浏览器指纹 + Cookie）。
      if (HlsDownloader.is403(e as Error)) {
        // r236：先试隐藏 WebView 的真实导航取清单（loadUrl 带 Referer，不走 CORS；
        // 老的 WebView“下载”路已证伪：startDownload 不带 Referer 会 403（36），
        // 锚点点击只导航不下载——清单是文本，导航/下载都拿不到正文）。
        if (NavWebFetcher.hasController()) {
          logWarn(`清单原生拉取 403，改走导航取流: ${playlistUrl}`);
          try {
            const referer: string = headers['Referer'] ?? task.referer ?? '';
            return await NavWebFetcher.fetchText(playlistUrl, referer);
          } catch (err) {
            logWarn(`清单导航取流也失败，改试 CDP: ${(err as Error).message}`);
          }
        }
        // r239：再试 CDP——页面内 fetch 是子资源请求（CDN 放行），Network.getResponseBody
        // 在网络层读正文，CORS 拦不住（导航已死：r238 日志 CDN 对导航直接 403）。
        if (CdpFetcher.isAvailable()) {
          logWarn(`清单改走 CDP: ${playlistUrl}`);
          try {
            const referer: string = headers['Referer'] ?? task.referer ?? '';
            return await CdpFetcher.fetchText(playlistUrl, referer);
          } catch (err) {
            logWarn(`清单 CDP 也失败，改试 WebView fetch: ${(err as Error).message}`);
          }
        }
        // 退回 WebView fetch：清单的 CORS 头时有时无，碰运气。
        if (WebViewFetcher.hasWebController()) {
          return await WebViewFetcher.fetchText(playlistUrl, headers);
        }
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    }
  }

  /** 拉取一个 m3u8 清单（先取正文，再解析） */
  private async parsePlaylist(playlistUrl: string, task: DownloadTaskInfo): Promise<HlsPlaylist> {
    const text: string = await this.fetchPlaylistText(playlistUrl, task);
    return await this.parsePlaylistContent(text, playlistUrl, task);
  }

  /**
   * r154（1DM 的做法）：重新拉一次清单，拿新签名的分片地址。
   * 用任务存的会话（Cookie/Referer/UA）去拉 task.url（当初的清单地址），原生先拉、403 走 WebView。
   * 成功返回新清单 + 正文；失败返回 null（调用方退回旧清单，不因此多失败一次）。
   * 采用新清单时由调用方把正文和指纹写回任务并落库。
   */
  private async refreshPlaylist(task: DownloadTaskInfo): Promise<RefreshedPlaylist | null> {
    let text: string;
    try {
      text = await this.fetchPlaylistText(task.url, task);
    } catch (e) {
      logWarn(`重新拉清单失败: ${(e as Error).message}`);
      return null;
    }
    let fresh: HlsPlaylist;
    try {
      fresh = await this.parsePlaylistContent(text, task.url, task);
    } catch (e) {
      logWarn(`新清单解析失败: ${(e as Error).message}`);
      return null;
    }
    if (fresh.segments.length === 0) {
      logWarn('新清单里没有分片，放弃刷新');
      return null;
    }
    return { playlist: fresh, text: text };
  }

  /** 解析 m3u8 正文：主播放列表自动选最高码率变体；媒体播放列表解析分片 */
  private async parsePlaylistContent(text: string, baseUrl: string,
    task: DownloadTaskInfo): Promise<HlsPlaylist> {
    const body: string = (text ?? '').trimStart();
    if (body.length === 0) {
      throw new Error('播放列表为空');
    }
    // CDN 拦截时经常返回一个 HTML 错误页（状态码还是 200），这里要认出来，别当 m3u8 解析
    if (!body.startsWith('#EXTM3U')) {
      const head: string = body.substring(0, 40).replace(/\s+/g, ' ');
      throw new Error(`清单不是 m3u8 格式（可能被 CDN 拦截，返回内容开头：${head}）`);
    }
    // #EXT-X-MAP 不再直接抛错：那是 fMP4 的初始化分片，parseMediaPlaylist 会解析出来、先写文件头。
    // 媒体分片的 #EXT-X-BYTERANGE 仍不支持，在 parseMediaPlaylist 里按行判（MAP 行里的 BYTERANGE 不算）。
    // 主播放列表：按 BANDWIDTH 选最高码率的变体
    if (body.includes('#EXT-X-STREAM-INF')) {
      const variantUrl: string | null = HlsDownloader.pickBestVariant(body, baseUrl);
      if (!variantUrl) {
        throw new Error('主播放列表中没有可用的变体流');
      }
      logInfo(`主播放列表，选用变体: ${variantUrl}`);
      return await this.parsePlaylist(variantUrl, task);
    }
    return HlsDownloader.parseMediaPlaylist(body, baseUrl);
  }

  /** 从主播放列表选最高 BANDWIDTH 的变体地址 */
  private static pickBestVariant(text: string, baseUrl: string): string | null {
    const lines: string[] = text.split('\n').map((l: string) => l.trim());
    let bestUrl: string | null = null;
    let bestBandwidth = -1;
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i];
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        const m: RegExpExecArray | null = /BANDWIDTH=(\d+)/.exec(line);
        const bandwidth: number = m ? parseInt(m[1], 10) : 0;
        for (let j = i + 1; j < lines.length; j++) {
          const uriLine: string = lines[j];
          if (uriLine.length > 0 && !uriLine.startsWith('#')) {
            if (bandwidth > bestBandwidth) {
              bestBandwidth = bandwidth;
              bestUrl = resolveUrl(baseUrl, uriLine);
            }
            break;
          }
        }
      }
    }
    return bestUrl;
  }

  /** 解析媒体播放列表：分片 URI、时长、密钥（#EXT-X-KEY）、fMP4 初始化分片（#EXT-X-MAP） */
  private static parseMediaPlaylist(text: string, baseUrl: string): HlsPlaylist {
    const lines: string[] = text.split('\n').map((l: string) => l.trim());
    const segments: HlsSegment[] = [];
    let initUri = '';
    let initByteRange = '';
    let duration = 0;
    let keyUri = '';
    let keyIv = '';
    let keyMethod = '';
    let mediaSequence = 0;
    let index = 0;
    // r186 M-32：#EXT-X-BYTERANGE 是“下一分片的字节区间”，@o 省略时从上一分片结尾接着算
    let pendingByteRange = '';
    let nextByteOffset = 0;
    for (const line of lines) {
      if (line.startsWith('#EXT-X-MAP')) {
        // fMP4 初始化分片：URI="init.mp4"，可带 BYTERANGE="720@0"（只拉该区间）
        const uriMatch: RegExpExecArray | null = /URI="([^"]+)"/.exec(line);
        if (uriMatch) {
          initUri = resolveUrl(baseUrl, uriMatch[1]);
        }
        const rangeMatch: RegExpExecArray | null = /BYTERANGE="([^"]+)"/.exec(line);
        if (rangeMatch) {
          initByteRange = rangeMatch[1];
        }
      } else if (line.startsWith('#EXT-X-BYTERANGE')) {
        // r186 M-32：媒体分片的字节区间（独立一行，作用于下一行分片 URI）
        const m: RegExpExecArray | null = /#EXT-X-BYTERANGE:(\d+)(?:@(\d+))?/.exec(line);
        if (!m) {
          throw new Error(`#EXT-X-BYTERANGE 格式非法: ${line}`);
        }
        const len: number = parseInt(m[1], 10);
        const off: number = m[2] !== undefined ? parseInt(m[2], 10) : nextByteOffset;
        if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
          throw new Error(`#EXT-X-BYTERANGE 非法: ${line}`);
        }
        pendingByteRange = `${len}@${off}`;
        nextByteOffset = off + len;
      } else if (line.startsWith('#EXT-X-MEDIA-SEQUENCE')) {
        const m: RegExpExecArray | null = /#EXT-X-MEDIA-SEQUENCE:(\d+)/.exec(line);
        if (m) {
          mediaSequence = parseInt(m[1], 10);
        }
      } else if (line.startsWith('#EXT-X-KEY')) {
        const methodMatch: RegExpExecArray | null = /METHOD=([^,]+)/.exec(line);
        const method: string = methodMatch ? methodMatch[1].trim() : '';
        if (method === 'NONE') {
          keyUri = '';
          keyIv = '';
          keyMethod = '';
        } else if (method === 'AES-128' || method === 'AES-256' || method === 'SAMPLE-AES') {
          // r186 M-31：AES-256 与 AES-128 同格式（密钥地址 + 可选 IV），密钥长度决定算法
          // r188 M-31：SAMPLE-AES 同样是密钥地址 + 可选 IV，但解密走按样本 CTR（decryptSampleAesSegment）
          const uriMatch: RegExpExecArray | null = /URI="([^"]+)"/.exec(line);
          keyUri = uriMatch ? resolveUrl(baseUrl, uriMatch[1]) : '';
          if (keyUri.length === 0) {
            throw new Error(`${method} 加密但缺少密钥地址（KEY URI）`);
          }
          const ivMatch: RegExpExecArray | null = /IV=0x([0-9a-fA-F]+)/.exec(line);
          keyIv = ivMatch ? ivMatch[1] : '';
          keyMethod = method;
        } else {
          throw new Error(`暂不支持 ${method.length > 0 ? method : '未知'} 加密的 HLS 流（仅支持 AES-128 / AES-256 / SAMPLE-AES / 不加密）`);
        }
      } else if (line.startsWith('#EXTINF')) {
        const m: RegExpExecArray | null = /#EXTINF:([\d.]+)/.exec(line);
        duration = m ? parseFloat(m[1]) : 0;
      } else if (line.length > 0 && !line.startsWith('#')) {
        const seg: HlsSegment = new HlsSegment();
        seg.uri = resolveUrl(baseUrl, line);
        seg.duration = duration;
        seg.keyUri = keyUri;
        seg.keyIv = keyIv;
        seg.keyMethod = keyMethod;
        seg.index = index;
        // r186 M-32：本分片的字节区间（没有就是整文件）
        seg.byteRange = pendingByteRange;
        pendingByteRange = '';
        segments.push(seg);
        index++;
        duration = 0;
      }
    }
    // 没有显式 IV 时，用“媒体序号 + 分片序号”作 16 字节大端 IV（HLS 规范默认值）
    for (let i = 0; i < segments.length; i++) {
      const seg: HlsSegment = segments[i];
      if (seg.keyUri.length > 0 && seg.keyIv.length === 0) {
        const seq: number = mediaSequence + seg.index;
        seg.keyIv = seq.toString(16).padStart(32, '0');
      }
    }
    return { segments: segments, initUri: initUri, initByteRange: initByteRange };
  }

  /** 拉取 fMP4 初始化分片（#EXT-X-MAP），带 3 次重试；带 BYTERANGE 时按区间拉（必须是 206）。 */
  private async fetchInitSegment(uri: string, byteRange: string,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, uri);
    let lastError: Error | null = null;
    // r247：先试 Aria2（实测能过 CDN 的传输；失败就落回原有链路，不改下面任何逻辑）。
    try {
      return await this.fetchInitSegmentViaAria2(uri, byteRange, headers, task);
    } catch (e) {
      lastError = e instanceof Error ? e : new Error(`${e}`);
      logWarn(`初始化分片 Aria2 拉取失败，改试原生: ${lastError.message}`);
    }
    for (let attempt = 0; attempt < MAX_RETRY; attempt++) {
      try {
        if (byteRange.length > 0) {
          const parts: string[] = byteRange.split('@');
          const len: number = parseInt(parts[0], 10);
          const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
          if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
            throw new Error(`初始化分片 BYTERANGE 非法: ${byteRange}`);
          }
          return await HttpClient.fetchRange(uri, off, off + len - 1, headers);
        }
        return await HttpClient.fetchArrayBuffer(uri, headers);
      } catch (e) {
        lastError = e instanceof Error ? e : new Error(`${e}`);
        logWarn(`初始化分片拉取失败（第 ${attempt + 1} 次）: ${lastError.message}`);
      }
    }
    // 原生三次都失败且是 403 或连接层失败：改走 WebView 拉
    if (lastError && (HlsDownloader.is403(lastError) || HttpClient.isConnectionError(lastError)) &&
      WebViewFetcher.hasWebController()) {
      // r229：先试 WebView“下载”（不走 CORS，初始化分片是二进制文件，fetch 会被 CORS 拦）
      try {
        logWarn(`初始化分片原生拉取失败（${lastError.message}），改走 WebView 下载: ${uri}`);
        const tmpPath: string = `${task.filePath.substring(0, task.filePath.lastIndexOf('/'))}/.hls_init_${task.id}.tmp`;
        try {
          await WebViewDownloader.download(uri, tmpPath);
          const stat: fs.Stat = fs.statSync(tmpPath);
          if (stat.size <= 0) {
            throw new Error('WebView 下载的初始化分片是空文件');
          }
          let initBuf: ArrayBuffer;
          if (byteRange.length > 0) {
            const parts: string[] = byteRange.split('@');
            const len: number = parseInt(parts[0], 10);
            const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
            if (isNaN(len) || isNaN(off) || len <= 0 || off < 0 || off + len > stat.size) {
              throw new Error(`初始化分片 BYTERANGE 非法或越界: ${byteRange}`);
            }
            const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
            try {
              initBuf = new ArrayBuffer(len);
              fs.readSync(f.fd, initBuf, { offset: off, length: len });
            } finally {
              fs.closeSync(f);
            }
          } else {
            const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
            try {
              initBuf = new ArrayBuffer(stat.size);
              fs.readSync(f.fd, initBuf);
            } finally {
              fs.closeSync(f);
            }
          }
          return initBuf;
        } finally {
          try {
            fs.unlinkSync(tmpPath);
          } catch (e) {
            // 忽略
          }
        }
      } catch (e) {
        lastError = e instanceof Error ? e : new Error(`${e}`);
        logWarn(`初始化分片 WebView 下载也失败，改试 CDP: ${lastError.message}`);
      }
      // r239：CDP（页面 fetch 是子资源请求，getResponseBody 在网络层读正文，CORS 拦不住）。
      if (CdpFetcher.isAvailable()) {
        try {
          logWarn(`初始化分片改走 CDP: ${uri}`);
          return await this.fetchInitSegmentViaCdp(uri, byteRange, task);
        } catch (e) {
          lastError = e instanceof Error ? e : new Error(`${e}`);
          logWarn(`初始化分片 CDP 也失败，改试 WebView fetch: ${lastError.message}`);
        }
      }
      try {
        const webHeaders: Record<string, string> = {};
        for (const k of Object.keys(headers)) {
          webHeaders[k] = headers[k];
        }
        if (byteRange.length > 0) {
          const parts: string[] = byteRange.split('@');
          const len: number = parseInt(parts[0], 10);
          const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
          if (!isNaN(len) && !isNaN(off) && len > 0 && off >= 0) {
            webHeaders['Range'] = `bytes=${off}-${off + len - 1}`;
          }
        }
        logWarn(`初始化分片改走 WebView fetch: ${uri}`);
        return await WebViewFetcher.fetchArrayBuffer(uri, webHeaders);
      } catch (e) {
        lastError = e instanceof Error ? e : new Error(`${e}`);
      }
    }
    throw lastError ?? new Error('初始化分片拉取失败');
  }

  /** r239：经 CDP 拉初始化分片。带 BYTERANGE 时整文件拉下来再截该区间（和 WebView 下载路一样）。 */
  private async fetchInitSegmentViaCdp(uri: string, byteRange: string,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, uri);
    const referer: string = headers['Referer'] ?? task.referer ?? '';
    const buf: ArrayBuffer = await CdpFetcher.fetchArrayBuffer(uri, referer);
    if (byteRange.length === 0) {
      return buf;
    }
    const parts: string[] = byteRange.split('@');
    const len: number = parseInt(parts[0], 10);
    const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
    if (isNaN(len) || isNaN(off) || len <= 0 || off < 0 || off + len > buf.byteLength) {
      throw new Error(`初始化分片 BYTERANGE 非法或越界: ${byteRange}`);
    }
    return buf.slice(off, off + len);
  }

  /**
   * r229：经 WebView 的“下载”拉一个分片（浏览器 TLS 指纹 + Cookie，CDN 认浏览器才放行；
   * 下载不走 CORS，.ts 分片不再被“Failed to fetch”拦）。下到临时文件再读进内存。
   * 带 BYTERANGE 时整文件下下来再截该区间（罕见，接受重复下载的代价）。
   */
  private async fetchSegmentViaWebViewDownload(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    if (!WebViewDownloader.available()) {
      throw new Error('WebView 未就绪');
    }
    // 临时文件：和任务文件同目录（不跨盘），文件名带分片序号防重名
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const tmpPath: string = `${dir}/.hls_seg_${task.id}_${seg.index}.tmp`;
    let lastReceived: number = 0;
    try {
      await WebViewDownloader.download(seg.uri, tmpPath, (received: number): void => {
        const delta: number = received - lastReceived;
        lastReceived = received;
        if (delta > 0) {
          task.downloadedSize += delta;
          if (onBytes) {
            onBytes(task);
          }
        }
      });
      const stat: fs.Stat = fs.statSync(tmpPath);
      if (stat.size <= 0) {
        throw new Error('WebView 下载的分片是空文件');
      }
      let buf: ArrayBuffer;
      if (seg.byteRange.length > 0) {
        const parts: string[] = seg.byteRange.split('@');
        const len: number = parseInt(parts[0], 10);
        const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
        if (isNaN(len) || isNaN(off) || len <= 0 || off < 0 || off + len > stat.size) {
          throw new Error(`分片 BYTERANGE 非法或越界: ${seg.byteRange}`);
        }
        const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
        try {
          buf = new ArrayBuffer(len);
          fs.readSync(f.fd, buf, { offset: off, length: len });
        } finally {
          fs.closeSync(f);
        }
      } else {
        const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
        try {
          buf = new ArrayBuffer(stat.size);
          fs.readSync(f.fd, buf);
        } finally {
          fs.closeSync(f);
        }
      }
      // 进度回调可能没覆盖完全部字节（小文件一次下完不触发更新），按实际读到的补齐
      if (buf.byteLength > lastReceived) {
        task.downloadedSize += buf.byteLength - lastReceived;
        if (onBytes) {
          onBytes(task);
        }
      }
      await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
      return buf;
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 临时文件删不掉也不阻塞
      }
    }
  }

  /**
   * r232：经 WebView 的“下载”拉解密密钥（16/32 字节的小文件）。
   * 背景：r229 给分片和初始化分片加了 WebView 下载兜底，但解密密钥的拉取漏了——
   * 三处 decrypt 方法里密钥原生 403 后只试 WebView fetch，而密钥文件和 .ts 一样没有
   * CORS 头，fetch 直接 "Failed to fetch"，整个 HLS 任务没等分片下载就死了，
   * 所以日志里一次都没出现过“改走 WebView 下载”。密钥走下载（不走 CORS）才能拿到。
   * 密钥不计入下载进度（不写 downloadedSize），下到临时文件读完就删。
   */
  private async fetchKeyViaWebViewDownload(keyUri: string, task: DownloadTaskInfo): Promise<ArrayBuffer> {
    if (!WebViewDownloader.available()) {
      throw new Error('WebView 未就绪');
    }
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const tmpPath: string = `${dir}/.hls_key_${task.id}.tmp`;
    try {
      await WebViewDownloader.download(keyUri, tmpPath);
      const stat: fs.Stat = fs.statSync(tmpPath);
      if (stat.size <= 0) {
        throw new Error('WebView 下载的密钥是空文件');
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

  /** 经 WebView 拉一个分片（浏览器 TLS 指纹 + Cookie）：边收边加进度。 */
  private async fetchSegmentViaWebView(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    let lastReceived = 0;
    // r186 M-32：带 BYTERANGE 的分片走 WebView 时也带 Range 头，只拉该区间
    const webHeaders: Record<string, string> = {};
    for (const k of Object.keys(headers)) {
      webHeaders[k] = headers[k];
    }
    if (seg.byteRange.length > 0) {
      const parts: string[] = seg.byteRange.split('@');
      const len: number = parseInt(parts[0], 10);
      const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
      if (!isNaN(len) && !isNaN(off) && len > 0 && off >= 0) {
        webHeaders['Range'] = `bytes=${off}-${off + len - 1}`;
      }
    }
    const buf: ArrayBuffer = await WebViewFetcher.fetchArrayBuffer(seg.uri, webHeaders,
      (received: number) => {
        // base64 截到达就累加进度，别等整段拉完才跳变（否则界面一直 0 B，看着像卡死）
        const delta: number = received - lastReceived;
        lastReceived = received;
        if (delta > 0) {
          task.downloadedSize += delta;
          if (onBytes) {
            onBytes(task);
          }
        }
      });
    // base64 估算的零头（末尾补位）在这里校准成实际字节数
    if (buf.byteLength > lastReceived) {
      task.downloadedSize += buf.byteLength - lastReceived;
      if (onBytes) {
        onBytes(task);
      }
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    return buf;
  }

  /** r239：经 CDP 拉一个分片（页面 fetch 是子资源请求，Network.getResponseBody 在网络层
   * 读正文，CORS 拦不住）。BYTERANGE 分片跳过——页面 fetch 不能带 Range 头（会触发预检），
   * 由调用方退回 WebView fetch。进度一次算（CDP 不流式回传）。 */
  private async fetchSegmentViaCdp(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    if (seg.byteRange.length > 0) {
      throw new Error('CDP 不支持 BYTERANGE 分片');
    }
    const referer: string = headers['Referer'] ?? task.referer ?? '';
    const buf: ArrayBuffer = await CdpFetcher.fetchArrayBuffer(seg.uri, referer);
    task.downloadedSize += buf.byteLength;
    if (onBytes) {
      onBytes(task);
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    return buf;
  }

  /** r239：经 CDP 拉解密密钥（16/32 字节小文件，getResponseBody 稳拿）。 */
  private async fetchKeyViaCdp(keyUri: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const referer: string = headers['Referer'] ?? task.referer ?? '';
    return await CdpFetcher.fetchArrayBuffer(keyUri, referer);
  }

  // ---------------- r247：Aria2 传输（实测能过 CDN 的那套，见 Aria2Bridge） ----------------
  // Aria2 下载是串行的（native 侧全局互斥锁，一次只跑一个会话），
  // 但单文件内部仍是 16 线程分段。失败时抛错，调用方落回原有链路。

  /** r247：经 Aria2 拉清单正文（下到临时文件再读成字符串）。 */
  private async fetchPlaylistViaAria2(playlistUrl: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<string> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const tmpPath: string = `${dir}/.hls_aria2_playlist_${task.id}.tmp`;
    logInfo(`Aria2 拉清单: ${playlistUrl.substring(0, 100)}`);
    const text: string = await bridge.fetchText(playlistUrl, headers, tmpPath);
    logInfo(`Aria2 拉清单完成: ${text.length} 字节`);
    return text;
  }

  /** r247：经 Aria2 拉一个分片。BYTERANGE 分片传 Range 区间（aria2 发 Range 请求头）。
   * r253：进度实时化——分片下载中 native 约每 200ms 报一次本分片已下载字节，
   * 按增量累加到 task.downloadedSize（多分片并行时各算各的增量，不互相覆盖）。 */
  private async fetchSegmentViaAria2(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const tmpPath: string = `${dir}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`;
    let range: string = '';
    if (seg.byteRange.length > 0) {
      const parts: string[] = seg.byteRange.split('@');
      const len: number = parseInt(parts[0], 10);
      const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
      if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
        throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
      }
      range = `${off}-${off + len - 1}`;
    }
    logInfo(`Aria2 拉分片 ${seg.index}: ${seg.uri.substring(0, 100)}`);
    // 本分片 native 已报字节数（增量基准）：进度回调报的是本分片绝对字节，
    // 转增量再累加；完成时按实际字节数补齐余量，不双算。
    // r456：带本轮取消键——暂停/取消时 native 按键摘除本分片（见 pause）。
    let segCompleted: number = 0;
    const buf: ArrayBuffer = await bridge.fetchArrayBuffer(seg.uri, headers, tmpPath, range,
      (completed: number, total: number): void => {
        const delta: number = Math.max(0, completed - segCompleted);
        segCompleted = completed;
        task.downloadedSize += delta;
        if (onBytes) {
          onBytes(task);
        }
      }, this.runKeys.get(task.id) ?? '');
    if (seg.byteRange.length > 0) {
      // Range 语义：aria2 下到的应正好是该区间；服务器若回 200（整文件）长度会对不上，
      // 抛错落回原有链路（WebView 下载会整文件拉下来再截区间）。
      const wantLen: number = parseInt(seg.byteRange.split('@')[0], 10);
      if (buf.byteLength !== wantLen) {
        throw new Error(`Aria2 分片 BYTERANGE 长度不对: 要 ${wantLen}，得 ${buf.byteLength}`);
      }
    }
    // 进度回调可能因节流丢了尾巴：按实际拿到的字节数补齐余量（只加余量，不双算）。
    task.downloadedSize += Math.max(0, buf.byteLength - segCompleted);
    if (onBytes) {
      onBytes(task);
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    return buf;
  }

  /** r463：读 Aria2 批量下载落下的临时文件（与 Aria2Bridge.fetchArrayBuffer 的
   * 读法同口径：空文件算失败；临时文件的删除由调用方负责）。 */
  private static readAria2TmpFile(tmpPath: string): ArrayBuffer {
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
  }

  /**
   * r463：一批分片的批量结算——整批先走一次 Aria2 单会话批量下载（一个会话
   * 挂满本批分片并发下，见 Aria2Bridge.downloadBatch），逐片结果填进
   * settledBufs/settledErrs，口径与此前逐片 Promise.all 调 fetchSegment 一致：
   * - 批量成功 → 读临时文件成 ArrayBuffer（BYTERANGE 长度校验、进度按实际
   *   字节补齐、限速节流，都与 fetchSegmentViaAria2 的收尾一致）；
   * - 批量取消 → 该片记取消错误，不走兜底（结算层按“停止”处理，同 r456）；
   * - 批量失败（或整批没跑起来且不是取消）→ 该片走 fetchSegmentAfterAria2
   *   兜底链（跳过 Aria2 首试——批量里已经试过一轮），多片并发跑；
   * - 桥不可用 → 整批退回旧逐片路径（fetchSegment 逐片调）。
   * 批量期间的进度增量按逐片已报字节累加（同 fetchSegmentViaAria2 的
   * segCompleted 口径）；失败片已报的增量不回扣，与旧单片路径一致
   * （写盘/暂停收尾时按真实落盘字节重新锚定）。
   */
  private async fetchBatchSettled(task: DownloadTaskInfo, batch: HlsSegment[],
    settledBufs: (ArrayBuffer | null)[], settledErrs: (Error | null)[],
    onBytes?: (task: DownloadTaskInfo) => void,
    onSessionWait?: (waiting: boolean) => void): Promise<void> {
    // r473：本函数内一切字节进度（批量进度/成功补齐/兜底分片）都意味着
    // 本任务已在出数据——先把会话等待封口（兜底路径不经桥的等待回调，
    // 靠这里补清），再透传原回调。聚合口径在 start 的 sessionWaitCb。
    const onBytesOrig: ((task: DownloadTaskInfo) => void) | undefined = onBytes;
    onBytes = (t: DownloadTaskInfo): void => {
      if (onSessionWait) {
        onSessionWait(false);
      }
      if (onBytesOrig) {
        onBytesOrig(t);
      }
    };
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge || typeof bridge.downloadBatch !== 'function') {
      await Promise.all(batch.map(async (seg: HlsSegment, idx: number): Promise<void> => {
        try {
          settledBufs[idx] = await this.fetchSegment(task, seg, onBytes);
        } catch (e) {
          settledErrs[idx] = e instanceof Error ? e : new Error(`${e}`);
        }
      }));
      return;
    }
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    // 组装批量项：请求头/Range/临时路径与 fetchSegmentViaAria2 逐字同口径。
    // Range 非法的片不进批量（记预置错误、稍后走兜底——与单片路径里
    // fetchSegmentViaAria2 先抛错再落兜底的行为一致）。
    const items: HlsAria2BatchItem[] = [];
    const itemBatchIdx: number[] = [];
    const nativePos: Map<number, number> = new Map<number, number>();
    const preErrs: Map<number, Error> = new Map<number, Error>();
    for (let idx = 0; idx < batch.length; idx++) {
      const seg: HlsSegment = batch[idx];
      let range: string = '';
      if (seg.byteRange.length > 0) {
        const parts: string[] = seg.byteRange.split('@');
        const len: number = parseInt(parts[0], 10);
        const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
        if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
          preErrs.set(idx, new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`));
          continue;
        }
        range = `${off}-${off + len - 1}`;
      }
      nativePos.set(idx, items.length);
      itemBatchIdx.push(idx);
      items.push({
        url: seg.uri,
        outPath: `${dir}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`,
        headers: this.headersFor(task, seg.uri),
        range: range
      });
    }
    const batchStartMs: number = Date.now();
    logInfo(`Aria2 批量拉分片 ${batch[0].index}~${batch[batch.length - 1].index}（${items.length} 片一会话）: ${batch[0].uri.substring(0, 100)}`);
    // 逐片已报字节（增量基准，同 fetchSegmentViaAria2 的 segCompleted）
    const segCompleted: number[] = new Array<number>(batch.length).fill(0);
    let results: HlsAria2BatchResult[] | null = null;
    let batchError: Error | null = null;
    if (items.length > 0) {
      try {
        results = await bridge.downloadBatch(items,
          (index: number, completed: number, total: number): void => {
            if (index < 0 || index >= itemBatchIdx.length) {
              return;
            }
            const bIdx: number = itemBatchIdx[index];
            const delta: number = Math.max(0, completed - segCompleted[bIdx]);
            segCompleted[bIdx] = completed;
            task.downloadedSize += delta;
            if (onBytes) {
              onBytes(task);
            }
          }, this.runKeys.get(task.id) ?? '', onSessionWait);
      } catch (e) {
        // 整批没跑起来（native 缺失/参数非法）：不是取消就全片走兜底，
        // 是取消就全片记取消（与单片路径 fetchSegment 的取消上抛同语义）。
        batchError = e instanceof Error ? e : new Error(`${e}`);
      }
    }
    // 逐片归置：成功读文件、取消记错、失败攒起来并发走兜底
    const fallbackIdx: number[] = [];
    const fallbackErr: Map<number, Error> = new Map<number, Error>();
    for (let idx = 0; idx < batch.length; idx++) {
      const seg: HlsSegment = batch[idx];
      const pre: Error | undefined = preErrs.get(idx);
      if (pre) {
        fallbackIdx.push(idx);
        fallbackErr.set(idx, pre);
        continue;
      }
      if (batchError) {
        if (HlsDownloader.isAria2Cancelled(batchError)) {
          settledErrs[idx] = batchError;
        } else {
          fallbackIdx.push(idx);
          fallbackErr.set(idx, batchError);
        }
        continue;
      }
      const pos: number | undefined = nativePos.get(idx);
      const r: HlsAria2BatchResult | undefined =
        (results && pos !== undefined) ? results[pos] : undefined;
      if (!r) {
        fallbackIdx.push(idx);
        fallbackErr.set(idx, new Error('Aria2 批量下载无结果'));
        continue;
      }
      if (r.cancelled) {
        settledErrs[idx] = new Error(r.error.length > 0 ? r.error : 'ARIA2_CANCELLED: 下载已被暂停取消');
        continue;
      }
      if (!r.ok) {
        logWarn(`分片 ${seg.index} Aria2 批量拉取失败，改试原有链路: ${r.error}`);
        fallbackIdx.push(idx);
        fallbackErr.set(idx, new Error(r.error));
        continue;
      }
      const tmpPath: string = `${dir}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`;
      try {
        const buf: ArrayBuffer = HlsDownloader.readAria2TmpFile(tmpPath);
        if (seg.byteRange.length > 0) {
          // 与单片路径同口径：Range 下到的应正好是该区间，长度不对抛错落兜底
          const wantLen: number = parseInt(seg.byteRange.split('@')[0], 10);
          if (buf.byteLength !== wantLen) {
            throw new Error(`Aria2 分片 BYTERANGE 长度不对: 要 ${wantLen}，得 ${buf.byteLength}`);
          }
        }
        // 进度回调可能因节流丢了尾巴：按实际字节补齐余量（只加余量，不双算）
        task.downloadedSize += Math.max(0, buf.byteLength - segCompleted[idx]);
        if (onBytes) {
          onBytes(task);
        }
        await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
        settledBufs[idx] = buf;
      } catch (e) {
        logWarn(`分片 ${seg.index} Aria2 批量结果读取失败，改试原有链路: ${(e as Error).message}`);
        fallbackIdx.push(idx);
        fallbackErr.set(idx, e instanceof Error ? e : new Error(`${e}`));
      } finally {
        try {
          fs.unlinkSync(tmpPath);
        } catch (e2) {
          // 临时文件删不掉也不阻塞
        }
      }
    }
    // 失败片的临时文件清掉（aria2 可能留了半截文件；与单片路径
    // fetchArrayBuffer 的 finally 删临时文件同口径），再并发走兜底链。
    for (const idx of fallbackIdx) {
      const seg: HlsSegment = batch[idx];
      try {
        fs.unlinkSync(`${dir}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`);
      } catch (e) {
        // 不存在/删不掉都不阻塞
      }
    }
    await Promise.all(fallbackIdx.map(async (idx: number): Promise<void> => {
      const seg: HlsSegment = batch[idx];
      try {
        settledBufs[idx] = await this.fetchSegmentAfterAria2(task, seg,
          this.headersFor(task, seg.uri), fallbackErr.get(idx) ?? null, onBytes);
      } catch (e) {
        settledErrs[idx] = e instanceof Error ? e : new Error(`${e}`);
      }
    }));
    const okCount: number = settledBufs.filter((b: ArrayBuffer | null): boolean => b !== null).length;
    logInfo(`Aria2 批量分片结算: ${okCount}/${batch.length} 片已就绪（本批用时 ${Date.now() - batchStartMs}ms）`);
  }

  /** r247：经 Aria2 拉 fMP4 初始化分片。BYTERANGE 时按区间拉（必须是 206 语义，aria2 发 Range 头）。 */
  private async fetchInitSegmentViaAria2(uri: string, byteRange: string,
    headers: Record<string, string>, task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const tmpPath: string = `${dir}/.hls_aria2_init_${task.id}.tmp`;
    let range: string = '';
    if (byteRange.length > 0) {
      const parts: string[] = byteRange.split('@');
      const len: number = parseInt(parts[0], 10);
      const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
      if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
        throw new Error(`初始化分片 BYTERANGE 非法: ${byteRange}`);
      }
      range = `${off}-${off + len - 1}`;
    }
    logInfo(`Aria2 拉初始化分片: ${uri.substring(0, 100)}`);
    const buf: ArrayBuffer = await bridge.fetchArrayBuffer(uri, headers, tmpPath, range);
    if (byteRange.length > 0) {
      // Range 语义：aria2 下到的就是该区间，不用再截；但长度不对要报错
      const wantLen: number = parseInt(byteRange.split('@')[0], 10);
      if (buf.byteLength !== wantLen) {
        throw new Error(`Aria2 初始化分片长度不对: 要 ${wantLen}，得 ${buf.byteLength}`);
      }
    }
    return buf;
  }

  /** r247：经 Aria2 拉解密密钥（16/32 字节小文件）。 */
  private async fetchKeyViaAria2(keyUri: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const tmpPath: string = `${dir}/.hls_aria2_key_${task.id}.tmp`;
    logInfo(`Aria2 拉密钥: ${keyUri.substring(0, 100)}`);
    return await bridge.fetchArrayBuffer(keyUri, headers, tmpPath);
  }

  /**
   * r247：拉解密密钥的统一入口：Aria2 → 原生 → WebView 下载 → CDP → WebView fetch。
   * Aria2 失败不抛，直接落回下一级；全部失败才抛错。三处解密（AES-CBC / SAMPLE-AES TS / SAMPLE-AES fMP4）共用。
   */
  private async fetchKeyBuffer(keyUri: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    try {
      return await this.fetchKeyViaAria2(keyUri, headers, task);
    } catch (e) {
      logWarn(`密钥 Aria2 拉取失败，改试原生: ${(e as Error).message}`);
    }
    try {
      return await HttpClient.fetchArrayBuffer(keyUri, headers);
    } catch (e) {
      if (HlsDownloader.is403(e as Error) && WebViewFetcher.hasWebController()) {
        logWarn(`密钥原生拉取 403，改走 WebView 下载: ${keyUri}`);
        try {
          return await this.fetchKeyViaWebViewDownload(keyUri, task);
        } catch (err) {
          logWarn(`密钥 WebView 下载也失败，改试 CDP: ${(err as Error).message}`);
          try {
            return await this.fetchKeyViaCdp(keyUri, headers, task);
          } catch (err2) {
            logWarn(`密钥 CDP 也失败，改试 WebView fetch: ${(err2 as Error).message}`);
            return await WebViewFetcher.fetchArrayBuffer(keyUri, headers);
          }
        }
      }
      throw e instanceof Error ? e : new Error(`${e}`);
    }
  }

  /** 拉取一个分片的二进制内容，带 3 次重试 */
  private async fetchSegment(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, seg.uri);
    let lastError: Error | null = null;
    // r247：先试 Aria2（实测能过 CDN 的传输；失败就落回原有链路，不改下面任何逻辑）。
    try {
      return await this.fetchSegmentViaAria2(task, seg, headers, onBytes);
    } catch (e) {
      // r456：被暂停/取消摘除的 Aria2 分片立刻上抛——它不是失败，落进下面的
      // 兜底/重试链会把“立即暂停”拖成几十秒的重试，语义全错。
      if (HlsDownloader.isAria2Cancelled(e as Error)) {
        throw e instanceof Error ? e : new Error(`${e}`);
      }
      lastError = e as Error;
      logWarn(`分片 Aria2 拉取失败，改试原有链路: ${(e as Error).message}`);
    }
    return await this.fetchSegmentAfterAria2(task, seg, headers, lastError, onBytes);
  }

  /**
   * r463 拆分：fetchSegment 在 Aria2 首试失败后的全部兜底链（WebView 优先路 →
   * 原生 3 次重试 → WebView/CDP 兜底），逻辑与拆分前逐字一致，只是入口改成
   * 由 fetchSegment 与批量路径共同调用。aria2Error 是 Aria2 首试（单片或批量）
   * 的错误，进来时作 lastError 初值，后续分支对它的读写与拆分前完全相同。
   * 批量路径跳过 Aria2 首试是刻意的：批量里已经试过一轮，再单下一遍纯浪费
   * （超时类失败还会把整批拖住几十秒）。
   */
  private async fetchSegmentAfterAria2(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>, aria2Error: Error | null,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    let lastError: Error | null = aria2Error;
    // 这条任务之前走过 WebView 兜底：默认后续分片直接走 WebView，不再浪费时间原生重试。
    // r229：先试 WebView“下载”（不走 CORS，.ts 能过），再试 WebView fetch（CORS 会拦 .ts）。
    // 但 WebView 也会失败（站点按 IP 限速/风控时，浏览器上下文一样 403）——以前这里直接 return，
    // 失败连日志都没有，只剩外层一句“HLS 下载失败: HTTP 403”。现在记日志并退回原生再试。
    if (this.webViewPreferredTasks.has(task.id)) {
      try {
        return await this.fetchSegmentViaWebViewDownload(task, seg, onBytes);
      } catch (e) {
        logWarn(`分片 WebView 下载失败（${(e as Error).message}），改试 CDP: ${seg.uri.substring(0, 100)}`);
      }
      // r239：CDP（页面 fetch 是子资源请求，getResponseBody 在网络层读正文，CORS 拦不住）。
      if (CdpFetcher.isAvailable()) {
        try {
          return await this.fetchSegmentViaCdp(task, seg, headers, onBytes);
        } catch (e) {
          logWarn(`分片 CDP 失败（${(e as Error).message}），改试 WebView fetch: ${seg.uri.substring(0, 100)}`);
        }
      }
      try {
        return await this.fetchSegmentViaWebView(task, seg, headers, onBytes);
      } catch (e) {
        lastError = e as Error;
        logWarn(`分片 WebView 拉取失败（${lastError.message}），改回原生再试: ${seg.uri.substring(0, 100)}`);
        this.webViewPreferredTasks.delete(task.id);
      }
    }
    for (let attempt = 0; attempt < MAX_RETRY; attempt++) {
      let lastReceived = 0;
      try {
        // r186 M-32：带 BYTERANGE 的分片只拉该字节区间（多个分片常共用同一个文件地址）
        let buf: ArrayBuffer;
        if (seg.byteRange.length > 0) {
          const parts: string[] = seg.byteRange.split('@');
          const len: number = parseInt(parts[0], 10);
          const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
          if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
            throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
          }
          buf = await HttpClient.fetchRange(seg.uri, off, off + len - 1, headers);
          task.downloadedSize += buf.byteLength;
          if (onBytes) {
            onBytes(task);
          }
        } else {
          buf = await HttpClient.fetchArrayBufferWithProgress(seg.uri, headers,
            (received: number) => {
              const delta: number = received - lastReceived;
              lastReceived = received;
              if (delta > 0) {
                task.downloadedSize += delta;
                if (onBytes) {
                  onBytes(task);
                }
              }
            });
          if (buf.byteLength > lastReceived) {
            task.downloadedSize += buf.byteLength - lastReceived;
            if (onBytes) {
              onBytes(task);
            }
          }
        }
        await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
        return buf;
      } catch (e) {
        // 这次失败前已收到的字节已经算进已下载里，扣掉再重试，否则重试会重复计、进度超过 100%
        task.downloadedSize = Math.max(0, task.downloadedSize - lastReceived);
        lastError = e as Error;
        if (HlsDownloader.is403(lastError)) {
          // 403 有两种成因：CDN 按指纹拦原生（走 WebView 能过），或者请求太密被限速/风控（等一会儿才行）。
          // 页面还活着 → 立刻改走 WebView；页面已经关了（WebView 兜底不可用）→ 只能退避重试。
          if (WebViewFetcher.hasWebController()) {
            break;
          }
          this.slowTasks.add(task.id);
          if (!this.rateLimitLogged.has(task.id)) {
            this.rateLimitLogged.add(task.id);
            logWarn(`分片 403 且浏览器页已关闭，无法走 WebView 兜底；改为慢速模式（并发 1）+ 退避重试`);
          }
          // 站点限速/风控要冷却：30s、60s、90s（共 3 分钟）通常比“立刻重试”有用得多
          const waitSec: number = 30 * (attempt + 1);
          logWarn(`分片 403，等 ${waitSec}s 后重试（第 ${attempt + 1}/${MAX_RETRY} 次）`);
          await HlsDownloader.sleep(waitSec * 1000);
          continue;
        }
        // 连接层失败（超时 / 连不上）且浏览器页还在：CDN 按指纹把原生连接挂住了，原生重试多少次都没用，
        // 立刻改走 WebView（和 403 一样跳出循环走下面的兜底），别浪费 3 次重试。
        if (HttpClient.isConnectionError(lastError) && WebViewFetcher.hasWebController()) {
          break;
        }
        logWarn(`分片下载失败（第 ${attempt + 1} 次）: ${seg.uri} - ${(e as Error).message}`);
        await HlsDownloader.sleep(1000 * (attempt + 1));
      }
    }
    // 原生失败且是 403 或连接层失败：改走 WebView 拉（浏览器 TLS 指纹 + Cookie，CDN 认浏览器才放行）
    // r229：先试 WebView“下载”（不走 CORS，.ts 能过），再试 WebView fetch（CORS 会拦 .ts）
    if (lastError && (HlsDownloader.is403(lastError) || HttpClient.isConnectionError(lastError)) &&
      WebViewFetcher.hasWebController()) {
      try {
        logWarn(`分片原生拉取失败（${lastError.message}），改走 WebView 下载: ${seg.uri}`);
        const buf: ArrayBuffer = await this.fetchSegmentViaWebViewDownload(task, seg, onBytes);
        this.webViewPreferredTasks.add(task.id);
        return buf;
      } catch (e) {
        lastError = e as Error;
        logWarn(`分片 WebView 下载也失败，改试 CDP: ${seg.uri} - ${lastError.message}`);
      }
      // r239：CDP（页面 fetch 是子资源请求，getResponseBody 在网络层读正文，CORS 拦不住）。
      if (CdpFetcher.isAvailable()) {
        try {
          logWarn(`分片改走 CDP: ${seg.uri}`);
          const buf: ArrayBuffer = await this.fetchSegmentViaCdp(task, seg, headers, onBytes);
          this.webViewPreferredTasks.add(task.id);
          return buf;
        } catch (e) {
          lastError = e as Error;
          logWarn(`分片 CDP 也失败，改试 WebView fetch: ${seg.uri} - ${lastError.message}`);
        }
      }
      try {
        logWarn(`分片改走 WebView fetch: ${seg.uri}`);
        const buf: ArrayBuffer = await this.fetchSegmentViaWebView(task, seg, headers, onBytes);
        this.webViewPreferredTasks.add(task.id);
        return buf;
      } catch (e) {
        lastError = e as Error;
        logWarn(`分片 WebView 兜底也失败: ${seg.uri} - ${lastError.message}`);
      }
    }
    if (lastError) {
      throw lastError;
    }
    throw new Error(`分片下载失败: ${seg.uri}`);
  }

  /** AES-128/AES-256-CBC 解密单个分片（密钥长度定算法：16 字节 = AES-128，32 字节 = AES-256） */
  /** r189 M-31：SAMPLE-AES 分流：分片以 0x47 开头就是 TS（188 字节包），否则按 fMP4 解。
   * TS 分片一定以同步字节 0x47 开头；fMP4 媒体分片以 moof 盒子开头（尺寸首字节为 0x00），不会是 0x47。 */
  private async decryptSampleAes(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    if (data.byteLength > 0 && data[0] === 0x47) {
      return this.decryptSampleAesTsSegment(data, seg, task);
    }
    return this.decryptSampleAesSegment(data, seg, task);
  }

  /** r189 M-31：TS 的 SAMPLE-AES 解密：解析 188 字节 TS 包，找出各 PID 的 PES 包，
   * 每包的加密载荷（PES 头之后的 elementary stream 数据，跨多个 TS 包拼成一段）用 AES-128-CTR 解密。
   * IV = 分片 IV + PES 包序号（每 PID 各自从 0 计数）；PES 头、PAT/PMT、adaptation field 都不加密、不动。
   * 假设：IV 按 PES 包递增（每 PID 一条计数器），与 fMP4 的“每样本递增”对应；若某条流音画只有一路花，
   * 说明那路的 IV 语义不同（可能是按 access unit 递增），再按日志调整。 */
  private async decryptSampleAesTsSegment(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    const headers: Record<string, string> = this.headersFor(task, seg.keyUri);
    let key: Uint8Array | undefined = this.keyCache.get(seg.keyUri);
    if (!key) {
      const keyBuffer: ArrayBuffer = await this.fetchKeyBuffer(seg.keyUri, headers, task);
      key = new Uint8Array(keyBuffer);
      // SAMPLE-AES 固定 AES-128，密钥必须是 16 字节
      if (key.byteLength !== 16) {
        throw new Error(`SAMPLE-AES 密钥长度异常: ${key.byteLength} 字节，应为 16 字节`);
      }
      this.keyCache.set(seg.keyUri, key);
    }
    const ivHex: string = seg.keyIv.length > 0 ? seg.keyIv : '00000000000000000000000000000000';
    const baseIv: Uint8Array = HlsDownloader.hexToBytes(ivHex);
    const pesPackets: TsPesPacket[] = HlsDownloader.parseTsPesPackets(data);
    if (pesPackets.length === 0) {
      throw new Error('SAMPLE-AES TS 分片里找不到 PES 包，无法按样本解密');
    }
    const out: Uint8Array = new Uint8Array(data);
    for (const pes of pesPackets) {
      let totalLen: number = 0;
      for (const s of pes.spans) {
        totalLen += s.len;
      }
      if (totalLen === 0) {
        continue;
      }
      const encBuf: Uint8Array = new Uint8Array(totalLen);
      let p: number = 0;
      for (const s of pes.spans) {
        encBuf.set(data.subarray(s.off, s.off + s.len), p);
        p += s.len;
      }
      const iv: Uint8Array = HlsDownloader.addIvCounter(baseIv, pes.index);
      const dec: Uint8Array = await this.decryptCtr(key, iv, encBuf);
      let q: number = 0;
      for (const s of pes.spans) {
        out.set(dec.subarray(q, q + s.len), s.off);
        q += s.len;
      }
    }
    return out;
  }

  /** r190 M-31：把字节数组前 n 字节转成十六进制串（诊断用，同步失败时打进日志看分片到底是什么） */
  private static hexHead(data: Uint8Array, n: number): string {
    const count: number = Math.min(n, data.byteLength);
    let s: string = '';
    for (let i: number = 0; i < count; i++) {
      const h: string = data[i].toString(16).padStart(2, '0');
      s += h;
    }
    return s;
  }

  /** r189 M-31：解析 TS 分片，找出各 PID 的 PES 包及其加密载荷 spans。
   * r190：包长自适应——先试 188 / 192 / 204，取前 5 个包都对上同步字节的那个；都对不上就报错并带前 32 字节
   * 十六进制（Mux 流在手机上 188 对不上，可能是别的包长，也可能是数据本身被转码损坏，看日志里的 hex 才能定）。
   * 188 字节一包，同步字节必须是 0x47；adaptation field 跳过；PUSI=1 且载荷以 00 00 01 + 音视频
   * stream_id 开头的是新 PES 包（PES 头 9 + header_data_length 字节明文，之后才是加密载荷）；
   * PUSI=0 的包是当前 PES 包的延续，整段载荷都算加密部分。PAT/PMT 不含 PES 起始码，不会被追踪。 */
  private static parseTsPesPackets(data: Uint8Array): TsPesPacket[] {
    const pesPackets: TsPesPacket[] = [];
    const openPes: Map<number, TsPesPacket> = new Map<number, TsPesPacket>();
    const pesIndexByPid: Map<number, number> = new Map<number, number>();
    // r190：包长自适应（标准 TS 是 188；192 是 M2TS，204 是带 FEC 的）
    let TS_LEN: number = 188;
    let detected: boolean = false;
    const candidates: number[] = [188, 192, 204];
    for (const cand of candidates) {
      let ok: boolean = true;
      for (let k: number = 0; k < 5; k++) {
        const pos: number = k * cand;
        if (pos >= data.byteLength || data[pos] !== 0x47) {
          ok = false;
          break;
        }
      }
      if (ok) {
        TS_LEN = cand;
        detected = true;
        break;
      }
    }
    if (!detected) {
      throw new Error(`TS 分片同步字节错误：188/192/204 三种包长前 5 个包都对不上 0x47，分片不是标准 TS。头 32 字节 hex=${HlsDownloader.hexHead(data, 32)}，长度=${data.byteLength}`);
    }
    if (TS_LEN !== 188) {
      logInfo(`TS 分片包长非常规：${TS_LEN} 字节（标准 188），按 ${TS_LEN} 解析`);
    }
    let off: number = 0;
    while (off + TS_LEN <= data.byteLength) {
      if (data[off] !== 0x47) {
        throw new Error(`TS 分片同步字节错误（偏移 ${off} 处不是 0x47），包长 ${TS_LEN}。头 32 字节 hex=${HlsDownloader.hexHead(data, 32)}`);
      }
      const pusi: number = (data[off + 1] >> 6) & 1;
      const pid: number = ((data[off + 1] & 0x1f) << 8) | data[off + 2];
      const afc: number = (data[off + 3] >> 4) & 3;
      let payloadStart: number = off + 4;
      if (afc === 2 || afc === 3) {
        // 有 adaptation field：首字节是 adaptation_field_length
        const afl: number = data[payloadStart];
        payloadStart += 1 + afl;
      }
      if (afc === 1 || afc === 3) {
        const payloadLen: number = off + TS_LEN - payloadStart;
        if (payloadLen > 0) {
          if (pusi === 1) {
            // 新 PES 包开始：上一个同 PID 的包收尾
            const prev: TsPesPacket | undefined = openPes.get(pid);
            if (prev) {
              pesPackets.push(prev);
              openPes.delete(pid);
            }
            // PES 起始码 00 00 01 + 音视频 stream_id 才算 PES 包
            if (payloadLen >= 9 && data[payloadStart] === 0 && data[payloadStart + 1] === 0 && data[payloadStart + 2] === 1) {
              const streamId: number = data[payloadStart + 3];
              const isPes: boolean = (streamId >= 0xc0 && streamId <= 0xdf) || (streamId >= 0xe0 && streamId <= 0xef) || streamId === 0xbd;
              if (isPes) {
                const headerDataLen: number = data[payloadStart + 8];
                const encStart: number = payloadStart + 9 + headerDataLen;
                const encLen: number = off + TS_LEN - encStart;
                const idx: number = pesIndexByPid.get(pid) ?? 0;
                pesIndexByPid.set(pid, idx + 1);
                const pes: TsPesPacket = { pid: pid, spans: [], index: idx };
                if (encLen > 0) {
                  pes.spans.push({ off: encStart, len: encLen });
                }
                openPes.set(pid, pes);
              }
            }
          } else {
            // 延续包：属于当前同 PID 的 PES 包，整段载荷都是加密数据
            const cur: TsPesPacket | undefined = openPes.get(pid);
            if (cur) {
              cur.spans.push({ off: payloadStart, len: payloadLen });
            }
          }
        }
      }
      off += TS_LEN;
    }
    // 收尾：把还在组装的 PES 包都收进来
    openPes.forEach((pes: TsPesPacket) => {
      pesPackets.push(pes);
    });
    return pesPackets;
  }

  /** r188 M-31：SAMPLE-AES 解密：fMP4 分片按样本 AES-128-CTR 解密，返回解密后的新缓冲。
   * 样本定位来自 moof/trun（senc 有则按子样本，未指定 IV 时用分片序号）；
   * 每样本 IV = 分片 IV + 样本序号（128 位大端加法）；senc 的 IV 优先。 */
  private async decryptSampleAesSegment(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    const headers: Record<string, string> = this.headersFor(task, seg.keyUri);
    let key: Uint8Array | undefined = this.keyCache.get(seg.keyUri);
    if (!key) {
      const keyBuffer: ArrayBuffer = await this.fetchKeyBuffer(seg.keyUri, headers, task);
      key = new Uint8Array(keyBuffer);
      // SAMPLE-AES 固定 AES-128，密钥必须是 16 字节
      if (key.byteLength !== 16) {
        throw new Error(`SAMPLE-AES 密钥长度异常: ${key.byteLength} 字节，应为 16 字节`);
      }
      this.keyCache.set(seg.keyUri, key);
    }
    const ivHex: string = seg.keyIv.length > 0 ? seg.keyIv : '00000000000000000000000000000000';
    const baseIv: Uint8Array = HlsDownloader.hexToBytes(ivHex);
    const samples: Fmp4Sample[] = HlsDownloader.parseSampleAesSamples(data, baseIv);
    if (samples.length === 0) {
      throw new Error('SAMPLE-AES 分片不是 fMP4（找不到 moof/样本），无法按样本解密');
    }
    const out: Uint8Array = new Uint8Array(data);
    for (const s of samples) {
      if (s.start < 0 || s.length < 0 || s.start + s.length > data.byteLength) {
        throw new Error(`SAMPLE-AES 样本越界: start=${s.start} len=${s.length} 分片=${data.byteLength}`);
      }
      if (s.subsamples.length > 0) {
        // 子样本加密：只解密 encrypted 段；把各段拼成一段 CTR 流（clear 字节不消耗密钥流），解密后再写回原位
        let totalEnc: number = 0;
        for (const sub of s.subsamples) {
          totalEnc += sub.encrypted;
        }
        if (totalEnc === 0) {
          continue;
        }
        const encBuf: Uint8Array = new Uint8Array(totalEnc);
        let p: number = 0;
        let cursor: number = s.start;
        for (const sub of s.subsamples) {
          encBuf.set(data.subarray(cursor + sub.clear, cursor + sub.clear + sub.encrypted), p);
          p += sub.encrypted;
          cursor += sub.clear + sub.encrypted;
        }
        const dec: Uint8Array = await this.decryptCtr(key, s.iv, encBuf);
        let q: number = 0;
        cursor = s.start;
        for (const sub of s.subsamples) {
          out.set(dec.subarray(q, q + sub.encrypted), cursor + sub.clear);
          q += sub.encrypted;
          cursor += sub.clear + sub.encrypted;
        }
      } else {
        const plain: Uint8Array = await this.decryptCtr(key, s.iv, data.subarray(s.start, s.start + s.length));
        out.set(plain, s.start);
      }
    }
    return out;
  }

  /** r188 M-31：AES-128-CTR 解密（SAMPLE-AES 用，无填充；CTR 解密 = 加密，都是与密钥流异或） */
  private async decryptCtr(key: Uint8Array, iv: Uint8Array, data: Uint8Array): Promise<Uint8Array> {
    const keyGen = cryptoFramework.createSymKeyGenerator('AES128');
    const symKey = await keyGen.convertKey({ data: key } as cryptoFramework.DataBlob);
    const cipher = cryptoFramework.createCipher('AES128|CTR|NoPadding');
    const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
    const out = await cipher.doFinal({ data } as cryptoFramework.DataBlob);
    return new Uint8Array(out.data);
  }

  /** r188 M-31：大端读 u32（不用 DataView，避免引入未验证过的 API） */
  private static u32be(data: Uint8Array, off: number): number {
    return (((data[off] << 24) | (data[off + 1] << 16) | (data[off + 2] << 8) | data[off + 3]) >>> 0);
  }

  /** r188 M-31：大端读 u16 */
  private static u16be(data: Uint8Array, off: number): number {
    return ((data[off] << 8) | data[off + 1]);
  }

  /** r188 M-31：大端读有符号 i32（trun 的 data-offset 是有符号的） */
  private static i32be(data: Uint8Array, off: number): number {
    return ((data[off] << 24) | (data[off + 1] << 16) | (data[off + 2] << 8) | data[off + 3]);
  }

  /** r188 M-31：128 位大端 IV + 小整数（样本序号），返回新 IV */
  private static addIvCounter(base: Uint8Array, add: number): Uint8Array {
    const out: Uint8Array = new Uint8Array(base);
    let remaining: number = add;
    let i: number = 15;
    while (i >= 0 && remaining > 0) {
      const sum: number = out[i] + (remaining % 256);
      out[i] = sum % 256;
      remaining = Math.floor(remaining / 256) + Math.floor(sum / 256);
      i--;
    }
    return out;
  }

  /** r188 M-31：遍历 [start, end) 里的 fMP4 盒子（size + type），返回盒子表 */
  private static readBoxes(data: Uint8Array, start: number, end: number): Fmp4Box[] {
    const boxes: Fmp4Box[] = [];
    let off: number = start;
    while (off + 8 <= end) {
      let size: number = HlsDownloader.u32be(data, off);
      const type: string = String.fromCharCode(data[off + 4], data[off + 5], data[off + 6], data[off + 7]);
      let header: number = 8;
      if (size === 1) {
        // 64 位 largesize：高 32 位必须为 0（分片不会超过 4GB）
        if (off + 16 > end) {
          break;
        }
        const high: number = HlsDownloader.u32be(data, off + 8);
        if (high !== 0) {
          throw new Error(`fMP4 盒子过大: ${type}`);
        }
        size = HlsDownloader.u32be(data, off + 12);
        header = 16;
      } else if (size === 0) {
        size = end - off;
      }
      if (size < header || off + size > end) {
        break;
      }
      boxes.push({ type: type, start: off, contentStart: off + header, end: off + size });
      off += size;
    }
    return boxes;
  }

  /** r188 M-31：解析 fMP4 分片的 moof，定位每个媒体样本（起始偏移、长度、IV、子样本分段）。
   * 样本数据起点：tfhd 显式 base-data-offset > default-base-is-moof（= moof 开头）> moof 结尾
   * （mdat 紧跟 moof 的常见布局）；trun 有 data-offset 时相对 base，无则接着上一个 trun。
   * IV：senc 有则用 senc 的，否则分片 IV + 样本序号（本 traf 内序号）。 */
  private static parseSampleAesSamples(data: Uint8Array, baseIv: Uint8Array): Fmp4Sample[] {
    const samples: Fmp4Sample[] = [];
    const top: Fmp4Box[] = HlsDownloader.readBoxes(data, 0, data.byteLength);
    for (const box of top) {
      if (box.type !== 'moof') {
        continue;
      }
      const moofStart: number = box.start;
      const moofEnd: number = box.end;
      const moofChildren: Fmp4Box[] = HlsDownloader.readBoxes(data, box.contentStart, box.end);
      for (const traf of moofChildren) {
        if (traf.type !== 'traf') {
          continue;
        }
        const trafChildren: Fmp4Box[] = HlsDownloader.readBoxes(data, traf.contentStart, traf.end);
        let hasBaseDataOffset: boolean = false;
        let baseDataOffset: number = 0;
        let defaultBaseIsMoof: boolean = false;
        let defaultSampleSize: number = 0;
        const truns: Fmp4Trun[] = [];
        let sencEntries: Fmp4SencEntry[] = [];
        for (const child of trafChildren) {
          if (child.type === 'tfhd') {
            const vflags: number = HlsDownloader.u32be(data, child.contentStart);
            const flags: number = vflags & 0xffffff;
            let p: number = child.contentStart + 8; // version/flags + track_ID
            if ((flags & 0x000001) !== 0) {
              const high: number = HlsDownloader.u32be(data, p);
              const low: number = HlsDownloader.u32be(data, p + 4);
              if (high !== 0) {
                throw new Error('fMP4 base-data-offset 超出范围');
              }
              hasBaseDataOffset = true;
              baseDataOffset = low;
              p += 8;
            }
            if ((flags & 0x000002) !== 0) {
              p += 4; // sample-description-index
            }
            if ((flags & 0x000008) !== 0) {
              p += 4; // default-sample-duration
            }
            if ((flags & 0x000010) !== 0) {
              defaultSampleSize = HlsDownloader.u32be(data, p);
              p += 4;
            }
            if ((flags & 0x000020) !== 0) {
              p += 4; // default-sample-flags
            }
            defaultBaseIsMoof = (flags & 0x020000) !== 0;
          } else if (child.type === 'trun') {
            const vflags: number = HlsDownloader.u32be(data, child.contentStart);
            const flags: number = vflags & 0xffffff;
            const count: number = HlsDownloader.u32be(data, child.contentStart + 4);
            let p: number = child.contentStart + 8;
            let hasDataOffset: boolean = false;
            let dataOffset: number = 0;
            if ((flags & 0x000001) !== 0) {
              hasDataOffset = true;
              dataOffset = HlsDownloader.i32be(data, p);
              p += 4;
            }
            if ((flags & 0x000004) !== 0) {
              p += 4; // first-sample-flags
            }
            const sizes: number[] = [];
            for (let i: number = 0; i < count; i++) {
              if ((flags & 0x000100) !== 0) {
                p += 4; // sample-duration
              }
              let sz: number = defaultSampleSize;
              if ((flags & 0x000200) !== 0) {
                sz = HlsDownloader.u32be(data, p);
                p += 4;
              }
              if ((flags & 0x000400) !== 0) {
                p += 4; // sample-flags
              }
              if ((flags & 0x000800) !== 0) {
                p += 4; // sample-composition-time-offset
              }
              sizes.push(sz);
            }
            truns.push({ hasDataOffset: hasDataOffset, dataOffset: dataOffset, sizes: sizes });
          } else if (child.type === 'senc') {
            const vflags: number = HlsDownloader.u32be(data, child.contentStart);
            const flags: number = vflags & 0xffffff;
            const count: number = HlsDownloader.u32be(data, child.contentStart + 4);
            let p: number = child.contentStart + 8;
            const entries: Fmp4SencEntry[] = [];
            const hasSub: boolean = (flags & 0x000002) !== 0;
            for (let i: number = 0; i < count; i++) {
              const iv: Uint8Array = new Uint8Array(16);
              for (let b: number = 0; b < 16; b++) {
                iv[b] = data[p + b];
              }
              p += 16;
              const subs: Fmp4Subsample[] = [];
              if (hasSub) {
                const subCount: number = HlsDownloader.u16be(data, p);
                p += 2;
                for (let s: number = 0; s < subCount; s++) {
                  const clear: number = HlsDownloader.u16be(data, p);
                  const encrypted: number = HlsDownloader.u32be(data, p + 2);
                  p += 6;
                  subs.push({ clear: clear, encrypted: encrypted });
                }
              }
              entries.push({ iv: iv, subsamples: subs });
            }
            sencEntries = entries;
          }
        }
        // senc 样本数与 trun 样本总数对不上时 senc 不可信，直接丢弃（回落到分片 IV 递增 + 整样本加密）
        let totalSamples: number = 0;
        for (const t of truns) {
          totalSamples += t.sizes.length;
        }
        if (sencEntries.length > 0 && sencEntries.length !== totalSamples) {
          logWarn(`SAMPLE-AES：senc 样本数 ${sencEntries.length} 与 trun 总数 ${totalSamples} 不符，忽略 senc`);
          sencEntries = [];
        }
        const base: number = hasBaseDataOffset ? baseDataOffset : (defaultBaseIsMoof ? moofStart : moofEnd);
        let cursor: number = base;
        let sampleIndex: number = 0;
        for (const trun of truns) {
          const dataStart: number = trun.hasDataOffset ? base + trun.dataOffset : cursor;
          let off: number = dataStart;
          for (let i: number = 0; i < trun.sizes.length; i++) {
            const len: number = trun.sizes[i];
            const senc: Fmp4SencEntry | undefined = sampleIndex < sencEntries.length ? sencEntries[sampleIndex] : undefined;
            const iv: Uint8Array = senc ? senc.iv : HlsDownloader.addIvCounter(baseIv, sampleIndex);
            const subs: Fmp4Subsample[] = senc ? senc.subsamples : [];
            samples.push({ start: off, length: len, iv: iv, subsamples: subs });
            off += len;
            sampleIndex++;
          }
          cursor = off;
        }
      }
    }
    return samples;
  }

  /** 整分片 AES-CBC 解密（AES-128 / AES-256，密钥长度决定算法） */
  private async decryptSegment(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    const headers: Record<string, string> = this.headersFor(task, seg.keyUri);
    let key: Uint8Array | undefined = this.keyCache.get(seg.keyUri);
    if (!key) {
      const keyBuffer: ArrayBuffer = await this.fetchKeyBuffer(seg.keyUri, headers, task);
      key = new Uint8Array(keyBuffer);
      // r186 M-31：AES-256 密钥 32 字节，AES-128 密钥 16 字节，其他长度都非法
      if (key.byteLength !== 16 && key.byteLength !== 32) {
        throw new Error(`密钥长度异常: ${key.byteLength} 字节，应为 16（AES-128）或 32（AES-256）字节`);
      }
      this.keyCache.set(seg.keyUri, key);
    }
    const ivHex: string = seg.keyIv.length > 0 ? seg.keyIv : '00000000000000000000000000000000';
    const iv: Uint8Array = HlsDownloader.hexToBytes(ivHex);
    // r186 M-31：密钥 32 字节走 AES-256，16 字节走 AES-128
    const alg: string = key.byteLength === 32 ? 'AES256' : 'AES128';
    const keyGen = cryptoFramework.createSymKeyGenerator(alg);
    const symKey = await keyGen.convertKey({ data: key } as cryptoFramework.DataBlob);
    const cipher = cryptoFramework.createCipher(`${alg}|CBC|PKCS7`);
    const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
    const out = await cipher.doFinal({ data } as cryptoFramework.DataBlob);
    return new Uint8Array(out.data);
  }

  /** 十六进制字符串转字节数组 */
  private static hexToBytes(hex: string): Uint8Array {
    const clean: string = hex.replace(/^0x/, '');
    const len: number = Math.floor(clean.length / 2);
    const out: Uint8Array = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      out[i] = parseInt(clean.substring(i * 2, i * 2 + 2), 16);
    }
    return out;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }
}
