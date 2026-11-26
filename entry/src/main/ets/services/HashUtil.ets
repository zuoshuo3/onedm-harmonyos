/**
 * 文件哈希（原创实现）
 * 对应原 1DM 的文件哈希校验（compare_with_hash_in_clipboard / copy_md5_clipboard）：
 * 算下载好的文件的 MD5 或 SHA-256，和剪贴板里的哈希值对比，确认文件没下坏。
 */
import fs from '@ohos.file.fs';
import cryptoFramework from '@ohos.security.cryptoFramework';
import { logWarn } from '../utils/Logger';

export type HashAlgorithm = 'MD5' | 'SHA256';

export class HashUtil {
  /** 算一个文件的哈希（MD5 或 SHA-256），返回小写十六进制 */
  static async hashFile(filePath: string, algorithm: HashAlgorithm): Promise<string> {
    const md = cryptoFramework.createMd(algorithm);
    const file: fs.File = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
    const fd: number = file.fd;
    try {
      const stat: fs.Stat = fs.statSync(filePath);
      const CHUNK: number = 1024 * 1024;
      let offset = 0;
      while (offset < stat.size) {
        const len: number = Math.min(CHUNK, stat.size - offset);
        const buf: ArrayBuffer = new ArrayBuffer(len);
        fs.readSync(fd, buf, { offset: offset, length: len });
        await md.update({ data: new Uint8Array(buf) });
        offset += len;
      }
    } finally {
      fs.closeSync(file);
    }
    const digest = await md.digest();
    return HashUtil.bytesToHex(new Uint8Array(digest.data));
  }

  /** 和剪贴板里的哈希值对比（忽略大小写与空格） */
  static matches(computed: string, expected: string): boolean {
    const a: string = computed.trim().toLowerCase();
    const b: string = expected.trim().toLowerCase();
    return a.length > 0 && a === b;
  }

  private static bytesToHex(bytes: Uint8Array): string {
    let hex = '';
    for (let i = 0; i < bytes.length; i++) {
      hex += bytes[i].toString(16).padStart(2, '0');
    }
    return hex;
  }
}
