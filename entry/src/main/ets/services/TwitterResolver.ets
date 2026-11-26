/**
 * X / Twitter 视频解析（原创实现）
 * 推文页本身是网页、不是视频文件，且 X 的视频数据不在服务端 HTML 里（JS 渲染后才走接口拉），
 * 直接拉网页解析拿不到直链；网页版没登录时敏感推文还会被“仅在 X 应用中可见”挡住，浏览器里视频根本不加载。
 * 改调公开的 fxtwitter 解析接口（api.fxtwitter.com），它直接返回推文的媒体（含 video.twimg.com 的 MP4 直链），
 * 敏感内容推文也能拿到（已实测 @yanzhendadas 的推文）。失败时返回 null，由调用方回退（浏览器打开）。
 */
import { HttpClient } from '../utils/HttpClient';
import { logWarn } from '../utils/Logger';

export interface TwitterVideo {
  url: string;
  width: number;
  height: number;
  bitrate: number;
}

export class TwitterResolver {
  /** 从推文页链接解析出最佳 MP4 直链（formats 里 container=mp4 且 bitrate 最高者）；没有视频或解析失败返回 null。 */
  static async resolveVideo(pageUrl: string): Promise<TwitterVideo | null> {
    const path: string | null = TwitterResolver.tweetPath(pageUrl);
    if (!path) {
      return null;
    }
    const apiUrl: string = `https://api.fxtwitter.com${path}`;
    let text: string;
    try {
      text = await HttpClient.fetchText(apiUrl, { 'Accept': 'application/json' });
    } catch (e) {
      logWarn(`fxtwitter 解析失败: ${(e as Error).message}`);
      return null;
    }
    try {
      const data = JSON.parse(text) as Record<string, Object>;
      const tweet = data['tweet'] as Record<string, Object>;
      if (!tweet) {
        return null;
      }
      const media = tweet['media'] as Record<string, Object>;
      if (!media) {
        return null;
      }
      const all = media['all'] as Array<Record<string, Object>>;
      if (!all || all.length === 0) {
        return null;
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
      return best;
    } catch (e) {
      logWarn(`fxtwitter 响应解析失败: ${(e as Error).message}`);
      return null;
    }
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
