/**
 * X / Twitter 视频解析（原创实现）
 * 推文页本身是网页、不是视频文件，且 X 的视频数据不在服务端 HTML 里（JS 渲染后才走接口拉），
 * 直接拉网页解析拿不到直链；网页版没登录时敏感推文还会被“仅在 X 应用中可见”挡住，浏览器里视频根本不加载。
 * 主通道仍是公开的 fxtwitter 解析接口（api.fxtwitter.com），它直接返回推文的媒体（含 video.twimg.com
 * 的 MP4 直链），敏感内容推文也能拿到（已实测 @yanzhendadas 的推文；用户手机网络实测可通）。
 * r508：fxtwitter 失败/无媒体时不再静默回退——依次兜底 ShareParser 的新链路（syndication →
 * GraphQL 会话路线）取 ★ 档；每一级的成败都落日志（TwitterResolver src=<级> hit|miss reason=<定性>），
 * 全失败才返回 null，由调用方走原回退（浏览器打开）。
 */
import { HttpClient } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';
import { ShareParser, ShareCandidate, ShareParseResult, TwGqlOutcome, TwHttpOutcome } from './ShareParser';

export interface TwitterVideo {
  url: string;
  width: number;
  height: number;
  bitrate: number;
}

/** 一级取数的结果：video 非空即命中；失败时 reason 是定性键（network / bad-data / no-media） */
class TwLevelOutcome {
  video: TwitterVideo | null = null;
  reason: string = '';
}

export class TwitterResolver {
  /** 从推文页链接解析出最佳 MP4 直链：fxtwitter 主通道 → syndication → GraphQL 会话兜底；全失败返回 null。 */
  static async resolveVideo(pageUrl: string): Promise<TwitterVideo | null> {
    const path: string | null = TwitterResolver.tweetPath(pageUrl);
    if (!path) {
      return null;
    }
    const fx: TwLevelOutcome = await TwitterResolver.resolveViaFxtwitter(path);
    if (fx.video !== null) {
      logInfo('TwitterResolver src=fxtwitter hit');
      return fx.video;
    }
    logWarn(`TwitterResolver src=fxtwitter miss reason=${fx.reason}`);
    const outcome: TwHttpOutcome = await ShareParser.twitterSyndication(pageUrl);
    if (outcome.result !== null) {
      const best: TwitterVideo | null = TwitterResolver.bestVideo(outcome.result);
      if (best !== null) {
        logInfo('TwitterResolver src=syndication hit');
        return best;
      }
      logWarn('TwitterResolver src=syndication miss reason=no-video');
      return null;
    }
    // 与解析弹窗同一条链路：只有墓碑/不存在才值得再试 GraphQL 会话路线
    if (outcome.miss === 'tombstone' || outcome.miss === 'not-found') {
      const gql: TwGqlOutcome = await ShareParser.twitterGraphql(pageUrl);
      if (gql.result !== null) {
        const best: TwitterVideo | null = TwitterResolver.bestVideo(gql.result);
        if (best !== null) {
          logInfo('TwitterResolver src=gql hit');
          return best;
        }
        logWarn('TwitterResolver src=gql miss reason=no-video');
        return null;
      }
      logWarn(`TwitterResolver src=gql miss reason=${gql.miss.length > 0 ? gql.miss : 'unknown'}`);
      return null;
    }
    logWarn(`TwitterResolver src=syndication miss reason=${outcome.miss.length > 0 ? outcome.miss : 'unknown'}`);
    return null;
  }

  /** 主通道：fxtwitter 接口取 formats 里 container=mp4 且 bitrate 最高者（原口径不变，只加 reason 记账）。 */
  private static async resolveViaFxtwitter(path: string): Promise<TwLevelOutcome> {
    const out: TwLevelOutcome = new TwLevelOutcome();
    const apiUrl: string = `https://api.fxtwitter.com${path}`;
    let text: string;
    try {
      text = await HttpClient.fetchText(apiUrl, { 'Accept': 'application/json' });
    } catch (e) {
      out.reason = 'network';
      return out;
    }
    try {
      const data = JSON.parse(text) as Record<string, Object>;
      const tweet = data['tweet'] as Record<string, Object>;
      if (!tweet) {
        out.reason = 'no-media';
        return out;
      }
      const media = tweet['media'] as Record<string, Object>;
      if (!media) {
        out.reason = 'no-media';
        return out;
      }
      const all = media['all'] as Array<Record<string, Object>>;
      if (!all || all.length === 0) {
        out.reason = 'no-media';
        return out;
      }
      let best: TwitterVideo | null = null;
      for (const item of all) {
        if ((item['type'] as string) !== 'video') {
          continue;
        }
        const formats = item['formats'] as Array<Record<string, Object>>;
        if (!formats) {
          continue;
        }
        for (const f of formats) {
          if ((f['container'] as string) !== 'mp4') {
            continue;
          }
          const u = f['url'] as string;
          if (!u) {
            continue;
          }
          const bitrate: number = (f['bitrate'] as number) ?? 0;
          if (!best || bitrate > best.bitrate) {
            best = {
              url: u,
              width: (item['width'] as number) ?? 0,
              height: (item['height'] as number) ?? 0,
              bitrate: bitrate
            };
          }
        }
      }
      if (best === null) {
        out.reason = 'no-media';
        return out;
      }
      out.video = best;
      return out;
    } catch (e) {
      out.reason = 'bad-data';
      return out;
    }
  }

  /** 从新链路组装好的候选里挑最佳视频：★ 档优先（组装时已按码率降序、★ 落最高档），没有 ★ 取第一个视频候选。 */
  private static bestVideo(result: ShareParseResult): TwitterVideo | null {
    let first: ShareCandidate | null = null;
    for (const c of result.candidates) {
      if (c.kind !== 'video') {
        continue;
      }
      if (first === null) {
        first = c;
      }
      if (c.label.indexOf('★') >= 0) {
        return { url: c.url, width: 0, height: 0, bitrate: 0 };
      }
    }
    if (first !== null) {
      return { url: first.url, width: 0, height: 0, bitrate: 0 };
    }
    return null;
  }

  /** 推文页链接 -> /<用户名>/status/<id>（fxtwitter 接口路径）；不是推文页链接返回 null。 */
  static tweetPath(pageUrl: string): string | null {
    const m: RegExpMatchArray | null =
      pageUrl.trim().match(/^(?:https?:\/\/)?(?:www\.|mobile\.)?(?:x\.com|twitter\.com)(\/[^\/\s]+\/status\/\d+)/i);
    return m ? m[1] : null;
  }

  /** 从推文页链接取“用户名_推文ID”作为默认文件名（不含扩展名）。 */
  static fileBaseName(pageUrl: string): string {
    const m: RegExpMatchArray | null =
      pageUrl.trim().match(/^(?:https?:\/\/)?(?:www\.|mobile\.)?(?:x\.com|twitter\.com)\/([^\/\s]+)\/status\/(\d+)/i);
    if (!m) {
      return 'x_video';
    }
    return `${m[1]}_${m[2]}`;
  }
}
