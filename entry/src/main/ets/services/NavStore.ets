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
  static push(name: string, param?: ESObject): void {
    NavStore.stack.pushPath({ name: name, param: param });
  }

  /** 返回上一级 */
  static pop(): void {
    NavStore.stack.pop();
  }

  /** 回到栈底（主入口 'Home' 目标页）：弹掉它之上的全部目标页，Home 本身保留 */
  static popToRoot(): void {
    if (NavStore.stack.size() > 1) {
      NavStore.stack.popToIndex(0);
    }
  }
}
