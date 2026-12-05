# OneDM Lite 3.1.405（HarmonyOS / API 26）

OneDM Lite 是 1DM+ 在 HarmonyOS（API 26）上的原生实现，一个下载器优先的下载管理器：多线程分段下载与 HLS 下载、FTP 下载、内置浏览器与媒体嗅探、抖音 / 小红书 / YouTube / 推特等平台解析。当前版本 **3.1.405**；各版本的更新内容见仓库内的更新日志——最新的是 `CHANGELOG-3.1.405.md`，往前依次是 `CHANGELOG-3.1.404.md`、`CHANGELOG-3.1.403.md`、`CHANGELOG-3.1.402.md`、`CHANGELOG-3.1.401.md`，3.1.400 及更早版本见 `CHANGELOG-3.1.400.md` 等文件。
3.1.80 基于 3.1.79 源码做了**可靠性修复**（详见 `CHANGELOG-3.1.80.md`），
并把 README、`ARCHITECTURE.md` 与代码对齐（3.1.79 的 README 与实际代码差异很大）。

## 功能范围（与代码一致）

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
