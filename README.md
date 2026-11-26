# 1DM+ HarmonyOS

一个运行在 HarmonyOS NEXT 上的下载管理器 + 内置浏览器应用，1DM+ 风格的精简移植版。

- **版本**：3.1.80（versionCode 335，内部版本 r376）
- **包名**：`com.example.onedm.lite`
- **平台**：HarmonyOS 7.0 / API 26（在 HUAWEI Mate 80 Pro 上开发与验证）
- **语言与框架**：ArkTS + ArkUI 声明式 UI，原生 C++（NAPI）下载核心

## 项目介绍

1DM+ HarmonyOS 把移动端经典下载工具 1DM+ 的核心工作流搬到了 HarmonyOS NEXT：粘贴链接或在内置浏览器里浏览网页，嗅探到视频/文件后一键抓取，用多线程引擎高速下载到手机公共下载目录，并可直接在应用内播放、查看与管理。界面使用华为 HDS 原生组件与系统沉浸光感材质，贴近系统应用的观感。

## 功能特性

- **多线程下载**：基于 libaria2 的下载引擎，支持分段并行、断点续传、任务排队与限速；任务卡实时显示总大小、下载速度与剩余时间。
- **HLS 下载**：m3u8 解析与分片下载，下完自动用 FFmpeg 流复制重封装为 MP4（无重编码，不损画质）。
- **FTP 下载**：支持 `ftp://` 直链下载（凭据在日志与界面中脱敏显示）。
- **内置浏览器**：多标签、书签/历史、广告拦截、站点独立设置（UA、桌面模式、广告拦截三态等）、安全 DNS（DoH）、地址栏可切换至底部。
- **视频嗅探抓取**：浏览网页时自动嗅探页面中的视频/音频资源，主视频智能标注，一键入队下载。
- **分享解析**：粘贴抖音 / 小红书 / YouTube 分享链接，在应用内解析出直链并下载；抖音图文可走无水印原图通道（失败时自动回退），图片自动纠正扩展名、WebP 转 JPEG 并登记进系统相册。
- **字幕下载**：YouTube 解析结果可选取字幕轨道，下载并转换为 SRT 保存。
- **文件管理**：文件页汇总沙箱与公共下载目录，支持打开、分享、另存为、详情、删除（可同步删除相册副本），左滑快捷操作与多选批量处理。
- **内置播放器 / 图片查看器**：视频播放器支持手势快进快退、倍速、锁定、横竖屏旋转与播放队列；图片查看器支持滑动翻页、双指缩放与双击放大。
- **沉浸光感界面**：标题栏与底栏使用系统沉浸光感材质（uiMaterial）；支持深色模式，以及跟随环境光自动切换深 / 浅色。
- **Google Drive 浏览下载**：用户自备 OAuth Client ID（PKCE 授权码流程）后可浏览 Drive 文件夹并下载。

## 技术方案

### UI 层：ArkTS + ArkUI + HDS

- 全部界面用 ArkTS + ArkUI 声明式语法编写，页面与组件位于 `entry/src/main/ets/`。
- 大量使用华为 HDS 设计系统组件（`@kit.UIDesignKit`）：`HdsNavigation`、`HdsTabs`、`HdsActionBar` 等，以及官方 HM Symbol 填充图标。
- **沉浸光感材质**：使用 `uiMaterial` 系统材质。该材质只在系统宿主面上生效——本应用把首页标题区（标题行 + 分段切换）托管进 `NavDestination` 的标题栏、底栏使用 `HdsTabs` 承载，从而获得真实的系统级沉浸光感；普通内容区则用模糊玻璃近似（`Theme.material()`）。

### 导航架构

- 单 `HdsNavigation` + `NavPathStack`（封装为 `NavStore` 服务）：首页是预置在栈底的 `NavDestination`，其内容是四页签 `HdsTabs`（首页 / 文件 / 浏览 / 设置）；其余 20 多个页面（设置子页、播放器、图片查看器、日志、关于等）以目标页形式压栈，标题栏样式在壳层集中配置。
- 全局手势返回：无可见返回按钮，子菜单与多选状态由 `onBackPressed` 逐级消费，栈底返回直接退出应用。

### 下载引擎：C++ NAPI 桥接 libaria2

- `entry/src/main/cpp/aria2_bridge.cpp` 把 libaria2 封装为同步单文件下载模型（互斥锁串行化），经 NAPI 暴露给 ArkTS 层（`services/Aria2Bridge.ets`）；下载进度约每 200ms 回调一次，引擎层节流后推送 UI。
- HTTP/HTTPS/FTP 任务统一走 aria2（失败时自动回退原有流程）；HLS 走自研分片下载器。aria2 参数沿用实测稳定配置（16 线程、最小分片 20MB、单服务器 16 连接、超时 60s、重试 5 次等），可在「设置 → Aria2 配置」中调整。

### 媒体处理：FFmpeg 静态链接

- FFmpeg 7.1.1 静态链接进原生层（`cpp/ffmpeg_bridge.cpp`），NAPI 表面只做**流复制重封装**（如 .ts → .mp4），不做解码/重编码，因此转封装速度快且无画质损失。

### 浏览器与解析

- 浏览器基于 ArkUI `Web` 组件：资源嗅探通过注入脚本 + 网络拦截收集页面媒体资源，并从 DOM 中提取带签名的视频直链。
- 分享解析使用一个常驻隐藏的 Web 实例加载分享页，从 DOM 与页面数据中提取直链（抖音图文另走零签名详情接口换取无水印原图，失败静默回退）；YouTube 解析走 youtubei 接口取直链与字幕轨道。

### 存储与落盘

- 下载文件经 `DocumentViewPicker` 落盘到公共目录 `Download/com.example.onedm.lite`；图片/视频完成后由 `MediaHelper` 登记进系统相册，并维护「源文件 → 相册资产」映射以支持同步删除。
- 设置项由 `SettingsStore` 统一持久化（preferences），主题、沉浸光感、环境光传感等全局状态经服务层（`Theme`、`Immersive`、`LightSensor`）分发。

## 目录结构

```
onedm-harmonyos/
├── AppScope/                  # 应用级配置（包名、版本、图标）
├── entry/                     # 主模块
│   └── src/main/
│       ├── cpp/               # C++ 原生层：aria2 / FFmpeg 的 NAPI 桥与预置静态库
│       ├── ets/
│       │   ├── pages/         # 页面：浏览器、设置、视频播放器、图片查看器等
│       │   ├── components/    # 通用组件与弹窗（任务对话框、分享解析等）
│       │   ├── services/      # 服务层：下载引擎、解析、存储、主题、相册等
│       │   ├── models/        # 数据模型
│       │   └── utils/         # 工具函数
│       └── resources/         # 字符串、媒体等资源
├── ARCHITECTURE.md            # 架构说明
├── CHANGELOG-3.1.80.md        # 3.1.80 变更记录
├── build-profile.json5        # 构建配置（SDK API 26）
└── hvigorfile.ts              # hvigor 构建脚本
```

## 构建方法

环境要求：

- DevEco Studio（或独立的 HarmonyOS command-line-tools），SDK API 26
- JDK 21

命令行构建（在仓库根目录）：

```bash
export JAVA_HOME=<JDK 21 路径>
export DEVECO_SDK_HOME=<command-line-tools>/sdk
<command-line-tools>/hvigor/bin/hvigorw assembleHap -p product=default -p buildMode=debug --no-daemon
```

产物为未签名 HAP（`entry/build/.../entry-default-unsigned.hap`），安装到真机前需自行签名（可用 DevEco Studio 的自动签名）。也可以直接用 DevEco Studio 打开本仓库进行构建与调试。

## 下载 / 安装

安装包（已签名版本）见本仓库的 **Releases** 页；仓库源码本身不包含 HAP 文件（已在 `.gitignore` 中忽略）。

## 许可证

- 本项目应用代码为个人项目，暂未指定开源许可证（保留所有权利）。
- 下载核心基于 **aria2**，其许可证为 **GPL-2.0-or-later**；FFmpeg、OpenSSL 等静态链接的第三方库遵循各自许可证。对外发布包含上述组件的二进制时，须遵守相应许可证条款（包括 GPL 的源码提供义务）。
