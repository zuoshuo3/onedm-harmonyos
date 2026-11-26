/**
 * 抖音 / 小红书 / YouTube 分享链接解析（r312 新增，原创实现）。
 *
 * 用户从三个平台复制分享链接（或整段分享文案）粘贴进来，抠出视频 / 图片直链，
 * 再交给下载引擎按普通 URL 任务下载。平台的页面结构与接口随时可能变，
 * 解析失败统一抛带平台前缀的中文错误，由 UI 弹 toast。
 * r313：抖音改版——iesdouyin 分享页已改成纯前端渲染的空壳，_ROUTER_DATA 里
 * 只有页面上下文、没有作品数据；官方接口又被 Argus 安全插件拦（要 JS 现算的
 * 安全参数），纯 HTTP 解析走不通。抖音改为两段式：本文件只负责把短链跟跳成
 * 最终分享地址（douyinShareTarget），真正的提取由 UI 层开一个隐藏 Web 把页面
 * 跑起来、再从 DOM 里读 video / img 地址（douyinVideoResultFromWeb 等负责
 * 把读回的数据组装成候选）。小红书 / YouTube 仍走 HTTP，未动。
 * r318：Web 提取组装两处补强（细节在 TaskDialogs 文件头）——视频地址里的
 * aweme/v1/playwm/ 换成 aweme/v1/play/ 取无水印版；DouyinWebData 新增
 * imagesAll（DOM 全量图集，懒加载未真加载的图也从 data-src 等属性里收）。
 * 注意：本文件块注释里不要出现星号紧跟斜杠的字符组合，会提前闭合注释把文件解析搞崩。
 */
import http from '@ohos.net.http';
import { logInfo, logWarn } from '../utils/Logger';

/** 一个可下载的媒体候选（视频或图片） */
export class ShareCandidate {
  /** 'video' | 'image' */
  kind: string = 'video';
  url: string = '';
  /** 展示用标签：视频 / 图片 1 / 图片 2 … */
  label: string = '';
  /** 建议文件名（引擎建任务时还会再过一遍 sanitizeFileName） */
  fileName: string = '';
  /** 展示名：抖音 / 小红书 / YouTube */
  platform: string = '';
  /** 下载时要带的 Referer（平台 CDN 防盗链） */
  referer: string = '';
  /** r398：实况照片的视频地址（仅抖音图文 cleanapi 命中时填，其余平台/流程恒空） */
  liveVideoUrl: string = '';
  /** r399pre2：实况照片展开出的静图行与视频行都为 true（结果弹窗分组用），其余候选恒 false */
  isLive: boolean = false;
}

/** r340：YouTube 字幕轨道（来自 player 响应的 captions 段；抖音/小红书不用） */
export class ShareCaptionTrack {
  languageCode: string = '';
  /** 展示名（name.simpleText，没有时拼 name.runs，再没有退回语言代码） */
  displayName: string = '';
  /** true = 自动生成字幕（kind === 'asr'） */
  isAsr: boolean = false;
  /** timedtext 地址（自带 fmt=srv3，下字幕时要换成 fmt=json3） */
  baseUrl: string = '';
}

/** 一次解析的完整结果 */
export class ShareParseResult {
  platform: string = '';
  title: string = '';
  referer: string = '';
  candidates: ShareCandidate[] = [];
  /** r340：字幕轨道（仅 YouTube 解析填充，其余平台恒空） */
  captions: ShareCaptionTrack[] = [];
}

/** 一次 HTTP 请求的落地结果（手动跟重定向后用；finalUrl 是跟跳后真正落到的地址） */
class HttpTextResult {
  code: number = 0;
  body: string = '';
  finalUrl: string = '';
}

/** r313：抖音短链跟跳的结果——最终分享地址 + 能抠出来时的作品 id */
export class DouyinShareTarget {
  finalUrl: string = '';
  itemId: string = '';
}

/** r313：隐藏 Web 在抖音分享页里读回的一帧 DOM 数据（轮询脚本的返回） */
export class DouyinWebData {
  /** video 元素的 currentSrc / src（可能为空，或 blob: 开头的中转地址） */
  video: string = '';
  /** 页面里有没有 video 元素（有元素但还没给地址时要继续等） */
  hasVideo: boolean = false;
  /** og:title，没有时退回 document.title */
  title: string = '';
  /** meta description */
  desc: string = '';
  /** naturalWidth 不小于 500 的 img 地址（DOM 顺序，未过滤域名、未去重） */
  images: string[] = [];
  /**
   * r318：DOM 全量图集——所有 img 的 currentSrc / src / data-src / data-original /
   * srcset 首址，已在脚本侧按抖音 CDN 域名过滤、排除 avatar、去重保序；懒加载
   * 还没真加载的图只有 data-src 里有地址，靠这个字段才能收齐整组图。
   */
  imagesAll: string[] = [];
  /** r314 诊断：性能条目里探到的疑似视频文件直链（video 只给 blob 地址时的旁路证据） */
  perf: string = '';
  /** r314 诊断：当前文档 HTML 长度，没读到时为 -1 */
  htmlLen: number = -1;
  /** r314 诊断：页面正文开头一小段，用来认验证页、拦截页 */
  bodyHint: string = '';
}

const IPHONE_UA: string =
  'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1';
const DESKTOP_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const YOUTUBE_ANDROID_UA: string = 'com.google.android.youtube/21.26.364 (Linux; U; Android 11) gzip';
const YOUTUBE_INNERTUBE_KEY: string = 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8';

/** JSON 值 → 对象（不是对象时返回 null） */
function recOf(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

/** JSON 值 → 数组（不是数组时返回 null） */
function arrOf(v: Object | undefined): Object[] | null {
  if (!Array.isArray(v)) {
    return null;
  }
  return v as Object[];
}

/** JSON 值 → 字符串（不是字符串时返回空串） */
function strOf(v: Object | undefined): string {
  return typeof v === 'string' ? v as string : '';
}

/** JSON 值 → 数字（不是数字时返回 0） */
function numOf(v: Object | undefined): number {
  return typeof v === 'number' ? v as number : 0;
}

export class ShareParser {
  /**
   * 解析入口：吃整段粘贴文本（分享文案里混着说明文字也没关系，先把链接抠出来），
   * 按域名分发到三个平台的解析器。失败抛带中文说明的 Error。
   */
  static async parse(text: string): Promise<ShareParseResult> {
    const url: string = ShareParser.extractShareUrl(text);
    if (url.length === 0) {
      throw new Error('没有找到链接，请粘贴完整的分享链接或文案');
    }
    const platform: string = ShareParser.detectPlatform(url);
    if (platform === 'douyin') {
      // r313：抖音不在这里解析——纯 HTTP 拿不到作品数据（见文件头注释），
      // 由 HomeTab 先调 douyinShareTarget 跟跳短链、再交给弹窗里的隐藏 Web 提取。
      // 走到这一行说明调用方没分流，属于内部错误。
      throw new Error('抖音解析失败：页面解析不可用');
    }
    if (platform === 'xhs') {
      return await ShareParser.parseXiaohongshu(url);
    }
    if (platform === 'youtube') {
      return await ShareParser.parseYoutube(url);
    }
    throw new Error('暂不支持该链接，目前支持抖音 / 小红书 / YouTube');
  }

  /** 从任意粘贴文本里抠出第一个 http(s) 链接（分享文案前后都混着文字） */
  static extractShareUrl(text: string): string {
    let start: number = text.indexOf('https://');
    const alt: number = text.indexOf('http://');
    if (alt >= 0 && (start < 0 || alt < start)) {
      start = alt;
    }
    if (start < 0) {
      return '';
    }
    let end: number = start;
    while (end < text.length) {
      const ch: string = text.charAt(end);
      if (ch === ' ' || ch === '\n' || ch === '\r' || ch === '\t' || ch === '"' || ch === "'" ||
        ch === '<' || ch === '>' || ch === '　') {
        break;
      }
      end++;
    }
    let url: string = text.substring(start, end);
    // 文案里链接尾巴常粘上中文标点或右括号，逐个剥掉
    const badTail: string = '，。！？；：、）】」』…·';
    while (url.length > 0) {
      const last: string = url.charAt(url.length - 1);
      if (badTail.indexOf(last) >= 0 || (last === ')' && url.indexOf('(') < 0)) {
        url = url.substring(0, url.length - 1);
      } else {
        break;
      }
    }
    return url;
  }

  /** 按域名认平台：'douyin' | 'xhs' | 'youtube' | ''（不认识） */
  static detectPlatform(url: string): string {
    const u: string = url.toLowerCase();
    if (u.indexOf('douyin.com') >= 0 || u.indexOf('iesdouyin.com') >= 0) {
      return 'douyin';
    }
    if (u.indexOf('xiaohongshu.com') >= 0 || u.indexOf('xhslink.com') >= 0) {
      return 'xhs';
    }
    if (u.indexOf('youtube.com') >= 0 || u.indexOf('youtu.be') >= 0) {
      return 'youtube';
    }
    return '';
  }

  /** GET 拉文本（手动跟最多 5 跳重定向；网络栈若已自动跟随、直接返回 200 也兼容） */
  static async fetchText(url: string, ua: string, extraHeaders?: Record<string, string>): Promise<string> {
    const r: HttpTextResult = await ShareParser.requestText(
      url, http.RequestMethod.GET, ua, extraHeaders ?? null, null, 5);
    if (r.code !== 200) {
      throw new Error(`网络请求失败（HTTP ${r.code}）`);
    }
    return r.body;
  }

  /**
   * 底层请求：header 里塞 UA 与附加头；3xx 且还有跳数时按 Location 相对解析后重发 GET。
   * r313：改成循环式跟跳并记录 finalUrl（抖音短链跟跳只需要最终地址、正文丢弃，
   * 递归版拿不到落点）；对外行为与旧递归版一致（跟跳都用 GET、不带 body、透传附加头）。
   */
  private static async requestText(url: string, method: http.RequestMethod, ua: string,
    extraHeaders: Record<string, string> | null, body: string | null,
    redirectsLeft: number): Promise<HttpTextResult> {
    const header: Record<string, string> = { 'User-Agent': ua };
    if (extraHeaders) {
      for (const k of Object.keys(extraHeaders)) {
        header[k] = extraHeaders[k];
      }
    }
    let current: string = url;
    let currentMethod: http.RequestMethod = method;
    let currentBody: string | null = body;
    let hopsLeft: number = redirectsLeft;
    for (;;) {
      const options: http.HttpRequestOptions = {
        method: currentMethod,
        header: header,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 15000
      };
      if (currentBody !== null) {
        options.extraData = currentBody;
      }
      const request: http.HttpRequest = http.createHttp();
      let code: number = 0;
      let respBody: string = '';
      let loc: string = '';
      try {
        const response: http.HttpResponse = await request.request(current, options);
        code = response.responseCode;
        respBody = typeof response.result === 'string' ? response.result as string : '';
        const headers: Record<string, string> = response.header as Record<string, string>;
        if (headers) {
          const v: string = headers['location'] ?? headers['Location'] ?? '';
          if (typeof v === 'string') {
            loc = v;
          }
        }
      } finally {
        request.destroy();
      }
      if (hopsLeft > 0 && loc.length > 0 &&
        (code === 301 || code === 302 || code === 303 || code === 307 || code === 308)) {
        current = ShareParser.resolveRedirect(current, loc);
        currentMethod = http.RequestMethod.GET;
        currentBody = null;
        hopsLeft--;
        continue;
      }
      const out: HttpTextResult = new HttpTextResult();
      out.code = code;
      out.body = respBody;
      out.finalUrl = current;
      return out;
    }
  }

  /** 把 Location 相对地址拼回绝对地址（绝对 / 协议相对 / 根相对 / 同目录相对） */
  private static resolveRedirect(base: string, loc: string): string {
    if (loc.startsWith('http://') || loc.startsWith('https://')) {
      return loc;
    }
    const schemeEnd: number = base.indexOf('://');
    if (loc.startsWith('//')) {
      return (schemeEnd > 0 ? base.substring(0, schemeEnd) : 'https') + ':' + loc;
    }
    if (loc.startsWith('/')) {
      if (schemeEnd > 0) {
        const hostEnd: number = base.indexOf('/', schemeEnd + 3);
        const origin: string = hostEnd > 0 ? base.substring(0, hostEnd) : base;
        return origin + loc;
      }
      return loc;
    }
    const q: number = base.indexOf('?');
    const clean: string = q > 0 ? base.substring(0, q) : base;
    const slash: number = clean.lastIndexOf('/');
    return (slash > 0 ? clean.substring(0, slash + 1) : clean + '/') + loc;
  }

  /** 文件名基底：标题截断 50 字，空了用平台兜底名（引擎建任务时还会再 sanitize 一遍） */
  private static fileBase(title: string, fallback: string): string {
    let t: string = title.trim();
    if (t.length > 50) {
      t = t.substring(0, 50);
    }
    return t.length > 0 ? t : fallback;
  }

  /** 从图片直链猜扩展名（认不出来按 jpg） */
  private static imageExt(url: string): string {
    const path: string = url.split('?')[0].toLowerCase();
    const dot: number = path.lastIndexOf('.');
    if (dot >= 0) {
      const ext: string = path.substring(dot + 1);
      if (ext === 'jpg' || ext === 'jpeg') {
        return 'jpg';
      }
      if (ext === 'png' || ext === 'webp' || ext === 'gif') {
        return ext;
      }
    }
    return 'jpg';
  }

  // ---------------- 抖音（r313 两段式：跟跳 + 隐藏 Web 提取） ----------------

  /**
   * 第一段：把抖音链接落成最终分享地址。
   * 输入本身带 /video/数字 或 /note/数字 的（完整分享地址）直接用，不发请求；
   * 短链（v.douyin.com）用 GET 跟跳到底（正文丢弃，只取落点地址）。
   * 作品 id 能从最终地址里抠出来就一并带回（抠不到也不算失败，Web 提取不依赖它）。
   */
  static async douyinShareTarget(inputUrl: string): Promise<DouyinShareTarget> {
    const out: DouyinShareTarget = new DouyinShareTarget();
    const directId: string = ShareParser.extractDouyinId(inputUrl);
    if (directId.length > 0) {
      out.finalUrl = inputUrl;
      out.itemId = directId;
      return out;
    }
    let r: HttpTextResult;
    try {
      r = await ShareParser.requestText(inputUrl, http.RequestMethod.GET, IPHONE_UA, null, null, 5);
    } catch (e) {
      throw new Error(`抖音解析失败：${(e as Error).message}`);
    }
    out.finalUrl = r.finalUrl.length > 0 ? r.finalUrl : inputUrl;
    out.itemId = ShareParser.extractDouyinId(out.finalUrl);
    return out;
  }

  /** 从 /video/数字 或 /note/数字 里抠作品 id（至少 6 位数字才认） */
  private static extractDouyinId(url: string): string {
    const markers: string[] = ['/video/', '/note/'];
    for (const m of markers) {
      const idx: number = url.indexOf(m);
      if (idx < 0) {
        continue;
      }
      let id: string = '';
      for (let i: number = idx + m.length; i < url.length; i++) {
        const ch: string = url.charAt(i);
        if (ch >= '0' && ch <= '9') {
          id += ch;
        } else {
          break;
        }
      }
      if (id.length >= 6) {
        return id;
      }
    }
    return '';
  }

  /** 把隐藏 Web 轮询脚本返回的 JSON 文本解成 DouyinWebData（解不开返回 null，当作还没数据） */
  static parseDouyinWebData(payload: string): DouyinWebData | null {
    let obj: Record<string, Object> | null = null;
    try {
      obj = recOf(JSON.parse(payload));
    } catch (e) {
      return null;
    }
    if (!obj) {
      return null;
    }
    const d: DouyinWebData = new DouyinWebData();
    d.video = strOf(obj['v']);
    d.hasVideo = numOf(obj['hv']) > 0;
    d.title = strOf(obj['title']);
    d.desc = strOf(obj['desc']);
    const imgs: Object[] | null = arrOf(obj['imgs']);
    if (imgs) {
      for (const n of imgs) {
        const u: string = strOf(n);
        if (u.length > 0) {
          d.images.push(u);
        }
      }
    }
    // r318：DOM 全量图集（老脚本没带时为空数组，图文收尾自动回退到 images 老规则）
    const imgsAll: Object[] | null = arrOf(obj['imgsAll']);
    if (imgsAll) {
      for (const n of imgsAll) {
        const u: string = strOf(n);
        if (u.length > 0) {
          d.imagesAll.push(u);
        }
      }
    }
    // r314 诊断字段：老脚本没带时 perf / bodyHint 为空、htmlLen 为 -1，不影响原有判定
    d.perf = strOf(obj['perf']);
    const hl: Object | undefined = obj['htmlLen'];
    d.htmlLen = typeof hl === 'number' ? hl as number : -1;
    d.bodyHint = strOf(obj['bodyHint']);
    return d;
  }

  /** 视频版结果：video 地址是 http(s) 直链时组装单视频候选，否则返回 null（继续等） */
  static douyinVideoResultFromWeb(data: DouyinWebData): ShareParseResult | null {
    if (!data.video.startsWith('http')) {
      return null;
    }
    const result: ShareParseResult = ShareParser.douyinWebBaseResult(data);
    const c: ShareCandidate = new ShareCandidate();
    c.kind = 'video';
    // r318：提取到的常是带水印的 playwm 地址，换成 play 取无水印版（与 r312 老解析器
    // 对 play_addr 地址的处理一致）；perf 探针地址也经此组装，一并覆盖。
    c.url = data.video.replace('aweme/v1/playwm/', 'aweme/v1/play/');
    c.label = '视频';
    c.fileName = `${ShareParser.fileBase(result.title, '抖音作品')}.mp4`;
    c.platform = result.platform;
    c.referer = result.referer;
    result.candidates.push(c);
    return result;
  }

  /**
   * 图文版结果：图片先按抖音 CDN 域名过滤（byteimg / snssdk / douyinpic / bytecdn），
   * 去重保序后全量组装（r329 起不再按仓库丢弃，多仓库只落观察日志）；一张都没有返回 null。
   * 页面里有 video 元素时不要调这个方法——
   * 那是视频作品还没给出地址，封面图混进来会误报（调用方负责判断）。
   */
  static douyinImageResultFromWeb(data: DouyinWebData): ShareParseResult | null {
    const hosts: string[] = ['byteimg', 'snssdk', 'douyinpic', 'bytecdn'];
    const seen: Set<string> = new Set<string>();
    const urls: string[] = [];
    for (const u of data.images) {
      const low: string = u.toLowerCase();
      let ok: boolean = false;
      for (const h of hosts) {
        if (low.indexOf(h) >= 0) {
          ok = true;
          break;
        }
      }
      if (!ok || seen.has(u)) {
        continue;
      }
      seen.add(u);
      urls.push(u);
    }
    if (urls.length === 0) {
      return null;
    }
    // r329：r324 的仓库分组丢弃已删除——它误丢过异仓库正片（slides 五图只剩四图，
    // 20:24 与 20:57 两次实证）；表情混入改由 r328 的 scriptids 成员资格在页面侧分离。
    // 这里全量保留，跨仓库时只落一行 buckets 观察日志，不改变结果。
    ShareParser.logImageBuckets(urls);
    const result: ShareParseResult = ShareParser.douyinWebBaseResult(data);
    const base: string = ShareParser.fileBase(result.title, '抖音作品');
    let idx: number = 0;
    for (const u of urls) {
      idx++;
      const c: ShareCandidate = new ShareCandidate();
      c.kind = 'image';
      c.url = u;
      c.label = `图片 ${idx}`;
      c.fileName = `${base}_${idx}.${ShareParser.imageExt(u)}`;
      c.platform = result.platform;
      c.referer = result.referer;
      result.candidates.push(c);
    }
    return result;
  }

  /**
   * 图片地址的仓库键——路径第一段（如 tos-cn-i-0813c000-ce）；
   * 第一段是 obj 时取 obj 加第二段（/obj/tos-cn-i-tsj2vxp0zn/... 按其仓库归组），
   * 抠不出路径段时返回空串（同归一组）。r329 起仅供 logImageBuckets 的观察日志使用，
   * 不再参与任何丢弃判定（r324 的分组丢弃已删除）。
   */
  private static imageBucketKey(url: string): string {
    let rest: string = url;
    const schemeEnd: number = rest.indexOf('://');
    if (schemeEnd >= 0) {
      rest = rest.substring(schemeEnd + 3);
    }
    const q: number = rest.indexOf('?');
    if (q >= 0) {
      rest = rest.substring(0, q);
    }
    // 切分后第 0 段是域名，第 1 段起才是路径
    const parts: string[] = rest.split('/');
    if (parts.length < 2 || parts[1].length === 0) {
      return '';
    }
    if (parts[1] === 'obj' && parts.length >= 3 && parts[2].length > 0) {
      return `obj/${parts[2]}`;
    }
    return parts[1];
  }

  /**
   * r329：仅供观察的仓库分布日志——组装出的图片跨多个仓库时落一行
   * 「ShareParseWeb buckets <键>x<数> ...」（键截断 24 字、按首次出现顺序），
   * 单组不落行；只记日志，不丢任何图片（替代 r324 已删除的分组丢弃）。
   */
  private static logImageBuckets(urls: string[]): void {
    const order: string[] = [];
    const counts: Map<string, number> = new Map<string, number>();
    for (const u of urls) {
      const k: string = ShareParser.imageBucketKey(u);
      const prev: number | undefined = counts.get(k);
      if (prev === undefined) {
        order.push(k);
        counts.set(k, 1);
      } else {
        counts.set(k, prev + 1);
      }
    }
    if (order.length <= 1) {
      return;
    }
    const parts: string[] = [];
    for (const k of order) {
      const n: number | undefined = counts.get(k);
      const label: string = k.length > 24 ? k.substring(0, 24) : k;
      parts.push(`${label}x${n === undefined ? 0 : n}`);
    }
    logInfo(`ShareParseWeb buckets ${parts.join(' ')}`);
  }

  /** Web 提取结果的公共头：平台、Referer、清洗后的标题 */
  private static douyinWebBaseResult(data: DouyinWebData): ShareParseResult {
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '抖音';
    result.referer = 'https://www.douyin.com/';
    let title: string = ShareParser.cleanDouyinTitle(data.title);
    if (title.length === 0) {
      title = ShareParser.cleanDouyinTitle(data.desc);
    }
    result.title = title.length > 0 ? title : '抖音作品';
    return result;
  }

  /** og:title 常带站点后缀（比如结尾的「 - 抖音」），逐个剥掉 */
  private static cleanDouyinTitle(raw: string): string {
    let t: string = raw.trim();
    const suffixes: string[] = [' - 抖音', '- 抖音', ' | 抖音', '_抖音', ' - Douyin'];
    for (const s of suffixes) {
      if (t.endsWith(s)) {
        t = t.substring(0, t.length - s.length).trim();
      }
    }
    return t;
  }

  // ---------------- 小红书 ----------------

  /**
   * 小红书：分享页 HTML 里有 window.__INITIAL_STATE__，笔记在 note.noteDetailMap
   * 第一个条目的 note 里。状态块里有裸的 undefined 值，JSON.parse 前先换成 null。
   */
  private static async parseXiaohongshu(shareUrl: string): Promise<ShareParseResult> {
    let html: string;
    try {
      html = await ShareParser.fetchText(shareUrl, DESKTOP_UA);
    } catch (e) {
      throw new Error(`小红书解析失败：${(e as Error).message}`);
    }
    const data: Record<string, Object> | null = ShareParser.sliceJson(
      html, 'window.__INITIAL_STATE__', '小红书');
    if (!data) {
      throw new Error('小红书解析失败：未找到笔记数据');
    }
    let note: Record<string, Object> | null = null;
    const noteStore: Record<string, Object> | null = recOf(data['note']);
    if (noteStore) {
      const map: Record<string, Object> | null = recOf(noteStore['noteDetailMap']);
      if (map) {
        const keys: string[] = Object.keys(map);
        if (keys.length > 0) {
          const entry: Record<string, Object> | null = recOf(map[keys[0]]);
          if (entry) {
            note = recOf(entry['note']);
          }
        }
      }
    }
    if (!note) {
      note = ShareParser.findXhsNote(data, 0);
    }
    if (!note) {
      throw new Error('小红书解析失败：未找到笔记数据');
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = '小红书';
    result.referer = 'https://www.xiaohongshu.com/';
    let title: string = strOf(note['title']);
    if (title.length === 0) {
      title = strOf(note['desc']);
      if (title.length > 60) {
        title = title.substring(0, 60);
      }
    }
    result.title = title.length > 0 ? title : '小红书笔记';
    const base: string = ShareParser.fileBase(result.title, '小红书笔记');

    const videoRec: Record<string, Object> | null = recOf(note['video']);
    if (videoRec) {
      let vUrl: string = '';
      const media: Record<string, Object> | null = recOf(videoRec['media']);
      const stream: Record<string, Object> | null = media ? recOf(media['stream']) : null;
      if (stream) {
        const h264: Object[] | null = arrOf(stream['h264']);
        if (h264 && h264.length > 0) {
          const first: Record<string, Object> | null = recOf(h264[0]);
          vUrl = first ? strOf(first['masterUrl']) : '';
        }
        if (vUrl.length === 0) {
          const h265: Object[] | null = arrOf(stream['h265']);
          if (h265 && h265.length > 0) {
            const first: Record<string, Object> | null = recOf(h265[0]);
            vUrl = first ? strOf(first['masterUrl']) : '';
          }
        }
      }
      if (vUrl.length === 0) {
        vUrl = strOf(videoRec['url']);
      }
      if (vUrl.length > 0) {
        const c: ShareCandidate = new ShareCandidate();
        c.kind = 'video';
        c.url = vUrl;
        c.label = '视频';
        c.fileName = `${base}.mp4`;
        c.platform = result.platform;
        c.referer = result.referer;
        result.candidates.push(c);
      }
    }
    const imageList: Object[] | null = arrOf(note['imageList']);
    if (imageList) {
      let imgIdx: number = 0;
      for (const imgNode of imageList) {
        const imgRec: Record<string, Object> | null = recOf(imgNode);
        if (!imgRec) {
          continue;
        }
        let iUrl: string = strOf(imgRec['urlDefault']);
        if (iUrl.length === 0) {
          iUrl = strOf(imgRec['urlPre']);
        }
        if (iUrl.length === 0) {
          iUrl = strOf(imgRec['url']);
        }
        if (iUrl.length === 0) {
          continue;
        }
        imgIdx++;
        const c: ShareCandidate = new ShareCandidate();
        c.kind = 'image';
        c.url = iUrl;
        c.label = `图片 ${imgIdx}`;
        c.fileName = `${base}_${imgIdx}.${ShareParser.imageExt(iUrl)}`;
        c.platform = result.platform;
        c.referer = result.referer;
        result.candidates.push(c);
      }
    }
    if (result.candidates.length === 0) {
      throw new Error('小红书解析失败：未找到可下载的视频或图片');
    }
    logWarn(`小红书解析成功: ${result.title}，${result.candidates.length} 个媒体`);
    return result;
  }

  /** 结构路径没命中时的兜底：找带 imageList、或带 video 且有标题的对象 */
  private static findXhsNote(node: Object | undefined, depth: number): Record<string, Object> | null {
    if (node === undefined || node === null || depth > 14) {
      return null;
    }
    if (Array.isArray(node)) {
      const arr: Object[] = node as Object[];
      for (const el of arr) {
        const r: Record<string, Object> | null = ShareParser.findXhsNote(el, depth + 1);
        if (r) {
          return r;
        }
      }
      return null;
    }
    const rec: Record<string, Object> | null = recOf(node);
    if (!rec) {
      return null;
    }
    if (rec['imageList'] !== undefined ||
      (rec['video'] !== undefined && (rec['title'] !== undefined || rec['desc'] !== undefined))) {
      return rec;
    }
    for (const k of Object.keys(rec)) {
      const r: Record<string, Object> | null = ShareParser.findXhsNote(rec[k], depth + 1);
      if (r) {
        return r;
      }
    }
    return null;
  }

  // ---------------- YouTube ----------------

  /**
   * YouTube：网页里拿不到直链，改调 youtubei 播放器接口（ANDROID 客户端身份，
   * 这个客户端返回的 formats 里常有可直接下载的地址）。带 url 的格式才能用；
   * 只剩分离流时退而求其次取视频流并在标题上标（无声）。
   */
  private static async parseYoutube(pageUrl: string): Promise<ShareParseResult> {
    const videoId: string = ShareParser.extractYoutubeId(pageUrl);
    if (videoId.length === 0) {
      throw new Error('YouTube 解析失败：无法识别视频 ID');
    }
    const client: Record<string, Object> = {
      'clientName': 'ANDROID',
      'clientVersion': '21.26.364',
      'androidSdkVersion': 30,
      'osName': 'Android',
      'osVersion': '11',
      'hl': 'en',
      'gl': 'US'
    };
    // r340：先取 visitorData 再发 player 请求。旧客户端 19.09.37 已被 YouTube
    // 下线，且如今不带 visitorData 的请求会被以 FAILED_PRECONDITION 拒掉
    // （HTTP 400，本地与真机都实测中招——这正是 r312 起 YouTube 解析全灭的原因；
    // 配方照 yt-dlp 现行客户端定义：版本 21.26.364 + 首页抠 visitorData）。
    // 取不到就照常发（不带），并落一行日志标记。
    let visitorData: string = '';
    try {
      const home: string = await ShareParser.fetchText('https://www.youtube.com/', DESKTOP_UA);
      const m: RegExpExecArray | null = /"visitorData":"([^"]+)"/.exec(home);
      if (m && m[1]) {
        visitorData = m[1];
      }
    } catch (e) {
      visitorData = '';
    }
    logInfo(`ShareParse youtube visitorData=${visitorData.length > 0 ? 'ok' : 'missing'}`);
    if (visitorData.length > 0) {
      client['visitorData'] = visitorData;
    }
    const contextRec: Record<string, Object> = { 'client': client };
    const cpc: Record<string, Object> = { 'vis': 0, 'splay': false };
    const pbc: Record<string, Object> = { 'contentPlaybackContext': cpc };
    const payload: Record<string, Object> = {
      'context': contextRec,
      'videoId': videoId,
      'playbackContext': pbc,
      'racyCheckOk': true,
      'contentCheckOk': true
    };
    let resp: HttpTextResult;
    try {
      resp = await ShareParser.requestText(
        `https://www.youtube.com/youtubei/v1/player?key=${YOUTUBE_INNERTUBE_KEY}`,
        http.RequestMethod.POST, YOUTUBE_ANDROID_UA,
        { 'Content-Type': 'application/json' }, JSON.stringify(payload), 0);
    } catch (e) {
      throw new Error(`YouTube 解析失败：${(e as Error).message}`);
    }
    if (resp.code !== 200) {
      throw new Error(`YouTube 解析失败：接口返回 HTTP ${resp.code}`);
    }
    let data: Record<string, Object> | null = null;
    try {
      data = recOf(JSON.parse(resp.body));
    } catch (e) {
      throw new Error('YouTube 解析失败：接口数据损坏');
    }
    if (!data) {
      throw new Error('YouTube 解析失败：接口数据损坏');
    }
    const ps: Record<string, Object> | null = recOf(data['playabilityStatus']);
    const status: string = ps ? strOf(ps['status']) : '';
    if (status !== 'OK') {
      const reason: string = ps ? strOf(ps['reason']) : '';
      throw new Error(`YouTube 解析失败：${reason.length > 0 ? reason : '视频不可播放'}`);
    }
    const details: Record<string, Object> | null = recOf(data['videoDetails']);
    let title: string = details ? strOf(details['title']) : '';
    if (title.length === 0) {
      title = 'YouTube 视频';
    }
    const sd: Record<string, Object> | null = recOf(data['streamingData']);
    let chosenUrl: string = '';
    let videoOnly: boolean = false;
    if (sd) {
      chosenUrl = ShareParser.pickProgressive(arrOf(sd['formats']));
      if (chosenUrl.length === 0) {
        chosenUrl = ShareParser.pickAdaptiveVideo(arrOf(sd['adaptiveFormats']));
        videoOnly = chosenUrl.length > 0;
      }
    }
    if (chosenUrl.length === 0) {
      throw new Error('YouTube 未返回可直接下载的地址');
    }
    if (videoOnly) {
      title = `${title}（无声）`;
    }
    const result: ShareParseResult = new ShareParseResult();
    result.platform = 'YouTube';
    result.referer = 'https://www.youtube.com/';
    result.title = title;
    const c: ShareCandidate = new ShareCandidate();
    c.kind = 'video';
    c.url = chosenUrl;
    c.label = '视频';
    c.fileName = `${ShareParser.fileBase(title, 'YouTube视频')}.mp4`;
    c.platform = result.platform;
    c.referer = result.referer;
    result.candidates.push(c);
    // r340：字幕轨道一并带回（结果弹窗列出、可单独下成 SRT）
    result.captions = ShareParser.parseCaptionTracks(data);
    const fmtArr: Object[] | null = sd ? arrOf(sd['formats']) : null;
    const adpArr: Object[] | null = sd ? arrOf(sd['adaptiveFormats']) : null;
    const fmtCount: number = (fmtArr ? fmtArr.length : 0) + (adpArr ? adpArr.length : 0);
    logInfo(`ShareParse youtube play=${status} formats=${fmtCount} captions=${result.captions.length}`);
    logWarn(`YouTube 解析成功: ${title}`);
    return result;
  }

  /** r340：从 player 响应里抠字幕轨道；结构对不上就返回空数组（字幕是附加信息，不拦解析） */
  private static parseCaptionTracks(data: Record<string, Object>): ShareCaptionTrack[] {
    const out: ShareCaptionTrack[] = [];
    const caps: Record<string, Object> | null = recOf(data['captions']);
    const renderer: Record<string, Object> | null =
      caps ? recOf(caps['playerCaptionsTracklistRenderer']) : null;
    const tracks: Object[] | null = renderer ? arrOf(renderer['captionTracks']) : null;
    if (!tracks) {
      return out;
    }
    for (const node of tracks) {
      const t: Record<string, Object> | null = recOf(node);
      if (!t) {
        continue;
      }
      const baseUrl: string = strOf(t['baseUrl']);
      if (baseUrl.length === 0) {
        continue;
      }
      const track: ShareCaptionTrack = new ShareCaptionTrack();
      track.languageCode = strOf(t['languageCode']);
      track.isAsr = strOf(t['kind']) === 'asr';
      track.baseUrl = baseUrl;
      const name: Record<string, Object> | null = recOf(t['name']);
      let display: string = name ? strOf(name['simpleText']) : '';
      if (display.length === 0 && name) {
        const runs: Object[] | null = arrOf(name['runs']);
        if (runs) {
          for (const rn of runs) {
            const rr: Record<string, Object> | null = recOf(rn);
            if (rr) {
              display += strOf(rr['text']);
            }
          }
        }
      }
      track.displayName = display.length > 0 ? display : track.languageCode;
      out.push(track);
    }
    return out;
  }

  /** 合并流（带声音）里挑：itag 22 优先，其次 18，再其次画质最高且带直链的 */
  private static pickProgressive(formats: Object[] | null): string {
    if (!formats) {
      return '';
    }
    let url22: string = '';
    let url18: string = '';
    let bestUrl: string = '';
    let bestHeight: number = -1;
    let bestBitrate: number = -1;
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0) {
        continue; // 没直链的是加密签名格式，解不了，跳过
      }
      const itag: number = numOf(f['itag']);
      if (itag === 22) {
        url22 = u;
      } else if (itag === 18) {
        url18 = u;
      }
      const h: number = numOf(f['height']);
      const b: number = numOf(f['bitrate']);
      if (h > bestHeight || (h === bestHeight && b > bestBitrate)) {
        bestHeight = h;
        bestBitrate = b;
        bestUrl = u;
      }
    }
    if (url22.length > 0) {
      return url22;
    }
    if (url18.length > 0) {
      return url18;
    }
    return bestUrl;
  }

  /** 分离流里挑视频：只要 video/mp4 且带直链的，取码率最高（下回来是无声的） */
  private static pickAdaptiveVideo(formats: Object[] | null): string {
    if (!formats) {
      return '';
    }
    let bestUrl: string = '';
    let bestBitrate: number = -1;
    for (const node of formats) {
      const f: Record<string, Object> | null = recOf(node);
      if (!f) {
        continue;
      }
      const u: string = strOf(f['url']);
      if (u.length === 0) {
        continue;
      }
      if (strOf(f['mimeType']).indexOf('video/mp4') < 0) {
        continue;
      }
      const b: number = numOf(f['bitrate']);
      if (b > bestBitrate) {
        bestBitrate = b;
        bestUrl = u;
      }
    }
    return bestUrl;
  }

  /** 从 watch / youtu.be / shorts / live / embed 各种链接形态里抠视频 ID */
  private static extractYoutubeId(url: string): string {
    const markers: string[] = ['youtu.be/', 'shorts/', 'live/', 'embed/', 'v/'];
    for (const m of markers) {
      const idx: number = url.indexOf(m);
      if (idx >= 0) {
        return ShareParser.takeId(url, idx + m.length);
      }
    }
    const q: number = url.indexOf('?v=');
    if (q >= 0) {
      return ShareParser.takeId(url, q + 3);
    }
    const a: number = url.indexOf('&v=');
    if (a >= 0) {
      return ShareParser.takeId(url, a + 3);
    }
    return '';
  }

  /** 从 start 起连取 ID 合法字符（字母数字与 - _），最长 20 */
  private static takeId(url: string, start: number): string {
    let out: string = '';
    for (let i: number = start; i < url.length && out.length < 20; i++) {
      const ch: string = url.charAt(i);
      const ok: boolean = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
        (ch >= '0' && ch <= '9') || ch === '-' || ch === '_';
      if (!ok) {
        break;
      }
      out += ch;
    }
    return out;
  }

  // ---------------- 共享工具 ----------------

  /**
   * 从 HTML 里切出 `marker = {…}` 的 JSON 并解析：从等号后取到紧跟的 script 闭合标签前。
   * 小红书的状态块有裸 undefined，解析前先整体换成 null。
   */
  private static sliceJson(html: string, marker: string, platformName: string): Record<string, Object> | null {
    const mIdx: number = html.indexOf(marker);
    if (mIdx < 0) {
      return null;
    }
    const eq: number = html.indexOf('=', mIdx);
    const endTag: number = eq > 0 ? html.indexOf('</script>', eq) : -1;
    if (eq < 0 || endTag < 0) {
      return null;
    }
    let jsonText: string = html.substring(eq + 1, endTag).trim();
    if (jsonText.endsWith(';')) {
      jsonText = jsonText.substring(0, jsonText.length - 1);
    }
    if (platformName === '小红书') {
      jsonText = jsonText.split('undefined').join('null');
    }
    try {
      return recOf(JSON.parse(jsonText));
    } catch (e) {
      logWarn(`${platformName} 状态 JSON 解析失败: ${(e as Error).message}`);
      return null;
    }
  }
}
