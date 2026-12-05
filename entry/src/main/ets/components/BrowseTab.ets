/**
 * 浏览页签（r254 布局改版新增）。
 * 首页：Search 大 logo（蓝圆 + 紫月牙 + "Search"，S 紫色其余按主题色）+“搜索全网资源”
 * 搜索框 + 历史记录 / 我的收藏两个按钮；右上角 ⋮ 菜单里有“无痕模式”。
 * 点搜索框提交后按现有设置解析输入（网址直开、关键词走默认搜索引擎），进现有 BrowserLite。
 * 无痕模式走现有浏览器 incognito 能力（带参 incognito=1，不改默认设置，不记历史）。
 */
import { Theme } from '../services/Theme';
import { NavStore } from '../services/NavStore';
import { SettingsStore } from '../services/SettingsStore';
import { GlassDialog } from '../components/GlassDialog';

@Component
export struct BrowseTab {
  /** 顶部安全区高度（vp）：沉浸式下顶栏避让状态栏用，照抄 BrowserLite 同款写法 */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  @State query: string = '';
  private menuController: CustomDialogController | null = null;

  /** 提交搜索：空输入进浏览器首页；否则按设置解析（网址直开 / 关键词走搜索引擎） */
  private goSearch(): void {
    const text: string = this.query.trim();
    if (text.length === 0) {
      NavStore.push('BrowserLite');
      return;
    }
    const url: string = SettingsStore.getInstance().resolveAddressInput(text);
    NavStore.push('BrowserLite', { url: url });
  }

  /** 右上角 ⋮ 菜单：无痕模式 / 设置 */
  private openMenu(): void {
    this.menuController?.close();
    this.menuController = new CustomDialogController({
      builder: GlassDialog({
        contentBuilder: () => {
          this.menuContent();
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
    this.menuController.open();
  }

  @Builder
  private menuContent() {
    Column({ space: 10 }) {
      Button('无痕模式').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
        .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        .onClick(() => {
          this.menuController?.close();
          NavStore.push('BrowserLite', { incognito: '1' });
        })
      Button('设置').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(15)
        .systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        .onClick(() => {
          this.menuController?.close();
          NavStore.push('Settings');
        })
    }.padding(20).width('84%')
  }

  build() {
    Column() {
      // 顶部栏：右上角 ⋮
      Row() {
        Blank()
        Button() {
          SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(18).fontColor([Theme.text()])
        }.border({ width: 1, color: Theme.controlBorder() }).width(40).height(40).borderRadius(20)
        // r454：本页是页签内容区、不在系统材质生效范围，且 systemMaterial 一挂会把
        // backgroundColor / backgroundBlurStyle / border 一并压失效（r431 定案），
        // 故内容区按钮只走玻璃配方（glass 底 + Thin 模糊 + 描边），不再挂 systemMaterial
        .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin)
        .onClick(() => {
          this.openMenu();
        })
      }.padding({ left: 16, right: 16, top: Math.max(this.topInsetVp, 36) + 12, bottom: 4 }).width('100%')

      Column({ space: 20 }) {
        // Search 大 logo：蓝圆 + 紫月牙 + "Search"（S 紫色，其余按主题色）
        Row({ space: 6 }) {
          Circle({ width: 34, height: 34 }).fill('#007AFF')
          SymbolGlyph($r('sys.symbol.moon_fill')).fontSize(30).fontColor(['#9334E6'])
          Row() {
            Text('S').fontSize(30).fontWeight(FontWeight.Bold).fontColor('#9334E6')
            Text('earch').fontSize(30).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          }
        }.alignItems(VerticalAlign.Center)

        // “搜索全网资源”搜索框
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([Theme.muted()])
          TextInput({ placeholder: '搜索全网资源', text: this.query })
            .layoutWeight(1).height(44).backgroundColor(Color.Transparent).border({ width: 0 })
            .fontColor(Theme.text()).placeholderColor(Theme.muted())
            .onChange((v: string) => {
              this.query = v;
            })
            .onSubmit(() => {
              this.goSearch();
            })
          Button('搜索').padding({ left: 16, right: 16 }).height(36).borderRadius(18).fontSize(14)
            .backgroundColor('rgba(0, 122, 255, 0.12)').fontColor('#007AFF')
            .onClick(() => {
              this.goSearch();
            })
        }.padding({ left: 16, right: 8 }).margin({ left: 24, right: 24 })
        // r454：外壳由平实底色改玻璃配方（与本页按钮同口径）；内「搜索」钮的蓝身份色不动
        .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin)
        .border({ width: 1, color: Theme.controlBorder() }).borderRadius(22)

        // 历史记录 / 我的收藏
        Row({ space: 12 }) {
          Button('历史记录').border({ width: 1, color: Theme.controlBorder() }).layoutWeight(1).height(44).borderRadius(22).fontSize(15)
            // r454：同 ⋮ 钮——撤 systemMaterial，只留玻璃配方（见上方 r454 注）
            .backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
            .onClick(() => {
              NavStore.push('History');
            })
          Button('我的收藏').border({ width: 1, color: Theme.controlBorder() }).layoutWeight(1).height(44).borderRadius(22).fontSize(15)
            // r454：同 ⋮ 钮——撤 systemMaterial，只留玻璃配方（见上方 r454 注）
            .backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
            .onClick(() => {
              NavStore.push('Bookmarks');
            })
        }.padding({ left: 24, right: 24 }).width('100%')
      }.layoutWeight(1).justifyContent(FlexAlign.Center).width('100%')
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
