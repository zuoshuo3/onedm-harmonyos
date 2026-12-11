/**
 * r571：TS 文本往返逆变换修复的 TaskPool 入口。
 *
 * 背景（2026-12-11 真机闪退定性）：r569/r570 的检测+修复全在主线程同步跑——
 * 中/尾采样顺序跳读数百 MB、673MB 文件逐包判读（本地 Node 同算法实测
 * 32.5 秒），且阶段之间无日志。点「转 MP4」后 UI 线程被占满，系统
 * AppFreeze 杀进程表现为闪退，重启日志只剩启动回放。本文件把检测/修复/
 * 同步扫描/裁头复制搬进 TaskPool；主线程打阶段日志（落盘）并轮询临时
 * 文件大小报进度，进程若再被杀，最后阶段行留在日志里可定位。
 * worker 内不能用 Logger（init 只在主线程、落盘路径为空），日志文本
 * 随结果回传主线程打。实现层在 TsRepairCodec.ets（@Concurrent 只能
 * 引用 import 的函数）。
 */
import {
  RepairFileResult, TsRepairResult, copyFromOffsetImpl, detectTextRoundTripDensity,
  fileSizeImpl, findTsSyncCandidatesImpl, repairTextRoundTripFileImpl, sampleSyncRateImpl
} from './TsRepairCodec';

export { TsRepairResult };

/** 检测 + 逆变换修复 + 同步率校验采样（重封装仍在主线程走 FFmpeg 桥）。 */
@Concurrent
export function repairTextRoundTripTask(srcPath: string, tmpPath: string,
  skipLimit: number): TsRepairResult {
  const result: TsRepairResult = {
    detected: false, density: 0, cleanPackets: 0, corruptPackets: 0,
    invalidBytes: 0, unrepairedOffset: -1, skippedBytes: 0, skipCount: 0,
    repairedSize: 0, syncRate: 0, regionLog: '', err: ''
  };
  try {
    const srcSize: number = fileSizeImpl(srcPath);
    result.density = detectTextRoundTripDensity(srcPath, srcSize);
    result.detected = result.density > 0.03;
    if (!result.detected) {
      return result;
    }
    const r: RepairFileResult = repairTextRoundTripFileImpl(srcPath, tmpPath, skipLimit);
    result.cleanPackets = r.stats[0];
    result.corruptPackets = r.stats[1];
    result.invalidBytes = r.stats[2];
    result.unrepairedOffset = r.stats[3];
    result.skippedBytes = r.stats[4];
    result.skipCount = r.stats[5];
    result.regionLog = r.regionLog;
    result.err = r.err;
    result.repairedSize = fileSizeImpl(tmpPath);
    if (result.unrepairedOffset < 0 && result.repairedSize > 0) {
      result.syncRate = sampleSyncRateImpl(tmpPath, result.repairedSize);
    }
  } catch (e) {
    result.err = (e as Error).message;
    result.unrepairedOffset = 0;
  }
  return result;
}

/** r568 同步候选扫描（16MB 同步扫，主线程跑也会卡一截，一并进 worker）。 */
@Concurrent
export function findTsSyncCandidatesTask(path: string): number[] {
  return findTsSyncCandidatesImpl(path);
}

/** r568 裁头复制（整文件流式复制，进 worker）。 */
export interface CopyResult {
  ok: boolean;
}

@Concurrent
export function copyFromOffsetTask(srcPath: string, offset: number, dstPath: string): CopyResult {
  return { ok: copyFromOffsetImpl(srcPath, offset, dstPath) };
}


