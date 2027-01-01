/**
 * 子页面主滚动容器的 Scroller（r423 新增，照 TabScrollers 同款）。
 *
 * 做成模块级单例的原因与 TabScrollers 相同：同一实例要被两处引用——
 * - 各子页面：传给自己的主 List / Scroll 作 scroller；
 * - MainTabs：传给对应目标页的 bindToScrollable([...])，让宿主标题栏的
 *   系统滚动效果（IMMERSIVE_GRADIENT_BLUR 渐变模糊）跟随该页滚动同步
 *   变化（r422 首页同款配方，本版推广到全部带标题栏子页）。
 * 两边必须是同一个对象，绑定才有效，故不放任何页面的 @State/私有字段。
 * ThemePreview 本身没有滚动容器，scroller 只供宿主绑定用（无害）。
 */
export class PageScrollers {
  /** 运行日志页 List 的控制器 */
  static logs: Scroller = new Scroller();
  /** 开源许可页 Scroll 的控制器 */
  static licenses: Scroller = new Scroller();
  /** 快捷方式页 List 的控制器 */
  static shortcuts: Scroller = new Scroller();
  /** 主题预览页（无滚动容器，仅供宿主绑定） */
  static themePreview: Scroller = new Scroller();
  /** Aria2 设置页 Scroll 的控制器 */
  static aria2Settings: Scroller = new Scroller();
  /** Google Drive 页 List 的控制器 */
  static driveBrowser: Scroller = new Scroller();
  /** 密码管理页 List 的控制器 */
  static passwords: Scroller = new Scroller();
  /** 定时下载页 List 的控制器 */
  static scheduler: Scroller = new Scroller();
  /** 按站点设置页 List 的控制器 */
  static siteSettings: Scroller = new Scroller();
  /** 域名→App 映射页 List 的控制器 */
  static urlAppMapping: Scroller = new Scroller();
  /** 平台账号页 List 的控制器 */
  static platformAccounts: Scroller = new Scroller();
}
