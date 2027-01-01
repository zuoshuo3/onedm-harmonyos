/**
 * 阿里云盘分享解析（快传 /t/ + 普通分享 /s/）。
 * 2026-12-30 实测：快传免登录只能看顶层预览
 * （adrive/v1/share/getByAnonymous），列目录/取直链接口匿名 401，
 * 必须登录；普通分享免登录可换 share_token 递归列目录
 * （v2/share_link/get_share_token + adrive/v2/file/list_by_share），
 * 取直链同样须登录。登录态不在 Cookie 里，在浏览器页 localStorage
 * 的 token（access/refresh），勾选下载时经隐藏宿主读一次、只在内存，
 * 过期用 refresh_token 刷新，不落盘不进日志（只记是否存在）。
 * 文件夹勾选后（GitHub 成熟口径 aligo/OpenList/CatVod）：带登录态
 * getShareToken → list_by_share（或 adrive/v3/file/list）递归列分享目录
 * → 每个文件单独 adrive/v2/batch /file/copy 转存 → async_task 轮询
 * → get_download_url 取直链。整包 share/saveFile 只作回退：转存条目
 * 只有 domain/file/drive/async_task/status、没有 type/file_name，
 * 不能靠 file_name 是否为空猜文件夹（r1059 真机 expand=0 根因），
 * 回退时轮询 async_task 后用文件详情查真实 type 再展开。
 * 转存副本留在自己网盘不删（删了直链可能失效），同百度口径。
 * 下载头：阿里 CDN 签名链 x-oss-additional-headers=referer，认 Referer https://www.aliyundrive.com/（alipan.com 必 403，真机 r1063 实证）+ 桌面 UA。
 * 图片/视频/压缩包/安装包/文本等各种格式都出候选，不按类型过滤。
 */
import util from '@ohos.util';
import webview from '@ohos.web.webview';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { logLoginHint, loginHintText } from '../utils/LoginHints';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';
import { SniffHost } from './SniffHost';
import { SettingsStore } from './SettingsStore';

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
/**
 * r1071：saveFile 转存条目字段读取。真机结构 items[].keys=id,status,body，
 * file_id/drive_id/size/download_url 都在 body 内，顶层读恒为空——云端
 * 失败落本地时转存成功却取不到新文件 id，lazy no link。顶层优先、
 * body 兜底，两种结构都认。
 */
function savedItemField(item: Record<string, Object>, key: string): Object | undefined {
  const top: Object | undefined = item[key];
  if (top !== undefined && top !== null && asString(top).length > 0) {
    return top;
  }
  const body: Record<string, Object> | null = asRecord(item['body']);
  return body !== null ? body[key] : top;
}
function asString(v: Object | undefined): string {
  if (typeof v === 'string') {
    return v;
  }
  if (typeof v === 'number' && Number.isFinite(v)) {
    return `${v}`;
  }
  return '';
}
function asNumber(v: Object | undefined): number {
  if (typeof v === 'number' && Number.isFinite(v)) {
    return v;
  }
  if (typeof v === 'string') {
    const n: number = parseFloat(v);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}
function bodyJson(resp: RawHttpResponse): Record<string, Object> | null {
  try {
    const text: string = new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
    return asRecord(JSON.parse(text) as Object);
  } catch (e) {
    return null;
  }
}
function extOf(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
}

const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
const API: string = 'https://api.aliyundrive.com';

class QueueItem {
  fid: string = 'root';
  depth: number = 0;
  prefix: string = '';
}

class ShareFileItem {
  fileId: string = '';
  name: string = '';
  size: number = 0;
  prefix: string = '';
}

class ListShareResult {
  /** 至少一次列目录接口成功（空目录也算 ok，与接口失败区分） */
  ok: boolean = false;
  files: ShareFileItem[] = [];
}

class CopyResult {
  driveId: string = '';
  fileId: string = '';
  url: string = '';
}

class AsyncTry {
  path: string = '';
  body: Record<string, Object> = {};
  constructor(path: string, body: Record<string, Object>) {
    this.path = path;
    this.body = body;
  }
}

function sleepMs(ms: number): Promise<void> {
  return new Promise<void>((res: () => void) => {
    setTimeout(() => res(), ms);
  });
}

export class AliShare {
  static isShareHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    return h === 'alipan.com' || h.endsWith('.alipan.com') ||
      h === 'aliyundrive.com' || h.endsWith('.aliyundrive.com');
  }
  static isLazyUrl(url: string): boolean {
    return url.startsWith('ali://');
  }
  /** 最近一次懒取失败是否因未登录（UI 提示口径同百度） */
  static lastLazyNeedLogin: boolean = false;
  static lastLazyError: string = '';

  private static pwdByShare: Map<string, string> = new Map<string, string>();
  private static accessToken: string = '';
  private static refreshToken: string = '';
  private static tokenExpireAt: number = 0;
  private static driveId: string = '';

  private static headers(auth: boolean = false,
    shareToken: string = ''): Record<string, string> {
    const h: Record<string, string> = {
      'User-Agent': UA,
      'Content-Type': 'application/json',
      'Referer': 'https://www.alipan.com/',
      'X-Canary': 'client=web,app=adrive,version=v0.0.1'
    };
    if (auth && AliShare.accessToken.length > 0) {
      h['Authorization'] = `Bearer ${AliShare.accessToken}`;
    }
    if (shareToken.length > 0) {
      h['x-share-token'] = shareToken;
    }
    return h;
  }

  private static async post(path: string, body: Record<string, Object>,
    auth: boolean = false, shareToken: string = ''):
    Promise<Record<string, Object> | null> {
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      `${API}${path}`, 'POST', AliShare.headers(auth, shareToken),
      JSON.stringify(body), 0);
    const data: Record<string, Object> | null = bodyJson(resp);
    if (resp.code < 200 || resp.code >= 300) {
      logWarn(`[ali] POST ${path} HTTP ${resp.code} ` +
        `code=${data !== null ? asString(data['code']) : ''}`);
      return null;
    }
    return data;
  }

  private static pushCandidate(result: PageMediaResult, lazyUrl: string,
    name: string, size: number, prefix: string, isFolder: boolean,
    thumbnail: string = ''): void {
    const ext: string = isFolder ? '' : extOf(name);
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = lazyUrl;
    candidate.fileName = name;
    candidate.title = name;
    candidate.format = ext;
    candidate.estimatedBytes = size;
    candidate.sizeExact = size > 0;
    candidate.mainVideo = ['mp4', 'mkv', 'mov', 'webm', 'avi', 'flv', 'ts', 'm4v']
      .includes(ext);
    candidate.isAudio = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus']
      .includes(ext);
    candidate.kind = candidate.mainVideo ? 'video' :
      (candidate.isAudio ? 'audio' :
        (['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'heic'].includes(ext) ?
          'image' : ''));
    candidate.referer = 'https://www.aliyundrive.com/';
    if (isFolder) {
      candidate.qualityKey = 'ali-folder';
    }
    const option: QualityOption = new QualityOption();
    option.key = `${result.candidates.length}`;
    option.groupKey = `ali:${lazyUrl}`;
    option.estimatedBytes = size;
    option.label = prefix + name + (isFolder ? '（文件夹）' : '');
    option.subLabel = isFolder ? '文件夹 · 下载时登录展开' :
      `${ext.length > 0 ? ext.toUpperCase() + ' · ' : ''}` +
      `${size > 0 ? formatSize(size) : '大小待下载时确认'}`;
    result.candidates.push(candidate);
    result.options.push(option);
  }

  static async resolve(shareUrl: string,
    isCancelled: () => boolean = (): boolean => false):
    Promise<PageMediaResult | null> {
    const m: RegExpExecArray | null = /\/(t|s)\/([A-Za-z0-9_-]+)/.exec(shareUrl);
    if (m === null) {
      return null;
    }
    const kind: string = m[1];
    const shareId: string = m[2];
    const pwdMatch: RegExpExecArray | null =
      /[?&](?:pwd|passcode)=([^&#]+)/.exec(shareUrl);
    const pwd: string = pwdMatch !== null ? decodeURIComponent(pwdMatch[1]) : '';
    AliShare.pwdByShare.set(shareId, pwd);
    try {
      const result: PageMediaResult = new PageMediaResult();
      result.pageUrl = shareUrl;
      result.title = '阿里云盘';
      if (kind === 't') {
        const data: Record<string, Object> | null = await AliShare.post(
          `/adrive/v1/share/getByAnonymous?share_id=${encodeURIComponent(shareId)}`,
          { 'share_id': shareId });
        const listRaw: Object | undefined =
          data !== null ? data['preview_file_list'] : undefined;
        const list: Object[] = Array.isArray(listRaw) ? listRaw as Object[] : [];
        for (const raw of list) {
          const f: Record<string, Object> | null = asRecord(raw);
          if (f === null || asString(f['name']).length === 0 ||
            asString(f['file_id']).length === 0) {
            continue;
          }
          AliShare.pushCandidate(result,
            `ali://t/${shareId}/${asString(f['file_id'])}`,
            asString(f['name']), asNumber(f['size']), '',
            asString(f['type']) === 'folder', asString(f['thumbnail']));
        }
        if (result.candidates.length === 0) {
          const failed: PageMediaResult = new PageMediaResult();
          failed.pageUrl = shareUrl;
          failed.noteText = '快传下无有效文件，无法查看（可能已失效或已被保存）';
          logWarn('[ali] transport no valid file');
          return failed;
        }
        result.noteText = '快传下载需在浏览器登录阿里云盘后本地下载';
        logInfo(`[ali] transport ok candidates=${result.candidates.length}`);
        return result;
      }
      // 普通分享：免登录换 share_token 递归列目录
      const tk: Record<string, Object> | null = await AliShare.post(
        '/v2/share_link/get_share_token',
        { 'share_id': shareId, 'share_pwd': pwd });
      const shareToken: string = tk !== null ? asString(tk['share_token']) : '';
      if (shareToken.length === 0) {
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        failed.noteText = '阿里云盘分享解析失败，链接可能已失效或需要提取码' +
          '（提取码加到链接后 ?pwd=提取码）';
        return failed;
      }
      const folderMatch: RegExpExecArray | null =
        /\/folder\/([A-Za-z0-9_-]+)/.exec(shareUrl);
      const rootItem: QueueItem = new QueueItem();
      rootItem.fid = folderMatch !== null ? folderMatch[1] : 'root';
      const queue: QueueItem[] = [rootItem];
      let requests: number = 0;
      while (!isCancelled() && queue.length > 0 && requests < 60 &&
        result.candidates.length < 200) {
        const cur: QueueItem = queue.shift() as QueueItem;
        let marker: string = '';
        while (!isCancelled() && requests < 60 &&
          result.candidates.length < 200) {
          requests++;
          const data: Record<string, Object> | null = await AliShare.post(
            '/adrive/v2/file/list_by_share',
            {
              'share_id': shareId, 'parent_file_id': cur.fid, 'limit': 100,
              'marker': marker, 'order_by': 'name', 'order_direction': 'ASC'
            }, false, shareToken);
          const itemsRaw: Object | undefined =
            data !== null ? data['items'] : undefined;
          if (!Array.isArray(itemsRaw)) {
            return result.candidates.length > 0 ? result : null;
          }
          for (const raw of itemsRaw as Object[]) {
            const f: Record<string, Object> | null = asRecord(raw);
            if (f === null || asString(f['name']).length === 0 ||
              asString(f['file_id']).length === 0) {
              continue;
            }
            if (asString(f['type']) === 'folder') {
              if (cur.depth < 5) {
                const sub: QueueItem = new QueueItem();
                sub.fid = asString(f['file_id']);
                sub.depth = cur.depth + 1;
                sub.prefix = `${cur.prefix}${asString(f['name'])}/`;
                queue.push(sub);
              }
              continue;
            }
            AliShare.pushCandidate(result,
              `ali://s/${shareId}/${asString(f['file_id'])}`,
              asString(f['name']), asNumber(f['size']), cur.prefix, false,
              asString(f['thumbnail']));
            if (result.candidates.length >= 200) {
              break;
            }
          }
          marker = data !== null ? asString(data['next_marker']) : '';
          if (marker.length === 0) {
            break;
          }
        }
      }
      if (isCancelled()) {
        return null;
      }
      if (result.candidates.length === 0) {
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        failed.noteText = '阿里云盘分享里没有可下载文件（可能已失效）';
        return failed;
      }
      result.noteText = '取直链需在浏览器登录阿里云盘后本地下载';
      logInfo(`[ali] share ok candidates=${result.candidates.length} requests=${requests}`);
      return result;
    } catch (e) {
      logWarn(`[ali] resolve failed: ${(e as Error).message}`);
      return null;
    }
  }

  /**
   * 读浏览器登录态 token（localStorage，只在内存）；过期自动刷新。
   * 双 profile：浏览器可能在无痕里登录（无痕默认开时），普通宿主读不到
   * 无痕 localStorage——按无痕默认设置排先后，两个 profile 都试。
   * 多 origin：token 可能存在 www.alipan.com / www.aliyundrive.com 等
   * 任一域名下，逐个载入读，命中 access_token 即停。
   */
  /** 平台账号保存/检查用：localStorage 是否有可用登录态（只回布尔） */
  static async hasSavedAuth(): Promise<boolean> {
    return AliShare.ensureAuth();
  }

  private static async ensureAuth(): Promise<boolean> {
    if (AliShare.accessToken.length > 0 &&
      Date.now() < AliShare.tokenExpireAt - 60000) {
      return true;
    }
    if (AliShare.refreshToken.length > 0 &&
      await AliShare.refreshAuth()) {
      return true;
    }
    const origins: string[] = [
      'https://www.alipan.com/', 'https://www.aliyundrive.com/',
      'https://alipan.com/', 'https://aliyundrive.com/'
    ];
    let incognitoFirst: boolean = false;
    try {
      incognitoFirst = SettingsStore.getInstance().incognitoDefault;
    } catch (e) { /* 设置未就绪按普通优先 */ }
    const profiles: boolean[] = incognitoFirst ? [true, false] : [false, true];
    for (const incognito of profiles) {
      for (const origin of origins) {
        const token: Record<string, Object> | null =
          await AliShare.readTokenFrom(incognito, origin);
        if (token === null) {
          continue;
        }
        AliShare.accessToken = asString(token['access_token']);
        AliShare.refreshToken = asString(token['refresh_token']);
        const expire: string = asString(token['expire_time']);
        const expireNum: number = asNumber(token['expire_time']);
        AliShare.tokenExpireAt = expireNum > 0 ?
          (expireNum < 100000000000 ? expireNum * 1000 : expireNum) :
          (expire.length > 0 ? Date.parse(expire) : 0);
        if (!Number.isFinite(AliShare.tokenExpireAt)) {
          AliShare.tokenExpireAt = 0;
        }
        logInfo(`[ali] auth presence access=${AliShare.accessToken.length > 0} ` +
          `refresh=${AliShare.refreshToken.length > 0} ` +
          `profile=${incognito ? 'incognito' : 'normal'} origin=${origin}`);
        if (AliShare.accessToken.length === 0) {
          continue;
        }
        if (Date.now() >= AliShare.tokenExpireAt - 60000 &&
          AliShare.refreshToken.length > 0) {
          if (await AliShare.refreshAuth()) {
            return true;
          }
          continue;
        }
        return true;
      }
    }
    logInfo('[ali] auth presence access=false refresh=false ' +
      '(both profiles, all origins)');
    return false;
  }

  /** 在指定 profile 的宿主载入 origin，读 localStorage/sessionStorage
   * 里含 access_token 的 token 条目；读不到返回 null。不记 token 值。 */
  private static async readTokenFrom(incognito: boolean, origin: string):
    Promise<Record<string, Object> | null> {
    try {
      const loaded: boolean = incognito ?
        await SniffHost.loadIncognitoPage(origin) :
        await SniffHost.loadPage(origin);
      const controller: webview.WebviewController | null = incognito ?
        SniffHost.getIncognitoController() : SniffHost.getController();
      if (!loaded || controller === null) {
        logWarn(`[ali] auth host load failed profile=` +
          `${incognito ? 'incognito' : 'normal'} origin=${origin}`);
        return null;
      }
      // SPA 落点可能晚于 pageEnd 才写/刷新 token，空读时隔 800ms 再读一次
      for (let attempt: number = 0; attempt < 2; attempt++) {
        if (attempt > 0) {
          await new Promise<void>((res: () => void) => {
            setTimeout(() => res(), 800);
          });
        }
        const raw: string = await controller.runJavaScript(
          'try{(function(){var out=[];' +
          'function scan(st){try{for(var i=0;i<st.length;i++){' +
          'var k=st.key(i);if(!k)continue;' +
          'if(k==="token"||k.toLowerCase().indexOf("token")>=0){' +
          'var v=st.getItem(k);if(v&&v.indexOf("access_token")>=0)out.push(v);}}}' +
          'catch(e){}}' +
          'scan(localStorage);scan(sessionStorage);' +
          'return JSON.stringify(out);})()}catch(e){"[]"}');
        let text: string = raw ?? '';
        try {
          const unwrapped: Object = JSON.parse(text) as Object;
          if (typeof unwrapped === 'string') {
            text = unwrapped;
          }
        } catch (e) { /* 本就是原文 */ }
        let list: Object[] = [];
        try {
          const parsed: Object = JSON.parse(text) as Object;
          if (Array.isArray(parsed)) {
            list = parsed as Object[];
          }
        } catch (e) { /* 非 JSON 按空处理 */ }
        for (const item of list) {
          if (typeof item !== 'string') {
            continue;
          }
          try {
            const token: Record<string, Object> | null =
              asRecord(JSON.parse(item) as Object);
            if (token !== null &&
              asString(token['access_token']).length > 0) {
              return token;
            }
          } catch (e) { /* 单条坏 JSON 跳过 */ }
        }
      }
      return null;
    } catch (e) {
      logWarn(`[ali] auth read failed profile=` +
        `${incognito ? 'incognito' : 'normal'} origin=${origin}: ` +
        `${(e as Error).message}`);
      return null;
    }
  }

  private static async refreshAuth(): Promise<boolean> {
    try {
      const resp: RawHttpResponse = await HttpClient.fetchRaw(
        'https://auth.aliyundrive.com/v2/account/token', 'POST',
        AliShare.headers(),
        JSON.stringify({
          'grant_type': 'refresh_token',
          'refresh_token': AliShare.refreshToken
        }), 0);
      const data: Record<string, Object> | null = bodyJson(resp);
      const access: string = data !== null ? asString(data['access_token']) : '';
      if (access.length === 0) {
        logWarn(`[ali] auth refresh failed HTTP ${resp.code}`);
        AliShare.accessToken = '';
        AliShare.refreshToken = '';
        return false;
      }
      AliShare.accessToken = access;
      const refresh: string = asString(data !== null ? data['refresh_token'] : '');
      if (refresh.length > 0) {
        AliShare.refreshToken = refresh;
      }
      const expire: string = asString(data !== null ? data['expire_time'] : '');
      AliShare.tokenExpireAt = expire.length > 0 ? Date.parse(expire) :
        Date.now() + 3600000;
      const drive: string = asString(data !== null ? data['default_drive_id'] : '');
      if (drive.length > 0) {
        AliShare.driveId = drive;
      }
      logInfo('[ali] auth refreshed');
      return true;
    } catch (e) {
      logWarn(`[ali] auth refresh error: ${(e as Error).message}`);
      return false;
    }
  }

  private static async ensureDriveId(): Promise<string> {
    if (AliShare.driveId.length > 0) {
      return AliShare.driveId;
    }
    const data: Record<string, Object> | null =
      await AliShare.post('/v2/user/get', {}, true);
    AliShare.driveId = data !== null ? asString(data['default_drive_id']) : '';
    return AliShare.driveId;
  }

  private static async ownDownloadUrl(driveId: string, fileId: string):
    Promise<string> {
    let data: Record<string, Object> | null = await AliShare.post(
      '/v2/file/get_download_url',
      { 'drive_id': driveId, 'file_id': fileId, 'expire_sec': 14400 }, true);
    if (data === null || (asString(data['url']).length === 0 &&
      asString(data['download_url']).length === 0)) {
      data = await AliShare.post('/adrive/v2/file/get_download_url',
        { 'drive_id': driveId, 'file_id': fileId, 'expire_sec': 14400 }, true);
    }
    logInfo(`[ali] ownDownloadUrl keys=${data !== null ? Object.keys(data).join(',') : 'null'} ` +
      `urlLen=${data !== null ? asString(data['url']).length : 0} ` +
      `dlLen=${data !== null ? asString(data['download_url']).length : 0}`);
    if (data !== null) {
      const url: string = asString(data['url']);
      if (url.startsWith('https://')) {
        return url;
      }
      const dl: string = asString(data['download_url']);
      if (dl.startsWith('https://')) {
        return dl;
      }
      const cdn: string = asString(data['cdn_url']);
      if (cdn.startsWith('https://')) {
        return cdn;
      }
    }
    // get_download_url 对部分文件回空 url（真机 punish=0 亦然），
    // 云端实测 GET /v2/file/download 302 Location 给原画直链，
    // 本地同口径兜底。不能用 fetchRaw maxRedirects=0：鸿蒙 HTTP
    // 不回 302、直接抛 2300047 重定向超限（真机 r1064 实证），
    // 改 fetchRedirectLocation 流式截首个 Location。
    try {
      const loc: string = await HttpClient.fetchRedirectLocation(
        `${API}/v2/file/download?drive_id=${encodeURIComponent(driveId)}` +
        `&file_id=${encodeURIComponent(fileId)}`,
        AliShare.headers(true));
      logInfo(`[ali] own download-redirect locLen=${loc.length}`);
      return loc.startsWith('https://') ? loc : '';
    } catch (e) {
      logWarn(`[ali] own download-redirect error: ${(e as Error).message}`);
      return '';
    }
  }

  /**
   * 下载中签名链过期（约 15 分钟后新分段请求 403）时刷新直链。
   * source 可为建任务时存下的 ali:// 懒链接，或过期 CDN 链本身
   * （签名参数 dr=drive_id、f=转存副本 file_id，据此按 own 口径
   * 重新取链，不再重复转存）。失败返回空串，调用方落原重试。
   */
  static async refreshDirectLink(source: string, fileName: string,
    size: number): Promise<string> {
    let lazy: string = source;
    if (!AliShare.isLazyUrl(lazy)) {
      const dr: RegExpExecArray | null = /[?&]dr=([A-Za-z0-9_-]+)/.exec(source);
      const f: RegExpExecArray | null = /[?&]f=([A-Za-z0-9_-]+)/.exec(source);
      if (dr === null || f === null) {
        return '';
      }
      lazy = `ali://own/${dr[1]}/${f[1]}`;
    }
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = lazy;
    candidate.fileName = fileName;
    candidate.title = fileName;
    candidate.estimatedBytes = size;
    candidate.sizeExact = size > 0;
    // 刷新只接受原画链：preview 转码 m3u8 覆盖 task.url 后分段
    // 续拉会整任务重下、最后把清单当成品（真机 1.36GB 下成 72KB）
    if (!await AliShare.fetchDirectLink(candidate, true)) {
      return '';
    }
    return candidate.url.startsWith('https://') &&
      !AliShare.isPreviewUrl(candidate.url) ? candidate.url : '';
  }

  private static fillDirect(candidate: PageMediaCandidate, url: string): boolean {
    if (!url.startsWith('https://')) {
      return false;
    }
    candidate.url = url;
    candidate.referer = 'https://www.aliyundrive.com/';
    candidate.headersJson = JSON.stringify({
      'User-Agent': UA, 'Referer': 'https://www.aliyundrive.com/'
    });
    logInfo(`[ali] lazy ok name=${candidate.fileName} size=${candidate.estimatedBytes}`);
    return true;
  }

  /** 换 share_token：快传走 getShareToken（带登录态），普通分享走
   * get_share_token（提取码）；任一失败试另一个口径。 */
  private static async shareTokenFor(kind: string, shareId: string):
    Promise<string> {
    if (kind === 't') {
      const tk: Record<string, Object> | null = await AliShare.post(
        '/adrive/v1/share/getShareToken', { 'share_id': shareId }, true);
      const token: string = tk !== null ? asString(tk['share_token']) : '';
      if (token.length > 0) {
        return token;
      }
    }
    const pwd: string = AliShare.pwdByShare.get(shareId) ?? '';
    const tk2: Record<string, Object> | null = await AliShare.post(
      '/v2/share_link/get_share_token',
      { 'share_id': shareId, 'share_pwd': pwd }, kind === 't');
    const token2: string = tk2 !== null ? asString(tk2['share_token']) : '';
    if (token2.length > 0) {
      return token2;
    }
    if (kind !== 't') {
      const tk3: Record<string, Object> | null = await AliShare.post(
        '/adrive/v1/share/getShareToken', { 'share_id': shareId }, true);
      return tk3 !== null ? asString(tk3['share_token']) : '';
    }
    return '';
  }

  /**
   * 登录后递归列分享目录（文件夹展开主路）：list_by_share 与
   * adrive/v3/file/list 两个口径都试，哪个先成功就固定用哪个；
   * 带登录态 + x-share-token。深度≤5、请求≤60、文件≤200。
   */
  private static async listShareRecursive(shareId: string, shareToken: string,
    startFid: string): Promise<ListShareResult> {
    const out: ListShareResult = new ListShareResult();
    const rootItem: QueueItem = new QueueItem();
    rootItem.fid = startFid;
    const queue: QueueItem[] = [rootItem];
    let requests: number = 0;
    let endpoint: string = '';
    while (queue.length > 0 && requests < 60 && out.files.length < 200) {
      const cur: QueueItem = queue.shift() as QueueItem;
      let marker: string = '';
      while (requests < 60 && out.files.length < 200) {
        const paths: string[] = endpoint.length > 0 ? [endpoint] :
          ['/adrive/v2/file/list_by_share', '/adrive/v3/file/list'];
        let data: Record<string, Object> | null = null;
        let itemsRaw: Object | undefined = undefined;
        for (const path of paths) {
          requests++;
          data = await AliShare.post(path, {
            'share_id': shareId, 'parent_file_id': cur.fid, 'limit': 100,
            'marker': marker, 'order_by': 'name', 'order_direction': 'ASC'
          }, true, shareToken);
          itemsRaw = data !== null ? data['items'] : undefined;
          if (Array.isArray(itemsRaw)) {
            endpoint = path;
            break;
          }
        }
        if (!Array.isArray(itemsRaw)) {
          logWarn(`[ali] list share failed fid=${cur.fid} requests=${requests}`);
          return out;
        }
        out.ok = true;
        for (const raw of itemsRaw as Object[]) {
          const f: Record<string, Object> | null = asRecord(raw);
          if (f === null || asString(f['name']).length === 0 ||
            asString(f['file_id']).length === 0) {
            continue;
          }
          if (asString(f['type']) === 'folder') {
            if (cur.depth < 5) {
              const sub: QueueItem = new QueueItem();
              sub.fid = asString(f['file_id']);
              sub.depth = cur.depth + 1;
              sub.prefix = `${cur.prefix}${asString(f['name'])}/`;
              queue.push(sub);
            }
            continue;
          }
          const item: ShareFileItem = new ShareFileItem();
          item.fileId = asString(f['file_id']);
          item.name = asString(f['name']);
          item.size = asNumber(f['size']);
          item.prefix = cur.prefix;
          out.files.push(item);
          if (out.files.length >= 200) {
            break;
          }
        }
        marker = data !== null ? asString(data['next_marker']) : '';
        if (marker.length === 0) {
          break;
        }
      }
    }
    logInfo(`[ali] list share ok=${out.ok} files=${out.files.length} ` +
      `requests=${requests} endpoint=${endpoint}`);
    return out;
  }

  /** 轮询 async_task 到完成/失败/超时；接口口径多试，查不到不阻塞
   * 后续列目录/取链（调用方有重试兜底）。只记状态不记 id 值。 */
  private static async waitAsyncTask(asyncTaskId: string,
    shareToken: string): Promise<boolean> {
    if (asyncTaskId.length === 0) {
      return true;
    }
    const tries: AsyncTry[] = [
      new AsyncTry('/adrive/v2/async_task/get',
        { 'async_task_ids': [asyncTaskId] as Object }),
      new AsyncTry('/v2/async_task/get',
        { 'async_task_ids': [asyncTaskId] as Object }),
      new AsyncTry('/adrive/v2/async_task/query_status',
        { 'async_task_id': asyncTaskId }),
      new AsyncTry('/v2/async_task/query_status',
        { 'async_task_id': asyncTaskId })
    ];
    let nullRounds: number = 0;
    let unknownRounds: number = 0;
    for (let round: number = 0; round < 20; round++) {
      let sawData: boolean = false;
      let sawState: boolean = false;
      for (const entry of tries) {
        const data: Record<string, Object> | null =
          await AliShare.post(entry.path, entry.body, true, shareToken);
        if (data === null) {
          continue;
        }
        sawData = true;
        const state: string = AliShare.asyncStateOf(data);
        if (state === 'done') {
          logInfo(`[ali] async task done round=${round} via=${entry.path}`);
          return true;
        }
        if (state === 'failed') {
          logWarn(`[ali] async task failed round=${round} via=${entry.path}`);
          return false;
        }
        if (state === 'running') {
          sawState = true;
          break;
        }
      }
      if (!sawData || !sawState) {
        if (!sawData) {
          nullRounds++;
        } else {
          unknownRounds++;
        }
        if (nullRounds >= 3 || unknownRounds >= 3) {
          logWarn('[ali] async task status unknown, proceed anyway');
          return false;
        }
      }
      await sleepMs(750);
    }
    logWarn('[ali] async task poll timeout, proceed anyway');
    return false;
  }

  /** async_task 响应判读：done/failed/running/''（形态未知） */
  private static asyncStateOf(data: Record<string, Object>): string {
    const lists: Object[] = [];
    for (const key of ['items', 'results', 'tasks', 'async_tasks']) {
      const raw: Object | undefined = data[key];
      if (Array.isArray(raw)) {
        lists.push(raw as Object);
      }
    }
    const records: Record<string, Object>[] = [data];
    for (const raw of lists) {
      for (const item of raw as Object[]) {
        const rec: Record<string, Object> | null = asRecord(item);
        if (rec !== null) {
          records.push(rec);
        }
      }
    }
    for (const rec of records) {
      if (rec['success'] === true) {
        return 'done';
      }
      const stateText: string = typeof rec['state'] === 'string' ?
        rec['state'] as string : '';
      const statusText: string = typeof rec['status'] === 'string' ?
        rec['status'] as string : '';
      const state: string = `${stateText} ${statusText}`.toLowerCase();
      if (state.includes('fail') || state.includes('error') ||
        state.includes('cancel')) {
        return 'failed';
      }
      if (state.includes('success') || state.includes('succeed') ||
        state.includes('complete') || state.includes('finish') ||
        state.includes('done')) {
        return 'done';
      }
      const total: number = asNumber(rec['total_process']);
      const consumed: number = asNumber(rec['consumed_process']);
      if (total > 0 && consumed >= total) {
        return 'done';
      }
      if (state.trim().length > 0 || total > 0) {
        return 'running';
      }
    }
    return '';
  }

  /** 单文件转存（batch /file/copy，GitHub 口径）；异步时轮询到完成 */
  private static async copyOne(shareId: string, shareToken: string,
    fileId: string): Promise<CopyResult | null> {
    const driveId: string = await AliShare.ensureDriveId();
    if (driveId.length === 0) {
      return null;
    }
    const copyBody: Record<string, Object> = {};
    copyBody['file_id'] = fileId;
    copyBody['share_id'] = shareId;
    copyBody['auto_rename'] = true;
    copyBody['to_parent_file_id'] = 'root';
    copyBody['to_drive_id'] = driveId;
    const copyHeaders: Record<string, Object> = {};
    copyHeaders['Content-Type'] = 'application/json';
    const request: Record<string, Object> = {};
    request['body'] = copyBody;
    request['headers'] = copyHeaders;
    request['id'] = '0';
    request['method'] = 'POST';
    request['url'] = '/file/copy';
    const data: Record<string, Object> | null = await AliShare.post(
      '/adrive/v2/batch',
      { 'requests': [request] as Object, 'resource': 'file' },
      true, shareToken);
    const responsesRaw: Object | undefined =
      data !== null ? data['responses'] : undefined;
    if (!Array.isArray(responsesRaw) || responsesRaw.length === 0) {
      logWarn('[ali] copy no responses');
      return null;
    }
    const first: Record<string, Object> | null =
      asRecord((responsesRaw as Object[])[0]);
    const body: Record<string, Object> | null =
      first !== null ? asRecord(first['body']) : null;
    if (body === null) {
      logWarn('[ali] copy no body');
      return null;
    }
    const status: number = first !== null ? asNumber(first['status']) : 0;
    const asyncTaskId: string = asString(body['async_task_id']);
    logInfo(`[ali] copy status=${status} keys=${Object.keys(body).join(',')} ` +
      `async=${asyncTaskId.length > 0} code=${asString(body['code'])} ` +
      `dlLen=${asString(body['download_url']).length} urlLen=${asString(body['url']).length}`);
    if (asyncTaskId.length > 0) {
      await AliShare.waitAsyncTask(asyncTaskId, shareToken);
    }
    const savedId: string = asString(body['file_id']);
    // status 201 是转存成功（新建），body 直接带 download_url/url 直链，
    // 优先取用，不必再 ownDownloadUrl 二次取链（真机二次取链失败误判）。
    const directUrl: string = asString(body['download_url']).startsWith('https://') ?
      asString(body['download_url']) : asString(body['url']);
    if (savedId.length === 0 && !directUrl.startsWith('https://')) {
      return null;
    }
    if (status >= 400 && !directUrl.startsWith('https://')) {
      return null;
    }
    const out: CopyResult = new CopyResult();
    out.fileId = savedId;
    out.url = directUrl.startsWith('https://') ? directUrl : '';
    out.driveId = asString(body['drive_id']).length > 0 ?
      asString(body['drive_id']) :
      (asString(body['tdrive_id']).length > 0 ?
        asString(body['tdrive_id']) : driveId);
    return out;
  }

  /** 自己网盘文件详情（回退展开时查真实 type/name，不靠猜） */
  private static async ownFileInfo(driveId: string, fileId: string):
    Promise<Record<string, Object> | null> {
    const data: Record<string, Object> | null = await AliShare.post(
      '/v2/file/get', { 'drive_id': driveId, 'file_id': fileId }, true);
    if (data !== null) {
      logInfo(`[ali] own file info type=${asString(data['type'])} ` +
        `nameLen=${asString(data['name']).length}`);
    }
    return data;
  }

  /** 快传/分享整包转存到自己网盘（回退路），返回转存后的条目列表 */
  private static async saveToOwn(shareId: string):
    Promise<Record<string, Object>[]> {
    const shareToken: string = await AliShare.shareTokenFor('t', shareId);
    if (shareToken.length === 0) {
      return [];
    }
    const driveId: string = await AliShare.ensureDriveId();
    const data: Record<string, Object> | null = await AliShare.post(
      '/adrive/v1/share/saveFile',
      {
        'share_id': shareId, 'to_parent_file_id': 'root',
        'to_drive_id': driveId
      }, true, shareToken);
    const itemsRaw: Object | undefined = data !== null ? data['items'] : undefined;
    const out: Record<string, Object>[] = [];
    if (Array.isArray(itemsRaw)) {
      for (const raw of itemsRaw as Object[]) {
        const rec: Record<string, Object> | null = asRecord(raw);
        if (rec !== null) {
          out.push(rec);
        }
      }
    }
    logInfo(`[ali] saveFile items=${out.length}`);
    for (const item of out) {
      const asyncTaskId: string = asString(item['async_task_id']);
      logInfo(`[ali] saveFile item keys=${Object.keys(item).join(',')} ` +
        `status=${asString(item['status'])} async=${asyncTaskId.length > 0}`);
      if (asyncTaskId.length > 0) {
        await AliShare.waitAsyncTask(asyncTaskId, shareToken);
      }
    }
    return out;
  }

  /** 列自己网盘目录递归收集文件（转存后展开文件夹用） */
  private static async listOwn(driveId: string, parentId: string,
    prefix: string, result: PageMediaResult, depth: number,
    budget: number[]): Promise<void> {
    if (depth > 5 || budget[0] <= 0 || result.candidates.length >= 200) {
      return;
    }
    budget[0]--;
    const data: Record<string, Object> | null = await AliShare.post(
      '/adrive/v3/file/list',
      {
        'drive_id': driveId, 'parent_file_id': parentId, 'limit': 100,
        'order_by': 'name', 'order_direction': 'ASC'
      }, true);
    const itemsRaw: Object | undefined = data !== null ? data['items'] : undefined;
    if (!Array.isArray(itemsRaw)) {
      return;
    }
    for (const raw of itemsRaw as Object[]) {
      const f: Record<string, Object> | null = asRecord(raw);
      if (f === null || asString(f['name']).length === 0 ||
        asString(f['file_id']).length === 0) {
        continue;
      }
      if (asString(f['type']) === 'folder') {
        await AliShare.listOwn(driveId, asString(f['file_id']),
          `${prefix}${asString(f['name'])}/`, result, depth + 1, budget);
        continue;
      }
      AliShare.pushCandidate(result,
        `ali://own/${driveId}/${asString(f['file_id'])}`,
        asString(f['name']), asNumber(f['size']), prefix, false,
        asString(f['thumbnail']));
      if (result.candidates.length >= 200) {
        return;
      }
    }
  }

  /**
   * 文件夹候选展开：登录后先递归列分享目录，真实文件逐个成候选
   * （勾选下载时再逐文件 copy 转存取链）；列目录接口失败才整包
   * 转存回退（轮询 async_task + 详情查 type + 列自己目录重试）。
   * 非文件夹/失败返回 null（调用方走普通懒取）。
   */
  static async expandFolder(candidate: PageMediaCandidate):
    Promise<PageMediaCandidate[] | null> {
    const m: RegExpExecArray | null =
      /^ali:\/\/(t|s)\/([A-Za-z0-9_-]+)\/([A-Za-z0-9_-]+)$/.exec(candidate.url);
    if (m === null || candidate.format.length > 0 ||
      candidate.qualityKey === 'ali-file') {
      return null;
    }
    AliShare.lastLazyNeedLogin = false;
    AliShare.lastLazyError = '';
    if (!await AliShare.ensureAuth()) {
      AliShare.lastLazyNeedLogin = true;
      logLoginHint(loginHintText('ali'));
      return null;
    }
    const kind: string = m[1];
    const shareId: string = m[2];
    const folderId: string = m[3];
    const shareToken: string = await AliShare.shareTokenFor(kind, shareId);
    if (shareToken.length > 0) {
      const listed: ListShareResult =
        await AliShare.listShareRecursive(shareId, shareToken, folderId);
      if (listed.ok) {
        if (listed.files.length === 0) {
          logWarn('[ali] expand folder empty (list ok, no files)');
          return null;
        }
        const result: PageMediaResult = new PageMediaResult();
        for (const file of listed.files) {
          AliShare.pushCandidate(result,
            `ali://${kind}/${shareId}/${file.fileId}`,
            file.name, file.size, file.prefix, false);
          result.candidates[result.candidates.length - 1].qualityKey =
            'ali-file';
        }
        logInfo(`[ali] expand folder candidates=${result.candidates.length} ` +
          'via=list_by_share');
        return result.candidates;
      }
    } else {
      logWarn('[ali] expand no share token, try save fallback');
    }
    // 回退：整包转存 → async 轮询（saveToOwn 内）→ 详情查 type 展开
    const items: Record<string, Object>[] = await AliShare.saveToOwn(shareId);
    const result: PageMediaResult = new PageMediaResult();
    for (const item of items) {
      const driveId: string = asString(savedItemField(item, 'drive_id')).length > 0 ?
        asString(savedItemField(item, 'drive_id')) :
        (asString(savedItemField(item, 'tdrive_id')).length > 0 ?
          asString(savedItemField(item, 'tdrive_id')) : AliShare.driveId);
      const fileId: string = asString(savedItemField(item, 'file_id'));
      if (fileId.length === 0) {
        continue;
      }
      const info: Record<string, Object> | null =
        await AliShare.ownFileInfo(driveId, fileId);
      const isFolder: boolean = info !== null &&
        asString(info['type']) === 'folder';
      if (isFolder || info === null) {
        for (let attempt: number = 0; attempt < 3; attempt++) {
          await AliShare.listOwn(driveId, fileId, '', result, 0, [60]);
          if (result.candidates.length > 0) {
            break;
          }
          await sleepMs(1000);
        }
      } else {
        AliShare.pushCandidate(result, `ali://own/${driveId}/${fileId}`,
          asString(info['name']).length > 0 ?
            asString(info['name']) : candidate.fileName,
          asNumber(info['size']), '', false);
        result.candidates[result.candidates.length - 1].qualityKey =
          'ali-file';
      }
    }
    logInfo(`[ali] expand folder candidates=${result.candidates.length} ` +
      'via=saveFile-fallback');
    return result.candidates.length > 0 ? result.candidates : null;
  }

  /**
   * 上传阿里 token 到自有 Ready 服务器存云端（同 YouTube cookie 口径）：
   * 浏览器页点「上传Cookie」时调用；token 只发确切自有 https 主机+
   * 统一令牌通道，不进日志。返回给用户看的结果文案。
   */
  static async uploadTokenToCloud(): Promise<string> {
    const serverToken: string =
      SettingsStore.getInstance().wxsphServerToken.trim();
    if (serverToken.length === 0) {
      return '未配置解析令牌，不能上传';
    }
    if (!await AliShare.ensureAuth()) {
      return '没读到阿里登录态，先在浏览页登录 www.alipan.com 再上传';
    }
    await AliShare.ensureDriveId();
    try {
      const resp: RawHttpResponse = await HttpClient.fetchRaw(
        'https://38-225-101-59.sslip.io/ali-token-upload', 'POST',
        {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${serverToken}`
        },
        JSON.stringify({
          'access_token': AliShare.accessToken,
          'refresh_token': AliShare.refreshToken,
          'expire_time': AliShare.tokenExpireAt > 0 ?
            `${AliShare.tokenExpireAt}` : '',
          'default_drive_id': AliShare.driveId
        }), 0);
      if (resp.code === 200) {
        logInfo('[ali] token 已上传云端 ' +
          `refresh=${AliShare.refreshToken.length > 0}`);
        return '阿里登录态已存到自有服务器';
      }
      logWarn(`[ali] token upload failed HTTP ${resp.code}`);
      return `上传失败（${resp.code}）`;
    } catch (e) {
      logWarn(`[ali] token upload error: ${(e as Error).message}`);
      return '上传失败，网络不通';
    }
  }

  /** 云端取链（Ready 存量 token，expire_sec=600 直取+copy 二次取链）；
   * 成功填直链返回 true，失败/无令牌返回 false 落本地。 */
  /** preview 转码流判定：m3u8 清单或阿里视频预览域名，不是原画直链 */
  static isPreviewUrl(url: string): boolean {
    const path: string = url.split('?')[0].toLowerCase();
    return path.endsWith('.m3u8') || path.includes('video-preview');
  }

  private static async cloudDirectLink(candidate: PageMediaCandidate,
    kind: string, shareId: string, fileId: string,
    driveId: string, originalOnly: boolean = false): Promise<boolean> {
    const serverToken: string =
      SettingsStore.getInstance().wxsphServerToken.trim();
    if (serverToken.length === 0) {
      return false;
    }
    try {
      const resp: RawHttpResponse = await HttpClient.fetchRaw(
        'https://38-225-101-59.sslip.io/ali-direct', 'POST',
        {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${serverToken}`
        },
        JSON.stringify({
          'kind': kind, 'share_id': shareId, 'file_id': fileId,
          'drive_id': driveId,
          'share_pwd': AliShare.pwdByShare.get(shareId) ?? '',
          'original_only': originalOnly
        }), 0, '', 90000);
      const data: Record<string, Object> | null = bodyJson(resp);
      const url: string = data !== null ? asString(data['url']) : '';
      logInfo(`[ali] cloud direct HTTP ${resp.code} ` +
        `ok=${data !== null && data['ok'] === true} ` +
        `via=${data !== null ? asString(data['via']) : ''} ` +
        `err=${data !== null ? asString(data['error']) : ''}`);
      const via: string = data !== null ? asString(data['via']) : '';
      if (originalOnly && (via.includes('preview') ||
        AliShare.isPreviewUrl(url))) {
        logWarn(`[ali] cloud direct preview rejected via=${via}（刷新只收原画）`);
        return false;
      }
      return url.startsWith('https://') &&
        AliShare.fillDirect(candidate, url);
    } catch (e) {
      logWarn(`[ali] cloud direct error: ${(e as Error).message}`);
      return false;
    }
  }

  /** 勾选后懒取直链：先云端（Ready 存量 token），失败落本地登录态 */
  static async fetchDirectLink(candidate: PageMediaCandidate,
    originalOnly: boolean = false): Promise<boolean> {
    const own: RegExpExecArray | null =
      /^ali:\/\/own\/([A-Za-z0-9_-]+)\/([A-Za-z0-9_-]+)$/.exec(candidate.url);
    const m: RegExpExecArray | null =
      /^ali:\/\/(t|s)\/([A-Za-z0-9_-]+)\/([A-Za-z0-9_-]+)$/.exec(candidate.url);
    if (own === null && m === null) {
      return candidate.url.startsWith('https://');
    }
    AliShare.lastLazyNeedLogin = false;
    AliShare.lastLazyError = '';
    // 云端优先：Ready 存量 token 取链，本地读不到登录态也能下
    const cloudOk: boolean = own !== null ?
      await AliShare.cloudDirectLink(candidate, 'own', '', own[2], own[1],
        originalOnly) :
      await AliShare.cloudDirectLink(candidate, m !== null ? m[1] : '',
        m !== null ? m[2] : '', m !== null ? m[3] : '', '', originalOnly);
    if (cloudOk) {
      return true;
    }
    if (!await AliShare.ensureAuth()) {
      AliShare.lastLazyNeedLogin = true;
      logLoginHint(loginHintText('ali'));
      return false;
    }
    try {
      if (own !== null) {
        return AliShare.fillDirect(candidate,
          await AliShare.ownDownloadUrl(own[1], own[2]));
      }
      const kind: string = m !== null ? m[1] : '';
      const shareId: string = m !== null ? m[2] : '';
      const fileId: string = m !== null ? m[3] : '';
      if (kind === 's') {
        const pwd: string = AliShare.pwdByShare.get(shareId) ?? '';
        const tk: Record<string, Object> | null = await AliShare.post(
          '/v2/share_link/get_share_token',
          { 'share_id': shareId, 'share_pwd': pwd });
        const shareToken: string = tk !== null ? asString(tk['share_token']) : '';
        if (shareToken.length > 0) {
          // 分享直取 expire_sec 须 600（GitHub 成熟口径），
          // 14400 是自己网盘口径、真机回 410
          const data: Record<string, Object> | null = await AliShare.post(
            '/v2/file/get_share_link_download_url',
            { 'share_id': shareId, 'file_id': fileId, 'expire_sec': 600 },
            true, shareToken);
          const url: string = data !== null ?
            (asString(data['url']).length > 0 ? asString(data['url']) :
              asString(data['download_url'])) : '';
          if (AliShare.fillDirect(candidate, url)) {
            return true;
          }
        }
        logWarn('[ali] share download url failed, try save fallback');
      }
      // 快传（及普通分享直取失败）：逐文件 copy 转存再取直链
      const shareToken: string = await AliShare.shareTokenFor(kind, shareId);
      if (shareToken.length > 0) {
        const copied: CopyResult | null =
          await AliShare.copyOne(shareId, shareToken, fileId);
        // 成熟口径：copy 后拿新 file_id 二次取链优先，
        // copy 的 download_url 只作二次失败兜底
        if (copied !== null && copied.fileId.length > 0 &&
          AliShare.fillDirect(candidate,
            await AliShare.ownDownloadUrl(copied.driveId, copied.fileId))) {
          return true;
        }
        if (copied !== null && copied.url.length > 0 &&
          AliShare.fillDirect(candidate, copied.url)) {
          return true;
        }
        logWarn('[ali] copyOne failed' +
          (kind === 't' ? ', try saveFile fallback' : ''));
      }
      if (kind !== 't') {
        // 普通分享不走 saveFile（快传口径必然 ShareNotFound，白等一轮）
        AliShare.lastLazyError = '阿里云盘取直链失败，请确认已登录后重试';
        logWarn(`[ali] lazy no link name=${candidate.fileName}`);
        return false;
      }
      const items: Record<string, Object>[] = await AliShare.saveToOwn(shareId);
      for (const item of items) {
        const driveId: string = asString(savedItemField(item, 'drive_id')).length > 0 ?
          asString(savedItemField(item, 'drive_id')) :
          (asString(savedItemField(item, 'tdrive_id')).length > 0 ?
            asString(savedItemField(item, 'tdrive_id')) : AliShare.driveId);
        const savedId: string = asString(savedItemField(item, 'file_id'));
        if (savedId.length === 0) {
          continue;
        }
        const info: Record<string, Object> | null =
          await AliShare.ownFileInfo(driveId, savedId);
        if (info !== null && asString(info['type']) === 'folder') {
          const result: PageMediaResult = new PageMediaResult();
          for (let attempt: number = 0; attempt < 3; attempt++) {
            await AliShare.listOwn(driveId, savedId, '', result, 0, [60]);
            if (result.candidates.length > 0) {
              break;
            }
            await sleepMs(1000);
          }
          if (result.candidates.length === 1) {
            const only: PageMediaCandidate = result.candidates[0];
            candidate.fileName = only.fileName;
            candidate.format = only.format;
            candidate.estimatedBytes = only.estimatedBytes;
            candidate.sizeExact = only.sizeExact;
            return await AliShare.fetchDirectLink(only, originalOnly) &&
              AliShare.fillDirect(candidate, only.url);
          }
          AliShare.lastLazyError =
            `文件夹里有 ${result.candidates.length} 个文件，已转存到你的阿里云盘，重新解析可逐个下载`;
          logWarn(`[ali] folder multi files=${result.candidates.length}`);
          return false;
        }
        const size: number = info !== null ? asNumber(info['size']) :
          asNumber(savedItemField(item, 'size'));
        if (size > 0) {
          candidate.estimatedBytes = size;
          candidate.sizeExact = true;
        }
        const itemUrl: string =
          asString(savedItemField(item, 'download_url')).startsWith('https://') ?
            asString(savedItemField(item, 'download_url')) :
            asString(savedItemField(item, 'url'));
        if (itemUrl.startsWith('https://') &&
          AliShare.fillDirect(candidate, itemUrl)) {
          return true;
        }
        if (AliShare.fillDirect(candidate,
          await AliShare.ownDownloadUrl(driveId, savedId))) {
          return true;
        }
      }
      AliShare.lastLazyError = '阿里云盘取直链失败，请确认已登录后重试';
      logWarn(`[ali] lazy no link name=${candidate.fileName}`);
      return false;
    } catch (e) {
      logWarn(`[ali] lazy failed: ${(e as Error).message}`);
      return false;
    }
  }
}
