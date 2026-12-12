/**
 * 任务成功率遥测（原创实现）——本地、不上传。
 * 在关键路径记录结构化事件，供“诊断/统计”面板回答：哪条通道贡献了成功、
 * 哪些 host 正在劣化、判死阈值是否误杀。只记可确证的事实，不编造通道。
 *
 * 落盘独立于运行日志（runtime-log.txt），用 metrics.jsonl，每行一个事件，
 * 追加写、按大小滚动，避免影响主日志缓冲。
 */
import fs from '@ohos.file.fs';
import { logInfo } from '../utils/Logger';

/** 事件类型——与失败归因分层对应 */
export type MetricEvent =
  'task_start' |          // 任务开始（L0 之后真正进入下载）
  'route_selected' |      // 选定下载通道
  'route_failed' |        // 某通道失败（含判死）
  'fallback_triggered' |  // 触发降级/换通道
  'task_complete' |       // 任务成功完成
  'task_failed' |         // 任务终局失败
  'resume_truncated';     // 续传截断重写

/** 一条指标事件 */
export interface MetricRecord {
  /** 事件时间戳（毫秒） */
  ts: number;
  /** 事件类型 */
  event: MetricEvent;
  /** 任务 id */
  taskId: string;
  /** 站点 host（拿不到为空） */
  host: string;
  /** 通道：aria2 / native / native-session / utls / webview / cdp / hls */
  route: string;
  /** 耗时（毫秒，适用时） */
  durationMs: number;
  /** 状态码或失败类别（适用时） */
  code: string;
}

/** host × route 的成功/失败计数（诊断面板用，显式接口避免对象字面量类型错误） */
export interface MetricStat {
  host: string;
  route: string;
  success: number;
  fail: number;
}

const METRICS_FILE: string = 'metrics.jsonl';
const MAX_BYTES: number = 512 * 1024; // 512KB 滚动
const MAX_IN_MEMORY: number = 500;

export class TaskMetricsStore {
  private static instance: TaskMetricsStore | null = null;
  private records: MetricRecord[] = [];
  private filePath: string = '';
  private initialized: boolean = false;
  private writeChain: Promise<void> = Promise.resolve();
  /** 同一 (taskId,event,route,code) 的重复事件去重窗口，避免刷屏 */
  private seen: Set<string> = new Set<string>();

  static getInstance(): TaskMetricsStore {
    if (!TaskMetricsStore.instance) {
      TaskMetricsStore.instance = new TaskMetricsStore();
    }
    return TaskMetricsStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.initialized) {
      return;
    }
    this.initialized = true;
    try {
      this.filePath = `${context.filesDir}/${METRICS_FILE}`;
      if (fs.accessSync(this.filePath)) {
        const st: fs.Stat = fs.statSync(this.filePath);
        if (st.size > MAX_BYTES) {
          // 超过上限直接截断重建（遥测可丢旧数据）
          fs.truncateSync(this.filePath, 0);
        } else {
          const text: string = fs.readTextSync(this.filePath);
          const lines: string[] = text.split('\n').filter((l: string) => l.length > 0);
          const restored: MetricRecord[] = [];
          for (const line of lines) {
            try {
              const obj: MetricRecord = JSON.parse(line) as MetricRecord;
              if (obj && obj.event) {
                restored.push(obj);
              }
            } catch (e) {
              // 坏行跳过
            }
          }
          this.records = restored.slice(-MAX_IN_MEMORY);
        }
      }
      logInfo(`TaskMetricsStore 初始化完成，恢复 ${this.records.length} 条事件`);
    } catch (e) {
      this.records = [];
    }
  }

  /**
   * 记一条事件。dedup=true 时同一 (taskId,event,route,code) 只记一次，
   * 防止重试刷屏；纯事件统计用 dedup=false。
   */
  record(event: MetricEvent, taskId: string, host: string = '', route: string = '',
    durationMs: number = 0, code: string = '', dedup: boolean = true): void {
    const key: string = `${event}|${taskId}|${route}|${code}`;
    if (dedup && this.seen.has(key)) {
      return;
    }
    if (dedup) {
      this.seen.add(key);
      if (this.seen.size > 1000) {
        this.seen.clear();
      }
    }
    const rec: MetricRecord = {
      ts: Date.now(), event, taskId, host, route, durationMs, code
    };
    this.records.push(rec);
    if (this.records.length > MAX_IN_MEMORY) {
      this.records = this.records.slice(-MAX_IN_MEMORY);
    }
    this.appendToFile(rec);
  }

  private appendToFile(rec: MetricRecord): void {
    if (this.filePath.length === 0) {
      return;
    }
    const line: string = JSON.stringify(rec) + '\n';
    this.writeChain = this.writeChain.then(async (): Promise<void> => {
      try {
        const file: fs.File = await fs.open(this.filePath,
          fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
        try {
          await fs.write(file.fd, line);
        } finally {
          await fs.close(file);
        }
      } catch (e) {
        // 遥测写失败不影响下载主流程
      }
    });
  }

  /** 取全部事件（诊断面板用） */
  getAll(): MetricRecord[] {
    return this.records.slice();
  }

  /** 按 host × route 汇总成功率（诊断面板用） */
  summarize(): MetricStat[] {
    const out: Map<string, MetricStat> = new Map();
    for (const r of this.records) {
      if (r.event !== 'task_complete' && r.event !== 'task_failed') {
        continue;
      }
      const key: string = `${r.host || '-'} × ${r.route || '-'}`;
      let s: MetricStat | undefined = out.get(key);
      if (!s) {
        s = { host: r.host, route: r.route, success: 0, fail: 0 };
        out.set(key, s);
      }
      if (r.event === 'task_complete') {
        s.success++;
      } else {
        s.fail++;
      }
    }
    const result: MetricStat[] = [];
    out.forEach((v: MetricStat): void => { result.push(v); });
    return result;
  }

  clear(): void {
    this.records = [];
    this.seen.clear();
    if (this.filePath.length > 0) {
      this.writeChain = this.writeChain.then(async (): Promise<void> => {
        try {
          if (fs.accessSync(this.filePath)) {
            fs.truncateSync(this.filePath, 0);
          }
        } catch (e) {
          // 忽略
        }
      });
    }
  }
}
