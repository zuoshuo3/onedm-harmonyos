import { HttpClient } from '../utils/HttpClient';
import { formatSize, resolveUrl } from '../utils/UrlUtils';
import { HlsDownloader } from './HlsDownloader';
import { DashManifest, DashSegment, DashTrack, listDashQualities, parseMpd } from './MpdParser';
import { logInfo } from '../utils/Logger';

/** 下载前画质确认里的一档：label/subLabel 含分辨率、码率与估算大小，不得丢弃。 */
export class QualityOption {
  key: string = '';
  bandwidth: number = 0;
  width: number = 0;
  height: number = 0;
  estimatedBytes: number = 0;
  label: string = '';
  subLabel: string = '';
  groupKey: string = '';
}

export class HlsEstimates {
  durations: Map<string, number> = new Map<string, number>();
  /** 分片实测采样校准的真实大小（key 同 durations） */
  sampledBytes: Map<string, number> = new Map<string, number>();
}

export class QualityFetchResult {
  options: QualityOption[] = [];
  playlistText: string = '';
}

export class QualityProbe {
  static formatResolution(width: number, height: number): string {
    if (width > 0 && height > 0) {
      return `${width}×${height}`;
    }
    if (height > 0) {
      return `${height}p`;
    }
    return '画质档';
  }

  static formatBandwidth(bandwidth: number): string {
    if (bandwidth >= 1000000) {
      return `${(bandwidth / 1000000).toFixed(1)} Mbps`;
    }
    if (bandwidth > 0) {
      return `${Math.round(bandwidth / 1000)} kbps`;
    }
    return '码率未知';
  }

  static createOption(key: string, bandwidth: number, width: number, height: number,
    estimatedBytes: number, isBest: boolean): QualityOption {
    const option: QualityOption = new QualityOption();
    option.key = key;
    option.bandwidth = bandwidth;
    option.width = width;
    option.height = height;
    option.estimatedBytes = estimatedBytes;
    const resolution: string = QualityProbe.formatResolution(width, height);
    const bandwidthText: string = QualityProbe.formatBandwidth(bandwidth);
    option.label = `${resolution} · ${bandwidthText}`;
    if (estimatedBytes > 0) {
      option.subLabel = `约 ${formatSize(estimatedBytes)}`;
    }
    if (isBest) {
      option.subLabel = option.subLabel.length > 0 ? `${option.subLabel} · 最高画质` : '最高画质';
    }
    return option;
  }

  /** 累加媒体清单里全部 #EXTINF 时长（秒）。 */
  static parseHlsDuration(text: string): number {
    const lines: string[] = text.split('\n');
    let total: number = 0;
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (!line.startsWith('#EXTINF:')) {
        continue;
      }
      const value: number = parseFloat(line.substring(8).split(',')[0].trim());
      if (Number.isFinite(value) && value > 0) {
        total += value;
      }
    }
    return total;
  }



  static stripQuery(url: string): string {
    const queryIndex: number = url.indexOf('?');
    const hashIndex: number = url.indexOf('#');
    let end: number = url.length;
    if (queryIndex >= 0 && queryIndex < end) {
      end = queryIndex;
    }
    if (hashIndex >= 0 && hashIndex < end) {
      end = hashIndex;
    }
    return url.substring(0, end);
  }

  /**
   * 拉各变体媒体清单算时长：key 为去 query 的变体地址，媒体清单本身记在 '' 键。
   * 最多 8 条变体、4 并发，budgetMs（deadlineMs 推导，缺省 15 秒）到点即返回已有结果。
   */
  static async fetchHlsDurations(text: string, baseUrl: string, headers: Record<string, string>,
    deadlineMs: number = 0): Promise<Map<string, number>> {
    const estimates: HlsEstimates =
      await QualityProbe.fetchHlsEstimates(text, baseUrl, headers, deadlineMs);
    return estimates.durations;
  }

  static async fetchHlsEstimates(text: string, baseUrl: string, headers: Record<string, string>,
    deadlineMs: number = 0,
    onSampled?: (key: string, bytes: number) => void): Promise<HlsEstimates> {
    const estimates: HlsEstimates = new HlsEstimates();
    const durations: Map<string, number> = estimates.durations;
    try {
      if (text.indexOf('#EXT-X-STREAM-INF:') < 0) {
        const duration: number = QualityProbe.parseHlsDuration(text);
        if (duration > 0) {
          durations.set('', duration);
          const sampled: number = await QualityProbe.sampleHlsBytes(text, baseUrl, headers);
          if (sampled > 0) {
            estimates.sampledBytes.set('', sampled);
            if (onSampled !== undefined) { onSampled('', sampled); }
          }
        }
        return estimates;
      }
      const lines: string[] = text.split('\n');
      const variantUrls: string[] = [];
      const seen: Set<string> = new Set<string>();
      let expectVariant: boolean = false;
      for (let i: number = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.startsWith('#EXT-X-STREAM-INF:')) {
          expectVariant = true;
          continue;
        }
        if (!expectVariant || line.length === 0 || line.startsWith('#')) {
          continue;
        }
        expectVariant = false;
        try {
          const resolved: string = resolveUrl(baseUrl, line);
          const key: string = QualityProbe.stripQuery(resolved);
          if (resolved.length > 0 && !seen.has(key)) {
            seen.add(key);
            variantUrls.push(resolved);
          }
        } catch (e) {
          continue;
        }
        if (variantUrls.length >= 8) {
          break;
        }
      }
      if (variantUrls.length === 0) {
        return estimates;
      }
      const budgetMs: number = deadlineMs > 0 ? deadlineMs - Date.now() : 15000;
      if (budgetMs <= 0) {
        return estimates;
      }
      return new Promise<HlsEstimates>((resolve: (value: HlsEstimates) => void) => {
        let settled: boolean = false;
        let nextIndex: number = 0;
        let active: number = 0;
        const budgetTimer: number = setTimeout(() => {
          if (!settled) {
            settled = true;
            resolve(estimates);
          }
        }, budgetMs);
        const finishIfDone: () => void = () => {
          if (!settled && nextIndex >= variantUrls.length && active === 0) {
            settled = true;
            clearTimeout(budgetTimer);
            resolve(estimates);
          }
        };
        const worker: () => Promise<void> = async (): Promise<void> => {
          while (!settled && nextIndex < variantUrls.length) {
            const url: string = variantUrls[nextIndex];
            nextIndex++;
            active++;
            try {
              const variantText: string = await HttpClient.fetchText(url, headers);
              if (!settled) {
                const duration: number = QualityProbe.parseHlsDuration(variantText);
                if (duration > 0) {
                  durations.set(QualityProbe.stripQuery(url), duration);
                  const sampled: number = await QualityProbe.sampleHlsBytes(
                    variantText, url, headers);
                  if (sampled > 0) {
                    estimates.sampledBytes.set(QualityProbe.stripQuery(url), sampled);
                    if (onSampled !== undefined) {
                      onSampled(QualityProbe.stripQuery(url), sampled);
                    }
                  }
                }
              }
            } catch (e) {
              // 单条变体拉不到就跳过，不拖垮整批时长探测
            }
            active--;
          }
          finishIfDone();
        };
        const workerCount: number = Math.min(4, variantUrls.length);
        for (let i: number = 0; i < workerCount; i++) {
          worker();
        }
      });
    } catch (e) {
      return estimates;
    }
  }

  /**
   * r973 分片真实大小汇总：BYTERANGE 清单内精确求和；分片数 <=24 全探
   * 求和（精确）；更多时均匀抽 12 片探真实 Content-Length，按采样
   * 字节率×总时长推算（仍标「约」但不再用峰值码率虚高）。采样成功
   * 不足一半回 0，调用方显示大小获取中/待确认，绝不退回码率估算。
   * EXT-X-MAP 初始化段大小一并探入。
   */
  static async sampleHlsBytes(text: string, baseUrl: string,
    headers: Record<string, string>): Promise<number> {
    const segUrls: string[] = [];
    const segDurations: number[] = [];
    const segRanges: number[] = [];
    let mapUrl: string = '';
    let mapRange: number = 0;
    let pendingDuration: number = 0;
    let pendingRange: number = 0;
    for (const rawLine of text.split('\n')) {
      const line: string = rawLine.trim();
      if (line.startsWith('#EXTINF:')) {
        const value: number = parseFloat(line.substring(8).split(',')[0].trim());
        pendingDuration = Number.isFinite(value) && value > 0 ? value : 0;
      } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
        const value: number = parseInt(line.substring(17).split('@')[0].trim(), 10);
        pendingRange = Number.isFinite(value) && value > 0 ? value : 0;
      } else if (line.startsWith('#EXT-X-MAP:')) {
        const uriMatch: RegExpExecArray | null = /URI="([^"]+)"/.exec(line);
        if (uriMatch !== null) {
          mapUrl = resolveUrl(baseUrl, uriMatch[1]);
        }
        const rangeMatch: RegExpExecArray | null = /BYTERANGE="(\d+)/.exec(line);
        if (rangeMatch !== null) {
          mapRange = parseInt(rangeMatch[1], 10) || 0;
        }
      } else if (line.length > 0 && !line.startsWith('#')) {
        segUrls.push(resolveUrl(baseUrl, line));
        segDurations.push(pendingDuration);
        segRanges.push(pendingRange);
        pendingDuration = 0;
        pendingRange = 0;
      }
    }
    if (segUrls.length === 0) {
      return 0;
    }
    let mapBytes: number = mapRange;
    if (mapUrl.length > 0 && mapBytes <= 0) {
      try {
        const info = await HttpClient.probe(mapUrl, headers, true);
        if (info.totalSize > 0) {
          mapBytes = info.totalSize;
        }
      } catch (e) {
        // 初始化段探不到不挡主体采样
      }
    }
    let rangeTotal: number = 0;
    let allRanged: boolean = true;
    for (const range of segRanges) {
      if (range <= 0) {
        allRanged = false;
        break;
      }
      rangeTotal += range;
    }
    if (allRanged && rangeTotal > 0) {
      return rangeTotal + mapBytes;
    }
    const totalDuration: number = QualityProbe.parseHlsDuration(text);
    if (totalDuration <= 0) {
      return 0;
    }
    const picks: number[] = QualityProbe.evenPicks(segUrls.length, 24, 12);
    const sizes: Map<number, number> = await QualityProbe.probeSegmentSizes(
      picks.map((idx: number): string => segUrls[idx]), headers);
    let sampledBytes: number = 0;
    let sampledDuration: number = 0;
    let okCount: number = 0;
    for (let i: number = 0; i < picks.length; i++) {
      const size: number = sizes.get(i) ?? 0;
      const idx: number = picks[i];
      if (size > 0 && segDurations[idx] > 0) {
        sampledBytes += size;
        sampledDuration += segDurations[idx];
        okCount++;
      }
    }
    if (okCount === 0 || okCount * 2 < picks.length || sampledDuration <= 0) {
      logInfo(`[r973] hls size sample insufficient ok=${okCount}/${picks.length} segs=${segUrls.length}`);
      return 0;
    }
    const total: number = picks.length >= segUrls.length ? sampledBytes
      : Math.round(sampledBytes / sampledDuration * totalDuration);
    logInfo(`[r973] hls size sampled ok=${okCount}/${picks.length} segs=${segUrls.length} bytes=${total + mapBytes}`);
    return total + mapBytes;
  }

  /** 均匀抽样下标：总数 <= allLimit 全取，否则取 sampleCount 个内点
   * （避开片头/片尾小片拉偏平均，BBB 实测内点 12 片误差约 1%） */
  static evenPicks(total: number, allLimit: number, sampleCount: number): number[] {
    const picks: number[] = [];
    if (total <= 0) {
      return picks;
    }
    if (total <= allLimit) {
      for (let i: number = 0; i < total; i++) {
        picks.push(i);
      }
      return picks;
    }
    const seen: Set<number> = new Set<number>();
    for (let i: number = 0; i < sampleCount; i++) {
      const idx: number = Math.min(total - 1,
        Math.floor((i + 0.5) * total / sampleCount));
      if (!seen.has(idx)) {
        seen.add(idx);
        picks.push(idx);
      }
    }
    return picks;
  }

  /** 批量探分片真实大小（批 8 并发 r974），返回下标->字节（探不到缺席） */
  static async probeSegmentSizes(urls: string[],
    headers: Record<string, string>): Promise<Map<number, number>> {
    const sizes: Map<number, number> = new Map<number, number>();
    for (let start: number = 0; start < urls.length; start += 8) {
      const batch: string[] = urls.slice(start, start + 8);
      await Promise.all(batch.map(async (url: string, offset: number): Promise<void> => {
        try {
          const info = await HttpClient.probe(url, headers, true);
          if (info.totalSize > 0) {
            sizes.set(start + offset, info.totalSize);
          }
        } catch (e) {
          // 单分片探不到跳过，汇总时按成功率判定
        }
      }));
    }
    return sizes;
  }

  /**
   * r973 DASH 一轨真实大小：range 分片清单内精确求和；整文件段探总长；
   * 普通分片 <=24 全探求和，更多均匀抽 12 片按平均片大小×片数推算。
   * 采样成功不足一半回 0（不退回峰值码率×时长虚高估算）。
   */
  static async sampleDashTrackBytes(track: DashTrack,
    headers: Record<string, string>): Promise<number> {
    const media: DashSegment[] = [];
    let initBytes: number = 0;
    for (const seg of track.segments) {
      if (seg.isInit && !seg.isWholeFile) {
        if (seg.rangeStart >= 0 && seg.rangeEnd >= seg.rangeStart) {
          initBytes += seg.rangeEnd - seg.rangeStart + 1;
        } else {
          try {
            const info = await HttpClient.probe(seg.url, headers, true);
            if (info.totalSize > 0) {
              initBytes += info.totalSize;
            }
          } catch (e) {
            // 初始化段探不到不挡主体
          }
        }
      } else {
        media.push(seg);
      }
    }
    if (media.length === 0) {
      return initBytes;
    }
    let rangeTotal: number = 0;
    let allRanged: boolean = true;
    for (const seg of media) {
      if (seg.rangeStart >= 0 && seg.rangeEnd >= seg.rangeStart) {
        rangeTotal += seg.rangeEnd - seg.rangeStart + 1;
      } else {
        allRanged = false;
        break;
      }
    }
    if (allRanged && rangeTotal > 0) {
      return rangeTotal + initBytes;
    }
    const picks: number[] = QualityProbe.evenPicks(media.length, 24, 12);
    const sizes: Map<number, number> = await QualityProbe.probeSegmentSizes(
      picks.map((idx: number): string => media[idx].url), headers);
    let sampledBytes: number = 0;
    let okCount: number = 0;
    for (let i: number = 0; i < picks.length; i++) {
      const size: number = sizes.get(i) ?? 0;
      if (size > 0) {
        sampledBytes += size;
        okCount++;
      }
    }
    if (okCount === 0 || okCount * 2 < picks.length) {
      logInfo(`[r973] dash size sample insufficient kind=${track.kind} ok=${okCount}/${picks.length} segs=${media.length}`);
      return 0;
    }
    const total: number = picks.length >= media.length ? sampledBytes
      : Math.round(sampledBytes / okCount * media.length);
    logInfo(`[r973] dash size sampled kind=${track.kind} ok=${okCount}/${picks.length} segs=${media.length} bytes=${total + initBytes}`);
    return total + initBytes;
  }

  /** r973 DASH 所选画质成品大小 = 视频轨 + 音频轨真实分片采样汇总，探不到回 0 */
  static async sampleDashBytes(xml: string, mpdUrl: string, qualityKey: string,
    qualityBandwidth: number, headers: Record<string, string>,
    audioCache: Map<string, number>): Promise<number> {
    let manifest: DashManifest;
    try {
      manifest = parseMpd(xml, mpdUrl, qualityKey, qualityBandwidth);
    } catch (e) {
      return 0;
    }
    let total: number = 0;
    if (manifest.video !== null) {
      const videoBytes: number = await QualityProbe.sampleDashTrackBytes(manifest.video, headers);
      if (videoBytes <= 0) {
        return 0;
      }
      total += videoBytes;
    }
    if (manifest.audio !== null) {
      const audio: DashTrack = manifest.audio;
      const cacheKey: string = `${audio.repId}:${audio.segments.length}:` +
        `${audio.segments.length > 0 ? audio.segments[0].url : ''}`;
      let audioBytes: number = audioCache.get(cacheKey) ?? 0;
      if (audioBytes <= 0) {
        audioBytes = await QualityProbe.sampleDashTrackBytes(audio, headers);
        if (audioBytes > 0) {
          audioCache.set(cacheKey, audioBytes);
        }
      }
      if (audioBytes <= 0) {
        return 0;
      }
      total += audioBytes;
    }
    return total;
  }



  /** 已有 HLS 清单正文时直接解析画质档（带估算大小），不重新拉主清单。 */
  static async parseOptionsFromText(text: string, url: string, headers?: Record<string, string>,
    deadlineMs: number = 0, deferSizes: boolean = false): Promise<QualityFetchResult> {
    const result: QualityFetchResult = new QualityFetchResult();
    result.playlistText = text;
    if (!text.trim().startsWith('#EXTM3U')) {
      result.options = [];
      return result;
    }
    const qualities = HlsDownloader.listQualities(text, url);
    // r974 deferSizes：弹窗秒开，大小后台回填，不等分片采样
    const estimates: HlsEstimates = deferSizes ? new HlsEstimates()
      : await QualityProbe.fetchHlsEstimates(text, url, headers ?? {},
        deadlineMs > 0 ? deadlineMs : Date.now() + 15000);
    for (let i: number = 0; i < qualities.length; i++) {
      const quality = qualities[i];
      // r973：只认分片真实采样，探不到 estimatedBytes=0 显示获取中/待确认，
      // 不再用峰值码率×时长虚高估算闪跳
      const estimatedBytes: number = estimates.sampledBytes.get(quality.key) ?? 0;
      result.options.push(QualityProbe.createOption(quality.key, quality.bandwidth, quality.width,
        quality.height, estimatedBytes, i === 0));
    }
    return result;
  }

  /** 拉清单并解析画质档；15 秒超时，extraHeaders 大小写不敏感地覆盖默认下载头。 */
  static async fetchOptions(url: string, isDash: boolean,
    extraHeaders?: Record<string, string>,
    deferSizes: boolean = false): Promise<QualityFetchResult> {
    const headers: Record<string, string> = HttpClient.downloadHeaders('', '', '', url);
    if (extraHeaders !== undefined) {
      for (const key of Object.keys(extraHeaders)) {
        const value: string = extraHeaders[key];
        if (key.length === 0) {
          continue;
        }
        let existingKey: string = key;
        for (const existing of Object.keys(headers)) {
          if (existing.toLowerCase() === key.toLowerCase()) {
            existingKey = existing;
            break;
          }
        }
        headers[existingKey] = value;
      }
    }
    const deadlineMs: number = Date.now() + 15000;
    let timerId: number = -1;
    const timeoutPromise: Promise<string> = new Promise<string>(
      (_resolve: (value: string) => void, reject: (err: Error) => void) => {
        timerId = setTimeout(() => {
          reject(new Error('读取画质超时'));
        }, 15000);
      });
    let text: string = '';
    try {
      text = await Promise.race([HttpClient.fetchText(url, headers), timeoutPromise]);
    } finally {
      if (timerId >= 0) {
        clearTimeout(timerId);
      }
    }
    if (text.trim().length === 0) {
      throw new Error('清单为空');
    }
    const result: QualityFetchResult = new QualityFetchResult();
    result.playlistText = text;
    if (!isDash && !text.trim().startsWith('#EXTM3U')) {
      result.options = [];
      return result;
    }
    if (isDash) {
      const qualities = listDashQualities(text, url);
      if (deferSizes) {
        // r974：只解析档位立即返回，大小由 fillOptionSizes 后台逐档回填
        for (let i: number = 0; i < qualities.length; i++) {
          const q = qualities[i];
          result.options.push(QualityProbe.createOption(q.key, q.bandwidth, q.width,
            q.height, 0, i === 0));
        }
        return result;
      }
      // r973：每档探真实分片大小汇总（音频轨采样缓存共用），探不到为 0
      // 显示大小获取中/待确认；不再用清单峰值码率×时长（BBB 实测虚高
      // 700 多 MB、实际 629MB）。总预算与清单拉取共用 15 秒截止。
      const audioCache: Map<string, number> = new Map<string, number>();
      const sampledSizes: number[] = qualities.map((): number => 0);
      for (let start: number = 0; start < qualities.length; start += 4) {
        if (Date.now() >= deadlineMs) {
          break;
        }
        const batch = qualities.slice(start, start + 4);
        await Promise.all(batch.map(async (quality, offset: number): Promise<void> => {
          sampledSizes[start + offset] = await QualityProbe.sampleDashBytes(
            text, url, quality.key, quality.bandwidth, headers, audioCache);
        }));
      }
      for (let i: number = 0; i < qualities.length; i++) {
        const quality = qualities[i];
        result.options.push(QualityProbe.createOption(quality.key, quality.bandwidth, quality.width,
          quality.height, sampledSizes[i], i === 0));
      }
    } else {
      const qualities = HlsDownloader.listQualities(text, url);
      const estimates: HlsEstimates = deferSizes ? new HlsEstimates()
        : await QualityProbe.fetchHlsEstimates(text, url, headers, deadlineMs);
      for (let i: number = 0; i < qualities.length; i++) {
        const quality = qualities[i];
        const estimatedBytes: number = estimates.sampledBytes.get(quality.key) ?? 0;
        result.options.push(QualityProbe.createOption(quality.key, quality.bandwidth, quality.width,
          quality.height, estimatedBytes, i === 0));
      }
    }
    return result;
  }

  /** r974 后台逐档探大小回填：弹窗已打开后调用，每探完一档回调 onOne
   * （bytes=0 表示探不到）；默认档（首档）优先，DASH 音频轨采样共用缓存。
   * 不阻塞弹窗/下载，用户可先点下载。 */
  static async fillOptionSizes(text: string, url: string, isDash: boolean,
    options: QualityOption[], extraHeaders: Record<string, string> | undefined,
    onOne: (index: number, bytes: number) => void): Promise<void> {
    const headers: Record<string, string> = HttpClient.downloadHeaders('', '', '', url);
    if (extraHeaders !== undefined) {
      for (const key of Object.keys(extraHeaders)) {
        if (key.length > 0) {
          headers[key] = extraHeaders[key];
        }
      }
    }
    try {
      if (isDash) {
        const audioCache: Map<string, number> = new Map<string, number>();
        for (let i: number = 0; i < options.length; i++) {
          let bytes: number = 0;
          try {
            bytes = await QualityProbe.sampleDashBytes(text, url, options[i].key,
              options[i].bandwidth, headers, audioCache);
          } catch (e) {
            bytes = 0;
          }
          logInfo(`[r974] dash size backfill idx=${i} bytes=${bytes}`);
          onOne(i, bytes);
        }
      } else if (text.indexOf('#EXT-X-STREAM-INF:') >= 0) {
        const done: Set<number> = new Set<number>();
        await QualityProbe.fetchHlsEstimates(text, url, headers, Date.now() + 30000,
          (key: string, bytes: number): void => {
            for (let i: number = 0; i < options.length; i++) {
              if (options[i].key === key && !done.has(i)) {
                done.add(i);
                logInfo(`[r974] hls size backfill idx=${i} bytes=${bytes}`);
                onOne(i, bytes);
              }
            }
          });
        for (let i: number = 0; i < options.length; i++) {
          if (!done.has(i)) {
            onOne(i, 0);
          }
        }
      } else {
        const bytes: number = await QualityProbe.sampleHlsBytes(text, url, headers);
        for (let i: number = 0; i < options.length; i++) {
          onOne(i, bytes);
        }
      }
    } catch (e) {
      for (let i: number = 0; i < options.length; i++) {
        onOne(i, 0);
      }
    }
  }
}
