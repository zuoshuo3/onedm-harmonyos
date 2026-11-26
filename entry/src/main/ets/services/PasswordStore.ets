/**
 * 密码保存（原创实现）
 * 对应原 1DM 的 SavedPasswords：浏览器里登录过的账号密码，加密存起来，
 * 下次打开同一网站时自动填。密码用 AES-128-CBC 加密，密钥随机生成后存在应用私有偏好里，
 * 每条密码用独立的随机 IV。
 */
import preferences from '@ohos.data.preferences';
import cryptoFramework from '@ohos.security.cryptoFramework';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';

const PREFS_NAME = 'onedm_lite_passwords';

/** 存盘用的密码条目（JSON 序列化格式） */
interface StoredPasswordEntry {
  host: string;
  username: string;
  passwordEnc: string;
  ivHex: string;
}

/** 一条保存的密码 */
export class SavedPassword {
  host: string = '';
  username: string = '';
  /** 加密后的密码（Base64） */
  passwordEnc: string = '';
  /** 加密 IV（十六进制） */
  ivHex: string = '';

  constructor(host: string, username: string, passwordEnc: string, ivHex: string) {
    this.host = host;
    this.username = username;
    this.passwordEnc = passwordEnc;
    this.ivHex = ivHex;
  }
}

export class PasswordStore {
  private static instance: PasswordStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private entries: SavedPassword[] = [];
  private keyBytes: Uint8Array | null = null;

  static getInstance(): PasswordStore {
    if (!PasswordStore.instance) {
      PasswordStore.instance = new PasswordStore();
    }
    return PasswordStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.prefs) {
      return;
    }
    this.prefs = await preferences.getPreferences(context, PREFS_NAME);
    // 读/生成加密密钥（16 字节，Base64 存）
    const keyB64: string = (await this.prefs.get('enc_key', '')) as string;
    if (keyB64.length > 0) {
      try {
        this.keyBytes = new Uint8Array(new util.Base64Helper().decodeSync(keyB64));
      } catch (e) {
        this.keyBytes = null;
      }
    }
    if (!this.keyBytes || this.keyBytes.byteLength !== 16) {
      const random: cryptoFramework.DataBlob =
        await cryptoFramework.createRandom().generateRandom(16);
      this.keyBytes = new Uint8Array(random.data);
      await this.prefs.put('enc_key', new util.Base64Helper().encodeToStringSync(this.keyBytes));
      await this.prefs.flush();
    }
    // 读已存的密码条目
    try {
      const text: string = (await this.prefs.get('entries', '[]')) as string;
      const arr = JSON.parse(text) as Array<Record<string, string>>;
      this.entries = Array.isArray(arr)
        ? arr.map((o) => new SavedPassword(o.host ?? '', o.username ?? '', o.passwordEnc ?? '', o.ivHex ?? ''))
        : [];
    } catch (e) {
      this.entries = [];
    }
    logInfo(`PasswordStore 初始化完成，已存 ${this.entries.length} 条密码`);
  }

  private async saveEntries(): Promise<void> {
    if (!this.prefs) {
      return;
    }
    const arr: StoredPasswordEntry[] = [];
    for (const e of this.entries) {
      const item: StoredPasswordEntry = {
        host: e.host, username: e.username, passwordEnc: e.passwordEnc, ivHex: e.ivHex
      };
      arr.push(item);
    }
    await this.prefs.put('entries', JSON.stringify(arr));
    await this.prefs.flush();
  }

  /** 保存/更新一条密码 */
  async savePassword(host: string, username: string, password: string): Promise<void> {
    if (!this.keyBytes) {
      return;
    }
    const iv: Uint8Array = new Uint8Array(
      (await cryptoFramework.createRandom().generateRandom(16)).data);
    const symKey = await cryptoFramework.createSymKeyGenerator('AES128')
      .convertKey({ data: this.keyBytes } as cryptoFramework.DataBlob);
    const cipher = cryptoFramework.createCipher('AES128|CBC|PKCS7');
    const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, symKey, ivParams);
    const plain: Uint8Array = new util.TextEncoder().encodeInto(password);
    const out = await cipher.doFinal({ data: plain } as cryptoFramework.DataBlob);
    const encB64: string = new util.Base64Helper().encodeToStringSync(new Uint8Array(out.data));
    const ivHex: string = PasswordStore.bytesToHex(iv);
    const idx: number = this.entries.findIndex((e) => e.host === host && e.username === username);
    if (idx >= 0) {
      this.entries[idx].passwordEnc = encB64;
      this.entries[idx].ivHex = ivHex;
    } else {
      this.entries.push(new SavedPassword(host, username, encB64, ivHex));
    }
    await this.saveEntries();
  }

  /** 取某站某账号的明文密码（没有返回空） */
  async getPassword(host: string, username: string): Promise<string> {
    const entry: SavedPassword | undefined =
      this.entries.find((e) => e.host === host && e.username === username);
    if (!entry || !this.keyBytes) {
      return '';
    }
    try {
      const iv: Uint8Array = PasswordStore.hexToBytes(entry.ivHex);
      const symKey = await cryptoFramework.createSymKeyGenerator('AES128')
        .convertKey({ data: this.keyBytes } as cryptoFramework.DataBlob);
      const cipher = cryptoFramework.createCipher('AES128|CBC|PKCS7');
      const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
      await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
      const enc: Uint8Array = new Uint8Array(new util.Base64Helper().decodeSync(entry.passwordEnc));
      const out = await cipher.doFinal({ data: enc } as cryptoFramework.DataBlob);
      return new util.TextDecoder().decodeToString(new Uint8Array(out.data));
    } catch (e) {
      logWarn(`密码解密失败: ${(e as Error).message}`);
      return '';
    }
  }

  /** 某站保存过的所有账号名 */
  getUsernames(host: string): string[] {
    return this.entries.filter((e) => e.host === host).map((e) => e.username);
  }

  /** 某站是否保存过密码 */
  hasPassword(host: string, username: string): boolean {
    return this.entries.some((e) => e.host === host && e.username === username);
  }

  async deletePassword(host: string, username: string): Promise<void> {
    this.entries = this.entries.filter((e) => !(e.host === host && e.username === username));
    await this.saveEntries();
  }

  getAllEntries(): SavedPassword[] {
    return this.entries.slice();
  }

  private static bytesToHex(bytes: Uint8Array): string {
    let hex = '';
    for (let i = 0; i < bytes.length; i++) {
      hex += bytes[i].toString(16).padStart(2, '0');
    }
    return hex;
  }

  private static hexToBytes(hex: string): Uint8Array {
    const clean: string = hex.replace(/^0x/, '');
    const len: number = Math.floor(clean.length / 2);
    const out: Uint8Array = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      out[i] = parseInt(clean.substring(i * 2, i * 2 + 2), 16);
    }
    return out;
  }
}
