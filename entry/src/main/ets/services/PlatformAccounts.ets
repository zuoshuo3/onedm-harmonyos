/**
 * 平台账号登录态（设置「平台账号」页的数据层）。
 * 登录态只存 ArkWeb 全局 cookie 存储（WebCookieManager，普通 profile），
 * 与浏览器页、本地解析、嗅探共用同一份：这里登录保存后，B站本地解析
 * 读 SESSDATA、YouTube 读 LOGIN_INFO/SAPISID、X 读 auth_token、元宝读
 * hy_token、网盘三家读各自登录 cookie，口径与既有代码一致，不另造存储。
 * cookie 值不进日志/备份/云端；日志只记平台与状态。
 * 检查有效只做 cookie 存在性 + 各站轻量接口判读，不刷敏感接口。
 */
import webview from '@ohos.web.webview';
import { HttpClient } from '../utils/HttpClient';
import { logInfo } from '../utils/Logger';
import { AliShare } from './AliShare';
import { SettingsStore } from './SettingsStore';

export interface PlatformAccount {
  id: string;
  name: string;
  group: string;
  letter: string;
  color: string;
  loginUrl: string;
  cookieUrl: string;
  /** 登录 cookie 键（任一命中即视为已保存登录信息） */
  cookieKeys: string[];
  /** 保存后哪里用（一句话，页面副标题） */
  useHint: string;
  /** 登录页在 WebView 可能被拦的提示（空=无已知拦截） */
  embedNote: string;
  /** 退出清理要清的域名（含子域） */
  domains: string[];
  /** 登录页须桌面 UA 才出表单（网盘移动端跳宣传页等） */
  desktopUa?: boolean;
}

export const PLATFORM_GROUPS: string[] = ['国内平台', '国际视频', '社交图片', '音频音乐', '创作付费', '网盘', '其他站点'];

export const PLATFORM_ACCOUNTS: PlatformAccount[] = [
  // ---- 国内平台 ----
  {
    id: 'bilibili', name: '哔哩哔哩', group: '国内平台', letter: 'B', color: '#FB7299',
    loginUrl: 'https://passport.bilibili.com/login', cookieUrl: 'https://www.bilibili.com/',
    cookieKeys: ['SESSDATA'], useHint: '本地解析清晰度、投稿与收藏', embedNote: '',
    domains: ['bilibili.com']
  },
  {
    id: 'douyin', name: '抖音', group: '国内平台', letter: '抖', color: '#161823',
    loginUrl: 'https://www.douyin.com/', cookieUrl: 'https://www.douyin.com/',
    cookieKeys: ['sessionid', 'sessionid_ss', 'sid_tt'], useHint: '本地解析与嗅探带登录态', embedNote: '登录入口在页面右上角', desktopUa: true,
    domains: ['douyin.com']
  },
  {
    id: 'xhs', name: '小红书', group: '国内平台', letter: '红', color: '#FF2442',
    loginUrl: 'https://www.xiaohongshu.com/', cookieUrl: 'https://www.xiaohongshu.com/',
    cookieKeys: ['web_session', 'a1'], useHint: '本地解析与嗅探带登录态', embedNote: '', desktopUa: true,
    domains: ['xiaohongshu.com', 'rednote.com']
  },
  {
    id: 'yuanbao', name: '腾讯元宝', group: '国内平台', letter: '元', color: '#0052D9',
    loginUrl: 'https://yuanbao.tencent.com/login', cookieUrl: 'https://yuanbao.tencent.com/',
    cookieKeys: ['hy_token', 'hy_user'], useHint: '视频号本地解析（登录后发一条消息才下发）', embedNote: '登录后需发一条消息',
    domains: ['yuanbao.tencent.com']
  },
  {
    id: 'weibo', name: '微博', group: '国内平台', letter: '微', color: '#E6162D',
    loginUrl: 'https://passport.weibo.com/sso/signin?entry=miniblog&source=miniblog',
    cookieUrl: 'https://weibo.com/', cookieKeys: ['SUB', 'SUBP'],
    useHint: '嗅探与通用解析带登录态', embedNote: '', domains: ['weibo.com', 'weibo.cn']
  },
  {
    id: 'kuaishou', name: '快手', group: '国内平台', letter: '快', color: '#FF4906',
    loginUrl: 'https://passport.kuaishou.com/pc/account/login/', cookieUrl: 'https://www.kuaishou.com/',
    cookieKeys: ['passToken', 'userId'], useHint: '嗅探与通用解析带登录态', embedNote: '', desktopUa: true,
    domains: ['kuaishou.com']
  },
  {
    id: 'acfun', name: 'AcFun', group: '国内平台', letter: 'A', color: '#FD4C5D',
    loginUrl: 'https://www.acfun.cn/login/', cookieUrl: 'https://www.acfun.cn/',
    cookieKeys: ['acPasstoken', 'auth_key'], useHint: '嗅探与通用解析带登录态', embedNote: '',
    domains: ['acfun.cn']
  },
  // ---- 国际视频 ----
  {
    id: 'youtube', name: 'YouTube', group: '国际视频', letter: 'Y', color: '#FF0000',
    loginUrl: 'https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26next%3D%252F', cookieUrl: 'https://www.youtube.com/',
    cookieKeys: ['LOGIN_INFO', 'SAPISID'], useHint: '本地解析、年龄限制与上传 Cookie',
    embedNote: 'Google 可能拒绝在应用内登录，被拦时去浏览器页登录', domains: ['youtube.com']
  },
  {
    id: 'tiktok', name: 'TikTok', group: '国际视频', letter: 'T', color: '#161823',
    loginUrl: 'https://www.tiktok.com/login', cookieUrl: 'https://www.tiktok.com/',
    cookieKeys: ['sessionid', 'sessionid_ss'], useHint: '嗅探与通用解析带登录态', embedNote: '',
    domains: ['tiktok.com']
  },
  {
    id: 'twitch', name: 'Twitch', group: '国际视频', letter: 'Tw', color: '#9146FF',
    loginUrl: 'https://www.twitch.tv/login', cookieUrl: 'https://www.twitch.tv/',
    cookieKeys: ['auth-token', 'login'], useHint: '订阅限定直播与回放嗅探', embedNote: '',
    domains: ['twitch.tv']
  },
  {
    id: 'niconico', name: 'niconico', group: '国际视频', letter: 'n', color: '#252525',
    loginUrl: 'https://account.nicovideo.jp/login', cookieUrl: 'https://www.nicovideo.jp/',
    cookieKeys: ['user_session'], useHint: '会员视频嗅探与通用解析', embedNote: '',
    domains: ['nicovideo.jp']
  },
  {
    id: 'vimeo', name: 'Vimeo', group: '国际视频', letter: 'V', color: '#17B3E8',
    loginUrl: 'https://vimeo.com/log_in', cookieUrl: 'https://vimeo.com/',
    cookieKeys: ['vimeo', 'player'], useHint: '私有视频嗅探（DRM 视频仍下不了）', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['vimeo.com']
  },
  {
    id: 'dailymotion', name: 'Dailymotion', group: '国际视频', letter: 'D', color: '#0A0A0A',
    loginUrl: 'https://www.dailymotion.com/login', cookieUrl: 'https://www.dailymotion.com/',
    cookieKeys: ['dmVK', 'access_token'], useHint: '通用解析带登录态', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['dailymotion.com']
  },
  {
    id: 'rumble', name: 'Rumble', group: '国际视频', letter: 'R', color: '#85C742',
    loginUrl: 'https://rumble.com/login.php', cookieUrl: 'https://rumble.com/',
    cookieKeys: ['a_s', 'u_s'], useHint: '通用解析带登录态', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码', domains: ['rumble.com']
  },
  {
    id: 'odysee', name: 'Odysee', group: '国际视频', letter: 'O', color: '#E91E63',
    loginUrl: 'https://odysee.com/$/signin', cookieUrl: 'https://odysee.com/',
    cookieKeys: ['auth_token'], useHint: '通用解析带登录态', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码', domains: ['odysee.com']
  },
  {
    id: 'kick', name: 'Kick', group: '国际视频', letter: 'K', color: '#53FC18',
    loginUrl: 'https://kick.com/login', cookieUrl: 'https://kick.com/',
    cookieKeys: ['kick_session', 'session_token'], useHint: '直播与回放嗅探', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['kick.com']
  },
  {
    id: 'crunchyroll', name: 'Crunchyroll', group: '国际视频', letter: 'C', color: '#F47521',
    loginUrl: 'https://www.crunchyroll.com/login', cookieUrl: 'https://www.crunchyroll.com/',
    cookieKeys: ['etp_rt', 'session_id'], useHint: '会员内容嗅探（DRM 仍下不了）', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['crunchyroll.com']
  },
  {
    id: 'streamable', name: 'Streamable', group: '国际视频', letter: 'S', color: '#0F90FA',
    loginUrl: 'https://streamable.com/login', cookieUrl: 'https://streamable.com/',
    cookieKeys: ['session'], useHint: '通用解析带登录态', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码', domains: ['streamable.com']
  },
  // ---- 社交图片 ----
  {
    id: 'x', name: 'X', group: '社交图片', letter: 'X', color: '#000000',
    loginUrl: 'https://x.com/i/flow/login', cookieUrl: 'https://x.com/',
    cookieKeys: ['auth_token'], useHint: '敏感内容本地解析', embedNote: '', domains: ['x.com', 'twitter.com']
  },
  {
    id: 'instagram', name: 'Instagram', group: '社交图片', letter: 'I', color: '#E1306C',
    loginUrl: 'https://www.instagram.com/accounts/login/', cookieUrl: 'https://www.instagram.com/',
    cookieKeys: ['sessionid'], useHint: '图集与视频解析（匿名基本不给内容）', embedNote: '',
    domains: ['instagram.com']
  },
  {
    id: 'facebook', name: 'Facebook', group: '社交图片', letter: 'f', color: '#1877F2',
    loginUrl: 'https://www.facebook.com/login', cookieUrl: 'https://www.facebook.com/',
    cookieKeys: ['c_user', 'xs'], useHint: '嗅探与通用解析带登录态',
    embedNote: 'Facebook 可能拒绝在应用内登录，被拦时去浏览器页登录', domains: ['facebook.com']
  },
  {
    id: 'reddit', name: 'Reddit', group: '社交图片', letter: 'R', color: '#FF4500',
    loginUrl: 'https://www.reddit.com/login/', cookieUrl: 'https://www.reddit.com/',
    cookieKeys: ['reddit_session', 'token_v2'], useHint: '成人/限定帖嗅探与通用解析', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['reddit.com']
  },
  {
    id: 'pixiv', name: 'Pixiv', group: '社交图片', letter: 'P', color: '#0096FA',
    loginUrl: 'https://accounts.pixiv.net/login', cookieUrl: 'https://www.pixiv.net/',
    cookieKeys: ['PHPSESSID'], useHint: 'R-18 与限定图集嗅探', embedNote: '', domains: ['pixiv.net']
  },
  {
    id: 'pinterest', name: 'Pinterest', group: '社交图片', letter: 'Pin', color: '#E60023',
    loginUrl: 'https://www.pinterest.com/login/', cookieUrl: 'https://www.pinterest.com/',
    cookieKeys: ['_pinterest_sess', '_auth'], useHint: '图片原图嗅探', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['pinterest.com']
  },
  {
    id: 'tumblr', name: 'Tumblr', group: '社交图片', letter: 't', color: '#36465D',
    loginUrl: 'https://www.tumblr.com/login', cookieUrl: 'https://www.tumblr.com/',
    cookieKeys: ['sid', 'pfe'], useHint: '嗅探与通用解析带登录态', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码', domains: ['tumblr.com']
  },
  {
    id: 'vk', name: 'VK', group: '社交图片', letter: 'VK', color: '#0077FF',
    loginUrl: 'https://vk.com/login', cookieUrl: 'https://vk.com/',
    cookieKeys: ['remixsid', 'remixstid'], useHint: 'VK 视频嗅探与通用解析', embedNote: '',
    domains: ['vk.com', 'vkvideo.ru']
  },
  {
    id: 'imgur', name: 'Imgur', group: '社交图片', letter: 'Im', color: '#1BB76E',
    loginUrl: 'https://imgur.com/signin', cookieUrl: 'https://imgur.com/',
    cookieKeys: ['IMGURSESSION', 'accesstoken'], useHint: '图集嗅探带登录态', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['imgur.com']
  },
  {
    id: 'telegram', name: 'Telegram', group: '社交图片', letter: 'TG', color: '#229ED9',
    loginUrl: 'https://web.telegram.org/k/', cookieUrl: 'https://web.telegram.org/',
    cookieKeys: ['stel_ssid', 'stel_token'], useHint: '网页版会话（公开帖视频仍走转发机器人）',
    embedNote: '登录态主要存本地存储，状态仅供参考', domains: ['telegram.org']
  },
  {
    id: 'discord', name: 'Discord', group: '社交图片', letter: 'Di', color: '#5865F2',
    loginUrl: 'https://discord.com/login', cookieUrl: 'https://discord.com/',
    cookieKeys: ['__dcfduid', '__sdcfduid'], useHint: '附件链接嗅探带登录态',
    embedNote: '登录态主要存本地存储，状态仅供参考', domains: ['discord.com']
  },
  // ---- 音频音乐 ----
  {
    id: 'soundcloud', name: 'SoundCloud', group: '音频音乐', letter: 'SC', color: '#FF5500',
    loginUrl: 'https://soundcloud.com/signin', cookieUrl: 'https://soundcloud.com/',
    cookieKeys: ['oauth_token', 'sc_anonymous_id'], useHint: 'Go+ 与限定音频通用解析', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码',
    domains: ['soundcloud.com']
  },
  {
    id: 'bandcamp', name: 'Bandcamp', group: '音频音乐', letter: 'BC', color: '#1DA0C3',
    loginUrl: 'https://bandcamp.com/login', cookieUrl: 'https://bandcamp.com/',
    cookieKeys: ['js_logged_in', 'identity'], useHint: '已购音乐通用解析', embedNote: '',
    domains: ['bandcamp.com']
  },
  {
    id: 'spotify', name: 'Spotify', group: '音频音乐', letter: 'Sp', color: '#1DB954',
    loginUrl: 'https://accounts.spotify.com/login', cookieUrl: 'https://open.spotify.com/',
    cookieKeys: ['sp_dc', 'sp_key'], useHint: '歌单信息解析（音频本体有 DRM 下不了）',
    embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码', domains: ['spotify.com']
  },
  // ---- 创作付费 ----
  {
    id: 'patreon', name: 'Patreon', group: '创作付费', letter: 'Pa', color: '#FF424D',
    loginUrl: 'https://www.patreon.com/login', cookieUrl: 'https://www.patreon.com/',
    cookieKeys: ['session_id'], useHint: '订阅限定帖嗅探', embedNote: '不要用 Google/Facebook 登录（应用内会白屏），用邮箱密码', domains: ['patreon.com']
  },
  {
    id: 'fantia', name: 'Fantia', group: '创作付费', letter: 'Fa', color: '#FF6B9D',
    loginUrl: 'https://fantia.jp/sessions/signin', cookieUrl: 'https://fantia.jp/',
    cookieKeys: ['_session_id'], useHint: '订阅限定图集嗅探', embedNote: '', domains: ['fantia.jp']
  },
  {
    id: 'cien', name: 'Ci-en', group: '创作付费', letter: 'Ci', color: '#00A0E9',
    loginUrl: 'https://ci-en.net/login', cookieUrl: 'https://ci-en.net/',
    cookieKeys: ['ci-en_session'], useHint: '订阅限定图集嗅探', embedNote: '', domains: ['ci-en.net']
  },
  {
    id: 'booth', name: 'BOOTH', group: '创作付费', letter: 'Bo', color: '#FC4D50',
    loginUrl: 'https://accounts.booth.pm/users/sign_in', cookieUrl: 'https://booth.pm/',
    cookieKeys: ['_plaza_session_nktzd7u7'], useHint: '已购商品下载嗅探', embedNote: '',
    domains: ['booth.pm']
  },
  {
    id: 'dlsite', name: 'DLsite', group: '创作付费', letter: 'DL', color: '#004098',
    loginUrl: 'https://www.dlsite.com/home/login', cookieUrl: 'https://www.dlsite.com/',
    cookieKeys: ['__DLsite_SID', 'loginchecked'], useHint: '已购作品下载嗅探', embedNote: '',
    domains: ['dlsite.com']
  },
  {
    id: 'fc2', name: 'FC2', group: '创作付费', letter: 'FC2', color: '#E60012',
    loginUrl: 'https://fc2.com/en/login.php', cookieUrl: 'https://video.fc2.com/',
    cookieKeys: ['fc2id', 'PHPSESSID'], useHint: '会员视频嗅探', embedNote: '', domains: ['fc2.com']
  },
  // ---- 网盘（已有登录态，入口统一到这里） ----
  {
    id: 'baidu', name: '百度网盘', group: '网盘', letter: '百', color: '#306EFF',
    loginUrl: 'https://passport.baidu.com/v2/?login&tpl=netdisk&u=https%3A%2F%2Fpan.baidu.com%2Fdisk%2Fmain', cookieUrl: 'https://pan.baidu.com/',
    cookieKeys: ['BDUSS', 'BDUSS_BFESS'], useHint: '分享取直链（本地登录态）', embedNote: '', desktopUa: true,
    domains: ['baidu.com']
  },
  {
    id: 'ali', name: '阿里云盘', group: '网盘', letter: '阿', color: '#FF6A00',
    loginUrl: 'https://www.aliyundrive.com/sign/in', cookieUrl: 'https://www.aliyundrive.com/',
    cookieKeys: ['token', 'refresh_token'], useHint: '分享转存取链（登录态在本地存储）',
    embedNote: '保存登录时自动同步云端', desktopUa: true, domains: ['aliyundrive.com', 'alipan.com']
  },
  {
    id: 'quark', name: '夸克网盘', group: '网盘', letter: '夸', color: '#6C5CE7',
    loginUrl: 'https://pan.quark.cn/', cookieUrl: 'https://pan.quark.cn/',
    cookieKeys: ['__puus', '__pus'], useHint: '分享解析带登录态', embedNote: '桌面版页面扫码或账号登录', desktopUa: true,
    domains: ['quark.cn']
  },
  // ---- 其他站点 ----
  {
    id: 'github', name: 'GitHub', group: '其他站点', letter: 'GH', color: '#24292F',
    loginUrl: 'https://github.com/login', cookieUrl: 'https://github.com/',
    cookieKeys: ['user_session', 'logged_in'], useHint: '私有仓库与 Release 嗅探', embedNote: '',
    domains: ['github.com']
  },
  {
    id: 'ehentai', name: 'E-Hentai', group: '其他站点', letter: 'EH', color: '#5C0D12',
    loginUrl: 'https://forums.e-hentai.org/index.php?act=Login&CODE=00',
    cookieUrl: 'https://e-hentai.org/', cookieKeys: ['ipb_member_id', 'ipb_pass_hash'],
    useHint: '画廊嗅探（ExHentai 需同一账号）', embedNote: '', domains: ['e-hentai.org', 'exhentai.org']
  },
  {
    id: 'missav', name: 'MissAV', group: '其他站点', letter: 'M', color: '#E91E63',
    loginUrl: 'https://missav.ws/login', cookieUrl: 'https://missav.ws/',
    cookieKeys: ['session', 'remember_token'], useHint: '嗅探带登录态', embedNote: '',
    domains: ['missav.ws', 'missav.com']
  }
];

export class PlatformAccounts {
  static byId(id: string): PlatformAccount | null {
    for (const p of PLATFORM_ACCOUNTS) {
      if (p.id === id) {
        return p;
      }
    }
    return null;
  }

  /** 阿里保存标记落盘（只记状态不记 token）；同步失败不挡保存 */
  static async markAliSaved(saved: boolean): Promise<void> {
    try {
      const s: SettingsStore = SettingsStore.getInstance();
      if (s.platformAliLoginSaved !== saved) {
        s.platformAliLoginSaved = saved;
        await s.save();
      }
    } catch (e) {
      logInfo(`[platform] ali mark save failed saved=${saved ? 1 : 0}`);
    }
  }

  /** localStorage 型平台保存标记落盘（只记状态） */
  static async markLocalSaved(id: string, saved: boolean): Promise<void> {
    try {
      const s: SettingsStore = SettingsStore.getInstance();
      let ids: string[] = s.platformLocalLoginSaved.split(',')
        .filter((x: string) => x.length > 0 && x !== id);
      if (saved) {
        ids.push(id);
      }
      const next: string = ids.join(',');
      if (s.platformLocalLoginSaved !== next) {
        s.platformLocalLoginSaved = next;
        await s.save();
      }
    } catch (e) {
      logInfo(`[platform] local mark save failed id=${id}`);
    }
  }

  /** 是否已保存登录信息（cookie 存在性，值不外泄；阿里看 localStorage 标记） */
  static hasLogin(p: PlatformAccount): boolean {
    if (p.id === 'ali') {
      try {
        return SettingsStore.getInstance().platformAliLoginSaved;
      } catch (e) {
        return false;
      }
    }
    if (p.id === 'telegram' || p.id === 'discord') {
      try {
        const ids: string[] = SettingsStore.getInstance()
          .platformLocalLoginSaved.split(',');
        if (ids.indexOf(p.id) >= 0) {
          return true;
        }
      } catch (e) {
      }
    }
    try {
      const cookie: string = webview.WebCookieManager.fetchCookieSync(p.cookieUrl) || '';
      for (const key of p.cookieKeys) {
        if (new RegExp(`(^|;\\s*)${key}=[^;\\s]`).test(cookie)) {
          return true;
        }
      }
    } catch (e) {
    }
    return false;
  }

  /**
   * 检查有效：先看 cookie 存在，再对有轻量接口的站带 cookie 判读；
   * 其余站以 cookie 存在为准并如实标注口径。返回状态文案。
   */
  static async checkValid(p: PlatformAccount): Promise<string> {
    if (p.id === 'ali') {
      // 阿里登录态在 localStorage token 不在 Cookie，实查双 profile 多 origin
      const ok: boolean = await AliShare.hasSavedAuth();
      await PlatformAccounts.markAliSaved(ok);
      logInfo(`[platform] check id=ali state=${ok ? 'saved' : 'none'}`);
      return ok ? '已保存登录信息' : '未保存登录信息';
    }
    if (!PlatformAccounts.hasLogin(p)) {
      logInfo(`[platform] check id=${p.id} state=none`);
      return '未保存登录信息';
    }
    let cookie: string = '';
    try {
      cookie = webview.WebCookieManager.fetchCookieSync(p.cookieUrl) || '';
    } catch (e) {
    }
    const headers: Record<string, string> = { 'Cookie': cookie, 'Referer': p.cookieUrl };
    try {
      if (p.id === 'bilibili') {
        const text: string = await HttpClient.fetchText(
          'https://api.bilibili.com/x/web-interface/nav', headers);
        const ok: boolean = text.indexOf('"isLogin":true') >= 0;
        logInfo(`[platform] check id=bilibili state=${ok ? 'valid' : 'expired'}`);
        return ok ? '登录有效' : '登录已过期，重新登录';
      }
      if (p.id === 'youtube') {
        const text: string = await HttpClient.fetchText('https://www.youtube.com/', headers);
        const ok: boolean = text.indexOf('"LOGGED_IN":true') >= 0 || text.indexOf('logged_in') >= 0;
        logInfo(`[platform] check id=youtube state=${ok ? 'valid' : 'unknown'}`);
        return ok ? '登录有效' : '已保存，页面未确认';
      }
      if (p.id === 'x') {
        const ok: boolean = /(^|;\s*)auth_token=[^;\s]/.test(cookie) &&
          /(^|;\s*)ct0=[^;\s]/.test(cookie);
        logInfo(`[platform] check id=x state=${ok ? 'saved' : 'partial'}`);
        return ok ? '已保存登录信息' : '登录信息不完整，重新登录';
      }
      if (p.id === 'yuanbao') {
        const ok: boolean = cookie.indexOf('hy_token=') >= 0;
        logInfo(`[platform] check id=yuanbao state=${ok ? 'saved' : 'partial'}`);
        return ok ? '已保存登录信息' : '缺 hy_token，登录后发一条消息';
      }
    } catch (e) {
      logInfo(`[platform] check id=${p.id} state=neterr`);
      return '已保存，检查时网络失败';
    }
    logInfo(`[platform] check id=${p.id} state=saved`);
    return '已保存登录信息';
  }

  /** 退出清理：逐个 cookie 置过期（同 LegacyCookieCleanup 口径，不全清） */
  static async clearLogin(p: PlatformAccount): Promise<number> {
    if (p.id === 'ali') {
      await PlatformAccounts.markAliSaved(false);
    }
    if (p.id === 'telegram' || p.id === 'discord') {
      await PlatformAccounts.markLocalSaved(p.id, false);
    }
    let removed: number = 0;
    try {
      const all: webview.WebHttpCookie[] = await webview.WebCookieManager.fetchAllCookies(false);
      for (const c of all) {
        if (!c) {
          continue;
        }
        const domain: string = (c.domain.startsWith('.') ? c.domain.substring(1) : c.domain).toLowerCase();
        let hit: boolean = false;
        for (const d of p.domains) {
          if (domain === d || domain.endsWith('.' + d)) {
            hit = true;
            break;
          }
        }
        if (!hit || domain.length === 0) {
          continue;
        }
        const isHostCookie: boolean = c.name.startsWith('__Host-');
        const path: string = isHostCookie ? '/' : (c.path && c.path.length > 0 ? c.path : '/');
        const url: string = `https://${domain}/`;
        try {
          if (!isHostCookie) {
            webview.WebCookieManager.configCookieSync(url,
              `${c.name}=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=${path}; Domain=${c.domain.startsWith('.') ? c.domain : '.' + domain}; Secure`,
              false, true);
          }
          webview.WebCookieManager.configCookieSync(url,
            `${c.name}=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=${path}; Secure`,
            false, true);
          removed++;
        } catch (e) {
        }
      }
    } catch (e) {
    }
    logInfo(`[platform] clear id=${p.id} removed=${removed}`);
    return removed;
  }

  /** B站扫码：生成二维码（官方 passport 接口） */
  static async biliQrGenerate(): Promise<Record<string, string>> {
    const text: string = await HttpClient.fetchText(
      'https://passport.bilibili.com/x/passport-login/web/qrcode/generate',
      PlatformAccounts.refererHeaders());
    const data: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    const inner: Record<string, Object> = (data['data'] ?? {}) as Record<string, Object>;
    const out: Record<string, string> = {};
    out['url'] = (inner['url'] as string) ?? '';
    out['key'] = (inner['qrcode_key'] as string) ?? '';
    return out;
  }

  /**
   * B站扫码轮询：返回状态码（0 成功并已保存 cookie、86101 未扫、
   * 86090 已扫待确认、86038 过期、其他失败）。成功时把响应
   * Set-Cookie 逐条写入现有 cookie 存储，值不进日志。
   */
  static async biliQrPoll(key: string): Promise<number> {
    const url: string = 'https://passport.bilibili.com/x/passport-login/web/qrcode/poll?qrcode_key=' +
      encodeURIComponent(key);
    const resp = await HttpClient.fetchRaw(url, 'GET', PlatformAccounts.refererHeaders());
    const text: string = PlatformAccounts.decodeUtf8(resp.body);
    const data: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    const inner: Record<string, Object> = (data['data'] ?? {}) as Record<string, Object>;
    const code: number = (inner['code'] as number) ?? -1;
    if (code === 0) {
      let saved: number = 0;
      for (const name of Object.keys(resp.headers)) {
        if (name.toLowerCase() === 'set-cookie') {
          const raw: string = resp.headers[name];
          // 多条 Set-Cookie 可能被合并，用 cookie 名边界切分
          const parts: string[] = raw.split(/,\s*(?=[A-Za-z0-9_\-]+=)/);
          for (const part of parts) {
            try {
              webview.WebCookieManager.configCookieSync('https://www.bilibili.com/', part, false, true);
              saved++;
            } catch (e) {
            }
          }
        }
      }
      logInfo(`[platform] bili qr login ok saved=${saved}`);
    }
    return code;
  }

  private static refererHeaders(): Record<string, string> {
    const h: Record<string, string> = {};
    h['Referer'] = 'https://www.bilibili.com/';
    return h;
  }

  private static decodeUtf8(buf: ArrayBuffer): string {
    const bytes: Uint8Array = new Uint8Array(buf);
    let out: string = '';
    let i: number = 0;
    while (i < bytes.length) {
      const b: number = bytes[i];
      if (b < 0x80) {
        out += String.fromCharCode(b);
        i += 1;
      } else if ((b & 0xe0) === 0xc0 && i + 1 < bytes.length) {
        out += String.fromCharCode(((b & 0x1f) << 6) | (bytes[i + 1] & 0x3f));
        i += 2;
      } else if ((b & 0xf0) === 0xe0 && i + 2 < bytes.length) {
        out += String.fromCharCode(((b & 0x0f) << 12) | ((bytes[i + 1] & 0x3f) << 6) | (bytes[i + 2] & 0x3f));
        i += 3;
      } else {
        i += 1;
      }
    }
    return out;
  }
}
