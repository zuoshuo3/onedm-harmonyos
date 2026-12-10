/**
 * r556：旁听宿主的子窗口承载管理——把宿主 Web 从 MainTabs 页面里搬进
 * EntryAbility WindowStage 的独立子窗口。
 *
 * 为什么搬：r518 起宿主住在 MainTabs 根 Stack 里，页面生灭（导航栈重建、
 * 窗口舞台异常）会连带它；且 r518 注释里「应用切后台时全部 Web 组件被
 * 分离」是未经实测的推定——startSession 凭前后台标志 2ms 秒拒、从未真
 * 探过。搬进子窗口后，宿主的存活边界只剩 WindowStage（即 EntryAbility
 * 本身）：主界面怎么切页、重建、被系统收起都不连带子窗口；子窗口自
 * r557 起永不显示（窗口对象与组件树都在、只是不上屏，详见下方事故
 * 修正段），配合切后台时主动调
 * WebviewController.onActive() 再激活（官方口径：inactive 只暂停动画
 * 等可安全暂停项、不暂停 JavaScript，onActive 可由应用主动调用重新
 * 激活）与 SniffBackgroundKeepAlive 的 AVSession+合并长时任务，宿主在
 * 后台具备续跑条件——最终以后台探针（CdpPassiveSniffer.probeHostAlive）
 * 的实测为准，不再靠推定。
 *
 * 为什么不用第二 UIAbility（任务书首选路线，官方口径证伪）：UIAbility
 * 按 Stage 模型定义绑定 WindowStage 与主窗口、是可被调度的独立任务
 * （出现在最近任务列表），startAbility 拉起即成为前台可见任务——没有
 * 「后台启动、窗口隐藏」的官方形态；且拉起瞬间 EntryAbility 必然
 * onBackground，本应用的全局前后台判定（WebViewFetcher.appForeground）
 * 随之翻为后台，与「零打扰常驻宿主」自相矛盾。子窗口同属 EntryAbility
 * 的 WindowStage、不触发任何 Ability 生命周期，是官方模型内与主界面
 * 页面解耦的最强承载。
 *
 * 零打扰口径（r556 原案）：子窗口背景全透明、setWindowTouchable(false)
 * 不吃任何触摸、setWindowFocusable(false) 不抢焦点；窗口尺寸按宿主 Web
 * 的真尺寸 366x400vp 换算 px（1x1 渲染器起不来的老口径同样适用于窗口
 * 太小，故不缩窗）；位置 (0,0)，内容本身 opacity 0。
 *
 * r557 事故修正——子窗口永不 showWindow：r556 真机实测证伪了上面的
 * 「恒被主窗口盖住」假前提：子窗口在窗口层级上恒浮于主窗口之上（不是
 * 被主窗口盖住），且透明设定在真机未生效（背景色调用疑似抛错、Web
 * 原生 surface 的白底不吃组件 opacity），366x400vp≈全宽×49.4% 屏高，
 * 变成一张白纸盖住所有页面上半部（用户 14:37 截图定案）。主窗口与布局
 * 本身无恙。故本版改为：createSubWindow + resize + setUIContent 照常，
 * 唯独永不调 showWindow——窗口有真实尺寸、内容照常加载、承载 Web 与
 * CDP，只是不显示，从根上不存在遮挡。
 *
 * 不 show 也成立的代码层依据（本机 API 26 SDK 核实）：
 * ① @ohos.window 中 setUIContent 的语义是「把页面内容加载到窗口」、
 * showWindow 的语义是「显示窗口」，两者是独立动作；showWindow 的官方
 * 注释本身就要求先 setUIContent 加载、再 show 显示——页面构建（组件树
 * 创建）发生在加载步，不依赖显示步（主窗口 loadContent 先于系统显示
 * 是同一机制）。
 * ② 宿主登记发生在组件创建期：SniffHostWeb 的 onControllerAttached →
 * SniffHost.setController 在页面构建时即触发，与窗口是否显示无关。
 * ③ CDP 通路是进程级的：WebviewController.setWebDebuggingAccess 起的
 * DevTools 服务 + http://127.0.0.1:9222/json 目标列表 + WebSocket，
 * 全程不经过窗口显示状态；宿主目标在不在列表里只取决于宿主 Web 组件
 * 是否存在并已载入初始页。
 * ④ 窗口不显示至多让 Web 处 inactive：SDK @ohos.web.webview 明示
 * inactive 只暂停可安全暂停的内容（动画等）、不暂停 JavaScript，且
 * 应用可调 onActive() 再激活——本应用切后台与探针自愈路径已在调；
 * controller.loadUrl 的显式导航亦不依赖可见性。
 * ⑤ 运行时有实测兜底：probeHostAlive 查的是真实 CDP 目标列表——万一
 * 某机型上不显示的宿主没立起来，探针判不在场、自愈/挂起口径与备用槽
 * （MainTabs 根层实例）照旧接管，不会静默假活。
 *
 * 保险丝（r557）：建窗任一关键步失败（背景色/触摸/焦点/尺寸/位置/
 * 内容加载）→ 立即 destroyWindow 销毁半成品 + W 级日志留痕 + 自动降级
 * 回 MainTabs 根层承载（SniffHost 双槽登记，子窗口没接管时它就是活动
 * 槽），绝不带着半成品窗口继续运行；任何一步的失败都不许静默吞掉。
 */
import window from '@ohos.window';
import display from '@ohos.display';
import { BusinessError } from '@ohos.base';
import { logInfo, logWarn } from '../utils/Logger';

export class SniffHostWindow {
  private static stage: window.WindowStage | null = null;
  private static subWindow: window.Window | null = null;
  private static building: boolean = false;
  private static readonly WINDOW_NAME: string = 'onedmSniffHost';
  private static readonly PAGE_PATH: string = 'pages/SniffHostPage';
  /** 宿主 Web 的真尺寸（vp，与 SniffHostWeb 组件口径一致） */
  private static readonly HOST_W_VP: number = 366;
  private static readonly HOST_H_VP: number = 400;

  /** EntryAbility.onWindowStageCreate 喂入并建窗（异步、幂等、不抛错）。 */
  static attach(stage: window.WindowStage): void {
    SniffHostWindow.stage = stage;
    SniffHostWindow.build().catch((e: Error) => {
      logWarn(`旁听：宿主子窗口建立异常（降级主界面根层承载）: ${e.message}`);
    });
  }

  /** EntryAbility.onWindowStageDestroy 时销毁子窗口（舞台都没了，窗口随之而去）。 */
  static detach(): void {
    const w: window.Window | null = SniffHostWindow.subWindow;
    SniffHostWindow.subWindow = null;
    SniffHostWindow.stage = null;
    if (w) {
      w.destroyWindow().catch(() => {
        // 舞台销毁阶段窗口可能已先行失效，失败无妨
      });
    }
  }

  static hasSubWindow(): boolean {
    return SniffHostWindow.subWindow !== null;
  }

  private static async build(): Promise<void> {
    if (SniffHostWindow.subWindow || SniffHostWindow.building) {
      return;
    }
    const stage: window.WindowStage | null = SniffHostWindow.stage;
    if (!stage) {
      return;
    }
    SniffHostWindow.building = true;
    let sub: window.Window | null = null;
    let step: string = 'createSubWindow';
    try {
      sub = await stage.createSubWindow(SniffHostWindow.WINDOW_NAME);
      SniffHostWindow.subWindow = sub;
      // r557 保险丝：以下每一步都是关键步，任一失败都走 catch 销毁半成品
      // 窗口并降级，不再逐个 try/catch 吞掉后带着残窗继续（r556 事故教训：
      // 背景色调用疑似抛错被吞、透明未生效的窗口照样 show 了出来）。
      // 背景色/不可触摸/不可聚焦在「永不 show」下只是双保险（万一系统
      // 侧把窗口带出来也不能遮挡、不能吃触摸），仍按关键步对待。
      step = 'setWindowBackgroundColor';
      await sub.setWindowBackgroundColor('#00000000');
      step = 'setWindowTouchable';
      await sub.setWindowTouchable(false);
      step = 'setWindowFocusable';
      await sub.setWindowFocusable(false);
      let density: number = 3;
      try {
        density = display.getDefaultDisplaySync().densityPixels;
        if (!(density > 0)) {
          density = 3;
        }
      } catch (e) {
        // 读不到密度用常见值兜底（本地取值、非窗口关键步）：窗口略大略小
        // 不影响（内容左上定位、窗口永不显示）
      }
      step = 'resize';
      await sub.resize(Math.round(SniffHostWindow.HOST_W_VP * density),
        Math.round(SniffHostWindow.HOST_H_VP * density));
      step = 'moveWindowTo';
      await sub.moveWindowTo(0, 0);
      step = 'setUIContent';
      await sub.setUIContent(SniffHostWindow.PAGE_PATH);
      // r557：到此为止——永不 showWindow。窗口有真实尺寸、内容已加载、
      // 宿主 Web 与 CDP 照常工作，只是不显示（成立依据见文件头注释）。
      logInfo('旁听：宿主子窗口已建立（常驻承载，窗口不显示）');
    } catch (e) {
      logWarn(`旁听：宿主子窗口建立失败于 ${step}（销毁半成品窗口，降级主界面根层承载）: ${(e as BusinessError).message}`);
      SniffHostWindow.subWindow = null;
      if (sub) {
        try {
          await sub.destroyWindow();
        } catch (de) {
          logWarn(`旁听：宿主子窗口半成品销毁失败: ${(de as BusinessError).message}`);
        }
      }
    } finally {
      SniffHostWindow.building = false;
    }
  }
}
