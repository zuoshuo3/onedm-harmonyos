/**
 * 导航栈（r288 A6：页面跳转从 @ohos.router 迁到 HdsNavigation 的 NavPathStack）。
 * MainTabs 的 HdsNavigation 宿主用这一份栈，全应用共用：
 * push(名字, 参数) 打开目标页（目标页在 MainTabs 的 destinationBuilder 里按名注册），
 * pop() 返回上一级，popToRoot() 回到栈底的主入口。
 * r366：四页签宿主本身成为栈底的目标页 'Home'（初始路径）——首页标题栏的
 * 材质作用域只认 NavDestination 标题栏（r365 探针定案：日志页标题栏里的
 * 材质 Chip 真机出光感、根 Navigation 标题栏 r364 不出），故整簇页眉改由
 * Home 目标页自己的标题栏托管。栈在类加载时即带 Home 初始路径（NavPathStack
 * 是纯数据结构，宿主首帧构建时按栈顶渲染目标页）；MainTabs.aboutToAppear
 * 另有空栈兜底（栈为空才补推，正常永不触发）。
 */
export class NavStore {
  static stack: NavPathStack = NavStore.createInitialStack();

  /** 初始栈：栈底恒为 'Home'（四页签宿主目标页），其余目标页都压在它之上 */
  private static createInitialStack(): NavPathStack {
    const s: NavPathStack = new NavPathStack();
    s.pushPath({ name: 'Home' }, false);
    return s;
  }

  /** 打开一个目标页；param 是给目标页的参数对象（如 { taskId }），不需要可省略 */
  private static settingsPages: string[] = ['Licenses', 'Logs', 'Aria2Settings', 'DriveBrowser', 'ManualFilters',
    'Passwords', 'SchedulerPage', 'SiteSettingsList', 'UrlAppMapping',
    'SettingsDownload', 'SettingsBrowser', 'SettingsEngine', 'SettingsLanguage', 'SettingsAppearance', 'PlatformAccounts', 'PlatformLogin']; // r863 五子页统一压栈

  static push(name: string, param?: ESObject): void {
    // r857 设置二级页关系统转场，改目标页自带整页滑入（同更多下载）
    NavStore.stack.pushPath({ name: name, param: param }, NavStore.settingsPages.indexOf(name) < 0);
  }

  /** 返回上一级；r860 设置二级页关系统弹出动画，改目标页自带整页滑出（与进入对等）。
   * 栈深守卫：栈底 Home 永不弹——设置页嗅探弹窗关窗与页面滑出（320ms）重叠时
   * 双重返回（双击返回钮/关窗后补按侧滑）曾把 Home 一并弹掉，只剩根占位白屏
   * 且回桌面再进也不恢复（aboutToAppear 不再触发），只能杀进程。与 popToRoot
   * 同口径，size<=1 直接返回，堵死所有双重 pop 路径。 */
  static pop(): void {
    if (NavStore.stack.size() <= 1) {
      return;
    }
    const names: string[] = NavStore.stack.getAllPathName();
    const top: string = names.length > 0 ? names[names.length - 1] : '';
    NavStore.stack.pop(NavStore.settingsPages.indexOf(top) < 0);
  }

  /** 回到栈底（主入口 'Home' 目标页）：弹掉它之上的全部目标页，Home 本身保留 */
  static popToRoot(): void {
    if (NavStore.stack.size() > 1) {
      NavStore.stack.popToIndex(0);
    }
  }
}
