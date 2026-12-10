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
import { logInfo, logWarn } from '../utils/Logger';
import { isWebViewUnavailableError, makeWebViewUnavailableError } from '../utils/HttpClient';
import { SniffHost } from './SniffHost';

/**
 * r519：宿主页专用的拉流函数定义。浏览器页的 window.__onedmWebFetch 来自
 * BrowserLite 注入的 SNIFF_SCRIPT（宿主页没有那套注入），这里给宿主页单独
 * 备一份同口径定义：原生 fetch、credentials 用 same-origin、带头拉失败时
 * 裸拉一次、ArrayBuffer 转 base64 按 32KB 一截经 JSInterface 推回——与
 * SNIFF_SCRIPT 里的原版逐项一致，只是宿主页没有被包装过的 fetch，
 * window.fetch 即原生。宿主 Web 组件注册了同名 JSInterface 桥
 * （components/SniffHostWeb.ets），回调仍进本类的 onWebFetchChunk。
 */
const HOST_FETCH_SCRIPT: string = `(function () {
  if (typeof window.__onedmWebFetch === 'function') return;
  window.__onedmWebFetch = function (id, url, headersJson) {
    var headers = {};
    try { headers = JSON.parse(headersJson); } catch (e) {}
    var doFetch = window.__onedmOrigFetch || window.fetch;
    function tryFetch(hdrs) {
      return doFetch(url, { headers: hdrs, credentials: 'same-origin' });
    }
    tryFetch(headers)
      .catch(function (e) {
        return tryFetch({});
      })
      .then(function (r) {
        if (!r.ok) { throw new Error('HTTP ' + r.status); }
        return r.arrayBuffer();
      })
      .then(function (buf) {
        var bytes = new Uint8Array(buf);
        var CHUNK = 32768;
        if (bytes.length === 0) {
          try { JSInterface.onWebFetchChunk(id, '', true); } catch (e) {}
          return;
        }
        for (var i = 0; i < bytes.length; i += CHUNK) {
          var end = Math.min(i + CHUNK, bytes.length);
          var slice = bytes.subarray(i, end);
          var binary = '';
          var APPLY = 0x8000;
          for (var k = 0; k < slice.length; k += APPLY) {
            binary += String.fromCharCode.apply(null, slice.subarray(k, Math.min(k + APPLY, slice.length)));
          }
          var b64 = btoa(binary);
          try { JSInterface.onWebFetchChunk(id, b64, end >= bytes.length); } catch (e) {}
        }
      })
      .catch(function (e) {
        try { JSInterface.onWebFetchError(id, (e && e.message) ? e.message : String(e)); } catch (e2) {}
      });
  };
})();`;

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

  // ---- r515：回前台续传竞态的等待机制 ----
  // 现象（2026-12-05 10:36 真机日志）：EntryAbility.onForeground 一响，
  // DownloadEngine 立刻续传被暂停的任务，但 BrowserLite 的 Web 组件重新挂载
  // （onControllerAttached）滞后于它——浏览器上下文链整批瞬间以
  // WEBVIEW_UNAVAILABLE 失败、任务随即又被暂停。控制器引用非空 ≠ 可用：
  // 分离期间 runJavaScript 抛 Init error（见 fetchArrayBuffer 的 r231 注）。
  // 解法：通道入口先 probeAttached 探活；前台但未就绪时有界等待（500ms 一探），
  // 等到再开拉。真后台（appForeground=false）不等待、立即按原口径失败暂停。
  /** 应用是否在前台（EntryAbility 的 onForeground/onBackground 喂进来；进程启动默认前台）。 */
  private static appForeground: boolean = true;
  /** 最近一次“等满上限仍未就绪”的时刻：给整批分片的逐片入口做备忘，别逐片重复等满。 */
  private static lastWaitGaveUpAt: number = 0;
  /** 正在进行的一次等待（并发入口共用同一次等待，别重复打日志/重复探测）。 */
  private static waitInFlight: Promise<boolean> | null = null;
  private static readonly WAIT_POLL_MS: number = 500;
  private static readonly WAIT_GIVEUP_MEMO_MS: number = 20000;
  private static readonly PROBE_TIMEOUT_MS: number = 1500;

  static setAppForeground(f: boolean): void {
    WebViewFetcher.appForeground = f;
  }

  static isAppForeground(): boolean {
    return WebViewFetcher.appForeground;
  }

  // ---- r523：浏览器页「在不在」的同步信号 ----
  // probeAttached 是异步探针且判读宽松（非「不可用类」错误一律算在场），
  // 页面刚被弹出的瞬间组件销毁还没落定，探针会回阳性——r522 真机：任务
  // 启动后 1 秒内回首页，清单独链分流误判浏览器页还在，掉进已销毁的
  // 浏览器页白等 30 秒。导航栈状态是同步事实：MainTabs 的
  // BrowserDestination 在目标页 onShown 时置 true、onHidden /
  // aboutToDisappear 时置 false，fetchPlaylistText 的场景分流先看它、
  // 再看探针。默认 false：从没打开过浏览器就是不在（走宿主链正是对的）。
  private static browserPagePresent: boolean = false;

  static setBrowserPagePresent(f: boolean): void {
    WebViewFetcher.browserPagePresent = f;
  }

  static isBrowserPagePresent(): boolean {
    return WebViewFetcher.browserPagePresent;
  }

  private static sleepMs(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  /**
   * 探针：控制器在、且还关联着 Web 组件才算就绪。用一次无副作用的
   * runJavaScript('0') 探活：分离时它以 Init error 拒绝（r231）；超时未回
   * 也算未就绪；其余任何响应（成功或无关错误）说明控制器已经能干活。
   */
  static probeAttached(): Promise<boolean> {
    const c: webview.WebviewController | null = WebViewFetcher.webController;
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
      setTimeout(() => resolve(false), WebViewFetcher.PROBE_TIMEOUT_MS);
    });
    return Promise.race([probe, timeout]);
  }

  /**
   * 等 WebView 就绪（回前台后重新挂载）。已就绪立即返回 true；
   * 应用在后台直接返回 false（不拖慢后台暂停口径）；前台未就绪才进等待循环，
   * 每 500ms 探一次、上限 maxWaitMs；等待中切后台立即放弃。
   * 等满过一次后 WAIT_GIVEUP_MEMO_MS 内直接返回 false（备忘，避免整批逐片重复等满）。
   */
  static async waitUntilReady(maxWaitMs: number): Promise<boolean> {
    const inFlight: Promise<boolean> | null = WebViewFetcher.waitInFlight;
    if (inFlight) {
      return inFlight;
    }
    const p: Promise<boolean> = WebViewFetcher.doWaitUntilReady(maxWaitMs);
    WebViewFetcher.waitInFlight = p;
    try {
      return await p;
    } finally {
      if (WebViewFetcher.waitInFlight === p) {
        WebViewFetcher.waitInFlight = null;
      }
    }
  }

  private static async doWaitUntilReady(maxWaitMs: number): Promise<boolean> {
    if (await WebViewFetcher.probeAttached()) {
      WebViewFetcher.lastWaitGaveUpAt = 0;
      return true;
    }
    if (!WebViewFetcher.appForeground) {
      return false;
    }
    if (Date.now() - WebViewFetcher.lastWaitGaveUpAt < WebViewFetcher.WAIT_GIVEUP_MEMO_MS) {
      return false;
    }
    logInfo(`等待 WebView 重新挂载（上限 ${Math.round(maxWaitMs / 1000)} 秒）`);
    const deadline: number = Date.now() + maxWaitMs;
    while (Date.now() < deadline) {
      await WebViewFetcher.sleepMs(WebViewFetcher.WAIT_POLL_MS);
      if (!WebViewFetcher.appForeground) {
        logWarn('等待 WebView 挂载期间应用切到后台，停止等待（按原口径暂停）');
        return false;
      }
      if (await WebViewFetcher.probeAttached()) {
        WebViewFetcher.lastWaitGaveUpAt = 0;
        logInfo('WebView 已重新挂载，继续下载');
        return true;
      }
    }
    WebViewFetcher.lastWaitGaveUpAt = Date.now();
    logWarn('等待 WebView 重新挂载超时，仍不可用');
    return false;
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
    const c: webview.WebviewController | null = WebViewFetcher.webController;
    if (!c) {
      return Promise.reject(new Error('WebView 未就绪'));
    }
    return WebViewFetcher.fetchWithController(c, url, headers, onProgress);
  }

  /** 用 WebView 的 fetch 拉文本（m3u8 清单）。 */
  static async fetchText(url: string, headers?: Record<string, string>): Promise<string> {
    const buf: ArrayBuffer = await WebViewFetcher.fetchArrayBuffer(url, headers);
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  }

  /**
   * r519：用宿主 Web 的 fetch 拉文本（清单宿主链的一级）。宿主页没有浏览器页
   * 的 SNIFF_SCRIPT 注入，先探 window.__onedmWebFetch 在不在，不在就把
   * HOST_FETCH_SCRIPT 注入一次再拉。宿主控制器未挂载/页面未就绪时以普通
   * 错误失败（不打 WEBVIEW_UNAVAILABLE——人在前台、不是后台分离）。
   * 调用前宿主须已载入任务来源页（页面上下文决定 Referer/Cookie 语义，
   * 与抓取时浏览器页拉到正文的那次同条件）。
   */
  static async fetchTextViaHost(url: string, headers?: Record<string, string>): Promise<string> {
    const c: webview.WebviewController | null = SniffHost.getController();
    if (!c) {
      throw new Error('宿主 Web 未挂载');
    }
    await WebViewFetcher.ensureHostFetchHelper(c);
    const buf: ArrayBuffer = await WebViewFetcher.fetchWithController(c, url, headers, undefined);
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  }

  /**
   * r544：用宿主 Web 的 fetch 拉二进制（与 fetchTextViaHost 同路、二进制版）。
   * 挂起补片的宿主 fetch 级用：宿主是根层常驻组件，用户停在任何页面都
   * 在——不像浏览器页控制器那样随页面销毁而未就绪。调用前宿主须已载入
   * 任务来源页（页面上下文决定 Referer/Cookie 语义，同 fetchTextViaHost）。
   */
  static async fetchArrayBufferViaHost(url: string, headers?: Record<string, string>,
    onProgress?: (received: number) => void): Promise<ArrayBuffer> {
    const c: webview.WebviewController | null = SniffHost.getController();
    if (!c) {
      throw new Error('宿主 Web 未挂载');
    }
    await WebViewFetcher.ensureHostFetchHelper(c);
    return await WebViewFetcher.fetchWithController(c, url, headers, onProgress);
  }

  /** 宿主页里没有 __onedmWebFetch 就注入 HOST_FETCH_SCRIPT（幂等，脚本自带守卫）。 */
  private static async ensureHostFetchHelper(c: webview.WebviewController): Promise<void> {
    let has: string = '';
    try {
      has = await c.runJavaScript('(typeof window.__onedmWebFetch === \'function\')');
    } catch (e) {
      throw new Error(`宿主页面不可用: ${(e as Error).message}`);
    }
    if (has.indexOf('true') >= 0) {
      return;
    }
    await c.runJavaScript(HOST_FETCH_SCRIPT);
    logInfo('WebView 拉流（宿主）：已向宿主页注入拉流函数');
  }

  /** 在指定控制器（浏览器页或宿主页）的页面上下文里跑 __onedmWebFetch 拉二进制。 */
  private static fetchWithController(c: webview.WebviewController, url: string,
    headers?: Record<string, string>,
    onProgress?: (received: number) => void): Promise<ArrayBuffer> {
    return new Promise<ArrayBuffer>((resolve: (buf: ArrayBuffer) => void,
      reject: (err: Error) => void) => {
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
            // r231/r519：控制器已和 Web 组件分离（runJavaScript 抛 Init error）时
            // 统一打标记——但标记按应用真实前后台分（makeWebViewUnavailableError）：
            // 真后台才是 WEBVIEW_UNAVAILABLE（上层暂停、回前台续传）；前台切页
            // 弹出浏览器页造成的是 WEBVIEW_DETACHED（普通失败，不误报后台）。
            p.reject(isWebViewUnavailableError(e.message) ?
              makeWebViewUnavailableError(WebViewFetcher.appForeground) : e);
          }
        });
      } catch (e) {
        const p: PendingFetch | undefined = WebViewFetcher.pending.get(id);
        if (p) {
          WebViewFetcher.pending.delete(id);
          clearTimeout(p.timer);
          const msg: string = (e as Error).message;
          p.reject(isWebViewUnavailableError(msg) ?
            makeWebViewUnavailableError(WebViewFetcher.appForeground) : (e as Error));
        }
      }
    });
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
      if (p.chunks.length === 0) {
        // 空正文（204/空清单）：直接给空 buffer，别拿空串去 decode——那样会抛
        // “Parameter error. The type of Parameter must be string and the length greater than 0.”
        p.resolve(new ArrayBuffer(0));
        return;
      }
      // r554：逐截解码再拼字节，不再把各截拼成一串整体解码。JS 侧按
      // 32768 字节一截各自 btoa——32768 不是 3 的倍数，每截的 base64 都
      // 自带 '=' 填充；旧口径 join 成一串再 decodeSync，填充出现在串中
      // 间，整串不是合法 base64：解码器若跳过 '=' 继续解，拼出的字节会
      // 逐截错位、总长多出（截数-1）量级字节——多 MB 分片正文经本路回
      // 传后长度不再是 16 的整数倍，AES 解密 doFinal 直接以「wrong
      // final block length」整轮判死（2026-12-10 13:05 批量实测 21 次、
      // 4 个加密任务中招，均为 WebView 下载超时/CDP 中止后落到本级的
      // 片；≤32KB 的清单文本只有一截、不受影响，故此坑长期只咬分片正
      // 文）。每截本身是完整合法 base64，逐截解码在任何解码器口径下
      // 都逐字精确。
      const parts: Uint8Array[] = [];
      let total: number = 0;
      for (const chunk of p.chunks) {
        const u8: Uint8Array = new util.Base64Helper().decodeSync(chunk);
        parts.push(u8);
        total += u8.byteLength;
      }
      const merged: Uint8Array = new Uint8Array(total);
      let off: number = 0;
      for (const u8 of parts) {
        merged.set(u8, off);
        off += u8.byteLength;
      }
      const buf: ArrayBuffer = merged.buffer.slice(merged.byteOffset,
        merged.byteOffset + merged.byteLength);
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
