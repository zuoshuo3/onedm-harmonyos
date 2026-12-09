/**
 * 导航取流器（r236）：隐藏的取流 WebView，用真实导航拉 HLS 清单。
 *
 * 背景：CDN（Cloudflare）按 TLS 指纹拦原生 @ohos.net.http 和 FFmpeg/OpenSSL（403），
 * WebView fetch 拉 .m3u8 又被 CORS 拦（CDN 的 CORS 头时有时无），startDownload 不带
 * Referer 被 403（WebDownloadErrorCode 36），编程式锚点点击在 ArkWeb 里只导航、不触发
 * 下载（r234/r235 日志：点击后 WebView 直接导航到了 .m3u8 地址）。华为浏览器能下，是因为
 * 它就是浏览器本身——请求从浏览器自己的网络栈发出，自带真实 TLS 指纹 + Referer + Cookie。
 * 第三方应用拿不到内核级拦截（onInterceptRequest 只能由应用提供响应，看不到网络回包，
 * SDK web.d.ts 已核实），最接近的办法就是让浏览器自己去导航：loadUrl(url, [Referer])
 * 是真实的浏览器导航，请求从浏览器网络栈发出（指纹 + Referer + Cookie 全是浏览器的），
 * 又不走 fetch 所以不触发 CORS。清单是文本，导航后直接读 document.body.innerText 就是
 * 清单正文。分片/密钥是二进制，导航会触发浏览器下载——那条路由在 WebViewDownloader
 *（页面内隐藏 iframe 导航）。只用于 HLS 清单；其他路径不动。隐藏 WebView 挂不上时
 * 调用方退回 WebView fetch。
 */
import webview from '@ohos.web.webview';
import { logInfo, logWarn } from '../utils/Logger';
import { isWebViewUnavailableError, makeWebViewUnavailableError } from '../utils/HttpClient';
import { WebViewFetcher } from './WebViewFetcher';

export class NavWebFetcher {
  /** 隐藏 WebView 的控制器（BrowserLite 里那个 1x1 透明 Web 挂上后才有）。 */
  private static controller: webview.WebviewController | null = null;
  /** 正在等的清单导航（一次只拉一个清单，串行）。 */
  private static pendingTextUrl: string = '';
  private static pendingTextResolve: ((text: string) => void) | null = null;
  private static pendingTextReject: ((err: Error) => void) | null = null;
  private static pendingTextTimer: number = 0;
  private static readonly TIMEOUT_MS: number = 30000;

  static setController(c: webview.WebviewController | null): void {
    NavWebFetcher.controller = c;
    if (c) {
      logInfo('取流 WebView 已挂载（导航取清单）');
    }
  }

  static hasController(): boolean {
    return NavWebFetcher.controller !== null;
  }

  private static readonly PROBE_TIMEOUT_MS: number = 1500;

  /**
   * r523：探针——取流 Web 控制器在、且还关联着 Web 组件才算可用。
   * 与 WebViewFetcher.probeAttached 同手法（runJavaScript('0') 探活，
   * 1500ms 竞速超时算不可用）。hasController() 只看引用非空：组件已随
   * 浏览器页弹出销毁后引用仍在（本类从无清零点），引用非空 ≠ 能干活。
   */
  static probeAttached(): Promise<boolean> {
    const c: webview.WebviewController | null = NavWebFetcher.controller;
    if (!c) {
      return Promise.resolve(false);
    }
    let probe: Promise<boolean>;
    try {
      probe = c.runJavaScript('0').then(
        (): boolean => true,
        (e: Error): boolean => !isWebViewUnavailableError(e.message ?? ''));
    } catch (e) {
      return Promise.resolve(!isWebViewUnavailableError((e as Error).message ?? ''));
    }
    const timeout: Promise<boolean> = new Promise<boolean>((resolve: (v: boolean) => void) => {
      setTimeout(() => resolve(false), NavWebFetcher.PROBE_TIMEOUT_MS);
    });
    return Promise.race([probe, timeout]);
  }

  /**
   * 隐藏 Web 的 onErrorReceive 调这里：导航本身失败（断网/DNS/SSL 等），记下错误码与说明，
   * 正在等的 fetchText 立刻失败（不用等 30 秒超时），调用方退回 WebView fetch。
   */
  static onNavError(code: number, info: string, url: string): void {
    logWarn(`导航取清单出错: 码=${code} 说明=${info} 地址=${url.substring(0, 120)}`);
    if (!NavWebFetcher.pendingTextReject) {
      return;
    }
    const reject: (err: Error) => void = NavWebFetcher.pendingTextReject;
    NavWebFetcher.pendingTextResolve = null;
    NavWebFetcher.pendingTextReject = null;
    NavWebFetcher.pendingTextUrl = '';
    clearTimeout(NavWebFetcher.pendingTextTimer);
    reject(new Error(`导航取清单出错（${code}）: ${info}`));
  }

  /**
   * 隐藏 Web 的 onHttpErrorReceive 调这里：导航拿到了 HTTP 错误状态（如 403），记下来，
   * 正在等的 fetchText 立刻失败，调用方退回 WebView fetch。
   */
  static onHttpError(code: number, url: string): void {
    logWarn(`导航取清单 HTTP 错误: 状态=${code} 地址=${url.substring(0, 120)}`);
    if (!NavWebFetcher.pendingTextReject) {
      return;
    }
    const reject: (err: Error) => void = NavWebFetcher.pendingTextReject;
    NavWebFetcher.pendingTextResolve = null;
    NavWebFetcher.pendingTextReject = null;
    NavWebFetcher.pendingTextUrl = '';
    clearTimeout(NavWebFetcher.pendingTextTimer);
    reject(new Error(`导航取清单 HTTP 错误: ${code}`));
  }

  /**
   * 隐藏 Web 的 onPageEnd 调这里：导航完成，读当前文档正文交给等着的 fetchText。
   * （about:blank 等无关导航在没人等时直接忽略；导航到 403 错误页时正文是错误页，
   * 调用方按“不是 m3u8”认出来，不会当清单解析。）
   * r237：innerText 改成 textContent——innerText 是“渲染出的文本”，依赖布局；隐藏
   * WebView 是 1x1 透明、不做布局，innerText 恒为空（用户 11:13 日志：导航 1 秒就
   * 回来却是“播放列表为空”）。textContent 是原始文本内容，不依赖渲染。另带回当前
   * URL 与来源标记（TC=textContent / IT=innerText / DE=documentElement），记日志备查。
   */
  static onPageEnd(): void {
    if (!NavWebFetcher.pendingTextResolve || !NavWebFetcher.pendingTextReject) {
      return;
    }
    const resolve: (text: string) => void = NavWebFetcher.pendingTextResolve;
    const reject: (err: Error) => void = NavWebFetcher.pendingTextReject;
    NavWebFetcher.pendingTextResolve = null;
    NavWebFetcher.pendingTextReject = null;
    NavWebFetcher.pendingTextUrl = '';
    clearTimeout(NavWebFetcher.pendingTextTimer);
    const c: webview.WebviewController | null = NavWebFetcher.controller;
    if (!c) {
      reject(new Error('取流 WebView 未就绪'));
      return;
    }
    try {
      const js: string = '(function(){try{var u=location.href;var b=document.body;' +
        'var t=\'\';var src=\'\';' +
        'if(b){t=b.textContent||\'\';src=\'TC\';' +
        'if(!t){t=b.innerText||\'\';src=\'IT\';}}' +
        'if(!t){var d=document.documentElement;if(d){t=d.textContent||\'\';src=\'DE\';}}' +
        'if(!src){src=\'NB\';}' +
        'return u+\'\\n\'+src+\':\'+t;}catch(e){return \'err:\'+e.message;}})()';
      c.runJavaScript(js)
        .then((ret: string): void => {
          if (typeof ret === 'string' && ret.indexOf('err:') === 0) {
            reject(new Error(ret));
            return;
          }
          // runJavaScript 返回的字符串结果是 JSON 编码的（带引号、\n 转义），先解码；
          // 不是 JSON 编码时直接用原值（去首尾引号）。不用 JSON.parse（ArkTS 禁 unknown）。
          let raw: string = ret ?? '';
          if (raw.length >= 2 && raw.startsWith('"') && raw.endsWith('"')) {
            raw = raw.substring(1, raw.length - 1)
              .replace(/\\n/g, '\n')
              .replace(/\\t/g, '\t')
              .replace(/\\r/g, '\r')
              .replace(/\\"/g, '"')
              .replace(/\\\\/g, '\\');
          } else {
            raw = raw.replace(/^"|"$/g, '');
          }
          const nl: number = raw.indexOf('\n');
          let pageUrl: string = '';
          let text: string = raw;
          if (nl >= 0) {
            pageUrl = raw.substring(0, nl);
            text = raw.substring(nl + 1);
          }
          let src: string = '';
          if (text.length >= 3 && (text.startsWith('TC:') || text.startsWith('IT:') || text.startsWith('DE:') || text.startsWith('NB:'))) {
            src = text.substring(0, 2);
            text = text.substring(3);
          }
          logInfo(`导航取清单完成: 页=${pageUrl.substring(0, 100)} 来源=${src} 长度=${text.length} 开头=${text.substring(0, 60).replace(/\n/g, ' ')}`);
          resolve(text);
        })
        .catch((e: Error) => {
          reject(new Error(e.message));
        });
    } catch (e) {
      const msg: string = (e as Error).message;
      // r519：分离类错误按应用真实前后台打标记（真后台才 WEBVIEW_UNAVAILABLE）
      reject(isWebViewUnavailableError(msg) ?
        makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
        new Error(`读清单正文失败: ${msg}`));
    }
  }

  /**
   * 导航拉文本（.m3u8 清单）：loadUrl 带 Referer，onPageEnd 后读 innerText。
   * 不走 fetch（无 CORS），不走 startDownload（带 Referer）。超时 30 秒。
   * r523：进门先探活——控制器已分离时 loadUrl 会被静默吞掉、onPageEnd/
   * onError 永不来，只能干等满 30 秒超时（r522 真机实证，且超时是普通
   * 错误、无分离标记，上层无从重评场景）。探针阴性立刻按应用前后台
   * 口径快速失败（前台 = WEBVIEW_DETACHED），调用方据此触发场景重评、
   * 本轮改走宿主链。健康控制器探针毫秒级返回，不给正常路径加可感延时。
   */
  static async fetchText(url: string, referer: string): Promise<string> {
    if (!NavWebFetcher.controller) {
      throw new Error('取流 WebView 未就绪');
    }
    if (NavWebFetcher.pendingTextResolve) {
      throw new Error('取流 WebView 正忙');
    }
    if (!(await NavWebFetcher.probeAttached())) {
      throw makeWebViewUnavailableError(WebViewFetcher.isAppForeground());
    }
    return NavWebFetcher.fetchTextNow(url, referer);
  }

  /** fetchText 的原实现（判空/正忙检查与挂起登记逐字不变，进门探活在外层）。 */
  private static fetchTextNow(url: string, referer: string): Promise<string> {
    return new Promise<string>((resolve: (text: string) => void,
      reject: (err: Error) => void) => {
      const c: webview.WebviewController | null = NavWebFetcher.controller;
      if (!c) {
        reject(new Error('取流 WebView 未就绪'));
        return;
      }
      if (NavWebFetcher.pendingTextResolve) {
        reject(new Error('取流 WebView 正忙'));
        return;
      }
      NavWebFetcher.pendingTextUrl = url;
      NavWebFetcher.pendingTextResolve = resolve;
      NavWebFetcher.pendingTextReject = reject;
      NavWebFetcher.pendingTextTimer = setTimeout(() => {
        if (NavWebFetcher.pendingTextResolve && NavWebFetcher.pendingTextReject) {
          const rej: (err: Error) => void = NavWebFetcher.pendingTextReject;
          NavWebFetcher.pendingTextResolve = null;
          NavWebFetcher.pendingTextReject = null;
          NavWebFetcher.pendingTextUrl = '';
          rej(new Error('导航取清单超时'));
        }
      }, NavWebFetcher.TIMEOUT_MS);
      try {
        const headers: Array<webview.WebHeader> = [];
        if (referer.length > 0) {
          headers.push({ headerKey: 'Referer', headerValue: referer });
        }
        logInfo(`导航取清单: ${url.substring(0, 120)}`);
        c.loadUrl(url, headers);
      } catch (e) {
        const msg: string = (e as Error).message;
        NavWebFetcher.pendingTextResolve = null;
        NavWebFetcher.pendingTextReject = null;
        NavWebFetcher.pendingTextUrl = '';
        clearTimeout(NavWebFetcher.pendingTextTimer);
        reject(isWebViewUnavailableError(msg) ?
          makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
          new Error(`导航失败: ${msg}`));
      }
    });
  }
}
