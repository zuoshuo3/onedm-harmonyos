/**
 * 设置备份与恢复 / 主题文件导入导出（原创实现）
 * 对应原 1DM 的 export_settings / import_settings / import_backup / restore /
 * import_theme / export_theme：
 * - 设置备份：把全部设置导成一个 JSON 文件（settings_backup.json），放进下载目录；
 *   恢复时读这个文件，把设置写回去。
 * - 主题文件：把当前主题（模式 + 强调色）导成 .idmtheme（JSON），或从文件导入。
 */
import { SettingsStore } from './SettingsStore';
import { MediaHelper } from './MediaHelper';
import { logWarn } from '../utils/Logger';

export class SettingsBackup {
  /** 导出全部设置到 settings_backup.json，返回路径 */
  static exportSettings(context: Context): string {
    const s: SettingsStore = SettingsStore.getInstance();
    const obj: Record<string, string | number | boolean | string[] | Record<string, number>> = {};
    obj['customUserAgent'] = s.customUserAgent;
    obj['desktopModeDefault'] = s.desktopModeDefault;
    obj['incognitoDefault'] = s.incognitoDefault;
    obj['savePasswords'] = s.savePasswords;
    obj['sniffEnabled'] = s.sniffEnabled;
    obj['cloudflareFix'] = s.cloudflareFix;
    obj['maxThreads'] = s.maxThreads;
    obj['maxParallelTasks'] = s.maxParallelTasks;
    obj['wifiOnly'] = s.wifiOnly;
    obj['speedLimitKBps'] = s.speedLimitKBps;
    obj['siteSpeedLimits'] = s.siteSpeedLimits;
    obj['autoResumeOnStart'] = s.autoResumeOnStart;
    obj['backgroundKeepAlive'] = s.backgroundKeepAlive;
    obj['adblockEnabled'] = s.adblockEnabled;
    obj['blockPopups'] = s.blockPopups;
    obj['adblockWhitelist'] = s.adblockWhitelist;
    obj['themeMode'] = s.themeMode;
    obj['accentColor'] = s.accentColor;
    obj['materialStrength'] = s.materialStrength;
    obj['clipboardCheck'] = s.clipboardCheck;
    obj['checkUpdatesOnStart'] = s.checkUpdatesOnStart;
    obj['searchEngineName'] = s.searchEngineName;
    obj['homepageUrl'] = s.homepageUrl;
    obj['searchSuggestions'] = s.searchSuggestions;
    obj['javascriptEnabled'] = s.javascriptEnabled;
    obj['imagesEnabled'] = s.imagesEnabled;
    obj['cookiesEnabled'] = s.cookiesEnabled;
    obj['textSizePercent'] = s.textSizePercent;
    obj['forceZoom'] = s.forceZoom;
    obj['webDarkMode'] = s.webDarkMode;
    obj['doNotTrack'] = s.doNotTrack;
    obj['restoreTabsOnStart'] = s.restoreTabsOnStart;
    obj['bottomAddressBar'] = s.bottomAddressBar;
    obj['clearCookiesOnExit'] = s.clearCookiesOnExit;
    obj['clearHistoryOnExit'] = s.clearHistoryOnExit;
    obj['clearWebStorageOnExit'] = s.clearWebStorageOnExit;
    obj['autoRetry'] = s.autoRetry;
    obj['retryCount'] = s.retryCount;
    obj['retryIntervalSec'] = s.retryIntervalSec;
    obj['downloadTimeoutSec'] = s.downloadTimeoutSec;
    obj['deleteLinksAfterDays'] = s.deleteLinksAfterDays;
    obj['deleteOnlyFinished'] = s.deleteOnlyFinished;
    obj['notificationsEnabled'] = s.notificationsEnabled;
    obj['showPersistentNotification'] = s.showPersistentNotification;
    obj['showProgressbarNotification'] = s.showProgressbarNotification;
    obj['showActionButtonsNotification'] = s.showActionButtonsNotification;
    obj['combineNotifications'] = s.combineNotifications;
    obj['playSoundOnComplete'] = s.playSoundOnComplete;
    obj['vibrateOnComplete'] = s.vibrateOnComplete;
    obj['sniffExtraTypes'] = s.sniffExtraTypes;
    obj['closeTabAfterCapture'] = s.closeTabAfterCapture;
    obj['capturePageTitle'] = s.capturePageTitle;
    obj['smartDownload'] = s.smartDownload;
    return MediaHelper.writeTextFile(context, 'settings_backup.json', JSON.stringify(obj, null, 2));
  }

  /** 从 settings_backup.json 恢复设置，返回是否成功 */
  static async importSettings(context: Context): Promise<boolean> {
    const text: string = MediaHelper.readTextFile(context, 'settings_backup.json');
    if (text.length === 0) {
      return false;
    }
    try {
      const obj = JSON.parse(text) as Record<string, string | number | boolean | string[] | Record<string, number>>;
      const s: SettingsStore = SettingsStore.getInstance();
      SettingsBackup.applyIfPresent(obj, 'customUserAgent', (v: string) => {
        s.customUserAgent = v;
      });
      SettingsBackup.applyIfPresent(obj, 'desktopModeDefault', (v: boolean) => {
        s.desktopModeDefault = v;
      });
      SettingsBackup.applyIfPresent(obj, 'incognitoDefault', (v: boolean) => {
        s.incognitoDefault = v;
      });
      SettingsBackup.applyIfPresent(obj, 'savePasswords', (v: boolean) => {
        s.savePasswords = v;
      });
      SettingsBackup.applyIfPresent(obj, 'sniffEnabled', (v: boolean) => {
        s.sniffEnabled = v;
      });
      SettingsBackup.applyIfPresent(obj, 'cloudflareFix', (v: boolean) => {
        s.cloudflareFix = v;
      });
      SettingsBackup.applyIfPresent(obj, 'maxThreads', (v: number) => {
        s.maxThreads = v;
      });
      SettingsBackup.applyIfPresent(obj, 'maxParallelTasks', (v: number) => {
        s.maxParallelTasks = v < 1 ? 1 : (v > 5 ? 5 : v);
      });
      SettingsBackup.applyIfPresent(obj, 'wifiOnly', (v: boolean) => {
        s.wifiOnly = v;
      });
      SettingsBackup.applyIfPresent(obj, 'speedLimitKBps', (v: number) => {
        s.speedLimitKBps = v;
      });
      SettingsBackup.applyIfPresent(obj, 'autoResumeOnStart', (v: boolean) => {
        s.autoResumeOnStart = v;
      });
      SettingsBackup.applyIfPresent(obj, 'backgroundKeepAlive', (v: boolean) => {
        s.backgroundKeepAlive = v;
      });
      SettingsBackup.applyIfPresent(obj, 'adblockEnabled', (v: boolean) => {
        s.adblockEnabled = v;
      });
      SettingsBackup.applyIfPresent(obj, 'blockPopups', (v: boolean) => {
        s.blockPopups = v;
      });
      SettingsBackup.applyIfPresent(obj, 'themeMode', (v: string) => {
        s.themeMode = v as 'light' | 'dark' | 'system';
      });
      SettingsBackup.applyIfPresent(obj, 'accentColor', (v: string) => {
        s.accentColor = v;
      });
      SettingsBackup.applyIfPresent(obj, 'materialStrength', (v: string) => {
        s.materialStrength = v;
      });
      SettingsBackup.applyIfPresent(obj, 'clipboardCheck', (v: boolean) => {
        s.clipboardCheck = v;
      });
      SettingsBackup.applyIfPresent(obj, 'searchEngineName', (v: string) => {
        s.searchEngineName = v;
      });
      SettingsBackup.applyIfPresent(obj, 'homepageUrl', (v: string) => {
        s.homepageUrl = v;
      });
      SettingsBackup.applyIfPresent(obj, 'searchSuggestions', (v: boolean) => {
        s.searchSuggestions = v;
      });
      SettingsBackup.applyIfPresent(obj, 'javascriptEnabled', (v: boolean) => {
        s.javascriptEnabled = v;
      });
      SettingsBackup.applyIfPresent(obj, 'imagesEnabled', (v: boolean) => {
        s.imagesEnabled = v;
      });
      SettingsBackup.applyIfPresent(obj, 'cookiesEnabled', (v: boolean) => {
        s.cookiesEnabled = v;
      });
      SettingsBackup.applyIfPresent(obj, 'textSizePercent', (v: number) => {
        s.textSizePercent = v;
      });
      SettingsBackup.applyIfPresent(obj, 'forceZoom', (v: boolean) => {
        s.forceZoom = v;
      });
      SettingsBackup.applyIfPresent(obj, 'webDarkMode', (v: boolean) => {
        s.webDarkMode = v;
      });
      SettingsBackup.applyIfPresent(obj, 'doNotTrack', (v: boolean) => {
        s.doNotTrack = v;
      });
      SettingsBackup.applyIfPresent(obj, 'restoreTabsOnStart', (v: boolean) => {
        s.restoreTabsOnStart = v;
      });
      SettingsBackup.applyIfPresent(obj, 'bottomAddressBar', (v: boolean) => {
        s.bottomAddressBar = v;
      });
      SettingsBackup.applyIfPresent(obj, 'clearCookiesOnExit', (v: boolean) => {
        s.clearCookiesOnExit = v;
      });
      SettingsBackup.applyIfPresent(obj, 'clearHistoryOnExit', (v: boolean) => {
        s.clearHistoryOnExit = v;
      });
      SettingsBackup.applyIfPresent(obj, 'clearWebStorageOnExit', (v: boolean) => {
        s.clearWebStorageOnExit = v;
      });
      SettingsBackup.applyIfPresent(obj, 'autoRetry', (v: boolean) => {
        s.autoRetry = v;
      });
      SettingsBackup.applyIfPresent(obj, 'retryCount', (v: number) => {
        s.retryCount = v;
      });
      SettingsBackup.applyIfPresent(obj, 'retryIntervalSec', (v: number) => {
        s.retryIntervalSec = v;
      });
      SettingsBackup.applyIfPresent(obj, 'downloadTimeoutSec', (v: number) => {
        s.downloadTimeoutSec = v;
      });
      SettingsBackup.applyIfPresent(obj, 'deleteLinksAfterDays', (v: number) => {
        s.deleteLinksAfterDays = v;
      });
      SettingsBackup.applyIfPresent(obj, 'deleteOnlyFinished', (v: boolean) => {
        s.deleteOnlyFinished = v;
      });
      SettingsBackup.applyIfPresent(obj, 'notificationsEnabled', (v: boolean) => {
        s.notificationsEnabled = v;
      });
      SettingsBackup.applyIfPresent(obj, 'showPersistentNotification', (v: boolean) => {
        s.showPersistentNotification = v;
      });
      SettingsBackup.applyIfPresent(obj, 'showProgressbarNotification', (v: boolean) => {
        s.showProgressbarNotification = v;
      });
      SettingsBackup.applyIfPresent(obj, 'showActionButtonsNotification', (v: boolean) => {
        s.showActionButtonsNotification = v;
      });
      SettingsBackup.applyIfPresent(obj, 'combineNotifications', (v: boolean) => {
        s.combineNotifications = v;
      });
      SettingsBackup.applyIfPresent(obj, 'playSoundOnComplete', (v: boolean) => {
        s.playSoundOnComplete = v;
      });
      SettingsBackup.applyIfPresent(obj, 'vibrateOnComplete', (v: boolean) => {
        s.vibrateOnComplete = v;
      });
      SettingsBackup.applyIfPresent(obj, 'sniffExtraTypes', (v: string) => {
        s.sniffExtraTypes = v;
      });
      SettingsBackup.applyIfPresent(obj, 'closeTabAfterCapture', (v: boolean) => {
        s.closeTabAfterCapture = v;
      });
      SettingsBackup.applyIfPresent(obj, 'capturePageTitle', (v: boolean) => {
        s.capturePageTitle = v;
      });
      SettingsBackup.applyIfPresent(obj, 'smartDownload', (v: boolean) => {
        s.smartDownload = v;
      });
      const whitelist = obj.adblockWhitelist;
      if (Array.isArray(whitelist)) {
        s.adblockWhitelist = whitelist as string[];
      }
      const siteLimits = obj.siteSpeedLimits;
      if (siteLimits && typeof siteLimits === 'object') {
        s.siteSpeedLimits = siteLimits as Record<string, number>;
      }
      await s.save();
      return true;
    } catch (e) {
      logWarn(`恢复设置失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 导出当前主题到 theme.idmtheme（JSON），返回路径 */
  static exportTheme(context: Context): string {
    const s: SettingsStore = SettingsStore.getInstance();
    const obj: Record<string, string> = {};
    obj['themeMode'] = s.themeMode;
    obj['accentColor'] = s.accentColor;
    obj['name'] = '1DM 主题';
    return MediaHelper.writeTextFile(context, 'theme.idmtheme', JSON.stringify(obj, null, 2));
  }

  /** 从 theme.idmtheme 导入主题，返回是否成功 */
  static async importTheme(context: Context): Promise<boolean> {
    const text: string = MediaHelper.readTextFile(context, 'theme.idmtheme');
    if (text.length === 0) {
      return false;
    }
    try {
      const obj = JSON.parse(text) as Record<string, string>;
      const s: SettingsStore = SettingsStore.getInstance();
      if (obj.themeMode === 'light' || obj.themeMode === 'dark' || obj.themeMode === 'system') {
        s.themeMode = obj.themeMode;
      }
      if (obj.accentColor && obj.accentColor.startsWith('#')) {
        s.accentColor = obj.accentColor;
      }
      await s.save();
      return true;
    } catch (e) {
      logWarn(`导入主题失败: ${(e as Error).message}`);
      return false;
    }
  }

  private static applyIfPresent<T>(
    obj: Record<string, string | number | boolean | string[] | Record<string, number>>,
    key: string, apply: (v: T) => void): void {
    if (obj[key] !== undefined && obj[key] !== null) {
      apply(obj[key] as T);
    }
  }
}
