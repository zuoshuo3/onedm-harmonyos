/**
 * 内置图片/动图查看器（r344 新增，r1006 扩 HEIC/HEIF/AVIF 入口，GIF/WebP 动图由 Image 原生逐帧播放，原创实现，与 VideoPlayer r295 同构）。
 * 从文件页 / 首页任务卡打开图片时进来（参数 filePath + fileName），不再走系统
 * PreviewKit 预览——JPG 在系统预览里只出一张通用「?」文档页（文件名/大小/日期），
 * 看不到图本身。黑色沉浸页 + Swiper 左右翻页（队列来自 ImageQueue，入口页写入，
 * 与 PlayerQueue 同规矩），顶栏与 VideoPlayer 同款：左 ✕ 关闭（46×46、
 * xmark_circle_fill）、中间文件名真居中、右侧计数「n / 总」（单张不显示）。
 * - 源：先喂 MediaHelper.toDocumentUri 的文档 URI 形式（与 VideoPlayer 同路——
 *   原始 file:// 路径在真机上读不到公共目录文件，文件页缩略图 r342 已证实渲染
 *   为空）；文档 URI 加载报错则回退原始路径一次（同 VideoPlayer 的回退链），
 *   再报错就留黑页（标题还在，可翻页/关闭，不卡死）。
 * - 缩放手势（每张当前图独立，切页归零）：双指捏合 1–4 倍（相对手势起点倍率
 *   累计），双击在 1 与 2.5 倍之间切换；放大后单指拖动平移（偏移按页面尺寸
 *   松散夹取）。与 Swiper 翻页的仲裁：手势组结构恒定（捏合/平移/双击并行，
 *   避免重渲染中途重建识别器把捏合打断）——平移手势的触发距离随倍率切换：
 *   1 倍时设为 10000（永不触发，翻页全归 Swiper），放大后设为 5 且 Swiper
 *   disableSwipe 锁定，切页时倍率归 1、平移随之失效。
 */
import common from '@ohos.app.ability.common';
import { MediaHelper } from '../services/MediaHelper';
import { NavStore } from '../services/NavStore';
import { ImageQueue, ImageQueueItem } from '../services/ImageQueue';
import { logInfo, logWarn } from '../utils/Logger';

@Component
export struct ImageViewer {
  /** 宿主传入的文件路径（原 router 参数 filePath） */
  @Prop filePathParam: string = '';
  /** 宿主传入的文件名（标题显示用） */
  @Prop fileNameParam: string = '';
  @State filePath: string = '';
  @State fileName: string = '';
  /** 图片队列（aboutToAppear 从 ImageQueue 认领）与当前位置 */
  @State queue: ImageQueueItem[] = [];
  @State queueIndex: number = 0;
  /** 当前图缩放倍率（1–4）与平移偏移（vp）；切页时归零 */
  @State zoomScale: number = 1;
  @State offsetX: number = 0;
  @State offsetY: number = 0;
  /** r1007：源候选推进版本号（候选下标/暂存结果存私有 Map，靠它触发重渲染） */
  @State srcVersion: number = 0;
  /** 每张图的源候选下标（key=filePath） */
  private srcIndex: Map<string, number> = new Map<string, number>();
  /** 每张图暂存沙箱后的路径（key=filePath，''=暂存失败） */
  private staged: Map<string, string> = new Map<string, string>();
  /** 全部候选与暂存都失败的图（显示提示，不留纯黑屏） */
  private failed: Set<string> = new Set<string>();
  /** 状态栏高度（顶栏避让用，与 VideoPlayer 同款） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  /** 捏合开始时的倍率基准（onActionUpdate 的 event.scale 是相对手势起点的累计倍率） */
  private pinchBase: number = 1;
  /** 捏合进行中（平移回调在此期间忽略，避免双指下平移乱入） */
  private pinchActive: boolean = false;
  /** 平移开始时的偏移基准（onActionUpdate 的 offset 是相对手势起点的累计偏移） */
  private panBaseX: number = 0;
  private panBaseY: number = 0;
  /** 页面宽高（根 Stack onAreaChange 量到，平移夹取范围用；未量到时用宽松默认值） */
  private pageW: number = 0;
  private pageH: number = 0;

  aboutToAppear(): void {
    this.filePath = this.filePathParam;
    this.fileName = this.fileNameParam.length > 0 ? this.fileNameParam :
      (this.filePath.split('/').pop() ?? '');
    // 认领入口页写入的队列；认领不到（队列为空/换了入口）就退化为单条（同 VideoPlayer）
    const held: ImageQueueItem[] = ImageQueue.get();
    const idx: number = held.findIndex((it: ImageQueueItem) => it.filePath === this.filePath);
    if (idx >= 0) {
      this.queue = held;
      this.queueIndex = idx;
    } else {
      this.queue = [{ filePath: this.filePath, fileName: this.fileName }];
      this.queueIndex = 0;
    }
    // r1007：队列逐条解析真实路径（存量 filePath 可能指已被收回沙箱的
    // 公共旧路径），解析不到保留原路径走候选链+暂存兜底
    try {
      const filesDir: string = (getContext(this) as common.UIAbilityContext).filesDir;
      this.queue = this.queue.map((it: ImageQueueItem): ImageQueueItem => {
        const resolved: string = MediaHelper.resolveExistingMediaPath(
          it.filePath, it.fileName, filesDir);
        if (resolved.length > 0 && resolved !== it.filePath) {
          return { filePath: resolved, fileName: it.fileName };
        }
        return it;
      });
      this.filePath = this.queue[this.queueIndex].filePath;
    } catch (e) {
      logWarn(`图片队列路径解析失败: ${(e as Error).message}`);
    }
    logInfo(`图片查看器打开: ${this.fileName} path=${this.filePath} queue=${this.queue.length}`);
  }

  /** r1007：图片源候选链，暂存沙箱成功后优先喂暂存路径（GIF 动画保留） */
  private srcFor(item: ImageQueueItem, version: number): string {
    // version 仅作响应式依赖，候选推进后强制 Image 换源
    if (version < 0) { return ''; }
    const stagedPath: string | undefined = this.staged.get(item.filePath);
    if (stagedPath !== undefined && stagedPath.length > 0) {
      return MediaHelper.imageSrcCandidates(stagedPath)[0];
    }
    const cands: string[] = MediaHelper.imageSrcCandidates(item.filePath);
    const idx: number = this.srcIndex.get(item.filePath) ?? 0;
    return cands[Math.min(idx, cands.length - 1)];
  }

  private onImageError(item: ImageQueueItem): void {
    const cands: string[] = MediaHelper.imageSrcCandidates(item.filePath);
    const idx: number = this.srcIndex.get(item.filePath) ?? 0;
    if (idx + 1 < cands.length) {
      this.srcIndex.set(item.filePath, idx + 1);
      this.srcVersion++;
      return;
    }
    if (!this.staged.has(item.filePath)) {
      // 候选全失败：暂存沙箱再喂一次（公共目录 Image 读不到的正解）
      let stagedPath: string = '';
      try {
        stagedPath = MediaHelper.stageImageForViewer(
          getContext(this) as common.UIAbilityContext, item.filePath, item.fileName);
      } catch (e) {
        logWarn(`图片暂存异常: ${item.fileName} ${(e as Error).message}`);
      }
      this.staged.set(item.filePath, stagedPath);
      if (stagedPath.length === 0) {
        this.failed.add(item.filePath);
        logWarn(`图片打不开: ${item.fileName} path=${item.filePath}`);
      }
      this.srcVersion++;
      return;
    }
    if (!this.failed.has(item.filePath)) {
      this.failed.add(item.filePath);
      logWarn(`图片打不开(暂存后仍失败): ${item.fileName} path=${item.filePath}`);
      this.srcVersion++;
    }
  }

  private isCurrent(item: ImageQueueItem): boolean {
    return item.filePath === this.filePath;
  }

  // ---------------- 缩放 / 平移 ----------------

  private resetZoom(): void {
    this.zoomScale = 1;
    this.offsetX = 0;
    this.offsetY = 0;
  }

  /** 设倍率（夹在 [1, 4]）；回到 1 时平移一并归零 */
  private setScale(v: number): void {
    let s: number = v;
    if (s < 1) {
      s = 1;
    }
    if (s > 4) {
      s = 4;
    }
    this.zoomScale = s;
    if (s === 1) {
      this.offsetX = 0;
      this.offsetY = 0;
    } else {
      // r751（审查表 ImageViewer:108 ✅）：倍率变化后按新倍率重新夹取偏移，
      // 防缩小后旧偏移把图片推出可视区
      this.offsetX = this.clampOffset(this.offsetX, this.pageW);
      this.offsetY = this.clampOffset(this.offsetY, this.pageH);
    }
  }

  /** 平移夹取：内容放大后可拖出的范围 + 80vp 宽松余量；未量到页面尺寸时给宽松值 */
  private clampOffset(v: number, span: number): number {
    const base: number = span > 0 ? span : 1000;
    const limit: number = base * (this.zoomScale - 1) / 2 + 80;
    if (v > limit) {
      return limit;
    }
    if (v < -limit) {
      return -limit;
    }
    return v;
  }

  private onSwiperChange(index: number): void {
    if (index < 0 || index >= this.queue.length) {
      return;
    }
    this.queueIndex = index;
    const item: ImageQueueItem = this.queue[index];
    this.filePath = item.filePath;
    this.fileName = item.fileName;
    this.resetZoom();
  }

  // ---------------- 视图 ----------------

  /** 顶栏（与 VideoPlayer.topBar 同款）：左 ✕ 关闭 + 文件名真居中 + 右侧计数 */
  @Builder
  private topBar() {
    Stack() {
      Text(this.fileName)
        .fontSize(16)
        .fontColor(Color.White)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
        .width('100%')
        .padding({ left: 52, right: this.queue.length > 1 ? 68 : 52 })
        .hitTestBehavior(HitTestMode.None)

      Row() {
        Button() {
          SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
            .fontSize(28)
            .fontColor([Color.White])
        }
        .type(ButtonType.Circle)
        .width(46)
        .height(46)
        .backgroundColor(Color.Transparent)
        .onClick(() => {
          NavStore.pop();
        })
        Blank()
        if (this.queue.length > 1) {
          Text(`${this.queueIndex + 1} / ${this.queue.length}`)
            .fontSize(14)
            .fontColor(Color.White)
            .padding({ right: 6 })
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding({
      left: 10,
      right: 10,
      top: Math.max(this.topInsetVp, 24) + 6,
      bottom: 8
    })
    // 顶栏全透明（同 VideoPlayer r300 口径）：控件直接浮在图片上
  }

  /** 单页：一张图占满；当前页带缩放变换与手势，其余页静止原样 */
  @Builder
  private slide(item: ImageQueueItem) {
    Stack() {
      if (this.srcVersion >= 0 && this.failed.has(item.filePath)) {
        Text('图片打不开（文件可能已移动或删除）')
          .fontSize(16)
          .fontColor(Color.White)
          .textAlign(TextAlign.Center)
          .padding({ left: 32, right: 32 })
      }
      Image(this.srcFor(item, this.srcVersion))
        .objectFit(ImageFit.Contain)
        .width('100%')
        .height('100%')
        .draggable(false)
        .scale({
          x: this.isCurrent(item) ? this.zoomScale : 1,
          y: this.isCurrent(item) ? this.zoomScale : 1
        })
        .translate({
          x: this.isCurrent(item) ? this.offsetX : 0,
          y: this.isCurrent(item) ? this.offsetY : 0
        })
        .onError(() => {
          this.onImageError(item);
        })
        .gesture(
          GestureGroup(GestureMode.Parallel,
            PinchGesture({ fingers: 2, distance: 5 })
              .onActionStart(() => {
                if (!this.isCurrent(item)) {
                  return;
                }
                this.pinchActive = true;
                this.pinchBase = this.zoomScale;
              })
              .onActionUpdate((event: GestureEvent) => {
                if (!this.isCurrent(item)) {
                  return;
                }
                this.setScale(this.pinchBase * event.scale);
              })
              .onActionEnd(() => {
                this.pinchActive = false;
              })
              .onActionCancel(() => {
                this.pinchActive = false;
              }),
            PanGesture({
              fingers: 1,
              direction: PanDirection.All,
              // 1 倍时距离设满：平移永不触发、翻页全归 Swiper；放大后 5 起拖
              distance: this.zoomScale > 1 ? 5 : 10000
            })
              .onActionStart(() => {
                this.panBaseX = this.offsetX;
                this.panBaseY = this.offsetY;
              })
              .onActionUpdate((event: GestureEvent) => {
                if (!this.isCurrent(item) || this.pinchActive || this.zoomScale <= 1) {
                  return;
                }
                this.offsetX = this.clampOffset(this.panBaseX + event.offsetX, this.pageW);
                this.offsetY = this.clampOffset(this.panBaseY + event.offsetY, this.pageH);
              }),
            TapGesture({ count: 2, fingers: 1 })
              .onAction(() => {
                if (!this.isCurrent(item)) {
                  return;
                }
                if (this.zoomScale > 1) {
                  this.resetZoom();
                } else {
                  this.zoomScale = 2.5;
                }
              })
          )
        )
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack() {
      Swiper() {
        ForEach(this.queue, (item: ImageQueueItem) => {
          this.slide(item);
        }, (item: ImageQueueItem) => item.filePath)
      }
      .index(this.queueIndex)
      .loop(false)
      .indicator(false)
      // 放大时锁翻页（平移优先）；1 倍时放行（且平移手势距离设满不抢）
      .disableSwipe(this.zoomScale > 1)
      .width('100%')
      .height('100%')
      .onChange((index: number) => {
        this.onSwiperChange(index);
      })

      // 覆盖层：只有顶栏（无底栏）；整体触摸穿透，✕ 作为子节点照常可点（同 VideoPlayer）
      Column() {
        this.topBar()
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.Transparent)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
    .onAreaChange((oldValue: Area, newValue: Area) => {
      this.pageW = typeof newValue.width === 'number' ? newValue.width as number : 0;
      this.pageH = typeof newValue.height === 'number' ? newValue.height as number : 0;
    })
  }
}
