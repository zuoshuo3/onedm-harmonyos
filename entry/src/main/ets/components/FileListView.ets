/**
 * 文件列表共享组件（r254 布局改版新增）。
 * 文件页与“详细信息”视图共用：搜索框、筛选芯片、文件卡片、多选模式、
 * 底部悬浮操作条（分享 / 另存为 / 删除）、文件详情弹窗、长按菜单、下载配置弹窗。
 * 只读下载目录、不改下载引擎；删除文件时若对应下载任务，一并删任务记录。
 */
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard';
import fs from '@ohos.file.fs';
import display from '@ohos.display';
import common from '@ohos.app.ability.common';
import { systemShare } from '@kit.ShareKit';
import { filePreview } from '@kit.PreviewKit';
import { fileManagerService } from '@kit.FileManagerServiceKit';
import { HdsActionBar, ActionBarButton, ActionBarStyle } from '@kit.UIDesignKit';
import { NavStore } from '../services/NavStore';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';
import { ImageQueue, ImageQueueItem } from '../services/ImageQueue';
import { LengthMetrics, ColorMetrics } from '@ohos.arkui.node';
import uniformTypeDescriptor from '@ohos.data.uniformTypeDescriptor';
import { Theme } from '../services/Theme';
import { GlassDialog } from '../components/GlassDialog';
import { FileLister, ListedFile, FileKind, FileKindCounts } from '../utils/FileLister';
import { DownloadEngine } from '../services/DownloadEngine';
import { MediaHelper } from '../services/MediaHelper';
import { SettingsStore } from '../services/SettingsStore';
import { formatSize, maskUrlPassword } from '../utils/UrlUtils';

export interface FileListViewOptions {
  /** 底部操作条离底部的距离（vp）：文件页要避开底部页签栏，详细信息页不用 */
  bottomOffset?: number;
  /** 点卡片后的默认行为：'detailsPage'（文件页→详细信息视图）或 'dialog'（详细信息视图内→详情弹窗） */
  tapMode?: string;
}

/** r282：文件名 → UTD（ShareKit 分享记录与系统文件图标都用它）；按扩展名查，认不出时用通用文件类型 */
function utdOfFileName(fileName: string): string {
  const dot: number = fileName.lastIndexOf('.');
  const ext: string = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
  if (ext.length > 0) {
    try {
      return uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(ext);
    } catch (e) {
      // 落到通用文件类型
    }
  }
  return uniformTypeDescriptor.UniformDataType.FILE;
}

/** r270：卡片在屏幕上的位置（长按菜单定位用） */
interface ItemArea {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** r270：菜单弹出偏移（相对屏幕左上角，单位 vp） */
interface MenuOffset {
  dx: number;
  dy: number;
}

@Component
export struct FileListView {
  @Link multiSelect: boolean;
  @Link selectedPaths: string[];
  /** r254：父页面（文件页/详细信息页）发来的全选信号：selectAllSignal 自增触发 */
  @Prop @Watch('onSelectAllSignal') selectAllSignal: number = 0;
  /** r254：父页面发来的删除信号：自增触发删除确认弹窗 */
  @Prop @Watch('onDeleteSignal') deleteSignal: number = 0;
  /** r254：当前可见列表是否已全选（回写给父页面，顶部“全选 / 取消全选”按钮用） */
  @Link allSelected: boolean;
  @State files: ListedFile[] = [];
  /** r304：筛选芯片计数不再存 @State 快照（r264 的快照在真机上仍会停在 0 与列表脱节），
   * 改为 build() 内由 this.files 现算（FileLister.countByKind），与列表单一数据源、同帧一致 */
  @State filter: string = 'all';
  @State keyword: string = '';
  @State loading: boolean = true;
  /** r277：长按菜单位置补偿用（Immersive 写进 AppStorage 的顶部安全区高度，与 HomeTab/Settings 同款读法） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  bottomOffset: number = 100;
  tapMode: string = 'detailsPage';
  /** r254：初始筛选（详细信息页带入文件页当时的筛选，如 'video'） */
  @Prop initialFilter: string = 'all';
  private engine: DownloadEngine = DownloadEngine.getInstance();
  private menuController: CustomDialogController | null = null;
  private detailsController: CustomDialogController | null = null;
  private configController: CustomDialogController | null = null;
  private confirmController: CustomDialogController | null = null;
  /** r282：系统文件图标缓存（key = UTD，同类型共用一张）；取不到时卡片回退原类型字形 */
  @State fileIcons: Record<string, string | Resource> = {};
  /** r282：图标已请求过的 UTD（含失败的），避免每次刷新重复请求 */
  private iconRequested: Set<string> = new Set<string>();
  @State menuFile: ListedFile | null = null;
  @State detailsFile: ListedFile | null = null;
  @State configFile: ListedFile | null = null;
  @State configFileName: string = '';
  @State configUrl: string = '';

  aboutToAppear(): void {
    this.filter = this.initialFilter;
    this.refresh();
  }

  /** 列出文件（可见时刷新：切页签回来、从详细信息页返回都会重新列） */
  private onVisibleChange(visible: boolean): void {
    if (visible) {
      this.refresh();
    }
  }

  async refresh(): Promise<void> {
    // r261：把 context 传给 FileLister，让文件页同时列沙箱下载目录（下载默认落点）
    // 与公共下载目录（导出副本）；拿不到 context 时按原行为只列公共目录
    let ctx: common.UIAbilityContext | undefined = undefined;
    try {
      ctx = getContext(this) as common.UIAbilityContext;
    } catch (e) {
      // 拿不到 context 就只列公共目录
    }
    const list: ListedFile[] = await FileLister.listDownloadDir(ctx);
    this.files = list;
    this.loading = false;
    this.loadFileIcons(list);
    // 删掉的文件不再选中
    const alive: Set<string> = new Set<string>();
    for (const f of list) {
      alive.add(f.path);
    }
    this.selectedPaths = this.selectedPaths.filter((p: string) => alive.has(p));
    this.allSelected = this.isAllSelected();
  }

  private visibleFiles(): ListedFile[] {
    return FileLister.filter(this.files, this.filter, this.keyword);
  }

  private isSelected(path: string): boolean {
    return this.selectedPaths.includes(path);
  }

  private toggleSelect(path: string): void {
    if (this.isSelected(path)) {
      this.selectedPaths = this.selectedPaths.filter((p: string) => p !== path);
    } else {
      this.selectedPaths = [...this.selectedPaths, path];
    }
    this.allSelected = this.isAllSelected();
  }

  private selectAll(): void {
    this.selectedPaths = this.visibleFiles().map((f: ListedFile) => f.path);
    this.allSelected = this.isAllSelected();
  }

  private clearSelection(): void {
    this.selectedPaths = [];
    this.allSelected = false;
  }

  private isAllSelected(): boolean {
    const vis: ListedFile[] = this.visibleFiles();
    return vis.length > 0 && vis.every((f: ListedFile) => this.isSelected(f.path));
  }

  /**
   * 父页面全选信号到了：按当前是否已全选切换。
   * r264 根因：原来读父页面传来的 selectAllWant，但 selectAllSignal 与 selectAllWant 是两个 @Prop，
   * 父页面同帧改两个值时 @Watch 回调里读到的 selectAllWant 还是旧值——第一次点全选走到清空分支（什么都不做），
   * 第二次点时 selectAllWant 才追上新值，全选才生效，所以必须双击。现按子组件自己的 isAllSelected() 切换，
   * 单次点击即生效；selectAllWant 已删。
   */
  private onSelectAllSignal(): void {
    if (this.selectAllSignal <= 0) {
      return;
    }
    if (this.isAllSelected()) {
      this.clearSelection();
    } else {
      this.selectAll();
    }
  }

  /** 父页面删除信号到了：弹删除确认（选中的文件为空时不做事，父页面也会把按钮置灰） */
  private onDeleteSignal(): void {
    if (this.deleteSignal <= 0 || this.selectedPaths.length === 0) {
      return;
    }
    this.openDeleteSelectedConfirm();
  }

  /** 文件名是否命中当前搜索（命中时文件名显示蓝色） */
  private isMatched(file: ListedFile): boolean {
    const kw: string = this.keyword.trim().toLowerCase();
    return kw.length > 0 && file.name.toLowerCase().includes(kw);
  }

  /** 点卡片：多选模式下勾选；详情弹窗形态（FileDetails 页内嵌）开详情弹窗；
   * r302：文件页形态改为直接打开文件（与首页任务卡 r294 同规则——视频进内置播放器、
   * 其余走预览/系统打开），不再先进 FileDetails 页 */
  private onCardTap(file: ListedFile): void {
    if (this.multiSelect) {
      this.toggleSelect(file.path);
      return;
    }
    if (this.tapMode === 'dialog') {
      this.openDetailsDialog(file);
      return;
    }
    this.openFile(file);
  }

  /** 打开文件：r282 先试 PreviewKit 系统快速预览（可预览就在应用内打开），否则走原来的系统应用打开 */
  private async openFile(file: ListedFile): Promise<void> {
    // r295：视频改走内置播放器（长按快进/快退、横竖屏），其余文件保持原路
    if (MediaHelper.isVideoFile(file.name)) {
      // r296：给播放器写队列——当前显示（筛选后）列表里的视频文件，按显示顺序
      const queue: PlayerQueueItem[] = this.visibleFiles()
        .filter((f: ListedFile) => MediaHelper.isVideoFile(f.name))
        .map((f: ListedFile): PlayerQueueItem => {
          const item: PlayerQueueItem = { filePath: f.path, fileName: f.name };
          return item;
        });
      PlayerQueue.set(queue);
      NavStore.push('VideoPlayer', { filePath: file.path, fileName: file.name });
      return;
    }
    // r344：图片改走内置查看器（系统 PreviewKit 对 JPG 只出通用文档页、看不到图）；
    // 队列与视频同规矩——当前显示（筛选后）列表里的图片文件，按显示顺序，可左右翻页
    if (MediaHelper.isImageFile(file.name)) {
      const imgQueue: ImageQueueItem[] = this.visibleFiles()
        .filter((f: ListedFile) => MediaHelper.isImageFile(f.name))
        .map((f: ListedFile): ImageQueueItem => {
          const item: ImageQueueItem = { filePath: f.path, fileName: f.name };
          return item;
        });
      ImageQueue.set(imgQueue);
      NavStore.push('ImageViewer', { filePath: file.path, fileName: file.name });
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const uri: string = MediaHelper.toDocumentUri(file.path);
    try {
      const can: boolean = await filePreview.canPreview(ctx, uri);
      if (can) {
        await filePreview.openPreview(ctx, { title: file.name, uri: uri, mimeType: MediaHelper.mimeOf(file.name) });
        return;
      }
    } catch (e) {
      // 预览不可用，落到原来的打开方式
    }
    const ok: boolean = await MediaHelper.openPublicFile(ctx, file.path, file.name);
    if (!ok) {
      promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
    }
  }

  /** 文件对应的原始下载链接（按文件名找任务） */
  private sourceUrlOf(file: ListedFile): string {
    const task = this.engine.getAllTasks().find((t) => t.fileName === file.name);
    return task ? task.url : '';
  }

  // ---------------- 详情弹窗 ----------------

  private openDetailsDialog(file: ListedFile): void {
    this.detailsFile = file;
    this.detailsController?.close();
    this.detailsController = new CustomDialogController({
      builder: GlassDialog({
        contentBuilder: () => {
          this.detailsDialogContent();
        },
        onDismiss: () => {
          this.detailsFile = null;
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
    this.detailsController.open();
  }

  @Builder
  private detailsDialogContent() {
    if (this.detailsFile) {
    Column({ space: 12 }) {
      Text('详细信息').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
      Column({ space: 8 }) {
        Text(`文件名：${this.detailsFile!.name}`).fontSize(15).fontColor(Theme.text())
        Text(`文件大小：${formatSize(this.detailsFile!.size)}`).fontSize(15).fontColor(Theme.text())
        Text(`文件类型：${this.detailsFile!.kindLabel}`).fontSize(15).fontColor(Theme.text())
        Text(`链接：${this.sourceUrlOf(this.detailsFile!).length > 0 ? maskUrlPassword(this.sourceUrlOf(this.detailsFile!)) : '（无原始下载链接）'}`)
          .fontSize(14).fontColor(Theme.muted()).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).width('100%')
      Row() {
        Button('复制路径').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
          .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor('#007AFF').backgroundBlurStyle(BlurStyle.Thin)
          .onClick(() => {
            this.copyPath(this.detailsFile!);
            this.detailsController?.close();
          })
        // r290：「关闭」已按用户要求删除（与「取消」同属关闭类），关弹窗走点外侧/侧滑（autoCancel: true）
      }.width('100%').justifyContent(FlexAlign.SpaceAround)
    }.padding(20).width('84%')
    }
  }

  private copyPath(file: ListedFile): void {
    try {
      const pb = pasteboard.getSystemPasteboard();
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, file.path);
      pb.setData(data);
      promptAction.showToast({ message: '路径已复制' });
    } catch (e) {
      promptAction.showToast({ message: '复制失败' });
    }
  }

  // ---------------- 长按菜单 ----------------

  /** r270：长按菜单定位用——各文件卡片的屏幕位置（onAreaChange 实测，key 为文件路径） */
  private fileItemAreas: Map<string, ItemArea> = new Map();

  /** r270：Area 里的坐标/尺寸（Length）转 vp 数字 */
  private areaNum(v: Length | undefined): number {
    return typeof v === 'number' ? v : 0;
  }

  /** r270：文件长按菜单的估算高度（vp）：4 项 × 48 + 分隔线 + 上下内边距 16（r292：文件名头已删，原 +28 去掉） */
  private fileMenuHeight(): number {
    // r335：长按菜单加「删除」成 5 项，项数同步（5 项 × 48 + 4 条分隔线 + 上下 padding 16），贴卡/翻转判定口径不变
    return 5 * 48 + 4 * 1 + 16;
  }

  /** r270：菜单弹出位置——左对齐卡片左缘、贴卡片下方；下方放不下改贴卡片上方；钳住不超屏 */
  private menuOffsetFor(area: ItemArea, menuH: number): MenuOffset {
    const MENU_W: number = 240;
    const GAP: number = 8;
    let sw: number = 366;
    let sh: number = 1000;
    try {
      const disp = display.getDefaultDisplaySync();
      if (disp.densityPixels > 0) {
        sw = disp.width / disp.densityPixels;
        sh = disp.height / disp.densityPixels;
      }
    } catch (e) {
      // 取不到屏幕尺寸就用默认值钳住
    }
    let dx: number = area.x;
    if (dx + MENU_W > sw - 8) {
      dx = sw - MENU_W - 8;
    }
    if (dx < 8) {
      dx = 8;
    }
    // r277：customStyle:false 时弹窗显示区排除顶部安全区，offset 原点比卡片的
    // 窗口坐标少 topInsetVp；锚点 y 与屏高先一起换算到弹窗坐标系再算，下贴/上翻
    // 的判断与最终 offset 用同一套坐标（判断结果与换算前等价）。
    const anchorY: number = area.y - this.topInsetVp;
    const limitH: number = sh - this.topInsetVp;
    let dy: number = anchorY + area.h + GAP;
    if (dy + menuH > limitH - 8) {
      dy = anchorY - menuH - GAP;
    }
    if (dy < 8) {
      dy = 8;
    }
    return { dx: dx, dy: dy };
  }

  private openMenu(file: ListedFile): void {
    this.menuFile = file;
    this.menuController?.close();
    // r270：弹窗位置——左对齐卡片左缘、贴卡片下方（照奇妙下载）；拿不到卡片位置时退回居中
    const area = this.fileItemAreas.get(file.path);
    let alignment: DialogAlignment = DialogAlignment.Center;
    let offset: Offset = { dx: 0, dy: 0 };
    if (area) {
      const pos = this.menuOffsetFor(area, this.fileMenuHeight());
      alignment = DialogAlignment.TopStart;
      offset = { dx: pos.dx, dy: pos.dy };
    }
    this.menuController = new CustomDialogController({
      builder: GlassDialog({
        alignStart: alignment === DialogAlignment.TopStart,
        contentBuilder: () => {
          this.menuContent();
        },
        onDismiss: () => {
          this.menuFile = null;
        }
      }),
      alignment: alignment,
      offset: offset,
      autoCancel: true,
      // r278：显式给窗口宽 240（= 内容卡宽）。SDK 文档：customStyle:false 且未设
      // 宽高时窗口宽按栅格自适应（约 334），卡片右边会挂一块空玻璃；设了宽按宽渲染。
      width: 240,
      // r277：customStyle 必须为 false，系统背板（沉浸光感）才会渲染；r275 改
      // true 后菜单全透明。位置靠 alignStart + menuOffsetFor 的 topInsetVp 补偿。
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      systemMaterial: Theme.materialOrFallback()
    });
    this.menuController.open();
  }

  @Builder
  private menuContent() {
    if (this.menuFile) {
    Column() {
      Button('多选').width('100%').height(48).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).onClick(() => {
          this.menuController?.close();
          this.multiSelect = true;
          this.toggleSelect(this.menuFile!.path);
        })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)').margin({ left: 24, right: 24 })
      Button('详细信息').width('100%').height(48).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).onClick(() => {
          this.menuController?.close();
          // r343：与首页长按菜单同逻辑——一击直达文件详情弹窗。此前文件页签下先
          // push 'FileDetails' 中转列表页、要再长按一次点第二次「详细信息」才到
          // 真详情（用户报障），故去掉 tapMode 分支，两处入口统一走 openDetailsDialog。
          this.openDetailsDialog(this.menuFile!);
        })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)').margin({ left: 24, right: 24 })
      Button('复制路径').width('100%').height(48).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).onClick(() => {
          this.menuController?.close();
          this.copyPath(this.menuFile!);
        })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)').margin({ left: 24, right: 24 })
      Button('下载').width('100%').height(48).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).onClick(() => {
          this.menuController?.close();
          this.openDownloadConfig(this.menuFile!);
        })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)').margin({ left: 24, right: 24 })
      // r335：第五项「删除」（用户指定，加在「下载」下面）：样式照首页长按菜单
      // 「删除任务」一项——宽 100%、高 48、字号 16、透明底。r337：字色改红
      // Color.Red（用户 22:33 定，与删除确认弹窗的删除钮同款红；r335 的黑字口径
      // 作废）。点击关菜单后把选中集合设为仅该
      // 文件、走现有多选删除确认入口 openDeleteSelectedConfirm → deleteSelected
      // 全流程（任务文件引擎删 + 相册同步、散文件回收站/删除 + 相册同步，确认弹窗
      // 即 r333 的取消/删除双按钮款）；长按菜单只在非多选时弹出，不会冲掉进行中的多选。
      Button('删除').width('100%').height(48).fontSize(16).fontColor(Color.Red)
        .backgroundColor(Color.Transparent).onClick(() => {
          this.menuController?.close();
          this.selectedPaths = [this.menuFile!.path];
          this.openDeleteSelectedConfirm();
        })
    }.padding({ top: 8, bottom: 8 }).width(240)
    }
  }

  // ---------------- 下载配置弹窗 ----------------

  /** 打开下载配置：没有原始链接就提示，不开弹窗 */
  private openDownloadConfig(file: ListedFile): void {
    const url: string = this.sourceUrlOf(file);
    if (url.length === 0) {
      promptAction.showToast({ message: '找不到原始下载链接，无法重新下载' });
      return;
    }
    this.configFile = file;
    this.configFileName = file.name;
    this.configUrl = url;
    this.configController?.close();
    this.configController = new CustomDialogController({
      builder: GlassDialog({
        contentBuilder: () => {
          this.downloadConfigContent();
        },
        onDismiss: () => {
          this.configFile = null;
        }
      }),
      alignment: DialogAlignment.Bottom,
      autoCancel: true,
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      systemMaterial: Theme.materialOrFallback()
    });
    this.configController.open();
  }

  @Builder
  private downloadConfigContent() {
    if (this.configFile) {
    Column({ space: 12 }) {
      Row() {
        Text('下载配置').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        // r290：标题栏 ✕ 已按用户要求删除，关弹窗走点外侧/侧滑（本弹窗 autoCancel: true）
      }.width('100%')
      Column({ space: 8 }) {
        Text('文件信息').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        Text('文件名').fontSize(14).fontColor(Theme.muted())
        TextInput({ text: this.configFileName }).height(44).borderRadius(12).padding({ left: 12, right: 12 })
          .backgroundColor(Theme.isDark() ? '#262629' : '#F2F3F5').fontColor(Theme.text())
          .onChange((v: string) => {
            this.configFileName = v;
          })
        Row() {
          Text('文件大小').fontSize(14).fontColor(Theme.muted()).layoutWeight(1)
          Text(formatSize(this.configFile!.size)).fontSize(14).fontColor(Theme.text())
        }
        Row() {
          Text('断点续传').fontSize(14).fontColor(Theme.muted()).layoutWeight(1)
          Text('支持').fontSize(14).fontColor('#007AFF')
        }
        Row() {
          Text('内容类型').fontSize(14).fontColor(Theme.muted()).layoutWeight(1)
          Text(FileLister.contentTypeOf(this.configFile!.ext)).fontSize(14).fontColor(Theme.text())
        }
      }.alignItems(HorizontalAlign.Start).width('100%')
        .padding(12).backgroundColor(Theme.surface()).borderRadius(12)
      Column({ space: 8 }) {
        Text('下载配置').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        Row() {
          Text(`分片大小：${SettingsStore.getInstance().aria2MinSplitSizeMB}MB`).fontSize(14).fontColor(Theme.text())
        }
      }.alignItems(HorizontalAlign.Start).width('100%')
        .padding(12).backgroundColor(Theme.surface()).borderRadius(12)
      Button('立即下载').width('100%').height(48).borderRadius(24).fontSize(16)
        .backgroundColor('#007AFF').fontColor(Color.White)
        .onClick(() => {
          this.confirmDownloadConfig();
        })
    }.padding(20).width('100%')
    }
  }

  private async confirmDownloadConfig(): Promise<void> {
    const file: ListedFile | null = this.configFile;
    const url: string = this.configUrl;
    const name: string = this.configFileName.trim();
    if (!file || url.length === 0 || name.length === 0) {
      return;
    }
    this.configController?.close();
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const task = await this.engine.addTask(url, name, undefined, undefined,
        undefined, undefined, undefined, undefined, ctx);
      promptAction.showToast({ message: '已开始下载' });
      this.engine.startTask(task.id).catch(() => {
        // 忽略
      });
    } catch (e) {
      promptAction.showToast({ message: `新建下载失败: ${(e as Error).message}` });
    }
  }

  // ---------------- 底部操作条（分享 / 另存为 / 删除） ----------------

  /** 分享选中的文件（r282：ShareKit 系统分享面板，原手拼 sendData Want 已换掉；失败时提示；
   * r346：组装选中文件后转调 shareFiles 核心，本函数行为不变） */
  private async shareSelected(): Promise<void> {
    if (this.selectedPaths.length === 0) {
      return;
    }
    const files: ListedFile[] = [];
    for (const p of this.selectedPaths) {
      const f: ListedFile | undefined = this.files.find((x: ListedFile) => x.path === p);
      if (f) {
        files.push(f);
      }
    }
    await this.shareFiles(files);
  }

  /**
   * r346：分享核心（shareSelected 与文件行左滑单文件分享共用）：按给定文件组
   * SharedRecord 并调起 ShareKit 面板——多条 BATCH、单条 SINGLE、失败 toast
   * 「分享失败」，与 r282 起 shareSelected 的原实现逐字一致。
   */
  private async shareFiles(files: ListedFile[]): Promise<void> {
    if (files.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const records: systemShare.SharedRecord[] = [];
    for (const f of files) {
      records.push({
        utd: utdOfFileName(f.name),
        uri: MediaHelper.toDocumentUri(f.path),
        title: f.name
      });
    }
    if (records.length === 0) {
      return;
    }
    try {
      const data: systemShare.SharedData = new systemShare.SharedData(records[0]);
      for (let i = 1; i < records.length; i++) {
        data.addRecord(records[i]);
      }
      const controller: systemShare.ShareController = new systemShare.ShareController(data);
      await controller.show(ctx, {
        selectionMode: records.length > 1 ? systemShare.SelectionMode.BATCH : systemShare.SelectionMode.SINGLE
      });
    } catch (e) {
      promptAction.showToast({ message: '分享失败' });
    }
  }

  /** 另存为：逐个用保存选择器另存（每个文件弹一次选择器） */
  private async saveAsSelected(): Promise<void> {
    if (this.selectedPaths.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    let done: number = 0;
    for (const p of this.selectedPaths) {
      const f: ListedFile | undefined = this.files.find((x: ListedFile) => x.path === p);
      if (!f) {
        continue;
      }
      const savedUri: string = await MediaHelper.exportViaSavePicker(ctx, f.path, f.name);
      if (savedUri.length > 0) {
        done++;
      }
    }
    promptAction.showToast({ message: done > 0 ? `已另存 ${done} 个文件` : '另存未完成' });
  }

  @Builder
  private deleteSelectedConfirmContent(n: number) {
    Column({ space: 12 }) {
      Text('删除文件').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
      Text(`确定要删除选中的 ${n} 个文件吗？`).fontSize(15).fontColor(Theme.text())
      Row() {
        Button('取消').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
          .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
          .onClick(() => {
            this.confirmController?.close();
          })
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
          .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Color.Red).backgroundBlurStyle(BlurStyle.Thin)
          .onClick(() => {
            this.confirmController?.close();
            this.deleteSelected();
          })
      }.width('100%').justifyContent(FlexAlign.SpaceAround)
    }.padding(20).width('84%')
  }

  /** 删除选中：先确认；对应下载任务的一并删任务记录 */
  private openDeleteSelectedConfirm(): void {
    if (this.selectedPaths.length === 0) {
      return;
    }
    const n: number = this.selectedPaths.length;
    this.confirmController?.close();
    this.confirmController = new CustomDialogController({
      builder: GlassDialog({
        contentBuilder: () => {
          this.deleteSelectedConfirmContent(n);
        },
        onDismiss: () => {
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
    this.confirmController.open();
  }

  private async deleteSelected(): Promise<void> {
    const paths: string[] = this.selectedPaths.slice();
    for (const p of paths) {
      const f: ListedFile | undefined = this.files.find((x: ListedFile) => x.path === p);
      if (!f) {
        continue;
      }
      const file: ListedFile = f;
      // r367：任务匹配改按完整路径（原按 fileName 同名匹配是文件页删文件、
      // 首页已完成列表不实时同步的根因：文件名不是身份键——同名任务可有多
      // 条（不同目录/子文件夹）、磁盘名与记录名也可能漂移（外部改名等），
      // 按名 find 不是找不到对应任务（走散文件分支只删文件、任务记录残留，
      // 首页内存列表无从得知）就是找错任务。路径是全应用统一的身份键：
      // FileLister 的任务兜底按 t.filePath 补入、相册副本映射按源路径登记，
      // 且列表条目路径与 task.filePath 同为「目录 + / + 文件名」拼法。
      // 命中后走引擎既有 deleteTask（与首页删任务同一 API）：删记录 + 删
      // 磁盘文件 + emitRemoved，首页的 removeListener 随即把卡片拿掉。
      const task = this.engine.getAllTasks().find((t) => t.filePath === file.path);
      if (task) {
        // 有对应任务：删任务记录（引擎会一并删磁盘文件）
        await this.engine.deleteTask(task.id).catch(() => {
          // 忽略
        });
      } else {
        // r282：无对应任务的散文件优先移进系统回收站（FileManagerServiceKit.deleteToTrash，可恢复）；
        // API 不适用（如沙箱路径的 URI 形式不被接受）时回退原来的永久删除
        try {
          await fileManagerService.deleteToTrash(MediaHelper.toDocumentUri(p));
        } catch (e) {
          try {
            await fs.unlink(p);
          } catch (e2) {
            // 忽略
          }
        }
      }
    }
    // r332：删掉的文件若登记过相册副本（r330），一并同步删除（无映射的路径自动跳过）
    await MediaHelper.deleteGalleryCopies(paths, getContext(this) as common.UIAbilityContext).catch(() => {
      // MediaHelper 内部已兜底，这里只是防 Promise 漏网
    });
    this.clearSelection();
    this.multiSelect = false;
    await this.refresh();
    promptAction.showToast({ message: `已删除 ${paths.length} 个文件` });
  }

  // ---------------- 渲染 ----------------

  @Builder
  private chip(label: string, key: string) {
    // r323：计数不在 build 里算好作参数传入——真机截图（r320）证明参数式 @Builder 的
    // 基本类型参数不随重渲染更新（列表与操作条计数都已是 1，芯片还停在 0；与 r287 记的
    // @Param 数组替换不传导同类）。改照 actionBarCount 的直读法：标签表达式里调
    // chipCount()，其内部读 this.files（经 kindCounts），使 files 成为本 builder 的
    // 追踪依赖，files 变化即重算（@Builder 函数体不能写语句，故走方法调用表达式）。
    Button(`${label}(${this.chipCount(key)})`).height(36).padding({ left: 16, right: 16 }).borderRadius(18).fontSize(14)
      .backgroundColor((this.filter === key) ? '#007AFF' : (Theme.isDark() ? '#262629' : '#E9E9EB'))
      .fontColor((this.filter === key) ? Color.White : Theme.text())
      .onClick(() => {
        this.filter = key;
      })
  }

  /** r282：为列表里非图片文件的类型预取系统图标（FileManagerServiceKit.getFileIcon，按 UTD 缓存一份） */
  private loadFileIcons(list: ListedFile[]): void {
    const utds: Set<string> = new Set<string>();
    for (const f of list) {
      if (f.kind === FileKind.PHOTO) {
        continue;
      }
      utds.add(utdOfFileName(f.name));
    }
    utds.forEach((utd: string) => {
      if (this.iconRequested.has(utd)) {
        return;
      }
      this.iconRequested.add(utd);
      fileManagerService.getFileIcon(utd).then((icon: string | Resource) => {
        // 返回值是 Resource 或 base64 字符串：字符串补成 data URI 供 Image 显示；空字符串视为没取到
        let src: string | Resource | undefined = undefined;
        if (typeof icon === 'string') {
          if (icon.length > 0) {
            src = icon.startsWith('data:') ? icon : `data:image/png;base64,${icon}`;
          }
        } else {
          src = icon;
        }
        if (src !== undefined) {
          const next: Record<string, string | Resource> = {};
          for (const k of Object.keys(this.fileIcons)) {
            next[k] = this.fileIcons[k];
          }
          next[utd] = src;
          this.fileIcons = next;
        }
      }).catch(() => {
        // 取不到系统图标：卡片回退原类型字形，不再重试
      });
    });
  }

  /** r282：系统文件图标的底框（图标经参数传入并在内部判空，绕开 @Builder 不能写局部变量的限制） */
  @Builder
  private sysIconBox(icon: string | Resource | undefined) {
    if (icon !== undefined) {
      Stack() {
        Row().width(56).height(56).borderRadius(12)
          .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
        Image(icon).width(36).height(36).objectFit(ImageFit.Contain)
      }.width(56).height(56)
    }
  }

  /** r342：类型符号砖（照片/视频共用，与首页任务卡的视频砖同款处理）：
   * 浅灰圆角砖 + 居中蓝色填充符号；符号 32 ≈ 砖 56 的六成（同参考图比例） */
  @Builder
  private kindTile(symbol: Resource) {
    Stack() {
      Row().width(56).height(56).borderRadius(12)
        .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
      SymbolGlyph(symbol).fontSize(32).fontColor(['#007AFF'])
    }.width(56).height(56)
  }

  @Builder
  private fileIcon(file: ListedFile) {
    if (file.kind === FileKind.PHOTO) {
      // r342：图片改官方填充图片符号 picture_fill（SDK 符号表核实存在；HM Symbol
      // 里图片叫 picture 不叫 photo）。原缩略图 Image(file://…) 在真机渲染为空、
      // 行首只剩空白（用户圈出），且该分支连底砖都没有——改与视频同款符号砖，
      // 不再走真图缩略。
      this.kindTile($r('sys.symbol.picture_fill'))
    } else if (file.kind === FileKind.VIDEO) {
      // r342：视频改官方 video_fill（与首页任务卡同款），且判定抢在系统图标分支
      // 之前——r282 的 getFileIcon 给视频类型的是通用「未知文件」占位图（用户
      // 圈出），原来的 '▶' 文字字形回退永远轮不到；文字字形一并换掉。
      this.kindTile($r('sys.symbol.video_fill'))
    } else if (this.fileIcons[utdOfFileName(file.name)] !== undefined) {
      // r282：系统文件图标（按类型取的官方图标）
      this.sysIconBox(this.fileIcons[utdOfFileName(file.name)])
    } else if (file.kind === FileKind.AUDIO) {
      Stack() {
        Row().width(56).height(56).borderRadius(12)
          .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
        Text('♫').fontSize(22).fontColor('#007AFF')
      }.width(56).height(56)
    } else {
      Stack() {
        Row().width(56).height(56).borderRadius(12)
          .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
        // 其他文件用文档图标（r267：'▤' 与 '▣' 同属几何形字符，系统字体缺字形会显示为空框，改用官方 Symbol doc_plaintext_fill；doc_fill 在 API 26 SDK 里不存在）
        SymbolGlyph($r('sys.symbol.doc_plaintext_fill')).fontSize(22).fontColor([Theme.muted()])
      }.width(56).height(56)
    }
  }

  /** r305：选择圈与首页 HomeTab 任务卡逐字同构（官方 SymbolGlyph 24px：选中蓝
   * checkmark_circle_fill / 未选 muted 空心 circle），替代手拼蓝盘 + 文字 ✓——
   * 用户对比指两页的勾不一样（大小/勾形/圈线都不同） */
  @Builder
  private selectCircle(selected: boolean) {
    if (selected) {
      SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(24).fontColor(['#007AFF'])
    } else {
      SymbolGlyph($r('sys.symbol.circle')).fontSize(24).fontColor([Theme.muted()])
    }
  }

  /** r304：计数主按钮内容与首页 HomeTab.actionBarCount 逐字同构（蓝勾 checkmark_circle_fill
   * 20px + “已选/可见”文本，两态同式），替代 r285 的 ✓/○ 文本字形——用户对比录屏指两页效果不一样
   * r306：图标跟随选中态与首页同改——未选 muted 空心圆、选中 ≥1 蓝勾（经 r287 分支重建换图） */
  @Builder
  private actionBarCount() {
    Row({ space: 6 }) {
      if (this.selectedPaths.length > 0) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(20).fontColor(['#007AFF'])
      } else {
        SymbolGlyph($r('sys.symbol.circle')).fontSize(20).fontColor([Theme.muted()])
      }
      Text(`${this.selectedPaths.length}/${this.visibleFiles().length}`)
        .fontSize(14).fontColor(Theme.text())
      // r372：同 HomeTab——计数行宽钉死 64 = primaryButtonBuilderWidth 声明值
      // （组件按自然宽布局、按声明宽算背板；“0/2”自然宽实测约 44，不钉宽则右侧
      // 空出约 20、两端不对齐）。详见 HomeTab.actionBarCount 的 r372 注。
    }.alignItems(VerticalAlign.Center).width(64)
  }

  /** r287：操作条本体（三钮 enabled 由参数带入）。actionBarStyle 的 backgroundBlurStyle
   * 用组件自带选项对齐全应用的 Thin 模糊；描边 + 玻璃底由 build 里的外壳 Row 承担
   * （组件声明里没有 border / 背板底色选项）。
   * r289：同 HomeTab，组件会把外壳横向撑满、纵向虚高，故显式定尺寸：.width(296) 按
   * HomeTab 真机实测的组件几何推导（左内距 9 + 计数文本宽约 42（“✓ 0/2”，另留约 15
   * 给位数增长）+ innerSpace 约 30 + 圆钮 48×3 + 钮间距 24×2 + 右内距 9 ≈ 282，再放
   * 约 14 余量取 296）；actionBarStyle.height 56 + margin 0 去纵向虚高（同 HomeTab）。
   * r342：同 HomeTab，用户否掉 r335 整宽方案，改回按内容定宽、整条居中（方案 B）。
   * 本页 endButtons 恒为 3 个（分享/另存为/删除；只切 enabled、钮数不变，定宽
   * 不会裁钮），宽按 r289 实测几何：左内距 9 + 计数约 57（文本约 42 + 位数增长
   * 约 15）+ innerSpace 约 30 + 圆钮 48×3 + 钮间距 24×2 + 右内距 9 ≈ 282，
   * 再放约 14 余量取 296（与 r289–r334 同配置取值一致）。
   * 壳宽 = 组件宽 + 描边 1×2 = 298（见 build 处 r342 注）。其余参数不动。
   * r357：同 HomeTab——用户红圈 r356 真机图（本页与首页同病）：计数在胶囊
   * 左缘被切一半、删除钮右侧大段空玻璃悬出。根因是 primaryButtonBuilderWidth
   * 传 110 而计数实宽只有约 48～64，组件按 110 算出的背板宽出约 46vp、居中
   * 溢出组件框，壳 clip 后左右失衡。修法与首页逐项同值：实宽 64、
   * startSpace / endSpace 对称钉 12、innerSpace 钉 24，背板 = 12 + 64 + 24 +
   * 48×3 + 24×2 + 12 = 304，组件 .width 同步 304、壳 306×58（见 build 处
   * r357 注）。按钮/回调/enabled 分支不动。 */
  @Builder
  private actionBarWithSelection(hasSelection: boolean) {
    HdsActionBar({
      isExpand: true,
      $isExpand: (_v: boolean) => {
      },
      actionBarStyle: new ActionBarStyle({
        backgroundBlurStyle: BlurStyle.Thin,
        height: LengthMetrics.vp(56),
        margin: LengthMetrics.vp(0),
        startSpace: LengthMetrics.vp(12),
        endSpace: LengthMetrics.vp(12),
        innerSpace: LengthMetrics.vp(24)
      }),
      primaryButtonBuilder: () => {
        this.actionBarCount();
      },
      // r304：96 → 110 与首页同值（计数区改同构后内容为图标 20 + 间距 6 + 文本，与首页实测同宽；
      // 组件总宽 .width(296) 不变，r289 推导的约 14 余量吸收差值，且该宽在展开态并不按满宽布局）
      // r357：110 → 64 改传计数实宽（见上方 r357 注），上方 r304 注的取值自此作废
      primaryButtonBuilderWidth: LengthMetrics.vp(64),
      endButtons: [
        new ActionBarButton({
          baseIcon: $r('sys.symbol.share'),
          enabled: hasSelection,
          accessibilityText: '分享',
          hoverTips: '分享',
          onClick: () => {
            this.shareSelected();
          }
        }),
        new ActionBarButton({
          baseIcon: $r('sys.symbol.square_and_arrow_down'),
          enabled: hasSelection,
          accessibilityText: '另存为',
          hoverTips: '另存为',
          onClick: () => {
            this.saveAsSelected();
          }
        }),
        new ActionBarButton({
          baseIcon: $r('sys.symbol.trash'),
          iconFillColor: ColorMetrics.rgba(255, 0, 0, 1),
          enabled: hasSelection,
          accessibilityText: '删除',
          hoverTips: '删除',
          onClick: () => {
            this.openDeleteSelectedConfirm();
          }
        })
      ]
    }).width(304)
  }

  /** r287：按“有无选中”分支渲染操作条（同 HomeTab）：r285 时 endButtons 在 build 里
   * 现算现传，@ComponentV2 对 @Param 对象数组的替换不保证传导到组件内部按钮状态；
   * 分支翻转时整条 bar 销毁重建，三钮 enabled 在创建时即为正确值。 */
  @Builder
  private multiSelectActionBar() {
    if (this.selectedPaths.length > 0) {
      this.actionBarWithSelection(true);
    } else {
      this.actionBarWithSelection(false);
    }
  }

  /** r348：左滑单钮（用户对照奇妙下载文件页截图更正 r346 的矩形色块：改为
   * 圆形纯图标钮——白色 Symbol 居中、无文字标签）
   * r350：按奇妙下载截图实测改小——直径 56 → 43、字形 24 → 20
   * （钮距 space 同步 12 → 14，见 fileSwipeEndActions；右距 8 不变）
   * r352：end 行加左内边距 16（原只有右 8）——真机截图里首圆（绿）几乎贴住
   * 卡片右缘/尾随文件夹钮，用户报「靠太近了」；首页同改（见 HomeTab） */
  @Builder
  private swipeCircleButton(bgColor: string, icon: Resource, onTap: () => void) {
    Column() {
      SymbolGlyph(icon).fontSize(20).fontColor([Color.White])
    }.width(43).height(43).borderRadius(21.5)
    .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
    .backgroundColor(bgColor).onClick(onTap)
  }

  /**
   * r346 建、r348 改形：文件行左滑露出的三钮（绿分享 / 蓝详细信息 / 红删除，
   * 左→右照奇妙下载文件页截图）：分享走 shareFiles 单文件（与多选分享同一
   * ShareKit 核心）、详情走 openDetailsDialog、删除照 r335 长按菜单「删除」
   * 的单文件口径（selectedPaths 设为仅该文件 → openDeleteSelectedConfirm
   * 确认全流程）。r348 形态改圆钮：三圆等距（r350 改 space 14）浮于行右、纵向居中，
   * 不再贴齐成色块；多选时 ListItem 的 swipeAction 传空对象 {} 不启用
   * （挂载处判断，同首页 r268）。
   */
  @Builder
  private fileSwipeEndActions(file: ListedFile) {
    Row({ space: 14 }) {
      this.swipeCircleButton('#34C759', $r('sys.symbol.share'), () => {
        this.shareFiles([file]);
      })
      this.swipeCircleButton('#007AFF', $r('sys.symbol.info_circle_fill'), () => {
        this.openDetailsDialog(file);
      })
      this.swipeCircleButton('#FF0000', $r('sys.symbol.trash_fill'), () => {
        this.selectedPaths = [file.path];
        this.openDeleteSelectedConfirm();
      })
    }.height('100%').alignItems(VerticalAlign.Center).padding({ left: 16, right: 8 })
  }

  /** r304：芯片计数现算——与下方列表同读 this.files（单一数据源），
   * 替代 r264 的 @State 快照（快照在真机上会停在 0 与列表脱节）。
   * r323：调用点改在 chip() builder 内部（参数式传值在真机上不刷新，见 chip 处注释） */
  private kindCounts(): FileKindCounts {
    return FileLister.countByKind(this.files);
  }

  /** r323：单个芯片的计数（chip() builder 内表达式调用，见 chip 处注释） */
  private chipCount(key: string): number {
    const counts: FileKindCounts = this.kindCounts();
    if (key === 'all') {
      return counts.all;
    }
    if (key === 'video') {
      return counts.video;
    }
    if (key === 'photo') {
      return counts.photo;
    }
    return counts.audio;
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        // 搜索框（文件名过滤，带清除 ✕）
        Row({ space: 8 }) {
          TextInput({ placeholder: '搜索文件名', text: this.keyword }).height(40).borderRadius(20)
            .padding({ left: 16, right: 12 }).layoutWeight(1)
            .backgroundColor(Theme.isDark() ? '#262629' : '#F2F3F5')
            .placeholderColor('#8E8E93').fontColor(Theme.text())
            .onChange((value: string) => {
              this.keyword = value;
            })
          if (this.keyword.length > 0) {
            Button('✕').border({ width: 1, color: Theme.controlBorder() }).width(36).height(36).borderRadius(18).fontSize(14)
              .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
              .onClick(() => {
                this.keyword = '';
              })
          }
        }.padding({ left: 16, right: 16, top: 8, bottom: 8 }).width('100%')

        // 筛选芯片（带数量）
        Row({ space: 8 }) {
          this.chip('全部', 'all')
          this.chip('视频', 'video')
          this.chip('照片', 'photo')
          this.chip('音频', 'audio')
        }.padding({ left: 16, right: 16, bottom: 8 }).width('100%')

        // 文件列表
        if (this.loading) {
          Text('加载中…').textAlign(TextAlign.Center).layoutWeight(1).fontColor(Theme.text())
        } else if (this.visibleFiles().length === 0) {
          Text(this.files.length === 0 ? '还没有文件，去下载点东西吧' : '没有匹配的文件')
            .textAlign(TextAlign.Center).layoutWeight(1).padding(24).fontColor(Theme.text())
        } else {
          List({ space: 8 }) {
            // r304：key 必须带上选中态与搜索命中态——ForEach 按 key 缓存条目视图，key 只用 path 时
            // selectedPaths / keyword 变化不会重跑条目构建，全选后卡片的选择圈停在空心（真机录屏证实，
            // 计数条靠 r287 的分支重建才对得上）；key 随状态变，条目即按新状态重建
            ForEach(this.visibleFiles(), (file: ListedFile) => {
              ListItem() {
                Row({ space: 12 }) {
                  this.fileIcon(file)
                  Column({ space: 4 }) {
                    Text(file.name).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                      .fontSize(15)
                      .fontColor(this.isMatched(file) ? '#007AFF' : Theme.text())
                    Text(formatSize(file.size)).fontSize(13).fontColor(Theme.muted())
                  }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                  if (this.multiSelect) {
                    this.selectCircle(this.isSelected(file.path))
                  } else {
                    // 文件夹/打开图标（r267：'▣' 在系统字体里缺字形显示为空框，改用官方 Symbol folder_fill）
                    Button() {
                      SymbolGlyph($r('sys.symbol.folder_fill')).fontSize(18).fontColor([Theme.text()])
                    }.border({ width: 1, color: Theme.controlBorder() }).width(40).height(40).borderRadius(20)
                      .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin)
                      .onClick(() => {
                        this.openFile(file);
                      })
                  }
                }
                .padding(12)
                .backgroundColor(Theme.surface())
                .borderRadius(12)
                .onClick(() => {
                  this.onCardTap(file);
                })
                .gesture(LongPressGesture({ repeat: false }).onAction(() => {
                  if (!this.multiSelect) {
                    this.openMenu(file);
                  }
                }))
                // r270：记卡片屏幕位置，长按菜单贴卡片下方弹出
                .onAreaChange((oldArea: Area, newArea: Area) => {
                  this.fileItemAreas.set(file.path, {
                    x: this.areaNum(newArea.globalPosition.x),
                    y: this.areaNum(newArea.globalPosition.y),
                    w: this.areaNum(newArea.width),
                    h: this.areaNum(newArea.height)
                  });
                })
              }
              // r346 建、r348 改圆钮：文件行左滑三钮（分享/详细信息/删除，见
              // fileSwipeEndActions）——ListItem 原生 .swipeAction（首页 r268
              // 同款写法），多选时传 {} 不启用
              .swipeAction(this.multiSelect ? {} : { end: { builder: () => { this.fileSwipeEndActions(file); } } })
            }, (file: ListedFile) => file.path + '|' + (this.isSelected(file.path) ? '1' : '0') + '|' + (this.isMatched(file) ? '1' : '0'))
          }.layoutWeight(1).padding({ left: 16, right: 16 })
          // r347：同 HomeTab，文件列表也开弹性越界（Spring + alwaysEnabled，
          // 内容不足一屏时也能跟手滑出、松手弹回，照奇妙下载录屏手感）
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
      }.width('100%').height('100%')

      // r285：底部悬浮操作条改用 HDS 原生 HdsActionBar（A3，替代手拼玻璃条）：
      // 组件按钮只有图标没有文字槽位——选中数走 primaryButtonBuilder 自定义主按钮区
      // （宽度须显式传，否则背板宽度不对），分享 / 另存为 / 删除走 endButtons 图标圆钮，
      // 原文字标签保留在 accessibilityText / hoverTips；回调与三钮置灰条件（未选中全置灰）
      // 与手拼版完全一致，删除仍走 openDeleteSelectedConfirm 确认流程。
      // isExpand 恒 true 且 $isExpand 吞掉收起请求，保证操作钮在多选期间常驻可见。
      // r287：组件自带背板在真机上几乎不可见（无描边、无玻璃感）——声明里没有
      // border / 背板底色选项，故外包一层贴合内容的玻璃胶囊壳（同 HomeTab）：
      // controlBorder 1vp 描边 + Theme.glass() 底 + Thin 背景模糊 + 大圆角成药丸形；
      // 组件自身模糊已在 actionBarStyle 里对齐 Thin，两层同强度不双影。
      // Stack 的 Bottom 对齐（底居中）与距底 bottomOffset（文件页 104）不变。
      // r289：胶囊尺寸由 actionBarWithSelection 里给组件的显式宽/高决定（见彼处
      // 注释），本壳 Row 贴合组件，右侧不再留空玻璃。
      // r323：同 HomeTab——真机截图实测壳本身 296 宽居中没问题（35..333vp），溢出的是
      // 组件内部背板（画得比组件框宽且右偏，白药丸探出壳外并越过屏幕右缘）。壳改显式
      // 定尺寸（组件 296×56 + 描边 1×2 = 298×58）+ clip(true) 裁掉背板超出部分；
      // 四个钮在真机上都落在框内（垃圾桶盘右缘距壳右缘约 30vp），裁剪不伤可点内容。
      // r342：同首页，用户否掉 r335 整宽对齐，改方案 B 按内容定宽、整条居中：
      // 壳改显式定尺寸（组件 296×56 + 描边 1×2 = 298×58，即 r323 的定尺寸 +
      // clip 写法）、外层 Row 去掉左右 24 padding 改 justifyContent 居中；
      // 距底 bottomOffset（104）与描边/材质不变。组件同步改定宽 296
      // （见 actionBarWithSelection 的 r342 注）。
      // r357：壳宽随背板修正 298 → 306（组件 304 + 描边 1×2），高 58、clip、
      // 描边、材质、距底 bottomOffset 与居中方式不变（根因与推导见
      // actionBarWithSelection 的 r357 注）。首页同改。
      if (this.multiSelect) {
        Row() {
          Row() {
            this.multiSelectActionBar()
          }
          .width(306).height(58).clip(true)
          .border({ width: 1, color: Theme.controlBorder() })
          .backgroundColor(Theme.glass())
          .backgroundBlurStyle(BlurStyle.Thin)
          .systemMaterial(Theme.material())
          .borderRadius(100)
        }.width('100%').justifyContent(FlexAlign.Center).margin({ bottom: this.bottomOffset })
      }
    }.width('100%').layoutWeight(1)
    .onVisibleAreaChange([0.5], (visible: boolean) => {
      this.onVisibleChange(visible);
    })
  }
}
