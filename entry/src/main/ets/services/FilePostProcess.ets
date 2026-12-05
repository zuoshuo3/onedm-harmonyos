/**
 * 下载完成后的文件后处理（r491 新增，原创实现）
 *
 * 两件事，都只作用于“新完成”的任务（由 DownloadEngine 在完成链末尾调用，
 * 历史已完成文件不回溯）：
 * 1. 按类型分类：按扩展名把文件移入下载目录下的分类子文件夹
 *    （视频 / 图片 / 音频 / 文档 / 压缩包 / 其他）。移动只在文件当前所在
 *    目录内做（同目录 rename），失败就留在原地并记日志，绝不丢文件。
 * 2. 自动解压 ZIP：用 @ohos.zlib 解压到同名文件夹。解压前先手动解析 ZIP
 *    中央目录做路径穿越校验（@ohos.zlib 没有列条目接口）：任一条目名是
 *    绝对路径或含 `..` 段，整包拒绝解压（原包保留、任务不标失败）。
 *
 * 注意 @ohos.zlib 文档口径要求 inFile/outFile 为应用沙箱路径；下载文件在
 * 公共下载目录时能否解压以真机为准，失败走上面的保留口径，不阻塞完成流程。
 */
import fs from '@ohos.file.fs';
import zlib from '@ohos.zlib';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';

/** 分类文件夹名 */
export const FILE_CATEGORIES: string[] = ['视频', '图片', '音频', '文档', '压缩包', '其他'];

const VIDEO_EXTS: string[] = ['mp4', 'mkv', 'mov', 'avi', 'webm', 'flv', 'ts', 'm2ts',
  'm4v', 'wmv', 'rmvb', 'rm', '3gp', 'mpg', 'mpeg', 'mts'];
const IMAGE_EXTS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'ico',
  'avif', 'heic', 'heif', 'tif', 'tiff'];
const AUDIO_EXTS: string[] = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus', 'wma',
  'ape', 'mid', 'midi'];
const DOC_EXTS: string[] = ['pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt',
  'md', 'epub', 'mobi', 'azw3', 'csv', 'json', 'xml', 'html', 'htm', 'rtf', 'odt'];
const ARCHIVE_EXTS: string[] = ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'tgz'];

/** 文件名小写扩展名（无点）；无扩展名返回 '' */
export function extOfFile(fileName: string): string {
  const dot: number = fileName.lastIndexOf('.');
  if (dot <= 0 || dot === fileName.length - 1) {
    return '';
  }
  return fileName.substring(dot + 1).toLowerCase();
}

/** 按扩展名取分类文件夹名（恒返回六类之一） */
export function categoryOfFile(fileName: string): string {
  const ext: string = extOfFile(fileName);
  if (VIDEO_EXTS.includes(ext)) {
    return '视频';
  }
  if (IMAGE_EXTS.includes(ext)) {
    return '图片';
  }
  if (AUDIO_EXTS.includes(ext)) {
    return '音频';
  }
  if (DOC_EXTS.includes(ext)) {
    return '文档';
  }
  if (ARCHIVE_EXTS.includes(ext)) {
    return '压缩包';
  }
  return '其他';
}

/** 父目录（无 '/' 时返回 ''） */
export function parentDirOf(path: string): string {
  const slash: number = path.lastIndexOf('/');
  return slash > 0 ? path.substring(0, slash) : '';
}

/** 递归建目录（已存在忽略） */
export function ensureDir(dir: string): boolean {
  try {
    fs.mkdirSync(dir, true);
    return true;
  } catch (e) {
    try {
      return fs.accessSync(dir);
    } catch (e2) {
      return false;
    }
  }
}

/** 目标文件已存在时在扩展名前加 (1)、(2)… 序号，绝不覆盖 */
export function uniqueFilePath(dir: string, fileName: string): string {
  const first: string = `${dir}/${fileName}`;
  try {
    if (!fs.accessSync(first)) {
      return first;
    }
  } catch (e) {
    return first;
  }
  const dot: number = fileName.lastIndexOf('.');
  const base: string = dot > 0 ? fileName.substring(0, dot) : fileName;
  const ext: string = dot > 0 ? fileName.substring(dot) : '';
  for (let n: number = 1; n < 1000; n++) {
    const candidate: string = `${dir}/${base} (${n})${ext}`;
    try {
      if (!fs.accessSync(candidate)) {
        return candidate;
      }
    } catch (e) {
      return candidate;
    }
  }
  return first;
}

/** 目标文件夹已存在时加 (1)、(2)… 序号 */
export function uniqueDirPath(dir: string, folderName: string): string {
  const first: string = `${dir}/${folderName}`;
  try {
    if (!fs.accessSync(first)) {
      return first;
    }
  } catch (e) {
    return first;
  }
  for (let n: number = 1; n < 1000; n++) {
    const candidate: string = `${dir}/${folderName} (${n})`;
    try {
      if (!fs.accessSync(candidate)) {
        return candidate;
      }
    } catch (e) {
      return candidate;
    }
  }
  return first;
}

// ---------------- ZIP 条目安全校验 ----------------

const EOCD_SIG: number = 0x06054b50;
const CENTRAL_SIG: number = 0x02014b50;
/** EOCD 最多在文件尾 64KB 注释 + 22 字节本体范围内 */
const EOCD_SEARCH_MAX: number = 65557 + 22;
/** 中央目录扫描兜底（ZIP64 等 EOCD 字段饱和时）最多读文件尾 32MB */
const TAIL_SCAN_MAX: number = 32 * 1024 * 1024;

function u16le(buf: Uint8Array, off: number): number {
  return buf[off] | (buf[off + 1] << 8);
}

function u32le(buf: Uint8Array, off: number): number {
  return (buf[off] | (buf[off + 1] << 8) | (buf[off + 2] << 16) |
    (buf[off + 3] << 24)) >>> 0;
}

/** 单个条目名是否危险：绝对路径 / 盘符 / 任一路径段为 `..`（'/' 与 '\\' 都当分隔符） */
function isUnsafeEntryName(name: string): boolean {
  if (name.length === 0) {
    return false;
  }
  if (name.startsWith('/') || name.startsWith('\\')) {
    return true;
  }
  if (/^[a-zA-Z]:/.test(name)) {
    return true;
  }
  const segments: string[] = name.split(/[\\/]/);
  for (const seg of segments) {
    if (seg === '..') {
      return true;
    }
  }
  return false;
}

/** 从一段中央目录字节里逐条读条目名校验；返回第一个危险条目名，没有返回 '' */
function scanCentralDir(buf: Uint8Array, start: number, end: number): string {
  const decoder: util.TextDecoder = new util.TextDecoder('utf-8');
  let off: number = start;
  while (off + 46 <= end) {
    if (u32le(buf, off) !== CENTRAL_SIG) {
      break;
    }
    const nameLen: number = u16le(buf, off + 28);
    const extraLen: number = u16le(buf, off + 30);
    const commentLen: number = u16le(buf, off + 32);
    const nameStart: number = off + 46;
    if (nameStart + nameLen > end) {
      break;
    }
    const name: string = decoder.decodeToString(buf.slice(nameStart, nameStart + nameLen));
    if (isUnsafeEntryName(name)) {
      return name;
    }
    off = nameStart + nameLen + extraLen + commentLen;
  }
  return '';
}

/** 兜底扫描：整段字节里逐个找中央目录头签名校验（签名误命中只会误拦、不会漏检） */
function scanCentralDirLoose(buf: Uint8Array): string {
  const decoder: util.TextDecoder = new util.TextDecoder('utf-8');
  for (let off: number = 0; off + 46 <= buf.length; off++) {
    if (u32le(buf, off) !== CENTRAL_SIG) {
      continue;
    }
    const nameLen: number = u16le(buf, off + 28);
    const nameStart: number = off + 46;
    if (nameLen === 0 || nameStart + nameLen > buf.length) {
      continue;
    }
    const name: string = decoder.decodeToString(buf.slice(nameStart, nameStart + nameLen));
    if (isUnsafeEntryName(name)) {
      return name;
    }
  }
  return '';
}

/**
 * 解压前校验 ZIP 全部条目名：安全返回 ''，危险/读不出结构返回原因串。
 * 主路径按 EOCD → 中央目录精确定位；EOCD 字段饱和（ZIP64）或找不到时，
 * 退到文件尾 32MB 签名扫描。两种都拿不到中央目录 → 视为不可校验，拒绝解压。
 */
export async function findUnsafeZipEntry(zipPath: string): Promise<string> {
  let file: fs.File | null = null;
  try {
    const stat: fs.Stat = await fs.stat(zipPath);
    const size: number = stat.size;
    if (size < 22) {
      return '文件太小，不是有效的 ZIP';
    }
    file = await fs.open(zipPath, fs.OpenMode.READ_ONLY);
    // 读文件尾找 EOCD
    const tailLen: number = Math.min(size, EOCD_SEARCH_MAX);
    const tailBuf: ArrayBuffer = new ArrayBuffer(tailLen);
    const readTail: number = await fs.read(file.fd, tailBuf, { offset: size - tailLen, length: tailLen });
    const tail: Uint8Array = new Uint8Array(tailBuf.slice(0, readTail));
    let eocdAt: number = -1;
    for (let i: number = tail.length - 22; i >= 0; i--) {
      if (u32le(tail, i) === EOCD_SIG) {
        eocdAt = i;
        break;
      }
    }
    if (eocdAt >= 0) {
      const cdSize: number = u32le(tail, eocdAt + 12);
      const cdOffset: number = u32le(tail, eocdAt + 16);
      const saturated: boolean = cdSize === 0xFFFFFFFF || cdOffset === 0xFFFFFFFF;
      if (!saturated && cdSize > 0 && cdOffset + cdSize <= size) {
        const cdBuf: ArrayBuffer = new ArrayBuffer(cdSize);
        const readCd: number = await fs.read(file.fd, cdBuf, { offset: cdOffset, length: cdSize });
        const bad: string = scanCentralDir(new Uint8Array(cdBuf.slice(0, readCd)), 0, readCd);
        return bad.length > 0 ? `包含不安全条目: ${bad}` : '';
      }
      if (!saturated && cdSize === 0) {
        return '';
      }
      // ZIP64：落到下面的尾部签名扫描
    }
    const scanLen: number = Math.min(size, TAIL_SCAN_MAX);
    const scanBuf: ArrayBuffer = new ArrayBuffer(scanLen);
    const readScan: number = await fs.read(file.fd, scanBuf, { offset: size - scanLen, length: scanLen });
    const scanBytes: Uint8Array = new Uint8Array(scanBuf.slice(0, readScan));
    let sawCentral: boolean = false;
    for (let i: number = 0; i + 4 <= scanBytes.length; i++) {
      if (u32le(scanBytes, i) === CENTRAL_SIG) {
        sawCentral = true;
        break;
      }
    }
    if (!sawCentral) {
      return '读不到 ZIP 中央目录，无法校验条目安全';
    }
    const badLoose: string = scanCentralDirLoose(scanBytes);
    return badLoose.length > 0 ? `包含不安全条目: ${badLoose}` : '';
  } catch (e) {
    return `读取 ZIP 失败: ${(e as Error).message}`;
  } finally {
    if (file) {
      try {
        await fs.close(file);
      } catch (e) {
        // 忽略
      }
    }
  }
}

/**
 * 解压 ZIP 到 destDir（调用方保证已建且已通过条目校验）。
 * 成功返回 ''，失败返回原因串；失败时原包不动，已解出的部分留在 destDir 里。
 */
export async function unzipZipTo(zipPath: string, destDir: string): Promise<string> {
  try {
    await zlib.decompressFile(zipPath, destDir);
    logInfo(`自动解压完成: ${zipPath} → ${destDir}`);
    return '';
  } catch (e) {
    const msg: string = (e as Error).message ?? `${e}`;
    logWarn(`自动解压失败（原包保留）: ${zipPath}: ${msg}`);
    return msg;
  }
}
