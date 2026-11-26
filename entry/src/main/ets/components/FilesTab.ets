/**
 * 文件页签（r254 布局改版新增）。
 * 顶部“文件”大标题 + 右侧多选/搜索；下方是共用的文件列表（搜索框、筛选芯片、
 * 文件卡片、多选模式、底部悬浮操作条）。文件本身的操作（打开/分享/另存为/删除）
 * 都在 FileListView 里。
 */
import { Theme } from '../services/Theme';
import { FileListView } from '../components/FileListView';

@Component
export struct FilesTab {
  /** 顶部安全区高度（vp）：沉浸式下顶栏避让状态栏用，照抄 BrowserLite 同款写法 */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** r291：变化时同步 AppStorage 'filesMultiSelect'，供 MainTabs.onBackPress 判断返回手势是否先退出多选 */
  @Watch('onMultiSelectChanged') @State multiSelect: boolean = false;
  @State selectedPaths: string[] = [];
  /** r291：退出多选信号（MainTabs.onBackPress 在多选时自增 'filesMultiExit' 并消费返回手势，本页收到后退出多选） */
  @StorageProp('filesMultiExit') @Watch('onFilesMultiExitSignal') filesMultiExit: number = 0;
  /** r343：切页签退出多选信号（MainTabs 在 HdsTabs.onChange 真切换时自增 'multiSelectExitSignal'，本页收到后退出多选） */
  @StorageProp('multiSelectExitSignal') @Watch('onTabSwitchMultiExitSignal') multiSelectExitSignal: number = 0;
  /** 当前可见列表是否已全选（FileListView 回写，顶部按钮在“全选 / 取消全选”之间切换用） */
  @State allSelected: boolean = false;
  /** 发给 FileListView 的全选信号：自增触发（r264：子组件按自己的 isAllSelected() 切换，不再传 selectAllWant——两个 @Prop 同帧更新时 @Watch 读到旧值导致双击才生效） */
  @State selectAllSignal: number = 0;

  aboutToAppear(): void {
    AppStorage.setOrCreate<boolean>('filesMultiSelect', this.multiSelect);
  }

  /** r291：多选状态变化时发布到 AppStorage（MainTabs.onBackPress 据此决定返回手势先退出多选） */
  private onMultiSelectChanged(): void {
    AppStorage.setOrCreate<boolean>('filesMultiSelect', this.multiSelect);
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
      // 顶部栏：标题在左，多选按钮在右
      Row({ space: 8 }) {
        Text('文件').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        if (this.multiSelect) {
          Button(this.allSelected ? '取消全选' : '全选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40)
            .borderRadius(20).fontSize(13)
            .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
            .onClick(() => {
              this.selectAllSignal++;
            })
          // r290：顶栏「取消」已按用户要求删除（与首页 r287 同口径）；
          // r291：退出多选统一走返回手势（MainTabs.onBackPress 经 AppStorage
          // 'filesMultiExit' 信号通知本页，见 onFilesMultiExitSignal）
        } else {
          Button('多选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40)
            .borderRadius(20).fontSize(13)
            .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
            .onClick(() => {
              this.multiSelect = true;
              this.allSelected = false;
            })
        }
      }.padding({ left: 16, right: 16, top: Math.max(this.topInsetVp, 36) + 12, bottom: 4 }).width('100%')

      FileListView({
        multiSelect: $multiSelect,
        selectedPaths: $selectedPaths,
        allSelected: $allSelected,
        selectAllSignal: this.selectAllSignal,
        bottomOffset: 104,
        tapMode: 'detailsPage'
      })
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
