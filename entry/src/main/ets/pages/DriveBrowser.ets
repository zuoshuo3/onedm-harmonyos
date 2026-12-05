/**
 * Google Drive 浏览器（原创实现）
 * 对应原 1DM 的 Google Drive 文件夹下载：OAuth 授权后浏览 Drive 文件夹并下载文件。
 * 授权流程：填 Google Cloud Console 建的“桌面应用”OAuth Client ID → 生成授权链接 →
 * 在浏览器里登录 Google → 谷歌跳到 http://127.0.0.1:8080/?code=xxx（页面会报错，但 code 在地址栏里）→
 * 把 code 复制回来粘贴 → 换 access_token → 浏览文件夹、下载文件（带 Authorization 头）。
 */
import promptAction from '@ohos.promptAction';
import { DriveClient, DriveFile } from '../services/DriveClient';
import { NavStore } from '../services/NavStore';
import { DownloadEngine } from '../services/DownloadEngine';
import { SettingsStore } from '../services/SettingsStore';
import { Theme } from '../services/Theme';
import { formatSize } from '../utils/UrlUtils';
import { logWarn } from '../utils/Logger';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';
import common from '@ohos.app.ability.common';

@Component
export struct DriveBrowser {
  @State clientId: string = '';
  @State authCode: string = '';
  @State authUrl: string = '';
  @State authorized: boolean = false;
  @State files: DriveFile[] = [];
  @State loading: boolean = false;
  @State currentFolderId: string = '';
  @State folderPath: string[] = [];
  @State folderNames: string[] = [];
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  private codeVerifier: string = '';

  aboutToAppear(): void {
    this.authorized = SettingsStore.getInstance().driveAccessToken.length > 0;
    if (this.authorized) {
      this.loadFolder('');
    }
  }




  /** r424：路径行本体（原 build 内联行抽出，代码逐项不变）——根列形态
   * （加载/空态）与 List 首部条目形态共用；作条目时自有横向 padding 与
   * 文件行条目的内边距同为 16、叠加 List padding 后同处 32 内缩，恰与
   * 文件行对齐（旧根列形态路径行在 16、文件行在 32，本就不齐） */
  @Builder
  private drivePathRow() {
    Row({ space: 8 }) {
      if (this.folderPath.length > 0) {
        Button('上级').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          this.goUp();
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}
      Text(this.folderNames.length > 0 ? this.folderNames.join(' / ') : '根目录')
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Button('刷新').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
        this.loadFolder(this.currentFolderId);
      }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
    Button('退出登录').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
        this.logout();
      }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}.padding({ left: 16, right: 16, bottom: 8 })
  }

  build(): void {
    Column() {
      // r423：栏高占位（根列顶部，授权表单与文件列表两种状态都让开标题栏）
      // r424：文件列表态改由 List 首部占位承担（见 List 内注），根列占位
      // 只在无 List 的状态（未授权表单 / 加载中 / 空文件夹）渲染
      if (!this.authorized || this.loading || this.files.length === 0) {
        Column().width('100%').height(this.topInsetVp + 56)
      }

      if (!this.authorized) {
        // 授权区
        Column() {
          Text('先授权 Google Drive').fontSize(16).fontWeight(FontWeight.Bold)
          Text('在 Google Cloud Console 建一个“桌面应用”类型的 OAuth 客户端，把 Client ID 填进来。')
            .fontSize(13)
            .fontColor(Color.Gray)
          TextInput({ placeholder: 'OAuth Client ID', text: this.clientId })
            .onChange((value: string) => {
              this.clientId = value;
            })
          Button('生成授权链接').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
            this.generateAuthUrl();
          }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        if (this.authUrl.length > 0) {
            Text('在浏览器里打开下面的链接登录 Google，授权后地址栏里的 code 参数就是授权码，复制回来：')
              .fontSize(13)
              .fontColor(Color.Gray)
            Text(this.authUrl)
              .fontSize(12)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Button('在浏览器里打开授权链接').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
              NavStore.push('BrowserLite', { url: this.authUrl });
            }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        TextInput({ placeholder: '粘贴授权码（code）', text: this.authCode })
              .onChange((value: string) => {
                this.authCode = value;
              })
            Button('完成授权').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
              this.finishAuth();
            }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}
        }.padding({ left: 16, right: 16, top: 12, bottom: 12 }).alignItems(HorizontalAlign.Start)
      } else {
        // 文件浏览区
        this.drivePathRow()

        if (this.loading) {
          Text('加载中…').textAlign(TextAlign.Center).layoutWeight(1)
        } else if (this.files.length === 0) {
          Text('这个文件夹是空的').textAlign(TextAlign.Center).layoutWeight(1)
        } else {
          List({ space: 8, scroller: PageScrollers.driveBrowser }) {
            // r424：栏高占位 + 路径行作 List 首部条目（HomeTab r422
            // 同式）——滚动时路径行随列表滑走、文件行钻到宿主标题栏下
            // 成为渐变模糊的作用面（r423 根列形态实测无此效）
            ListItem() {
              Column().width('100%').height(this.topInsetVp + 56)
            }
            ListItem() {
              this.drivePathRow()
            }
            ForEach(this.files, (file: DriveFile) => {
              ListItem() {
                Row() {
                  Text(file.isFolder ? '📁' : '📄')
                  Column() {
                    Text(file.name)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .fontSize(15)
                    Text(file.isFolder ? '文件夹' : `文件 · ${file.size >= 0 ? formatSize(file.size) : '未知大小'}`)
                      .fontSize(12)
                      .fontColor(Color.Gray)
                  }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                  if (file.isFolder) {
                    Button('进入').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
                      this.enterFolder(file);
                    }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)} else {
                    Button('下载').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
                      this.downloadFile(file);
                    }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}
                }.padding({ left: 16, right: 16, top: 12, bottom: 12 })
              }
            })
          }.layoutWeight(1).padding({ left: 16, right: 16 })
        }
      }
    }.padding({ bottom: Immersive.navBarHeightVp })
  }

  /** 生成授权链接（PKCE） */
  private async generateAuthUrl(): Promise<void> {
    const clientId: string = this.clientId.trim();
    if (clientId.length === 0) {
      promptAction.showToast({ message: '请先填 OAuth Client ID' });
      return;
    }
    try {
      this.codeVerifier = await DriveClient.generateCodeVerifier();
      const challenge: string = await DriveClient.generateCodeChallenge(this.codeVerifier);
      this.authUrl = DriveClient.buildAuthUrl(clientId, challenge);
    } catch (e) {
      logWarn(`生成授权链接失败: ${(e as Error).message}`);
      promptAction.showToast({ message: `生成授权链接失败: ${(e as Error).message}` });
    }
  }

  /** 用授权码换 token */
  private async finishAuth(): Promise<void> {
    const clientId: string = this.clientId.trim();
    const code: string = this.authCode.trim();
    if (clientId.length === 0 || code.length === 0 || this.codeVerifier.length === 0) {
      promptAction.showToast({ message: '请先生成授权链接并粘贴授权码' });
      return;
    }
    const ok: boolean = await DriveClient.exchangeCode(clientId, code, this.codeVerifier);
    if (ok) {
      this.authorized = true;
      this.authUrl = '';
      this.authCode = '';
      promptAction.showToast({ message: 'Drive 授权成功' });
      this.loadFolder('');
    } else {
      promptAction.showToast({ message: '授权失败，请检查 Client ID 和授权码' });
    }
  }

  /** 加载某文件夹 */
  private async loadFolder(folderId: string): Promise<void> {
    this.loading = true;
    this.currentFolderId = folderId;
    const token: string = SettingsStore.getInstance().driveAccessToken;
    try {
      this.files = await DriveClient.listFolder(token, folderId);
    } catch (e) {
      logWarn(`加载文件夹失败: ${(e as Error).message}`);
      // 令牌可能过期，尝试刷新一次
      const refreshed: boolean = await DriveClient.refreshAccessToken(this.clientId.trim());
      if (refreshed) {
        try {
          this.files = await DriveClient.listFolder(
            SettingsStore.getInstance().driveAccessToken, folderId);
        } catch (e2) {
          promptAction.showToast({ message: `加载失败: ${(e2 as Error).message}` });
        }
      } else {
        promptAction.showToast({ message: `加载失败: ${(e as Error).message}` });
      }
    }
    this.loading = false;
  }

  private enterFolder(file: DriveFile): void {
    this.folderPath.push(file.id);
    this.folderNames.push(file.name);
    this.loadFolder(file.id);
  }

  private goUp(): void {
    this.folderPath.pop();
    this.folderNames.pop();
    const parent: string = this.folderPath.length > 0
      ? this.folderPath[this.folderPath.length - 1] : '';
    this.loadFolder(parent);
  }

  /** 下载一个 Drive 文件（带 Authorization 头，认 Drive 身份） */
  private async downloadFile(file: DriveFile): Promise<void> {
    const token: string = SettingsStore.getInstance().driveAccessToken;
    if (token.length === 0) {
      promptAction.showToast({ message: '请先授权' });
      return;
    }
    const headersJson: string = JSON.stringify({ 'Authorization': `Bearer ${token}` });
    try {
      const engine: DownloadEngine = DownloadEngine.getInstance();
      const task = await engine.addTask(DriveClient.downloadUrl(file.id), file.name,
        '', '', headersJson, '', undefined, undefined, getContext(this) as common.UIAbilityContext);
      promptAction.showToast({ message: '已加入下载' });
      // 不 await：任务已进队列，下载过程中的错误由引擎标记并通知，这里不该等几十分钟
      engine.startTask(task.id).catch((e: Error) => {
        logWarn(`下载失败: ${e.message}`);
      });
    } catch (e) {
      logWarn(`下载失败: ${(e as Error).message}`);
      promptAction.showToast({ message: `下载失败: ${(e as Error).message}` });
    }
  }

  private async logout(): Promise<void> {
    await DriveClient.clearAuth();
    this.authorized = false;
    this.files = [];
    this.folderPath = [];
    this.folderNames = [];
    promptAction.showToast({ message: '已退出 Drive 登录' });
  }
}
