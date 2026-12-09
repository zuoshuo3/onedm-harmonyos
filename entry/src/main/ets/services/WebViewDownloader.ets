/**
 * WebView 下载器（r229）：用浏览器自身的下载机制拉文件。
 *
 * 背景：CDN（Cloudflare）按 TLS 指纹拦非浏览器客户端——原生 @ohos.net.http 403、
 * FFmpeg/OpenSSL 也 403（r228 日志已证实）。只有真浏览器（WebView/ArkWeb）的指纹能过。
 * 但 WebView 的 fetch 拉 .ts 分片又被 CORS 拦（CDN 只给 .m3u8 发 CORS 头，不给 .ts 发）。
 * 浏览器“下载”不走 CORS（CORS 只拦 fetch/XHR，不拦导航/下载），所以用浏览器自身的
 * 下载机制拉 .ts 分片：走浏览器自己的网络栈（指纹能过 Cloudflare），又不触发 CORS。
 * r236：触发方式改成页面内隐藏 iframe 导航——startDownload 不带 Referer 会被 CDN
 * 403（36），编程式锚点点击在 ArkWeb 里只导航不下载（r234/r235 日志已证实）；iframe
 * 导航是真实的浏览器导航（指纹 + Referer + Cookie 全是浏览器的），二进制内容浏览器
 * 认不出就触发下载，delegate 接住后 item.start(targetPath) 指定落点。
 * 清单（文本）不走这里，导航取流见 NavWebFetcher。
 *
 * 用法：download(url, targetPath) 返回 Promise，完成后 targetPath 就是下好的文件。
 * 只用于 HLS 分片（HlsDownloader 调）；其他下载路径不动。
 *
 * r516（2026-12-05 真机实测驱动）：前台下载只到约 2.1MB 就无声卡死的根因之一
 * 在这里——iframe 导航对浏览器可直接显示的内容类型（jd60 分片伪装的
 * .css/.svg/.webp/.xml/.json）根本不产生下载，只是把内容显示在隐藏 iframe
 * 里，onBeforeDownload 永不触发，承诺只能等满 90 秒超时（10:50 日志：同批
 * 6 片只有 .woff 的一片秒完，其余 5 片整齐 +90s 报超时）。本轮加“未触发
 * 看门狗”：触发后 30 秒内没被 onBeforeDownload 认领就快速失败，让上层链
 * 立刻推进到下一级，别整批干等。另修同 URL 并发复用只链 resolve 没链
 * reject 的真无限挂：原下载失败时后挂的调用方承诺永不结算。
 *
 * 注意：delegate 是挂在 WebViewController 上的全局回调，onBeforeDownload 会收到
 * 应用里所有的浏览器下载（包括用户在页面上点的下载链接）。不是本服务发起的 URL，
 * 按默认下载目录 + 建议文件名起一个（不拦截、不丢弃），避免改掉用户正常下载的行为。
 */
import webview from '@ohos.web.webview';
import fs from '@ohos.file.fs';
import { WebViewFetcher } from './WebViewFetcher';
import { logInfo, logWarn } from '../utils/Logger';
import { isWebViewUnavailableError, makeWebViewUnavailableError } from '../utils/HttpClient';

interface PendingDownload {
  url: string;
  targetPath: string;
  resolve: (path: string) => void;
  reject: (err: Error) => void;
  timer: number;
  received: number;
  onProgress?: (received: number) => void;
  /** 页面里给这次下载建的隐藏 iframe id（下载结束/失败/超时后删掉）。 */
  frameId: string;
  /** r516：onBeforeDownload 已认领（下载真的开始了）。 */
  started: boolean;
  /** r516：未触发看门狗的定时器 id（认领/结算时清掉）。 */
  watchdog: number;
}

export class WebViewDownloader {
  /** delegate 挂在哪个 controller 上（controller 换了要重挂）。 */
  private static delegateController: webview.WebviewController | null = null;
  /** 待完成的下载（按 URL 索引，分片地址唯一）。 */
  private static pending: Map<string, PendingDownload> = new Map<string, PendingDownload>();
  /** 非本服务发起的下载默认落到这里（第一次 HLS 下载时从目标路径的目录定下来）。 */
  private static defaultDir: string = '';
  private static readonly TIMEOUT_MS: number = 90000;
  /** r516：触发后多久没被 onBeforeDownload 认领就算“未触发”（真实下载的
   * 认领发生在响应头到达时，实测 1 秒量级；30 秒留足慢源站余量）。 */
  private static readonly TRIGGER_WATCHDOG_MS: number = 30000;
  /** 隐藏 iframe id 序号（分片并发下，每个下载用独立 iframe）。 */
  private static frameSeq: number = 0;

  /** 确保 delegate 已挂到当前 controller 上（只挂一次；controller 换了重挂）。 */
  private static ensureDelegate(): boolean {
    const c: webview.WebviewController | null = WebViewFetcher.getWebController();
    if (!c) {
      return false;
    }
    if (WebViewDownloader.delegateController === c) {
      return true;
    }
    try {
      const delegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
      delegate.onBeforeDownload((item: webview.WebDownloadItem): void => {
        const url: string = item.getUrl();
        const p: PendingDownload | undefined = WebViewDownloader.pending.get(url);
        if (p) {
          // r516：被认领 = 下载真的开始了，撤未触发看门狗并留一行可判读日志
          p.started = true;
          clearTimeout(p.watchdog);
          logInfo(`WebView 下载已触发: ${url.substring(0, 100)}`);
          // 本服务发起的 HLS 分片：写到指定路径
          try {
            item.start(p.targetPath);
          } catch (e) {
            WebViewDownloader.failPending(url, new Error(`开始下载失败: ${(e as Error).message}`));
          }
          return;
        }
        // 用户在页面上点的下载：默认目录 + 建议文件名，不拦截
        if (WebViewDownloader.defaultDir.length > 0) {
          let name: string = '';
          try {
            name = item.getSuggestedFileName();
          } catch (e) {
            name = '';
          }
          if (name.length === 0) {
            name = `download_${Date.now()}`;
          }
          try {
            item.start(`${WebViewDownloader.defaultDir}/${name}`);
          } catch (e) {
            // 起不来就让它走默认临时目录，不抛错打断浏览器
            logWarn(`WebView 下载默认路径启动失败: ${(e as Error).message}`);
          }
        }
        // defaultDir 还没定（不应该发生，delegate 只在第一次 HLS 下载时挂）：
        // 不调 start，让它走默认临时目录
      });
      delegate.onDownloadUpdated((item: webview.WebDownloadItem): void => {
        const p: PendingDownload | undefined = WebViewDownloader.pending.get(item.getUrl());
        if (!p) {
          return;
        }
        try {
          const received: number = item.getReceivedBytes();
          if (received > p.received) {
            p.received = received;
            if (p.onProgress) {
              p.onProgress(received);
            }
          }
        } catch (e) {
          // 读不到进度不阻塞
        }
      });
      delegate.onDownloadFinish((item: webview.WebDownloadItem): void => {
        const url: string = item.getUrl();
        const p: PendingDownload | undefined = WebViewDownloader.pending.get(url);
        if (!p) {
          return;
        }
        WebViewDownloader.pending.delete(url);
        clearTimeout(p.timer);
        clearTimeout(p.watchdog);
        WebViewDownloader.removeFrame(p.frameId);
        logInfo(`WebView 下载完成: ${url} -> ${p.targetPath}`);
        p.resolve(p.targetPath);
      });
      delegate.onDownloadFailed((item: webview.WebDownloadItem): void => {
        const url: string = item.getUrl();
        let code: string = '';
        try {
          code = `${item.getLastErrorCode()}`;
        } catch (e) {
          code = '';
        }
        WebViewDownloader.failPending(url, new Error(`WebView 下载失败${code.length > 0 ? `（${code}）` : ''}`));
      });
      c.setDownloadDelegate(delegate);
      WebViewDownloader.delegateController = c;
      logInfo('WebView 下载 delegate 已挂上');
      return true;
    } catch (e) {
      logWarn(`WebView 下载 delegate 挂载失败: ${(e as Error).message}`);
      return false;
    }
  }

  private static failPending(url: string, err: Error): void {
    const p: PendingDownload | undefined = WebViewDownloader.pending.get(url);
    if (!p) {
      return;
    }
    WebViewDownloader.pending.delete(url);
    clearTimeout(p.timer);
    clearTimeout(p.watchdog);
    WebViewDownloader.removeFrame(p.frameId);
    p.reject(err);
  }

  /** 删掉这次下载用的隐藏 iframe（下载已结束/失败/超时，iframe 不再需要）。 */
  private static removeFrame(frameId: string): void {
    if (frameId.length === 0) {
      return;
    }
    const c: webview.WebviewController | null = WebViewFetcher.getWebController();
    if (!c) {
      return;
    }
    try {
      const js: string = '(function(){try{var f=document.getElementById(' +
        JSON.stringify(frameId) + ');if(f){f.remove();}}catch(e){}})()';
      c.runJavaScript(js).catch(() => {
        // 清理失败不阻塞
      });
    } catch (e) {
      // 忽略
    }
  }

  /**
   * 用浏览器下载机制拉一个文件到 targetPath（targetPath 的目录必须已存在）。
   * 完成后 resolve(targetPath)，失败 reject。超时 90s。
   */
  static download(url: string, targetPath: string,
    onProgress?: (received: number) => void): Promise<string> {
    return new Promise<string>((resolve: (path: string) => void,
      reject: (err: Error) => void) => {
      if (!WebViewDownloader.ensureDelegate()) {
        reject(new Error('WebView 未就绪'));
        return;
      }
      const c: webview.WebviewController | null = WebViewFetcher.getWebController();
      if (!c) {
        reject(new Error('WebView 未就绪'));
        return;
      }
      // 默认目录：从目标路径的目录定下来（用户下载的默认落点）
      if (WebViewDownloader.defaultDir.length === 0) {
        const slash: number = targetPath.lastIndexOf('/');
        if (slash > 0) {
          WebViewDownloader.defaultDir = targetPath.substring(0, slash);
        }
      }
      // 同一个 URL 正在下就复用（HLS 重试时可能重复调）
      const existing: PendingDownload | undefined = WebViewDownloader.pending.get(url);
      if (existing) {
        existing.onProgress = onProgress;
        // 复用已有的 promise 太绕，直接等它：再挂一个 resolve
        const prevResolve: (path: string) => void = existing.resolve;
        existing.resolve = (path: string): void => {
          prevResolve(path);
          resolve(path);
        };
        // r516：reject 也必须链上——旧版只链 resolve，原下载失败时后挂的
        // 调用方承诺永不结算（真无限挂：双任务同下同一视频即可触发）。
        const prevReject: (err: Error) => void = existing.reject;
        existing.reject = (err: Error): void => {
          prevReject(err);
          reject(err);
        };
        return;
      }
      const timer: number = setTimeout(() => {
        WebViewDownloader.failPending(url, new Error('WebView 下载超时'));
      }, WebViewDownloader.TIMEOUT_MS);
      // r516：未触发看门狗——iframe 导航若没产生下载（内容被浏览器直接
      // 显示，如伪装成 .css/.webp 的分片），onBeforeDownload 永不触发，
      // 别等满 90 秒：30 秒未被认领就快速失败，让上层链立刻推进。
      const watchdog: number = setTimeout(() => {
        const p: PendingDownload | undefined = WebViewDownloader.pending.get(url);
        if (p && !p.started) {
          WebViewDownloader.failPending(url,
            new Error('WebView 下载未触发（30 秒内页面未产生下载，内容可能被直接显示）'));
        }
      }, WebViewDownloader.TRIGGER_WATCHDOG_MS);
      // r236：每个下载用独立隐藏 iframe（分片是并发下的，共用一个会被后设的 src 取消导航）。
      const frameId: string = `__onedm_dl_${Date.now()}_${WebViewDownloader.frameSeq++}`;
      WebViewDownloader.pending.set(url, {
        url, targetPath, resolve, reject, timer, received: 0, onProgress, frameId,
        started: false, watchdog
      });
      // r236：不用 c.startDownload(url)（不带页面 Referer，CDN 按防盗链直接 403，
      // WebDownloadErrorCode.SERVER_FORBIDDEN=36，用户 10:22 日志已证实），也不用编程式
      // 锚点点击（ArkWeb 里只导航、不触发下载，r234/r235 日志已证实：点击后 WebView 直接
      // 导航到了 .m3u8 地址）。改成在页面里建一个隐藏 iframe 并导航到该地址：这是真实的
      // 浏览器导航，请求从浏览器自己的网络栈发出（指纹 + Referer + Cookie 全是浏览器的），
      // 二进制内容（.ts/.key）浏览器认不出就触发下载，onBeforeDownload 仍会收到这个下载，
      // 按 URL 匹配后 item.start(targetPath) 指定落点。JS 起不来时退回 startDownload。
      const js: string = '(function(){try{var f=document.createElement(\'iframe\');' +
        'f.id=' + JSON.stringify(frameId) + ';f.style.display=\'none\';' +
        'document.body.appendChild(f);f.src=' + JSON.stringify(url) + ';' +
        'return \'ok\';}catch(e){return \'err:\'+e.message;}})()';
      try {
        c.runJavaScript(js).then((ret: string): void => {
          if (typeof ret === 'string' && ret.indexOf('err:') === 0) {
            // 页面里点下载失败：退回 startDownload
            try {
              c.startDownload(url);
            } catch (e2) {
              const msg2: string = (e2 as Error).message;
              WebViewDownloader.failPending(url, isWebViewUnavailableError(msg2) ?
                makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
                new Error(`开始下载失败: ${msg2}`));
            }
          }
        }).catch(() => {
          try {
            c.startDownload(url);
          } catch (e2) {
            const msg2: string = (e2 as Error).message;
            WebViewDownloader.failPending(url, isWebViewUnavailableError(msg2) ?
              makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
              new Error(`开始下载失败: ${msg2}`));
          }
        });
      } catch (e) {
        // r231：应用切到后台时控制器已和 Web 组件分离，runJavaScript/startDownload 抛 Init error，
        // 统一打上标记，让上层暂停任务、回到前台自动续传，而不是当成普通失败。
        const msg: string = (e as Error).message;
        WebViewDownloader.failPending(url, isWebViewUnavailableError(msg) ?
          makeWebViewUnavailableError(WebViewFetcher.isAppForeground()) :
          new Error(`开始下载失败: ${msg}`));
      }
    });
  }

  /** 是否有 WebView 可用（HlsDownloader 用来决定要不要走这条路）。 */
  static available(): boolean {
    return WebViewFetcher.hasWebController();
  }
}
