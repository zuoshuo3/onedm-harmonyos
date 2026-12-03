# OneDM

**鸿蒙原生下载管理器** —— 为 HarmonyOS 打造的多线程下载工具，支持分段加速、HLS 流媒体下载与浏览器嗅探抓取。

当前版本：**3.1.404**（versionCode 404）
运行平台：HarmonyOS NEXT（API 26），手机 / 平板

---

## 这是什么

OneDM 是一款完全用鸿蒙原生技术（ArkTS）开发的下载管理器。它把桌面级下载引擎带到了手机上：普通直链走多线程分段下载，HLS 流媒体自动抓取分片并合成为 MP4，刷网页时嗅探到的视频可以直接抓下来，再加上抖音、小红书、YouTube 的分享链接解析——日常在手机上想保存的内容，基本都能在一个应用里下完。

## 核心功能

### 下载引擎
- **多线程分段下载**：基于 aria2 引擎，单任务 16 线程分段、16 连接并发，断点续传
- **HLS 流媒体下载**：m3u8 分片批量下载，签名链接过期自动重新抓取；下载完成自动用 FFmpeg 无损合成为 MP4（.ts 转封装可开关）
- **限速**：全局限速与单任务限速，可按需让路给其他网络活动
- **定时下载**：给任务设定启动时间，到点自动开下
- **按类型自动分类**：下载完成后按扩展名自动归入视频 / 图片 / 音频 / 文档 / 压缩包文件夹（可开关）
- **下载方式齐全**：URL 直链、M3U8 链接、FTP 下载、系统分享菜单「分享到 OneDM」

### 浏览器与嗅探
- **内置浏览器**：多页签浏览，边看边嗅探页面中的视频资源，一键抓取当前页面的可下载内容
- **抓取弹窗按时长与画质智能排序**，主视频自动标 ★
- 广告拦截、站点独立设置、书签与历史、保存的密码管理

### 平台解析
- **抖音**：分享口令粘贴即解析，视频去水印下载；图文作品取无水印原图，自动转 JPEG 并登记进相册
- **小红书 / YouTube**：分享链接解析出可下载的清晰度候选
- 解析失败的 HLS 任务支持一键重抓新链接继续下载

### 文件管理
- 沙箱与公共下载目录统一浏览，下载完成的图片、视频自动登记进系统相册
- **文件 MD5 校验**：下载后可与期望值比对，确认文件完整
- **ZIP 自动解压**：下载完成自动解压到同目录，解压前校验路径安全（可开关）
- 多选批量操作、滑动手势连选、文件分享与打开方式

## 界面与体验

- 首页 / 文件 / 浏览 / 设置四页签，全应用统一的**沉浸光感材质**：标题栏渐变模糊、悬浮按钮与底栏采用系统材质，滑动时带光效（浅色模式蓝色、深色模式白色）
- 深色模式完整适配，材质、多选条、弹窗全线跟随系统外观
- 无返回按钮设计：所有页面侧滑返回，多选、弹窗的手势逻辑全局一致
- 下载进度实时刷新：速度、剩余量、状态在卡片上一眼可见

## 技术方案

- **语言与框架**：ArkTS + ArkUI，HDS 导航与页签组件，系统材质（uiMaterial / hdsMaterial）
- **下载核心**：aria2（GPL-2.0-or-later）静态链接，FFmpeg 7.1.1（LGPL 裁剪版）做流复制重封装
- **零第三方依赖**：除上述开源引擎外，全部功能由鸿蒙系统 Kit 与自研代码实现

## 版本

- 当前正式版：**3.1.404**，更新日志见 `OneDM-3.1.404-更新日志.md`
- 安装包为未签名 HAP，需自备签名安装

## 许可

OneDM 本体供个人使用。内嵌的开源组件遵循各自许可证：aria2 为 GPL-2.0-or-later，FFmpeg 为 LGPL，应用内「设置 → 关于 → 开源许可」页有完整清单。


| 功能 | 状态 | 说明 |
|---|---|---|
| 多线程分段下载 | ✅ | Range 分段 + 断点续传；**每段严格校验长度与区间**，不再静默产出坏文件 |
| 任务排队 | ✅ | 同时下载任务数可配（1–5，默认 3），其余排队 |
| HLS（m3u8）下载 | ✅ | 主列表自动选最高码率；AES-128 解密合并；仅 TS 分片 |
| 仅 Wi-Fi / 全局限速 / 按站点限速 | ✅ | 限速为**全局令牌桶**（多任务共享一份额度） |
| 浏览器 + 视频嗅探 | ✅ | Web 组件 + XHR/fetch 注入 + `onInterceptRequest` 网络层兜底 |
| 抓取本页链接 | ✅ | 静态解析 href/src + 合并嗅探结果；批量入队自动排队 |
| 书签 / 历史 / 快捷方式 / 已捕获链接 / 站点设置 / 手动过滤规则 | ✅ | 本地存储（preferences / relationalStore） |
| 密码保存与自动填充 | ✅ | AES-128-CBC 加密存储（密钥与密文同库，见“已知限制”） |
| 广告拦截（域名级） | ✅ | 内置规则集 + 自定义 + 规则源订阅 + 白名单 |
| 下载通知（进度/完成/失败） | ✅ | `notificationManager` + 首次启动申请授权 |
| 定时下载 | ✅ | 60 秒轮询（仅前台/启动时），不会重复触发 |
| 转 MP4 / 提取音频 | ⚠️ | 用系统 `AVTranscoder` 重编码（非无损重封装），画质取决于码率 |
| Google Drive 浏览下载 | ⚠️ | 基础 OAuth + 文件列表；token 目前明文存 preferences |
| BitTorrent / FFmpeg / 开机自启 / 快捷设置磁贴 | ❌ | 鸿蒙无对应能力或代价过大 |
| 跨应用悬浮按钮 | ❌ | 已移除（依赖 system_basic 的 `SYSTEM_FLOAT_WINDOW`，三方应用拿不到） |
| 应用内代理设置 | ❌ | 已移除（鸿蒙不允许按应用设 HTTP 代理；Web 与下载都跟随系统代理） |

## 工程结构

```
harmony-1dm-lite-3.1.80/
├── AppScope/                         # 应用级配置与图标
├── entry/src/main/
│   ├── module.json5                  # Ability、权限、页面路由
│   ├── ets/
│   │   ├── entryability/EntryAbility.ets
│   │   ├── models/DownloadTask.ets   # 任务/分段模型
│   │   ├── services/                 # 31 个服务：引擎/HLS/持久化/设置/通知/目录授权…
│   │   ├── pages/                    # 17 个页面
│   │   └── utils/                    # HttpClient / UrlUtils / Logger
│   └── resources/base/               # 字符串、颜色、图标、main_pages.json
├── ARCHITECTURE.md                    # 模块职责、状态机、表结构、注入脚本说明
├── CHANGELOG-3.1.80.md                # 本次修复清单（对应评审 24 条）
└── README.md
```

## 构建

1. DevEco Studio 26.0.0 Release（26.0.0.821）或兼容版本，SDK 26.0.0.105，Node.js 24.x。
2. `File → Open` 选择本目录，等待 hvigor 同步完成。
3. 连接鸿蒙 7.0 真机（推荐）或 API 26 模拟器，配置签名后 Run。
4. 首次启动会请求通知授权；拒绝不影响下载，只是没有通知。

> 命令行构建说明：根 `oh-package.json5` 里声明的 `@ohos/hvigor@6.26.4` 不在公共 registry，
> 若在纯命令行环境构建，需先把 DevEco/CLT 自带的 hvigor 6.26.4 链接进 `node_modules/@ohos/`，
> 再执行 `hvigorw assembleHap -p product=default -p buildMode=debug`。IDE 内打开无需手工处理。

## 权限（`entry/src/main/module.json5`）

| 权限 | 用途 | 级别 |
|---|---|---|
| `ohos.permission.INTERNET` | 下载与浏览 | normal |
| `ohos.permission.GET_NETWORK_INFO` | 仅 Wi-Fi 判断 | normal |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | 后台继续下载（dataTransfer 常驻） | normal |
| `ohos.permission.VIBRATE` | 预留（通知振动由系统控制） | normal |
| `ohos.permission.FILE_ACCESS_PERSIST` | 持久化公共目录授权 | normal |

手机端保存到公共目录走 `DocumentViewPicker`（DOWNLOAD 模式）+ `fileShare.persistPermission`，
不依赖 `READ_WRITE_DOWNLOAD_DIRECTORY`。

## 已知限制（务必先读）

1. **HLS 续传只续“同一份清单”**：清单指纹（分片数 + 首/尾分片地址 + 密钥/初始化分片地址）没变才续传，
   变了就整任务重下（避免把另一条流的分片拼进旧文件）。指纹是简单哈希，只用于“是不是同一份清单”，
   不做安全用途。
2. **不可续传的链接走单次整文件拉取**：内存占用与文件大小相当。生产环境建议改 `@ohos.request`。
3. **暂停在当前分段完成后生效**：分段粒度 4 MB（开启限速时自动缩小到 256 KB 起，暂停更快）。
4. **仅支持 TS 分片的 HLS**：fMP4（`#EXT-X-MAP`）、`#EXT-X-BYTERANGE`、`SAMPLE-AES` 会**明确报错**而不是静默产出坏文件。
5. **密码库与 Drive token 的存储强度不足**：AES 密钥与密文存在同一个 preferences 文件里，token 明文。
   建议后续迁移到 HUKS / Asset Store Kit（见 CHANGELOG 的“未完成项”）。
6. **`@ohos.router` 已废弃**（17 处）：目前仅告警，建议后续迁移到 `Navigation` + `NavPathStack`。
7. **视频嗅探需逐站调试**：ArkWeb 内核各版本行为有差异，站点反嗅探升级会导致捕获失效。
8. **合规提示**：下载器 + 嗅探类应用上架审核较严，请按华为应用市场规范调整功能描述，不要使用原 1DM 的图标与名称。
