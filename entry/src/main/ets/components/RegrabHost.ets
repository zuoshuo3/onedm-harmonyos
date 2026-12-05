/**
 * r401：失败任务重试前「重抓新鲜直链」的隐藏 Web 宿主（首页与任务详情页共用）。
 *
 * 背景：浏览器抓取的视频任务用的是带签名的 MP4 直链，签名过期后点重试、
 * 拿旧链接必然再失败一遍。本组件在重试前先把任务的来源页（task.referer，
 * 派发时存的就是抓取页面的完整地址）在隐藏 Web 里重新跑一遍，按
 * BrowserLite.collectDomVideoSources 的同款 DOM 读法读出播放器 JS 设上去的
 * <video> 当前地址，挑一条新鲜直链回给调用方；调用方拿到才换链重试，
 * 拿不到就停下、不许回退旧链接。
 *
 * 挂载与时序照 TaskDialogs 里 ShareParseDialog 的常驻隐藏 Web（r315 起的
 * 写法）：Web 常驻挂载、控制器只建一个长期持有，onControllerAttached 只
 * 登记就绪、不发导航；导航由 regrab() 在控制器就绪后按需 loadUrl，并带
 * 一次 about:blank 安全网重发。Web 用 position 绝对定位 + 固定 360×720vp
 * 脱离父容器尺寸测量，透明且不接手势，用户看不见它。
 */
import webview from '@ohos.web.webview';
import { WebNetErrorList } from '@ohos.web.netErrorList';
import { logInfo, logWarn } from '../utils/Logger';

/** 重抓结果：ok=true 时 newUrl 为新鲜直链；ok=false 时 reason 是给用户看的原因 */
export interface RegrabResult {
  ok: boolean;
  newUrl: string;
  reason: string;
}

/** 重抓函数签名（宿主经 registerRegrab 交给挂载方，与 ShareParseDialog 的 registerWebExtractor 同款） */
export type RegrabFn = (referer: string, oldUrl: string) => Promise<RegrabResult>;

/**
 * DOM 读源脚本：与 BrowserLite.collectDomVideoSources 的脚本同源——
 * 每个 <video> 取 currentSrc/src，其内 <source> 取 src，同源 iframe 也扫。
 * 返回 JSON 字符串数组（未过滤，过滤与解包在 ArkTS 侧做，与浏览器侧同口径）。
 *
 * r474 追加一层页面文本扫描：有些站的播放器把 m3u8 清单地址写在页面
 * 脚本/JSON 里、<video> 上读不到（blob 播法），故再扫一遍整页 innerHTML
 * 里明文出现的 http(s) 地址，去查询串后以 .m3u8 结尾的并入同一候选数组
 * （innerHTML 序列化会把 & 写成 &amp;，先还原再交回）。类型过滤仍在
 * ArkTS 侧 parseCandidates 做，非 m3u8 任务不会收到这批候选。
 */
const REGRAB_DOM_SCRIPT: string = `(function(){var out=[];` +
  `function scan(d){try{var vs=d.querySelectorAll('video');` +
  `for(var i=0;i<vs.length;i++){var v=vs[i];var s='';` +
  `try{s=v.currentSrc||v.src||'';}catch(e){}` +
  `if(s)out.push(s);` +
  `var ss=v.querySelectorAll('source');` +
  `for(var j=0;j<ss.length;j++){var s2='';` +
  `try{s2=ss[j].src||ss[j].getAttribute('src')||'';}catch(e){}` +
  `if(s2)out.push(s2);}}}catch(e){}}` +
  `scan(document);` +
  `try{var frs=document.querySelectorAll('iframe');` +
  `for(var k=0;k<frs.length;k++){try{var fd=frs[k].contentDocument;if(fd)scan(fd);}catch(e){}}}catch(e){}` +
  `try{var html=document.documentElement.innerHTML||'';var pos=0;` +
  `while(true){var hs=html.indexOf('http',pos);if(hs<0){break;}` +
  `var he=hs;while(he<html.length){var hc=html.charAt(he);` +
  `if(hc===' '||hc==='"'||hc==="'"||hc==='<'||hc==='>'||hc===String.fromCharCode(92)){break;}he++;}` +
  `var hu=html.substring(hs,he).split('&amp;').join('&');` +
  `var hp=hu.split('?')[0].split('#')[0].toLowerCase();` +
  `if((hu.indexOf('http://')===0||hu.indexOf('https://')===0)&&hp.endsWith('.m3u8')){out.push(hu);}` +
  `pos=he>hs?he:hs+4;}}catch(e){}` +
  `return JSON.stringify(out);})()`;

/** 去掉查询串与锚点 */
function rgStripQuery(url: string): string {
  let end: number = url.length;
  const q: number = url.indexOf('?');
  if (q >= 0 && q < end) {
    end = q;
  }
  const h: number = url.indexOf('#');
  if (h >= 0 && h < end) {
    end = h;
  }
  return url.substring(0, end);
}

/** 取 URL 的路径段（scheme://host 之后的部分，已去查询串）；解析不出时退回整串去查询串 */
function rgPathOf(url: string): string {
  const bare: string = rgStripQuery(url);
  const schemeEnd: number = bare.indexOf('://');
  if (schemeEnd < 0) {
    return bare;
  }
  const slash: number = bare.indexOf('/', schemeEnd + 3);
  return slash >= 0 ? bare.substring(slash) : '/';
}

@Component
export struct RegrabHost {
  /** 挂载方接收重抓函数的回调（aboutToAppear 时登记） */
  registerRegrab: (fn: RegrabFn) => void = () => {};
  private webController: webview.WebviewController = new webview.WebviewController();
  /** 控制器已挂载（onControllerAttached 已回） */
  private webAttached: boolean = false;
  /** 本次重抓进行中（同时只跑一次） */
  private busy: boolean = false;
  /** 本次重抓是否已收尾 */
  private settled: boolean = true;
  private targetReferer: string = '';
  private oldUrl: string = '';
  /** 目标导航是否已发出 */
  private loadIssued: boolean = false;
  /** 安全网是否已重发过一次导航（最多一次） */
  private reloadIssued: boolean = false;
  /** 目标页是否已 pageEnd（pageEnd 前读 DOM 必为空，不计空轮） */
  private pageEnded: boolean = false;
  /** pageEnd 后连续读到空候选的轮数（播放器设 src 有延迟，给约 4 秒宽限） */
  private emptyPolls: number = 0;
  private resolveFn: ((r: RegrabResult) => void) | null = null;
  private pollTimer: number = -1;
  private deadlineTimer: number = -1;

  aboutToAppear(): void {
    this.registerRegrab((referer: string, oldUrl: string): Promise<RegrabResult> => this.regrab(referer, oldUrl));
  }

  aboutToDisappear(): void {
    if (!this.settled) {
      this.settle({ ok: false, newUrl: '', reason: '页面已关闭' });
    }
  }

  /**
   * 重抓入口：隐藏 Web 加载 referer 页面，800ms 一轮读 DOM 候选，
   * 总超时 20 秒。成功/失败都经 settle 收尾，Promise 必 resolve 不 reject。
   */
  regrab(referer: string, oldUrl: string): Promise<RegrabResult> {
    return new Promise<RegrabResult>((resolve: (r: RegrabResult) => void) => {
      if (this.busy) {
        resolve({ ok: false, newUrl: '', reason: '已有链接刷新进行中' });
        return;
      }
      this.busy = true;
      this.settled = false;
      this.resolveFn = resolve;
      this.targetReferer = referer;
      this.oldUrl = oldUrl;
      this.loadIssued = false;
      this.reloadIssued = false;
      this.pageEnded = false;
      this.emptyPolls = 0;
      logInfo(`Regrab start referer=${this.targetReferer}`);
      this.tryLoad();
      this.pollTimer = setInterval(() => {
        this.poll();
      }, 800);
      this.deadlineTimer = setTimeout(() => {
        this.settle({ ok: false, newUrl: '', reason: '原页面打开超时' });
      }, 20000);
    });
  }

  /** 发出目标导航（只发一次）；控制器还没挂上时等 onControllerAttached 补发 */
  private tryLoad(): void {
    if (this.settled || this.loadIssued || this.targetReferer.length === 0) {
      return;
    }
    if (!this.webAttached) {
      return;
    }
    this.loadIssued = true;
    try {
      this.webController.loadUrl(this.targetReferer);
    } catch (e) {
      logWarn(`Regrab 加载失败: ${(e as Error).message}`);
    }
  }

  /** 轮询：导航安全网 + pageEnd 后读 DOM 候选并选链 */
  private poll(): void {
    if (this.settled) {
      return;
    }
    if (!this.loadIssued) {
      this.tryLoad();
      return;
    }
    if (!this.pageEnded) {
      // 安全网：导航发出 3 秒后页面还停在 about:blank 就重发一次（最多一次）
      if (!this.reloadIssued) {
        let cur: string = '';
        try {
          cur = this.webController.getUrl();
        } catch (e) {
          cur = '';
        }
        if (cur === '' || cur === 'about:blank') {
          this.reloadIssued = true;
          try {
            this.webController.loadUrl(this.targetReferer);
            logInfo('Regrab reload issued');
          } catch (e) {
            // 控制器异常等超时收尾
          }
        }
      }
      return;
    }
    try {
      this.webController.runJavaScript(REGRAB_DOM_SCRIPT).then((raw: string) => {
        if (this.settled) {
          return;
        }
        const candidates: string[] = this.parseCandidates(raw);
        if (candidates.length === 0) {
          this.emptyPolls++;
          if (this.emptyPolls >= 5) {
            this.settle({ ok: false, newUrl: '', reason: '原页面里没找到视频直链' });
          }
          return;
        }
        const picked: string = this.pickCandidate(candidates);
        if (picked.length === 0) {
          this.settle({ ok: false, newUrl: '', reason: '原页面里的视频与任务对不上' });
          return;
        }
        this.settle({ ok: true, newUrl: picked, reason: '' });
      }).catch(() => {
        // 页面还没跑起来时读不到，下一轮再试
      });
    } catch (e) {
      // 控制器没挂上时调用会抛，等下一轮
    }
  }

  /** 解包 runJavaScript 的字符串结果并过滤候选（口径与 collectDomVideoSources 一致） */
  private parseCandidates(raw: string): string[] {
    let payload: string = (raw ?? '').trim();
    if (payload.startsWith('"')) {
      try {
        payload = JSON.parse(payload) as string;
      } catch (e) {
        payload = '';
      }
    }
    let urls: string[] = [];
    try {
      urls = JSON.parse(payload.length > 0 ? payload : '[]') as string[];
    } catch (e) {
      urls = [];
    }
    // r474：候选类型与任务旧链对齐——旧链（去查询串）以 .m3u8 结尾时只认
    // .m3u8 候选；旧链是 mp4 时保持 r401 口径一字不变（只认 .mp4 /
    // /media/mp4/）。两边互不串味：mp4 任务不会拿到 m3u8、反之亦然。
    const oldIsM3u8: boolean = rgStripQuery(this.oldUrl).toLowerCase().endsWith('.m3u8');
    const out: string[] = [];
    for (const rawUrl of urls) {
      const url: string = (rawUrl ?? '').trim();
      if (url.length === 0 || !url.startsWith('http')) {
        continue;
      }
      const lowerPath: string = url.toLowerCase().split('?')[0].split('#')[0];
      const isVideoFile: boolean = oldIsM3u8 ? lowerPath.endsWith('.m3u8')
        : (lowerPath.endsWith('.mp4') || url.toLowerCase().includes('/media/mp4/'));
      if (!isVideoFile) {
        continue;
      }
      if (!out.includes(url)) {
        out.push(url);
      }
    }
    return out;
  }

  /**
   * 选链：优先「去查询串后路径与任务现 url 一致」的候选（同一文件、签名已刷新）；
   * 没有路径一致的、且候选恰好只有一条时用那条；其余返回空（算拿不到）。
   */
  private pickCandidate(candidates: string[]): string {
    const oldPath: string = rgPathOf(this.oldUrl);
    for (const c of candidates) {
      if (rgPathOf(c) === oldPath) {
        return c;
      }
    }
    if (candidates.length === 1) {
      return candidates[0];
    }
    return '';
  }

  /** 收尾：停表、复位、兑现 Promise（只兑现一次） */
  private settle(r: RegrabResult): void {
    if (this.settled) {
      return;
    }
    this.settled = true;
    this.busy = false;
    if (this.pollTimer !== -1) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.deadlineTimer !== -1) {
      clearTimeout(this.deadlineTimer);
      this.deadlineTimer = -1;
    }
    try {
      this.webController.stop();
    } catch (e) {
      // 忽略
    }
    const fn: ((r: RegrabResult) => void) | null = this.resolveFn;
    this.resolveFn = null;
    if (fn) {
      fn(r);
    }
  }

  build() {
    // 常驻隐藏 Web：position 绝对定位脱离父容器尺寸测量（TaskDialogs r342 同款），
    // 固定 360×720vp 让渲染器能初始化；透明、不接手势，用户看不见。
    Web({ src: 'about:blank', controller: this.webController })
      .position({ x: 0, y: 0 })
      .width(360)
      .height(720)
      .opacity(0)
      .hitTestBehavior(HitTestMode.None)
      .javaScriptAccess(true)
      .domStorageAccess(true)
      .databaseAccess(true)
      .fileAccess(false)
      .mediaPlayGestureAccess(false)
      .onControllerAttached(() => {
        this.webAttached = true;
        // regrab 若先于挂载登记了目标，这里补发（正常路径下重抓在挂载之后，不走这支）
        this.tryLoad();
      })
      .onOverrideUrlLoading((request: WebResourceRequest) => {
        // 非 http(s) 导航（页面跳起 App 等）一律拦下，页面留在原地；about: 放行
        let url: string = '';
        try {
          url = request.getRequestUrl();
        } catch (e) {
          return false;
        }
        if (url.startsWith('http://') || url.startsWith('https://') || url.startsWith('about:')) {
          return false;
        }
        return true;
      })
      .onPageEnd(() => {
        if (!this.settled) {
          this.pageEnded = true;
          this.poll();
        }
      })
      .onErrorReceive((event: OnErrorReceiveEvent) => {
        try {
          if (event.request.isMainFrame()) {
            const errCode: number = event.error.getErrorCode();
            // 未知 scheme（页面跳起 App）不是加载失败，忽略并继续轮询
            if (errCode === WebNetErrorList.ERR_UNKNOWN_URL_SCHEME) {
              return;
            }
            logWarn(`Regrab 主文档加载出错 code=${errCode} info=${event.error.getErrorInfo()}`);
            this.settle({ ok: false, newUrl: '', reason: '原页面打不开' });
          }
        } catch (e) {
          // 读不到错误详情就等超时收尾
        }
      })
  }
}
