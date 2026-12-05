/**
 * 文件列表工具（r254 布局改版新增，UI 支撑代码）。
 * 列出系统“下载”目录里的文件并按类型分类，供文件页与“详细信息”视图共用。
 * 只读目录、不改任何下载逻辑；文件本身的打开/导出/删除走现有 MediaHelper / fs。
 */
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { MediaHelper } from '../services/MediaHelper';
import { DownloadEngine } from '../services/DownloadEngine';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { FILE_CATEGORIES } from '../services/FilePostProcess';
import { logInfo, logWarn } from './Logger';

/** 文件类型 */
export enum FileKind {
  VIDEO = 'video',
  PHOTO = 'photo',
  AUDIO = 'audio',
  OTHER = 'other'
}

/** 一个文件条目 */
export class ListedFile {
  name: string = '';
  /** 完整路径 */
  path: string = '';
  size: number = 0;
  kind: FileKind = FileKind.OTHER;
  /** 扩展名（小写，不含点） */
  ext: string = '';
  /** 修改时间（毫秒时间戳，列出失败时为 0） */
  mtime: number = 0;
  /** r491：所在子文件夹（相对扫描根目录，如「视频」或「a/b」）；就在根目录
   * 下时为空。文件页在大小后以小字标注，让分类后的文件能认出归属 */
  folderLabel: string = '';

  constructor(name: string, path: string, size: number, mtime: number) {
    this.name = name;
    this.path = path;
    this.size = size;
    this.mtime = mtime;
    const dot: number = name.lastIndexOf('.');
    this.ext = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
    this.kind = FileLister.kindOf(this.ext);
  }

  /** 类型中文名（文件详情弹窗用） */
  get kindLabel(): string {
    switch (this.kind) {
      case FileKind.VIDEO:
        return '视频';
      case FileKind.PHOTO:
        return '图片';
      case FileKind.AUDIO:
        return '音频';
      default:
        return '文件';
    }
  }

  /** 图片文件才有缩略图（直接用本地文件当 Image 源） */
  get thumbUri(): string {
    return this.kind === FileKind.PHOTO ? `file://${this.path}` : '';
  }
}

const VIDEO_EXTS: string[] = ['mp4', 'mkv', 'webm', 'mov', 'avi', 'flv', 'ts', 'm2ts', 'm3u8', 'rmvb', 'vob'];
const PHOTO_EXTS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'avif'];
const AUDIO_EXTS: string[] = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus'];

/** 按筛选统计数量 */
export interface FileKindCounts {
  all: number;
  video: number;
  photo: number;
  audio: number;
}

export class FileLister {
  static kindOf(ext: string): FileKind {
    if (VIDEO_EXTS.includes(ext)) {
      return FileKind.VIDEO;
    }
    if (PHOTO_EXTS.includes(ext)) {
      return FileKind.PHOTO;
    }
    if (AUDIO_EXTS.includes(ext)) {
      return FileKind.AUDIO;
    }
    return FileKind.OTHER;
  }

  /**
   * 列出下载目录里的文件（最新修改在前）。
   * r261：同时列公共下载目录与沙箱下载目录并合并——下载默认落沙箱
   * （公共目录未确立时走 MediaHelper.downloadDirForDownload 的沙箱保底），
   * 只列公共目录会让已下载好的文件在文件页看不见。
   * 同名文件（沙箱本体 + 公共导出副本）只显示一条，优先用公共目录的副本。
   * 无 context 或沙箱目录拿不到时按原行为只列公共目录，不崩溃。
   * r264：递归进子目录（保持文件夹结构下载会把文件放进子文件夹，不递归就看不见）；
   * 排除应用自己的日志导出文件 onedm-log-*.txt（诊断文件，不是下载）。
   * r291：真机上首页有 3 个已完成任务、文件页却 0 个——公共目录原始路径在手机上
   * 只有选择器 URI 授权，listFile 很可能被拒且旧代码静默吞错。本版加任务记录兜底
   * （collectFromTasks，见下）+ 全程诊断日志；根因属假设，待真机验证。
   */
  static async listDownloadDir(context?: common.Context): Promise<ListedFile[]> {
    const dirs: string[] = [];
    // 公共目录（导出副本）放前面：同名时优先用它
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length > 0) {
      dirs.push(pub);
    }
    // 沙箱下载目录（下载默认落点）
    if (context) {
      try {
        const sandbox: string = MediaHelper.sandboxDownloadDir(context);
        if (sandbox.length > 0 && sandbox !== pub) {
          dirs.push(sandbox);
        }
      } catch (e) {
        // 沙箱目录拿不到就只列公共目录
      }
    }
    const out: ListedFile[] = [];
    const seen: Set<string> = new Set<string>();
    // r291 诊断：记录每个根目录的扫描结果——公共目录在真机上是选择器 URI 授权，
    // 原始路径 listFile 可能被系统拒绝（见 PublicDownloadDir 头注 r170–r173），
    // 以前 collectDir 把错误全吞了，文件页只会显示 0 个、无从定位
    logInfo(`FileLister: 待扫描目录 ${JSON.stringify(dirs)}`);
    for (const dir of dirs) {
      const before: number = out.length;
      await FileLister.collectDir(dir, dir, out, seen, 0);
      logInfo(`FileLister: 目录 ${dir} 扫到 ${out.length - before} 个文件`);
    }
    const scanned: number = out.length;
    const taskAdded: number = await FileLister.collectFromTasks(out, seen);
    logInfo(`FileLister: 目录扫描 ${scanned} 个，任务记录补入 ${taskAdded} 个，合计 ${out.length} 个`);
    out.sort((a: ListedFile, b: ListedFile) => b.mtime - a.mtime);
    return out;
  }

  /**
   * r291：任务记录兜底。目录扫描在真机上可能整体落空（公共目录原始路径无授权时
   * listFile 直接失败、错误又被吞），但引擎的任务记录里有每个已下载文件的确切
   * filePath——逐个 stat，真实存在的文件补进列表，不论它落在哪个目录。
   * 去重与目录扫描同一口径：路径已收录的跳过；文件名（小写）已见的跳过
   * （保持“公共目录副本优先”的既有语义）；应用自己的日志导出文件同样排除。
   * 返回补入的条数。
   */
  private static async collectFromTasks(out: ListedFile[], seen: Set<string>): Promise<number> {
    let added: number = 0;
    let tasks: DownloadTaskInfo[];
    try {
      tasks = DownloadEngine.getInstance().getAllTasks();
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      logWarn(`FileLister: 读任务记录失败 code=${be.code} message=${be.message}`);
      return 0;
    }
    const paths: Set<string> = new Set<string>();
    for (const f of out) {
      paths.add(f.path);
    }
    for (const t of tasks) {
      if (!t.filePath || t.filePath.length === 0) {
        continue;
      }
      if (paths.has(t.filePath)) {
        continue;
      }
      let st: fs.Stat;
      try {
        st = await fs.stat(t.filePath);
      } catch (e) {
        continue;
      }
      if (!st.isFile()) {
        continue;
      }
      const name: string = t.fileName.length > 0
        ? t.fileName
        : t.filePath.substring(t.filePath.lastIndexOf('/') + 1);
      const lower: string = name.toLowerCase();
      if (lower.startsWith('onedm-log-') && lower.endsWith('.txt')) {
        continue;
      }
      if (seen.has(lower)) {
        continue;
      }
      seen.add(lower);
      paths.add(t.filePath);
      const listed: ListedFile = new ListedFile(name, t.filePath, st.size, st.mtime * 1000);
      // r491：任务兜底补入的文件若正处在分类子文件夹里，同样标出归属
      const parentName: string = t.filePath.substring(0, t.filePath.lastIndexOf('/'));
      const folderName: string = parentName.substring(parentName.lastIndexOf('/') + 1);
      if (FILE_CATEGORIES.includes(folderName)) {
        listed.folderLabel = folderName;
      }
      out.push(listed);
      added++;
    }
    return added;
  }

  /** 递归列一个目录：文件进列表，子目录递归（跳过隐藏目录）；单个失败只跳过该项。
   * r491：root 为本次扫描的根目录，子文件夹里的文件据此算 folderLabel */
  private static async collectDir(dir: string, root: string, out: ListedFile[], seen: Set<string>, depth: number): Promise<void> {
    // 递归深度上限，防止符号链接循环
    if (depth > 8) {
      return;
    }
    let names: string[];
    try {
      names = await fs.listFile(dir);
    } catch (e) {
      // r291 诊断：以前这里静默返回，公共目录无授权时整个列表为空也看不出原因；
      // 记下错误码/信息，导出运行日志即可定位（行为不变，仍只跳过该目录）
      const be: BusinessError = e as BusinessError;
      logWarn(`FileLister: listFile 失败 dir=${dir} depth=${depth} code=${be.code} message=${be.message}`);
      return;
    }
    for (const name of names) {
      // 跳过隐藏项（. 开头）
      if (name.startsWith('.')) {
        continue;
      }
      const path: string = `${dir}/${name}`;
      let st: fs.Stat;
      try {
        st = await fs.stat(path);
      } catch (e) {
        continue;
      }
      if (st.isDirectory()) {
        await FileLister.collectDir(path, root, out, seen, depth + 1);
        continue;
      }
      if (!st.isFile()) {
        continue;
      }
      // 排除应用自己的日志导出文件（诊断文件，不是下载）
      const lower: string = name.toLowerCase();
      if (lower.startsWith('onedm-log-') && lower.endsWith('.txt')) {
        continue;
      }
      if (seen.has(lower)) {
        continue;
      }
      seen.add(lower);
      const listed: ListedFile = new ListedFile(name, path, st.size, st.mtime * 1000);
      // r491：不在根目录直下时标出相对子文件夹（如「视频」），文件页小字展示
      if (dir !== root && dir.startsWith(root + '/')) {
        listed.folderLabel = dir.substring(root.length + 1);
      }
      out.push(listed);
    }
  }

  /** 按筛选统计数量 */
  static countByKind(files: ListedFile[]): FileKindCounts {
    const c: FileKindCounts = { all: files.length, video: 0, photo: 0, audio: 0 };
    for (const f of files) {
      if (f.kind === FileKind.VIDEO) {
        c.video++;
      } else if (f.kind === FileKind.PHOTO) {
        c.photo++;
      } else if (f.kind === FileKind.AUDIO) {
        c.audio++;
      }
    }
    return c;
  }

  /** 按筛选过滤 */
  static filter(files: ListedFile[], kind: string, keyword: string): ListedFile[] {
    const kw: string = keyword.trim().toLowerCase();
    return files.filter((f: ListedFile) => {
      if (kind === 'video' && f.kind !== FileKind.VIDEO) {
        return false;
      }
      if (kind === 'photo' && f.kind !== FileKind.PHOTO) {
        return false;
      }
      if (kind === 'audio' && f.kind !== FileKind.AUDIO) {
        return false;
      }
      if (kw.length > 0 && !f.name.toLowerCase().includes(kw)) {
        return false;
      }
      return true;
    });
  }

  /** 按扩展名猜内容类型（下载配置弹窗用） */
  static contentTypeOf(ext: string): string {
    const kind: FileKind = FileLister.kindOf(ext);
    if (kind === FileKind.VIDEO) {
      return ext === 'mkv' ? 'video/x-matroska' : (ext === 'webm' ? 'video/webm' : 'video/mp4');
    }
    if (kind === FileKind.PHOTO) {
      return ext === 'png' ? 'image/png' : (ext === 'gif' ? 'image/gif' : 'image/jpeg');
    }
    if (kind === FileKind.AUDIO) {
      return ext === 'm4a' ? 'audio/mp4' : 'audio/mpeg';
    }
    return 'application/octet-stream';
  }
}
