/**
 * r556：旁听宿主 Web 的子窗口承载页。由 EntryAbility 的 WindowStage 经
 * createSubWindow 建的子窗口用 setUIContent 加载（须登记 main_pages，
 * 否则空白页——官方/社区实证口径）。内容只有宿主 Web 组件本身
 * （槽='subwindow'）。
 * r557：该窗口永不 showWindow（r556 的 show+透明方案真机事故：子窗口
 * 恒浮主窗口之上、透明未生效，白纸盖住所有页面上半部）——窗口只是
 * 承载：有尺寸、内容加载、Web/CDP 照常，但不显示；全透明背景、不可
 * 触摸、不可聚焦只作双保险。组件内部 Web 是真尺寸 366x400（与主界面
 * 根层兜底实例同款，1x1 时渲染器起不来）。
 */
import { SniffHostWeb } from '../components/SniffHostWeb';

@Entry
@Component
struct SniffHostPage {
  build() {
    Stack() {
      SniffHostWeb({ slot: 'subwindow' })
    }
    .width('100%')
    .height('100%')
  }
}
