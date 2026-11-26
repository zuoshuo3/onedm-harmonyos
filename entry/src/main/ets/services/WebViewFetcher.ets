/**
 * WebView 拉流器：用页面 WebView 的 fetch 拉二进制/文本。
 *
 * 背景：原生 @ohos.net.http 的 TLS 握手指纹和浏览器不一样，严的 CDN（如 MissAV 的
 * 正片 CDN）按指纹认出不是浏览器就直接 403，头和 Cookie 再怎么对齐都没用（r69/r75/r76
 * 三轮都证实了）。浏览器本身能播，说明 WebView 的 fetch 能拿到数据——所以原生拿到
 * HTTP 403 时，改走 WebView 的 fetch 兜底。
 *
 * 做法：ArkTS 经 WebController.runJavaScript 调页面里的 window.__onedmWebFetch(id, url,
 * headersJson)（由 SNIFF_SCRIPT 注入，用页面原生的 fetch + credentials:include）；
 * JS 把 ArrayBuffer 转 base64，按约 43KB 一截经 JSInterface.onWebFetchChunk(id, b64, isLast)
 * 推回来；这里拼起来解码成 ArrayBuffer。一次请求 90 秒超时。
 *
 * 注意：WebController 由 BrowserLite 在 onControllerAttached 里挂进来；页面不在时
 * hasWebController() 为 false，调用方直接走原错误，不会因此多失败一次。
 */
import webview from '@ohos.web.webview';
import util from '@ohos.util';
import { logWarn } from '../utils/Logger';
import { ERR_WEBVIEW_UNAVAILABLE, isWebViewUnavailableError } from '../utils/HttpClient';

interface PendingFetch {
  resolve: (buf: ArrayBuffer) => void;
  reject: (err: Error) => void;
  chunks: string[];
  timer: number;
  received: number;
  onProgress?: (received: number) => void;
}

export class WebViewFetcher {
  private static webController: webview.WebviewController | null = null;
  private static nextId: number = 1;
  private static pending: Map<number, PendingFetch> = new Map<number, PendingFetch>();
  private static readonly TIMEOUT_MS: number = 90000;

  static setWebController(c: webview.WebviewController | null): void {
    WebViewFetcher.webController = c;
  }

  static hasWebController(): boolean {
    return WebViewFetcher.webController !== null;
  }

  /** r229：WebViewDownloader 用浏览器下载机制拉 HLS 分片，需要拿到 controller。 */
  static getWebController(): webview.WebviewController | null {
    return WebViewFetcher.webController;
  }

  /**
   * 用 WebView 的 fetch 拉二进制。headers 会原样带上（Referer/Cookie/Sec-Fetch-* 等）。
   * onProgress：base64 截到达时就回调已收到的字节数（一段几 MB 靠 base64 逐截回传要很久，
   * 整段拉完才报进度的话界面一直 0 B，看着像卡死）。
   */
  static fetchArrayBuffer(url: string, headers?: Record<string, string>,
    onProgress?: (received: number) => void): Promise<ArrayBuffer> {
    return new Promise<ArrayBuffer>((resolve: (buf: ArrayBuffer) => void,
      reject: (err: Error) => void) => {
      const c: webview.WebviewController | null = WebViewFetcher.webController;
      if (!c) {
        reject(new Error('WebView 未就绪'));
        return;
      }
      const id: number = WebViewFetcher.nextId++;
      const headersJson: string = headers ? JSON.stringify(headers) : '{}';
      const timer: number = setTimeout(() => {
        const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
        if (p) {
          WebViewFetcher.pending.delete(id);
          p.reject(new Error('WebView 拉取超时'));
        }
      }, WebViewFetcher.TIMEOUT_MS);
      WebViewFetcher.pending.set(id, { resolve, reject, chunks: [], timer, received: 0, onProgress });
      const js: string = 'window.__onedmWebFetch(' + id + ', ' + JSON.stringify(url) + ', ' +
        JSON.stringify(headersJson) + ')';
      try {
        c.runJavaScript(js).catch((e: Error) => {
          const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
          if (p) {
            WebViewFetcher.pending.delete(id);
            clearTimeout(p.timer);
            // r231：应用切到后台时控制器已和 Web 组件分离，runJavaScript 抛 Init error，
            // 统一打上标记，让上层暂停任务、回到前台自动续传，而不是当成普通失败。
            p.reject(isWebViewUnavailableError(e.message) ?
              new Error(`${ERR_WEBVIEW_UNAVAILABLE}: 应用在后台，浏览器组件已分离`) : e);
          }
        });
      } catch (e) {
        const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
        if (p) {
          WebViewFetcher.pending.delete(id);
          clearTimeout(p.timer);
          const msg: string = (e as Error).message;
          p.reject(isWebViewUnavailableError(msg) ?
            new Error(`${ERR_WEBVIEW_UNAVAILABLE}: 应用在后台，浏览器组件已分离`) : (e as Error));
        }
      }
    });
  }

  /** 用 WebView 的 fetch 拉文本（m3u8 清单）。 */
  static async fetchText(url: string, headers?: Record<string, string>): Promise<string> {
    const buf: ArrayBuffer = await WebViewFetcher.fetchArrayBuffer(url, headers);
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  }

  /** JS 桥回调：收到一截 base64 分片；isLast 为 true 时拼起来解码并兑现。 */
  static onWebFetchChunk(id: number, b64: string, isLast: boolean): void {
    const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
    if (!p) {
      return;
    }
    if (b64.length > 0) {
      p.chunks.push(b64);
      // base64：4 字符 = 3 字节，按截到达就报进度（末尾补位造成的零头最后再校准）
      p.received += Math.floor(b64.length * 3 / 4);
      if (p.onProgress) {
        try {
          p.onProgress(p.received);
        } catch (e) {
          // 进度回调失败不影响拉取
        }
      }
    }
    if (!isLast) {
      return;
    }
    WebViewFetcher.pending.delete(id);
    clearTimeout(p.timer);
    try {
      const joined: string = p.chunks.join('');
      if (joined.length === 0) {
        // 空正文（204/空清单）：直接给空 buffer，别拿空串去 decode——那样会抛
        // “Parameter error. The type of Parameter must be string and the length greater than 0.”
        p.resolve(new ArrayBuffer(0));
        return;
      }
      const u8: Uint8Array = new util.Base64Helper().decodeSync(joined);
      const buf: ArrayBuffer = u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
      p.resolve(buf);
    } catch (e) {
      logWarn(`WebView 拉取结果解码失败: ${(e as Error).message}`);
      p.reject(e as Error);
    }
  }

  /** JS 桥回调：拉取出错。 */
  static onWebFetchError(id: number, msg: string): void {
    const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
    if (!p) {
      return;
    }
    WebViewFetcher.pending.delete(id);
    clearTimeout(p.timer);
    p.reject(new Error(msg.length > 0 ? msg : 'WebView 拉取失败'));
  }
}
