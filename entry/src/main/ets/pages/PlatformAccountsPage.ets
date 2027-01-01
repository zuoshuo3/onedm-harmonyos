/**
 * 平台账号页（设置二级压栈页）：各平台登录入口统一收这里。
 * B站扫码登录（官方 passport 二维码接口）；其余平台打开站内网页
 * 完成官方登录，登录态落 ArkWeb 全局 cookie 存储，与浏览器页、
 * 本地解析、嗅探共用同一份。应用不读取密码/验证码，cookie 不进日志。
 */
import promptAction from '@ohos.promptAction';
import webview from '@ohos.web.webview';
import { Theme } from '../services/Theme';
import { PageScrollers } from '../services/PageScrollers';
import { PlatformAccount, PlatformAccounts, PLATFORM_ACCOUNTS, PLATFORM_GROUPS } from '../services/PlatformAccounts';
import { QrCode } from '../services/QrCode';
import { logInfo } from '../utils/Logger';
import { NavStore } from '../services/NavStore';
import { AliShare } from '../services/AliShare';

@Component
export struct PlatformAccountsPage {
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  @State searchText: string = '';
  @State statusTick: number = 0;
  @State checkingId: string = '';
  @State checkResults: Record<string, string> = {};
  // B站扫码
  @State qrMatrix: boolean[][] = [];
  @State qrState: string = '';
  private qrKey: string = '';
  private qrTimer: number = -1;
  private qrGen: number = 0;

  aboutToAppear(): void {
    // 从登录页返回时清掉旧检查结果，状态以当前 cookie 为准
    this.checkResults = {};
    this.statusTick++;
  }

  aboutToDisappear(): void {
    this.stopQrPoll();
  }

  private filtered(group: string): PlatformAccount[] {
    const q: string = this.searchText.trim().toLowerCase();
    return PLATFORM_ACCOUNTS.filter((p: PlatformAccount) =>
      p.group === group && (q.length === 0 || p.name.toLowerCase().indexOf(q) >= 0 ||
        p.id.indexOf(q) >= 0));
  }

  /**
   * 单一状态源：文案、颜色、已登录标签、退出按钮全用它。
   * 检查结果优先于 cookie 存在性（检查说已保存即已登录，
   * 说未保存/过期/不完整即未登录），避免文案与标签各判一次不一致。
   */
  private savedState(p: PlatformAccount): boolean {
    const checked: string = this.checkResults[p.id] ?? '';
    if (checked.length > 0) {
      if (checked.indexOf('未保存') >= 0 || checked.indexOf('已过期') >= 0 ||
        checked.indexOf('不完整') >= 0 || checked.indexOf('缺 hy_token') >= 0) {
        return false;
      }
      if (checked.indexOf('已保存') >= 0 || checked.indexOf('登录有效') >= 0 ||
        checked.indexOf('未确认') >= 0 || checked.indexOf('网络失败') >= 0) {
        return true;
      }
    }
    return PlatformAccounts.hasLogin(p);
  }

  private statusText(p: PlatformAccount): string {
    const checked: string = this.checkResults[p.id] ?? '';
    if (checked.length > 0) {
      return checked;
    }
    return this.savedState(p) ? '已保存登录信息' : '未保存登录信息';
  }

  private async doCheck(p: PlatformAccount): Promise<void> {
    this.checkingId = p.id;
    const result: string = await PlatformAccounts.checkValid(p);
    const next: Record<string, string> = {};
    for (const k of Object.keys(this.checkResults)) {
      next[k] = this.checkResults[k];
    }
    next[p.id] = result;
    this.checkResults = next;
    this.checkingId = '';
    this.statusTick++;
  }

  private async doClear(p: PlatformAccount): Promise<void> {
    await PlatformAccounts.clearLogin(p);
    const next: Record<string, string> = {};
    for (const k of Object.keys(this.checkResults)) {
      if (k !== p.id) {
        next[k] = this.checkResults[k];
      }
    }
    this.checkResults = next;
    this.statusTick++;
    promptAction.showToast({ message: `${p.name} 登录已清除` });
  }

  private stopQrPoll(): void {
    this.qrGen++;
    if (this.qrTimer >= 0) {
      clearInterval(this.qrTimer);
      this.qrTimer = -1;
    }
  }

  private async startBiliQr(): Promise<void> {
    this.stopQrPoll();
    const gen: number = this.qrGen;
    this.qrState = '正在生成二维码…';
    this.qrMatrix = [];
    try {
      const info: Record<string, string> = await PlatformAccounts.biliQrGenerate();
      if (gen !== this.qrGen) {
        return;
      }
      if (info['url'].length === 0 || info['key'].length === 0) {
        this.qrState = '二维码生成失败，改用网页登录';
        return;
      }
      this.qrKey = info['key'];
      this.qrMatrix = QrCode.encode(info['url']);
      if (this.qrMatrix.length === 0) {
        this.qrState = '二维码生成失败，改用网页登录';
        return;
      }
      this.qrState = '用哔哩哔哩 App 扫码登录';
      logInfo('[platform] bili qr generated');
      this.qrTimer = setInterval(async () => {
        if (gen !== this.qrGen) {
          return;
        }
        try {
          const code: number = await PlatformAccounts.biliQrPoll(this.qrKey);
          if (gen !== this.qrGen) {
            return;
          }
          if (code === 0) {
            this.stopQrPoll();
            this.qrMatrix = [];
            this.qrState = '登录成功，已保存';
            this.statusTick++;
            promptAction.showToast({ message: '哔哩哔哩登录成功' });
          } else if (code === 86090) {
            this.qrState = '已扫码，请在手机上确认';
          } else if (code === 86038) {
            this.stopQrPoll();
            this.qrMatrix = [];
            this.qrState = '二维码已过期，重新生成';
          }
        } catch (e) {
          // 单次轮询失败不中断，等下一轮
        }
      }, 2000);
    } catch (e) {
      if (gen === this.qrGen) {
        this.qrState = '二维码生成失败，改用网页登录';
      }
    }
  }

  @Builder
  private platformRow(p: PlatformAccount) {
    Column({ space: 8 }) {
      Row({ space: 12 }) {
        Text(p.letter).fontSize(15).fontWeight(FontWeight.Bold).fontColor('#FFFFFF')
          .width(40).height(40).textAlign(TextAlign.Center)
          .backgroundColor(p.color).borderRadius(10)
        Column({ space: 2 }) {
          Text(p.name).fontSize(15).fontColor(Theme.text())
          Text(p.useHint).fontSize(12).fontColor(Theme.muted()).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.statusTick >= 0 ? this.statusText(p) : '').fontSize(12)
            .fontColor(this.statusTick >= 0 && this.savedState(p) ? '#34C759' : Theme.muted())
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Text(this.statusTick >= 0 && this.savedState(p) ? '已登录' : '未登录').fontSize(12)
          .fontColor(this.statusTick >= 0 && this.savedState(p) ? '#34C759' : Theme.muted())
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .backgroundColor(Theme.glass()).borderRadius(10)
          .border({ width: 1, color: Theme.controlBorder() })
      }.width('100%')
      Row({ space: 8 }) {
        Button('前往登录').layoutWeight(1).height(36).borderRadius(18).fontSize(13)
          .backgroundColor(Theme.primaryBlue()).fontColor('#FFFFFF')
          .onClick(() => {
            NavStore.push('PlatformLogin', { platformId: p.id });
          })
        Button(this.checkingId === p.id ? '检查中…' : '检查有效').layoutWeight(1).height(36)
          .borderRadius(18).fontSize(13).backgroundColor(Theme.glass()).fontColor(Theme.text())
          .border({ width: 1, color: Theme.controlBorder() })
          .onClick(() => {
            this.doCheck(p);
          })
        if (this.statusTick >= 0 && this.savedState(p)) {
          Button('退出').width(64).height(36).borderRadius(18).fontSize(13)
            .backgroundColor(Theme.glass()).fontColor(Theme.dangerText())
            .border({ width: 1, color: Theme.controlBorder() })
            .onClick(() => {
              this.doClear(p);
            })
        }
      }.width('100%')
      if (p.id === 'bilibili') {
        if (this.qrMatrix.length > 0) {
          Column() {
            ForEach(this.qrMatrix, (row: boolean[], y: number) => {
              Row() {
                ForEach(row, (cell: boolean, x: number) => {
                  Column().width(5).height(5)
                    .backgroundColor(cell ? '#000000' : '#FFFFFF')
                }, (cell: boolean, x: number) => `${y}-${x}`)
              }
            }, (row: boolean[], y: number) => `qr-${y}`)
          }.padding(10).backgroundColor('#FFFFFF').borderRadius(8)
        }
        if (this.qrState.length > 0) {
          Text(this.qrState).fontSize(12).fontColor(Theme.muted())
        }
        Row({ space: 8 }) {
          Button('生成登录二维码').layoutWeight(1).height(36).borderRadius(18).fontSize(13)
            .backgroundColor(Theme.primaryBlue()).fontColor('#FFFFFF')
            .onClick(() => {
              this.startBiliQr();
            })
          if (this.qrMatrix.length > 0) {
            Button('取消').width(64).height(36).borderRadius(18).fontSize(13)
              .backgroundColor(Theme.glass()).fontColor(Theme.text())
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.stopQrPoll();
                this.qrMatrix = [];
                this.qrState = '';
              })
          }
        }.width('100%')
      }
    }.padding(12).backgroundColor(Theme.surface()).borderRadius(12)
    .alignItems(HorizontalAlign.Start).width('100%')
  }

  build(): void {
    List({ scroller: PageScrollers.platformAccounts, space: 10 }) {
        ListItem() {
          Column().width('100%').height(this.topInsetVp + 56)
        }
        ListItem() {
          Column({ space: 8 }) {
            Text('账号与登录').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
            Text('登录后保存的登录信息供本地解析与嗅探使用，只存本机。应用不会读取密码和验证码。')
              .fontSize(12).fontColor(Theme.muted())
            TextInput({ text: this.searchText, placeholder: '搜索平台' })
              .backgroundColor(Theme.inputBg())
              .border({ width: 1, color: Theme.controlBorder() })
              .height(40).borderRadius(20).padding({ left: 16, right: 16 }).fontSize(14)
              .onChange((value: string) => {
                this.searchText = value;
              })
          }.alignItems(HorizontalAlign.Start).width('100%')
        }
        ForEach(PLATFORM_GROUPS, (group: string) => {
          if (this.filtered(group).length > 0) {
            ListItem() {
              Text(group).fontSize(14).fontWeight(FontWeight.Bold).fontColor(Theme.text())
                .padding({ top: 8, bottom: 2 })
            }
            ForEach(this.filtered(group), (p: PlatformAccount) => {
              ListItem() {
                this.platformRow(p)
              }
            }, (p: PlatformAccount) => p.id)
          }
        }, (group: string) => group)
        ListItem() {
          Column().width('100%').height(24)
        }
      }.width('100%').height('100%').padding({ left: 16, right: 16 })
      .backgroundColor(Theme.background())
  }
}

/**
 * 平台网页登录页（独立压栈页）：顶栏自排返回/平台名/保存登录/关闭，
 * 不再叠在平台账号页原生标题栏下（r1075 真机重叠根因）。
 * 返回/关闭/侧滑都只 pop 一层回平台账号列表。
 */
@Component
export struct PlatformLoginPage {
  platformIdParam: string = '';
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  @State backToggleOn: boolean = false;
  /** 第三方登录被拦提示（Google/Facebook/Apple 内嵌白屏，r1078 真机 Patreon） */
  @State blockedNotice: string = '';
  /** 白屏/超时/加载失败兜底提示，空=不显示重试条 */
  @State loadHint: string = '';
  private webController: webview.WebviewController = new webview.WebviewController();
  private lastPopAt: number = 0;
  private loadTimer: number = -1;
  private blankTimer: number = -1;
  private navGen: number = 0;

  aboutToDisappear(): void {
    this.clearLoadTimers();
  }

  private clearLoadTimers(): void {
    if (this.loadTimer >= 0) {
      clearTimeout(this.loadTimer);
      this.loadTimer = -1;
    }
    if (this.blankTimer >= 0) {
      clearTimeout(this.blankTimer);
      this.blankTimer = -1;
    }
  }

  private hostOf(url: string): string {
    const m: RegExpMatchArray | null = url.match(/^https?:\/\/([^\/:?#]+)/i);
    return m !== null ? m[1].toLowerCase() : '';
  }

  /**
   * 第三方登录拦截：Google 拒绝内嵌 WebView OAuth（真机白屏），
   * Facebook/Apple 同类。YouTube 本身即 Google 登录不拦死，
   * 靠 embedNote 提示 + 白屏兜底引导浏览器页；Facebook 平台本身同理。
   * 返回提示文案，空=放行。
   */
  private thirdPartyBlock(url: string): string {
    const p: PlatformAccount | null = this.platform();
    const host: string = this.hostOf(url);
    const lower: string = url.toLowerCase();
    const isGoogle: boolean = host === 'accounts.google.com' ||
      host === 'accounts.youtube.com' ||
      (host.endsWith('.google.com') && lower.indexOf('/o/oauth2') >= 0);
    if (isGoogle && (p === null || p.id !== 'youtube')) {
      return 'Google 不让在应用内登录，已拦下避免白屏。请改用邮箱密码登录；' +
        '只能用 Google 登录的，去浏览器页登录后再回来保存。';
    }
    const isFacebook: boolean = (host === 'www.facebook.com' || host === 'm.facebook.com' ||
      host === 'facebook.com') &&
      (lower.indexOf('/dialog/oauth') >= 0 || lower.indexOf('/login') >= 0);
    if (isFacebook && (p === null || p.id !== 'facebook')) {
      return 'Facebook 第三方登录在应用内可能白屏，已拦下。请改用邮箱密码登录；' +
        '只能用 Facebook 登录的，去浏览器页登录后再回来保存。';
    }
    if (host === 'appleid.apple.com' && lower.indexOf('/auth') >= 0) {
      return 'Apple 第三方登录在应用内可能白屏，已拦下。请改用邮箱密码登录；' +
        '只能用 Apple 登录的，去浏览器页登录后再回来保存。';
    }
    return '';
  }

  private onNavBegin(url: string): void {
    this.navGen++;
    const gen: number = this.navGen;
    this.loadHint = '';
    this.clearLoadTimers();
    // 加载超时兜底：15 秒没到 onPageEnd 就出重试条，不留无提示白屏
    this.loadTimer = setTimeout(() => {
      if (gen === this.navGen) {
        this.loadHint = '页面加载很久没出来，可能是被站点拦截或网络慢。';
        logInfo(`[platform] login load timeout id=${this.platformIdParam}`);
      }
    }, 15000);
  }

  private onNavEnd(url: string): void {
    const gen: number = this.navGen;
    this.clearLoadTimers();
    if (url.length === 0 || url.indexOf('about:blank') >= 0) {
      return;
    }
    // 空白兜底：等 SPA 渲染 2.5 秒后查正文/控件/图/画布，全空判白屏
    this.blankTimer = setTimeout(async () => {
      if (gen !== this.navGen) {
        return;
      }
      try {
        const raw: string = await this.webController.runJavaScript(
          'try{(function(){var b=document.body;if(!b)return "blank";' +
          'var t=(b.innerText||"").trim().length;' +
          'var n=b.querySelectorAll("input,button,a,img,canvas,svg,video,iframe").length;' +
          'return (t<5&&n===0)?"blank":"ok";})()}catch(e){"ok"}');
        if (gen === this.navGen && `${raw}`.indexOf('blank') >= 0) {
          this.loadHint = '页面一片空白，可能是被站点拦截（如 Google 登录）。' +
            '点重试，或回登录页改用邮箱密码；还不行去浏览器页登录。';
          logInfo(`[platform] login blank id=${this.platformIdParam}`);
        }
      } catch (e) {
      }
    }, 2500);
  }

  private retryLoad(): void {
    this.loadHint = '';
    try {
      this.webController.refresh();
    } catch (e) {
    }
  }

  private backToLogin(): void {
    const p: PlatformAccount | null = this.platform();
    this.loadHint = '';
    this.blockedNotice = '';
    if (p !== null) {
      try {
        this.webController.loadUrl(p.loginUrl);
      } catch (e) {
      }
    }
  }

  private platform(): PlatformAccount | null {
    for (const p of PLATFORM_ACCOUNTS) {
      if (p.id === this.platformIdParam) {
        return p;
      }
    }
    return null;
  }

  private async saveLogin(): Promise<void> {
    const p: PlatformAccount | null = this.platform();
    if (p === null) {
      this.popOnce();
      return;
    }
    if (p.id === 'ali') {
      // 阿里登录态在 localStorage token 不在 Cookie（r1077 真机已登录误报根因）：
      // 先扫当前页 localStorage 只回布尔，再双 profile 多 origin 实查兜底
      let saved: boolean = false;
      try {
        const raw: string = await this.webController.runJavaScript(
          'try{(function(){function scan(st){try{for(var i=0;i<st.length;i++){' +
          'var k=st.key(i);if(k&&(k==="token"||k.toLowerCase().indexOf("token")>=0)){' +
          'var v=st.getItem(k);if(v&&v.indexOf("access_token")>=0)return true;}}}' +
          'catch(e){}return false;}' +
          'return scan(localStorage)||scan(sessionStorage);})()}catch(e){false}');
        saved = `${raw}`.indexOf('true') >= 0;
      } catch (e) {
      }
      if (!saved) {
        saved = await AliShare.hasSavedAuth();
      }
      logInfo(`[platform] save id=ali saved=${saved ? 1 : 0}`);
      if (!saved) {
        promptAction.showToast({ message: '还没读到登录信息，先完成登录再保存' });
        return;
      }
      await PlatformAccounts.markAliSaved(true);
      // 顺手同步云端，失败不挡保存、如实提示
      const syncText: string = await AliShare.uploadTokenToCloud();
      const synced: boolean = syncText.indexOf('已存到自有服务器') >= 0;
      promptAction.showToast({
        message: synced ? '阿里云盘登录已保存并同步云端' :
          `阿里云盘登录已保存，云端同步未完成：${syncText}`
      });
      this.popOnce();
      return;
    }
    let saved: boolean = PlatformAccounts.hasLogin(p);
    if (!saved && (p.id === 'telegram' || p.id === 'discord')) {
      // 登录态主要在 localStorage，扫键存在性只回布尔
      try {
        const raw: string = await this.webController.runJavaScript(
          'try{(function(){for(var i=0;i<localStorage.length;i++){' +
          'var k=localStorage.key(i);if(!k)continue;' +
          'if(k==="token"||k.indexOf("auth_key")>=0||k==="user_auth"){' +
          'var v=localStorage.getItem(k);if(v&&v.length>8)return true;}}' +
          'return false;})()}catch(e){false}');
        saved = `${raw}`.indexOf('true') >= 0;
      } catch (e) {
      }
      if (saved) {
        await PlatformAccounts.markLocalSaved(p.id, true);
      }
    }
    logInfo(`[platform] save id=${p.id} saved=${saved ? 1 : 0}`);
    promptAction.showToast({
      message: saved ? `${p.name} 登录已保存` : '还没读到登录信息，先完成登录再保存'
    });
    if (saved) {
      this.popOnce();
    }
  }

  private popOnce(): void {
    const now: number = Date.now();
    if (now - this.lastPopAt < 350) {
      return;
    }
    this.lastPopAt = now;
    NavStore.pop();
  }

  build(): void {
    Column() {
      Row({ space: 8 }) {
        Toggle({ type: ToggleType.Button, isOn: $$this.backToggleOn }) {
          SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([Theme.text()])
        }.width(40).height(40).borderRadius(20)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .border({ width: 1, color: Theme.controlBorder() })
        .systemMaterial(Theme.barMaterial())
        .onChange(() => {
          this.backToggleOn = false;
          this.popOnce();
        })
        Text(this.platform() !== null ? `${this.platform()!.name} 登录` : '平台登录')
          .fontSize(17).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .layoutWeight(1).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Button('保存登录').height(36).borderRadius(18).fontSize(13)
          .padding({ left: 14, right: 14 })
          .backgroundColor(Theme.primaryBlue()).fontColor('#FFFFFF')
          .onClick(() => {
            this.saveLogin();
          })
        Button('关闭').height(36).borderRadius(18).fontSize(13)
          .padding({ left: 14, right: 14 })
          .backgroundColor(Theme.glass()).fontColor(Theme.text())
          .border({ width: 1, color: Theme.controlBorder() })
          .onClick(() => {
            this.popOnce();
          })
      }.width('100%')
      .padding({ left: 16, right: 16, top: this.topInsetVp + 8, bottom: 8 })
      .alignItems(VerticalAlign.Center)
      Text(this.platform() !== null ? this.platform()!.loginUrl : '').fontSize(11)
        .fontColor(Theme.muted()).width('100%').padding({ left: 16, right: 16 }).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('请在网页内手动完成官方登录，完成后点「保存登录」。应用不会读取密码和验证码。' +
        (this.platform() !== null && this.platform()!.embedNote.length > 0 ?
          this.platform()!.embedNote + '。' : ''))
        .fontSize(12).fontColor('#B26A00').width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .backgroundColor('rgba(255, 149, 0, 0.12)')
      if (this.blockedNotice.length > 0) {
        Text(this.blockedNotice).fontSize(12).fontColor('#B3261E').width('100%')
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .backgroundColor('rgba(255, 59, 48, 0.10)')
      }
      if (this.loadHint.length > 0) {
        Row({ space: 8 }) {
          Text(this.loadHint).fontSize(12).fontColor(Theme.text()).layoutWeight(1)
          Button('重试').height(32).borderRadius(16).fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor(Theme.primaryBlue()).fontColor('#FFFFFF')
            .onClick(() => {
              this.retryLoad();
            })
          Button('回登录页').height(32).borderRadius(16).fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor(Theme.glass()).fontColor(Theme.text())
            .border({ width: 1, color: Theme.controlBorder() })
            .onClick(() => {
              this.backToLogin();
            })
        }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .alignItems(VerticalAlign.Center)
      }
      if (this.platform() !== null) {
        Web({ src: this.platform()!.loginUrl, controller: this.webController })
          .layoutWeight(1).width('100%')
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .onLoadIntercept((event: OnLoadInterceptEvent) => {
            try {
              const req: WebResourceRequest = event.data;
              if (!req.isMainFrame()) {
                return false;
              }
              const notice: string = this.thirdPartyBlock(req.getRequestUrl());
              if (notice.length > 0) {
                this.blockedNotice = notice;
                logInfo(`[platform] login third-party blocked id=${this.platformIdParam}`);
                promptAction.showToast({ message: '已拦下第三方登录，避免白屏' });
                return true;
              }
            } catch (e) {
            }
            return false;
          })
          .onPageBegin((event: OnPageBeginEvent) => {
            this.onNavBegin(event.url ?? '');
          })
          .onPageEnd((event: OnPageEndEvent) => {
            this.onNavEnd(event.url ?? '');
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            try {
              if (event.request && event.request.isMainFrame()) {
                this.clearLoadTimers();
                this.loadHint = '页面加载失败，可能是被站点拦截或网络问题。';
                logInfo(`[platform] login load error id=${this.platformIdParam}`);
              }
            } catch (e) {
            }
          })
          .onControllerAttached(() => {
            // 网盘等站移动 UA 只给宣传页/推广页，桌面 UA 才出登录表单
            const p: PlatformAccount | null = this.platform();
            try {
              this.webController.setCustomUserAgent(p !== null && p.desktopUa === true ?
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
                '(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36' : '');
            } catch (e) {
            }
          })
      }
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
