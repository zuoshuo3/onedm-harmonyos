/**
 * 首页 / 文件页任务列表的 Scroller（r422 新增，照 HGhubX HomeScrollers 同款）。
 *
 * 做成模块级单例的原因：同一对实例要被两处引用——
 * - HomeTab / FileListView：传给各自的 List 作 scroller；
 * - MainTabs：传给 Home 目标页的 bindToScrollable([...])，让宿主标题栏
 *   的系统滚动效果（IMMERSIVE_GRADIENT_BLUR 渐变模糊）跟随两个列表的
 *   滚动同步变化（官方《HdsNavDestination》文档推荐用法：用
 *   bindToScrollable 绑定导航组件与可滚动容器后再用滚动相关功能）。
 * 两边必须是同两个对象，绑定才有效，故不放任何一方的 @State/私有字段。
 */
export class TabScrollers {
  /** 首页任务 List 的控制器 */
  static home: Scroller = new Scroller();
  /** 文件页 List 的控制器 */
  static files: Scroller = new Scroller();
}
