/**
 * 运行日志页（r99 新增）
 * 真机上调不出 hilog，也不方便连 PC：这里直接把应用内存里那份日志缓冲显示出来，
 * 支持复制全部 / 清空 / 自动刷新。排查“播放器为什么一直缓冲”“哪个请求被广告拦截拦了”时看这里。
 */
import pasteboard from '@ohos.pasteboard';
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import { getRecentLogs, clearLogs, readPersistedLogText, LogEntry } from '../utils/Logger';
import { CrashRecorder } from '../utils/CrashRecorder';
import { Immersive } from '../services/Immersive';
import { Theme } from '../services/Theme';
import { MediaHelper } from '../services/MediaHelper';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { NavStore } from '../services/NavStore';
import { PageScrollers } from '../services/PageScrollers';

/** r288 A6：HdsNavigation 目标页（原生标题栏给标题，返回走导航栈），不再是 @Entry 路由页 */
@Component
export struct Logs {
  @State logs: LogEntry[] = [];
  @State autoRefresh: boolean = true;
  /** 最近一次导出的文件路径（空 = 没导过） */
  @State exportPath: string = '';
  @State exporting: boolean = false;
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  private timerId: number = -1;

  aboutToAppear(): void {
    // 崩溃记录也在这一份日志里（EntryAbility.onCreate 已把历史崩溃倒进缓冲；
    // 这里再兜一次，防止某些启动路径没走 onCreate）
    CrashRecorder.loadIntoMemory();
    this.refresh();
    this.startTimer();
  }

  aboutToDisappear(): void {
    this.stopTimer();
  }

  private startTimer(): void {
    this.stopTimer();
    this.timerId = setInterval(() => {
      if (this.autoRefresh) {
        this.refresh();
      }
    }, 1500);
  }

  private stopTimer(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  private refresh(): void {
    // r249：取满缓冲（默认 800 条，以前只取 400 条，导出的文件也被卡在 400 条）
    const list: LogEntry[] = getRecentLogs();
    // 新的在最上面，方便一眼看到刚发生的事
    this.logs = list.slice().reverse();
  }

  private copyAll(): void {
    const lines: string[] = [];
    // 复制时按时间正序，读起来顺
    for (const e of this.logs.slice().reverse()) {
      lines.push(`${e.time} ${e.level} ${e.msg}`);
    }
    const text: string = lines.join('\n');
    if (text.length === 0) {
      promptAction.showToast({ message: '还没有日志' });
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        promptAction.showToast({ message: `已复制 ${lines.length} 条日志` });
      }).catch(() => {
        promptAction.showToast({ message: '复制失败' });
      });
    } catch (e) {
      promptAction.showToast({ message: `复制失败: ${(e as Error).message}` });
    }
  }

  /** 把当前日志写成 txt 并导出：优先系统“下载”目录，失败退到应用目录 */
  private async exportLogs(): Promise<void> {
    if (this.exporting) {
      return;
    }
    this.exporting = true;
    try {
      // r249：导出优先读落盘文件（崩之前的行也在里面，不再只导内存里那 400 条）；
      // 落盘文件读不到（第一次启动、还没记过日志）才退回内存里的行。
      let content: string = '';
      let lineCount: number = 0;
      const persisted: string = await readPersistedLogText();
      if (persisted.length > 0) {
        content = persisted;
        lineCount = persisted.split('\n').filter((l: string): boolean => l.length > 0).length;
      } else {
        const lines: string[] = [];
        for (const e of this.logs.slice().reverse()) {
          lines.push(`${e.time} ${e.level} ${e.msg}`);
        }
        if (lines.length === 0) {
          promptAction.showToast({ message: '还没有日志' });
          return;
        }
        content = lines.join('\n');
        lineCount = lines.length;
      }
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const d: Date = new Date();
      const stamp: string = `${d.getFullYear()}${this.pad2(d.getMonth() + 1)}${this.pad2(d.getDate())}-` +
        `${this.pad2(d.getHours())}${this.pad2(d.getMinutes())}${this.pad2(d.getSeconds())}`;
      const fileName: string = `onedm-log-${stamp}.txt`;
      // r164：先确立公共下载目录（手机走选择器 DOWNLOAD 模式取目录 URI 直接用），再写文件、复制过去；
      // 写文件本身也要走公共目录，确立失败就直接提示，不写沙箱。
      const base: string = await PublicDownloadDir.ensurePublicDirPath(context);
      if (base.length === 0) {
        promptAction.showToast({ message: '系统下载目录未确立，无法导出日志' });
        return;
      }
      // r218：临时文件写沙箱（writeTextFileToSandbox），再由 exportToPublicDir 拷到公共目录；
      // 直接写公共目录再拷到同一位置，源和目标是同一个文件，TRUNC 会先把文件清成 0 字节，导出的就是空白日志。
      const src: string = MediaHelper.writeTextFileToSandbox(context, fileName, content);
      if (src.length === 0) {
        promptAction.showToast({ message: '写日志文件失败' });
        return;
      }
      let out: string = '';
      if (base.length > 0) {
        out = (await MediaHelper.exportToPublicDir(context, src, fileName)).path;
      }
      if (out.length > 0) {
        this.exportPath = out;
        promptAction.showToast({ message: `已导出 ${lineCount} 条日志到 ${out}` });
        return;
      }
      const sandbox: string = MediaHelper.exportToSandboxDir(context, src, fileName);
      this.exportPath = sandbox.length > 0 ? sandbox : src;
      promptAction.showToast({
        message: sandbox.length > 0
          ? '没有系统下载目录权限，已导出到应用专属目录（文件管理器看不到）'
          : '导出失败'
      });
    } catch (e) {
      promptAction.showToast({ message: `导出失败: ${(e as Error).message}` });
    } finally {
      this.exporting = false;
    }
  }

  private pad2(n: number): string {
    return n < 10 ? `0${n}` : `${n}`;
  }

  /** r424：日志计数行（原 build 内联行抽出）。inList=true 作 List 首部
   * 条目时去掉自有横向 padding（List padding 承担），余逐项不变 */
  @Builder
  private logsCountRow(inList: boolean) {
    Row({ space: 8 }) {
      Blank()
      Text(`${this.logs.length} 条`).fontSize(12).fontColor(Theme.muted())
    }.width('100%').padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, top: 12, bottom: 8 })
  }

  /** r424：导出按钮行（抽出理由同 logsCountRow） */
  @Builder
  private logsExportRow(inList: boolean) {
    Row({ space: 8 }) {
      Button(this.exporting ? '导出中…' : '导出为文件').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).fontSize(14).layoutWeight(1)
        .enabled(!this.exporting)
        .onClick(() => {
          this.exportLogs();
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
      Button('打开导出文件').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(14).layoutWeight(1)
        .enabled(this.exportPath.length > 0)
        .onClick(() => {
          if (this.exportPath.length > 0) {
            NavStore.push('TextViewer', { filePath: this.exportPath });
          }
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
      Button(this.autoRefresh ? '自动刷新：开' : '自动刷新：关').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).fontSize(13).layoutWeight(1)
        .onClick(() => {
          this.autoRefresh = !this.autoRefresh;
          this.refresh();
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}.padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 6 })
  }

  /** r424：复制/清空按钮行（抽出理由同 logsCountRow） */
  @Builder
  private logsCopyRow(inList: boolean) {
    Row({ space: 8 }) {
      Button('复制全部').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(14).onClick(() => {
        this.copyAll();
      }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
      Button('清空').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(14).onClick(() => {
        clearLogs();
        // 崩溃记录文件也清掉，否则下次启动又会把旧的倒进来看起来没清干净
        CrashRecorder.clearFile();
        this.refresh();
        promptAction.showToast({ message: '已清空' });
      }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
    }.padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 8 })
  }

  /** r424：导出路径行（抽出理由同 logsCountRow；显隐条件在调用点） */
  @Builder
  private logsExportPathRow(inList: boolean) {
      Text(`导出路径：${this.exportPath}`)
        .fontSize(11)
        .fontColor(Theme.muted())
        .copyOption(CopyOptions.LocalDevice)
        .padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 6 })
  }

  build(): void {
    Column() {
      // r424：占位与三行头部（计数/导出/复制）改住进 List 首部（见 List
      // 内注）；空态没有 List，三行仍在根列原样渲染（不滚动、无穿栏需求）
      if (this.logs.length === 0) {
        Column().width('100%').height(this.topInsetVp + 56)
        this.logsCountRow(false)
        this.logsExportRow(false)
        this.logsCopyRow(false)
        if (this.exportPath.length > 0) {
          this.logsExportPathRow(false)
        }
      }








      if (this.logs.length === 0) {
        Text('还没有日志。先去浏览一下网页/抓一次，再回来看。')
          .fontSize(13).fontColor(Theme.muted()).padding(16).layoutWeight(1)
      } else {
        List({ space: 6, scroller: PageScrollers.logs }) {
          // r424：栏高占位 + 计数行 + 两行按钮 + 导出路径行作 List 首部
          // 条目（HomeTab r422 同式）——滚动时头部随列表滑走、日志行钻
          // 到宿主标题栏下成为渐变模糊的作用面（r423 根列形态实测无此效）
          ListItem() {
            Column().width('100%').height(this.topInsetVp + 56)
          }
          ListItem() {
            this.logsCountRow(true)
          }
          ListItem() {
            this.logsExportRow(true)
          }
          ListItem() {
            this.logsCopyRow(true)
          }
          if (this.exportPath.length > 0) {
            ListItem() {
              this.logsExportPathRow(true)
            }
          }
          ForEach(this.logs, (e: LogEntry) => {
            ListItem() {
              Text(`${e.time} ${e.level} ${e.msg}`)
                .fontSize(12)
                .fontColor(e.level === 'E' ? '#D32F2F' : (e.level === 'W' ? '#EF6C00' : Theme.text()))
                .width('100%')
            }.padding({ top: 4, bottom: 4 })
          }, (e: LogEntry, index: number) => `${index}_${e.time}_${e.msg}`)
        }
        .layoutWeight(1)
        .padding({ left: 16, right: 16 })
        .scrollBar(BarState.Auto)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.background())
    .padding({ bottom: Immersive.navBarHeightVp })
  }
}
