/**
 * 公共“下载”目录访问（原创实现，做法参考华为官方文档与 hlib 开源项目的真机验证）
 *
 * 背景：手机上 Environment.getUserDownloadDir() 会报 801（FolderObtain 能力不支持），
 * 直接拿系统下载目录这条路在手机上走不通（3.1.16 的导出和设置切换在真机上都卡在这里）。
 * 所以手机走另一条路：DocumentViewPicker 的 DOWNLOAD 模式——无弹窗，自动落到 下载/<应用名>/，
 * 直接返回目录 URI；r173：目录 URI 只当 DEFAULT 模式 save 的默认保存位置
 * （defaultFilePathUri），不要再拿它拼文件 URI、也不要按原始路径读写——拼接后
 * 的 URI 默认未授权（13900001）。
 * 平板 / 2in1 有 FolderObtain 能力，走 Environment.getUserDownloadDir() 静默路线。
 *
 * r170 更正（核查结论，见 CHANGELOG r170 小节）：手机上不要再对这个 URI 调
 * fileShare.persistPermission / activatePermission——华为官方文档《保存用户文件》明确写了：
 * 选择器返回的 URI 权限是临时的（应用退出即失效），“持久化仅 2in1 设备可用”。
 * 所以手机上 persist 必报 Operation not permitted（13900001）、activate 也必失败；
 * r166 把“新取 URI 必须先激活”当成硬条件，等于把本会话内唯一可用的临时授权也拦掉了，
 * 下载/导出从此全堵死。正确做法：新取的 URI 直接用（本会话临时授权一直有效），
 * 每启动一次重新取一次（静默，无弹窗）；跨启动不缓存 URI（缓存下来也没用）。
 * r171 更正（用户日志 2026-11-23 14:54）：r170 的“本会话内复用”也错了——DOWNLOAD
 * 模式 URI 的临时授权不能跨多次写复用：第一次导出成功，紧接着两次导出就报
 * Operation not permitted（单次有效，或有效期极短）。正确做法：每次操作都新取
 * 一个 URI 再写；写失败时新取一次再试一次。cachedDir 只保留“最近一次取到的路径”
 * 供 resolveDir() 同步返回，调用方不要把它当成还有效的授权。
 * 另：READ_WRITE_DOWNLOAD_DIRECTORY 本身是普通级 user_grant 权限（三方应用能申请），
 * 但它只解决 201（权限校验），解决不了 801（能力不支持）——手机上就算拿到权限，
 * getUserDownloadDir() 还是报 801，所以这条路同样走不通。
 * r172 更正（用户日志 2026-11-23 15:02）：r171 的“每次新取 URI + 失败再新取
 * 一次重试”还是报 Operation not permitted——因为 exportToPublicDir 仍用
 * copyFileSync 往原始路径拷；选择器的授权只认 URI，不认原始路径（r168 的保存
 * 选择器导出已经证明过这一点）。14:53:58 那次成功只是授权恰好还覆盖着原始
 * 路径，撞上了，不是常态。本版：导出拿目录 URI 拼文件 URI、fs.open(URI) 异步
 * 分块写（新增 ensurePublicDirUri）；原始路径只用来显示与同步返回，不再用来写。
 * r173 更正（用户贴的分析 + 官方文档核查结论）：r172 的“目录 URI + '/'
 * + 文件名拼文件 URI”也不对——华为官方《File URI Specifications》明确写了
 * “系统不能保证应用自行拼接的 URI 可用”，拼接后的 URI 默认未授权，正是
 * 13900001 的典型触发场景。本版：导出先 DOWNLOAD 模式静默取文件夹 URI（只
 * 当默认保存位置），再用 DEFAULT 模式 save 预置 defaultFilePathUri + 文件名，
 * 拿系统签发的文件 URI 再用 fs.open(URI) 异步分块写；不要再对 URI 做拼接。
 */
import picker from '@ohos.file.picker';
import fileUri from '@ohos.file.fileuri';
import fileShare from '@ohos.fileshare';
import environment from '@ohos.file.environment';
import abilityAccessCtrl from '@ohos.abilityAccessCtrl';
import common from '@ohos.app.ability.common';
import preferences from '@ohos.data.preferences';
import { logWarn } from '../utils/Logger';

const RW: number = fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE;
const PREFS_NAME: string = 'onedm_lite_publicdir';
const KEY_URI: string = 'public_download_uri';
const KEY_DIR: string = 'public_download_dir';

export class PublicDownloadDir {
  // r171：cachedDir/cachedUri 只保留“最近一次取到的路径/URI”供 resolveDir() 同步返回；
  // 不要把它当成还有效的授权——DOWNLOAD 模式 URI 的临时授权不能跨多次写复用，
  // 每次操作都要重新取（见 ensurePhoneDirPath）。
  private static cachedDir: string = '';
  private static cachedUri: string = '';

  /** 平板 / 2in1 静默路线是否可用（syscap FolderObtain） */
  static isTabletSilent(): boolean {
    try {
      return canIUse('SystemCapability.FileManagement.File.Environment.FolderObtain');
    } catch (e) {
      return false;
    }
  }

  /** 手机端（无 FolderObtain）须经 DocumentViewPicker DOWNLOAD 模式获取公共目录 */
  static needsPicker(): boolean {
    return !PublicDownloadDir.isTabletSilent();
  }

  /** fileShare 持久化授权能力是否可用（syscap FolderAuthorization） */
  static isPersistSupported(): boolean {
    try {
      return canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization');
    } catch (e) {
      return false;
    }
  }

  /** 启动时调用：读缓存并激活已持久化的授权（best-effort，内部已吞错） */
  static async init(context: common.Context): Promise<void> {
    // r171：新进程 = 新会话，旧的临时授权已随上次退出失效；这里只清掉
    // r164–r169 留下的旧缓存（见下面 activate 失败分支）。
    try {
      const prefs = preferences.getPreferencesSync(context, { name: PREFS_NAME });
      const uri = await prefs.get(KEY_URI, '');
      const dir = await prefs.get(KEY_DIR, '');
      PublicDownloadDir.cachedUri = typeof uri === 'string' ? uri : '';
      PublicDownloadDir.cachedDir = typeof dir === 'string' ? dir : '';
      if (PublicDownloadDir.cachedUri.length > 0) {
        const ok: boolean = await PublicDownloadDir.activate(PublicDownloadDir.cachedUri);
        if (!ok) {
          // 授权失效（覆盖安装 / 清数据 / 目录被删 / 系统不允许复用这个 URI）：
          // 直接清掉缓存，下次导出时重新取一次目录。以前只打一行 W、什么都不清，
          // 于是每次启动都 W 一遍，导出时还拿着失效 URI 白试。
          await PublicDownloadDir.clearCache(context);
          logWarn('公共下载目录授权已失效，已清除缓存；下次下载/导出时会重新获取');
        }
      }
    } catch (e) {
      logWarn(`公共下载目录初始化失败: ${(e as Error).message}`);
    }
  }

  /** 清掉持久化的目录缓存（授权失效时用） */
  private static async clearCache(context: common.Context): Promise<void> {
    PublicDownloadDir.cachedUri = '';
    PublicDownloadDir.cachedDir = '';
    try {
      const prefs = preferences.getPreferencesSync(context, { name: PREFS_NAME });
      await prefs.put(KEY_URI, '');
      await prefs.put(KEY_DIR, '');
      await prefs.flush();
    } catch (e) {
      logWarn(`清除公共目录缓存失败: ${(e as Error).message}`);
    }
  }

  /**
   * 同步返回当前已确立的公共下载目录原始路径；未确立返回 ''。不弹 UI。
   * 平板：实时由 Environment 解析；手机：返回缓存的选择器目录路径。
   */
  static resolveDir(): string {
    if (!PublicDownloadDir.isTabletSilent()) {
      return PublicDownloadDir.cachedDir;
    }
    try {
      const base: string = environment.getUserDownloadDir();
      return base ?? '';
    } catch (e) {
      return '';
    }
  }

  /**
   * 确保拿到一个可写的公共下载目录原始路径；失败 / 取消返回 ''。
   * 须在用户操作时机调用（导出、切换下载位置）。
   * 平板：申请权限 → Environment 路径；手机：每次 DOWNLOAD 模式新取目录
   * 并直接用（临时授权，不激活、不持久化；r171：不再会话内复用）。
   */
  static async ensurePublicDirPath(context: common.UIAbilityContext): Promise<string> {
    if (PublicDownloadDir.isTabletSilent()) {
      const granted: boolean = await PublicDownloadDir.requestDownloadPerm(context);
      return granted ? PublicDownloadDir.resolveDir() : '';
    }
    return await PublicDownloadDir.ensurePhoneDirPath(context);
  }

  /**
   * 确保拿到一个可写的公共下载目录 URI；失败 / 取消返回 ''。
   * 须在用户操作时机调用（导出）。
   * 手机：每次 DOWNLOAD 模式新取目录 URI（临时授权，不激活、不持久化；
   * r173：文件夹 URI 只当 DEFAULT 模式 save 的默认保存位置
   * （defaultFilePathUri），不要拿它拼文件 URI——拼接后的 URI 默认未授权，
   * 正是 13900001 的典型触发场景）。
   * 平板：没有选择器 URI，返回 ''，调用方走原始路径拷文件（平板是真实权限）。
   */
  static async ensurePublicDirUri(context: common.UIAbilityContext): Promise<string> {
    if (PublicDownloadDir.isTabletSilent()) {
      return '';
    }
    const dirUri: string = await PublicDownloadDir.pickDownloadDirUri(context);
    if (dirUri.length === 0) {
      return '';
    }
    PublicDownloadDir.cachedUri = dirUri;
    const dirPath: string = PublicDownloadDir.uriToPath(dirUri);
    if (dirPath.length > 0) {
      PublicDownloadDir.cachedDir = dirPath;
    }
    return dirUri;
  }

  /** 平板：申请下载目录读写权限（已授权不再弹窗） */
  private static async requestDownloadPerm(context: common.UIAbilityContext): Promise<boolean> {
    try {
      const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const res = await atm.requestPermissionsFromUser(context, ['ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY']);
      return res.authResults.length > 0 && res.authResults[0] === 0;
    } catch (e) {
      logWarn(`申请下载目录权限失败: ${(e as Error).message}`);
      return false;
    }
  }

  /**
   * 手机：每次 DOWNLOAD 模式新取目录并直接用，返回目录原始路径。
   * r170：不再要求新取的 URI 先激活、不再调 persist——手机上 persist 必报
   * Operation not permitted、activate 也必失败（华为文档：持久化仅 2in1 设备可用）；
   * r166 把激活当成硬条件，等于把本会话内唯一可用的临时授权也拦掉了。
   * r171：也不要会话内复用——DOWNLOAD 模式 URI 的临时授权不能跨多次写复用
   * （用户日志 2026-11-23 14:54：第一次导出成功，紧接着两次导出报
   * Operation not permitted；单次有效，或有效期极短）。所以每次需要公共目录
   * 时都重新取一个 URI，转路径后立即用；cachedDir 只记最近一次取到的路径，
   * 供 resolveDir() 同步返回。DOWNLOAD 模式取目录无弹窗（r164–r170 各轮日志：
   * 多次 ensure 调用均未见用户侧弹窗，只有保存选择器那次是用户主动取消），
   * 每次新取开销小，是正确做法。
   */
  private static async ensurePhoneDirPath(context: common.UIAbilityContext): Promise<string> {
    // DOWNLOAD 模式取目录 URI（无弹窗，返回 Download/<应用名>/ 的 URI）。
    const dirUri: string = await PublicDownloadDir.pickDownloadDirUri(context);
    if (dirUri.length === 0) {
      return '';
    }
    // 新取的 URI 自带临时读写授权，直接按原始路径用，不激活、不持久化。
    const dirPath: string = PublicDownloadDir.uriToPath(dirUri);
    if (dirPath.length === 0) {
      return '';
    }
    PublicDownloadDir.cachedUri = dirUri;
    PublicDownloadDir.cachedDir = dirPath;
    return dirPath;
  }

  /** DOWNLOAD 模式：返回 下载/<应用名> 目录 URI（无弹窗）；失败 / 取消返回 '' */
  private static async pickDownloadDirUri(context: common.UIAbilityContext): Promise<string> {
    try {
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
      const vp: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await vp.save(opts);
      return uris !== null && uris !== undefined && uris.length > 0 ? uris[0] : '';
    } catch (e) {
      logWarn(`DOWNLOAD 模式取目录失败: ${(e as Error).message}`);
      return '';
    }
  }

  private static uriToPath(uri: string): string {
    try {
      return new fileUri.FileUri(uri).path;
    } catch (e) {
      logWarn(`URI 转路径失败: ${(e as Error).message}`);
      return '';
    }
  }

  private static async activate(uri: string): Promise<boolean> {
    // r170：只剩 init() 在调（清理 r164–r169 留下的旧缓存：激活失败即清掉）。
    // 手机上不要再对新取的 URI 调它——持久化仅 2in1 设备可用，手机上必失败。
    if (!PublicDownloadDir.isPersistSupported()) {
      return false;
    }
    try {
      const policy: fileShare.PolicyInfo = { uri: uri, operationMode: RW };
      await fileShare.activatePermission([policy]);
      return true;
    } catch (e) {
      // 这里不直接打日志：调用方知道自己是在“启动复用”还是“导出前复用”，
      // 由它们决定说人话的提示，避免同一次失败打两条 W。
      return false;
    }
  }

  // r170：saveCache 已删——手机上临时授权随应用退出失效，跨启动缓存 URI 没用，
  // 不再往 preferences 里写；init() 只负责清掉 r164–r169 留下的旧缓存。
}
