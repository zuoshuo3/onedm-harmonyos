/**
 * 遗留登录会话一次性清理（r494 新增）。
 *
 * 背景：r492/r493 曾有 YouTube 账号（实验）功能，用户在应用内登录过
 * 小号，会话 cookie 存在 ArkWeb 的全局 cookie 存储里。r494 按用户决定
 * 整支删掉该功能，但光删代码清不掉设备上已存的 cookie——本服务在
 * 启动时把 youtube.com / google.com 两域的 cookie 逐个置过期删除，
 * 跑过一次后在 preferences 里置标记，之后每次启动直接跳过。
 *
 * 逐个过期的口径迁移自已删除的会话服务登出实现：SDK 没有按域删
 * cookie 的接口，全清（clearAllCookies）会连带内置浏览器其他站点的
 * 登录态，不用；只能 fetchAllCookies 枚举后，对每个 cookie 用
 * configCookieSync 写同名同域同路径、过期时间为 1970 的值覆盖。
 */
import webview from '@ohos.web.webview';
import preferences from '@ohos.data.preferences';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME: string = 'onedm_lite_legacy_cleanup';
const KEY_DONE: string = 'google_session_purged_r494';

export class LegacyCookieCleanup {
  /** 域名是否属于要清理的两域（含子域；fetchAllCookies 给的 domain 可能带前导点） */
  private static isTargetDomain(domain: string): boolean {
    const d: string = domain.toLowerCase();
    return d.indexOf('youtube.com') >= 0 || d.indexOf('google.com') >= 0;
  }

  /**
   * 启动时调用一次：标记已置则立即返回；否则枚举两域 cookie 逐个置
   * 过期，完成后置标记落盘。枚举失败不置标记（下次启动重试）；单个
   * cookie 写失败只记日志、不中断其余条目。整体异常由内部吞掉，
   * 不影响启动流程。
   */
  static async runOnce(context: Context): Promise<void> {
    try {
      const prefs: preferences.Preferences = await preferences.getPreferences(context, PREFS_NAME);
      const done: boolean = (await prefs.get(KEY_DONE, false)) as boolean;
      if (done) {
        return;
      }
      let all: webview.WebHttpCookie[] = [];
      try {
        all = await webview.WebCookieManager.fetchAllCookies(false);
      } catch (e) {
        logWarn(`LegacyCookieCleanup 枚举 cookie 失败（下次启动重试）: ${(e as Error).message}`);
        return;
      }
      let found: number = 0;
      let tried: number = 0;
      for (const c of all) {
        if (!c || !LegacyCookieCleanup.isTargetDomain(c.domain)) {
          continue;
        }
        found++;
        const domain: string = c.domain.startsWith('.') ? c.domain.substring(1) : c.domain;
        if (domain.length === 0) {
          continue;
        }
        const path: string = c.path && c.path.length > 0 ? c.path : '/';
        const url: string = `https://${domain}/`;
        // 两种形态都写：带 Domain 属性的（域 cookie）与不带的（主机 cookie），
        // 哪种与原始存储形态对上哪种生效，另一条只是写一个立即过期的空值，无副作用。
        const withDomain: string =
          `${c.name}=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=${path}; Domain=${c.domain.startsWith('.') ? c.domain : '.' + domain}`;
        const hostOnly: string =
          `${c.name}=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=${path}`;
        try {
          webview.WebCookieManager.configCookieSync(url, withDomain, false, true);
          tried++;
        } catch (e) {
          logWarn(`LegacyCookieCleanup expire(domain) ${c.name} 失败: ${(e as Error).message}`);
        }
        try {
          webview.WebCookieManager.configCookieSync(url, hostOnly, false, true);
          tried++;
        } catch (e) {
          logWarn(`LegacyCookieCleanup expire(host) ${c.name} 失败: ${(e as Error).message}`);
        }
      }
      await prefs.put(KEY_DONE, true);
      await prefs.flush();
      logInfo(`LegacyCookieCleanup 一次性清理完成 cookies=${found} tried=${tried}`);
    } catch (e) {
      logWarn(`LegacyCookieCleanup 执行失败: ${(e as Error).message}`);
    }
  }
}
