/**
 * r406：多选操作条的弹窗内容（首页 / 文件页共用一个组件，靠 page 参数分桥）。
 * 背景：HdsActionBar 挂不上 systemMaterial（r403 编译器实证拒绝），改走
 * promptAction 自定义弹窗承载（计数 + 三枚圆钮），几何照 r357 定版的操作
 * 条：总宽 306、高 58、计数区 64、钮 48×3、间距 24、两端内距 13（306 =
 * 13 + 64 + 24 + 48×3 + 24×2 + 13）。
 * r407：r406 把材质挂在弹窗选项的 systemMaterial 上，真机盒面完全透明、
 * 没画出来；改挂内容根 Row 自己的胶囊（r365 定案弹窗内组件级
 * systemMaterial 可渲染），弹窗只做无模态透明容器，选项不再带材质。
 * r409：r407 真机胶囊成了不透明的白块，用户拍板要的是和底部导航栏一样
 * 的沉浸光感材质、不要玻璃 + 模糊替代配方。最终形态：材质回弹窗选项级
 * systemMaterial，但用打开处现造的独立新实例（见 HomeTab / FileListView，
 * 不走 Theme.immersive 缓存单例）；内容恢复透明、只留描边勾勒胶囊轮廓。
 * 注：选项 backgroundColor 在 BaseDialogOptions 里不存在（仅另一个重载
 * 的 CustomDialogOptions 有），编译器拒绝，故未加。
 * 桥：计数经 AppStorage 读（首页 homeSelectedCount / homeVisibleCount 由
 * HomeTab 现有 publishBarSelection 发布；文件页 filesBarSelectedCount /
 * filesBarVisibleCount 由 FileListView 发布）；三钮点按先写动作名键、再自增
 * 信号键回宿主页执行现成处理（与标题栏信号桥同款，先写值后发信号）。
 * r414：当前页改走 AppStorage 键 'msBarPage'（见 pageNow）——迷你栏宿主
 * 里 ComponentContent.update 改参与装配/展开动画抢跑会被吞（r413 文件页
 * 计数 0/0 实证），构造参数 page 只作弹窗回退与懒创建兜底。
 * r417：宿主定版改为页内直挂（HomeTab / FileListView 根 Stack 底部，多选
 * 时渲染），迷你栏路线推翻、MainTabs 不再写 'msBarPage'（该键恒空，
 * pageNow 自动回落构造参数）。胶囊表面改回磨砂玻璃配方：Theme.glass()
 * 底色 + backgroundBlurStyle(Thin) + controlBorder 描边（迷你栏时期靠宿主
 * 供底的透明做法作废）；几何定版全宽版：壳 306×58、计数区 64、三钮 48
 * （字形 20）、间隙 24、两端内距 12（内排 12+64+24+48+24+48+24+48+12
 * = 304，壳宽 306 含描边余量）。本文件现状即此版（上一轮 240 缩进版未
 * 落地，几何无需改回，只有内距 13→12、钮字形 24→20 两处微调）。
 * r419：胶囊表面再进一步——删 backgroundColor(glass) 与 backgroundBlurStyle，
 * 换成 backgroundEffect(Theme.glassEffect())：模糊半径、饱和度、亮度、染色、
 * adaptiveColor 按沉浸光感厚度三档标定，玻璃能透出并提鲜底下颜色；几何、
 * 描边、禁用态与桥一律不变。本组件无 systemMaterial，不受「材质接管后
 * backgroundEffect 不生效」的官方限制影响。
 */
import { Theme } from '../services/Theme';

/** ComponentContent 的参数（字段名与内容组件的属性一一对应） */
export interface MsBarParams {
  page: string;
}

@Builder
export function buildMsBarContent(params: MsBarParams) {
  MultiSelectBarContent({ page: params.page })
}

@Component
export struct MultiSelectBarContent {
  /** 'home' = 首页任务多选；'files' = 文件页 / 详细信息页文件多选 */
  page: string = 'home';
  /** r414：当前页的 AppStorage 通道（迷你栏路径）——MainTabs 驱动在展开
   * 前先写 'msBarPage'，本组件响应式读；非空时优先于构造参数 page（参数
   * 只剩弹窗回退路径与懒创建兜底在用）。原 ComponentContent.update 改参
   * 与装配/展开动画抢跑会被吞（r413 文件页计数 0/0），故改走此键。
   * r417：迷你栏路线推翻、MainTabs 不再写此键（恒空），pageNow 恒回落
   * 构造参数；本字段保留无害（页内直挂/弹窗回退都靠参数定页） */
  @StorageProp('msBarPage') msBarPage: string = '';
  @StorageProp('homeSelectedCount') homeSel: number = 0;
  @StorageProp('homeVisibleCount') homeTotal: number = 0;
  @StorageProp('filesBarSelectedCount') filesSel: number = 0;
  @StorageProp('filesBarVisibleCount') filesTotal: number = 0;
  /** 主题变化时自增，逼 build 里的 Theme.* 表达式重算（与 MainTabs 同款） */
  @State themeTick: number = 0;
  private themeListener: () => void = () => {
    this.themeTick++;
  };

  aboutToAppear(): void {
    Theme.onThemeChanged(this.themeListener);
  }

  aboutToDisappear(): void {
    Theme.offThemeChanged(this.themeListener);
  }

  /** r414：有效页——msBarPage 非空用它（迷你栏路径），否则用构造参数
   * page（弹窗回退路径靠参数，不受影响） */
  private pageNow(): string {
    return this.msBarPage.length > 0 ? this.msBarPage : this.page;
  }

  private selNow(): number {
    return this.pageNow() === 'home' ? this.homeSel : this.filesSel;
  }

  private totalNow(): number {
    return this.pageNow() === 'home' ? this.homeTotal : this.filesTotal;
  }

  /** 三钮点按：先写动作名、再自增信号，宿主页 Watch 收到后读名执行 */
  private fire(action: string): void {
    const nameKey: string = this.pageNow() === 'home' ? 'homeMsBarActionName' : 'filesMsBarActionName';
    const signalKey: string = this.pageNow() === 'home' ? 'homeMsBarActionSignal' : 'filesMsBarActionSignal';
    AppStorage.setOrCreate<string>(nameKey, action);
    const n: number = AppStorage.get<number>(signalKey) ?? 0;
    AppStorage.setOrCreate<number>(signalKey, n + 1);
  }

  /** 圆钮（几何与配色照现 HdsActionBar 条观感：48 圆、字形 20、浅色浅灰底、
   * 深色深灰底；禁用态由组件内直读选中数决定，不靠参数传值——原
   * HdsActionBar 的 hasSelection 分支重建就是为了绕开参数不刷新，这里同理直读） */
  @Builder
  private barButton(icon: Resource, tint: string, action: string) {
    Button() {
      SymbolGlyph(icon).fontSize(20).fontColor([tint])
    }.width(48).height(48).borderRadius(24)
    .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
    .enabled(this.selNow() > 0)
    .opacity(this.selNow() > 0 ? 1 : 0.35)
    .onClick(() => {
      this.fire(action);
    })
  }

  build() {
    Row({ space: 24 }) {
      // 计数区（与两页 actionBarCount 同内容：选中 ≥1 蓝勾、未选 muted 空心圆）
      Row({ space: 6 }) {
        if (this.selNow() > 0) {
          SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(20).fontColor(['#007AFF'])
        } else {
          SymbolGlyph($r('sys.symbol.circle')).fontSize(20).fontColor([Theme.muted()])
        }
        Text(`${this.selNow()}/${this.totalNow()}`).fontSize(14).fontColor(Theme.text())
      }.alignItems(VerticalAlign.Center).width(64)
      this.barButton($r('sys.symbol.share'), Theme.text(), 'share')
      this.barButton($r('sys.symbol.square_and_arrow_down'), Theme.text(), 'save')
      this.barButton($r('sys.symbol.trash'), '#FF0000', 'delete')
    }.width(306).height(58).padding({ left: 12, right: 12 })
    .alignItems(VerticalAlign.Center)
    .borderRadius(29)
    .border({ width: 1, color: Theme.controlBorder() })
    // r419：胶囊表面换 backgroundEffect 高级配方（Theme.glassEffect()：
    // 模糊半径/饱和度/亮度/染色/adaptiveColor 按沉浸光感厚度三档标定），
    // 替代 r417 的 glass 半透底 + BlurStyle.Thin 平模糊；描边仍用上面的
    // controlBorder。表达式读 themeTick 使主题/厚度切换时整条重画。本组件
    // 无 systemMaterial，与材质接管不冲突（官方论坛答复：设了 systemMaterial
    // 后 backgroundEffect 才不生效）。
    .backgroundEffect(this.themeTick >= 0 ? Theme.glassEffect() : Theme.glassEffect())
  }
}
