/**
 * Google Drive 文件夹下载（原创实现）
 * 对应原 1DM 18.0 新增的 Google Drive 文件夹下载：Web OAuth 授权 + Drive REST API。
 * 原版用自己的 OAuth 客户端；鸿蒙无 GMS，授权流程走浏览器：
 * 用户在 Google Cloud Console 建一个“桌面应用”OAuth 客户端，把 Client ID 填进来，
 * 点“授权”后在浏览器里登录 Google 并复制授权码回来，换 access_token 后即可浏览文件夹并下载。
 * 授权码流程用 PKCE（不用 client_secret），redirect_uri 用 http://127.0.0.1:8080，
 * 授权后谷歌会跳到这个地址，地址栏里的 code 参数就是授权码，复制回来粘贴即可。
 */
import http from '@ohos.net.http';
import cryptoFramework from '@ohos.security.cryptoFramework';
import util from '@ohos.util';
import { SettingsStore } from './SettingsStore';
import { logInfo, logWarn } from '../utils/Logger';

/** Drive 里的一个文件/文件夹 */
export class DriveFile {
  id: string = '';
  name: string = '';
  mimeType: string = '';
  size: number = -1;
  isFolder: boolean = false;

  constructor(id: string, name: string, mimeType: string, size: number) {
    this.id = id;
    this.name = name;
    this.mimeType = mimeType;
    this.size = size;
    this.isFolder = mimeType === 'application/vnd.google-apps.folder';
  }
}

const AUTH_URL = 'https://accounts.google.com/o/oauth2/v2/auth';
const TOKEN_URL = 'https://oauth2.googleapis.com/token';
const FILES_URL = 'https://www.googleapis.com/drive/v3/files';
const REDIRECT_URI = 'http://127.0.0.1:8080';
const SCOPE = 'https://www.googleapis.com/auth/drive.readonly';

export class DriveClient {
  private static instance: DriveClient | null = null;

  static getInstance(): DriveClient {
    if (!DriveClient.instance) {
      DriveClient.instance = new DriveClient();
    }
    return DriveClient.instance;
  }

  /** 生成 PKCE code_verifier（43-128 位 URL 安全随机串） */
  static async generateCodeVerifier(): Promise<string> {
    const random: cryptoFramework.DataBlob =
      await cryptoFramework.createRandom().generateRandom(32);
    return DriveClient.base64UrlEncode(new Uint8Array(random.data));
  }

  /** code_challenge = base64url(SHA256(code_verifier)) */
  static async generateCodeChallenge(verifier: string): Promise<string> {
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: new util.TextEncoder().encodeInto(verifier) });
    const digest = await md.digest();
    return DriveClient.base64UrlEncode(new Uint8Array(digest.data));
  }

  /** 拼授权地址（在浏览器里打开） */
  static buildAuthUrl(clientId: string, codeChallenge: string): string {
    const params: string = [
      `client_id=${encodeURIComponent(clientId)}`,
      `redirect_uri=${encodeURIComponent(REDIRECT_URI)}`,
      'response_type=code',
      `scope=${encodeURIComponent(SCOPE)}`,
      `code_challenge=${codeChallenge}`,
      'code_challenge_method=S256',
      'access_type=offline',
      'prompt=consent'
    ].join('&');
    return `${AUTH_URL}?${params}`;
  }

  /** 用授权码换 access_token + refresh_token（保存到设置里） */
  static async exchangeCode(clientId: string, code: string, codeVerifier: string): Promise<boolean> {
    const body: string = [
      'grant_type=authorization_code',
      `code=${encodeURIComponent(code)}`,
      `redirect_uri=${encodeURIComponent(REDIRECT_URI)}`,
      `client_id=${encodeURIComponent(clientId)}`,
      `code_verifier=${encodeURIComponent(codeVerifier)}`
    ].join('&');
    try {
      const resp = await DriveClient.postForm(TOKEN_URL, body);
      const accessToken: string = (resp.access_token ?? '') as string;
      const refreshToken: string = (resp.refresh_token ?? '') as string;
      if (accessToken.length === 0) {
        logWarn('Drive 授权失败：未拿到 access_token');
        return false;
      }
      const settings: SettingsStore = SettingsStore.getInstance();
      settings.driveAccessToken = accessToken;
      if (refreshToken.length > 0) {
        settings.driveRefreshToken = refreshToken;
      }
      await settings.save();
      logInfo('Drive 授权成功');
      return true;
    } catch (e) {
      logWarn(`Drive 授权失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 用 refresh_token 换新的 access_token */
  static async refreshAccessToken(clientId: string): Promise<boolean> {
    const settings: SettingsStore = SettingsStore.getInstance();
    if (settings.driveRefreshToken.length === 0) {
      return false;
    }
    const body: string = [
      'grant_type=refresh_token',
      `refresh_token=${encodeURIComponent(settings.driveRefreshToken)}`,
      `client_id=${encodeURIComponent(clientId)}`
    ].join('&');
    try {
      const resp = await DriveClient.postForm(TOKEN_URL, body);
      const accessToken: string = (resp.access_token ?? '') as string;
      if (accessToken.length === 0) {
        return false;
      }
      settings.driveAccessToken = accessToken;
      await settings.save();
      return true;
    } catch (e) {
      logWarn(`Drive 刷新令牌失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 列出某文件夹里的文件（folderId 为空 = 根目录 "root"） */
  static async listFolder(accessToken: string, folderId: string): Promise<DriveFile[]> {
    const parent: string = folderId.length > 0 ? folderId : 'root';
    const q: string = `'${parent}' in parents and trashed = false`;
    const url: string = `${FILES_URL}?q=${encodeURIComponent(q)}` +
      '&fields=files(id,name,mimeType,size)&pageSize=100&orderBy=folder,name';
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        header: { 'Authorization': `Bearer ${accessToken}` },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      const obj = JSON.parse(response.result as string) as Record<string, Array<Record<string, string>>>;
      const files = obj.files ?? [];
      return files.map((f) => new DriveFile(
        (f.id ?? '') as string,
        (f.name ?? '') as string,
        (f.mimeType ?? '') as string,
        f.size ? parseInt(f.size as string, 10) : -1));
    } finally {
      request.destroy();
    }
  }

  /** 某文件的下载地址（Drive REST API alt=media） */
  static downloadUrl(fileId: string): string {
    return `${FILES_URL}/${fileId}?alt=media`;
  }

  /** 清除已保存的 Drive 授权 */
  static async clearAuth(): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    settings.driveAccessToken = '';
    settings.driveRefreshToken = '';
    await settings.save();
  }

  /** POST 表单，返回解析后的 JSON */
  private static async postForm(url: string, body: string): Promise<Record<string, string>> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.POST,
        header: { 'Content-Type': 'application/x-www-form-urlencoded' },
        extraData: body,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}: ${response.result as string}`);
      }
      return JSON.parse(response.result as string) as Record<string, string>;
    } finally {
      request.destroy();
    }
  }

  /** base64url 编码（+ → -，/ → _，去掉末尾 =） */
  private static base64UrlEncode(bytes: Uint8Array): string {
    const b64: string = new util.Base64Helper().encodeToStringSync(bytes);
    return b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }
}
