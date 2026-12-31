/**
 * 分享候选下载派发（r751pre 自 HomeTab 抽出，HomeTab 与 BrowserLite
 * 共用一份建任务口径）。
 *
 * 解析结果弹窗点「下载 / 全部下载」后，候选在这里建成普通下载任务
 * （与 URL 链接同一条路：DownloadEngine.addTask + startTask），带候选
 * 的建议文件名、平台 Referer / Cookie / 额外头与 YouTube 分离流音频
 * 地址。派发分三层：
 * - dispatchAllShareCandidates：同步派发（弹窗立即关窗），返回每个
 *   候选是否已派发的标记数组；后台汇总 toast 按 added / skipped /
 *   failed 三态计数，失败个数也带出（不再只报成功数）。
 * - runAllShareCandidates：一批候选并发建任务。
 * - downloadShareCandidate：单个候选建任务，返回三态
 *   'added' | 'skipped' | 'failed'。
 *
 * 去重口径（r1023 改定，推翻 r334）：已完成同名历史不再挡新建——
 * 同名文件更新版本后重新下载须能下，不必先清历史；同名落盘由引擎
 * uniquePathFor 自动加 " (n)" 序号。同址进行中/排队/暂停任务仍由
 * 引擎入队去重返回既有任务，防双击/同批重复建。
 *
 * 抖音背景音乐 / 纯音频候选直接跳过（不建任务）：解析侧偶尔把 BGM
 * 混进候选，下载它只会多一个没用的音频文件；跳过计入 skipped，
 * 汇总 toast 里以「已跳过」带出，日志单独一行可查。
 *
 * 实况照片（liveVideoUrl 非空）：图片建任务后把同名 .mp4 一并派发，
 * 视频派发独立兜底，失败只记日志，返回值与计数始终只认图片候选。
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import { DownloadEngine } from './DownloadEngine';
import { ShareParser, ShareCandidate, ShareParseResult } from './ShareParser';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { sanitizeFileName, hostnameOf } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { ServerParseFallback } from './ServerParseFallback';

/** 文件名拆 [主名, 扩展名]（扩展名带点并转小写；无扩展名时第二项为空） */
function spNameStemExt(name: string): string[] {
  const dot: number = name.lastIndexOf('.');
  if (dot > 0) {
    return [name.substring(0, dot), name.substring(dot).toLowerCase()];
  }
  return [name, ''];
}

/**
 * 派发上下文（r1023 起不再带去重快照：已完成同名历史不挡新建，
 * 见文件头；保留类型与创建入口，调用方口径不变）。
 */
export interface ShareDownloadSnapshot {
  result: ShareParseResult;
}

export class ShareCandidateDispatcher {
  /**
   * 「全部下载」的默认派发下标。默认全量；推特分组结果（platform
   * 为「推特」且有候选带组标记）只取默认集合——每个视频组取 twTop
   * 最高档（组内无 twTop 时取组首兜底，组装序即降序）、未分组视频
   * （twGroup < 0）与图片全部。选档落 pick / n / skipped-variants
   * 三行日志，能看出下了哪几档、跳过了几个低档位。
   */
  static shareDownloadAllIndices(r: ShareParseResult): number[] {
    const all: number[] = [];
    for (let i: number = 0; i < r.candidates.length; i++) {
      all.push(i);
    }
    let grouped: boolean = false;
    if (r.platform === '推特' || r.platform === 'YouTube') {
      for (const c of r.candidates) {
        if (c.twGroup >= 0) {
          grouped = true;
          break;
        }
      }
    }
    if (!grouped) {
      return all;
    }
    const groupsWithTop: Set<number> = new Set<number>();
    let videoTotal: number = 0;
    for (const c of r.candidates) {
      if (c.kind === 'video') {
        videoTotal++;
        if (c.twGroup >= 0 && c.twTop) {
          groupsWithTop.add(c.twGroup);
        }
      }
    }
    const picked: number[] = [];
    const groupPicked: Set<number> = new Set<number>();
    let pickedVideo: number = 0;
    for (let i: number = 0; i < r.candidates.length; i++) {
      const c: ShareCandidate = r.candidates[i];
      if (c.kind !== 'video') {
        picked.push(i);
        continue;
      }
      if (c.twGroup < 0) {
        picked.push(i);
        pickedVideo++;
      } else if (c.twTop) {
        picked.push(i);
        pickedVideo++;
        groupPicked.add(c.twGroup);
      } else if (!groupsWithTop.has(c.twGroup) && !groupPicked.has(c.twGroup)) {
        picked.push(i);
        pickedVideo++;
        groupPicked.add(c.twGroup);
      }
    }
    for (const i of picked) {
      const c: ShareCandidate = r.candidates[i];
      logInfo(`ShareParse tw download-all pick label=${c.label} file=${c.fileName}`);
    }
    logInfo(`ShareParse tw download-all n=${picked.length}`);
    const skippedVariants: number = videoTotal - pickedVideo;
    if (skippedVariants > 0) {
      logInfo(`ShareParse tw download-all skipped-variants=${skippedVariants}`);
    }
    return picked;
  }

  /** 建派发上下文（r1023：不再扫任务表查重，见文件头） */
  static async createShareDownloadSnapshot(r: ShareParseResult,
    ctx: common.UIAbilityContext): Promise<ShareDownloadSnapshot> {
    void ctx;
    return { result: r };
  }

  /**
   * 同步派发一批候选：只发起、不等待（弹窗据返回的标记数组立即
   * 关窗），建任务在后台并发跑，全部落定后按三态计数汇总 toast。
   * selectedIndices 给定时按用户勾选派发（弹窗多选），未给时用
   * shareDownloadAllIndices 的默认集合。下标集合为空时返回空数组、
   * 不派发也不弹 toast。
   */
  static dispatchAllShareCandidates(r: ShareParseResult,
    ctx: common.UIAbilityContext, selectedIndices?: number[]): boolean[] {
    const flags: boolean[] = [];
    const indices: number[] = selectedIndices !== undefined
      ? selectedIndices.slice()
      : ShareCandidateDispatcher.shareDownloadAllIndices(r);
    if (indices.length === 0) {
      return flags;
    }
    for (let i: number = 0; i < r.candidates.length; i++) {
      flags.push(false);
    }
    for (const i of indices) {
      flags[i] = true;
    }
    ShareCandidateDispatcher.runAllShareCandidates(r, indices, ctx)
      .then((sts: string[]) => {
        let okCount: number = 0;
        let skipCount: number = 0;
        let failCount: number = 0;
        for (let i: number = 0; i < sts.length; i++) {
          if (sts[i] === 'added') {
            okCount++;
          } else if (sts[i] === 'skipped') {
            skipCount++;
          } else if (sts[i] === 'failed') {
            failCount++;
          }
        }
        if (skipCount > 0) {
          logInfo(`ShareParse 已跳过 n=${skipCount} total=${indices.length}`);
        }
        if (failCount > 0) {
          if (okCount > 0 && skipCount > 0) {
            promptAction.showToast({
              message: `已添加 ${okCount} 个下载，${skipCount} 个已跳过，${failCount} 个失败`
            });
          } else if (okCount > 0) {
            promptAction.showToast({
              message: `已添加 ${okCount} 个下载，${failCount} 个失败`
            });
          } else if (skipCount > 0) {
            promptAction.showToast({
              message: `${skipCount} 个已跳过，${failCount} 个失败`
            });
          } else {
            promptAction.showToast({ message: `${failCount} 个下载添加失败` });
          }
        } else if (okCount > 0 && skipCount > 0) {
          promptAction.showToast({
            message: `已添加 ${okCount} 个下载，${skipCount} 个已跳过`
          });
        } else if (okCount > 0) {
          promptAction.showToast({ message: `已添加 ${okCount} 个下载` });
        } else if (skipCount > 0) {
          promptAction.showToast({ message: '全部已跳过' });
        }
      }).catch(() => {
        // runAllShareCandidates 内部已兜底成败，不会走到这里
      });
    return flags;
  }

  /**
   * 一批候选并发建任务：每个候选 quiet 派发，
   * 返回与 indices 同序的三态结果。上下文初始化本身抛错时整批记
   * failed（不逐项弹 toast，汇总在 dispatch 层）。
   */
  static async runAllShareCandidates(r: ShareParseResult, indices: number[],
    ctx: common.UIAbilityContext): Promise<string[]> {
    const jobs: Promise<string>[] = [];
    if (indices.length === 0) {
      return [];
    }
    let snapshot: ShareDownloadSnapshot;
    try {
      snapshot = await ShareCandidateDispatcher.createShareDownloadSnapshot(r, ctx);
    } catch (e) {
      logWarn(`批量下载初始化失败: ${(e as Error).message}`);
      const failed: string[] = [];
      for (let i: number = 0; i < indices.length; i++) {
        failed.push('failed');
      }
      return failed;
    }
    for (const i of indices) {
      jobs.push(ShareCandidateDispatcher
        .downloadShareCandidate(r, i, true, snapshot, ctx)
        .catch((): string => 'failed'));
    }
    return await Promise.all(jobs);
  }

  /**
   * 把一个候选建成普通下载任务并立即开始（startTask 不等待，返回
   * 的是建任务结果而非下载结果）。quiet=true 时不逐项弹成功 / 跳过
   * toast（全部下载汇总弹），失败 toast 不受 quiet 影响。
   */
  static async downloadShareCandidate(r: ShareParseResult, index: number,
    quiet: boolean, snapshot: ShareDownloadSnapshot,
    ctx: common.UIAbilityContext): Promise<string> {
    if (index < 0 || index >= r.candidates.length) {
      return 'failed';
    }
    void snapshot;
    const c: ShareCandidate = r.candidates[index];
    // r759：录制选档候选不走直链下载（派发层拦截开录），误入直接跳过防建空任务
    if (c.recordQuality > 0) {
      logWarn(`分享候选录制档误入直链派发，已跳过 label=${c.label}`);
      return 'skipped';
    }
    // 抖音背景音乐 / 纯音频候选直接跳过，不建任务（口径见文件头）
    if (c.platform === '抖音' &&
      (c.kind === 'audio' || ShareParser.isDouyinAudioUrl(c.url))) {
      logInfo(`分享候选跳过抖音背景音乐 kind=${c.kind} file=${c.fileName}`);
      return 'skipped';
    }
    logInfo(`分享候选建任务 kind=${c.kind} file=${c.fileName}`);
    // r925：抖音观测——候选形态只记 host/链形态/头类别，不打完整 URL
    if (r.traceId.length > 0) {
      const form: string = c.url.indexOf('aweme/v1/playwm/') >= 0 ? 'playwm' :
        (c.url.indexOf('aweme/v1/play/') >= 0 ? 'play' : 'cdn');
      logInfo(`[r925] douyin trace=${r.traceId} stage=enqueue idx=${index} kind=${c.kind} ` +
        `host=${hostnameOf(c.url)} form=${form} live=${c.liveVideoUrl.length > 0 ? 1 : 0} ` +
        `headers=${c.headers.indexOf('Windows') >= 0 ? 'desktop-ua' : (c.headers.length > 0 ? 'custom' : 'none')} ` +
        `refererHost=${hostnameOf(c.referer)} size=${c.sizeBytes}${c.sizeEstimated ? '~' : ''}`);
    }
    let outcome: string = 'failed';
    let failMsg: string = '';
    try {
      // r753：透传解析已知大小（扣掉分离音频轨）——googlevideo 探测被
      // 403 时引擎靠它切 Range 分段，不再整段 GET 撞 403。
      // r787：估算大小不冒充任务总大小透传（推特/YouTube 码率估算
      // 等，GPT 审 P1：估算不得决定 Range 切段边界）；弹窗实测写回/
      // 解析精确 contentLength 正常透传，引擎探测失败时兜底总大小。
      // googlevideo 无 clen/精确值时引擎改 Range 探测取真实总长。
      const knownSize: number = !c.sizeEstimated
        ? Math.max(0, c.sizeBytes - c.audioSizeBytes) : 0;
      // r1041：HLS 估算大小透传标约（引擎仅 HLS 写入 totalSize，
      // 不进直链切段）；通用站 HLS 标记透传走香港机分片中转
      const estimatedSize: number = c.sizeEstimated
        ? Math.max(0, c.sizeBytes - c.audioSizeBytes) : 0;
      // r958：下载中转（设置开启+200MB 内才走，默认直连）
      const relayUrl: string = c.liveStream ? '' :
        ServerParseFallback.relayUrlFor(c.url, c.sizeBytes, c.referer);
      if (relayUrl.length > 0) {
        logInfo(`[r958] relay download file=${c.fileName} size=${c.sizeBytes}`);
      }
      // r1044 云端合并优先：分离流 mp4 走 Ready /merge（服务器下
      // 两轨合并好传手机）；失败由引擎自动切本地合并回落。
      const mergeUrl: string = (!c.liveStream && c.kind === 'video' &&
        c.fileName.toLowerCase().endsWith('.mp4')) ?
        ServerParseFallback.cloudMergeUrl(c.url, c.audioUrl, c.referer,
          c.sizeBytes) : '';
      if (mergeUrl.length > 0) {
        logInfo(`[r1044] 云端合并优先 file=${c.fileName} size=${c.sizeBytes}`);
      }
      // r1046：cobalt 备胎隧道候选（Ready /cobalt/ 代理）须带令牌头；
      // r1050：红果单集候选（Ready /hongguo-ep 解密缓存）同口径
      const cobaltTunnel: boolean =
        c.url.startsWith('https://38-225-101-59.sslip.io/cobalt/') ||
        c.url.startsWith('https://38-225-101-59.sslip.io/hongguo-ep?');
      if (cobaltTunnel) {
        logInfo(`[r1046] cobalt备胎隧道 file=${c.fileName}`);
      }
      const task: DownloadTaskInfo = await DownloadEngine.getInstance().addTask(
        mergeUrl.length > 0 ? mergeUrl :
          (relayUrl.length > 0 ? relayUrl : c.url), c.fileName,
        c.referer, c.cookies,
        (mergeUrl.length > 0 || relayUrl.length > 0 || cobaltTunnel) ?
          ServerParseFallback.relayHeaders(c.headers) :
          (c.headers.length > 0 ? c.headers : undefined),
        undefined, undefined, undefined, ctx,
        mergeUrl.length > 0 ? '' : c.audioUrl,
        undefined, undefined, undefined,
        mergeUrl.length > 0 ? undefined :
          (knownSize > 0 ? knownSize : undefined),
        mergeUrl.length > 0 ?
          (c.sizeBytes > 0 ? c.sizeBytes : undefined) :
          (estimatedSize > 0 ? estimatedSize : undefined),
        c.genericHlsRelay ? true : undefined);
      task.traceId = r.traceId; // r925 观测串联（运行时字段）
      // r1037：YouTube 中转任务把源链接落库（webPageSourceUrl 列），
      // 中转断流换台时靠它重新解析拿新台直链，从已落盘偏移续传
      if (c.url.indexOf('/relay?u=') >= 0 && r.sourceUrl.length > 0 &&
        (hostnameOf(r.sourceUrl).endsWith('youtube.com') ||
          hostnameOf(r.sourceUrl) === 'youtu.be')) {
        task.webPageSourceUrl = r.sourceUrl;
      }
      if (r.traceId.length > 0) {
        logInfo(`[r925] douyin trace=${r.traceId} stage=task-created idx=${index} task=${task.id}`);
      }
      DownloadEngine.getInstance().startTask(task.id).catch((e: Error) => {
        logWarn(`下载失败: ${e.message}`);
      });
      outcome = 'added';
    } catch (e) {
      failMsg = (e as Error).message;
      logWarn(`新建下载失败: ${failMsg}`);
      outcome = 'failed';
    }
    // 实况照片的视频一并派发（与图片同主名、扩展名换 .mp4）；独立
    // 兜底，失败只记日志，绝不改变图片候选的结果与返回值
    let videoAdded: boolean = false;
    if (c.liveVideoUrl.length > 0) {
      try {
        const videoFileName: string =
          `${spNameStemExt(sanitizeFileName(c.fileName))[0]}.mp4`;
        const vtask: DownloadTaskInfo = await DownloadEngine.getInstance().addTask(c.liveVideoUrl,
          videoFileName, c.referer, undefined,
          c.headers.length > 0 ? c.headers : undefined,
          undefined, undefined, undefined, ctx);
        vtask.traceId = r.traceId; // r925
        logInfo(`实况视频一并下载: ${videoFileName}`);
        if (r.traceId.length > 0) {
          logInfo(`[r925] douyin trace=${r.traceId} stage=task-created idx=${index} live=1 task=${vtask.id} host=${hostnameOf(c.liveVideoUrl)}`);
        }
        DownloadEngine.getInstance().startTask(vtask.id).catch((e: Error) => {
          logWarn(`下载失败: ${e.message}`);
        });
        videoAdded = true;
      } catch (e) {
        logWarn(`实况视频一并下载失败: ${(e as Error).message}`);
      }
    }
    // toast 汇总：失败沿原路径口径（不受 quiet 影响）；其余仅单项
    // 派发时弹——图片已添加、或实况视频新加了，都报
    // 「已添加下载」
    if (outcome === 'failed') {
      promptAction.showToast({ message: `新建下载失败: ${failMsg}` });
    } else if (!quiet) {
      if (outcome === 'added' || videoAdded) {
        promptAction.showToast({ message: '已添加下载' });
      } else {
        promptAction.showToast({ message: '已跳过' });
      }
    }
    if (r.traceId.length > 0) {
      logInfo(`[r925] douyin trace=${r.traceId} stage=enqueue-done idx=${index} outcome=${outcome}`);
    }
    return outcome;
  }
}
