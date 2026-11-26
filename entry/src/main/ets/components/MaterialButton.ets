/**
 * MaterialButton.ets
 * r205：磨砂玻璃按钮组件（参照 HarmonyX 的 MaterialButton 做法）。
 * 注意：本 SDK 的 @Extend 跨文件引用不生效（编译报 glassButton 不存在），
 * 所以这里只留 @Component  struct 供新按钮直接用；现有按钮仍用内联修饰符，
 * 样式值（底色/材质）集中在 Theme.glass() / Theme.material()，改那两处即改全应用。
 *
 * 用法（新按钮）：<MaterialButton label='下载' onTap={() => {...}} />
 * 选中态：selected=true 时蓝字。
 */
import { Theme } from '../services/Theme';

/** 定型文字按钮：默认高 40、圆角 20、左右内边距 18、字号 15。 */
@Component
export struct MaterialButton {
  @Prop label: string = '';
  @Prop onTap: () => void = () => {};
  @Prop fontSize: number = 15;
  @Prop btnHeight: number = 40;
  @Prop selected: boolean = false;
  @Prop disabled: boolean = false;

  build() {
    Button(this.label)
      .padding({ left: 18, right: 18 })
      .height(this.btnHeight)
      .borderRadius(20)
      .fontSize(this.fontSize)
      .enabled(!this.disabled)
      .onClick(() => this.onTap())
      .backgroundColor(Theme.glass())
      .fontColor(this.selected ? '#007AFF' : Theme.text())
      .backgroundBlurStyle(BlurStyle.Thin)
      .systemMaterial(Theme.material())
  }
}
