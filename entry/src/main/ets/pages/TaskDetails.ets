/**
 * 任务详情页（r254 布局改版新增）。
 * 基本信息（文件名、状态、文件大小、已下载+百分比、下载速度、预计剩余、分块大小、
 * 分块数、连接数、保存路径、下载链接）+ 下载速度折线图（Canvas 画，单位 MB/s，
 * 记录最近的速度样本）+ 下载分块网格（蓝=已完成、灰=未完成）。
 * 注意：分块网格是按已下载字节占总大小的比例填充的近似显示——Aria2 不上报逐块状态。
 * 顶部右侧：下载中显示暂停+删除，已完成显示打开+导出+删除（暂停/继续/重试按状态切换）。
 */
import promptAction from '@ohos.promptAction';
import { HdsListItemCard, SuffixText } from '@kit.UIDesignKit';
import common from '@ohos.app.ability.common';
import { DownloadEngine } from '../services/DownloadEngine';
import { HlsDownloader } from '../services/HlsDownloader';
import { SettingsStore } from '../services/SettingsStore';
import { MediaHelper, PublicExportResult } from '../services/MediaHelper';
import { MediaConverter } from '../services/MediaConverter';
import { Theme } from '../services/Theme';
import { DownloadTaskInfo, ProgressEvent, TaskStatus } from '../models/DownloadTask';
import { formatSize, maskUrlPassword } from '../utils/UrlUtils';
import { logWarn } from '../utils/Logger';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { DeleteConfirmDialog } from '../components/TaskDialogs';
import { NavStore } from '../services/NavStore';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';

function statusText(status: TaskStatus): string {
  switch (status) {
    case TaskStatus.QUEUED:
      return '等待中';
    case TaskStatus.DOWNLOADING:
      return '下载中';
    case TaskStatus.PAUSED:
      return '已暂停';
    case TaskStatus.COMPLETED:
      return '已完成';
    case TaskStatus.FAILED:
      return '失败';
    case TaskStatus.CANCELED:
      return '已取消';
    default:
      return '未知';
  }
}

/** r288 A6：HdsNavigation 目标页（页眉是带操作按钮的复合形态，宿主隐藏原生标题栏、
 * 页眉保持原样；返回走导航栈），不再是 @Entry 路由页；taskId 由宿主经 taskIdParam 传入 */
@Component
export struct TaskDetails {
  /** 宿主传入的任务 ID（原 router 参数 taskId） */
  @Prop taskIdParam: string = '';
  @State task: DownloadTaskInfo | null = null;
  @State taskId: string = '';
  /** 最近的速度样本（MB/s），最多 40 个；r342：打开时先用引擎记录的历史播种，
   * 本页打开期间再续接实时采样（此前只有本页采样、完成任务打开恒为空图） */
  @State speedSamples: number[] = [];
  /** 速度图画布尺寸（px，onAreaChange 量到） */
  @State chartWidthPx: number = 0;
  @State chartHeightPx: number = 0;
  /** 提音频转码进度 */
  @State converting: boolean = false;
  @State convertingText: string = '';
  @State convertingPercent: number = 0;
  /** 删除确认 */
  @State showDeleteConfirm: boolean = false;
  /** 状态栏高度（r255 同款：顶栏 top 留出状态栏，防与状态栏重叠） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  private engine: DownloadEngine = DownloadEngine.getInstance();
  private chartCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D();
  private deleteConfirmController: CustomDialogController | null = null;

  private progressListener: (e: ProgressEvent) => void = (e: ProgressEvent) => {
    if (!this.task || e.taskId !== this.task.id) {
      return;
    }
    const updated: DownloadTaskInfo = this.task.clone();
    updated.downloadedSize = e.downloadedSize;
    updated.totalSize = e.totalSize;
    updated.speed = e.speed;
    updated.status = e.status;
    this.task = updated;
    this.pushSpeedSample(e.speed);
  };
  private statusListener: (task: DownloadTaskInfo) => void = (task: DownloadTaskInfo) => {
    if (this.task && task.id === this.task.id) {
      this.task = task;
    }
  };
  private removeListener: (taskId: string) => void = (taskId: string) => {
    if (this.task && taskId === this.task.id) {
      promptAction.showToast({ message: '任务已删除' });
      NavStore.pop();
    }
  };

  aboutToAppear(): void {
    if (this.taskIdParam.length > 0) {
      this.taskId = this.taskIdParam;
    }
    const found: DownloadTaskInfo | undefined = this.engine.getTask(this.taskId);
    if (!found) {
      promptAction.showToast({ message: '找不到这个任务' });
      NavStore.pop();
      return;
    }
    this.task = found;
    // r342：速度图先用引擎记录的历史播种（引擎下载时逐 emit 记录并持久化，
    // 完成后再打开详情也能看到整条曲线）；画布 onReady/onAreaChange 会照样本绘制
    this.seedSpeedSamples(found.id);
    this.engine.addProgressListener(this.progressListener);
    this.engine.addStatusListener(this.statusListener);
    this.engine.addRemoveListener(this.removeListener);
  }

  aboutToDisappear(): void {
    this.engine.removeProgressListener(this.progressListener);
    this.engine.removeStatusListener(this.statusListener);
    this.engine.removeRemoveListener(this.removeListener);
  }

  // ---------------- 进度与采样 ----------------

  private progressPercent(): number {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return 0;
    }
    if (task.isM3u8) {
      const prog = HlsDownloader.getInstance().getSegmentProgress(task.id);
      if (prog && prog.total > 0) {
        return Math.floor((prog.done / prog.total) * 100);
      }
      return task.status === TaskStatus.COMPLETED ? 100 : 0;
    }
    if (task.totalSize > 0) {
      return Math.floor((task.downloadedSize / task.totalSize) * 100);
    }
    return task.status === TaskStatus.COMPLETED ? 100 : 0;
  }

  /** r342：用引擎的速度历史播种图表（B/s → MB/s，与 pushSpeedSample 同换算）；
   * 超过本页 40 条上限时等距抽样（首尾都取到，末点即历史最新速度） */
  private seedSpeedSamples(taskId: string): void {
    const history: number[] = this.engine.getSpeedHistory(taskId);
    if (history.length === 0) {
      return;
    }
    const picked: number[] = [];
    if (history.length <= 40) {
      for (const v of history) {
        picked.push(v / 1048576);
      }
    } else {
      const step: number = (history.length - 1) / 39;
      for (let i = 0; i < 40; i++) {
        picked.push(history[Math.round(i * step)] / 1048576);
      }
    }
    this.speedSamples = picked;
  }

  private pushSpeedSample(speedBytes: number): void {
    const mbps: number = speedBytes / 1048576;
    const samples: number[] = this.speedSamples.slice();
    samples.push(mbps);
    while (samples.length > 40) {
      samples.shift();
    }
    this.speedSamples = samples;
    this.drawSpeedChart();
  }

  private formatEta(seconds: number): string {
    const s: number = Math.max(0, Math.floor(seconds));
    if (s >= 3600) {
      return `${Math.floor(s / 3600)}小时${Math.floor((s % 3600) / 60)}分`;
    }
    if (s >= 60) {
      return `${Math.floor(s / 60)}分${s % 60}秒`;
    }
    return `${s}秒`;
  }

  private etaText(): string {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || task.status !== TaskStatus.DOWNLOADING || task.speed <= 0 || task.totalSize <= 0) {
      return '—';
    }
    const remain: number = task.totalSize - task.downloadedSize;
    return remain > 0 ? this.formatEta(remain / task.speed) : '—';
  }

  // ---------------- 分块 ----------------

  /** 分块大小：原版参考值——542.85 MB 的文件分块 1 MB、3.58 MB 的文件分块 512 KB */
  private chunkSize(): number {
    const task: DownloadTaskInfo | null = this.task;
    if (!task || task.totalSize <= 0) {
      return 0;
    }
    return task.totalSize >= 104857600 ? 1048576 : 524288;
  }

  private chunkCount(): number {
    const task: DownloadTaskInfo | null = this.task;
    const size: number = this.chunkSize();
    if (!task || task.totalSize <= 0 || size <= 0) {
      return 0;
    }
    return Math.ceil(task.totalSize / size);
  }

  /** 网格显示的格子数（最多 120 格，按比例缩放显示） */
  private gridCellCount(): number {
    return Math.min(this.chunkCount(), 120);
  }

  /** 分块格子下标数组（不用 Array.from 泛型推断，ArkTS 严格模式下会报推断受限） */
  private gridIndices(): number[] {
    const arr: number[] = [];
    const n: number = this.gridCellCount();
    for (let i: number = 0; i < n; i++) {
      arr.push(i);
    }
    return arr;
  }

  private gridFilledCount(): number {
    const cells: number = this.gridCellCount();
    if (cells <= 0) {
      return 0;
    }
    return Math.round((cells * this.progressPercent()) / 100);
  }

  // ---------------- 速度折线图 ----------------

  private drawSpeedChart(): void {
    if (this.chartWidthPx <= 0 || this.chartHeightPx <= 0) {
      return;
    }
    const ctx: CanvasRenderingContext2D = this.chartCtx;
    const w: number = this.chartWidthPx;
    const h: number = this.chartHeightPx;
    const padLeft: number = 8;
    const padRight: number = 8;
    const padTop: number = 12;
    const padBottom: number = 8;
    ctx.clearRect(0, 0, w, h);
    const samples: number[] = this.speedSamples;
    if (samples.length < 2) {
      ctx.fillStyle = '#8E8E93';
      ctx.font = '12px sans-serif';
      ctx.fillText(samples.length === 0 ? '暂无速度记录（打开本页后开始采样）' : '采集中…', padLeft, h / 2);
      return;
    }
    let maxV: number = 0;
    for (const v of samples) {
      if (v > maxV) {
        maxV = v;
      }
    }
    if (maxV <= 0) {
      maxV = 1;
    }
    // 基线
    ctx.strokeStyle = 'rgba(128, 128, 128, 0.3)';
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(padLeft, h - padBottom);
    ctx.lineTo(w - padRight, h - padBottom);
    ctx.stroke();
    // 折线
    const innerW: number = w - padLeft - padRight;
    const innerH: number = h - padTop - padBottom;
    ctx.strokeStyle = '#007AFF';
    ctx.lineWidth = 2;
    ctx.beginPath();
    for (let i = 0; i < samples.length; i++) {
      const x: number = padLeft + (innerW * i) / (samples.length - 1);
      const y: number = padTop + innerH * (1 - samples[i] / maxV);
      if (i === 0) {
        ctx.moveTo(x, y);
      } else {
        ctx.lineTo(x, y);
      }
    }
    ctx.stroke();
    // 峰值标注
    ctx.fillStyle = '#8E8E93';
    ctx.font = '11px sans-serif';
    ctx.fillText(`峰值 ${maxV.toFixed(2)} MB/s`, padLeft, padTop - 2);
  }

  // ---------------- 操作 ----------------

  private togglePause(): void {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    if (task.status === TaskStatus.DOWNLOADING) {
      this.engine.pauseTask(task.id).catch((e: Error) => {
        logWarn(`暂停失败: ${e.message}`);
      });
    } else if (task.status === TaskStatus.PAUSED || task.status === TaskStatus.QUEUED) {
      this.engine.startTask(task.id).catch((e: Error) => {
        logWarn(`继续下载失败: ${e.message}`);
      });
    } else if (task.status === TaskStatus.FAILED) {
      this.engine.retryTask(task.id).catch((e: Error) => {
        logWarn(`重试失败: ${e.message}`);
      });
    }
  }

  private async openFile(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    let path: string = task.filePath;
    let name: string = task.fileName;
    const mp4Path: string = task.filePath.replace(/\.[^.]+$/, '.mp4');
    const m4aPath: string = task.filePath.replace(/\.[^.]+$/, '.m4a');
    if (MediaHelper.fileExists(mp4Path)) {
      path = mp4Path;
      name = mp4Path.substring(mp4Path.lastIndexOf('/') + 1);
    } else if (MediaHelper.fileExists(m4aPath)) {
      path = m4aPath;
      name = m4aPath.substring(m4aPath.lastIndexOf('/') + 1);
    }
    const lower: string = name.toLowerCase();
    const hardToOpen: boolean = lower.endsWith('.ts') || lower.endsWith('.m2ts') ||
      lower.endsWith('.flv') || lower.endsWith('.rmvb') || lower.endsWith('.vob');
    if (hardToOpen) {
      promptAction.showToast({ message: '这是 HLS 的 .ts，正在转成 MP4，转好后点“打开”即可播放' });
      this.convertToMp4();
      return;
    }
    // r295：视频改走内置播放器（长按快进/快退、横竖屏）；上面 hardToOpen 的
    // .ts/.flv 等仍走原转码流程，不进播放器
    if (MediaHelper.isVideoFile(name)) {
      // r296：详情页打开不建队列，只放单条；同时整表覆盖持有者，防止别处入口的旧队列串入
      const single: PlayerQueueItem = { filePath: path, fileName: name };
      PlayerQueue.set([single]);
      NavStore.push('VideoPlayer', { filePath: path, fileName: name });
      return;
    }
    const pubDir: string = await PublicDownloadDir.ensurePublicDirPath(context);
    if (pubDir.length > 0 && path.startsWith(pubDir + '/')) {
      const opened: boolean = await MediaHelper.openPublicFile(context, path, name);
      if (!opened) {
        promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
      }
      return;
    }
    const ok: boolean = await MediaHelper.openFile(context, path, name);
    if (!ok) {
      promptAction.showToast({ message: '未能打开这个文件：文件未导出，请重试' });
    }
  }

  private async exportFile(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    let src: string = task.filePath;
    const mp4: string = task.filePath.replace(/\.[^.]+$/, '.mp4');
    const m4a: string = task.filePath.replace(/\.[^.]+$/, '.m4a');
    if (MediaHelper.fileExists(mp4)) {
      src = mp4;
    } else if (MediaHelper.fileExists(m4a)) {
      src = m4a;
    }
    const fileName: string = src.substring(src.lastIndexOf('/') + 1);
    const base: string = await PublicDownloadDir.ensurePublicDirPath(context);
    if (base.length > 0 && src.startsWith(base + '/')) {
      promptAction.showToast({ message: `已在系统下载目录：${src}` });
      return;
    }
    let path: string = '';
    let cancelled = false;
    if (base.length > 0) {
      const res: PublicExportResult = await MediaHelper.exportToPublicDir(context, src, fileName);
      path = res.path;
      cancelled = res.cancelled;
    }
    if (path.length > 0) {
      await this.engine.repointTaskFile(task.id, path);
      promptAction.showToast({ message: `已导出到 ${path}` });
      return;
    }
    if (cancelled) {
      promptAction.showToast({ message: '导出未完成' });
      return;
    }
    const savedUri: string = await MediaHelper.exportViaSavePicker(context, src, fileName);
    if (savedUri.length > 0) {
      const savedPath: string = MediaHelper.fileUriToPath(savedUri);
      const finalPath: string = savedPath.length > 0 ? savedPath : savedUri;
      await this.engine.repointTaskFile(task.id, finalPath);
      promptAction.showToast({ message: `已导出到 ${finalPath}` });
      return;
    }
    promptAction.showToast({ message: '导出未完成' });
  }

  private async convertToMp4(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    this.converting = true;
    this.convertingText = '正在转成 MP4…';
    this.convertingPercent = 0;
    try {
      const dst: string = task.filePath.replace(/\.[^.]+$/, '.mp4');
      await MediaConverter.convertToMp4(task.filePath, dst,
        (dstSize: number, srcSize: number, elapsedMs: number) => {
          const pct: number = srcSize > 0 ? Math.min(99, Math.floor((dstSize / srcSize) * 100)) : 0;
          this.convertingPercent = pct;
          this.convertingText = `转 MP4 中… 已出 ${formatSize(dstSize)} · 用时 ${Math.floor(elapsedMs / 1000)}s`;
        });
      this.convertingPercent = 100;
      this.convertingText = '转码完成';
      promptAction.showToast({ message: `已转成 MP4：${dst}` });
      setTimeout(() => {
        this.converting = false;
      }, 2000);
    } catch (e) {
      this.converting = false;
      promptAction.showToast({ message: `转码失败: ${(e as Error).message}` });
    }
  }

  private async extractAudio(): Promise<void> {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    const dst: string = task.filePath.replace(/\.[^.]+$/, '.m4a');
    this.converting = true;
    this.convertingPercent = 0;
    this.convertingText = '正在提取音频…';
    try {
      await MediaConverter.extractAudio(task.filePath, dst,
        (dstSize: number, srcSize: number, elapsedMs: number) => {
          const pct: number = srcSize > 0 ? Math.min(99, Math.floor((dstSize / srcSize) * 100)) : 0;
          this.convertingPercent = pct;
          this.convertingText = `提音频中… 已出 ${formatSize(dstSize)} · 用时 ${Math.floor(elapsedMs / 1000)}s`;
        });
      this.convertingPercent = 100;
      this.convertingText = '提取完成';
      promptAction.showToast({ message: `音频已提取：${dst}` });
      setTimeout(() => {
        this.converting = false;
      }, 2000);
    } catch (e) {
      this.converting = false;
      promptAction.showToast({ message: `提取失败: ${(e as Error).message}` });
    }
  }

  private isVideoFile(): boolean {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return false;
    }
    const lower: string = task.fileName.toLowerCase();
    return lower.endsWith('.mp4') || lower.endsWith('.mkv') || lower.endsWith('.ts') ||
      lower.endsWith('.mov') || lower.endsWith('.flv') || lower.endsWith('.webm') ||
      lower.endsWith('.m2ts');
  }

  private openDeleteConfirm(): void {
    const task: DownloadTaskInfo | null = this.task;
    if (!task) {
      return;
    }
    this.showDeleteConfirm = true;
    this.deleteConfirmController = new CustomDialogController({
      builder: DeleteConfirmDialog({
        taskName: task.fileName,
        onConfirm: () => {
          this.closeDeleteConfirm();
          this.engine.deleteTask(task.id).catch(() => {
            // 忽略
          });
          NavStore.pop();
        },
        onDismiss: () => {
          this.showDeleteConfirm = false;
        }
      }),
      alignment: DialogAlignment.Center,
      autoCancel: true,
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      systemMaterial: Theme.materialOrFallback()
    });
    this.deleteConfirmController.open();
  }

  private closeDeleteConfirm(): void {
    this.showDeleteConfirm = false;
    this.deleteConfirmController?.close();
  }

  // ---------------- 渲染 ----------------

  /** r286 A2：短值信息行改 HDS 原生 HdsListItemCard（主文本=标签、后缀文本=值，
   * 透明底嵌在现有“基本信息”卡片里，不另起卡片底色） */
  @Builder
  private infoRow(label: string, value: string) {
    HdsListItemCard({
      textItem: { primaryText: { text: label } },
      suffixItem: new SuffixText({ text: value }),
      cardBackgroundColor: Color.Transparent
    })
  }

  /** 长值行（文件名/保存路径/下载链接）：值要占满整行宽、最多换行 3 行，
   * HdsListItemCard 的后缀槽是给短值用的，放长路径/链接会被截断，保持手写行。 */
  @Builder
  private infoRowWide(label: string, value: string) {
    Row() {
      Text(label).fontSize(14).fontColor(Theme.muted()).width(96)
      Text(value).fontSize(14).fontColor(Theme.text()).layoutWeight(1)
        .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%').padding({ top: 4, bottom: 4 })
  }

  @Builder
  private actionButton(label: string, isDanger: boolean, action: () => void) {
    Button(label).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 16, right: 16 }).height(36).borderRadius(18).fontSize(13)
      .systemMaterial(Theme.material()).backgroundColor(Theme.glass())
      .fontColor(isDanger ? Color.Red : Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
      .onClick(action)
  }

  build() {
    Column() {
      // 顶部栏：标题 + 右侧操作（r290：返回按钮已按用户要求删除，退出走导航侧滑返回）
      Row({ space: 8 }) {
        Text('任务详情').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        if (this.task) {

          if (this.task!.status === TaskStatus.DOWNLOADING) {
            this.actionButton('暂停', false, () => {
              this.togglePause();
            })
          } else if (this.task!.status === TaskStatus.PAUSED || this.task!.status === TaskStatus.QUEUED) {
            this.actionButton('继续', false, () => {
              this.togglePause();
            })
          } else if (this.task!.status === TaskStatus.FAILED) {
            this.actionButton('重试', false, () => {
              this.togglePause();
            })
          } else if (this.task!.status === TaskStatus.COMPLETED) {
            this.actionButton('打开', false, () => {
              this.openFile();
            })
            this.actionButton('导出', false, () => {
              this.exportFile();
            })
          }
          this.actionButton('删除', true, () => {
            this.openDeleteConfirm();
          })
        }
      }.padding({ left: 16, right: 16, top: Math.max(this.topInsetVp, 36) + 12, bottom: 8 }).width('100%')

      if (!this.task) {
        Text('加载中…').fontSize(15).fontColor(Theme.text())
          .layoutWeight(1).textAlign(TextAlign.Center)
      } else {

        Scroll() {
          Column({ space: 12 }) {
            // 基本信息
            Column() {
              Text('基本信息').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                .margin({ bottom: 4 })
              this.infoRowWide('文件名', this.task!.fileName)
              this.infoRow('状态', statusText(this.task!.status))
              this.infoRow('文件大小', this.task!.totalSize > 0 ? formatSize(this.task!.totalSize) : '未知')
              this.infoRow('已下载', `${formatSize(this.task!.downloadedSize)}（${this.progressPercent()}%）`)
              this.infoRow('下载速度', this.task!.status === TaskStatus.DOWNLOADING && this.task!.speed > 0
                ? `${formatSize(this.task!.speed)}/s` : '—')
              this.infoRow('预计剩余', this.etaText())
              this.infoRow('分块大小', this.chunkSize() > 0 ? formatSize(this.chunkSize()) : '—')
              this.infoRow('分块数', this.chunkCount() > 0 ? `${this.chunkCount()} 块` : '—')
              this.infoRow('连接数', `${SettingsStore.getInstance().aria2MaxConnectionPerServer}`)
              this.infoRowWide('保存路径', this.task!.filePath)
              this.infoRowWide('下载链接', maskUrlPassword(this.task!.url))
              Progress({ value: this.progressPercent(), total: 100, type: ProgressType.Linear })
                .width('100%').margin({ top: 8 })
              // 提音频（仅已完成视频任务）：转码进度
              if (this.task!.status === TaskStatus.COMPLETED && this.isVideoFile()) {
                Row({ space: 8 }) {
                  this.actionButton('提音频', false, () => {
                    this.extractAudio();
                  })
                  if (this.converting) {
                    Text(this.convertingText).fontSize(12).fontColor(Theme.muted()).layoutWeight(1)
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }.width('100%').margin({ top: 8 })
                if (this.converting) {
                  Progress({ value: this.convertingPercent, total: 100, type: ProgressType.Linear })
                    .width('100%')
                }
              } else if (this.converting) {
                Text(this.convertingText).fontSize(12).fontColor(Theme.muted())
                Progress({ value: this.convertingPercent, total: 100, type: ProgressType.Linear })
                  .width('100%')
              }
            }.padding(16).width('100%')
            .backgroundColor(Theme.surface()).borderRadius(12)

            // 下载速度折线图
            Column() {
              Row() {
                Text('下载速度').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                  .layoutWeight(1)
                Text(`单位 MB/s · 记录 ${this.speedSamples.length} 条`).fontSize(12).fontColor(Theme.muted())
              }.width('100%')
              Canvas(this.chartCtx)
                .width('100%').height(160)
                .onReady(() => {
                  this.drawSpeedChart();
                })
                .onAreaChange((oldArea: Area, newArea: Area) => {
                  const w: number = vp2px(newArea.width as number);
                  const h: number = vp2px(newArea.height as number);
                  if (w !== this.chartWidthPx || h !== this.chartHeightPx) {
                    this.chartWidthPx = w;
                    this.chartHeightPx = h;
                    this.drawSpeedChart();
                  }
                })
            }.padding(16).width('100%')
            .backgroundColor(Theme.surface()).borderRadius(12)

            // 下载分块网格
            Column() {
              Row() {
                Text('下载分块').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                  .layoutWeight(1)
                Text(this.chunkCount() > 0
                  ? `共 ${this.chunkCount()} 块 · 已完成约 ${this.progressPercent()}%`
                  : '未知大小').fontSize(12).fontColor(Theme.muted())
              }.width('100%')
              if (this.gridCellCount() > 0) {
                Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                  ForEach(this.gridIndices(),
                    (i: number) => {
                      Column()
                        .width(10).height(10).borderRadius(2)
                        .backgroundColor(i < this.gridFilledCount() ? '#007AFF' : (Theme.isDark() ? '#3A3A3C' : '#D1D1D6'))
                        .margin(2)
                    })
                }.width('100%').margin({ top: 8 })
              } else {
                Text('文件大小未知，无法显示分块').fontSize(13).fontColor(Theme.muted())
                  .margin({ top: 8 })
              }
              Text('分块按已下载比例填充（Aria2 不上报逐块状态，近似显示）')
                .fontSize(12).fontColor(Theme.muted()).margin({ top: 8 })
            }.padding(16).width('100%')
            .backgroundColor(Theme.surface()).borderRadius(12)
          }.padding({ left: 16, right: 16, bottom: 24 })
        }.layoutWeight(1).width('100%')
      }
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
