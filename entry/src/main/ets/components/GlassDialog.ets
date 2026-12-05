/**
 * 通用沉浸光感弹窗外壳。
 *
 * 为什么要有它：官方 FAQ 写明「沉浸光感只在 Navigation/NavDestination 标题栏、或 barPosition=End 的底部
 * TabBar 里渲染」，普通内容区里给 Column 设 systemMaterial 是不出效果的；
 * 但**弹窗类组件**（CustomDialog 等）从 API 26 起在选项里支持 systemMaterial——
 * 所以内容区要做玻璃效果，正确路径是把浮层做成 CustomDialog，把材质配在 Controller 上。
 *
 * 用法：controller 里 `builder: GlassDialog({ contentBuilder: this.xxxContent, onDismiss: ... })`，
 * 并在 options 里给 `systemMaterial: Theme.materialOrFallback()`。
 * 内容根保持透明，不要自己再铺 background/backgroundBlurStyle（会盖住材质）。
 */
import { uiMaterial } from '@kit.ArkUI';
import { Theme } from '../services/Theme';

@CustomDialog
export struct GlassDialog {
  controller?: CustomDialogController;
  @BuilderParam contentBuilder: () => void;
  onDismiss: () => void = () => {};
  /** r275：true 时内容在根 Column 里左对齐（默认 false = 居中，与旧行为一致）。
   * 定位菜单（TopStart+offset）需要内容紧贴弹窗左上角，居中会把卡片再往右推
   * (弹窗宽-卡片宽)/2。r277 注：Controller 的 customStyle 必须保持 false（背板
   * 材质只在 false 时渲染），位置由 alignStart + 调用方 dy 减 topInsetVp 补偿。 */
  alignStart: boolean = false;

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column() {
      this.contentBuilder()
    }
    .width('100%')
    .alignItems(this.alignStart ? HorizontalAlign.Start : HorizontalAlign.Center)
    .backgroundColor(Color.Transparent)
  }
}

/** 方便调用方直接拿到一个非空的材质实例（用于 Controller 的 systemMaterial 选项）。
 * r484：本构造带 interactive，原先没写 lightEffect（默认白光）——补主题分色，
 * 与 Theme 工厂同口径（浅蓝深白，见 Theme.lightEffectColor）。每次调用现造
 * 实例、无缓存，取色即构造时的当前主题。 */
export function glassDialogMaterial(): uiMaterial.ImmersiveMaterial {
  return new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.REGULAR,
    interactive: true,
    lightEffect: { color: Theme.lightEffectColor() },
    applyShadow: true
  });
}
