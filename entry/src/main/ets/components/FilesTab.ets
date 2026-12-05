/**
 * 文件页签（r254 布局改版新增）。
 * 主体是共用的文件列表（搜索框、筛选芯片、文件卡片、多选模式、底部悬浮
 * 操作条）。文件本身的操作（打开/分享/另存为/删除）都在 FileListView 里。
 * r405：原页内标题行（「文件」标题 + 多选/全选按钮）整行删去，搬进
 * MainTabs 的 Home 目标页托管标题栏（filesBarTitleRow）——内容区的组件级
 * systemMaterial 在本机不渲染（r403pre 实证），托管标题栏里才出沉浸光感
 * 材质。本页只保留状态本体：多选/已选/全选经 AppStorage 发布给标题栏
 * 镜像，标题栏的两个计数信号（进多选 / 全选切换）经 @Watch 在此消费。
 */
import { Theme } from '../services/Theme';
import { FILES_BAR_BOTTOM_HEIGHT } from '../services/TabScrollers';
import { FileListView } from '../components/FileListView';

@Component
export struct FilesTab {
  /** r404：底部避让高度（与 MainTabs 同键同默认值）——多选操作条下移到页签栏
   * 原位时，传给 FileListView 的 bottomOffset 与页签栏 barBottomMargin 同式 */
  @StorageProp('bottomInsetVp') bottomInsetVp: number = 20;
  /** r422：顶部安全区高度——算宿主标题栏总高传给 FileListView 作
   * barTopInset（见 MainTabs r422 注：标题栏关组件安全区后，文件页体靠
   * 这段占位避开标题栏）。r427：栏总高 = 本值 + HDS 标题行 56 + 文件
   * bottomBuilder 高 FILES_BAR_BOTTOM_HEIGHT（搜索 + 筛选两行已搬进
   * 标题栏 bottomBuilder，见 build 处传参注） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** r291：变化时同步 AppStorage 'filesMultiSelect'，供 MainTabs.onBackPress 判断返回手势是否先退出多选 */
  @Watch('onMultiSelectChanged') @State multiSelect: boolean = false;
  /** r405：变化时发布 AppStorage 'filesSelectedCount'，供 MainTabs 标题栏镜像渲染「已选 N 个」 */
  @Watch('onSelectedPathsChanged') @State selectedPaths: string[] = [];
  /** r291：退出多选信号（MainTabs.onBackPress 在多选时自增 'filesMultiExit' 并消费返回手势，本页收到后退出多选） */
  @StorageProp('filesMultiExit') @Watch('onFilesMultiExitSignal') filesMultiExit: number = 0;
  /** r343：切页签退出多选信号（MainTabs 在 HdsTabs.onChange 真切换时自增 'multiSelectExitSignal'，本页收到后退出多选） */
  @StorageProp('multiSelectExitSignal') @Watch('onTabSwitchMultiExitSignal') multiSelectExitSignal: number = 0;
  /** r405：标题栏「多选」钮信号（MainTabs.filesBarTitleRow 点按时自增 'filesMultiEnterSignal'，本页收到后进多选） */
  @StorageProp('filesMultiEnterSignal') @Watch('onFilesMultiEnterSignal') filesMultiEnterSignal: number = 0;
  /** r405：标题栏全选钮信号（MainTabs.filesBarTitleRow 点按时自增 'filesSelectAllSignal'，本页收到后转调 selectAllSignal） */
  @StorageProp('filesSelectAllSignal') @Watch('onFilesSelectAllSignal') filesSelectAllSignal: number = 0;
  /** 当前可见列表是否已全选（FileListView 回写，顶部按钮在“全选 / 取消全选”之间切换用）
   * r405：变化时发布 AppStorage 'filesAllSelected'，供 MainTabs 标题栏镜像定钮文案 */
  @Watch('onAllSelectedChanged') @State allSelected: boolean = false;
  /** 发给 FileListView 的全选信号：自增触发（r264：子组件按自己的 isAllSelected() 切换，不再传 selectAllWant——两个 @Prop 同帧更新时 @Watch 读到旧值导致双击才生效）
   * r405：自增点除原页内钮（已随标题行搬走）外，新增标题栏信号转调（onFilesSelectAllSignal） */
  @State selectAllSignal: number = 0;

  aboutToAppear(): void {
    AppStorage.setOrCreate<boolean>('filesMultiSelect', this.multiSelect);
    AppStorage.setOrCreate<number>('filesSelectedCount', this.selectedPaths.length);
    AppStorage.setOrCreate<boolean>('filesAllSelected', this.allSelected);
  }

  /** r291：多选状态变化时发布到 AppStorage（MainTabs.onBackPress 据此决定返回手势先退出多选；r404 起 MainTabs 另有镜像据此校准页签栏显隐） */
  private onMultiSelectChanged(): void {
    AppStorage.setOrCreate<boolean>('filesMultiSelect', this.multiSelect);
  }

  /** r405：已选计数变化时发布到 AppStorage（MainTabs 标题栏「已选 N 个」镜像） */
  private onSelectedPathsChanged(): void {
    AppStorage.setOrCreate<number>('filesSelectedCount', this.selectedPaths.length);
  }

  /** r405：全选标记变化时发布到 AppStorage（MainTabs 标题栏全选钮文案镜像） */
  private onAllSelectedChanged(): void {
    AppStorage.setOrCreate<boolean>('filesAllSelected', this.allSelected);
  }

  /** r405：标题栏「多选」钮信号到了：进多选（与原页内多选钮 onClick 逐项一致：开模式 + 复位全选标记） */
  private onFilesMultiEnterSignal(): void {
    if (this.filesMultiEnterSignal <= 0) {
      return;
    }
    this.multiSelect = true;
    this.allSelected = false;
  }

  /** r405：标题栏全选钮信号到了：转调原 selectAllSignal 路径（FileListView 按自身 isAllSelected() 切换，r264 机制不动） */
  private onFilesSelectAllSignal(): void {
    if (this.filesSelectAllSignal <= 0) {
      return;
    }
    this.selectAllSignal++;
  }

  /** r291：收到 MainTabs 转来的退出信号且正在多选时退出（逻辑与原顶栏「取消」onClick 一致） */
  private onFilesMultiExitSignal(): void {
    if (this.multiSelect) {
      this.multiSelect = false;
      this.selectedPaths = [];
      this.allSelected = false;
    }
  }

  /** r343：切页签时退出多选（清理与 onFilesMultiExitSignal 一致：关模式 + 清选中集 + 复位全选标记） */
  private onTabSwitchMultiExitSignal(): void {
    if (this.multiSelect) {
      this.multiSelect = false;
      this.selectedPaths = [];
      this.allSelected = false;
    }
  }

  build() {
    Column() {
      // r405：标题行已搬进 MainTabs 托管标题栏（见文件头注），本页根列
      // 直接以 FileListView 为首子；内容顶部由目标页组件安全区排布在
      // 标题栏预留下方（与首页页签同理），不再自带顶部 padding 补偿
      // r422：组件安全区已关（见 MainTabs r422 注），顶部改由传给
      // FileListView 的 barTopInset 占位承担（见上）
      FileListView({
        multiSelect: $multiSelect,
        selectedPaths: $selectedPaths,
        allSelected: $allSelected,
        selectAllSignal: this.selectAllSignal,
        // r404：104 → 页签栏同式 max(bottomInsetVp, 28) + 8——多选时页签栏隐藏
        // （MainTabs 控制器 hide/show 动画），操作条下移到页签栏原位置
        bottomOffset: Math.max(this.bottomInsetVp, 28) + 8,
        // r422：宿主标题栏总高（状态栏避让 + 标题行 56）
        // r427：再加文件 bottomBuilder 高（搜索 + 筛选两行在栏内，
        // FILES_BAR_BOTTOM_HEIGHT 与 MainTabs 声明高同源一数）
        barTopInset: this.topInsetVp + 56 + FILES_BAR_BOTTOM_HEIGHT,
        tapMode: 'detailsPage'
      })
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
