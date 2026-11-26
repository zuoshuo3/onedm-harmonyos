# 3.1.80 修复清单（对应 3.1.79 评审的 24 条）

结论：**22 条已修，1 条部分修复，1 条明确未修（附方案）**。
所有改动均为源码级，未在 DevEco 编译器/真机上验证（本环境无工具链），提交前请先编译一遍。

## P0（数据/功能级）

| # | 问题 | 状态 | 改动 |
|---|---|---|---|
| P0-1 | 分段下载接受 HTTP 200、不校验长度，可能把错误页写进文件还标“完成” | ✅ 已修 | `HttpClient.fetchRange` 只认 206，校验 `Content-Range` 起点与返回字节数，短读抛 `SHORT_READ`；`DownloadEngine.downloadSegment` 写盘前二次校验；`runSegmented` 收尾校验磁盘大小 == `totalSize`；`downloadSingleShot` 同样校验 |
| P0-2 | HLS 续传不截断文件、进度不归零 → 尾部残留 + 进度 >100% | ✅ 已修 | `HlsDownloader.start` 先 `truncateSync(path,0)`，`downloadedSize = 0`，写入用 `CREATE|TRUNC`；结束按实际文件大小回填 `totalSize`。文档同步写明“HLS 每次从头下” |
| P0-3 | 通知从未申请权限，且用废弃的 `@ohos.notification` | ✅ 已修 | 迁移到 `notificationManager`（显式 `slotType`）；`DownloadNotifier.ensureEnabled()` 在首页加载后申请授权；发布失败只记一次日志 |
| P0-4 | 悬浮窗依赖 `SYSTEM_FLOAT_WINDOW`（三方应用拿不到） | ✅ 已修（移除功能） | 删除 `services/FloatButton.ets`、`pages/FloatButton.ets`，`main_pages.json` 去掉路由，`module.json5` 移除该权限与 `PUBLISH_AGENT_REMINDER`，设置页删除对应开关 |

## P1（功能错误 / 性能 / 安全）

| # | 问题 | 状态 | 改动 |
|---|---|---|---|
| P1-1 | 无并发上限，抓取页 200 条链接同时开跑 | ✅ 已修 | 引擎新增任务级排队：`acquireSlot/releaseSlot/waiters`，上限取设置 `maxParallelTasks`（1–5，默认 3）；设置页新增步进器；`QUEUED` 变成真实状态 |
| P1-2 | 定时任务 `await` 整个下载 + 每 60 秒重复触发 | ✅ 已修 | `checkDue` 加 `checking` 互斥；先把到期任务摘出并落库，再 `startTask`（不 await）；建任务失败才放回 |
| P1-3 | “全局限速”实为每任务限速，且 4 MB 粒度抖动 | ✅ 已修 | `SpeedLimiter` 改全局令牌桶（站点限速按域名单独桶）；限速开启时引擎把分段缩到约 3 秒额度（256 KB–4 MB） |
| P1-4 | 续传无远端一致性校验，本地也不校验 | ✅ 已修 | 模型/DB 新增 `etag`/`last_modified`，探测时保存；分段请求带 `If-Range`；`REMOTE_CHANGED` 时 `resetForFullRestart` 整任务重下；启动时按分段记录重算已下载量 |
| P1-5 | SAMPLE-AES / BYTERANGE 静默当明文处理 | ✅ 已修 | 两者改为明确抛错（`暂不支持…`）；清单不是 `#EXTM3U` 时也报错并带内容开头 |
| P1-6 | URL 解析不支持 `../`、`./`、`//`、查询串 | ✅ 已修 | 重写 `resolveUrl`（含路径归一化、协议相对、片段/查询分支），已用 12 组用例验证；新增 `hostOf` |
| P1-7 | 一批“死设置”（线程数/超时/代理/通知子项/检查更新） | ✅ 已修 | `maxThreads` 接入分段并发；`downloadTimeoutSec` 接入 `HttpClient` 全部请求超时；代理整块（含状态与字段）删除；通知子项与“检查更新”从 UI 移除 |
| P1-8 | 单次整文件下载绕过统一请求头，自定义 UA 失效 | ✅ 已修 | 新增 `HttpClient.downloadHeaders()` 单一出口，`downloadSingleShot` 改用 `fetchArrayBufferWithProgress` |
| P1-9 | 凭据存储强度不足 | ⚠️ 部分 | 已移除代理密码（功能删除即不再落盘）；密码库/Drive token 的 HUKS / Asset Store Kit 迁移**未做**，见下 |

## P2（质量 / 体验 / 可维护性）

| # | 问题 | 状态 | 改动 |
|---|---|---|---|
| P2-1 | 224 处 catch 多为空块 | ⚠️ 部分 | 关键路径（引擎事件、通知、后台常驻、自动重试）补齐日志与 `catch`，其余保持原样（大范围重构风险高） |
| P2-2 | Web 无错误回调，白屏无提示 | ✅ 已修 | 新增 `onErrorReceive / onHttpErrorReceive / onSslErrorEventReceive / onRenderExited` |
| P2-3 | 注入脚本全 DOM 扫描拖慢主线程 | ✅ 已修 | 节点数 > 3000 跳过、单次最多 1200 个；深浅检测只查页头候选（≤40）；防抖 100→250 ms |
| P2-4 | 设置保存一次全量写 60 个键 | ✅ 已修 | `SettingsStore.save()` 改增量写入（`savedSnapshot` 比对，`putChanged`） |
| P2-5 | `SettingsBackup` 标签语句导致代理密码不导出 | ✅ 已修 | 改为正常赋值；随后因代理功能移除，该字段整体删除 |
| P2-6 | UI 与引擎共享同一批任务对象 | ✅ 已修 | `getAllTasks()` / `getTask()` 返回 clone |
| P2-7 | 重命名/移动未过滤 `..` | ✅ 已修 | 新增 `sanitizeFileName`（路径分隔符、控制字符、前导点、长度），用于 addTask/rename/move；已用 10 组用例验证 |
| P2-8 | `playlist_text` 全量加载进内存 | ✅ 已修 | `getAllTasks(false)` 走 LITE 列；HLS 启动前按 id 补读；`updateTask` 不会用空串覆盖 |
| P2-9 | 拦截规则含死条目、线性匹配 | ✅ 已修 | 去掉含 `/` 的死规则；内置规则转 `Set`，按 host 各级父域查（≤5 次） |
| P2-10 | `isM3u8Encrypted` 等字段空转 | ✅ 已修 | HLS 解析后写入 `isM3u8Encrypted`；密钥本身只留内存缓存，不落库 |
| P2-11 | 工程配置隐患 | ✅ 已修 | `build-profile.json5` 去掉指向空 `signingConfigs` 的 `signingConfig: "default"`；命令行 hvigor 依赖问题写入 README（无法改 registry 可用性） |
| — | README 与代码脱节 | ✅ 已修 | README 重写、新增 `ARCHITECTURE.md`、本 CHANGELOG |
| — | 数据库分段表缺索引 | ✅ 已修 | 新增 `idx_segments_task`（重复执行失败的报错忽略） |
| — | 版本号 | ✅ | `versionCode 97→98`、`versionName 3.1.79→3.1.80` |

## 未完成（P1-9 凭据存储）

**现状**：`PasswordStore` 的 AES-128 密钥存在与密文同一个 preferences 文件里；`SettingsStore` 里
`driveAccessToken / driveRefreshToken` 明文。

**为什么这次没改**：正确做法是迁移到 HUKS（`@ohos.security.huks`）或 Asset Store Kit（`@ohos.security.asset`）。
这两套 API 有大量枚举与参数结构，在**没有编译器、没有真机**的环境里盲改，很可能引入编译错误或
运行时“密钥取不到 → 密码全丢”，风险高于收益；而这类改动一旦出错是不可逆的用户数据损失。

**建议方案（单独排期）**：
1. 新增 `SecureStore` 抽象：`put(alias, secret)` / `get(alias)` / `delete(alias)` / `list()`；
2. 底层用 Asset（`asset.add/query/remove`，`ACCESSIBILITY = DEVICE_FIRST_UNLOCKED`），
   alias 用 `pwd:<host>:<user>`、`token:drive`；
3. 首启时把旧 preferences 里的条目读出来、逐条写入 Asset、成功后清空旧键（带“迁移完成”标记，失败可重试）；
4. `PasswordStore` 与 `DriveClient` 改为只依赖 `SecureStore`；
5. 真机验证：锁屏重启后能取到、备份导出不含明文。

## 验证建议（提交前）

1. 在 DevEco Studio 26 里先编译（本轮未编译）：重点看 `HttpClient` 的 `Timeouts` 导出、
   `DownloadNotifier` 的 `notificationManager` 用法、`BrowserLite` 的四个错误回调类型名。
2. 功能回归：新建下载 → 暂停/恢复 → 完成；限速开启时观察速度是否 ≈ 限额（多任务同时跑）；
   抓取一页 20 个链接，确认只有 3 个在下载、其余显示“等待中”。
3. HLS：公开 m3u8 测试流，暂停后恢复，确认进度从 0 开始且文件能播放。
4. 通知：首次安装确认弹出授权；拒绝后设置里再开启能收到完成通知。

## 3.1.80-r2 追加（真机试用手感问题）

真机上试出来的三条交互问题，本轮已修：

1. **底部栏按钮把点击“漏”给网页**（点放大镜时网页自己的订阅/登录浮层会一起弹出来）。
   根因：底部栏被包在一个整屏 `Column` 里，且该 Column 设了 `hitTestBehavior(HitTestMode.Transparent)`——
   Transparent 的语义是“自身响应、不阻塞兄弟节点”，所以同一笔点击既给了底栏，也给了下面的 Web。
   改法：拆掉整屏包裹层，`护盾 / 快捷条 / 底栏` 改为 `Stack` 的直接子节点，
   底栏与快捷条设 `HitTestMode.Default`（只在自己的矩形范围内挡住网页），网页其余区域照常可点；
   根 `Stack` 用 `alignContent(Alignment.Bottom)` 让底栏自然贴底，顶部两块用 `position` 定位。
2. **抓取结果弹窗点“取消”关不掉、还会叠层**。
   根因：`CustomDialogController` 每次打开都新建一个，多次触发就叠出多个；关掉最上面那个，下面那个还在。
   改法：抓取结果改成**应用内自绘覆盖层**（`showGrabDialog` 单一状态控制），不再用 CustomDialog。
3. **按你的要求**：删除“取消”按钮；关闭方式改为 **侧滑返回 / 返回键**（`onBackPress` → `closeTopDialog`）
   或**点遮罩空白**。同时底栏的“下载选中 / 全部加入”点完立即关闭覆盖层。
4. 另外：抓取结果为 0 条时不再弹一个空窗口，改成 toast
   “本页没抓到可下载链接：视频站请先在页面里播放视频，再点放大镜”——
   视频站的 m3u8 是播放器用 XHR 拉的，页面还没播放时静态解析本来就没有东西可抓。

> 顺带说明：视频站上“进入页面就弹抓取结果”通常是上面第 1 条引发的连带现象
> （底栏点击漏到网页、同时触发抓取）。修好后只有你真的点放大镜才会出现抓取结果。

## 3.1.80-r3 追加（真机第二轮反馈）

1. **“进入网页就弹 ERR_FAILED”** —— 是我上一轮加的 `onErrorReceive` 的锅：它对**所有**请求都弹 toast，
   而视频站/资讯站上大量第三方资源（广告、埋点、被拦截规则挡掉的请求）本来就会失败，
   `ERR_FAILED` 是最常见的那个。页面其实好好的，却看着像坏了。
   现在只对**主文档**（`request.isMainFrame()`）失败提示；子资源失败只写日志。
   另加 5 秒同文案去重、`onHttpErrorReceive` 同样只报主文档、`onRenderExited` 重载做 8 秒节流。
2. **点嗅探按钮要等一会儿才弹窗** —— 之前是 `await Grabber.grab()` 抓完才开窗口（页面慢/被拦时能干等几秒甚至超时）。
   现在：点下去**立刻开窗**，先把已经嗅探到的媒体填进列表；静态抓取放后台跑，**最多等 8 秒**，
   结果回来再补进去。窗口里有加载指示 + 状态行（“正在抓取本页链接…”／“本页没抓到可下载链接：视频站请先播放视频”／失败原因）。

## 3.1.80-r4 追加（通知 / 菜单 / 转码进度 / 发热）

### 通知：两条变一条
- 那两条通知里，**上面那条“正在运行数据传输任务”是系统的长时任务通知，删不掉**（删了后台下载就停）。
  所以做法反过来：**后台保活开启期间不再发我们自己的进度通知**，通知栏只剩系统那一条。
- 新增设置「后台保活（切到后台继续下载）」：关掉后不再申请长时任务，通知栏只剩带速度和进度的下载通知，
  代价是切后台一段时间可能被系统冻结（回前台会自动续传）。
- 进度通知从 1 秒一次降到 2 秒一次，减少通知面板反复唤醒。
- 原来每秒 `publish` 一次进度，部分机型会跟着响铃/振动 —— 保活期间不再发，这个问题随之消失。

### 任务长按菜单（图二）
- 删掉「取消」按钮；关闭方式统一为**侧滑/返回键**或**点遮罩空白**（和抓取结果窗口一致）。

### 自动转码的进度
- 自动转 MP4 现在会往任务里写 `transcodeProgress`，卡片上直接显示
  「自动转 MP4 中 42%（按输出大小估算）」+ 进度条，不用再手动点一次才有进度。
- 手动转码/提音频的进度也换成同一套（500 ms 刷新）。
- **自动转码默认关闭**：`AVTranscoder` 是重新编码（不是无损重封装），长时间满载 CPU，是发热大户；
  要用时在设置里打开，或点任务卡片的「转 MP4」。
- 转码码率 4 Mbps → 2 Mbps，编码算力约减半，手机屏幕上看不出差别。

### 发热优化（按贡献从大到小）
1. **网页注入脚本的观察器**：原来观察 `style/class` 属性变更，视频站的播放器/弹幕/进度条/广告轮播
   每秒会改几十次 style，每次触发一整套全 DOM 计算 —— 现在只观察**节点增删**，且 **8 秒后自动 disconnect**。
2. **嗅探定时扫描**：`setInterval(scanVideos, 2000)` → **5 秒**，且 `document.hidden` 时跳过。
3. **进度事件**：列表刷新 500 ms → **1000 ms**（少一半整屏重绘）。
4. **HLS 并发**：原来是「设置线程数 × 2」（默认 4 线程 = 8 并发）→ 现在直接跟设置走（默认 4），
   上限 6。分片很小，8 并发对速度提升有限，功耗却明显。
5. **通知**：进度通知降频 + 保活期间不发（见上）。
6. 设置页补了一句提示：线程数/任务数越大越快也越热，想省电就调到 2 和 1。

## 3.1.80-r5 追加（弹窗统一玻璃材质）

目标：**所有弹窗都跟底栏一个观感**（半透明玻璃 + 高规格磨砂 + 细描边），不再是一块死白/死黑的实心板。

两类弹窗分开处理：

| 类型 | 位置 | 做法 |
|---|---|---|
| 系统 `CustomDialog` | 浏览器：保存密码、标签页、更多菜单、域名→App 映射、站点设置 | 本来就通过 `CustomDialogControllerOptions.systemMaterial = ImmersiveMaterial(THICK)` 拿到了**系统沉浸光感材质**，无需改动（内容根保持透明，别自己加底色） |
| 应用内自绘浮层 | 下载列表的「新建/编辑、重命名、长按菜单、删除确认、退出」5 个；书签「新建」；站点设置弹窗；浏览器的抓取结果 | 这些是 `Stack` 里的自绘容器，拿不到 `systemMaterial` API，改用 `Theme.glass()` 半透明底色 + `.backgroundBlurStyle(BlurStyle.COMPONENT_THICK)` + `Theme.glassBorder()` 细描边 + 轻投影，观感对齐底栏 |

同步调整：
- 遮罩从 `rgba(0,0,0,0.4)` 减到 `0.3`，让玻璃后面的内容透得出来；
- 卡片统一 `clip(true)`，圆角不留直角溢出的底色；
- 弹窗底色跟着深浅主题走（深色 `rgba(38,38,40,0.55)`，浅色 `rgba(255,255,255,0.62)`）。

> 说明：`ImmersiveMaterial` 目前只能挂在 `CustomDialogControllerOptions` 和 `Tabs.barFloatingStyle` 上，
> 普通容器没有对应属性。所以自绘浮层用的是同色调的高规格磨砂近似；如果你希望这些浮层也拿到
> **系统原材质**，只能把它们改写成 `CustomDialog`（改动量较大，且会失去“点遮罩自定义关闭”的现有行为）。

## 3.1.80-r6 追加（查证官方文档后，改用真正的沉浸光感材质）

**先纠正 r5 的一个错误结论**：我之前说“普通容器拿不到 `systemMaterial`”——不对。
按官方文档，`systemMaterial` 是 **API 26.0.0（HarmonyOS 7.0）新增的通用属性**，普通 `Column / Row / Button / 自定义浮层`
都能用，只要 `targetSDKVersion ≥ 26`（本工程就是 26.0.0）。

查到的关键事实（来源：`uiMaterial` 官方接口文档、华为开发者问答）：

1. 沉浸光感（Immersive Light）是 API 26 的材质体系，模块 `uiMaterial`（`@kit.ArkUI`）：物理光照模型叠加
   材质滤镜/折射/高光/阴影，可带按压形变、触点流光、智能反色。
2. 两条接入路径：
   - **应用级**：`module.json5` 的 `metadata: ohos.arkui.UIMaterial.state`（`default`/`enable`/`disable`）。
     本工程已是 `enable` → Dialog / Toast / Select / 菜单 / Toggle / Slider / bindSheet 等自动带材质。
   - **组件级**：`.systemMaterial(new uiMaterial.ImmersiveMaterial({...}))`，优先级高于应用级开关。
   - 弹窗类 API（`openCustomDialog` 等）在 API 26 的选项里也新增了 `systemMaterial`。
   - HDS 组件（HdsTabs/HdsNavigation）走 `@kit.UIDesignKit` 的 `hdsMaterial` + `systemMaterialEffect`，**两套枚举不能混用**。
3. 档位：`ImmersiveStyle` = ULTRA_THIN(0) / THIN(1) / REGULAR(2) / THICK(3) / ULTRA_THICK(4)；
   实际效果还受设备算力（`getGlobalMaterialLevel()`）与系统“沉浸光感”强弱设置影响。
4. **副作用（写代码时必须知道）**：材质生效后（中/高算力设备）系统会把组件的 `backgroundColor` 恢复为透明、
   `borderWidth` 恢复为无边框；低算力设备反过来是用 `backgroundColor / borderColor / borderWidth / shadow` 表现材质。

据此重做：

- `Theme.material()`：缓存一个 `ImmersiveMaterial`（`THICK` + `interactive` + `lightEffect` + `applyShadow`），
  用 `uiMaterial.isImmersiveMaterialSupported()` 判支持；不支持或旧系统返回 `undefined`（`.systemMaterial(undefined)` = 关闭）。
- 9 个自绘浮层（下载列表 5 个、书签、站点设置、浏览器抓取结果）全部挂 `.systemMaterial(Theme.material())`。
- r5 那套 `Theme.glass()` + `COMPONENT_THICK` 磨砂 + 细描边保留，作为**低算力设备/旧系统的兜底**
  （真机材质生效时它们会被系统覆盖，不影响观感）。
- 浏览器那 5 个 `CustomDialog` 继续用 Controller 上的 `systemMaterial`（本来就是真材质，`THICK`，与底栏同档）。

待真机确认：**同层渲染**场景（Web 组件上叠 ArkUI 浮层）文档提示 API 23 及以前开材质可能导致控件背景变透明，
26 上按文档已处理，但仍需实机验证抓取结果窗口在视频页上的表现。

## 3.1.80-r7 追加（按钮也接入沉浸光感）

- **172 个 `Button` 全部挂上 `.systemMaterial(...)`**（页面里的按钮按链尾插入，位置在 `backgroundColor` 之后，
  符合文档“背景色写到 systemMaterial 之前”的要求）。
- 强调色按钮用**带色调的材质** `Theme.material(Theme.accent())`：`ImmersiveOptions.materialColor` 让玻璃带上品牌色，
  不然主按钮和次要按钮会长得一模一样。
- `Theme.material(tint?)` 现在按颜色缓存 `ImmersiveMaterial`（默认一份 + 每个色调一份），避免每帧 new 对象。
- **窗口**：9 个自绘浮层 + 5 个 `CustomDialog` 上轮已接入，本轮把浮层的材质属性也移到链尾，保证在
  `backgroundColor / backgroundBlurStyle / border / shadow` 之后生效。

代价与注意：
1. 每个材质组件都要 GPU 做模糊，172 个按钮分散在各页，单屏最多的是设置页（42 个）。若真机上滚设置页发烫/掉帧，
   优先把设置页的状态按钮改回普通背景（`.systemMaterial(undefined)`）。
2. 材质生效后系统会把按钮自己的 `backgroundColor` 置透明，白字按钮（强调色上的白字）在浅色玻璃上对比度可能不够，
   需要真机确认“下载”这类主按钮是否还够清楚。

### r7 补充：选中态按钮用条件色调
书签/历史的筛选按钮、设置里的“下载位置/搜索引擎”选项，底色本身是
`条件 ? Theme.accent() : Theme.surface()`。如果统一用强调色材质，选中和未选中会一样，
所以这些按钮写成 `.systemMaterial(Theme.material(条件 ? Theme.accent() : ''))`：
选中时玻璃带品牌色，未选中是普通玻璃，状态区分保留。

## 3.1.80-r9 追加（材质强度可调 + 为什么之前“看不出材质”）

### 1. 材质强度开关
设置 → 外观 新增「沉浸光感材质强度」：**弱 / 中 / 强 / 最强**，分别对应
`ImmersiveStyle.THIN / REGULAR / THICK / ULTRA_THICK`，默认**最强**。
- 存 `SettingsStore.materialStrength`（`material_strength`），随设置备份导出/导入；
- 切换后 `Theme.clearMaterialCache()` + `Theme.notifyThemeChanged()`，各页面重建即换档；
- 材质实例按 `强度|色调` 缓存，不会每次 build 都 new。

### 2. 设置页新增诊断行
「下载目录占用」下面多一行 `Theme.materialDiagnostic()`：

- `沉浸光感：已生效 · 设备档位 3 · 当前强度 最强（超厚）`
- 或 `沉浸光感：设备/系统不支持（当前走磨砂兜底，强度设置无效）`

真机上判断“到底有没有实现”就看这一行。

### 3. 为什么 r8 在真机上看不出玻璃感（三处已修）
1. **档位太低**：原来用 `THICK`，浅色页面上近似实心白板 → 默认改 `ULTRA_THICK`。
2. **遮罩把背景压平了**：弹窗底下的遮罩是不透明纯色（`rgba(0,0,0,0.3)`），
   玻璃后面是一层纯色，模糊出来自然还是纯色，看不出“透”。→ 遮罩降到 `0.15`，让页面内容透进来。
3. **兜底磨砂偏薄**：`BlurStyle.COMPONENT_THICK` → `COMPONENT_ULTRA_THICK`。
   设备不支持材质时也能看出玻璃层次。

> 另外提醒：r8 之前打包的版本里按钮还是实色，说明装的不是 r7+ 的包（或设备不支持材质）。
> 装上这版后先看设置页那行诊断，再判断是“没生效”还是“生效了但你觉得不够”。

## 3.1.80-r10 追加（真机诊断出来了：设备档位 0）

真机设置页读到：`沉浸光感：已生效 · 设备档位 0 · 当前强度 最强（超厚）`。

**结论：不是没接上，是这台设备处于最低算力档（0），系统材质在这个档位不做模糊/滤镜。**

官方文档原文（ImmersiveMaterial 描述）：
> 高算力和中算力设备：通过材质层滤镜属性 materialFilter 和阴影 shadow 属性实现材质效果……
> **低算力设备：通过背景色 backgroundColor、边框颜色 borderColor、边框宽度 borderWidth、阴影 shadow 属性实现材质效果。**

也就是说档位 0 的机器上，`systemMaterial` 只会把你的背景/边框/阴影按材质配方重画一遍，
**没有模糊、没有折射、没有高光**。所以调 THIN→ULTRA_THICK 基本看不出差别——这是硬件分档，不是开关没生效。

对应改动：

1. `Theme.material()` 在**档位 0** 时直接返回 `undefined`（不再套系统材质）。
   原因：低档模式下系统材质会用自己的底色盖住我们的半透明层，反而更“白板”；放弃它，改走自绘玻璃。
2. 自绘玻璃加强（这才是这台机器上你会实际看到的）：
   - 底色更透：`rgba(255,255,255,0.62)` → `0.50`（深色 0.50）；
   - 磨砂：`BlurStyle.COMPONENT_ULTRA_THICK`（最高档）；
   - 描边加深：浅色 `rgba(0,0,0,0.10)`、深色 `rgba(255,255,255,0.18)`；
   - 投影加强：`radius 28 / y 10 / 18%`；
   - 遮罩回到 `0.22`，让面板和背景拉开层次。
3. 诊断行会直接写明：
   `设备档位 0（最低算力，系统材质不提供模糊）→ 已改用自绘磨砂玻璃；强度设置对它无效`

档位 1–3 的设备上，强度开关才真正影响观感（那才是材质滤镜档位）。

## 3.1.80-r11（编译修复：r10 的 4 个错误 + About 版本）

真机编译 r10 报的 4 个错，全部是我写接口时凭文档记忆、没有编译器验证导致的，位置和修法：

| # | 文件:行 | 报错 | 修法 |
|---|---|---|---|
| 1 | `services/DownloadNotifier.ets:154` | `Type 'SlotType.SERVICE_INFORMATION' is not assignable to type 'SlotType'` | **整行删掉**（不写 slotType）。它是可选项，3.1.79 的发布逻辑本来就不带；写任何一版名字都有再挂一次的风险。真机上若通知被系统拒绝（1600004），再按目标 SDK 的枚举补 `addSlot` + `slotType` |
| 2 | `pages/BrowserLite.ets:1194` | `Property 'errorInfo' does not exist on WebResourceError` | `getErrorInfo()` |
| 3 | `pages/BrowserLite.ets:1195` | `Property 'errorCode' does not exist` | `getErrorCode()` |
| 4 | `pages/BrowserLite.ets:1236` | `Cannot find name 'RenderExitedInfo'` | 回调改成无参 `onRenderExited(() => {...})`，不再读事件字段（各版本字段名不一致，读了就编译错） |
| 5 | `pages/About.ets:63,68` | 版本号仍是 3.1.79 / 97 | 3.1.80 / 98 |

除这 5 处外，r11 与 r10 **零差异**（只多了注释）。

另外有个好消息：这次编译把 `Theme.ets` 的 `uiMaterial` 用法都过了（`ImmersiveStyle.ULTRA_THICK`、`interactive`、`lightEffect`、`applyShadow`、`materialColor`、`getGlobalMaterialLevel`、`isImmersiveMaterialSupported`、`backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)`），说明材质那套接口名是对的，
剩下能挡编译的只有 BrowserLite 的错误回调与通知字段这两类。

后续约定：凡是 `@ohos.*` 里"方法还是属性"、"事件类型叫什么"这类细节，我以后统一用**无参回调 / 可选字段不写**的写法，减少这类失败。

## 3.1.80-r12（按官方 FAQ 修：为什么“怎么设都没变化”）

翻了《沉浸光感常见问题》和 `uiMaterial` 接口文档，找到四条关键约束，之前全部踩中：

### ① 根因：沉浸光感有“生效范围”，内容区根本不渲染材质
> 将需要沉浸光感效果的组件置于 **Navigation/NavDestination 标题栏**，或 **barPosition = BarPosition.End 的底部 TabBar** 中。
> 若无法满足生效范围要求，可改用 backgroundColor 等通用属性替代材质效果。

我们给 172 个按钮、9 个自绘弹窗都设了 `systemMaterial`，但它们都在**页面内容区**（Stack 里的普通容器），
不在标题栏/底部页签栏里 → 材质永远不会渲染。这也解释了为什么只有底栏看起来最像材质。

**处理**：不再指望内容区出系统材质；强度开关改为调**自绘玻璃的透明度与描边**（这才是内容区能控的部分），
底栏（唯一真生效的位置）继续用 `Theme.barMaterial()`，跟设置联动。

### ② 背景模糊会盖在材质之上
> 沉浸光感的视觉层级位于组件的 backgroundColor、backgroundBlurStyle 等属性之下。
> 如果同时设置了不透明的背景色或背景模糊样式，这些属性会覆盖在材质层之上，导致材质效果被遮挡不可见。

我们卡片上同时有 `backgroundColor` + `backgroundBlurStyle(COMPONENT_ULTRA_THICK)` → 就算材质生效也被盖住。
**处理**：8 个弹窗卡片全部移除 `backgroundBlurStyle`（低算力机上它也不生效，还白耗 GPU）。

### ③ materialColor 必须带透明度
> 为 materialColor 传入纯不透明颜色（如 Color.Red 或 '#FFFF0000'），会遮挡材质滤镜效果。

我们给强调色按钮传的是 `#007DFF`（不透明）→ 那些按钮的材质被纯色盖掉，看着还是实心蓝。
**处理**：新增 `Theme.withAlpha(color, '99')`，`materialColor` 统一按 60% 透明度传。

### ④ 低算力设备不支持多种材质样式
> 低算力设备仅支持一种材质样式，ImmersiveStyle 枚举不生效。

你这台是档位 0，所以 THIN/ULTRA_THICK 完全一样——这也是“调到最强没变化”的另一半原因。

### 这版实际改动
- `Theme.glass()` / `Theme.glassBorder()` 按强度分档：透明度 0.36 → 0.62、描边 0.10 → 0.20；
- `Theme.barMaterial()` 供底栏使用，强度联动；
- `Theme.withAlpha()`：materialColor 带 60% 透明度；
- 卡片去掉 `backgroundBlurStyle`（避免遮挡材质 + 省电）；
- 设置页那行诊断改为如实说明：
  `设备档位 X · 内容区/自绘弹窗不在生效范围（仅标题栏与底部页签栏生效）→ 自绘玻璃，强度 …`
- 强度开关标题改为「（玻璃透明度/描边；底部页签栏同时切换系统材质档）」，不再暗示能改变弹窗模糊。

## 3.1.80-r13（弹窗改走“弹窗类组件的 systemMaterial”路线，先做一个样机）

### 为什么不是全站 Navigation 化
官方 FAQ 写的是「材质只在 **Navigation/NavDestination 标题栏** 或 **barPosition=End 的底部 TabBar** 里渲染」。
把页面改成 Navigation，材质只会出现在**标题栏那条区域**，弹窗仍然在内容区 → 依旧没有材质。
真正能让弹窗吃到材质的是另一条：**弹窗类组件从 API 26 起在选项里新增了 `systemMaterial`**
（`CustomDialogControllerOptions.systemMaterial` / `openCustomDialog({ systemMaterial })`）。

### 这版做了什么（只动了一个弹窗，故意的）
1. 新增 `components/GlassDialog.ets`：通用 `@CustomDialog` 外壳（内容根透明，材质由 Controller 背板提供）。
2. 新增 `Theme.materialOrFallback()`：给 Controller 用，保证拿到非空材质实例。
3. **下载列表的“长按菜单”**（你反复截图的那个）改为 `CustomDialogController + GlassDialog + systemMaterial`：
   - 打开：`openTaskMenu(task)`；关闭：`closeTaskMenu()`（点按钮/点遮罩/侧滑返回都会走它）；
   - 原来那份自绘覆盖层已从 `build()` 里删除。

### 为什么只改一个
你那边每轮都要跑一次编译，而这次改动会碰“控制器 + 状态 + 返回键关闭”三处逻辑。
先拿一个弹窗验证“CustomDialog 的材质在你这台档位 0 的机器上到底有没有效果”：
- **有效果**（哪怕是半透明/描边变化）→ 我按同一套把剩下 8 个（新建/编辑、重命名、删除确认、退出、书签新建、站点设置、浏览器抓取结果）一次改完；
- **完全没变化** → 说明这台机器上弹窗材质也不生效，那就别做无谓重构，保持自绘玻璃。

编译注意：`CustomDialogControllerOptions.systemMaterial` 如果在你 SDK 里名字/类型不同，会报在
`DownloadList.ets` 的 `systemMaterial: Theme.materialOrFallback()` 这一行——删掉这一行即可编译（退回无材质），不影响其它功能。

## 3.1.80-r14（修 r13 真机崩溃 + 玻璃再加强）

### 崩溃原因（TypeError: undefined is not callable @ DownloadList.ets:716）
r13 把页面的 `@Builder taskMenuContent` 作为 `contentBuilder` 传给了另一个自定义弹窗组件。
真机日志显示：点“删除”时执行到 `this.closeTaskMenu()` 崩 —— **builder 执行时的 `this` 是弹窗组件，不是页面**，
页面上的字段/方法全是 undefined。

**改法**：不再用 `@BuilderParam` 传页面 builder，改成**专用弹窗组件 + 数据/回调参数**：

```ts
@CustomDialog
struct TaskMenuDialog {
  taskName: string = '';
  onCopy/onShare/onRename/onDelete/onDismiss: () => void = () => {};
  build() { ... Button('删除').onClick(() => { this.onDelete(); }) }
}
```

页面里创建回调（箭头函数，捕获页面的 `this`）：

```ts
builder: TaskMenuDialog({
  taskName: task.fileName,
  onDelete: () => { this.closeTaskMenu(); this.showDeleteConfirm = true; },
  onDismiss: () => { this.showTaskMenu = false; }
})
```

顺带删掉了 `components/GlassDialog.ets` 的引用（该文件保留，作为“内容根透明”的参考实现）。

### ⚠️ 同样的坑还在浏览器的 4 个弹窗里
`BrowserLite` 的「保存密码 / 标签页 / 域名→App 映射 / 站点设置」仍用
`contentBuilder: this.xxxContent` 这种模式 —— **按这次真机崩溃的证据，点开它们大概率同样崩**
（它们的 builder 里也在调 `this.showXxx = false`、`this.saveSiteSettings()` 等）。
下一轮要按同样方式改造：每个弹窗 → 专用 `@CustomDialog` + 数据/回调参数。

### 玻璃再加强（“最强还是很弱”）
- 底色不透明度：0.42 / 0.52 / 0.62 / **0.72**
- 描边：0.12 / 0.15 / 0.20 / **0.26**
- 卡片边框宽度 0.5 → **0.8**，投影 `radius 32 / y 12 / 22%`

说明：内容区拿不到系统材质（官方 FAQ 的生效范围限制），所以“最强”能做的上限就是
更实一点的底色 + 更明显的描边/投影；想再"像玻璃"就得让弹窗走 CustomDialog（r13 这条路），
而 CustomDialog 的材质在你档位 0 的机器上是否可见，还需要这版装上去看长按菜单的表现。

## 3.1.80-r15（材质档位改成“薄/中/厚”三档）

真机反馈：原来那四个档写着「弱 / 中 / 强 / 最强」，实际观感是反的——
选「弱」时玻璃最透、底下的内容看得最清楚，反而最像玻璃；选「最强」时底色最实，看着像一块白板。
问题出在**用“效果强弱”给“材质厚薄”命名**，读起来必然拧巴。

改法（按你的要求）：

1. 档位合并成 **三档：薄 / 中 / 厚**（`thin` / `regular` / `thick`），去掉 `ultra`；
2. 语义写清楚：**薄 = 更透（底下的内容更清楚），厚 = 更实（磨砂更强）**，标题文案改成
   「玻璃厚度（薄更透、厚更实；底部页签栏同时切换系统材质档）」；
3. 数值对应：
   | 档 | 底色不透明度 | 描边 α | 系统材质（底栏） |
   |---|---|---|---|
   | 薄 | 0.42 | 0.12 | `ImmersiveStyle.THIN` |
   | 中 | 0.56 | 0.18 | `ImmersiveStyle.REGULAR` |
   | 厚 | 0.72 | 0.26 | `ImmersiveStyle.THICK`（默认） |
4. 兼容旧数据：以前存过的 `'ultra'` 读出来自动归到 `thick`，不会因为枚举少一档导致设置失效；
5. 诊断行同步：「当前厚度 厚」。

## 3.1.80-r16（修“点搜索框后页面错位、要侧滑才恢复”）

现象：Google 首页点一下搜索框，搜索框缩成一条残影/整块布局错位，侧滑返回（输入框失焦）后恢复。

根因：注入脚本 `injectTopInset` 里的 `adjustFixedHeaders()` 会把**贴顶的 fixed/sticky/absolute 元素**
整体 `translate: 0 <状态栏高度>px !important`。点搜索框时，Google 会把输入框容器切成贴顶的 fixed 定位，
于是它被我们下移了十几 px，又被自己上层带 overflow 的容器裁掉 → 搜索框只剩一条边。

改法：**这个函数直接置空**（不再动页面元素）。顶部避让由 `body { padding-top }` 负责，
那一条本来就已经把内容推到状态栏下面，页头不需要再单独位移。
顺带的好处：页面滚动/聚焦时少了一次全 DOM 扫描，也省电。

## 3.1.80-r17（换启动图标 + 名字去 Lite）
- 启动图标换成用户发的扁平化图标：`entry/src/main/resources/base/media/app_icon.png` 由原来 512×512 的占位图换成用户提供的扁平蓝底白箭头图标（原图 1600×1600 RGB 黑底，先把黑底转透明、再缩到 1024×1024）；app.json5 / module.json5 本来就引用 `$media:app_icon`，启动闪屏图标（startWindowIcon）也一起换了。
- 名字去 Lite：string.json 的 app_name 由 "OneDM Lite" 改成 "OneDM"（桌面名）；同步改了关于页标题（1DM Lite → 1DM）、下载通知的 additionalText（1DM Lite → 1DM）、主题备份文件名（1DM Lite 主题 → 1DM 主题）。包名 com.example.onedm.lite 没动，覆盖安装不受影响。
- 界面上能看到的 Lite 已清干净；BrowserLite 是页面内部路由名、日志 tag 是内部标识，没动。

## 3.1.80-r18（图标去白边：改满版蓝底）
- 真机反馈：r17 的新图标外面有一圈白边。原因：图标四个角是透明的，系统把它贴到白底图标框上时，透明边距露出了白底。改法：蓝色铺满整个 1024×1024 方块（不留透明边），系统再自己裁圆角；白箭头 + 托盘不动。两套资源的 app_icon.png 都换了。

## 3.1.80-r19（启动页背景改蓝）
- 真机反馈：打开软件时会闪一下绿色背景和图标。原因：module.json5 的 startWindowBackground 引用 $color:start_window_background，color.json 里还是旧品牌绿 #0D9488（跟旧图标一个色）。改法：start_window_background 和 brand 都改成新图标的蓝 #017BF3；启动图标本身就是新图标，不用动。启动时现在是蓝底 + 白箭头托盘。

## 3.1.80-r20（启动页改白 + 按官方启动页文档优化启动）

参考文档：华为《启动页配置》（`harmonyos-guides/launch-page-config`）。

### 1. 启动背景改白
`entry/src/main/resources/base/element/color.json`：`start_window_background` 由蓝色 `#017BF3` 改为 `#FFFFFF`
（`brand` 仍是品牌蓝，未动）。

### 2. 改用“增强启动页”（startWindow 字段，API 19 起支持）
文档要点：
- 简易启动页只有 `startWindowIcon` + `startWindowBackground`，且**图标按实际大小居中显示、不随窗口缩放**；
- 从 **API version 19** 起可用 `startWindow` 指向 `resources/base/profile/start_window.json`，
  支持 `startWindowAppIcon / startWindowIllustration / startWindowBrandingImage /
  startWindowBackgroundColor / startWindowBackgroundImage(ImageFit)`，资源会按窗口尺寸缩放；
- **配置了 `startWindow` 后，`startWindowIcon / startWindowBackground` 失效**；
- 文档明确建议：启动页图片 **不超过 256×256**，否则解码会拖慢启动。

据此新增 `entry/src/main/resources/base/profile/start_window.json`：

```json
{
  "startWindowAppIcon": "$media:start_icon",
  "startWindowBackgroundColor": "$color:start_window_background"
}
```

并在 `module.json5` 的 ability 上挂 `"startWindow": "$profile:start_window"`。

### 3. 启动页专用小图标（256×256）
之前启动页直接用 1024×1024 的 `app_icon.png`（161 KB），冷启动时要解码大图。
新增 `media/start_icon.png`：由 app_icon 缩到 **256×256**、加 22% 圆角（白底上不会是一块生硬方块），
文件 29 KB；`startWindowIcon` 也一并指向它。桌面图标仍是原来的 `app_icon.png`。

### 4. 缩短启动页停留时间（这才是“启动动画”能优化的地方）
系统 StartWindow 本身只负责“进程和首帧还没好时顶上的那一屏”，能配的只有图标/背景（或增强页），
没有开屏动画参数；真正影响观感的是**它要顶多久**。原来 `onWindowStageCreate` 在 `loadContent` 之前
串行 await 了 13 个 store 的初始化（每个都是一次 preferences 读盘）。

现在的顺序：

- 首帧之前只做：`SettingsStore.init`（页面要读设置）、`DownloadEngine.init`（首页要列任务）、
  `PublicDownloadDir.init`（不 await），加上窗口/沉浸设置；
- 其余 10 个 store（AdBlocker、PasswordStore、CapturedLinks、Bookmark、History、SiteSettings、
  FilterSource、UrlAppMapping、Shortcut、NotificationOptOut、Scheduler）挪到 `loadContent` 回调里
  由 `initDeferred()` 异步串行初始化（各 store 都是单例，重复 init 会自己 return，安全）。

预期：冷启动时白底 + 图标的那一屏停留更短，进入列表更早。

## 3.1.80-r21（修“点搜索框后搜索框整块不见了”）

现象：Google 首页点一下搜索框，进入搜索浮层后**输入框整块消失**，只剩一条历史记录和键盘（图二）。

根因：注入脚本对页面改得太多。r16 只是关掉了“页头强制位移”，但还在做三件事：
1. 给 `body` 加 `padding-top: <状态栏高> !important`；
2. 注入 `html{width:100vw !important; overflow-x:hidden}`；
3. 改写站点的 `meta[name=viewport]`，强行补 `maximum-scale=1.0`。

Google 点搜索框会切到一个**整屏固定定位的搜索浮层**，它的布局按“视口没有被额外改动”来算。
上面 2、3 两条把这个前提破坏了，浮层内部按 100vh/scale 算出来的输入区被挤出可视范围 → 只剩空白 + 历史项。

改法（把注入降到最小）：

1. `apply()` **只保留一条** `body { padding-top }`，并且**输入框聚焦时把 padding 归零**
   （`document.activeElement` 是 input/textarea/contenteditable 就置 0），失焦再恢复；
2. 删掉 `html{width:100vw}` / `overflow-x` 这些宽度规则；
3. `fixViewport()` **置空**，不再碰站点的 viewport meta；
4. 新增 `focusin` / `focusout` 监听，聚焦/失焦各重算一次 padding。

如果这版还不对，下一步就只能彻底不动页面：改成在 ArkUI 侧给 `Web` 组件留出状态栏高度
（代价是失去“内容延伸到状态栏”的沉浸观感，但站点行为 100% 原生）。

## 3.1.80-r22（页脚下移归位 + 页脚灰底改白）

现象：Google 首页底部那块灰底页脚（“日本 / 设置 / 隐私权 / 条款 …”）被顶到屏幕中间偏下，
它下面还留一条白缝。

根因：顶部避让一直是往**网页里**注入 `body{padding-top: TOPpx}`。这等于给整个文档加了一段高度，
文档比视口高出 TOPpx：页脚被往上顶了一段，多出来的那 TOPpx 就在页脚下方露成一条白缝。

改法：

1. **顶部避让改成 ArkUI 侧留白**：`Web` 组件加 `.padding({ top: Math.max(topInsetVp, 36) })`，
   顶部护盾正好盖住这条留白；`expandSafeArea` 只向下扩展，避免顶部又被撑回去。
   页面里**不再改 padding**（`apply()` 现在只负责清理旧版本残留的 `padding-top`）。
   → 文档高度恢复与视口一致，页脚自然落在底部，白缝消失。
2. **页脚灰底统一成白底**：注入一条最小的样式
   `footer, [role="contentinfo"], #foot, #footer { background-color: #FFFFFF !important; }`
   只改背景色，不动尺寸/定位。
3. 连带好处：页面不再被我们改布局，之前“点搜索框浮层错位”这类问题的复发面又小了一圈。

代价：网页内容不再绘制到状态栏下方（顶部那条由护盾颜色填充）。如果想回到“内容延伸到状态栏”的效果，
就得恢复页面 padding，但那又会带回页脚悬空/白缝的问题——两者不可兼得。

## 3.1.80-r23（分组标题垂直居中 + 网页顶部不再压状态栏）

### 1. 分组标题“贴着下一张卡片”
现象：设置页各分组标题（下载 / 外观 / 通知 …）看起来偏下，紧贴在下方卡片的上沿。

原因：这些标题一直是
`Text('外观').fontSize(16).fontWeight(Bold).fontColor(...).padding({ left: 16, top: 16 })`
——只有**上**留白，文字下方没有间距，所以视觉重心压在卡片边线上。

改法：统一成 `padding({ left: 16, top: 20, bottom: 8 })`，上下都留白。
改动 15 处（设置页 13 个分组标题 + 首屏“浏览器”标题 + 书签页“书签小程序”标题）。
其余页面（历史、书签、站点设置、定时下载等）的标题是“行内标题 + 右侧按钮”的结构，不受这个问题影响，已逐个确认。

### 2. 网页内容压到状态栏下面（图三）
上一版把顶部避让写成 `.padding({ top })` 加在 **Web 组件自己**身上，真机上不生效——网页仍然渲染到状态栏下面。

改法：Web 外面套一层 `Column`，padding 加在 **Column** 上：

```ts
Column() {
  Web({ ... })
}
.width('100%').height('100%')
.padding({ top: Math.max(this.topInsetVp, 36) })
.expandSafeArea([SYSTEM, CUTOUT], [BOTTOM])
```

Web 的布局区域因此真的变小，网页不再钻到状态栏下面；顶部那条由护盾层填色。

## 3.1.80-r24（抓取结果弹窗改用真·弹窗材质 + 网页顶部避让）

### 1. 抓取结果弹窗“透明的、不像材质”
现象：抓取结果浮层是半透明板，网页内容透上来压着文字（图一）。

原因：r2 起这个窗口是 **Stack 里的自绘层**。按官方 FAQ，沉浸光感的生效范围只有
「Navigation/NavDestination 标题栏」和「底部 Tabs 栏」，**内容区的自绘层根本拿不到材质**；
我们又按 r12 移除了 `backgroundBlurStyle`，于是它只剩下半透明底色 → 看着像张玻璃纸。

改法：按文档“**弹窗类组件从 API 26 起支持 `systemMaterial`**”这条，把它改成真正的 `@CustomDialog`：

- 新增 `GrabListDialog`（`@CustomDialog`）承载列表/勾选/按钮；
- 材质挂在 `CustomDialogControllerOptions.systemMaterial = Theme.materialOrFallback()` 上
  （与长按菜单同一套，r14 已验证该写法可用）；
- 遵循 r14 的教训：**不把页面 @Builder 传进弹窗**，改成「数据快照 + 回调」——
  勾选状态在弹窗内部维护，点“下载选中/全部加入”时把 URL 数组回传给页面，由页面查回 `GrabbedLink` 入队；
- 抓取结束（8 秒内）后如果窗口还开着，自动重建一次，把新结果刷新进去；
- 关闭路径：点遮罩 / 侧滑返回（`onBackPress → closeTopDialog → closeGrabDialog`）。

### 2. 网页正文压到状态栏下面（图二）
r23 把 padding 加在包 Web 的 Column 上，真机仍不生效（Web 是原生 surface，父容器 padding 不一定被遵守）。
改成**等高占位 + layoutWeight**：

```ts
Column() {
  Row().width('100%').height(Math.max(topInsetVp, 36)).backgroundColor(topShieldColor) // 占位
  Column() { Web(...) }.width('100%').layoutWeight(1)                                  // 占真正剩余高度
}
```

Web 的布局高度因此**真的**变小了，滚动内容也不会再画到状态栏区域。

## 3.1.80-r25（抓取弹窗不再弹两次 / 顶部真沉浸 / 宽页面纠正）

### 1. 点嗅探“先弹一个空窗，一秒后又弹一次”
r24 把抓取弹窗改成 CustomDialog 后，为了把“后来的抓取结果”刷进去，用的是**关掉再打开**——
于是你看到图三（空列表 + 正在抓取）闪一下，再变成图二（有结果）。

改法：弹窗的数据改成 `@Prop + @Watch`：
- `@Prop items / hint / loading`——父组件的 `grabItems / grabHint / grabLoading` 一变，弹窗自动跟着刷新；
- `@Watch('items')` 里重建内部列表，并**保留用户已勾选的 URL**；
- 去掉了 close/open 重建逻辑，所以只会弹一次。

### 2. 顶部“不能沉浸状态栏”
r23/r24 用的是「ArkUI 占位条把 Web 推下去」，本质上是把状态栏区域当成一条实色边——所以你看到的不是沉浸。

改回真沉浸：
- `Web` 恢复**铺满整屏**（`expandSafeArea` 上下都扩展），网页内容真正延伸到状态栏下方；
- 状态栏那条只剩一层 **35% 不透明度的页面顶栏色薄纱**（`Theme.withAlpha(topShieldColor,'59')`）：
  内容透得上来（有沉浸感），同时压一点亮度保证时间和电量图标看得清；
- 图标颜色仍由 `detectPageTheme` 上报的深浅值反色（`Immersive.syncStatusBarIconColorForWebPage`）。
- 顺带把注入脚本减到只剩两件事：**页面深浅检测** + **宽页面纠正**，不再改任何布局。

### 3. Pornhub 这类“很宽、要左右拖”的页面
这类站有些没有 viewport 或写死宽度，WebView 按 980px 桌面宽度渲染，于是要横向拖。

新增 `fixPageWidth()`：加载后比较 `documentElement.scrollWidth` 与 `window.innerWidth`，
**只有超出窗口 15% 以上**才补一条标准 `width=device-width, initial-scale=1` 的 viewport；
Google 这类本来正常的页面不受影响（不会触发，也就不会再破坏搜索浮层）。

## 3.1.80-r26（编译修复：@Watch 装饰位置写错）

报错：`10905112: '@Watch('items')' can not decorate the method.`（`BrowserLite.ets:466`）。

原因：ArkTS 里 `@Watch` 是**装饰状态变量**的装饰器，括号里写的是**回调方法名**，不能挂在方法上。
我把 `@Watch('items')` 写在方法 `onItemsChanged()` 上面，变量名和回调名都反了。

按官方写法改正：

```ts
@CustomDialog
struct GrabListDialog {
  // ✅ @Watch 挂在变量上，参数是回调方法名
  @Prop @Watch('onItemsChanged') items: GrabItem[] = [];
  ...
  /** items 变化时触发 */
  onItemsChanged(): void {
    // 重建内部列表，保留已勾选的 URL
  }
}
```

全工程只有这一处 `@Watch`（已 grep 确认），改完无其它连带影响。

## 3.1.80-r27（顶部按“组件安全区”方案落地：背景延伸、内容避让）

查了 HarmonyOS 沉浸式状态栏的官方/社区实践（《HarmonyOS 6.0 沉浸式状态栏与安全区域适配实战》等），
系统应用那套顶部的本质是**两件事分开做**：

1. **背景层**延伸到状态栏（视觉融合）；
2. **内容层**留在安全区（交互元素不被状态栏压住）。

官方给的两条路径：
- 窗口全屏 `setWindowLayoutFullScreen(true)` + 手动按避让区高度加 padding（视频/游戏类才建议）；
- **组件安全区 `expandSafeArea`**：它只让**绘制区域**延伸，**布局位置不变** —— 90% 的普通应用用这条。

这里踩的坑就是第 2 条的语义：我们之前把 `expandSafeArea([TOP])` 加在 **Web** 上，
Web 的绘制延伸到了状态栏，但**布局没动**，所以内容照样从 y=0 开始 → 你看到的“叠加”。
（文档里的常见坑还有：Tabs 默认 `clip(true)` 会裁掉子组件延伸；避让区高度是 px，要和 vp 换算。）

所以最终形态：

```ts
Column() {
  Row()                                   // 背景层：高度 = 状态栏高度，颜色 = 网页实测顶栏色
    .width('100%')
    .height(Math.max(this.topInsetVp, 36))
    .backgroundColor(this.topShieldColor)  // detectPageTheme 上报，跟网页头部同色
  Column() {
    Web({ ... })                          // 内容层：真正从状态栏下方开始
  }.width('100%').layoutWeight(1)
}
.width('100%').height('100%')
.expandSafeArea([SYSTEM, CUTOUT], [BOTTOM])   // 只向下扩展，顶部由占位条负责
```

- 占位条颜色跟随网页顶栏实测色（Google 白 / Pornhub 黑），所以看起来是“网页头部延伸上去了”，而不是一条生硬的系统色横条；
- Web 用 `layoutWeight(1)` 占剩余高度 —— 真机验证过：给 Web 或它的父容器加 `padding` 都不生效（原生 surface 不吃），只有把高度真的算小才可靠；
- 同时去掉了 r25 那层 35% 浮层薄纱（和占位条重复）。

## 3.1.80-r28（媒体文件名识别：哈希名 → 可读名）

现象：抓取结果里出现 `80d676c16380677a734cbaa50e27…` 这种名字（图一第一项）。

原因：文件名是从 URL 最后一段推断的（`guessFileName`）。CDN 常把真实文件名换成一段 hash，
路径里就是 `.../80d676c1.../720p.mp4` 或者直接把 hash 当文件名，所以推断出来就是那串十六进制。

改法（`UrlUtils` 新增两个函数，`Grabber.GrabbedLink` 构造时调用）：

1. `isHashLikeName(name)`：判断是不是“无意义名”——纯十六进制、纯数字，
   或无分隔符但数字占比 ≥20%／长度 ≥24 的串；
2. `fallbackMediaName(url, isHls)`：兜底生成 **站点 + 清晰度 + 时间**，
   例：`pornhub_720p_084432.mp4`（HLS 用 `.ts`）。

只在“判定为哈希名”时替换，正常名字（如 `mp4_720.mp4`、`big_buck_bunny_1080p.mp4`）不受影响。

## 3.1.80-r29（哈希名识别补漏：带前缀的 `ol_<hex>` 这种）

r28 的识别只覆盖“整串都是十六进制”，真机上遇到的却是 `ol_71d3e3c6cc4b890befc413a763f5…`
——前面带 `ol_` 前缀，正则 `^[0-9a-f]+$` 直接不匹配，于是名字没被替换。

改法（`isHashLikeName` 重写）：

1. 先按 `_ - . 空格` 拆成若干段；
2. 只要**长度 ≥16 的段**全都是十六进制（或字母数字且数字占比 ≥20%），就判为哈希；
3. 或者“只有 1 个短前缀 + 其余全是哈希段”（`ol_xxxx`、`v_xxxx`）；
4. 整串无分隔符但 ≥24 字符且十六进制字符占比 ≥75%。

已验证的样例：

| 名字 | 判定 |
|---|---|
| `ol_71d3e3c6cc4b890befc413a763f5a.mp4` | 哈希 ✅ 会被替换 |
| `80d676c1… .css` | 哈希 ✅ |
| `index-v1-a1.ts` | 正常 ✅ 保留 |
| `mp4_720.mp4` | 正常 ✅ 保留 |
| `big_buck_bunny_1080p_h264.mp4` | 正常 ✅ 保留 |

另外 `fallbackMediaName` 的站点名不再直接取一级域（CDN 域名会得到 `ev-h` 这种），
常见 CDN 做映射：`phncdn → pornhub`、`xhcdn → xhamster`、`xv-cdn → xvideos`，
其余取可注册域名的第二段（`example.com → example`）。

于是这条会变成：**`pornhub_720p_084432.mp4`**（有清晰度就带，没有就只有 `pornhub_084432.mp4`）。

## 3.1.80-r30（媒体文件名用网页标题）

按你的要求，哈希型文件名不再用「站点+时间」，改成**网页标题**：

- `titleAsPrefix(title)`：标题清洗（去 `\ / : * ? " < > |` 与控制字符）、限长 50、
  过滤没意义的通用标题（`Video` / `Pornhub` / `新标签页` / `首页` …）；
- `shortUrlTag(url)`：URL 的 4 位短码（确定性哈希），避免同一页多条重名；
- 名字格式：**`标题[_清晰度]_短码.扩展名`**，例：
  - `寝取别人有男朋友的女生-8 _ 素人自拍_720p_f4a2.mp4`
  - 标题缺失或太泛时退回原来的 `pornhub_720p_084432.mp4`
- 传递链路：`BrowserLite.currentPageTitle()`（当前标签页标题）→
  `Grabber.grab(url, 1, title)` / `new GrabbedLink(..., title)` → `fallbackMediaName(url, isHls, title)`。

注意：标题里 `/` 这类字符会被换成 `_`（文件系统不允许），所以标题里的 "|" 会显示成 "_"。

## 3.1.80-r31（浏览器顶部与设置页统一：状态栏那条 = 应用页面底色）

你问的“能不能做得像设置页那样”，答案是可以，而且设置页的写法本来就是最简单的一种：

```ts
Scroll() { ... }
  .padding({ top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp })
  .backgroundColor(Theme.background())
```

即 **内容避开状态栏、背景铺满整页** —— 状态栏那一条看到的就是页面底色。

浏览器这版对齐成同一套：

1. 顶部占位条的颜色从“网页实测顶栏色”改成 **`Theme.background()`（应用页面底色）**，
   于是浏览器和设置页在状态栏区域是同一个颜色，切换页面不会出现一条跳色；
2. 因为底色变成了应用色（浅色），状态栏图标不能再跟网页深浅反色，改成
   **`Immersive.syncStatusBarIconColor(context)`（按应用主题）**；
   `isPageDark` 仍保留，但只用于页面内底部栏/文字的配色；
3. 结构不变，仍是「占位条 + `layoutWeight(1)` 的 Web」——这是真机上唯一可靠的避让方式
   （给 Web 或它的父容器加 padding 都不生效）。

顺带说明为什么不再用“网页顶栏色”：Pornhub 这类黑站会让状态栏区域变成一条黑带，
和设置页、下载列表的白/浅灰底不一致；统一成应用底色后整个 App 的状态栏是一套颜色。

## 3.1.80-r32（顶部：AppGallery 自适应色 + 不重叠，两者兼得）

r27 做过自适应色，但那时是“占位条 + Web 下移”同时成立的；r31 为了和设置页统一，把颜色换成了应用底色。
现在按你的选择回到**自适应色**，同时保持**内容不压状态栏**：

| 要点 | 做法 |
|---|---|
| 不重叠 | 仍是「等高占位条 + `layoutWeight(1)` 的 Web」：Web 的布局高度真的变小，内容从状态栏下方开始 |
| 自适应色 | 占位条颜色 = `topShieldColor`（`detectPageTheme` 上报的网页顶栏实测色）：白站白条、黑站黑条 |
| 图标可读 | 状态栏图标改回 `Immersive.syncStatusBarIconColorForWebPage(ctx, isPageDark)`，跟着网页深浅反色（黑条上白图标） |

也就是说：**颜色跟网页走（沉浸观感），但布局上网页永远在状态栏下方（不会重叠）**。

## 3.1.80-r33（顶部真沉浸 + 宽页面纠正加强 + 文件名双保险）

### 1. 顶部改成“内容延伸 + 渐变压暗”（AppGallery 观感）
之前的占位条是“Web 整体下移 + 一条实色”，观感是**色块**而不是沉浸。现在：

- `Web` 恢复**铺满整屏**（`expandSafeArea` 上下），内容真正延伸到状态栏下方；
- 顶部叠一层 `linearGradient`：颜色 = 网页顶栏实测色，自上而下 **70% → 全透明**，`hitTestBehavior(None)` 不挡点击；
- 状态栏图标继续按网页深浅反色（黑条配白图标）。

效果：内容在状态栏下滚动、顶部被一层很淡的渐变“压住”，既有沉浸感也不会出现文字压着时间电量的乱叠。
（Web 是原生 surface，ArkUI 没法对网页内容做真模糊，所以用渐变近似，这是当前能做到的最接近的形态。）

### 2. Pornhub 又变宽
`fixPageWidth()` 强化：

- 判定阈值 1.15 → **1.05**；
- 判定条件从“只看 scrollWidth”改成 **「viewport 缺失或没写 width=device-width」且「页面确实比窗口宽」**；
  这样 `width=980` 这类桌面布局的站也会被纠正；
- 重试次数 1 次 → **4 次**（400/1000/2200/3500 ms），覆盖首屏之后才布局完的 SPA。

### 3. 文件名还是识别不出来 → 加双保险
除了在 `GrabbedLink` 构造时改名，再补两层：

- **显示层**：`GrabListDialog.displayName(item)`——渲染时若名字仍是哈希，现场生成可读名（防旧数据/漏判）；
- **入队层**：`addGrabUrlsToQueue()` 里如果 `link.fileName` 仍是哈希，先替换再入队
  （这样下载列表、磁盘文件名也不会是那串十六进制）。

命名仍按 r30 规则：`标题[_清晰度]_URL短码.扩展名`，标题缺失时退回 `站点_清晰度_时间`。

## 3.1.80-r34（检查结论：r33 会重叠；改为「不重叠 + 下沿渐变」）

按你的要求把 r33 的顶部实现逐行核了一遍，结论是 **r33 会重叠**：

```ts
Web({ ... })
  .expandSafeArea([SYSTEM, CUTOUT], [TOP, BOTTOM])   // 上下都扩展
```
`expandSafeArea(TOP)` 让 Web 的**绘制与布局**都到屏幕最顶端，所以网页内容是在状态栏下面滚动的，
只是被上面那层渐变（70%→透明）压暗、图标反色保证可读——那是“沉浸”，但**本质就是重叠**。

r34 改成两者兼得：

| 层 | 作用 |
|---|---|
| 占位条（高 = 状态栏高，色 = 网页顶栏实测色） | 网页内容从状态栏**下方**开始，不重叠 |
| Web（`layoutWeight(1)`，`expandSafeArea` 只留 BOTTOM） | 占剩余高度，高度是真算小的（padding 对原生 surface 无效） |
| 占位条下沿 28vp 渐变（同色 CC → 透明，`hitTestBehavior(None)`） | 内容滚上来时被渐隐，交界不是硬边，视觉上接近 AppGallery |

即：**状态栏那条永远是实色（图标可读）+ 内容不越界 + 交界处柔和过渡**。

## 3.1.80-r35（对照 AppGallery：沉浸 = 内容铺到状态栏下；并做成开关）

你贴的两张图我逐处比了，差别很具体：

| | AppGallery（图二） | 我 r34 做的（图一） |
|---|---|---|
| 内容起点 | **y=0**，banner 直接铺到状态栏下面 | 从状态栏**下方**开始 |
| 状态栏那一条 | 是内容本身（图/色），图标反色压在上面 | 一条实色色带（网页顶栏色） |
| 滚动时 | 内容从状态栏下面穿过 | 在色带下沿被切断 |

也就是说：**AppGallery 就是“重叠”的**（内容压到状态栏下面），它靠图标反色 + 内容本身的颜色保证可读；
而我 r34 为了“不重叠”加了色带，反而离它更远。这两件事在 WebView 上没法同时满足。

所以这版把它做成**设置项**，默认对齐 AppGallery：

- 新增 `SettingsStore.browserImmersiveTop`（默认 true，随设置备份导出/导入）；
- 设置 → 浏览器 → 「浏览器顶部沉浸（网页内容延伸到状态栏下）」：
  - **开（默认）**：Web 铺满整屏（`expandSafeArea` 上下都扩展），内容压到状态栏下，
    只叠一层 12vp、30%→透明的极轻渐变防止图标糊在纯色上；与 AppGallery 一致；
  - **关**：顶部放一条等高占位条（颜色 = 网页顶栏实测色），内容从状态栏下方开始，不重叠。
- 两种模式共用同一套布局：占位条高度在沉浸模式下为 0，`expandSafeArea` 的边也随开关切换。

## 3.1.80-r36（按华为 UX 规范 2.2.6 + 沉浸式状态栏 FAQ 修正默认行为）

读了你给的两篇文档：

**① UX 设计规范「2.2.6 状态栏」（标准等级：必须）**
> 采用沉浸一体化的背景设计，保证效果的整体性，**避免状态栏区域被单独切割**；
> 根据页面内状态栏区域的背景色选择合适的状态栏颜色（黑/白），保证状态栏信息的易读性。
> 判定标准：状态栏区域与应用是一体化设计，未单独切割；状态栏文字图标清晰可见。

**② 开发 FAQ《沉浸式状态栏显示与避让问题定位》**
> 已开启沉浸式布局但**根组件没设 padding**，就是“页面内容与状态栏重叠”的原因；
> 做法：`setWindowLayoutFullScreen(true)` + `getWindowAvoidArea()` 取状态栏高度 + 监听变化，
> 给根组件 `padding({ top: px2vp(topRectHeight) })`。
> 另：状态栏图标颜色要按背景色设（`statusBarContentColor`），固定白色在浅色背景上看不清。

据此调整：

1. **默认改为「规范模式」**（`browserImmersiveTop = false`）：
   - 顶部占位条颜色改为 **`Theme.background()`（页面背景色）** —— 和页面其余部分同色，
     状态栏区域不再是一条“网页顶栏色”的独立色块（r34 那种就是规范里说的“被单独切割”）；
   - 内容从这条下面开始，不与状态栏重叠（对应 FAQ 的“根组件 padding”要求）。
2. **状态栏图标按区域背景取色**（新增 `syncStatusBarIcons()`）：
   - 规范模式 → `Immersive.syncStatusBarIconColor()`（按应用主题黑/白）；
   - 沉浸模式 → `syncStatusBarIconColorForWebPage()`（按网页深浅黑/白）；
   顺带去掉了原先“isPageDark 没变就直接 return”的早退，避免切换模式后图标颜色不刷新。
3. **沉浸模式保留为开关**（设置 → 浏览器 →「浏览器顶部沉浸」），关是规范的默认形态，
   开就是 AppGallery 首页那种“内容压到状态栏下”的形态（会被状态栏遮住一部分，属预期）。

## 3.1.80-r37（按 FAQ 0012 + 沉浸光感最佳实践补两项）

### 1. FAQ《如何获取安全区域…并实现沉浸式下的避让》要点，我们已在做
- 沉浸两种做法：隐藏系统栏，或 `setWindowLayoutFullScreen` + `setWindowSystemBarProperties`
  （设状态栏透明度/背景色/文字色）——`EntryAbility` 与 `Immersive` 里就是这么做的；
- 避让：`getWindowAvoidArea()` 取状态栏高度给内容留白（`Immersive.measureAvoidArea` 已有）；
- `expandSafeArea` 只让**绘制**延伸到系统栏，内容要自己避开——这也是我们踩坑的根源。

### 2. 按《沉浸光感最佳实践》补“标题栏随滚动联动”
官方那套是 HDS 导航 + `ScrollEffectType.IMMERSIVE_GRADIENT_BLUR`：
**标题栏在页顶时透明，向下滚动逐渐变成模糊实底**（配合 `systemMaterialEffect`）。
Web 是原生 surface，拿不到材质和模糊，但**透明度联动可以照做**：

- 新增 `@State topBarScroll`（0 = 页顶，1 = 已下滑 120vp）；
- `Web.onScroll` 里更新（变化 >5% 才刷新，避免每帧重建）；
- 顶部条颜色 = `Theme.background()` + 透明度 **55% → 100%**（`topStripColor()`）：
  页顶时网页内容透出一点（接近“渐变模糊”的观感），下滑后变实色，保证状态栏图标对比度（UX 规范 2.2.6）。
- 顺带把 `immersiveTop` 的默认值在组件里也改成 `false`（规范模式），和 `SettingsStore` 默认值对齐。

## 3.1.80-r38（按官方最佳实践：HdsNavigation + systemMaterialEffect）

采用《沉浸光感最佳实践》里推荐的 HDS 组件路线：**标题栏由 `HdsNavigation` 承载，材质走 `hdsMaterial`
的 `systemMaterialEffect`，并开启随滚动渐变模糊**（`ScrollEffectType.GRADIENT_BLUR`）。

```ts
import { HdsNavigation, HdsNavigationTitleMode, ScrollEffectType, hdsMaterial } from '@kit.UIDesignKit';

HdsNavigation(this.hdsPath) {
  Stack() { ...原浏览器内容... }
    .expandSafeArea([SYSTEM, CUTOUT],
      this.immersiveTop ? [TOP, BOTTOM] : [BOTTOM])
}
.hideTitleBar(this.immersiveTop)      // 沉浸模式隐藏标题栏
.titleBar({
  content: { title: { mainTitle: this.currentPageTitle(), subTitle: this.currentUrl } },
  titleMode: HdsNavigationTitleMode.MINI,
  hideBackButton: false,
  systemBarStyle: { statusBarContentColor: this.isPageDark ? '#FFFFFFFF' : '#FF000000' },
  style: {
    systemMaterialEffect: {
      materialType: hdsMaterial.MaterialType.ADAPTIVE,
      materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
    },
    scrollEffectOpts: {
      enableScrollEffect: true,
      scrollEffectType: ScrollEffectType.GRADIENT_BLUR
    }
  }
})
```

配套清理：
- 删掉了「占位条 + 顶部渐变」那套自研避让（标题栏接管了顶部区域）；
- `immersiveTop` 设置现在的含义：**开 = 隐藏标题栏、内容铺满（AppGallery 首页那种）；
  关（默认）= 显示带沉浸光感材质的标题栏**；
- 状态栏图标颜色继续按页面深浅给 `systemBarStyle.statusBarContentColor`。

**风险提示（本轮最高）**：`HdsNavigation` / `hdsMaterial` 来自 `@kit.UIDesignKit`（HDS 组件库，
6.1.0(23) 起提供）。如果本机 SDK 里没有这个模块，或 `titleBar` 的字段名不同，编译会直接报在导入行或
`.titleBar({...})` 这几行。**回退办法**：删掉 `HdsNavigation` 外层与 `.hideTitleBar/.titleBar` 两段，
以及 `@kit.UIDesignKit` 那行 import，页面即恢复成 r37 的形态（其余功能不受影响）。

## 3.1.80-r39（编译修复：titleBar 只保留真实存在的字段）

r38 报错 3 条，全在 `.titleBar({...})`：

| 错误 | 位置 | 原因 |
|---|---|---|
| `10605038` | 1516:15 | `.titleBar({...})` 对象字面量不合规（用了不存在的字段） |
| `10605038` | 1522:23 | `systemBarStyle: {...}` 不合规 |
| `10505001` | 1520:7 | `'titleMode' does not exist in type 'HdsNavigationTitleBarOptions'` |

核对真机 SDK 后确认：**`HdsNavigationTitleBarOptions` 只有 6 个字段**——
`padding / style / content / enableHoverMode / avoidLayoutSafeArea / enableComponentSafeArea`。
我 r38 写的 `titleMode`、`hideBackButton`、`systemBarStyle` 三个都不存在。

修正：

- **删掉这三个字段**；`.titleBar()` 现在只用 `content`（标题 mainTitle/subTitle）和 `style`（材质 + 滚动效果）；
- 返回按钮若需要，应走 `content.backIcon`；本页没有 NavPath 栈可回，暂时不配（系统返回手势仍由 `onBackPress` 处理）；
- 状态栏图标颜色不再从 titleBar 入口给，仍由 `Immersive.syncStatusBarIcons()` →
  `setWindowSystemBarProperties(statusBarContentColor)` 设置（这条之前就有效）；
- `HdsNavigationTitleMode` 随之从 import 里删掉（改用不到）。

已在文件里把“只有这 6 个字段”写成注释，避免以后又往 titleBar 里塞不存在的键。

## 3.1.80-r40（HDS 标题栏：打开安全区开关）

r39 装上去后：HDS 标题栏的标题/地址压在网页内容和状态栏上，没有避让。

原因：`.titleBar()` 只给了 `content` + `style`，**没有打开安全区相关的两个开关**，
HdsNavigation 默认把标题栏当“悬浮层”画在内容之上、且自身不避让状态栏。

这版补上（都是 `HdsNavigationTitleBarOptions` 里真实存在的字段）：

```ts
.titleBar({
  content: { ... },
  style: { ... },
  avoidLayoutSafeArea: true,        // 标题栏自身避开状态栏/导航条
  enableComponentSafeArea: true     // 把标题栏高度算进组件安全区，内容不被标题栏盖住
})
```

如果这一版仍然重叠、或者标题字号过大压住页面，那就说明 HDS 标题栏不适合这种“全屏 Web 内容”场景：
- `HdsNavigationTitleBarOptions` 里没有 `titleMode`/`hideBackButton`，标题栏高度和字号都压不下来；
- 它的定位是给 HDS 内容页（可滚动内容 + 标题栏）用的，而我们的 Web 是一整块原生 surface。

那种情况下建议直接撤掉 HdsNavigation，回到 r37 的自绘顶栏（一句“撤掉”即可，我出 r41 回退版）。

## 3.1.80-r41（让 Web 不再“铺满整屏”：内容区放到标题栏下面）

问题：HDS 的标题栏是**悬浮层**，而 Web 是铺满整屏的 Stack 子节点，所以标题栏必然画在网页上面
（r39/r40 的“重叠”就是这个原因）。要修的不是标题栏，而是**内容区**。

改法：内容区不再铺满，改成“状态栏 + 标题栏”下方的一条：

```ts
Column() {
  if (!this.immersiveTop) {
    Row().width('100%').height(Math.max(this.topInsetVp, 36) + 56)   // 给 HDS 标题栏让位
  }
  Column() { Web(...) }.layoutWeight(1)                              // 只占剩下的高度
}
```

- 56vp 是 HDS 标题栏的常规高度（`HdsNavigationTitleBarOptions` 没有 `titleMode`，高度不可配）；
- 状态栏高度用 `Immersive` 已测得的值（`topInsetVp`）；
- `.titleBar({ avoidLayoutSafeArea: true, enableComponentSafeArea: false })`：
  标题栏自己避开状态栏，内容用上面那条占位让出，避免双重留白；
- 沉浸模式（设置里打开）时占位为 0，Web 恢复铺满整屏。

如果装上去内容与标题栏之间**多/少了一截**，把差多少告诉我（多半是 56 这个估值，实际可能是 64/72），
我改一个常量即可。

**合并说明（助手注，用户要求合入后出包）：** 本包基于 r39，reviewer 的 r40（标题栏安全区开关，本版已含）与助手 r40（下面三处）撞号，是两条线。本版在 reviewer r41 原包基础上合入助手 r40 的三处，其余与原包一致：
1. 渐变模糊改强档：`GRADIENT_BLUR` → `IMMERSIVE_GRADIENT_BLUR`；
2. 规范模式标题栏加返回按钮：`content.backIcon = { icon: $r('sys.symbol.chevron_left'), action: () => this.handleTitleBarBack() }`，新增 `handleTitleBarBack()`（先关弹窗 → 再回上一个网页 → 都没有才 `router.back()` 回下载列表）；
3. 标题栏随滚动隐藏：新增 `@State titleBarHiddenByScroll`，`Web.onScroll` 里与底部栏同一套阈值更新（下滑超 100vp 藏、上滑立即现），`.hideTitleBar(this.immersiveTop || this.titleBarHiddenByScroll, true)`。

## 3.1.80-r42（取消沉浸顶部，改为 AppGallery 风格的自适应色）

用户要求：沉浸顶部（网页内容压到状态栏下）不要了，顶部改成应用商店首页那种自适应色。

改动（助手直接做，基于 r41）：

1. **沉浸顶部整个删掉**：`SettingsStore.browserImmersiveTop` 字段 + 持久化键 `browser_immersive_top`（读/写）+ 设置页开关行与说明文字 + 设置页 @State/读/存 + `SettingsBackup` 的导出/导入，全部删除；BrowserLite 的 `@State immersiveTop`、aboutToAppear/onPageShow 里的同步、占位条的 `if (!this.immersiveTop)`、两处 `expandSafeArea` 的 TOP/BOTTOM 条件分支、`.hideTitleBar` 里的 `immersiveTop ||`，全部删除。代码里 `immersiveTop / browserImmersiveTop / browser_immersive_top` 零残留（`services/Immersive.ets` 是窗口避让测量服务，与该开关无关，保留）。
   - 顺带发现一个旧账：r36 把字段默认值改 false，但 `load()` 里 `p.get('browser_immersive_top', true)` 的默认值一直是 true——新装机第一次读会是沉浸开。现在字段整个删了，这笔账也清了。
2. **顶部改自适应色**：r41 的占位条原来是透明的（透出应用底色），现在改成 `.backgroundColor(this.topShieldColor)`——JS 的 `detectPageTheme` 实测的网页顶部色（上报前是应用底色）。标题栏在页顶完全透明（`IMMERSIVE_GRADIENT_BLUR`）时透出的是网页自己的顶色，上下滑时再渐变到模糊材质，就是应用商店首页那种顶栏跟内容走的效果。r32 的占位条也用过 `topShieldColor`，这次是同一个机制。
3. **状态栏图标跟着顶色走**：`syncStatusBarIcons()` 不再分沉浸/规范两支——顶部现在恒是网页顶色，所以按网页深浅取黑/白；只有一种例外：网页顶色还没上报时占位条是应用底色（`topShieldColor === Theme.background()`），这时按应用主题取黑/白（否则深色主题下、网页还没上报前会出现黑字压深底）。

## 3.1.80-r43（启动图标重画：去掉四角内侧的黑线）

用户反馈：启动时（白色启动页上）启动图标能看见几条黑线。

原因（查图确认）：启动图标 `start_icon.png` 的底图里有一圈偏暗的蓝（亮度约 85，底色约 100）——是当初把 GPT 那张亮面图标扁平化时，圆角抗锯齿边的残影烤进了满版底图；启动页上图标放得大，这圈暗弧就成了四角内侧的黑线。旧图另有一个问题：圆角是硬切的（半透明像素 0 个），系统缩放时边缘还会再起一道 fringe。

重画（只换了 `entry/src/main/resources/base/media/start_icon.png`，代码没动）：
- 底图先清掉所有比底色暗的像素（亮度 < 95 → 底色 `#017BF3`，共清掉 7626 个），再以桌面图标（满版、已验证）为底，双线性缩放（不用 LANCZOS，避免白蓝交界处振铃出新的暗像素）；
- 圆角改成平滑过渡：4096 超采样圆角 mask（22%）缩下来，边缘有 940 个半透明像素；透明区带的仍是蓝色底色，不是黑底。
- 验证：暗像素 0 个；白底大图对比——旧图四角内侧一圈深色描边线，新图没了，箭头和托盘形状、颜色没变。
- 另：桌面图标 `app_icon.png` 里也有同一圈很淡的暗弧，但桌面上图标小、看不见，这次没动它；如果想一起清掉说一声。

## 3.1.80-r44（自绘标题栏：HdsNavigation 空栈下标题栏不渲染）

用户反馈：装的是 r43，但顶部还是白的——状态栏下约 70vp 纯白空白，谷歌顶栏（汉堡花、搜索按钮字巨大）也还在。

原因（r43 真机确认）：r39–r43 用的 `HdsNavigation` 在本页从没渲染出标题栏。`NavPathStack` 从没 push 过目的地，空栈下 HDS 不显示标题栏（返回箭头、标题、网址全都没有），104vp 的占位条就剩一片白。SDK 的 .d.ts 看不出空栈的运行时行为，真机是唯一证据；标题栏从 r39 起就一直在“待真机验证”里，从没确认过。

改法（只改 `entry/src/main/ets/pages/BrowserLite.ets`）：
- 删掉 `HdsNavigation` 包裹（根改回普通 `Stack`）、`@kit.UIDesignKit` 引用、`hdsPath`、`.hideTitleBar()`、`.titleBar()`（含 IMMERSIVE_GRADIENT_BLUR 与 hdsMaterial 自适应档——它们从没渲染过，删了不丢东西）。
- 换成自绘标题栏（ArkUI 原生组件，一定会渲染）：状态栏区空白占位 + 56vp 标题栏本体，底色仍是网页顶部实测色 `topShieldColor`（AppGallery 风格自适应色）；标题栏里是返回箭头（`chevron_left`，40vp 点按区，点按走 `handleTitleBarBack()` 原来的顺序）+ 页面标题（16，中粗）+ 网址（12，灰），标题/网址各一行、超长省略；图标与标题颜色按网页深浅反色（深页白字、浅页深字，和底栏图标同一套逻辑）。
- 随滚动收起还在：`titleBarHiddenByScroll`（Web `.onScroll` 那套逻辑没动）驱动标题栏高度 56↔0，250ms 缓动 + `clip(true)`，收起时 Web 上扩到状态栏下沿；状态栏图标仍由 `syncStatusBarIcons()` 管。
- 注意：r43 的 104vp 占位没变（状态栏 + 56vp 标题栏），只是原来空白的那 56vp 现在有了真内容；谷歌顶栏本身（汉堡花、搜索按钮字巨大）是谷歌老版页面的问题，r44 不动它，摇号办法见 r42 那节（退出时清除 Cookie）。

## 3.1.80-r45（标题栏变搜索框，启动页改空白页）

用户要求：标题栏里能直接搜索；下面的谷歌主页删掉。

改法：
- 标题栏（`entry/src/main/ets/pages/BrowserLite.ets`）：标题 + 网址两行字换成一个搜索框（`TextInput`，占位“搜索或输入网址”）。输网址直达、输词按当前搜索引擎搜索——走现成的 `goToAddress()` + `SettingsStore.resolveAddressInput()`（网址加 https://，否则按设置里的搜索引擎搜，默认谷歌搜索；提交时 `inputController.stopEditing()` 收键盘）。点一下全选（`selectAll(true)`，和 Chrome 地址栏一样，不用先删旧网址）；空白页时输入框是空的（`about:blank` 映射成空 + 占位），不显示 `about:blank` 这串字。返回箭头、56vp 高度、随滚动收起、自适应顶色、深浅反色都没动。
- 启动页改空白页：`SettingsStore.homepageUrl` 默认值 `https://www.google.com` → `about:blank`（字段默认值、`load()` 默认值、`Settings.ets` 的初始值与保存兜底、`BrowserLite` 的 `tabs`/`addressText`/`currentUrl` 初始值）；`load()` 里加一条迁移——已经存成谷歌主页的（安静保存早就把旧默认值存下来了），读出来是 `https://www.google.com` 就改成 `about:blank`，以后用户在设置里自己改主页不受影响。新标签页（`newTab()`）也跟着走主页设置，所以也是空白页。谷歌搜索本身没动（搜索引擎模板还在，搜词照样走谷歌搜索结果页）。
- 这样谷歌主页那个坏顶栏（汉堡花、搜索按钮字巨大）就再也不出现了——启动页是空白的，搜东西直接从标题栏走。

## 3.1.80-r46（删标题栏返回按钮，返回统一走侧滑）

用户要求：标题栏旁边的返回按钮删掉，改为统一的侧滑返回。

改法（只改 `entry/src/main/ets/pages/BrowserLite.ets`）：
- 删掉标题栏里的返回按钮（`chevron_left`，40vp 点按区）与它专用的 `handleTitleBarBack()` 方法（只被这个按钮调用）。
- 返回统一走侧滑：系统边缘侧滑触发本页已有的 `onBackPress()`，顺序不变——先关弹窗 → 再回上一个网页（网页自己的历史）→ 都没有才由系统默认返回（回下载列表）。浏览器是顶级页，按 UX 2.1.1.1 不强制配返回按钮，侧滑就够了。
- 搜索框左右边距改对称（左 16、右 16，原来左边 8 是给返回按钮留的）；标题栏高度、自适应顶色、随滚动收起、搜索框本身都没动。

## 3.1.80-r47（标题栏统一白色 + 输入框旁加搜索按钮）

用户反馈（r45 截图 23:04）：标题栏是黑的，下面空白页是白的，黑白对不上；要求改成统一的白色。另要求输入框旁边加一个搜索按钮。

根因（空白页被误判成深色）：注入脚本 `detectPageTheme()` 里，`body` 与 `documentElement` 的背景都是透明 `rgba(0,0,0,0)`，`parseRGB` 读成 `{r:0,g:0,b:0,a:0}`；代码只在取 `bodyBg` 时检查了 `a<=0`，最后 `eff` 不检查透明度，直接按 `r=g=b=0` 算亮度 0 < 128，上报“深色 + 纯黑 #000000”。`topShieldColor` 被染成黑色，`isPageDark` 也被置成 true（搜索框、状态栏图标跟着走深色）。另 `onPageShow` 每次回来都把 `isPageDark` 重置成网页深色模式，也会把空白页算回去。

改法（只改 `entry/src/main/ets/pages/BrowserLite.ets`）：
- JS：`eff` 为空或全透明（`a<=0`）时按白色算（`{r:255,g:255,b:255,a:1}`），空白页/透明页不再误报黑色深色。
- `topShieldColor` 初始值由应用主题底色改成白色 `#FFFFFF`（启动页就是空白页，首帧不再闪黑）；`aboutToAppear` 定下启动地址后、`onPageShow` 每次回来时，当前页是 `about:blank` 就直接按浅色算（`isPageDark=false`、`topShieldColor='#FFFFFF'`、再同步状态栏图标），不等 JS 检测。深色网页仍走原来的自适应（上报深色就染深色）。
- 搜索按钮：标题栏里搜索框右边加一个 40vp 圆按钮（放大镜图标，和搜索框同一套深浅配色），点一下按当前输入搜 / 打开网址，和回车键一样（走 `goToAddress`，顺带收键盘）；搜索框与按钮之间留 8vp。
- r46 的返回按钮删除也包含在本版里（用户还没装 r46）。

## 3.1.80-r49（4 个玻璃弹窗全改独立结构：本站设置按钮没反应、标签按钮闪退、取消按钮删掉）

用户反馈（截图 + 崩溃日志 23:20）：图一“本站设置”弹窗里的开关按了没反应，取消按钮删掉、改为统一的侧滑返回；图二“更多”菜单里的“标签”按钮一点就闪退。

根因（和 r13 同款坑）：浏览器里剩下 4 个弹窗（保存密码、标签页管理、域名→App 映射、本站设置）还用 `GlassDialog` + `@BuilderParam contentBuilder` 的老写法。`@Builder` 内容方法传进弹窗后，在弹窗 `build()` 里以 `this.contentBuilder()` 调用，`this` 变成弹窗自己，不是浏览器页。标签弹窗一渲染就读 `this.tabs.length`，`tabs` 是 `undefined`，直接报 `TypeError: Cannot read property length of undefined`（崩溃日志 BrowserLite.ets:895，`tabsManagerContent`）；本站设置里 `this.siteAdblock` 这些在弹窗上不存在，开关按了等于没按。

改法（只改 `entry/src/main/ets/pages/BrowserLite.ets`，按 r14 任务菜单、r24/r25 抓取弹窗的路子）：
- `GlassDialog` 与 4 个旧 `@Builder` 内容方法（`savePasswordContent` / `tabsManagerContent` / `urlMappingContent` / `siteSettingsContent`）全删，换成 4 个独立 `@CustomDialog` 结构：`SavePasswordDialog`、`TabsManagerDialog`、`UrlMappingDialog`、`SiteSettingsDialog`。数据走 props，操作走页作用域箭头回调（`this` 是浏览器页），弹窗按钮只调回调，关弹窗由页里做；`aboutToDisappear` 回 `onDismiss` 复位显示标志。
- 标签弹窗：标签列表走 `@Prop @Watch('onTabsChanged')` + 本地 `@State` 副本（r25 抓取弹窗同款）；`closeTab` / `moveTab` / `newTab` 在原地改完数组后重赋一份新的（`this.tabs = this.tabs.slice()`），否则原地 splice 触发不了 `@Watch`，弹窗里的列表不刷新。切换 / 新标签走回调并关弹窗，上下移 / 关闭 / 复制全部链接不关弹窗、列表就地刷新。
- 本站设置：6 项开关走 props 进、弹窗本地 `@State` 改，保存时一次性 `onSave` 回传 6 个值，页里写回并调原来的 `saveSiteSettings()`；取消按钮已删，只剩保存，关弹窗走统一的侧滑返回 / 点遮罩（不保存就丢弃）。保存密码、域名映射两个弹窗的按钮布局没动。
- 其余弹窗（更多菜单、抓取弹窗）本来就是独立结构，没动。

## 3.1.80-r50（设置页删两个按钮；标签弹窗删箭头/切换、整行点按切换、网站名可见；主视频通用名改用标题；映射/快捷方式页按钮对齐输入框）

用户反馈（五张截图）：
1. 图一（设置页）：「主题预览 / 安装」和「快捷方式」两个按钮删掉。
2. 图二（标签弹窗）：上下箭头和切换按钮删掉；网站名字看不见。
3. 图三（抓取结果）：主视频（★ mp4_720.mp4）才是要下载的，但名字没识别到。
4. 图四（域名→App 映射）、图五（快捷方式）：输入框和按钮位置不合理。

改法：
- 设置页（`Settings.ets`）：删掉「快捷方式」和「主题预览 / 安装」两个按钮；剩下的「密码管理」「域名→App 映射」各占整行宽。两个目标页本身没删。
- 标签弹窗（`BrowserLite.ets` 的 `TabsManagerDialog`）：根因是那一排按钮（切换/↑/↓/×）把中间的名字栏挤没了，标题和网址两行都只剩 `...`。删掉切换、↑、↓ 三个按钮；点标题/网址区就切换到这个标签（切换功能没丢，只是改成整行点按）；只剩的 × 定宽 40，不再挤名字；`moveTab`、`onMove` 回调随之上线删除（已无调用方）。
- 主视频命名（`UrlUtils.ets` 新加 `isGenericMediaName` + `Grabber.ets` 构造 + `BrowserLite.ets` 显示/入队兜底）：`mp4_720.mp4` 这类名字不是哈希（`mp4_720` 只有 7 个字符），所以 r28–r30 的哈希兜底没触发，原样留下了。新增通用占位名判定：切出来的每一段都只是格式（mp4/m3u8/ts…）、清晰度（720/720p/4k）、码率（360k）、纯数字或 fb，就当通用名，和哈希名同款处理——走 `fallbackMediaName`，用页面/视频标题当前缀（`标题_720p_短码.mp4`）。`360P_360K_69443495_fb.mp4` 这种也一样。真有意义的名字（带普通词的）不受影响。
- 映射页（`UrlAppMapping.ets`）与快捷方式页（`Shortcuts.ets`）：原来操作按钮都是内容宽、居中悬着，和上面满宽的输入框对不上。改成：主操作按钮（添加 / 更新、导入、添加）满宽，与输入框对齐；成对的按钮（编辑/删除、导出/重置内置默认）各占一半宽；快捷方式的颜色圆点行满宽居中。

## 3.1.80-r51（设置页删域名映射、导航区并成两行；历史页按钮不再挤出右边缘；标签弹窗 × 点了没反应）

用户反馈（两张截图）：
1. 设置页删掉域名→App 映射，重整设置布局（现在太乱了）。
2. 图一（历史页）：按钮挤边框外面了。
3. 图二（标签弹窗）：删除键 × 点了没反应。

改法：
- 设置页（`Settings.ets`）：删掉「域名→App 映射」整行；导航区原来是两行双按钮 + 两行各剩一个满宽按钮，删完会再空出一行，并成两行匀整的——第一行「清理临时文件 / 查看崩溃日志」，第二行「关于 / 版本 / 按站点设置 / 密码管理」三等分；「导入 Cookies」按钮改满宽，与上面输入框对齐（r50 同款毛病）。目标页本身（`UrlAppMapping.ets`）没删。
- 历史页（`History.ets`，图一）：两处溢出。① 筛选 pill 行：5 个 pill 没定宽，在 Row 里被撑宽，「全部」被挤出右边缘；改成定宽定高（排序 88，其余 68/76，高 36），条数 Text 仍占剩余宽。② 历史卡片：卡片 `width('100%')` 又加了左右 margin，整张卡比屏幕宽 16vp，「删除」按钮被切掉一半；左右留白从卡片 margin 移到 List 的 padding 上，卡片只留底边距。
- 标签弹窗（`BrowserLite.ets` 的 `TabsManagerDialog`，图二）：r50 把点按切换挂在整列（Column）上，容器级点按手势抢了旁边 × 的点击，× 按了没反应；改成点按切换挂在两行文字（标题、网址）上，× 是平级按钮不再被抢。切换功能没变（点文字区就切换），× 仍是定宽 40。

## 3.1.80-r52（设置页五处：删密码管理、删文字大小、规则源两按钮并排、强调色圆点分开、删保存设置改自动保存）

用户反馈（五张截图）：
1. 图一：密码管理删掉。
2. 图二：文字大小直接删掉。
3. 图三：更新全部规则源、手动过滤规则两个按钮放到同一排。
4. 图四：强调色下面几个色块黏一起了。
5. 图五：也删掉，保存设置改为自动保存，不用点保存设置。

改法（全在 `Settings.ets`）：
- 图一：删掉「密码管理」按钮；导航区第二行剩「关于 / 版本 / 按站点设置」两个，各占一半宽，字不再被截成 `…`（r51 并成三等分时字太长被截是这轮顺带修掉的）。
- 图二：删掉「文字大小」整段（标题 + − / 百分比 / + 一行）。`textSizePercent` 字段与落盘不动，浏览器仍读它，缺省 100%。
- 图三：「更新全部规则源」「手动过滤规则」原来上下叠着、各自内容宽，改成同一排、各占一半宽（高 36、字 14，与导航区按钮同款）。
- 图四：强调色那行 `Row()` 没给间距，6 个圆点贴在一起；改成 `Row({ space: 8 })`。
- 图五：删掉「保存设置」按钮，改自动保存——新增 `autoSave()`（悄悄调 `saveSettings(true)`），开关行（`toggleRow`，全页的开关都走它）、主题三按钮、强调色圆点、搜索引擎选择，改完就立即落盘；文本框这类没接自动保存的，退出时 `aboutToDisappear` 还会再存一次兜底。备份与恢复（导出/恢复设置、导出/导入主题）没动。

## 3.1.80-r53（搜索引擎换行全露出来；删定时下载/Drive/导入 Cookies；书签挪到底栏，★收藏删掉）

用户反馈（三张截图 + 追了一句“收藏也删除”）：
1. 搜索引擎加上百度和必应。
2. 图二直接删除。
3. 图三那个书签做到下面那个悬浮底栏里面。
4. 收藏也删除。

改法：
- 搜索引擎（`Settings.ets`）：Bing、百度本来就在 `SEARCH_ENGINES` 列表里（第 2、第 4 个），但选择器是横向滚动，只露出 Google，右边滑不到。改成 `Flex({ wrap: FlexWrap.Wrap })` 自动换行，8 个引擎一次全露出来（Google、Bing、DuckDuckGo、百度、Yandex、Brave、Startpage、雅虎），不用再横滑。
- 图二（`Settings.ets` 的「其他」组）：删掉「定时下载」「Google Drive 文件夹下载」「导入 Cookies」整段（标题 + 粘贴框 + 导入按钮）；`cookieText` 字段、`importCookies()` 方法、`CookieImporter` 导入随之上线删除。定时下载页（`SchedulerPage`）、Drive 页（`DriveBrowser`）本身没删，只是设置里不再有入口。
- 书签挪到底栏（`BrowserLite.ets`）：底部悬浮栏从 3 个 Tab 加到 4 个——下载、放大镜、书签（`sys.symbol.bookmark`）、更多；书签插在 更多 前面，点它进书签列表页。更多菜单里「书签」那项随之删掉。
- ★收藏也删：更多菜单里「★收藏 / 书签」那整行都没了（两项各有去处：书签去了底栏，收藏直接删）；`onBookmark` / `onBookmarks` 两个 prop 与回调、`addBookmark()` 方法、`BookmarkStore` 导入随之上线删除。更多菜单剩 隐私/桌面、阅读/标签、历史/本站设置、保存网页/已捕获、设置。

## 3.1.80-r54（搜索引擎字色、宽页面禁横滑、删备份与恢复、删桌面、底栏书签换标签）

用户反馈（三张截图 + 追了一句“把桌面删了还有悬浮底栏书签删除换成标签”）：
1. 图一：浏览器页面很宽，可以左右滑动。
2. 图二：删了。
3. 图三：看不见字。
4. 把桌面删了。
5. 悬浮底栏书签删除，换成标签。

改法：
- 图三（`Settings.ets`）：搜索引擎按钮原来没给字色——选中那个是蓝底，默认白字能看见；没选中的是白底（`Theme.surface()`），默认白字落在白底上，字就看不见了（这也是 r53 以前横滑也看不见百度/Bing 的真原因，不只是藏在右边）。现在显式给字色：选中白字配蓝底，未选中系统主文字色配白底。
- 图一（`BrowserLite.ets` 的 `fixPageWidth`）：pornhub 的 viewport 本来就是 `width=device-width, initial-scale=1.0, maximum-scale=5.0`，修 meta 那条路走不通，页面还是超宽（有元素定宽溢出）。现在只要测到 `scrollWidth > innerWidth * 1.05`，不管 meta 对不对，都给 html 和 body 加 `overflow-x: hidden`，页面就不能左右滑了。通用规则，不针对特定站。
- 图二（`Settings.ets`）：删掉「备份与恢复」整段（导出设置 / 恢复设置 / 导出主题 / 导入主题）；`SettingsBackup` 导入随之上线删除。
- 桌面（`BrowserLite.ets` 的 `MoreMenuDialog`）：删掉「桌面」按钮，隐私那行只剩「隐私」；`desktopMode` / `onDesktop` 两个 prop 与回调随之上线删除。桌面模式本身还在（本站设置里的桌面开关、UA 切换都没动），只是更多菜单里不再有入口。
- 底栏书签换标签（`BrowserLite.ets`）：底栏第 3 个图标从书签换成标签（`sys.symbol.square_and_square`，旁边带标签数，和放大镜的抓取数一个样式），点它打开标签管理；`handleBottomTabAction` 的 index 2 从书签列表改成 `openTabsDialog()`。更多菜单里的「标签」那项没动。（图标名注意：`square.on.square` 这种带点的写法编译不过，`square_on_square` 这个名字不存在，SDK 里重叠方块的真名是 `square_and_square`。）

## 3.1.80-r55（新建下载弹窗接真沉浸光感；推特链接进编辑器就认出文件名）

用户反馈（一张截图 + 追了一句“而且不能识别推特媒体文件名字”）：
1. 这个弹出窗口没有接入沉浸光感材质。
2. 不能识别推特媒体文件名字。

改法（全在 `DownloadList.ets`）：
- 弹窗接材质：新建下载原来是自绘遮罩——卡片上挂的 `.systemMaterial()` 在普通 Column 上不渲染（只在弹窗类组件里生效），`Theme.glass()` 又只是半透明纯色，所以看起来是实心白卡。按 r14 任务菜单的路子改成真 `@CustomDialog`（`NewDownloadDialog`）：数据 + 回调传参，输入框用弹窗内部 `@State` 存，点 开始下载 才把值传回页面；材质挂在 Controller 上（`systemMaterial: Theme.materialOrFallback()`，和任务菜单、更多菜单同一种玻璃）。`openEditor()` 改走 `openEditorDialog()`，`confirmAddDownload()` 三处关编辑器改走 `closeEditor()`，返回键（`closeTopDialog`）也走 `closeEditor()`。失败时（链接不对、X 解析不到）弹窗不关，留在原地改链接——和原来一样。
- 推特文件名：下载时文件名本来就是认得出来的（`TwitterResolver.fileBaseName` = 用户名_推文ID，之前真机下过 `yanzhendadas_…mp4`），只是编辑器里文件名框是空的，用户看不见。现在 `openEditor()` 里推特链接直接预填好（`用户名_推文ID.mp4`），进编辑器就能看见、能改；清空了再点 开始下载，`confirmAddDownload()` 还会按老办法自动生成。非推特链接还是空（自动）。

## 3.1.80-r56（下载完了却显示 0 B、进度条不实时）

用户反馈（一张下载列表截图）：任务名是 `chastity_april_2124216275945623941.mp4`、状态已完成，但显示“已下载 0 B / 总计 35.7 MB”、进度条是空的；进度条也不是实时的。

根因（全在 `DownloadEngine.ets`，三处一起修，单修一处不够）：
- `addTask` 探针时只要服务器支持 Range 就建分段并存库（`downloaded=0`）。下载中途一旦降级单次拉取（服务器不支持 Range），内存里分段清了，库里的分段还在（`downloaded=0`）。
- 下次启动加载（`init()`）时，非 HLS 任务一律用库里分段的和覆盖 `downloadedSize`，35.7 MB 就被写回 0 B，列表就显示“已完成却 0 B”、进度条也是空的——进度条不实时和 0 B 是同一个根，都是已下载字节数被盖掉了。
- 改法：① `init()` 里已完成的任务直接写 `downloadedSize = totalSize`，不再用分段的和；② `onTaskCompleted()` 完成时先把 `downloadedSize` 写成总量再落库；③ 降级单次拉取时把库里残留的 `downloaded=0` 分段一起删掉（`resetSegments(task.id, [])`）。①②让已经下完的任务（包括图里那个）下次打开列表就显示满格；③让以后降级的不再留脏分段。
- 进度不实时：进度事件节流从 1000ms 改回 500ms（r4 之前就是 500ms，r4 为省 CPU 改到 1 秒；用户要实时，改回去）。

## 3.1.80-r61（HLS 支持 fMP4 + MissAV 媒体认不出名字）

用户反馈（两张）：① 下载列表里一条 fMP4 任务失败，红字“暂不支持 fMP4 分片（#EXT-X-MAP），仅支持 TS 分片”；② MissAV 的媒体认不出名字（上一条失败任务就叫 `Wait a moment, loading..._480p_811b.ts`）。

根因与改法：
- **fMP4（`HlsDownloader.ets` + `DownloadEngine.ets`）**：以前清单里一见 `#EXT-X-MAP` 就直接抛错。现在解析它：`parseMediaPlaylist` 取出 MAP 的 URI 与 BYTERANGE（`init.mp4` / `init.mp4",BYTERANGE="720@0"`），`start()` 下载时先拉初始化分片写到文件头（带 BYTERANGE 时用 `fetchRange` 按区间拉，必须是 206；3 次重试），再依次写媒体分片，拼出来就是一个能播的 MP4。成品改叫 `.mp4`：建任务时嗅探到的清单里有 `#EXT-X-MAP` 就直接叫 `.mp4`；清单还没拉到的，在 `start()` 认出 fMP4 后改名并落库。媒体分片的独立 `#EXT-X-BYTERANGE` 行仍不支持（明确报错，不产出坏文件）；AES-128 加密的媒体分片仍按原来解密，初始化分片不解密。
- **MissAV 命名（`UrlUtils.ets` + `BrowserLite.ets`）**：MissAV 走 Cloudflare，媒体只能靠嗅探；嗅探时页面标题还是 `Wait a moment, loading...` 这种加载占位，文件名就被写成了占位名。两处修：① `titleAsPrefix` 按子串认占位标题（`wait a moment` / `just a moment` / `checking your browser` / `attention required` / `please wait` / `请稍候` / `正在加载` / `加载中`，以及单独的 `loading...`），认出来就不当标题用；Node 验过真标题（`【個人撮影】…`、`松本一香 - MissAV`）不受影响。② 抓取组装前用当前标题重新算名：嗅探到的链接文件名是嗅探时算的（那时标题可能还是占位），现在页面已加载、标题是对的，按 URL 原名重新判一次，是通用/哈希名就用当前标题兜底，真名不动；fMP4（清单里有 `#EXT-X-MAP`）的成品改叫 `.mp4`。

## 3.1.80-r62（点播放跳到别的网站：拦截跨站跳转）

用户反馈：MissAV 点播放会跳到别的网站。

根因：这类站点的播放按钮上挂了广告跳转（`window.open` 弹新窗口，或 `location.href` 整页跳走）。以前的弹窗拦截只认“是不是用户手势”不认域——点播放本身就是一次点击，广告借着这个手势放行了；`onInterceptRequest` 只拦黑名单里的域，不在名单里的广告域拦不住。SDK 里 `onLoadIntercept`（主框导航）和 `onWindowNew`（新窗口）之前都没接。

改法（三处都堵上，`BrowserLite.ets` + `AdBlocker.ets` + `UrlUtils.ets`）：
- **主框导航**：接 `onLoadIntercept`，只看主框导航；目标站（可注册域）与当前页不同站就拦掉（返回 true），留在当前页，弹提示“已拦截跳转到 xxx”。同站导航放行。
- **新窗口**：接 `onWindowNew`，跨站新窗口不建窗口（`handler.setWebController(null)`），弹提示；同站新窗口在当前页打开。
- **`window.open`**：`popupBlockScript` 改成手势 + 同站双条件才放行，跨站 `window.open` 直接返回 null。
- 可注册域：新增 `UrlUtils.registrableDomain`（最后两段），`www.missav.ws` 与 `missav.ws` 视为同站，`missav.ws` 与 `ad.com` 视为跨站。
- 保险：应用自己调 `loadUrl`（地址栏 / 切标签 / 刷新）时记下时间，`onLoadIntercept` 在 500ms 内放行，防止万一 `loadUrl` 也触发拦截时把用户自己输的网址拦掉。7 处 `loadUrl` 改走新 `loadUrlApp`。

## 3.1.80-r63（点播放跳 /pop 中间页：拦跳转器里包的跨站地址）

用户反馈（截图 09:56）：MissAV 点播放后地址栏变成 `https://missav.ws/pop?url=https%3A%2F…`，视频黑屏播不出来，往下一滑就卡住划不动。

根因：`/pop?url=` 是站内跳转器——域名还是本站（missav.ws），真正的广告站在 `url=` 参数里，所以 r62 的跨站拦截没拦它；落到这个中间页上，视频黑屏、页面也划不动。

改法（`UrlUtils.ets` + `BrowserLite.ets`）：`onLoadIntercept` 再查一层跳转器——新增 `UrlUtils.redirectorTarget`，解出 `url` / `u` / `target` / `redirect` / `to` / `dest` / `destination` / `link` 参数里包的真实目标地址（URL 解码，必须是 http(s) 开头），再判一次跨站：目标与当前页不同站就拦掉、弹提示。同站目标放行。Node 验过：`/pop?url=https%3A%2F%2Fad-example.com%2Fpage` 解出 `https://ad-example.com/page`；普通视频页、非 URL 值不触发。

## 3.1.80-r64（嗅探到的文件不对：按实际时长选最长的视频）

用户反馈（截图 10:05）：MIRD-237 那条只下了 898.1 KB——完整视频不可能这么小，嗅探到的是短片/预览，不是主视频；127.4 MB 那条（Pornhub）是对的。

根因：`grabVideoScore` 只看 URL 里有没有 `master`、清晰度、是不是 m3u8，完全不看时长。r60 要的是“时间最长的那个”，但打分根本没量时长——30 秒预览只要地址里带 `master` 或清晰度高，就能把主视频挤掉。

改法（`BrowserLite.ets`，只动打分）：
- 新增 `playlistDurationSeconds`：把清单里所有 `#EXTINF:<秒>,` 加起来得总时长；主清单没有 `#EXTINF` 返回 0。
- `grabVideoScore`：时长当主因子，秒数 x1000 加分（2 小时主视频 +7200000，30 秒预览 +30000）；`master` 加分从 10 万降到 5 万（以前太大，短预览靠它压过主视频）；主清单没 `#EXTINF`、时长算 0，但主清单就是主视频，按 1 小时（3600 秒）算兜底，不然会被几分钟的预告片压过。
- Node 验过：30 秒预览（带 master）81220、5 分钟预告 301220、2 小时主视频（媒体清单）7200980、2 小时主视频（主清单）3650500，主视频全赢。

## 3.1.80-r65（MIRD-237 下出 HTTP 404：同分时新地址替换旧地址）

用户反馈（截图 10:11）：MIRD-237 那条失败 HLS 流、已下载 0 B，红字 HTTP 404。

根因：MissAV 的流地址是带时效签名的临时地址，播放器会悄悄换成新签名的地址；但三处“只留最优”都用“严格大于”才替换，同分的新地址就被旧的过期地址挡在外面——`addFoundMediaToGrabList` 的最优检查（`<=` 直接 return）、同 key 替换（`<=` 不替换）、`grabCurrentPage` 的 `bestByKey`（`>` 才替换）、预填排序（稳定排序同分留旧的）。旧地址一直留在列表里，下载就 404；“重新下载”复用同一个旧地址，也一样 404。

改法（`BrowserLite.ets`，只动“同分时谁赢”）：
- `addFoundMediaToGrabList` 最优检查：同视频（同 key）的新地址放行，不被同分拦住；不同视频分低的仍不要。
- `addFoundMediaToGrabList` 同 key 替换：`<=` 改 `<`，同分也替换（新地址更新鲜）。
- `grabCurrentPage` 的 `bestByKey`：`>` 改 `>=`，同分也替换（后到的链接更新鲜）。
- 预填 `sniffedOrdered`：先倒序再按分排，同分取最新地址。

## 3.1.80-r66（video.ts 认不出名字 + HLS 403 + 侧滑返回退到下载列表）

用户反馈（截图 10:20）：HNDS-041 那条叫 `video.ts`（没认出名字）、失败 HLS 流 HTTP 403；另：浏览器侧滑返回本该回上一个网页，却直接退到下载列表。

根因与改法（`UrlUtils.ets` + `Grabber.ets` + `BrowserLite.ets`）：
- **名字**：`isGenericMediaName` 的通用词表里没有 `video`，`video.ts` 整串只有一个 `video`，不认是通用名，标题兜底不触发。补上 `video` / `vid` / `movie` / `film` / `clip` / `play` / `stream` / `watch` / `videoplay` / `player`——只有整串都是通用词才算（`video.ts`、`video_720p.mp4`），`myvideo_2024` 里 `myvideo` 不是 `video`，不误伤真名。
- **403**：下载器发请求时 Cookie 只按链接地址（CDN 域）取（`WebCookieManager.fetchCookieSync(link.url)`），认身份的 Cookie 常在页面主域（missav.ws）上，CDN 域取不到，CDN 回 403。改成两边都取再合并（新增 `Grabber.mergeCookies`，同名以后一份——链接域——为准）；User-Agent、Referer、Origin 本来就发，不动。
- **侧滑返回**：`onBackPress` 本身顺序是对的（关弹窗 → 网页后退 → 回下载列表），但全靠 `webController.accessBackward()`，MissAV 这类跳转/单页导航它认不出有历史，就直接退到下载列表；`canGoBack` 声明了却从来没更新过。自己维护返回栈兜底：`TabInfo` 加 `history: string[]`（每标签自己的栈），`syncCurrentUrl` 检测到新地址时把旧地址压栈（回退导航不压，防来回兜圈；上限 50 条），`onBackPress` 里原生后退不行时从栈顶取上一页 `loadUrlApp` 回去，再没有才回下载列表。

## 3.1.80-r67（HLS 403 还在：下载器 UA 与浏览器不一致 + 重新下载丢身份信息）

用户反馈（截图 10:27）：r66 装上后 HNDS-041 名字对了（标题出来了），但还是 HTTP 403。另用户发了松本一香女优页（`missav.ws/dm389/cn/actresses/松本一香?sort=saved`）让去看——女优页与 MIRD-237 视频页都打得开，流地址是播放器 JS 动态拉的、静态 HTML 里没有，确认必须靠嗅探、403 是下载时 CDN 拒了下载器。

根因与改法（`HttpClient.ets` + `BrowserLite.ets` + `DownloadList.ets`）：
- **UA 不一致**：Web 没设 `userAgent`，浏览器发的是鸿蒙默认 UA；下载器发的是写死的 Pixel 8 / Chrome 131 UA。有些站把会话/Cookie 绑在 UA 上，两边对不上就 403。改法：`HttpClient` 加 `webUserAgent` 静态字段，`BrowserLite.onPageEnd` 里用 `navigator.userAgent` 抓浏览器真实 UA 存进去，下载时优先发它（其次才是设置里的自定义 UA）。UA 抓到之前仍用默认 UA。
- **重新下载丢身份**：`DownloadList` 的“重新下载”只传了 `addTask(task.url)`，任务里存的 `referer` / `cookies` / `additionalHeaders` / `playlistText` 全丢了，裸地址去拉流，CDN 直接 403。改成把旧任务这四项都传给新任务。“重试”复用原任务对象、身份信息本来就在，不动。注意：时效签名地址过期后重下仍会失败（得回浏览器重新嗅探新地址），这处只修“身份丢了”的问题。

## 3.1.80-r212（我改，2026-11-24 00:15，.hap 8,765,507 B，versionCode 171）
- 设置页大扫除（用户要求）：① 玻璃厚度那行改成“沉浸光感”按钮，移到旁边和“薄 ▼”并排（点它和点下拉一样，都弹厚度菜单）；② 删掉一批解释说明：沉浸光感诊断文（两处）、“改完返回浏览器即生效”、智能下载说明、EasyList 预置说明、下载路径说明（当前路径 + 文件直接下载…）、后台保活通知说明、UA 说明；③ 整个主题/强调色区删了（浅色/深色/跟随系统 + 色块 + 当前强调色）；④ 整个限速区删了（全局限速输入 + 按站点限速 + 已加的限速列表）；⑤ 浏览器 UA 区隐藏了（UA 输入框 + 恢复默认 UA 按钮 + 说明），customUa 设置本身还在 store 里，只是设置页不显示。限速/主题/强调色的 state 和方法还在代码里（没删底层设置，只是 UI 不显示），不影响编译。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（versionCode 171；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r212 备份在 harmony-1dm-lite-3.1.80-r212b/），交付 goal 目录 + 源码 zip `-r212.zip`（15,656,575 B）。
- 待真机验证：外观区是不是只剩“沉浸光感”按钮 + “薄 ▼”并排，点“沉浸光感”是不是弹厚度菜单；主题/强调色、限速、浏览器 UA、那些说明文字是不是都不见了。

## 3.1.80-r211（我改，2026-11-24 00:03，.hap 8,794,452 B，versionCode 170）
- 设置页按钮终于看得见了（用户反馈：设置里这些按钮没改，还是裸文字）：
  原因：r210 只统一了字号，没动底色。设置页 16 个分区卡片全是不透明白（`Theme.surface()`），白磨砂玻璃按钮贴白卡片完全隐形，只剩黑字——和任务卡片是同一个毛病。已把 16 个分区卡片底都改成浅灰 `#E9E9EB`（浅色模式，和任务卡片一样；深色模式保持 `#1E1E1E`），白玻璃按钮现在能看清是药丸了，和上面顶栏按钮一样。按钮本身的字号 13 / 玻璃 / 模糊 r210 已统一，不用再改。
- 编译：一次通过，BUILD SUCCESSFUL（35s）。hap 已验（versionCode 170；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r211 备份在 harmony-1dm-lite-3.1.80-r211b/），交付 goal 目录 + 源码 zip `-r211.zip`（15,634,219 B）。
- 待真机验证：设置页各分区卡片底是不是浅灰、里面按钮（清除缓存/添加/浅色/深色/100% ▼/恢复默认 UA 等）是不是白磨砂玻璃药丸、和顶栏一样。

## 3.1.80-r210（我改，2026-11-23 23:54，.hap 8,793,348 B，versionCode 169）
- 全应用按钮统一成上面顶栏按钮的样式（用户要求：卡片里的按钮做成和上面一样，设置里的按钮也是）：
  ① 任务卡片：GlassButton 撤掉，改回普通 Button，和顶栏按钮完全一样的修饰（padding 18 / 高 40 / 圆角 20 / 字号 13 / systemMaterial + 白磨砂玻璃 + 深字 + Thin 模糊），不加描边、不加渐变 overlay；卡片底保持浅灰 #E9E9EB（浅色模式），白玻璃看得见。“⋯”仍是 bindMenu 系统菜单。GlassButton.ets 已删（没别处用）。
  ② 设置页：全部 27 个按钮字号统一成 13（原来有的没写字号、有的 14、材质档位那个是 16）；强调色色块按钮（空字）和一条正文 Text（14）不动。
- 编译：一次通过，BUILD SUCCESSFUL（37s）。hap 已验（versionCode 169；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r210 备份在 harmony-1dm-lite-3.1.80-r210b/），交付 goal 目录 + 源码 zip `-r210.zip`（15,610,931 B）。
- 待真机验证：任务卡片里按钮和上面顶栏按钮是不是一样；设置页各按钮字号是不是统一、和顶栏一样。

## 3.1.80-r209（我改，2026-11-23 23:48，.hap 8,805,527 B，versionCode 168）
- 任务卡片行内按钮改成模拟派 GlassButton（用户给的方案）：新增 `components/GlassButton.ets`（Text 底，全透明底色 + `BlurStyle.Thin` + 1px 描边 + 135° 渐变光感层 overlay，明暗两套字色/描边，`isDarkBg` 按 `Theme.isDark()` 传）。卡片里主操作（打开/暂停/继续/开始/重试）和“⋯”触发按钮都改成 GlassButton；“⋯”上的 `bindMenu` 保留，菜单仍是系统 Menu 真材质。
  实现时踩了两个坑（已修）：① `.overlay()` 不接受直接传 Column，须用 `@Builder` 包一层光感层再传；② API 23 起 `@Prop` 不能修饰函数类型，`onTap` 改成普通字段（父组件构造时传入，不影响使用）。
- 编译：两次失败后通过，BUILD SUCCESSFUL（27s）。hap 已验（versionCode 168；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r209 备份在 harmony-1dm-lite-3.1.80-r209b/），交付 goal 目录 + 源码 zip `-r209.zip`（15,594,165 B）。
- 待真机验证（按用户给的验收清单）：① 滚动卡片背后内容，按钮里的模糊是否跟着动（不跟说明 Web/列表是独立 surface，blur 采样不到，退回实心）；② 按钮能不能点（overlay 的 hitTestBehavior 已加）；③ 浅色底上边框看不看得见；④ “⋯”点后菜单是不是真材质、点菜单项是不是执行并自动关闭。

## 3.1.80-r208（我改，2026-11-23 23:35，.hap 8,792,127 B，versionCode 167）
- 任务卡片操作按钮改成混合方案 A（用户给的方案）：高频主操作留行内模拟按钮，低频操作折叠进系统 Menu（真材质来自 Menu 容器）：
  行内只留一个主操作药丸（已完成→打开；下载中→暂停；已暂停→继续；排队→开始；失败→重试）+ 一个“⋯”触发按钮；点“⋯”弹出系统 Menu（`bindMenu` 纯数据数组，`taskMenuItems(task)` 按任务动态拼：导出 / 转MP4（非 mp4 才有）/ 提音频 / 哈希 / 查看（文本文件才有）/ 重新下载（已完成或失败才有）），菜单项点后自动关闭，材质是 Menu 容器自己的真材质。`重新下载` 的逻辑抽成 `redownloadTask(task)`（带旧任务身份信息，不然只传裸地址 CDN 会 403）。
- 编译：一次通过，BUILD SUCCESSFUL（32s）。hap 已验（versionCode 167；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r208 备份在 harmony-1dm-lite-3.1.80-r208b/），交付 goal 目录 + 源码 zip `-r208.zip`（15,535,475 B）。
- 待真机验证：卡片里是不是只剩主操作 + “⋯”；点“⋯”弹出的菜单是不是真材质（看菜单背后那行内容是不是模糊着、还能感知到）；点菜单项是不是执行对应操作并自动关闭。

## 3.1.80-r207（我改，2026-11-23 23:30，.hap 8,799,785 B，versionCode 166）
- 任务卡片里的按钮改成和上面顶栏按钮一样的效果（用户反馈：r206 的浅灰药丸还是和上面不一样）：
  原因：r206 的浅灰 `rgba(128,128,128,0.18)` 在白卡片上只有 18% 灰，太淡，远不如上面顶栏白磨砂玻璃在浅灰页面底上那么清楚。根本问题是卡片是白的、白按钮贴白卡片看不见，改按钮颜色治标不治本。本版改卡片底：浅色模式卡片底由纯白改成浅灰 `#E9E9EB`（比页面底 `#F5F5F5` 略深，卡片和页面仍能区分），按钮恢复成白磨砂玻璃 `Theme.glass()`——和上面顶栏按钮完全一样的组合（白玻璃药丸 + 浅灰底）。深色模式卡片底不变（`#1E1E1E`），白玻璃在深色卡片上本来就看得见。
- 编译：一次通过，BUILD SUCCESSFUL（35s）。hap 已验（versionCode 166；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r207 备份在 harmony-1dm-lite-3.1.80-r207b/），交付 goal 目录 + 源码 zip `-r207.zip`（15,512,793 B）。
- 待真机验证：任务卡片底是不是浅灰、卡片里按钮是不是和上面顶栏一样的白磨砂玻璃药丸。

## 3.1.80-r206（我改，2026-11-23 23:25，.hap 8,799,250 B，versionCode 165）
- 任务卡片里的操作按钮改成灰底药丸（用户反馈：上面顶栏按钮和下面卡片里的按钮效果不一样）：
  原因：上面顶栏按钮在浅灰页面底（`Theme.background()`）上，白磨砂玻璃看得见；下面卡片里的按钮（打开/导出/提音频/哈希等 11 个）在**不透明白卡片**（`Theme.surface()`）上，白磨砂玻璃贴白卡片完全隐形，只剩黑字，看着像裸文字。已把卡片里 11 个操作按钮的底由 `Theme.glass()` 改成浅灰 `rgba(128,128,128,0.18)`（和弹窗按钮同款），在白卡片上能看清是药丸按钮；另补一个漏网的“重新下载”按钮（它连底色都没有，是默认实色蓝按钮，一并改成灰底药丸）。
- 编译：一次通过，BUILD SUCCESSFUL（28s）。hap 已验（versionCode 165；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r206 备份在 harmony-1dm-lite-3.1.80-r206b/），交付 goal 目录 + 源码 zip `-r206.zip`（15,492,768 B）。
- 待真机验证：任务卡片里 打开/导出/提音频/哈希 等是不是灰底药丸、看得清；顶栏按钮不变。

## 3.1.80-r205（我改，2026-11-23 23:14，.hap 8,799,480 B，versionCode 164）
- 新增 MaterialButton 组件（用户要求：参照 HarmonyX，把按钮收成一个组件）：
  新增 `components/MaterialButton.ets`，一个定型磨砂玻璃按钮组件（`MaterialButton`，label/onTap/fontSize/btnHeight/selected/disabled），新按钮直接用 `<MaterialButton label='下载' onTap={...} />`，选中态蓝字。另注：本想用 `@Extend(Button)` 的 `glassButton()` 把 88 个现有按钮的内联修饰符收成一处，但本 SDK 的 `@Extend` 跨文件引用不生效（编译报 `glassButton does not exist on ButtonAttribute`，清缓存重编也一样），已全部还原回 r204 的内联写法；现有按钮的样式值仍集中在 `Theme.glass()` / `Theme.material()`，改那两处即改全应用。另修：迁移脚本把 `.glassButton()` 后面的 `if`/`Text`/`Button` 挤到同一行导致多处 `';' expected`，已补换行；`onStateChange` 的 event 参数加类型注解会报 10605040（对象字面量不能当类型），已恢复不注解（r204 原样，能编过）。
- 编译：一次通过，BUILD SUCCESSFUL（31s）。hap 已验（versionCode 164；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r205 备份在 harmony-1dm-lite-3.1.80-r205b/），交付 goal 目录 + 源码 zip `-r205.zip`（15,423,813 B）。
- 待真机验证：同 r204（各页按钮字看得见、磨砂玻璃、无蓝底）；新组件本身无界面变化。

## 3.1.80-r204（我改，2026-11-23 22:48，.hap 8,799,183 B，versionCode 163）
- 按钮字看不见修好了（用户反馈：下载列表顶栏按钮变白框、字没了；问“字体颜色不会变嘛”）：
  原因：r203 把按钮底改成磨砂白玻璃（`Theme.glass()`）后，按钮字还是默认的**白色**（ArkUI Button 默认白字、蓝底时才看得见），白字贴白底就隐形了。已给全工程 82 个磨砂玻璃按钮补上深色字（`.fontColor(Theme.text())`，浅色模式黑字、深色模式白字）；选中态的按钮（书签文件夹、历史条数、搜索引擎）选中时白字也同样隐形，改成蓝字（`#007AFF`）区分；浏览器页快捷方式的 +/齿轮两个白图标也改深色。另修两个误伤：`Theme.text()` 深色模式的字色与状态栏图标色被批量替换误改成蓝色，已改回 `#FFFFFF`（ArkTS 里 `Color.White` 是枚举不是字符串、不能直接当 string 用，编译会报 10505001）。
- 编译：第一遍报 6 处 10505001（上述 Color 枚举当 string 用），改回 `#FFFFFF` 字符串后一次通过，BUILD SUCCESSFUL（28s）。hap 已验（versionCode 163；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r204 备份在 harmony-1dm-lite-3.1.80-r204b/），交付 goal 目录 + 源码 zip `-r204.zip`（15,296,719 B）。
- 待真机验证：下载列表顶栏 浏览器/设置/退出/下载 字是不是深色、看得见；各页按钮字是不是都看得见、选中态蓝字是否清楚；深色模式字是不是白色。

## 3.1.80-r203（我改，2026-11-23 22:43，.hap 8,789,544 B，versionCode 162）
- 按钮去蓝底（用户反馈：图一图二的按钮还是蓝色，图三下拉菜单才是对的沉浸光感，图五是系统参考效果）：
  原因：r200/r201 给按钮加的是半透明**蓝色**底（`Theme.withAlpha(Theme.accent(), 'B3')`，70% 不透明强调色），所以看着还是浅蓝；下拉菜单用的是半透明**白**底（`Theme.glass()`）+ 模糊，才是图三那种磨砂玻璃。已把全工程 98 处蓝色底/蓝色材质 tint 全部换成中性磨砂玻璃底（`Theme.glass()`）+ 无 tint 材质（`Theme.material()`），按钮不再是蓝色，和下拉菜单、系统侧栏一个观感。选中态（书签/历史/搜索引擎）靠蓝字区分，不再靠蓝底；主题预览的色块本身是调色板，不动（仍显示强调色）。
- 编译：一次通过，BUILD SUCCESSFUL（35s）。hap 已验（versionCode 162；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r203 备份在 harmony-1dm-lite-3.1.80-r203b/），交付 goal 目录 + 源码 zip `-r203.zip`（15,245,138 B）。
- 待真机验证：各页按钮是不是磨砂白玻璃、不再是蓝色；选中态靠蓝字区分是否清楚；下拉菜单同 r202。

## 3.1.80-r202（我改，2026-11-23 22:38，.hap 8,798,182 B，versionCode 161）
- 下拉菜单选中项去蓝底（用户要求）：选中项的浅蓝底（`rgba(0,122,255,0.12)`）删掉，改透明底，选中只靠蓝字（`#007AFF`）区分；圆角小药丸的 borderRadius/margin 也随之去掉（没底色就用不上了）。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（versionCode 161；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r202 备份在 harmony-1dm-lite-3.1.80-r202b/），交付 goal 目录 + 源码 zip `-r202.zip`（15,222,401 B）。
- 待真机验证：下拉菜单选中项无蓝底、只蓝字；其余同 r201。

## 3.1.80-r201（我改，2026-11-23 22:28，.hap 8,798,522 B，versionCode 160）
- 补漏 + 下拉菜单改系统侧栏材质样式（用户反馈）：
  ① r200 的脚本漏了三个按钮（恢复默认 UA、按站点设置、清除网页存储——链写在多行、脚本的 Button( 截断没扫到），这三个补上半透明强调色底 + `backgroundBlurStyle(BlurStyle.Thin)`；复核全工程已无“有 systemMaterial 但无底色、无模糊”的实色蓝按钮。
  ② 4 个下拉小按钮（100% ▼ 等）底色由不透明 `Theme.surface()` 改 `Theme.glass()` 半透明 + 模糊，去掉白底硬边框感。
  ③ 下拉菜单改系统侧栏材质样式：菜单卡片底色 `Theme.glass()` + `backgroundBlurStyle(BlurStyle.Thick)`（磨砂玻璃、透出后面内容），圆角 16→24、阴影更柔（radius 24、色更淡）、上下内边距 6→8；选中项高亮改圆角小药丸（borderRadius 12、左右各留 8 边距）。
  ④ 分隔线：按用户要求改成“选中项上下不画线”——细分隔线只画在两个都未选中的项之间（`item !== current && items[index+1] !== current` 才画），颜色也改淡（`rgba(128,128,128,0.18)`，原来 0.3 偏黑），选中高亮处干净无切线，和系统下拉一致。
- 编译：一次通过，BUILD SUCCESSFUL（24s）。hap 已验（versionCode 160；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r201 备份在 harmony-1dm-lite-3.1.80-r201b/），交付 goal 目录 + 源码 zip `-r201.zip`（15,206,168 B）。
- 待真机验证：三个按钮是不是半透明磨砂蓝；100% ▼ 小按钮是不是磨砂玻璃、无白底硬边；下拉菜单是不是磨砂玻璃卡片、选中项高亮干净、选中项上下无分隔线、其余项之间有淡分隔线；各页按钮外观无异常。

## 3.1.80-r200（我改，2026-11-23 22:17，.hap 8,796,631 B，versionCode 159）
- 沉浸光感没生效的根因修好了（用户反馈蓝色按钮与下拉菜单全是实色）：
  ① **档位枚举看反了**：`Theme.material()` 里 `getGlobalMaterialLevel()===0` 就返回 undefined，但官方枚举 EXQUISITE=0 是**高算力**（Mate 80 Pro 就是 0），不是最低档；之前这层误判让旗舰机上 material() 永远返回 undefined，所有 systemMaterial 全是空操作。已删掉这层误判（档位只决定效果强弱，能不能用只看 `isImmersiveMaterialSupported()`），materialDiagnostic() 的档位文案也一并改对。
  ② 下拉菜单：4 个下拉的 bindPopup 都加上 `systemMaterial: Theme.material()`，菜单内容底色由 `Theme.surface()` 改透明（不透明底会把弹窗材质盖掉）。
  ③ 内容区按钮官方 systemMaterial 本来就不生效（只在标题栏/底部页签栏/弹窗里渲染），所以 89 个按钮改走 `backgroundBlurStyle(BlurStyle.Thin)` + 半透明强调色底（`Theme.withAlpha(Theme.accent(), 'B3')`，70% 不透明）——默认蓝按钮（下载列表顶栏、设置页各操作按钮等 81 个）直接加半透明底 + 模糊，选中态变蓝的 7 个（书签/历史/搜索引擎）强调色分支也改半透明 + 模糊，主题预览色块同理。
- 小艺链接核对过：它给的 `setMaterialEnabled` 与 `ImmersiveMaterial.ULTRA_THIN` 静态写法是 API 23 的，API 26 本地 SDK 里没有，不能用；应用级开关在 API 26 是 module.json5 的 `ohos.arkui.UIMaterial.state`，这次没加（它只管 Chip/Select/Toggle 这类，不管内容区 Button）。小艺确认 Mate 80 Pro 完全支持沉浸光感、也确认了生效范围限制（内容区 Button 不生效、弹窗/Toggle/Select/Slider 全页生效）。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（versionCode 159；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r200 备份在 harmony-1dm-lite-3.1.80-r200b/），交付 goal 目录 + 源码 zip `-r200.zip`（15,175,618 B）。
- 待真机验证：下拉菜单打开是不是毛玻璃（能透出后面内容）、蓝色按钮是不是半透明磨砂蓝、不再是实色蓝；各页按钮外观无异常。

## 3.1.80-r199（我改，2026-11-23 22:08，.hap 8,768,670 B，versionCode 158）
- 背景图取消（用户要求）：设置页的太空壁纸撤掉——Stack 包裹改回单独 Scroll、页面底色由透明改回 `Theme.background()`、16 个分区卡片底色由 `Theme.glass()` 改回不透明的 `Theme.surface()`；`bg_space.jpg` 资源文件也删了，包里不再有它。
- 强调色按钮补材质 tint：复核发现主题预览页有一处强调色色块按钮（`ThemePreview.ets`，底色是动态的 `this.theme.accentColor`）只加了不带 tint 的材质，改成 `Theme.material(this.theme.accentColor)`，色块的蓝色保住了。其余强调色按钮（书签文件夹筛选、历史条数筛选、搜索引擎选择，都是选中态变蓝）早就是带 tint 的条件材质（`cond ? Theme.accent() : ''`），不用动。
- 编译：一次通过，BUILD SUCCESSFUL（22s）。hap 已验（versionCode 158；百度图标 0 差异；libentry.so 在包内；无 CrashLog；包里无 bg_space）。
- 已采纳为当前工程（r199 备份在 harmony-1dm-lite-3.1.80-r199b/），交付 goal 目录 + 源码 zip `-r199.zip`（15,164,119 B）。
- 待真机验证：设置页背景恢复纯色、卡片恢复不透明白底；各页按钮外观无异常。

## 3.1.80-r198（我改，2026-11-23 21:56，.hap 9,000,005 B，versionCode 157）
- 文字大小也改下拉菜单（用户要求）：设置页“文字大小”的蓝色 − / + 步进器改成 `100% ▼` 下拉（选项 50%/75%/100%/125%/150%/175%/200%，点选即改值+落盘+关菜单）。注意：下拉只提供这 7 档，原来 10% 一档的粒度没了（比如 110% 选不到）；要更细的档位再说。
- 四个下拉菜单都接沉浸光感材质：单任务并行线程数、同时下载任务数、玻璃厚度、文字大小的四个下拉按钮都加上 `.systemMaterial(Theme.material())`（底色仍是 Theme.surface() 做回落）。
- 所有按钮接沉浸光感材质：全工程 174 个 Button 全部带上 `.systemMaterial(Theme.material())`（已有 73 个，脚本补了 21 个，剩下的是链太长、第一次统计漏了，第二次复核确认只剩下拉菜单项那 1 个，也补上了；带强调色底的按钮用 `Theme.material(Theme.accent())` 保住 tint）。`menuButton` 辅助器本身早就有材质，不用动。
- 设置页换背景图：你发的那张太空涂鸦壁纸存进 `entry/src/main/resources/base/media/bg_space.jpg`（720×1433），设置页根部改成 Stack（壁纸 Image 全屏 Cover 在底层，Scroll 在上层），页面底色改透明；16 个分区卡片底色由不透明的 `Theme.surface()` 改成半透明的 `Theme.glass()`（按玻璃厚度档位取透明度），壁纸透过卡片呈磨砂玻璃效果。先只做了设置页，浏览器页（Web 占满全屏、壁纸看不见）和下载列表这些页还没换，要换再说。
- 编译：一次通过，BUILD SUCCESSFUL（39s）。hap 已验（versionCode 157；百度图标 0 差异；libentry.so 在包内；无 CrashLog；bg_space.jpg 在包内）。
- 已采纳为当前工程（r198 备份在 harmony-1dm-lite-3.1.80-r198b/），交付 goal 目录 + 源码 zip `-r198.zip`（15,366,746 B）。
- 待真机验证：① 设置页“文字大小”点开是下拉菜单，选 150% 之类能改、退出再进还记得；② 设置页背景是不是那张太空涂鸦壁纸，卡片是不是半透明磨砂、字还清不清楚（觉得太透就把玻璃厚度调到“厚”）；③ 各页按钮外观有没有异常（这台机算力档位 0，系统材质本身不生效、走的是自绘磨砂回落，按钮看着应该和原来差不多）。

## 3.1.80-r197（我改，2026-11-23 21:44，.hap 8,764,397 B，versionCode 156）
- 导航拦截改原版（D-01 关闭）：`BrowserLite.onLoadIntercept` 按原版 `LightningWebClient.shouldOverrideLoading` 重写——非主框直接放行；广告拦截门放最前（命中规则拦导航+提示“已拦截广告跳转”）；`magnet:?` 走 M-69（提示+复制到剪贴板）；`mailto:/tel:/sms:/intent:/market:` 调系统应用打开；`blob:/data:/about:/javascript:` 与全部 http(s) 放行。旧的整套跨站拦截（500ms 导航计时、redirector 解包、前进后退历史、visitedHosts、挑战页、用户手势、5 秒点击记录）全部删掉。`samePageUrl` 导入一并去掉。
- 广告拦截引擎改原版（D-05 关闭）：新增 `FilterEngine.ets`（uBlock 风格引擎，照原版 AdBlock 三引擎的语义重写，不抄原版代码）：`parseNetworkFilter` 解析 `||域名^`/`*`/`^`/正则/`$` 选项（domain/third-party/redirect/document/popup/资源类型）、`@@` 例外优先、`$redirect` 映射到原版 assets/adblocker/ 的 43 个替换资源（`RedirectResources`，自写最小实现：noop/1x1 gif/png/ga/gtm 等打点脚本空壳）；`FilterEngine.match` 按请求 host 及各级父域查 `||` 索引+通用规则，`third-party` 按可注册域名判，`domain=` 按当前页 host 判；`extractCosmeticSelectors` 抽 `##` 选择器。`FilterSourceStore` 存每源的规则原文与 `##` 选择器（持久化），改动后重建引擎；`AdBlocker` 改走引擎（`checkRequest`，删掉同站豁免——原版没有，引擎精度足够；hosts 另查；媒体流/Cloudflare/CDN 白名单豁免保留）；`BrowserLite.onInterceptRequest` 按 Accept 头+后缀判资源类型，`$redirect` 返回替换响应；订阅的 `##` 选择器并进 M-06 化妆品过滤器。
- 文本编码设置删除（用户要求：只用新网站）：设置页“文本编码”整段删掉；`SettingsStore.textEncoding` 字段与持久化读写删掉；`BrowserLite` 的 `.defaultTextEncodingFormat()` 调用删掉（ArkWeb 内置默认 UTF-8）。新网站都在 HTTP 头或 `<meta charset>` 里自声明编码，浏览器本来就自动识别，这项只对不声明编码的老站才有用。
- 设置页三处改下拉菜单（用户要求：图一的两个蓝色加减钮、图二的薄/中/厚三档，改成图三那种点一下弹出图四菜单）：新增通用 `menuContent` 构建器（圆角卡片、当前项浅蓝底+蓝字、项间细分隔线）+ `bindPopup`（Placement.Bottom、无箭头、点外面关）；“单任务并行线程数”改成 `4 ▼` 下拉（1–8 选），“同时下载任务数”改成 `3 ▼` 下拉（1–5 选），“玻璃厚度”改成 `厚 ▼` 下拉（薄/中/厚选）。点选项即改值+落盘+关菜单。
- 编译：第一次报 10505001（`addRules` 要的是解析后的 `NetworkFilter[]`，不是规则原文串——改调 `addText`）；第二次三处 10605040（`onStateChange` 的 `event: { isVisible: boolean }` 对象字面量不能当类型声明——去掉注解让编译器推断）。第三次通过，BUILD SUCCESSFUL（27s）。hap 已验（versionCode 156；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r197 备份在 harmony-1dm-lite-3.1.80-r197b/），交付 goal 目录 + 源码 zip `-r197.zip`（15,231,849 B）。
- 待真机验证：① Google 搜索结果点链接不再被拦、Pornhub 回 Google 正常；② 广告多的页面广告资源仍被拦、EasyList 路径规则（如 `*/ads/*`）生效、白名单仍放行；③ 设置页三个下拉点开是菜单、选了就改值、下次打开还记得；④ 设置页已无“文本编码”一项，新网站显示正常。

## 3.1.80-r196（我改，2026-11-23 21:06，.hap 8,711,400 B，versionCode 155）
- 静默导出扶正（r195 诊断证实）：用户 21:03:32 日志“静默导出成功（r195 诊断）：已写到系统下载目录: /storage/Users/currentUser/Download/com.example.onedm.lite/Yumi Maeda Takes Hardcore Creampie after Intense A_720p_fdc5.mp4，未弹保存选择器”——官方文档写法（DOWNLOAD 模式文件夹 URI + 文件名转原始路径再 fs.open 写）在手机上可行。改动：① `MediaHelper` 里静默写去掉了“诊断”字样，正式成为常规路径（不成仍自动改走 DEFAULT 模式保存选择器，导出不会坏）；② 导出成功后任务指到公共副本：新增 `DownloadEngine.repointTaskFile(taskId, exportedPath)`（导出的文件确实存在、且路径和任务原来指的不同时才动；删旧文件只删沙箱里的、且只删和导出文件同名的那个——导出的是转好的 mp4/m4a 时不删原文件），`DownloadList.exportFile` 在 exportToPublicDir 与 exportViaSavePicker 两条成功路都调它，任务持久化并刷新状态。这样下次点“导出”/“打开”直接认出已在公共目录（r193 短路），不再重写、不再弹选择器。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（module.json versionCode 155；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r196 备份在 harmony-1dm-lite-3.1.80-r196b/），交付 goal 目录 + 源码 zip `-r196.zip`（14,437,846 B）。
- 待真机验证：Yumi 任务再点一次“导出”，应直接提示“已在系统下载目录”不再写、不再弹选择器；点“打开”直接播；任务路径已指到公共副本（日志应有“导出后任务已指到公共副本”）。

## 3.1.80-r195（我改，2026-11-23 21:00，.hap 8,707,943 B，versionCode 154）
- 诊断构建（用户要求试一下）：导出每次都弹保存选择器的问题。按官方《Saving User Files》“Saving Files to the Download Directory”的写法，先试静默写——DOWNLOAD 模式文件夹 URI + 文件名，转原始路径后直接 fs.open 写，不弹保存选择器。关键是转成路径（`new fileUri.FileUri(dirUri + '/' + encodeURIComponent(fileName)).path`）再 open，不要直接拿拼出来的 URI 去 open（r172 就是直接拼 URI 用，报 13900001）。实现：`MediaHelper.tryExportPreset` 里先调新增的 `trySilentExportPath`，转出路径后复用 `writeFileToUri` 写（fs.open 既接受 URI 也接受路径）；成了直接返回（日志记“静默导出成功（r195 诊断）…未弹保存选择器”，uri 字段用 toDocumentUri 还原，openFile 可用）；不成记“静默导出失败…改走保存选择器”，再走原来的 DEFAULT 模式保存选择器（r173 行为不变，导出不会因此坏掉）。
- 编译：一次通过，BUILD SUCCESSFUL（35s）。hap 已验（module.json versionCode 154；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r195 备份在 harmony-1dm-lite-3.1.80-r195b/），交付 goal 目录 + 源码 zip `-r195.zip`（14,436,512 B）。
- 待真机验证（诊断结论看日志）：点一个沙箱里文件的“导出”，看是否还弹保存选择器。① 若不弹、文件直接进了系统下载目录且日志有“静默导出成功（r195 诊断）”——说明文档写法在手机上可行，后续把静默写扶正、再把导出后任务路径指到公共副本；② 若仍弹选择器、日志有“静默导出失败…改走保存选择器”+“导出失败: …”——把那行失败原因发给我，说明手机临时授权下这条路走不通，继续用选择器。

## 3.1.80-r194（我改，2026-11-23 20:36，.hap 8,705,681 B，versionCode 153）
- 接线两个死字段（用户指定）：`playSoundOnComplete` 与 `vibrateOnComplete`（SettingsStore 里早就有、备份里也有，但 DownloadNotifier 从不读）。设置页“通知”区加了“下载完成提示音”“下载完成震动”两个开关（默认都关），SettingsStore 本来就有持久化。实现：提示音走通知槽 `SERVICE_INFORMATION`（LEVEL_HIGH，系统默认提示音 + 横幅），只在开关开着时指定该槽并先 `addSlot` 确保槽已建；震动直接调 `@ohos.vibrator` `startVibration({ type: 'time', duration: 200 }, { usage: 'notification' }`（通知槽的震动开关本版 API 改不了）。注意：用的是 `notificationManager.SlotType`，不要用 `@ohos.notification` 的 SlotType（两套枚举类型对不上，旧版注释里那个编译错就是它）。
- 权限补声明（对照表指出）：`ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY` 加进 module.json5 的 requestPermissions（reason 用现成的 `perm_download_dir_reason`——这串说明早就在 string.json 里，声明漏了）。该权限只在平板（2in1）分支申请，手机走选择器不受影响。另加 `ohos.permission.VIBRATE`（震动要的普通权限，无需运行时申请）。
- 编译：一次通过，BUILD SUCCESSFUL（35s）。hap 已验（module.json versionCode 153；requestPermissions 六项齐全，含 READ_WRITE_DOWNLOAD_DIRECTORY 与 VIBRATE；百度图标 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r194 备份在 harmony-1dm-lite-3.1.80-r194b/），交付 goal 目录 + 源码 zip `-r194.zip`（14,435,203 B）。
- 待真机验证：① 设置里打开“下载完成提示音”+“下载完成震动”，下一个小文件，完成后应响提示音并震一下；关掉则安静。② 系统设置 → 应用 → OneDM → 权限，应能看到“读写下载目录”一项（手机上它只显示、不实际用；真正走这权限要平板）。提示音的横幅是 LEVEL_HIGH 自带的。

## 3.1.80-r193（我改，2026-11-23 20:21，.hap 8,701,027 B，versionCode 152）
- 背景：用户 20:19 反馈——点“导出”再点“打开”又弹保存选择器让选目录（附截图与 20:17:26 日志）；随后又指出设置页“立即清除数据”的四个按钮黏在一起。
- 导出/打开反复弹选择器的根因：Yumi 文件明明已在公共目录里（20:17:36 导出到了 `Download/com.example.onedm.lite/downloads/Yumi...mp4`，在 downloads/ 子文件夹下），但 `openFile` / `findPublicCopy` 认不出来：① 新启动后 `resolveDir()` 是空的（r170 起不再持久化），`openFile` 开头直接拿空串比对，任务路径在公共目录里也认不出来；② `findPublicCopy` 只查公共目录顶层与同级 OneDM，不查 downloads/ 子文件夹。于是每次都以为不在、走导出、弹保存选择器。
- 修复（`services/MediaHelper.ets` + `pages/DownloadList.ets`）：`openFile` 先确立公共目录（`ensurePublicDirPath`，无弹窗）再比对，任务路径在公共目录下（含 downloads/ 等子文件夹）且文件存在就直接打开；`findPublicCopy` 的候选里加了 `${pubDir}/downloads/${fileName}`；`DownloadList.openFile` 开头的比对也改成先确立再比；`exportFile` 加了短路——文件本来就在公共目录里时不调导出、不弹选择器，直接提示“已在系统下载目录：路径”。
- 四个按钮黏在一起（`pages/Settings.ets`）：“立即清除数据”那两行按钮包在 `Column()` 里，Column 没设 `space`，上下两行贴在一起。改成 `Column({ space: 8 })`，与行内按钮间距一致。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（module.json versionCode 152；百度图标与透明参照 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r193 备份在 harmony-1dm-lite-3.1.80-r193b/），交付 goal 目录 + 源码 zip `-r193.zip`（14,433,900 B）。
- 待真机验证：重启应用后点 Yumi 任务的“打开”，不再弹选择器、直接播；点“导出”提示“已在系统下载目录”不再弹选择器；设置页四个清除按钮上下分开。

## 3.1.80-r192（我改，2026-11-23 20:14，.hap 8,699,608 B，versionCode 151）
- 背景：用户 20:08 点名对照表里的 6 项——文字大小设置入口、magnet 深链、退出应用后继续下载、M-53 字幕自动随片下载、下载完成自动移动文件、抓取器导出链接清单。
- M-70 文字大小设置入口（部分→完成）：`SettingsStore.textSizePercent` 字段与 `.textZoomRatio()` 早就接好，设置页一直没有改的地方。本版在设置页“文字重排”下面加了“文字大小”步进器（50%–200%，步长 10%，默认 100%）；`BrowserLite` 加 `@State appliedTextSize` 绑定 `.textZoomRatio()`，从设置页回来时 `onPageShow` 同步，改完不用刷新页面就生效。
- M-69 magnet 深链（缺失→完成，BT 本身仍做不了）：`module.json5` 的 viewData skill 里加了 `magnet` scheme（与 1dmdownload/idmdownload/idmtheme 同组）；`EntryAbility.onNewWant` 收到 `magnet:` 时提示“磁力链接需要 BT 下载，当前版本不支持”，并把链接复制到剪贴板（可粘贴到别的 BT 客户端），不静默吞掉。
- M-54 退出应用后继续下载（部分→机制补齐）：退出弹窗（停下载/退后台继续）与 BackgroundRunner（DATA_TRANSFER 常驻任务）+ 启动自动续传本来就有；本版补了一个缺口——点“退到后台继续下载”时先显式调一次 `refreshBackgroundState()` 再最小化，万一之前申请常驻任务失败过，退出那一刻再申请一次，不至于退后台就被系统冻结。应用被彻底杀掉后下载仍会停（要彻底解决需 ServiceExtensionAbility 独立跑下载引擎，架构改动大，这次没做），回来后靠“启动时自动继续”续传。
- M-53 字幕自动随片下载（部分→完成）：嗅探层本来就捕获 `.vtt/.srt/.ass`（记进已捕获链接库与 foundMediaLinks），但抓取时只留最长视频、字幕从不进下载队列。本版加设置开关（默认开，下载区“字幕自动随片下载”），`addGrabUrlsToQueue` 里选中视频时，把同页嗅到的字幕也一起加进队列，文件名跟视频走（同名不同后缀，播放器才能自动认）。
- M-52 下载完成自动移动文件（缺失→完成）：加设置开关（默认开，下载区“下载完成自动移动到系统下载目录”）；`DownloadEngine.onTaskCompleted` 里转码完（或不需转码）后调 `autoMoveToPublicDir`——文件还在沙箱且公共目录已确立，就静默拷过去、删沙箱原文件、更新任务路径；拷失败留沙箱、记日志，用户仍可手动导出。注意手机上的 `exportToPublicDir` 会弹保存选择器，自动移动不能用它，这里直接 `fs.copyFileSync`（下载本身就能直接写进公共目录，同一目录的拷入不需要再过选择器）。
- M-51 抓取器导出链接清单（缺失→完成）：抓取结果弹窗底部加“导出”按钮（与“下载选中/全部加入”同行），点后把当前抓取结果的全部链接（每行一个 URL）存成 `1DM_Grabber_export_<时间戳>.txt`，经保存选择器让用户选位置；导完不关弹窗，继续选。注意这和 r191 刚删的下载列表“导出链接”是两回事：那个是导任务 URL，这个是导抓取结果。
- 编译：第一次报 `Context` 不能赋给 `UIAbilityContext`（DownloadEngine.context 声明是基类 Context，ensurePublicDirPath 要 UIAbilityContext；init 时传进来的本就是 EntryAbility 的 UIAbilityContext，加了 cast），改完一次通过，BUILD SUCCESSFUL（27s）。hap 已验（module.json versionCode 151，magnet scheme 在包内；百度图标与透明参照 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r192 备份在 harmony-1dm-lite-3.1.80-r192b/），交付 goal 目录 + 源码 zip `-r192.zip`（14,431,808 B）。
- 待真机验证：设置页文字大小改完回浏览器字号是否变；magnet 链接点开是否提示+复制；抓视频时同页字幕是否一起下且同名；沙箱里的文件下完是否自动移到系统下载目录；抓取结果弹窗“导出”是否能存出 txt。

## 3.1.80-r191（我改，2026-11-23 20:01，.hap 8,674,556 B，versionCode 150）
- 背景：用户 19:59 截图圈出下载列表顶部的“导出链接 / 导入链接 / 打开下载文件夹”三个按钮，说没用，让按钮和功能一起删掉。
- 实现（`pages/DownloadList.ets`）：删掉顶部那一行三个按钮（r184 的 M-36/M-37/M-38），连同三个方法 `exportLinks` / `importLinks` / `openDownloadFolder` 一并删除；顺带清掉因此不用的两个 import（`fs`、`wantConstant`）。`picker`、`PublicDownloadDir`、`MediaHelper` 仍被别处（合并音视频选音频、打开/导出单个文件）使用，保留。未动的部分：顶部的“粘贴下载链接”输入框 + “下载”按钮保留；每个任务下面的“打开 / 导出 / 转MP4 / 提音频”和“修改链接 / 合并音视频”都保留。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 150；百度图标与透明参照 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r191 备份在 harmony-1dm-lite-3.1.80-r191b/），交付 goal 目录 + 源码 zip `-r191.zip`（14,428,357 B）。
- 待真机验证：进下载列表确认那三个按钮没了，粘贴链接、任务的打开/导出/转MP4/提音频都正常。

## 3.1.80-r190（我改，2026-11-23 19:20，.hap 8,689,747 B，versionCode 149）
- 背景：用户 19:16 用 Mux 流测 r189，TS 解析在偏移 188 报错“同步字节不是 0x47”。云端复核：Mux 分片经沙箱下载后内容损坏——0xFF 全没了（0 个），EF BF BD（UTF-8 替换符 U+FFFD）出现 155823 次，x264 SEI 明文还在（说明是真视频流、非垃圾数据）；把 EF BF BD 还原成 0xFF 后，前三个包头是合法 TS（PAT PID 0、空包 PID 4095、视频 PID 256），但还原不完全（不止 0xFF 被替换过），188 对齐只有 3/20。结论：分片在传输链路上被 UTF-8 转码损坏，手机上 188 对不上是同一问题；但手机端到底是同样的 EF BF BD 损坏还是别的包长，云端看不见，必须看手机日志里的实际字节。
- 实现（`services/HlsDownloader.ets`）：TS 包长自适应——先试 188 / 192 / 204，取前 5 个包都对上同步字节的那个（192 是 M2TS，204 是带 FEC）；三种都对不上就报错并把头 32 字节 hex + 分片长度打进日志；包内中途对不上也带 hex。新增 `hexHead` 辅助。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（module.json versionCode 149；百度图标与透明参照 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r190 备份在 harmony-1dm-lite-3.1.80-r190b/），交付 goal 目录 + 源码 zip `-r190.zip`（14,428,375 B）。
- 待真机验证：同一条 Mux 流重下一遍，看日志里的错误信息——如果带 hex，把那行发我，我能直接看出分片到底是什么格式/损坏成什么样；如果包长被识别成 192 或 204 且任务完成、文件能播，说明就是包长问题。
- 验证结论（2026-11-23 19:56，用户确认“播放正常”）：Mux 流证实损坏后，改用自制干净 SAMPLE-AES 测试流（Apple BipBop TS，muse.ai 托管，m3u8 链接见 MEMORY.md）验证。用户在下载列表粘贴链接加任务，19:54:15 下载完成 sample_aes.ts，自动转码成 sample_aes.mp4，播放正常、音画都正常。M-31 TS SAMPLE-AES 通了：IV 按 PES 包递增（每 PID 计数）是对的。附带：muse.ai 链接在 1DM+ 浏览器里打不开（空白页、抓取 0 条），但下载器原生 HttpClient 能拉到；本次 FFmpeg 重封装报“写分片失败 Invalid argument (-22)”退回系统转码才成，系统转码成功且播放正常，FFmpeg 那下是单独的小问题。

## 3.1.80-r189（我改，2026-11-23 19:01，.hap 8,686,572 B，versionCode 148）
- 背景：用户 18:57 用 Mux 测试流 `test-streams.mux.dev/bbbAES/playlists/sample_aes/index.m3u8` 测 r188 的 SAMPLE-AES，任务失败三次（自动重试 1/3、2/3），日志都是“SAMPLE-AES 分片不是 fMP4（找不到 moof/样本）”。该流是 TS 分片（.ts），r188 只做了 fMP4。用户没说话，直接发日志过来，意思就是让 TS 也能下。
- 实现（`services/HlsDownloader.ets`，纯 ArkTS）：SAMPLE-AES 增加分流 `decryptSampleAes`——分片以 0x47 开头走 TS 解密，否则走 fMP4。TS 解密 `decryptSampleAesTsSegment`：188 字节一包解析，同步字节必须是 0x47；跳过 adaptation field；PUSI=1 且载荷以 00 00 01 + 音视频 stream_id（0xC0–0xDF 音频、0xE0–0xEF 视频、0xBD 私有流）开头的是新 PES 包，PES 头（9 + header_data_length 字节）明文、之后载荷加密；PUSI=0 的延续包整段载荷都算加密部分；PAT/PMT 不含 PES 起始码，不会被追踪。每 PES 包的加密载荷跨多个 TS 包拼成一段 CTR 流，AES-128-CTR 解密后按原 spans 写回；IV = 分片 IV + PES 包序号（每 PID 各自从 0 计数）。新增接口 `TsSpan`/`TsPesPacket` 与静态解析 `parseTsPesPackets`。
- 关键假设（待真机验证）：IV 按 PES 包递增（每 PID 一条计数器）。fMP4 是每样本递增；TS 里视频通常一帧一个 PES 包，两者等价，音频一个 PES 包可能含多个 ADTS 帧，若音频花了而视频正常，说明音频的 IV 是按 ADTS 帧递增，再调。云端无法验证：Mux 分片经沙箱下载后内容损坏（TS 头 47 40 00 10 正确，但载荷里 155823 处 EF BF BD，不是合法 TS 也不是随机密文；PNG 对照下载正常，排除沙箱通用损坏；Unified Streaming 的 SAMPLE-AES 演示 ism 404），所以 IV 语义只能由真机实测裁定。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（module.json versionCode 148；百度图标与透明参照 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r189 备份在 harmony-1dm-lite-3.1.80-r189b/），交付 goal 目录 + 源码 zip `-r189.zip`（14,426,777 B）。
- 待真机验证：同一条 Mux 流重下一遍，任务应完成、文件能播（.ts 成品）；若只有声音花或只有画面花，把日志发我，调 IV 计数方式。

## 3.1.80-r188（我改，2026-11-23 18:33，.hap 8,673,649 B，versionCode 147）
- 背景：用户点名的第二批 14 项里的 M-31 剩余一半 SAMPLE-AES（AES-256 已在 r186 做完）。用户 18:28 先问“31不做有什么影响”，答后决定“31做”。
- 实现（`services/HlsDownloader.ets`，纯 ArkTS，未动 FFmpeg——当前 FFmpeg 是 `--disable-network` 且未启用 hls 解复用器，直接走 FFmpeg 须重编，本轮不做）：`parseMediaPlaylist` 接受 `METHOD=SAMPLE-AES`（密钥地址 + 可选 IV，与 AES-128 同格式；`HlsSegment` 新增 `keyMethod` 字段）；下载循环按 `keyMethod` 分流，SAMPLE-AES 走新 `decryptSampleAesSegment`，其余走整分片 CBC。解密：密钥固定 16 字节（AES-128），fMP4 分片解析 moof→traf→tfhd/trun/senc 定位每个媒体样本（样本起点 = tfhd 显式 base-data-offset > default-base-is-moof（= moof 开头）> moof 结尾；trun 有 data-offset 时相对 base，无则接着上一个 trun；样本大小来自 trun 或 tfhd 默认值），每样本 AES-128-CTR（`AES128|CTR|NoPadding`，cryptoFramework 支持 CTR + IvParamsSpec）解密后写回新缓冲。IV：senc 有则用 senc 的，否则分片 IV + 样本序号（128 位大端加法，本 traf 内序号）。senc 带子样本分段时只解密 encrypted 段（各段拼成一段 CTR 流，clear 字节不消耗密钥流，解密后再写回原位）；senc 样本数与 trun 总数对不上时丢弃 senc、回落分片 IV 递增 + 整样本加密（记警告日志）。大端读数用手写 `u32be/u16be/i32be`（不用 DataView）。无 moof / 样本越界时明确抛错，不产坏文件。
- 编译：第一版 6 个 ArkTS 错误（10605040/10605038：内联对象字面量 `{ clear, encrypted }` 不能作类型声明），抽成命名接口 `Fmp4Subsample` 后一次通过，BUILD SUCCESSFUL（30s）。hap 已验（module.json versionCode 147；百度图标与透明参照 256×256 LANCZOS 对比 0 差异；libentry.so 在包内；无 CrashLog）。
- 已采纳为当前工程（r188 备份在 harmony-1dm-lite-3.1.80-r188b/），交付 goal 目录 + 源码 zip `-r188.zip`（14,423,761 B）。
- 待真机验证：找一个 SAMPLE-AES 加密的 HLS 流（fMP4 分片），下载应完整且能播；无 senc 与有 senc 的流各一。注：每样本一次 cipher 初始化，分片样本多时（几百个）解密较慢，是已知代价；`AES128|CTR|NoPadding` 变换串只在 SDK 文档层面确认支持 CTR，未在真机跑过 SAMPLE-AES 流，真机验证时若报 17630001 之类加密错误，先看运行日志里的具体报错。

## 3.1.80-r187（我改，2026-11-23 18:25，.hap 8,643,783 B，versionCode 146）
- 背景：用户点名的第二批 14 项里的 M-43（高级下载方式）。原版文案已核实（strings.xml）："Use advance download method" / "Downloading with this option enabled may use additional data" / "Additional parts are created but instead of downloading simultaneously these parts are queued and started when other parts are finished"。
- 实现：设置页“下载”分区新增开关“高级下载方式（分片排队逐个下载，可能多用流量）”（默认关）。开着时 `DownloadEngine` 分段下载的 workerCount 强制为 1（分片排队、一个下完再下下一个），不开时按 `maxThreads` 并行。SettingsStore 新增 `advanceDownloadMethod`（键 `advance_download_method`）。注：原版是按任务存的标志（downloads 表 `advance_download_method` 列，默认 1），本版先做成全局开关（新任务统一按全局走）；按任务单独开关须给任务表加列做迁移，下一轮再做。
- 编译：一次通过，BUILD SUCCESSFUL（35s）。hap 已验（module.json versionCode 146；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内）。
- 已采纳为当前工程（r187 备份在 harmony-1dm-lite-3.1.80-r187b/），交付 goal 目录 + 源码 zip `-r187.zip`（14,418,771 B）。
- 待真机验证：高级下载方式开后分片逐个下载（进度一条一条走）、关后并行。

## 3.1.80-r186（我改，2026-11-23 18:23，.hap 8,641,475 B，versionCode 145）
- 背景：用户点名的第二批 14 项里的 M-31、M-32（HLS 加密与分片区间）。
- M-31 AES-256 加密 HLS：`parseMediaPlaylist` 接受 `METHOD=AES-256`（与 AES-128 同格式：密钥地址 + 可选 IV）；`decryptSegment` 按密钥长度定算法——16 字节走 `AES128|CBC|PKCS7`，32 字节走 `AES256|CBC|PKCS7`（`cryptoFramework.createSymKeyGenerator('AES256')`）；密钥长度不是 16/32 字节时明确报错。SAMPLE-AES 仍不支持（按样本加密，只加密媒体样本的一部分，不是整分片 CBC，自定义下载器解不了；要支持须改走 FFmpeg 整流拉取，是另一轮的大改，写明在报错里）。
- M-32 媒体分片 #EXT-X-BYTERANGE：`HlsSegment` 新增 `byteRange` 字段（"长度@偏移"）；`parseMediaPlaylist` 解析独立一行的 `#EXT-X-BYTERANGE:n[@o]`，作用于下一行分片 URI，`@o` 省略时从上一分片结尾接着算（`nextByteOffset`）；`fetchSegment` 带区间时用 `HttpClient.fetchRange` 只拉该区间（多个分片常共用同一个文件地址）；WebView 兜底（`fetchSegmentViaWebView`）带区间时也加 `Range` 请求头。
- 编译：一次通过，BUILD SUCCESSFUL（33s）。hap 已验（module.json versionCode 145；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内）。
- 已采纳为当前工程（r186 备份在 harmony-1dm-lite-3.1.80-r186b/），交付 goal 目录 + 源码 zip `-r186.zip`（14,416,250 B）。
- 待真机验证：AES-256 加密的 HLS 能下完；带 #EXT-X-BYTERANGE 的流能下完（分片按区间拉、不重复下整文件）。

## 3.1.80-r185（我改，2026-11-23 18:21，.hap 8,635,955 B，versionCode 144）
- 背景：用户点名的第二批 14 项里的 M-33、M-41。
- M-33 音视频合并：`MediaConverter.mergeVideoAudio` 早就实现了（FFmpeg 流复制，不重编码），只是没有 UI 入口。现在任务长按菜单新增“合并音视频”按钮——只对已完成任务有效，点开文件选择器选一个音频文件（.m4a/.mp3/.aac/.wav/.ogg），把本任务的视频和选中的音频合成为 `<原名>-merged.mp4`（落在同一文件夹），合并进度走任务卡片上的转码进度条（`convertingId/convertingText/convertingPercent`），完成 Toast 报文件名。
- M-41 保持文件夹结构下载：设置页“下载”分区新增开关“保持文件夹结构下载（按链接路径建子文件夹）”（默认关）。开着时 `DownloadEngine.getDownloadPath` 按链接路径建子文件夹（`folderSegmentsOf`：去掉协议/域名/查询串和文件名那段，每段只留安全字符，`fs.mkdirSync(dir, true)` 递归建目录），`uniquePathFor` 也接上 URL 参数（同名去重在子文件夹里算）。关着就是原来的扁平落盘。SettingsStore 新增 `keepFolderStructure`（键 `keep_folder_structure`）。
- 编译：一次通过，BUILD SUCCESSFUL（32s）。hap 已验（module.json versionCode 144；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内）。
- 已采纳为当前工程（r185 备份在 harmony-1dm-lite-3.1.80-r185b/），交付 goal 目录 + 源码 zip `-r185.zip`（14,413,481 B）。
- 待真机验证：合并音视频能选音频、合出 -merged.mp4；保持文件夹结构开后下载按链接路径建子文件夹、关后仍是扁平。

## 3.1.80-r184（我改，2026-11-23 18:19，.hap 8,619,623 B，versionCode 143）
- 背景：用户点名的第二批 14 项里的 M-36、M-37、M-38、M-42（下载列表功能）。
- M-36 导出下载链接（txt）：下载列表页新增“导出链接”按钮——全部任务的 URL 每行一个，写进应用内临时文件 `download-links.txt`，经保存选择器（`MediaHelper.exportViaSavePicker`）存成 `download-links.txt`，点完 Toast 报条数；没有任务时提示“没有可导出的链接”。
- M-37 导入下载链接（文本文件）：新增“导入链接”按钮——`DocumentViewPicker.select`（`selectMode: FILE`，只选 `.txt`）选一个文本文件，读内容后按行解析，只认 `http://` / `https://` 开头的行，逐行 `DownloadEngine.addTask` 新建下载任务，单行失败跳过继续；点完 Toast 报导入条数。注意：`DocumentSelectOptions` 的字段是 `selectMode` 不是 `type`（第一版写错 `type` 编译 10505001，已改）。
- M-38 打开下载文件夹：新增“打开下载文件夹”按钮——公共下载目录路径转文档 URI（`MediaHelper.toDocumentUri`），`context.startAbility`（`ohos.want.action.viewData` + `FLAG_AUTH_READ_URI_PERMISSION`）拉起文件管理器；打不开时 Toast 显示文件夹路径；目录未确立时提示。
- M-42 更新已存在链接的 URL：任务长按菜单新增“修改链接”按钮，弹“修改链接”弹窗（TextInput 预填当前 URL），保存时 `updateTaskUrl`：校验 `http(s)://` 开头，换地址后进度清零（`downloadedSize=0`、`totalSize=-1`、`hlsDoneSegments=0`、`hlsBytesDone=0`、`hlsPlaylistKey=''`、`etag/lastModified/playListText` 清空）、状态回 QUEUED，`DownloadStore.updateTask` 落库并刷新列表。改完要手动点“开始”重新下载。
- 编译：第一版 2 个 10505001（`DocumentSelectOptions.type` 不存在，改 `selectMode`），第二版一次通过，BUILD SUCCESSFUL（25s）。hap 已验（module.json versionCode 143；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内）。
- 已采纳为当前工程（r184 备份在 harmony-1dm-lite-3.1.80-r184b/），交付 goal 目录 + 源码 zip `-r184.zip`（14,409,298 B）。
- 待真机验证：导出链接能存成 txt 且内容是全部 URL；导入 txt 能逐行建任务；打开下载文件夹拉起文件管理器；修改链接后进度清零、能重新下载。

## 3.1.80-r183（我改，2026-11-23 18:16，.hap 8,586,301 B，versionCode 142）
- 背景：用户点名的第二批 14 项里的 M-25（按站点设置 9 项只存不读）。
- 接线的 7 项（本站设置优先、其次全局）：① `userAgent`——本站自定义 UA（弹窗里 TextInput 填，留空 = 跟随全局），`applyUserAgent()` 先读本站再走全局；② `forceZoom`——本站强制允许缩放，`effectiveForceZoom()` 接 Web `.zoomAccess()`；③ `forceTextSelection`——本站强制允许文本选择，页面加载完注 `SELECTION_SCRIPT`；④ `forceContextMenu`——本站强制允许右键菜单，同上（SELECTION_SCRIPT 里清 `oncontextmenu`）；⑤ `saveData`——本站省流量，开着时本站不加载图片，`effectiveImageAccess()` 接 Web `.imageAccess()`；⑥ `doNotTrack`——本站 DNT，下载请求带 `DNT: 1`（`HttpClient.buildDownloadHeaders` 按目标地址/Referer 查本站设置）；⑦ `removeIdentifyingHeaders`——本站移除识别头，开着时下载请求不发 Referer/Origin/Cookie（同上）。
- 接不上的 2 项（写明原因，不装样子）：① `ignoreSslErrors`——鸿蒙 Web 不支持忽略 SSL 错误，字段只记录、不生效（原注释已写明）；② `thirdPartyCookies`——ArkWeb 没有禁第三方 Cookie 的开关（`WebCookieManager` 只有 get/fetch/set/clear），接不上。
- 弹窗：本站设置弹窗从 6 项扩到 13 项——新增 6 个三态行（强制允许缩放/文本选择/右键菜单、省流量、发送 DNT、移除识别头）+ 自定义 UA 输入框；新增 `@Builder triRow` 复用三态行；`onSave` 参数从 6 个扩到 13 个；保存后立即 `applyUserAgent(true)` 应用新 UA。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 142；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内）。
- 已采纳为当前工程（r183 备份在 harmony-1dm-lite-3.1.80-r183b/），交付 goal 目录 + 源码 zip `-r183.zip`（14,405,597 B）。
- 待真机验证：本站设置弹窗里 7 个新增项能改能保存；本站 UA 生效；本站强制缩放/选择/右键菜单生效；本站省流量不加载图片；本站 DNT 与移除识别头影响下载请求头。

## 3.1.80-r182（我改，2026-11-23 18:13，.hap 8,553,329 B，versionCode 141）
- 背景：用户点名的第二批 14 项（M-24、M-25、M-26、M-27、M-31、M-32、M-33、M-36、M-37、M-38、M-40、M-41、M-42、M-43）里的第一批（M-24、M-26、M-27）。
- M-24 允许复制粘贴选择（全局）：设置页“网页内容”加开关（默认关）。开着时页面加载完注入 `SELECTION_SCRIPT`：注一个 `<style>` 把 `user-select` 全改成 `text`，再把页面禁用的 `onselectstart`/`oncontextmenu`/`oncopy`/`oncut`/`onpaste` 钩子清掉并拦截冒泡。SettingsStore 新增 `allowSelectionCopyPaste`（默认 false，键 `allow_selection_copy_paste`）。
- M-27 全局 Cookie 开关与 DNT 开关：两个开关本来就有（设置页“允许 Cookie”“发送 Do Not Track”），只是不生效，现在接线。Cookie：ArkWeb 没有禁 Cookie 的开关（`WebCookieManager` 只有 get/fetch/set/clear，没有 accept 开关；Web 组件也没有 `cookieAccess` 属性），关着时 `applyCookieSetting()` 在 Web 挂载时清掉全部 Cookie（`WebCookieManager.clearAllCookies()`），新 Cookie 拦不住——这是平台限制，写明在代码注释里。DNT：`HttpClient.mergeHeaders` 里开着时所有下载请求带 `DNT: 1`；WebView 本身没有发 DNT 请求头的 API，只能覆盖下载器。
- M-26 手动清除数据入口与退出时清缓存/网页存储：设置页“退出时清除”加开关“退出时清除缓存”（新增 `clearCacheOnExit`，键 `clear_cache_on_exit`）；“退出时清除网页存储”原来是空操作（注释说无公开接口），现在接上 `WebStorage.deleteAllData()`（清 Web SQL + HTML5 存储）；退出时清缓存接 `WebviewController.removeAllCache(true)`（清全部缓存 ROM + RAM）。设置页新增“立即清除数据”分区，四个按钮：清除缓存（`removeAllCache`）、清除 Cookie（`clearAllCookies`）、清除历史（`HistoryStore.clear()`）、清除网页存储（`WebStorage.deleteAllData()`），点完弹 Toast。`EntryAbility.onDestroy` 里按设置执行退出时清除。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（module.json versionCode 141；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内）。
- 已采纳为当前工程（r182 备份在 harmony-1dm-lite-3.1.80-r182b/），交付 goal 目录 + 源码 zip `-r182.zip`（14,401,205 B）。
- 待真机验证：复制粘贴开关开后禁选页面能选能复制；退出时清缓存/网页存储开关生效；立即清除四个按钮有 Toast；Cookie 关掉后 Cookie 被清；DNT 开后下载请求带 DNT 头。

## 3.1.80-r181（我改，2026-11-23 17:50，.hap 8,535,968 B，versionCode 140）
- 背景：用户点名的 14 项里最后一批（M-09、M-10）。M-09 页内视频预览、M-10 视频横屏播放。
- M-09 页内视频预览：原版 1DM 有 `preview_video` 开关，嗅探到的视频可页内预览；移植版之前只有抓取对话框、无预览播放器。实现：抓取对话框里每条非 HLS 的直链视频旁加“预览”按钮（Video 组件不支持 m3u8，所以 HLS 不显示预览按钮），点后关抓取弹窗、开全屏预览层（`Video` 组件，`src` 直接播视频地址、`autoPlay` + `controls`，不下载），顶部有关闭按钮（关闭时 `VideoController.stop()` 停播）。设置页“网页内容”加开关“页内视频预览”（默认开，关掉后预览按钮不显示）。SettingsStore 新增 `previewVideo`（默认 true，键 `preview_video`）。注意：预览只支持 MP4/MKV/TS 直链（ArkUI Video 的格式范围），HLS（m3u8）播不了，仍走下载。
- M-10 视频横屏播放：原版 1DM 有 `play_video_landscape_mode` 开关（WebChromeClient 的 `onShowCustomView` 全屏时转横屏）；移植版对应的是 ArkWeb 的 `.onFullScreenEnter` / `.onFullScreenExit`。实现：Web 加这两个回调，全屏进入时按设置调 `setVideoOrientation(true)`（`window.getLastWindow` + `setPreferredOrientation(LANDSCAPE)`），退出全屏调 `setVideoOrientation(false)`（恢复 PORTRAIT）。设置页“网页内容”加开关“视频横屏播放（网页视频全屏时自动转横屏）”，默认开。SettingsStore 新增 `playVideoLandscape`（默认 true，键 `play_video_landscape`）。
- 编译：一次通过，BUILD SUCCESSFUL（33s）。hap 已验（module.json versionCode 140；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内；engine_baidu.png 与透明版 512 下缩到 256 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r181 备份在 harmony-1dm-lite-3.1.80-r181b/），交付 goal 目录 + 源码 zip `-r181.zip`（14,397,386 B）。
- 待真机验证：① 抓取到 MP4 视频后点“预览”，全屏播出来、有关闭按钮；② 网页视频点全屏后自动转横屏、退出恢复竖屏；③ 两个开关都能保存、关掉后功能停用。
- 14 项里还剩 M-12 历史同步：没有同步服务器/账号，做不了真同步，单独说明（见下）。

## 3.1.80-r180（我改，2026-11-23 17:47，.hap 8,515,903 B，versionCode 139）
- 背景：用户点名的 14 项里第三批（M-06、M-17）。M-06 化妆品过滤器、M-17 数据节省（全局）。
- M-06 化妆品过滤器：原版 1DM 靠广告拦截引擎的 `getCosmeticsFilters` 出 CSS 隐藏规则（LightningView 注入）；移植版没有那套引擎，改成内置通用规则 + 用户自定义规则。内置 26 条常见广告元素选择器（`[id*="google_ads"]`、`[class*="advertisement"]`、`[id*="adsbygoogle"]`、`[class*="ad-container"]`、`[id*="ad-banner"]`、`[class*="sponsored"]`、`iframe[src*="doubleclick"]` 等），拼成一条 `选择器1,选择器2,...{display:none !important;}` 注成 `<style id="__onedm-cosmetic">`（`injectCosmeticFilter()`，页面加载完和回到浏览器时各调一次；后加载的广告元素也会被 CSS 藏掉）。设置页“广告拦截”加开关（默认开）+ 自定义隐藏规则编辑器（输 CSS 选择器如 `.ad-banner`、`#popup`，可添加/删除，存 `custom_cosmetic_rules`）。开关关掉时把已注入的 `<style>` 删掉，恢复被藏的元素。SettingsStore 新增 `cosmeticFilterEnabled`（默认 true，键 `cosmetic_filter_enabled`）、`customCosmeticRules`（键 `custom_cosmetic_rules`）。
- M-17 数据节省（全局）：原版 1DM 的 `save_data` 开关（PrivacySettingsFragment）没有可考的实现细节（反编译是混淆调用）；移植版按“省流”的通用做法做两件：① Web 不加载图片（`.imageAccess(imagesEnabled && !dataSaver)`，开着数据节省就强制不加载图片，图片流量最大）；② 所有下载请求带标准省流信号 `Save-Data: on`（`HttpClient.mergeHeaders` 里加，服务器可回轻量内容）。设置页“网页内容”加开关“数据节省（不加载图片 + 下载发省流信号）”，默认关。SettingsStore 新增 `dataSaver`（默认 false，键 `data_saver`）。注意：数据节省开着时网页图片不显示，关掉恢复。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 139；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内；engine_baidu.png 与透明版 512 下缩到 256 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r180 备份在 harmony-1dm-lite-3.1.80-r180b/），交付 goal 目录 + 源码 zip `-r180.zip`（14,393,620 B）。
- 待真机验证：① 化妆品过滤器开着时，广告横幅/弹窗元素被藏掉；② 自定义规则添加后对应元素被藏；③ 开关关掉后被藏元素恢复；④ 数据节省开着时网页图片不加载、关掉恢复。

## 3.1.80-r179（我改，2026-11-23 17:44，.hap 8,497,640 B，versionCode 138）
- 背景：用户点名的 14 项里第二批（M-14、M-07、M-08、M-18）。M-14 页内查找、M-07 文字重排、M-08 文本编码、M-18 允许新窗口开关。
- M-14 查找页内：更多菜单加“查找页内”，点开底栏上方出查找条（输入框 + ↑/↓ + “当前/总数” + ✕）。实现是 JS 注入（`FIND_SCRIPT`）：`__onedmFind(q)` 用 TreeWalker 找全部文本节点、把匹配处包进 `<mark class="__onedm-find">`（黄色），第一处标橙色并滚到中间，返回总数；`__onedmFindNav(dir)` 上一个/下一个（橙色跟随、返回“当前/总数”）；`__onedmFindClear()` 拆掉全部 mark 还原文案。每次操作都把“定义 + 调用”拼成一段发过去（页面跳转后函数会丢）。输入时实时查找；页面加载完按当前关键词重查一遍（跳转后计数不陈旧）；关查找条清高亮。ArkWeb 没有原生 find API（webview .d.ts 里没有 findAll/findInPage），所以走 JS 实现。
- M-07 文字重排：设置页“网页内容”加开关“文字重排（窄屏自动放大过小文字）”，默认开；接 Web 的 `.textAutosizing()`（SDK：窄屏 <980vp、文本密集的页面上，小于 16px 的文字自动放大到 16–32px）。SettingsStore 新增 `textReflow`（默认 true，preferences 键 `text_reflow`）。
- M-08 文本编码：设置页“网页内容”加编码选择（UTF-8 / GBK / GB2312 / Big5 / ISO-8859-1，当前选中项高亮），默认 UTF-8；接 Web 的 `.defaultTextEncodingFormat()`（SDK：不调时默认 UTF-8）。SettingsStore 新增 `textEncoding`（默认 'UTF-8'，键 `text_encoding`）。
- M-18 允许新窗口开关：设置页“标签页与地址栏”加开关“允许新窗口（新窗口链接在新标签页打开）”，默认关；SettingsStore 新增 `allowNewWindow`（默认 false，键 `allow_new_window`）。开着时，同站新窗口（`onWindowNew`）走新方法 `openInNewTab(target)` 建标签页打开；关着时在当前页打开（原行为）。跨站弹窗照旧拦截（开关不影响广告拦截），广告跳转器照旧处理。
- 编译：第一次 `Text.minWidth` 不存在（TextAttribute 没有 minWidth），改成 `.width(48)` 后一次通过，BUILD SUCCESSFUL（24s）。hap 已验（module.json versionCode 138；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内；engine_baidu.png 与透明版 512 下缩到 256 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r179 备份在 harmony-1dm-lite-3.1.80-r179b/），交付 goal 目录 + 源码 zip `-r179.zip`（14,388,879 B）。
- 待真机验证：① 更多菜单“查找页内”打开查找条，输入关键词后页面里匹配处变黄、第一处变橙并滚到中间，↑/↓ 切换、计数对；② 设置里文字重排开关、文本编码切换、允许新窗口开关都能保存；③ 允许新窗口开着时，站内新窗口链接在新标签页打开；④ 文本编码切 GBK 后，老的 GBK 页面不再乱码。

## 3.1.80-r178（我改，2026-11-23 17:39，.hap 8,465,221 B，versionCode 137）
- 背景（用户 2026-11-23 17:18–17:32）：上午的原版 vs 移植版对比报表转成带空方框的 PDF 后，用户逐项点名要做 14 项（M-01–M-03、M-04–M-10、M-12、M-14、M-17、M-18），并确认“都要做，按这个单子来”。本版先做其中 5 项标签页相关的（M-01、M-02、M-03、M-04、M-05），其余 9 项分 r179–r181 做；M-12 历史同步没有同步服务器/账号，做不了真同步，单列说明。
- M-01 标签页重排（拖拽排序）：`TabsManagerDialog` 的 ListItem 加 `.draggable(true)`（长按拖动），List 加 `.onItemMove`（拖动时实时换位，返回 true 才允许落下）与 `.onItemDrop`（松手后 `onReorder(localTabs)` 回传新顺序）；页面 `openTabsDialog` 传 `onReorder`，写回 `this.tabs` 并 `saveTabs()` 保存顺序。SDK 依据：`List.onItemMove((from, to) => boolean)`、`List.onItemDrop((event, itemIndex, insertIndex, isSuccess) => void)`（`list.d.ts`）、`ListItem.draggable`（`common.d.ts`，默认 false，长按拖）。
- M-05 标签序号显示（当前/总数）：弹窗标题改成 `标签页（当前序号/总数）`，如“标签页（2/5）”（`currentTabIndex()` 按 currentTabId 在 localTabs 里找，找不到按 0）；每行前面加序号（1 起，22vp 居中、半透明）。
- M-04 关闭标签撤销提示：`closeTab` 关前记下被关的标签（含它自己的返回栈）、原位置、是不是当前标签；关后底部弹出撤销条（“已关闭标签：xxx”+“撤销”按钮，5 秒自动消失，再关一个就刷新它）；点“撤销”把标签插回原位置，是当前标签就切回去并重载，`saveTabs()`。撤销条是 Stack 里的条件 Row，贴在底栏上方（bottom = 底栏高 + 12vp）。
- M-02 顶栏左右滑切换标签：标题栏 56vp Row 加 `PanGesture({ direction: PanDirection.Horizontal, distance: 30 })`，`onActionEnd` 按 `offsetX`：左滑（< -60）→ `switchTab(1)` 下一个，右滑（> 60）→ `switchTab(-1)` 上一个。点按仍可聚焦搜索框（点按不触发 Pan）。`switchTab(delta)` 本来就有（注释写明“地址栏滑动手势用”），只是以前没有调用方。
- M-03 左右边缘滑动手势：Web 加 `.onTouch`（`handleEdgeSwipeTouch`）+ `.onAreaChange`（记 Web 宽度，供右边缘判定）。左边缘（起点 < 24vp）右滑超 60vp → 上一个标签；右边缘（起点 > 宽 - 24vp）左滑超 60vp → 下一个标签；一次触摸只触发一次，竖滑不触发。触发后置 `edgeSwipeHandled`，`onBackPress` 见到就直接消费（return true），不再回退，避免一次滑动又切标签又回退。注意：边缘滑动现在切标签，不再是返回；返回仍可通过 Web 内后退、或在需要时再调整。SDK 依据：`TouchEvent.touches` 是 `TouchObject[]`（`common.d.ts`，`Touch` 这个名字不存在，编译报错后改成 `TouchObject`，它有 `windowX`/`windowY`）。
- 编译：第一次 `Touch` 类型名报错（2 处，10505001），改成 `TouchObject` 后一次通过，BUILD SUCCESSFUL（27s）。hap 已验（module.json versionCode 137；libs/arm64-v8a/libentry.so 4,560,016 B；resources.index 有 OneDM；CrashLog 不在包内；engine_baidu.png 与透明版 512 下缩到 256 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r178 备份在 harmony-1dm-lite-3.1.80-r178b/），交付 goal 目录 + 源码 zip `-r178.zip`（14,382,767 B）。
- 待真机验证：① 标签弹窗里长按拖动一行换位置，松手后顺序保持、重启后顺序还在；② 标题栏显示“当前序号/总数”，每行有序号；③ 关一个标签后底部出撤销条，5 秒内点“撤销”恢复；④ 顶栏左右滑切标签；⑤ 屏幕左右边缘横滑切标签，且不触发返回。

## 3.1.80-r177（我改，2026-11-23 16:49，.hap 8,442,706 B，versionCode 136）
- 背景（用户反馈 2026-11-23 16:43，r176 已装上）：导出成功了（日志 16:43:27 “已导出到系统下载目录: /storage/Users/currentUser/Download/com.example.onedm.lite/Yumi Maeda Takes Hardcore Creampie after Intense A_720p_fdc5.mp4”，文件大小已正确、不再是 10 GB），但点“打开”后系统显示“预览失败”，底下弹“该文件可能已移动或重命名”。日志里 16:43:29/16:43:32/16:43:41/16:43:47 四次都是“公共目录已有同名文件，直接打开”+“打开文件: file:///storage/Users/currentUser/Download/com.example.onedm.lite/Yumi%20Maeda%20Takes%20Hardcore%20Creampie%20after%20Intense%20A_720p_fdc5.mp4（video/mp4）”。
- 根因：文件确实存在于该路径（导出成功 + findPublicCopy 多次找到它），但 r175 拼出来的 `file:///storage/...` 地址系统不认。华为官方《User File URI》写明，文档 URI 的格式是 `'file://docs/storage/Users/currentUser/<relative_path>/test.txt'`，选择器签发的就是这个形式；`file:///storage/...`（空 authority）不是合法的用户文件 URI，接收方（系统播放器/预览）解析不到文件，就报“该文件可能已移动或重命名”。也就是说，r175 只修了编码与授权，没修地址形式本身——编码与授权都对，但地址的“姓”不对（缺了 `docs` 这个 authority）。`FileUri.getUriFromPath` 只支持沙箱内路径（.d.ts 原文 "the path of file in app sandbox"），公共目录路径不能用它，所以按路径还原文档 URI 是唯一办法。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、沙箱保底，不动 r176 的写循环与 isPublicCopyComplete）：(1) 新增 `MediaHelper.toDocumentUri(path)`：路径按段百分号编码（空格、#、?、&、中文都编掉，/ 保留），前面加 `file://docs`，得到与选择器签发的逐字节相同的规范文档 URI（`file://docs/storage/Users/currentUser/Download/com.example.onedm.lite/Yumi%20Maeda%20Takes%20Hardcore%20Creampie%20after%20Intense%20A_720p_fdc5.mp4`）；非 `/storage/` 开头的路径（理论上不会传到这里）退回旧的 `file://` 形式。旧的 `toFileUri` 删除。(2) `MediaHelper.openPublicFile` 改走 toDocumentUri，Want 仍带 FLAG_AUTH_READ_URI_PERMISSION + 具体 MIME。(3) 新增 `MediaHelper.openPublicFileByUri(context, uri, fileName)`：直接用已有的文档 URI 打开，不再转路径再拼回去。`PublicExportResult` 新增 `uri` 字段：tryExportPreset 成功时带上选择器签发的原始 URI，openFile 优先直接用它打开（平板分支没有签发 URI 时才按路径走 toDocumentUri）；openFile 里 exportViaSavePicker 兜底分支也改成直接用返回的 URI 打开，不再经 fileUriToPath 转路径。(4) 临时授权说明：选择器 URI 的读写授权本会话有效、退出后失效，但 URI 字符串本身是文件的规范标识（由路径决定，跨启动不变）；打开时 Want 带 FLAG_AUTH_READ_URI_PERMISSION，接收方在那一刻就被授予读权限，所以跨启动打开同一文件仍可用。点“导出”保持 r173 行为不变；r174 的 findPublicCopy（点“打开”先按文件名查公共目录）保留。注意：这不是 r172 那种“目录 URI + 文件名拼子 URI”——那是把已签发的 URI 再拼接；这里是按官方文档给出的固定格式、由已知路径还原出与选择器签发的逐字节相同的规范 URI。
- 编译：一次通过，BUILD SUCCESSFUL（33s）。hap 已验（module.json versionCode 136；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版 512 下缩到 256 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r177 备份在 harmony-1dm-lite-3.1.80-r177b/），交付 goal 目录 + 源码 zip `-r177.zip`（14,378,024 B）。
- 待真机验证：点“打开”系统播放器是否能正常播出画面与时长、不再显示“预览失败 / 该文件可能已移动或重命名”（日志里“打开文件:”一行应显示 file://docs/storage/... 而不再是 file:///storage/...）。

## 3.1.80-r176（我改，2026-11-23 16:40，.hap 8,441,520 B，versionCode 135）
- 背景（用户反馈 2026-11-23 16:33 文件详情截图 + 原话“文件才一百多mb倒出去10多G了”）：Download/com.example.onedm.lite/Yumi Maeda Takes Hardcore Creampie after Intense A_720p_fdc5.mp4 现在是 10.19 GB，源文件只有约 152 MB；创建时间 2026/11/23 16:30:31、修改时间 16:30:50（19 秒内写出 10.19 GB）；尺寸 -1 x -1、时长 00:00——文件已损坏、播不了。所以 r175 那个“播放器报格式不支持或文件受损”是对的：这个文件现在确实是坏的——导出把它写坏了（好好的 152 MB 被 10.19 GB 的垃圾覆盖了）。r175 修的打开方式本身没错，但它修的是“怎么把文件交给播放器”，而文件已经被导出写坏了，交给播放器的方式再对也播不了。
- 根因（写循环失控，MediaHelper.writeFileToUri，r168 引入、r169 改异步时原样带过来、r173 抽成共用函数后 tryExportPreset 与 exportViaSavePicker 都在用）：旧版每轮都传 `{ offset: 0, length: buf.byteLength }`。SDK（@ohos.file.fs.d.ts）规定 ReadOptions.offset 是“当前 filePointer 加 offset”的文件位置，不是缓冲区偏移；带显式 offset 的读是定位读（pread 语义），不推进 filePointer。于是每轮都从 0 读同一块（第 1 MB），read 永远回 1 MB、永不到 0，`while (true)` 永不结束，一直往目标文件里追加同一块，直到写满磁盘才报错（19 秒写出 10.19 GB，约 10400 轮）；`total !== srcSize` 的校验写在循环之后，根本没机会执行。附带问题：r175 的 isPublicCopyComplete 只认“副本 >= 源文件”算完整，10.19 GB 的坏副本比 152 MB 源文件大，反而被当成完整副本直接打开——播放器报错是对的。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、沙箱保底，不动 r175 的打开方式 toFileUri + 授权标志 + MIME）：(1) writeFileToUri 按 HashUtil 的正确做法改：offset 随 total 递增（每轮读 total 处的一块，`{ offset: total, length: toRead }`，toRead = min(1 MB, srcSize - total)），循环改成 `while (total < srcSize)`；读到 0 字节且未到文件尾就抛错；加硬上限——total 一超过源文件大小立即停下并返回失败，绝不继续写；最后仍核对 total === srcSize。写失败仍只重试一次（tryExportPreset 的一次重试保留）。(2) isPublicCopyComplete 改成大小完全相等才算完整（`===` 替代 `>=`）：偏小是写了一半的残留，偏大是写循环失控写坏的，两种都当作不完整、重新导出；重导出用 TRUNC 打开目标文件，会把 10.19 GB 的坏副本覆盖成正确的 152 MB（自愈，不用用户手动删）。点“导出”与点“打开”的流程保持 r173/r174/r175 的行为不变（DEFAULT 模式 save、findPublicCopy 先查、打开方式按 r175）。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 135；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版 512 下缩到 256 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r176 备份在 harmony-1dm-lite-3.1.80-r176b/），交付 goal 目录 + 源码 zip `-r176.zip`（14,374,500 B）。
- 待真机验证：导出后文件大小是否与源文件一致（152 MB 不再变 10 GB）；点“打开”是否能正常播（坏副本会被重新导出覆盖成正确的 152 MB 再打开）。

## 3.1.80-r175（我改，2026-11-23 16:34，.hap 8,440,792 B，versionCode 134）
- 背景（用户反馈 2026-11-23 16:30，r174 已装上）：r174 点“打开”不再弹保存选择器了（日志 16:30:33 证实：“公共目录已有同名文件，直接打开: /storage/Users/currentUser/Download/com.example.onedm.lite/Yumi Maeda Takes Hardcore Creampie after Intense A_720p_fdc5.mp4”），但系统播放器打开后黑屏、显示“格式不支持或文件受损，请您尝试使用其他应用打开”，无时长。
- 根因：文件本身是好的（用户 2026-11-23 13:45 已确认它在系统文件管理器里能播；文件详情 152.03 MB、1280x720、07:37），位置也对（r174 日志证实打开的就是公共目录里的文件，不是沙箱副本）——问题在应用把文件交给系统播放器的方式。旧版 openPublicFile 有两个缺陷：① URI 是 file:// + 原始路径裸拼接，文件名里的空格/特殊字符没做百分号编码，拼出来的是非法 URI，播放器解析不到文件；② Want 里没带授权标志，播放器没有被临时授予读这个 URI 的权限，读不到文件就报“格式不支持或文件受损”。同一个文件、同一台播放器，文件管理器里点开能播、应用里点“打开”交过去就报错，两者交给播放器的打开方式一定有差别——就是这两处。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、沙箱保底）：(1) MediaHelper.openPublicFile：路径按段百分号编码再拼 file:// URI（新增 toFileUri：按 / 切段、每段 encodeURIComponent、再拼回，空格、#、?、&、中文都编掉，/ 保留），Want 带 flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION（SDK @ohos.app.ability.wantConstant.d.ts：“Temporarily grants the receiver read permission for the URI”，@since 9，手机上可用；只有 FLAG_AUTH_PERSISTABLE_URI_PERMISSION 才是 2in1/平板限定）；打开前记一行日志（URI + MIME）。FileUri.getUriFromPath 只支持沙箱内路径（.d.ts 原文 "the path of file in app sandbox"），公共目录路径不能用它，仍用 file:// URI。(2) MIME 改成具体类型（.mp4→video/mp4、.mkv→video/x-matroska、.webm→video/webm、.mp3→audio/mpeg、.m4a→audio/mp4、.flac→audio/flac、.wav→audio/wav），让播放器直接选对解封装器；其余类型保持原样。(3) 打开前比对文件大小：新增 isPublicCopyComplete(publicPath, srcPath)，公共副本比源文件小就说明是之前写了一半的残留，不能静默打开（播放器会报格式不支持/文件受损），openFile 里查到这样的副本就当作不存在、走导出流程重新导一份完整的再打开；源文件已不在时无法比对，信任已存在的副本（findPublicCopy 只认大小 > 0）。(4) 点“导出”保持 r173 行为不变；r174 的 findPublicCopy（点“打开”先按文件名查公共目录、已存在直接打开）保留，只修它查到文件后“怎么打开”这一步。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 134；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版 512 下缩到 256 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r175 备份在 harmony-1dm-lite-3.1.80-r175b/），交付 goal 目录 + 源码 zip `-r175.zip`（14,370,816 B）。
- 待真机验证：点“打开”系统播放器是否能正常播出画面与时长、不再报格式不支持或文件受损。

## 3.1.80-r174（我改，2026-11-23 16:26，.hap 8,437,447 B，versionCode 133）
- 背景（用户反馈 2026-11-23 16:20，r173 已装上）：点“打开”播一个已下载好的视频时，弹出了系统“选择路径”保存界面，底下还弹出“已有同名文件，是否替换？”（取消/替换），日志 16:20:05 记了“保存选择器：用户取消”。该文件 Yumi Maeda Takes Hardcore Creampie after Intense A_720p_fdc5.mp4 在 r170 日志（14:53:58）里已成功导出到 /storage/Users/currentUser/Download/com.example.onedm.lite/，点“打开”时不应再导出、不应再弹保存界面。
- 根因：openFile 判断“文件是否已在公共目录”只看任务存的路径是否以公共目录开头（filePath.startsWith(pubDir)）——任务路径多半在沙箱（下载时公共目录未确立走了 r167 保底），而文件早已导出到公共目录；且新启动后 resolveDir() 是空的（r170 起不再持久化缓存），于是每次都以为文件不在公共目录、又去调 exportToPublicDir 弹 DEFAULT 模式保存界面，撞上已存在的同名文件。
- 文件夹名核查（com.example.onedm.lite 与 OneDM 是否为同一文件夹）：华为官方《Saving User Files》写 DOWNLOAD 模式创建的是“以当前 HAP 包名命名的文件夹”（a folder with the current HAP bundle name will be created in the Download directory），r170 日志的原始路径也证实是 Download/com.example.onedm.lite；但 16:20 截图里保存界面显示的目标文件夹叫 OneDM（底下写“将文件保存至 "OneDM"”），且该文件夹 38 分钟前（约 15:42，r173 运行期间）被改过、内有 3 项。两者是否同一文件夹（保存界面按应用名显示文件夹）、还是盘上有两个文件夹，云端无法实证——r174 的存在性检查把两处都覆盖了（见下）。待用户在文件管理器里确认：Download/ 下是否同时存在 com.example.onedm.lite 与 OneDM 两个文件夹。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、沙箱保底）：(1) MediaHelper 新增 findPublicCopy(context, fileName)：先 resolveDir()，拿不到就 DOWNLOAD 模式静默取一次目录路径（无弹窗，只为拿到路径）；按文件名在公共目录里查，另查同级应用名文件夹 Download/OneDM（与前者去重），只认大小 > 0 的文件，查到返回完整路径、查不到返回 ''。(2) MediaHelper.openFile 先调 findPublicCopy，查到直接 openPublicFile 播放，不调 exportToPublicDir、不弹任何选择器；只有确实不在公共目录时才走 r173 的 DEFAULT 模式 save 导出。(3) 点“导出”保持 r173 行为不变；exportToPublicDir 的 r173 核心逻辑（系统签发文件 URI + 异步分块写 + 取消直接返回 + 写失败重试一次）未动。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 133；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r174 备份在 harmony-1dm-lite-3.1.80-r174b/），交付 goal 目录 + 源码 zip `-r174.zip`（14,353,144 B）。
- 待真机验证：已在公共目录的文件点“打开”是否直接播、不弹保存选择器；不在公共目录的文件点“打开”是否只弹一次保存界面；Download/ 下 com.example.onedm.lite 与 OneDM 是否为同一文件夹（文件管理器里看）。

## 3.1.80-r173（我改，2026-11-23 15:18，.hap 8,434,416 B，versionCode 132）
- 背景（用户贴的分析 + 官方文档核查结论）：用户指出“导出失败: Operation not permitted”是文件管理错误码 13900001，本质是应用对目标 URI/路径没有访问授权；公共目录下的文件属于用户文件，应用不能直接用文件接口按物理路径读写，必须通过系统文件选择器获取授权 URI 后访问；对 URI 做拼接（在目录 URI 后面拼子目录或文件名）——拼接后的 URI 默认未授权，正是 13900001 的典型触发场景。核查确认：华为官方《File URI Specifications》明确写“系统不能保证应用自行拼接的 URI 可用”；《Saving User Files》给手机的官方路线就是 DocumentViewPicker.save() + pickerMode=DOWNLOAD 取文件夹 URI，再由 save() 返回系统签发的文件 URI；fs.open 明确支持 URI；持久化仅 2in1 设备可用（手机上不可用）。结论：r172 的“目录 URI + '/' + 文件名拼文件 URI”不被官方保证，很可能在真机上失败——不要再让用户去测 r172，直接按官方做法做 r173。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、沙箱保底）：(1) MediaHelper.exportToPublicDir 手机分支改走 DEFAULT 模式 save：先 DOWNLOAD 模式静默取 Download/<包名>/ 文件夹 URI（ensurePublicDirUri，只当默认保存位置），再用 DEFAULT 模式 save 预置 defaultFilePathUri=文件夹 URI、newFileNames=[文件名]，拉起保存界面（已预置到 Download/<包名>/ 且文件名已填好，用户点确认即可），拿系统签发的文件 URI 后 await fs.open(文件URI) 异步分块写进去；删掉 r172 的拼 URI 逻辑（dirUri + '/' + encodeURIComponent(fileName)）与 tryWriteToPublicDirUri；写失败时重新取文件夹 URI、再 DEFAULT-save 一次，只重试一次；用户取消直接返回，不再重试、不再弹选择器。新增 PublicExportResult 接口 { path, cancelled } 承载“用户是否取消”，exportToPublicDir 返回它（平板分支 cancelled 恒为 false）。(2) 写循环抽成 writeFileToUri（返回写好的字节数，失败返回 -1），tryExportPreset 与 exportViaSavePicker 共用；exportViaSavePicker 行为不变（DEFAULT 模式无预置）。(3) 调用方：DownloadList.exportFile 与 openFile 在 exportToPublicDir 返回 cancelled=true 时不再弹保存选择器（直接提示“导出未完成”/返回 false）；Logs 导出取 .path，其余不动。调用时机不变（只在用户点“导出”/“打开”时弹选择器，不在下载完成自动转码、后台任务里调）。
- 编译：一次通过，BUILD SUCCESSFUL（33s）。hap 已验（module.json versionCode 132；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r173 备份在 harmony-1dm-lite-3.1.80-r173b/），交付 goal 目录 + 源码 zip `-r173.zip`（14,349,245 B）。
- 待真机验证：点“导出”保存界面是否已预置到 Download/com.example.onedm.lite 且文件名已填好、确认后文件是否真正落到系统“下载”里且大小一致、点“打开”是否能播。

## 3.1.80-r172（我改，2026-11-23 15:06，.hap 8,435,037 B，versionCode 131）
- 背景（用户日志 2026-11-23 15:02，r171 已装上）：3 条历史崩溃全是旧的 APP_FREEZE（r168 时代），r169/r170/r171 无新冻住；15:02:17 导出失败 Operation not permitted，r171 的重试（重新取目录再试一次）在跑，15:02:18 新取 URI 再试也失败；15:02:28 又一次导出失败、重试也失败。
- 根因：exportToPublicDir 仍用 copyFileSync 往原始路径拷；选择器的授权只认 URI，不认原始路径——r168 的保存选择器导出已经证明过这一点（改成 fs.open(URI) 才通）；14:53:58 那次成功只是授权恰好还覆盖着原始路径，撞上了，不是常态。SDK 已核对：@ohos.file.fs.d.ts 里 fs.open 明确写着支持 URI。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、保存选择器兜底与沙箱保底）：(1) PublicDownloadDir 新增 ensurePublicDirUri——手机每次 DOWNLOAD 模式新取目录 URI 交出来（平板无选择器 URI，返回 ''）；(2) MediaHelper.exportToPublicDir 改成手机拿目录 URI 拼文件 URI（目录URI + '/' + encodeURIComponent(文件名)），await fs.open(文件URI, READ_WRITE|CREATE|TRUNC) 打开目标，源文件 await fs.open(READ_ONLY) 打开，1MB 一块异步分块读出、写进去，写完核对总字节数与源文件大小一致，全程 try/finally 关两个 fd；写失败仍新取一次目录 URI 再试一次（只重试一次），两次都失败返回 '' 走保存选择器兜底；平板无 URI 时走原始路径拷贝（tryCopyToPublicDir，原样保留）。(3) 下载引擎往公共目录直接写文件那条路这次没动（用户日志里只有导出失败，没有下载失败）。
- 编译：一次通过，BUILD SUCCESSFUL（33s）。hap 已验（module.json versionCode 131；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版 LANCZOS 对比均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r172 备份在 harmony-1dm-lite-3.1.80-r172b/），交付 goal 目录 + 源码 zip `-r172.zip`（14,348,035 B）。
- 待真机验证：点“导出”文件是否真正落到系统“下载”里且大小一致、同一会话连续导出多个文件是否每次都成、点“打开”是否能播。

## 3.1.80-r171（我改，2026-11-23 14:58，.hap 8,427,174 B，versionCode 130）
- 背景（用户日志 2026-11-23 14:53–14:54，r170 已装上）：3 条历史崩溃全是旧的 APP_FREEZE（r168 时代），r169/r170 无新冻住；日志里不再出现“新取的下载目录授权激活失败”与“持久化授权失败”——r170 把 activate/persist 从新取路径上拿掉了，起效了。14:53:58 I 已导出到系统下载目录: /storage/Users/currentUser/Download/com.example.onedm.lite/Yumi Maeda Takes Hardcore Creampie after Intense A_720p_fdc5.mp4——第一次导出成功了，r170 的“新取 URI 直接用”在本会话第一次是通的；14:54:01 W 导出失败: Operation not permitted（同一秒两条）——紧接着两次导出又失败了；14:54:09 W 保存选择器：用户取消——兜底的保存选择器弹出来，用户又取消了。
- 根因：DOWNLOAD 模式取到的目录 URI 的临时授权不能跨多次写复用——第一次写成了，之后再拿缓存的路径去写就报 Operation not permitted（单次有效，或有效期极短，3 秒后就没了）。r170 的 grantedThisSession + cachedDir 会话内复用正好撞上这一点：第一次导出把 grantedThisSession 置 true、缓存了路径，之后两次导出直接拿缓存路径去写，授权已失效，所以失败。DOWNLOAD 模式取目录本身无弹窗（r164–r170 各轮日志：多次 ensure 调用均未见用户侧弹窗，只有保存选择器那次是用户主动取消），每次新取开销小，是正确做法。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、保存选择器兜底与沙箱保底、不在后台任务里弹选择器）：(1) PublicDownloadDir.ensurePhoneDirPath 去掉 grantedThisSession/cachedDir 会话内复用短路，删掉 grantedThisSession 字段（init 的清零一并删掉）——每次需要公共目录时都 DOWNLOAD 模式新取一个 URI，转路径后立即用；cachedDir 只记最近一次取到的路径供 resolveDir() 同步返回；文件头注释与相关注释同步改掉（“本会话内复用”说法已作废）。(2) MediaHelper.exportToPublicDir 改成 async（入参改 common.UIAbilityContext）：写失败时调一次 ensurePublicDirPath 重新取目录（新取 URI）再写一次，只重试一次；两次都失败返回 ''，调用方走保存选择器兜底；抽出 tryCopyToPublicDir 私有方法做单次拷贝。调用方同步改：DownloadList.exportFile 与 Logs 导出加 await，MediaHelper.openFile 不再另行 ensure+重试（exportToPublicDir 内部已重试）。(3) DownloadEngine.addTask：每次新下载有 uiContext 就新取一次公共目录 URI（原来只在 resolveDir() 为 '' 时才 ensure，缓存路径的授权失效后新下载会直接写死路）；无 uiContext（后台 Scheduler）保持原样。MediaHelper.downloadDir 与 Logs 导出的“持久化授权”过时注释一并改掉。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 130；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r171 备份在 harmony-1dm-lite-3.1.80-r171b/），交付 goal 目录 + 源码 zip `-r171.zip`（14,346,279 B）。
- 待真机验证：同一会话里连续导出多个文件是否每次都能落到系统“下载”里、新下载是否直接落在 Download/com.example.onedm.lite、点“打开”是否能播。

## 3.1.80-r170（我改，2026-11-23 14:50，.hap 8,426,569 B，versionCode 129）
- 背景（用户日志 2026-11-23 14:44:13，r169 已装上）：3 条历史崩溃全是旧的 APP_FREEZE（14:35:08/14:39:24/14:39:55，r168 时代），r169 这一轮没有新冻住——异步导出起效了。但导出还是没跑通：激活仍失败（14:44:14 / 14:44:22 / 14:44:30 W 新取的下载目录授权激活失败，无法使用）、保存选择器被用户取消（14:44:30 W 保存选择器：用户取消）、公共目录未确立（14:44:30 / 14:44:40）。每次导出都要手动选位置，用户不想这么用。
- 核查结论（先核查再动手，三问都查了 SDK 与华为官方文档）：(a) FolderObtain：手机上没有——getUserDownloadDir() 要求该 syscap，缺失报 801；这台 Mate 80 Pro 上 canIUse 运行时返回 false（日志一直走 picker 路径可证），这是机型/形态能力，声明权限拿不到。(b) READ_WRITE_DOWNLOAD_DIRECTORY：PermissionDefinitions.json 里它是普通级 user_grant（availableLevel normal、availableType NORMAL、since 11），三方应用能申请，但它只解决 201（权限校验），解决不了 801（能力不支持）——手机上就算拿到权限，getUserDownloadDir() 还是报 801，所以直接取系统下载目录这条路在手机上走不通，3.1.16 的结论不变，但原因在 syscap 不在权限级。(c) DocumentViewPicker 除 DOWNLOAD 外：DocumentPickerMode 只有 DEFAULT 与 DOWNLOAD；DocumentSelectMode 虽有 FOLDER（经 select() 选文件夹，syscap FolderSelection），但返回的 URI 权限同样是临时的、持久化同样只支持 2in1，还要用户手动导航选文件夹，比 DOWNLOAD 模式（静默）更差，不值得做。
- 根因（华为官方文档《保存用户文件》V5 原文可证）：选择器返回的 URI 权限是临时的（应用退出即失效），“持久化仅 2in1 设备可用”。所以手机上 persistPermission 必报 Operation not permitted（13900001）、activatePermission 也必失败；r166 把“新取 URI 必须先激活”当成硬条件，等于把本会话内唯一可用的临时授权也拦掉了。反证：r164 时代代码没有 activate 调用、新取 URI 直接用，13:41:24 的导出成功过。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg、分片/续传/重试、下载落点偏好、其他设置）：PublicDownloadDir.ensurePhoneDirPath 改成“新取 URI 直接用”——本会话内复用（新增 grantedThisSession 标记，init() 在每次启动时清零）；新取时 DOWNLOAD 模式取目录 URI 后直接按原始路径用，不调 activate、不调 persist；跨启动不再把 URI 写进 preferences（临时授权随退出失效，缓存下来也没用）；删掉已无调用的 persist() 与 saveCache()；activate() 只剩 init() 在调（清理 r164–r169 留下的旧缓存，激活失败即清掉、记一条 W）；文件头注释与 MediaHelper/DownloadList/DownloadEngine 里三处过时注释同步改掉（“持久化授权”说法已作废）。保存选择器兜底（exportViaSavePicker）与 r167 沙箱保底原样保留，只在取目录本身失败时才走。下载/导出/打开的调用方与调用时机一处没动。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 129；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r170 备份在 harmony-1dm-lite-3.1.80-r170b/），交付 goal 目录 + 源码 zip `-r170.zip`（14,342,734 B）。
- 待真机验证：新下载是否直接落在 Download/com.example.onedm.lite（不再走沙箱保底）、点“导出”是否不再需要手动选位置、点“打开”是否能播；另看启动日志里是否不再出现“新取的下载目录授权激活失败”与“持久化授权失败”。
## 3.1.80-r169（我改，2026-11-23 14:42，.hap 8,430,158 B，versionCode 128）
- 背景（用户日志 2026-11-23 14:39:47）：r168 装上后连续 3 次 APP_FREEZE（系统事件，不是 APP_CRASH）：14:35:08（r168 首次启动 14:35:00 后约 8 秒）、14:39:24、14:39:55（14:39:47 重启后约 8 秒）。启动本身正常（EntryAbility、各 Store、DownloadEngine 载入 1 个任务都完成），公共目录仍未确立（14:39:48 W 系统下载目录未确立）。r167 时代没有 APP_FREEZE，r168 一装上就连续冻住，时间点都卡在启动后约 8 秒、用户在测“导出”/“打开”的时候。
- 根因（已核对代码）：r168 的 exportViaSavePicker 用的是同步写法——fs.openSync(URI) + fs.openSync(源文件) + 1MB 一块 fs.readSync/fs.writeSync 循环，全程跑在主线程（UI 线程）上。导出的文件很大（用户测的那个 MP4 约 152MB），同步拷几百兆会把主线程堵住好几秒，超过系统无响应阈值就报 APP_FREEZE。r168 之前没有这段同步拷大文件的代码，所以之前不冻。
- 改动（只改应用层 ArkTS，只动 MediaHelper.exportViaSavePicker；不动 native/FFmpeg、分片/续传/重试、下载落点、目录授权、保存选择器调用时机、其他设置）：把 fs.statSync/openSync/readSync/writeSync/closeSync 全换成异步版（await fs.stat / await fs.open / await fs.read / await fs.write / await fs.close），函数本身已是 async、两处调用方（DownloadList.exportFile、MediaHelper.openFile）本来就是 await 调用，不用改。逻辑不变：保存选择器返回 URI 后 await fs.open(URI, READ_WRITE|CREATE|TRUNC) 打开目标，await fs.open(源文件, READ_ONLY) 打开源文件，1MB 一块分块读出、写进去（部分写循环写完剩余段），写完核对总字节数与源文件大小一致，全程 try/finally 关两个 fd，出错记 W“保存选择器导出失败: <错>”并返回 ''。SDK 核对：@ohos.file.fs.d.ts 里异步版 open/read/write/close/stat 的参数与同步版一致（ReadOptions.offset 是文件位置偏移，默认从当前 filePointer 读写）。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 128；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r169 备份在 harmony-1dm-lite-3.1.80-r169b/），交付 goal 目录 + 源码 zip `-r169.zip`（14,355,375 B）。
- 待真机验证：点“导出”导大文件时应用是否还冻住/无响应、导出后文件是否在系统“下载”里且大小与源文件一致、点“打开”是否能播。
## 3.1.80-r168（我改，2026-11-23 14:33，.hap 8,429,758 B，versionCode 127）
- 背景（用户日志 2026-11-23 14:29–14:30，r167 已装上）：选择器弹出来了（用户还取消了一次），但选完位置仍报“保存选择器导出失败: Operation not permitted”；另有“新取的下载目录授权激活失败，无法使用”（14:29:48 / 14:30:00 / 14:30:03，老问题）与“系统下载目录未确立”（14:30:02 / 14:30:12）。结合 13:41:24 那次导出曾经成功过，说明往公共目录写本身是能成的，问题在 r167 的 exportViaSavePicker 写法上。
- 根因：r167 的 exportViaSavePicker 是“URI 直拷不行再试原始路径”——先 fs.copyFileSync(源文件, URI)，不行再 fs.copyFileSync(源文件, fileUriToPath(URI))。这两条路都不对：copyFileSync 要的是文件系统路径、不是 URI；把 URI 转成原始路径再拷，应用并没有那条原始路径的写权限（选择器的授权是绑在 URI 上的，不是绑在原始路径上的），所以都报 Operation not permitted。SDK 已核对：fs.open / openSync 的文档明确写着“This API supports the use of a URI”，path 可以是“Application sandbox path or URI”；copyFileSync 的文档则不提 URI。DocumentSaveOptions.newFileNames 的用法不变。
- 改动（只改应用层 ArkTS，只动 MediaHelper.exportViaSavePicker，不动 native/FFmpeg，不动分片/续传/重试，不动下载落点，不动目录授权那套，不动其他设置）：保存选择器返回 URI 后，不再 copyFileSync、不再转原始路径。改成 fs.openSync(destUri, READ_WRITE | CREATE | TRUNC) 打开目标（走选择器授权），源文件 fs.openSync(READ_ONLY) 打开，1MB 一块分块读出、写进去（部分写用 buf.slice 拼剩余段，避免 WriteOptions offset 歧义），写完核对总字节数与源文件大小一致，全程 try/finally 关两个 fd，出错记 W“保存选择器导出失败: <错>”并返回 ''。fileUriToPath 保留（openFile 里拿保存后的路径调 viewData 打开仍用它——读公共目录路径系统播放器能读，写才需要 URI）。exportViaSavePicker 的调用方不变：只被 DownloadList.exportFile（点“导出”）与 MediaHelper.openFile（点“打开”）在用户操作时机调用，不在下载完成自动转码、后台任务、日志导出等地方调；用户取消仍按“保存选择器：用户取消”记 W 并返回 ''。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 127；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r168 备份在 harmony-1dm-lite-3.1.80-r168b/），交付 goal 目录 + 源码 zip `-r168.zip`。
- 待真机验证：点“导出”选完保存位置后，文件是否真正出现在系统“下载”里且大小与源文件一致；点“打开”是否能播。r167 的下载保底/导出选择器、r166 的重启后首次下载/导出、r165 的新下载落点/设置页变化、r164 的设置/默认路径/点“打开”、r163 的 MP4 播放、r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r167（我改，2026-11-23 14:24，.hap 8,427,545 B，versionCode 126）
- 背景（用户日志 2026-11-23 14:18:24）：在 Pornhub 视频页（viewkey=6a8c7b1c11ed5）嗅探到 HLS（em-h.phncdn.com …/60049445/720P_4000K…/master.m3u8）后点下载，“新取的下载目录授权激活失败，无法使用”“加入下载队列失败: … - 系统下载目录未确立，下载未开始”，另 14:18:26 “系统下载目录未确立”。r166 新加的 activate(dirUri) 本身也失败了。结合 14:09 日志（persistPermission 报 Operation not permitted、导出失败），结论是这台手机上 DocumentViewPicker DOWNLOAD 模式拿到的目录 URI，走 fileShare.persistPermission / activatePermission 都立不起来，目录授权这条路走不通；再硬拦下去用户一个文件都下不了。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg，不动分片/续传/重试，不动下载落点偏好，不动其他设置）：(1) 解除下载硬拦截：DownloadEngine.addTask 里“系统下载目录未确立，下载未开始”抛错改掉，公共目录已确立就用它，未确立时先 ensure 一次，仍失败走应用专属目录（沙箱 filesDir/downloads）先把文件下下来，记 W“系统下载目录未确立，下载先存应用专属目录，完成后点‘导出’可移到系统下载目录”；公共目录一旦确立新下载自动走公共目录。新增 MediaHelper.downloadDirForDownload()（公共优先、未确立走沙箱）与 sandboxDownloadDir()，getDownloadPath/uniquePathFor 改走它。(2) 导出改走按文件保存选择器：DownloadList.exportFile 先走现有流程（ensure + exportToPublicDir），失败不再退沙箱，改用 DocumentViewPicker 保存模式（DocumentSaveOptions，newFileNames=[文件名]，默认保存模式）让用户选一次保存位置（默认就是系统“下载”），选择器把文件存过去；成功记 I 并弹“已导出到 <路径>”，取消/失败记 W 并弹“导出未完成”。新增 MediaHelper.exportViaSavePicker()（返回保存后的 URI，不对它调 persist/activate；URI 直拷不行再试原始路径）与 fileUriToPath()。(3) MediaHelper.openFile 跟着改：公共目录失败时也走保存选择器路径，拿到保存后的路径再 viewData 打开；保存失败/取消返 false，DownloadList 弹“未能打开这个文件：文件未导出，请重试”。不再退 exportToSandboxDir 去打开（系统播放器读不到沙箱）。exportToSandboxDir 函数保留（Logs 日志导出仍在用）。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 126；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r167 备份在 harmony-1dm-lite-3.1.80-r167b/），交付 goal 目录 + 源码 zip `-r167.zip`。
- 待真机验证：公共目录授权失败时下载是否能开始并完成、点“导出”是否弹出保存选择器并能存到系统“下载”、点“打开”是否能播。r166 的重启后首次下载/导出、r165 的新下载落点/设置页变化、r164 的设置/默认路径/点“打开”、r163 的 MP4 播放、r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r166（我改，2026-11-23 14:12，.hap 8,421,426 B，versionCode 125）
- 背景（用户日志 2026-11-23 14:09:04–14:09:06）：启动时“公共下载目录授权已失效，已清除缓存；下次导出到系统下载目录时会重新获取（不影响应用内下载）”，随后导出时“系统下载目录未确立，无法导出到公共目录”“持久化授权失败: Operation not permitted”“导出失败: Operation not permitted”。7 条历史崩溃全是旧的，无新崩溃。重启后缓存的授权激活失败被清掉，重新获取目录时 persistPermission 报 Operation not permitted，导出跟着失败，公共下载目录一直确立不起来。
- 根因（PublicDownloadDir.ets）：ensurePhoneDirPath 里“复用已持久化目录”那支调了 activate(cachedUri)，但“首次经 DOWNLOAD 模式取目录”那支只调了 persist(dirUri)、从没调 activate(dirUri)。新取的 URI 没激活就直接拿原始路径去读写，persist 一失败（这台机器上 persistPermission 时好时坏）就报 Operation not permitted、导出失败。13:41:24 那次导出成功过，说明选择器本身能拿到可写的 URI，问题在“没激活 + 持久化失败即全败”这个流程。
- 改动（只改 PublicDownloadDir.ets，不动 native/FFmpeg，不动分片/续传/重试，不动打开文件逻辑，不动下载落点，不动其他设置）：(1) ensurePhoneDirPath 里经 DOWNLOAD 模式拿到 dirUri 后，先调一次 activate(dirUri)；激活失败返回 ''（这个 URI 用不了，让调用方按现有人话提示处理，不再往下走）；激活成功才继续往下走。(2) 持久化失败不再全败：activate 成功后调 persist(dirUri)，失败只记一条 W（已有“持久化授权失败”那行），不返回 ''、不丢掉这个 URI——本会话里它已激活、能正常读写；cachedUri/cachedDir 照常写缓存并返回 dirPath。下次启动若缓存的激活又失效，走现有的清缓存 + 重新获取流程。(3) init 里激活失败清缓存那行 W 去掉“（不影响应用内下载）”——现在下载就是走公共目录，授权失效是会影响下载的；改成“公共下载目录授权已失效，已清除缓存；下次下载/导出时会重新获取”。init 其他逻辑不动。
- 编译：一次通过，BUILD SUCCESSFUL（31s）。hap 已验（module.json versionCode 125；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r166 备份在 harmony-1dm-lite-3.1.80-r166b/），交付 goal 目录 + 源码 zip `-r166.zip`（14,349,509 B）。
- 待真机验证：重启后首次下载/导出是否能正常进公共目录、日志里是否还有“持久化授权失败”导致导出失败、授权失效时重新获取是否能用；点“打开”是否能播。

## 3.1.80-r165（我改，2026-11-23 14:06，.hap 8,421,005 B，versionCode 124）
- 背景（用户要求 2026-11-23 14:04）：下载直接走“我的手机/Download/com.example.onedm.lite”这个位置（DocumentViewPicker DOWNLOAD 模式确立的公共目录本身），不要再往下面拼一层子文件夹。r164 虽把下载位置固定为系统“下载”目录，但 MediaHelper.downloadDir() 在公共目录已确立时返回的是 `${pub}/${store.downloadDir}`（store.downloadDir 默认 'downloads'），新下载实际落在 Download/com.example.onedm.lite/downloads；而 exportToPublicDir 是直接拷到 `${publicDir}/${fileName}`，即 Download/com.example.onedm.lite——两者不一致，用户要的是后者这个位置。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg，不动分片/续传/重试，不动打开文件逻辑，不动其他设置）：(1) MediaHelper.downloadDir() 直接返回公共目录本身（PublicDownloadDir.resolveDir() 的返回值，手机上就是 Download/com.example.onedm.lite），不再拼 `/${store.downloadDir}`，仍 mkdirSync 一下；未确立时保持 r164 的行为（返回 '' 并记 W，不回落沙箱）。SettingsStore 的 import 随之删除（该文件里只有 downloadDir() 在用它）。(2) 设置页去掉已失效的子文件夹名输入框（改了也不再起作用，留着是死控件）：删 TextInput 与“子文件夹名”标题行、“下载位置”下方改成固定显示系统“下载”目录与当前路径（已确立显示公共目录本身，未确立显示“（未确立：首次下载时会自动获取）”）；Settings.ets 里 @State downloadDir、加载与保存三处一并删掉。SettingsStore.downloadDir 字段保留（兼容旧偏好，不删），注释改成“旧的子文件夹名，仅保留兼容”，不再用于拼公共下载路径。(3) 其余走 downloadDir() 的调用（DownloadEngine.getDownloadPath/uniquePathFor、downloadDirSize、cleanTempFiles、writeTextFile/readTextFile、exportToPublicDir）不用改，落点自动变成公共目录本身；cleanTempFiles 原来清的是沙箱子目录，现清的是公共目录本身里的 .tmp/.part/.crdownload——只清残片后缀，不动已下载文件。
- 全项目 grep 确认：公共下载路径的构造处不再出现 `/${downloadDir}` 拼接（除 SettingsStore 字段本身的读写与 MediaHelper 注释里对旧行为的说明外）；Settings.ets 已无 downloadDir 引用（除 downloadDirSize/downloadDirPathText 外）；MediaHelper.ets 已无 SettingsStore 引用。
- 编译：一次通过，BUILD SUCCESSFUL（36s）。hap 已验（module.json versionCode 124；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r165 备份在 harmony-1dm-lite-3.1.80-r165b/），交付 goal 目录 + 源码 zip `-r165.zip`。
- 待真机验证：新下载是否直接落在 Download/com.example.onedm.lite、不再进 downloads 子文件夹；设置里子文件夹名输入框是否已去掉、当前路径是否显示公共目录本身；点“打开”是否能播。

## 3.1.80-r164（我改，2026-11-23 14:00，.hap 8,424,712 B，versionCode 123）
- 背景（用户反馈 2026-11-23 13:45）：(1) 点软件里下载任务的“打开”播不了（报“格式不支持或文件受损”），去系统文件管理器打开同一个 MP4 能播——文件本身没问题，是软件内“打开”的路径有问题；(2) 下载位置删掉“应用专属目录”选项，默认就用系统“下载”目录。根因：MediaHelper.openFile 先 exportToPublicDir 拷到公共下载目录，失败（返回 ''）就退到 exportToSandboxDir 拷到沙箱 files/Download，再用 viewData + file:// URI 调系统播放器；沙箱路径（/data/storage/el2/base/haps/entry/files/...）是 OneDM 私有的，系统播放器读不到，于是报“格式不支持或文件受损”。而文件管理器打开的是公共目录里的副本，能读所以能播。日志里公共目录授权时好时坏（“公共下载目录授权已失效”“持久化授权失败: Operation not permitted”），所以 exportToPublicDir 常失败、常退到沙箱。
- 改动（只改应用层 ArkTS，不动 native/FFmpeg，不动分片/续传/重试，不动其他设置）：(1) 下载位置固定系统“下载”目录：SettingsStore.downloadLocation 默认值改 'public'，加载偏好时旧值 'sandbox' 自动迁移成 'public' 并落盘；设置页删掉 sandbox/public 两个切换按钮，改成固定显示“系统‘下载’目录（文件管理器‘下载’里直接可见）”，子文件夹名输入框（downloadDir，默认 'downloads'）保留，仍是公共下载目录下的子文件夹；当前路径行：已确立显示公共路径，未确立显示“（未确立：首次下载时会自动获取）”，不再显示沙箱路径；applyDownloadLocation / trySetPublicLocation 随按钮删除（其余代码不再调用）。(2) MediaHelper.downloadDir() 不再回落沙箱：resolveDir() 非空就用它（+ 子文件夹名），为空返回 '' 并记一条 W“系统下载目录未确立”；downloadDirSize() 空路径返 0；cleanTempFiles() 改走 downloadDir()、空路径直接返回；writeTextFile() 空路径抛错（调用方都有 try/catch）；readTextFile() 空路径返 ''。(3) MediaHelper.openFile 不再退沙箱：文件已在公共目录下直接用新增 openPublicFile() 打开（viewData + file://）；否则 exportToPublicDir，失败调一次 PublicDownloadDir.ensurePublicDirPath(context) 重新确立（复用已持久化的授权，失效时才走选择器；在用户点“打开”的操作时机调用）再试一次；仍失败返回 false。DownloadList.openFile：文件已在公共目录下直接 openPublicFile；否则走改过的 openFile，返回 false 弹人话 Toast“系统下载目录未确立，请重新打开一次或去设置里确认下载位置”。exportToSandboxDir 保留（Logs 日志导出与 DownloadList.exportFile 仍在用），但 openFile 与下载主路径不再用它。(4) 下载开始前确保公共目录：DownloadEngine.addTask 新增第 9 个可选参数 uiContext?: common.UIAbilityContext；入口处 resolveDir() 为空时，若传了 uiContext 就调 ensurePublicDirPath 确立一次，仍为空则抛错“系统下载目录未确立，下载未开始”（调用方弹提示），不静默写沙箱；后台 Scheduler 不传 uiContext（不弹选择器），失败由它下次重试。addTask 调用方补传 getContext(this) as common.UIAbilityContext：DownloadList（重新下载/剪贴板 X 视频/剪贴板 URL/编辑器 X 视频/编辑器 URL 共 5 处）、DriveBrowser（1 处）；Grabber.addAllToQueue 新增第 3 个可选参数 uiContext 透传给 addTask，调用方 BrowserLite（3 处）与 CapturedLinks（2 处）补传。getDownloadPath() 空路径返 ''、uniquePathFor() 空路径返 ''、renameTask 空路径记 W 返 false（moveTask 无调用方，死代码不动）。(5) Logs.ets 导出日志：ensurePublicDirPath 移到 writeTextFile 之前，确立失败弹“系统下载目录未确立，无法导出日志”并返回（不再先写沙箱再导）。
- 全项目 grep 确认：SettingsStore 默认值、设置页按钮、downloadDir 回落、openFile 沙箱退路均已无 'sandbox' 下载位置分支；残留的 'sandbox' 只有两处——SettingsStore 里的旧值迁移判断（就是迁移本身）与 exportToSandboxDir 函数体（Logs 导出/DownloadList.exportFile 仍在用，保留）。
- 编译：一次通过，BUILD SUCCESSFUL（34s）。hap 已验（module.json versionCode 123；libs/arm64-v8a/libentry.so 4,560,016 B；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r164 备份在 harmony-1dm-lite-3.1.80-r164b/），交付 goal 目录 + 源码 zip `-r164.zip`。
- 待真机验证：设置里是否已无应用专属目录选项、默认是不是系统“下载”目录；新下载是否直接进系统“下载”目录（文件管理器“下载”里直接可见）；点“打开”是否能播；公共目录授权失效时是否有人话提示而不静默回沙箱。r163 的 MP4 播放、r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r163（我改，2026-11-23 13:39，.hap 8,425,241 B，versionCode 122）
- 背景：r162 结论——用户日志（2026-11-23 13:26:49–13:26:52）显示 7 条历史崩溃全是旧的、r162 无新崩溃，“FFmpeg 重封装完成”在 13:26:50 与模块加载同秒出现，流复制重封装真正跑通；但用户截图显示转出 MP4 播不了（播放器报“格式不支持或文件受损”），文件详情：152.03 MB、1280x720、07:37。系统能读出尺寸与时长，说明宽高/时长不是 0，“轨道参数为 0”的假设不成立，SPS 解析宽高不需要做。根因是样本格式：.ts 里 H.264 是 Annex B（起始码）、AAC 是 ADTS（带帧头），MP4 要求 H.264 为 AVCC（4 字节长度前缀）、AAC 为裸帧；r162 把包原样写进 MP4，播放器解不出样本。
- 改动只在 entry/src/main/cpp/ffmpeg_bridge.cpp（r162 的 avio_open、r161 手动补 extradata、r160 解析器/探测、r159 校验、r158 只复制音视频流与 stream_map、r157 oformat 判空与追踪全部保留）：(1) 写包循环里 rescale 之后、写帧之前做样本格式转换：新增 annexb_to_avcc（Annex B 按 0x000001/0x00000001 起始码切 NAL，每个 NAL 写成 4 字节大端长度 + NAL 数据，不含起始码；非起始码开头则视为已是 AVCC，原样不动；输出 buffer 按 2 倍输入分配，越界即失败）；新增 strip_adts（按 ADTS 头 protection_absent 取头长 7 字节无 CRC/9 字节有 CRC、frame_length 逐帧去头，把负载拼起来；包内多帧循环处理；非 ADTS 原样不动）；新增 convert_packet_for_mp4（按编码选转换，保存 pts/dts/stream_index/flags/duration/pos、av_packet_unref、av_new_packet、memcpy、恢复字段）；转换失败记追踪并 set_err + goto done，退回系统转码，不崩；转换追踪只在首个视频包与首个音频包各记一次（“remux 视频包 Annex B 转 AVCC：旧=N 字节 新=M 字节”“remux 音频包去 ADTS 头：旧=N 字节 新=M 字节”）。(2) 保留参数追踪（轻量）：输入流行补记宽高/采样率/声道，复制流完成行补记输出流对应字段，确认它们不是 0。(3) 旧方向已撤：SPS 解析宽高（BitReader/parse_h264_sps_dimensions/fill_stream_params）与 channel_layout.h 全部删掉；注意 FFmpeg 7.1 的 AVCodecParameters 已删 channels 字段，声道数走 ch_layout.nb_channels（参数追踪仍用它）。
- 编译：一次通过，BUILD SUCCESSFUL（10s，增量）。hap 已验（module.json versionCode 122；libs/arm64-v8a/libentry.so 4,560,016 B，含“Annex B 转 AVCC”“去 ADTS 头”“样本格式转换”字符串，不含“手动补宽高”；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r163 备份在 harmony-1dm-lite-3.1.80-r163b/），交付 goal 目录 + 源码 zip `-r163.zip`（14 MB）。
- 待真机验证：转出 MP4 是否能正常播放；文件大小是否与原 .ts 接近；是否出现 Annex B 转 AVCC 与去 ADTS 头的追踪。r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r162（我改，2026-11-23 13:24，.hap 8,420,937 B，versionCode 121）
- 背景：r161 结论——用户日志（2026-11-23 13:21:38 读回的 23 条 FFmpeg 追踪，13:21:37 那次 r161 运行）显示：手动补 extradata 成功了（h264 流 0：extradata=43，SPS=28 字节 PPS=4 字节；aac 流 1：extradata=2，profile=1 sfi=4 ch=2），解析器仍失败（两条流各读 200 包仍无 extradata），校验通过（extradata 已有），随后追踪停在“共复制 2 条流，跳过 1 条”，没有“写输出头成功”，并出现一条新崩溃 APP_CRASH（time=1795411297671，约 13:21:37）。结论：extradata 不是根因——即使 extradata 齐全，avformat_write_header 还是崩。r159/r160 之所以不闪退，只是校验把 write_header 整段绕开了（没调就没崩），不是 extradata 修好了崩溃。真因：全文件 grep 只有两处 avio_closep（done 清理里），没有任何一处 avio_open。avformat_alloc_output_context2 只分配输出上下文、设格式与 URL，并不打开输出文件；必须显式调 avio_open(&out_ctx->pb, output, AVIO_FLAG_WRITE) 才能拿到可写的 pb。pb 为 NULL 时调 avformat_write_header，MP4/mov 封装器写 ftyp/moov 头时解引用空 pb，直接 native 闪退。这完美解释全部历史：r155/r157/r158 写头崩、r159/r160 校验绕开写头所以不崩、r161 extradata 齐全后校验放行、写头又崩。
- 改动只在 entry/src/main/cpp/ffmpeg_bridge.cpp（FFMPEG_REMUX_ENABLED 保持 true，r159 校验、r160 解析器/探测、r161 手动补 extradata 全部保留——extradata 仍是写 avcC/esds 必需的，只是之前不是崩溃根因）：(1) ffmpeg_remux：avformat_alloc_output_context2 成功、“创建输出成功”之后，立即调 avio_open(&out_ctx->pb, output, AVIO_FLAG_WRITE)；成功记“remux 打开输出成功”，失败记“remux 打开输出失败 ret=%d”并 set_err（“打开输出失败”）后 goto done（退回系统转码）。位置放在复制流之前（打开输出文件后再建输出流、再写头，顺序标准）。(2) ffmpeg_merge：同样补 avio_open（grep 显示全文件无 avio_open，它也缺），alloc_output_context2 成功后同样调，成功/失败记“merge 打开输出成功/失败”，失败 set_err 后 goto done；merge 尚未接 UI，但同病要同治，免得以后一用就闪退。(3) done 清理保持原样（avio_closep 已有 oformat/AVFMT_NOFILE 守卫；r159/r160 走校验兜底时清理已正常跑到“清理完成”，pb 为 NULL 时 avio_closep 安全）。
- 编译：一次通过，BUILD SUCCESSFUL（31s）。hap 已验（module.json versionCode 121；libs/arm64-v8a/libentry.so 4,555,712 B，含“打开输出”×5、“remux 打开输出”×2 字符串；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r162 备份在 harmony-1dm-lite-3.1.80-r162b/），交付 goal 目录 + 源码 zip `-r162.zip`（14 MB）。
- 待真机验证：点转码是否还闪退；是否出现“打开输出成功”与“写输出头成功”；转码是否明显变快、文件大小是否与原 .ts 接近。r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r161（我改，2026-11-23 13:20，.hap 8,420,561 B，versionCode 120）
- 背景：r160 结论——用户日志（2026-11-23 13:16:24 读回的 24 条 FFmpeg 追踪，13:09:04 那次 r160 运行）显示：h264 流 0 与 aac 流 1 在 find_stream_info 后 extradata 都是 0；解析器对两条流都跑了（“尝试解析器补”），但都“读了 200 包仍无 extradata”，ret=-1094995529；随后 r159 写头前校验兜底，主动失败走系统转码（13:10:44 完成，慢速重编码）。6 条历史崩溃全是旧的，r160 无新崩溃——闪退已修好，只是重封装还没跑起来。关键线索：h264 与 aac 两条流的解析器同时失败，说明不是某一路流的数据问题，而是解析器这条路对这个 .ts 不起作用（包可能没按预期喂进去，或解析器没从这路数据里抽出 extradata）。所以本版不再依赖解析器，改手动从包数据里抽 extradata。
- 改动只在 entry/src/main/cpp/ffmpeg_bridge.cpp 的 ffmpeg_remux 相关函数（FFMPEG_REMUX_ENABLED 保持 true，r159 校验保留作兜底）：(1) 解析器先试：fill_extradata_with_parser 原样保留，作为第一步。(2) 解析器失败后手动补 extradata（新增 fill_extradata_manual）：seek 回文件开头后读包（最多 500 包，只处理目标流的包），直接从包数据里抽。H.264（编码 27）：包数据是 Annex B 字节流，扫 0x000001 / 0x00000001 起始码，取 NAL 头字节 & 0x1F 得类型，收集类型 7（SPS）与类型 8（PPS）的 NAL 单元（去尾部 0x00 填充），拿到至少一个 SPS 与一个 PPS 后拼 AVCC（avcC）格式 extradata（1 | SPS[1..3] | 0xFF | 0xE1 | SPS 长度+SPS | PPS 个数 | PPS 长度+PPS），设到流 codecpar 的 extradata。AAC（编码 86018）：包数据是 ADTS 帧，找同步字 0xFFF，从 ADTS 头取 profile / 采样率下标 / 声道配置（校验 sfi ≤ 11 与帧长，防假同步字），拼 2 字节 AudioSpecificConfig（字节 0=(audioObjectType<<3)|(sfi>>1)，字节 1=((sfi&1)<<7)|(ch<<3)），设到 codecpar。HEVC/AV1 本版不手动拼，记“暂不支持手动补”，留给校验兜底。成功记“手动补 extradata 成功：extradata=N（SPS=M 字节 PPS=K 字节 / profile=P sfi=S ch=C）”，失败记“手动补 extradata 失败”；失败只记追踪、不崩；进出都 seek 回文件开头。(3) 调用顺序：find_stream_info 之后，对每条缺 extradata 的 H.264/HEVC/AV1/AAC 流，先解析器、仍为 0 再手动补、仍为 0 留给 r159 校验兜底；无论哪一步成败，调用方都再确认一次回到开头，回不去就主动失败走系统转码。保留 r160 加大探测、r158 只复制音视频流与 stream_map、r157 oformat 判空与追踪。
- 编译：一次通过，BUILD SUCCESSFUL（35s）。hap 已验（module.json versionCode 120；libs/arm64-v8a/libentry.so 4,555,336 B，含“手动补 extradata”×8、“补 extradata”×19 字符串；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版 LANCZOS 均值差 0.0、四角 alpha 0）。
- 已采纳为当前工程（r161 备份在 harmony-1dm-lite-3.1.80-r161b/），交付 goal 目录 + 源码 zip `-r161.zip`（14 MB）。
- 待真机验证：点转码是否还闪退；是否出现“手动补 extradata 成功”或“写输出头成功”；转码是否明显变快、文件大小是否与原 .ts 接近。r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r160（我改，2026-11-23）版本号 119 + 让 FFmpeg 重封装真正跑通：加大探测 + 解析器补 extradata

背景：r159 结果已确认——用户日志（2026-11-23 12:56:53–12:58:50）显示 6 条历史崩溃全是旧的，r159 装上后无新崩溃；“FFmpeg: 模块已加载”出现；“FFmpeg 重封装失败，退回系统转码: 流缺 extradata，无法写 MP4 头: Invalid data found when processing input (-1094995529)”出现，说明 r159 的写头前校验生效了，缺 extradata 时主动失败、不再闪退；系统转码随后成功完成（12:57:56“转码完成”，约 62 秒，是慢速重编码）。结论：闪退已修好，但 FFmpeg 重封装仍没真正跑起来——某条流在 avformat_find_stream_info 后 extradata_size==0，校验把它拦下退回了系统转码。根因：对这个 .ts，find_stream_info 没能从流里抽出 extradata（H.264 的 SPS/PPS 或 AAC 的 AudioSpecificConfig），MP4 写头需要它。

改动（只在 entry/src/main/cpp/ffmpeg_bridge.cpp 的 ffmpeg_remux，FFMPEG_REMUX_ENABLED 保持 true，追踪与 r159 校验保留）：
- 加大探测：avformat_open_input 成功后、avformat_find_stream_info 之前，把 in_ctx->probesize 设为 10MB（10*1024*1024），in_ctx->max_analyze_duration 设为 10 秒（10*AV_TIME_BASE），记追踪“remux 探测加大 probesize=10MB max_analyze_duration=10s”；让 find_stream_info 多读一些包，提高抽出 extradata 的概率。
- 解析器补 extradata（核心修复，新增 fill_extradata_with_parser）：find_stream_info 之后，对每条视频/音频流检查 codecpar->extradata_size；若为 0 且 codec 是 H.264/HEVC/AV1/AAC，就用解析器补——avcodec_find_decoder 找解码器、avcodec_alloc_context3 分配 AVCodecContext、avcodec_parameters_to_context 把流参数拷进 context、av_parser_init 建解析器；av_seek_frame 回到文件开头后读包（av_read_frame），把属于该流的包喂给 av_parser_parse2，解析器在看到 SPS/PPS（H.264）或 ASC（AAC）时把 extradata 填进 context；一旦 context->extradata_size>0 就停（或读满 200 包就停）；avcodec_parameters_from_context 把补好的参数写回流的 codecpar；释放解析器与 context；最后 av_seek_frame 回到开头，保证后续重封装从头读。记追踪：补之前“缺 extradata，尝试解析器补”、成功“补 extradata 成功：extradata=N（读了 M 包）”、失败“补 extradata 失败：读了 M 包仍无 extradata”。解析与读包返回值都处理好，失败只记追踪、不崩；seek 失败也记追踪；补失败后调用方再确认一次回到开头，回不去就主动失败走系统转码，不从半截位置重封装（会出截断文件）。新增变量一律函数顶部声明。
- 校验保留作兜底：r159 的写头前校验（缺 extradata 就主动失败走系统转码）原样保留。若解析器也补不出来，仍退回系统转码、不闪退。
- 保留 r158 的只复制音视频流、stream_map、跳过日志与汇总行；保留 r157 的 oformat 判空与追踪。

编译：一次通过，BUILD SUCCESSFUL（31s）。hap 已验（module.json versionCode 119；libs/arm64-v8a/libentry.so 4,551,144 B，含“探测加大”“补 extradata”字符串；app_icon 512×512 角点 (0,122,244,254)；resources.index 有 OneDM、无 0D9488；CrashLog 不在包内；engine_baidu.png 与透明版均值差 0.0、四角 alpha 0）。

待真机验证：点转码是否还闪退；是否出现“写输出头成功”且转码明显变快、文件大小是否与原 .ts 接近；extradata 是否补上（追踪里“补 extradata 成功”）。r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r159（我改，2026-11-23）版本号 118 + 修复 FFmpeg 重封装写输出头仍闪退：time_base 与 extradata 校验

背景：r158 的修复假设被证实了一半、也被证伪了一半。用户日志（2026-11-23 12:51:30）显示 11 条 FFmpeg 追踪：remux 开始 → 打开输入成功 → 流信息 nb_streams=3 → 创建输出成功 → 流 0 类型=0(video) 编码=27(h264) → 复制流 0 完成（输出流 0）→ 流 1 类型=1(audio) 编码=86018(aac) → 复制流 1 完成（输出流 1）→ 流 2 类型=2(data) 编码=98313(timed_id3) → 跳过流 2 → 共复制 2 条流，跳过 1 条，然后 APP_CRASH（time=1795409489414，约 12:51:29）。结论：第三条流确实是 timed_id3 元数据流，r158 正确跳过了它；但只剩 h264+aac 两条流，avformat_write_header 还是崩了（崩在“共复制 2 条流”之后、“写输出头成功”之前）。所以数据流不是唯一原因，写输出头本身对这路 h264+aac 也有问题。最可疑的两点：(a) 输出流的 time_base 没显式设（copy_stream_params 只拷 codecpar，没设 time_base；若 time_base 是 0/0，MP4 封装器在写输出头时可能除零）；(b) 某条流的 extradata（H.264 的 SPS/PPS、AAC 的 AudioSpecificConfig）缺失或异常，MP4 写 avcC/esds 时崩了。

改动（只在 entry/src/main/cpp/ffmpeg_bridge.cpp 的 ffmpeg_remux，FFMPEG_REMUX_ENABLED 保持 true，追踪保留）：
- 追踪 extradata 与 time_base：avformat_find_stream_info 成功后，对每条输入流记一行“remux 输入流 i 类型=… 编码=… extradata=N time_base=num/den”；复制流完成时也记输出流的 time_base。
- 显式设输出流 time_base：copy_stream_params 里 avcodec_parameters_copy 成功后，加一句 out_stream->time_base = in_stream->time_base（若 in_stream->time_base 是 0/0 则用 av_make_q(1, 90000) 兜底）。
- 写输出头前校验，缺 extradata 就主动失败（不崩）：调 avformat_write_header 之前，对每条已复制的视频/音频流校验——codec_id 是 H.264(27)/HEVC(173)/AV1(225)/AAC(86018) 且 extradata_size==0，就记“remux 流 i 缺 extradata，主动失败走系统转码”，set_err 写明原因并 goto done 返回错误，不调 write_header；MediaConverter 已有退回系统转码的兜底，应用不会闪退。
- 保留 r158 的只复制音视频流、stream_map、跳过日志与汇总行；保留 r157 的 oformat 判空。新增变量一律函数顶部声明。

编译：一次通过，BUILD SUCCESSFUL（32s）。

待真机验证：点转码是否还闪退；h264/aac 的 extradata_size 与 time_base 是多少；是否出现“缺 extradata，主动失败走系统转码”或“写输出头成功”；转码是否完成且文件大小是否与原 .ts 接近。r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r158（我改，2026-11-23）版本号 117 + 修复 FFmpeg 重封装在写输出头时闪退：只复制音视频流

背景：r157 的 native 追踪已定位崩溃点——用户日志（2026-11-23 12:47:41）显示 7 条 FFmpeg 追踪：remux 开始 → 打开输入成功 → 流信息 nb_streams=3 → 创建输出成功 → 复制流 1/3 完成 → 复制流 2/3 完成 → 复制流 3/3 完成，然后 APP_CRASH（time=1795409259130，约 12:47:39）。崩溃点在“复制流 3/3 完成”之后、“写输出头成功”之前，也就是 avformat_write_header(out_ctx, nullptr) 里面。输入是 Yumi Maeda 的 .ts（HLS 下载，3 条流）。最可能的原因：3 条流里除视频+音频外还有一条元数据/数据流（HLS 的 .ts 常见 timed ID3 元数据流），MP4 封装器处理不了这种流，在写输出头时崩了。

改动（只在 entry/src/main/cpp/ffmpeg_bridge.cpp 的 ffmpeg_remux，FFMPEG_REMUX_ENABLED 保持 true，追踪保留）：
- 只复制音视频流：复制循环里只处理 codecpar->codec_type 为 AVMEDIA_TYPE_VIDEO 或 AVMEDIA_TYPE_AUDIO 的流；其他类型（DATA / SUBTITLE / ATTACHMENT / 未知）直接跳过，不建输出流、不复制参数，跳过时记追踪“remux 跳过流 i（类型=X 编码=Y）”。
- 每条流先记类型再复制：复制前记一条追踪，含流序号、codec_type 数值与名字、codec_id 数值与编码器名（avcodec_get_name），例如“remux 流 0 类型=0(video) 编码=27(h264)”；复制成功后记“remux 复制流 i 完成（输出流 j）”；循环结束记汇总“remux 共复制 M 条流，跳过 S 条”。
- 读包循环必须用 stream_map 重映射：跳过流后输出流序号与输入流序号不再一一对应，包按输入序号查表得输出序号，跳过的流的包直接丢弃；序号越界的包也丢弃（防损坏文件越界访问）。stream_map/copied/skipped 一律函数顶部声明（goto 不能跳过带初始化的声明），done 清理里 delete[] stream_map。
- 写输出头失败仍走现有 goto done 错误路径（不新增崩溃点）。

编译：一次通过，BUILD SUCCESSFUL（32s）。

待真机验证：点转码是否还闪退；若闪退，追踪最后一条是什么；3 条流的类型分别是什么（确认第三条是不是元数据流）；是否出现“跳过流”与“写输出头成功”。r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r157（我改，2026-11-23）版本号 116 + native 里程碑追踪，定位 FFmpeg 重封装闪退并重新启用

背景：r156 诊断已确认——用户日志（2026-11-23 12:37:25–12:38:54）显示：4 条历史崩溃全是 r155 时期的（12:29:17 / 28 / 55 / 58），r156 装上后无新崩溃；「FFmpeg: 模块已加载」出现（.so 加载没问题）；「FFmpeg 重封装已临时禁用（r156 诊断），走系统转码」出现；系统转码成功完成（Yumi Maeda 的 .ts → .mp4，12:38:54「转码完成」）。结论：闪退在 FFmpeg 重封装执行里（native 的 ffmpeg_remux 调用），不在 .so 加载。FFmpeg 配置已核对过没问题（mpegts demuxer、mp4 muxer、file protocol、h264/aac parser+decoder 全开）。

改动：
- native 里程碑追踪（照搬 MountTrace 的做法）：ffmpeg_bridge.cpp 新增 trace_line/trace_maybe_truncate（C 的 fopen/fprintf/fclose，每写一行就 fclose，崩溃也不丢；文件超 100KB 时截断），路径由 ArkTS 经 NAPI 的 setTracePath 传进来，写进应用 filesDir 下的 ffmpeg-trace.txt。ffmpeg_remux 里程碑：开始（记 input/output）、打开输入后、流信息后（记 nb_streams）、创建输出后、每个流复制后、写输出头后、读包循环每 200 包、读完（记总包数）、写输出尾后、正常结束；出错 goto done 时记带 ret 的错误行；清理完成记一条。ffmpeg_merge 加开始/结束两行。ArkTS 侧 EntryAbility.onCreate 里 MediaConverter.setTracePath + loadTraceIntoMemory，把上次留下的追踪倒进内存日志（日志页可见“上次 FFmpeg 追踪: …”），然后清空文件。
- 防御性修复：ffmpeg_remux 与 ffmpeg_merge 的 done 清理里，访问 out_ctx->oformat 之前先判空（out_ctx && out_ctx->oformat），其余逻辑不动。
- 重新启用 FFmpeg 重封装：MediaConverter.ets 里 FFMPEG_REMUX_ENABLED 改回 true；getFfmpeg 的里程碑与“临时禁用”那条日志保留（分支不进时才记，启用后不会出现）。

编译：第一次 native 编译失败——ffmpeg_remux 里中途声明的 `int pkt_count = 0;` 被前面的 goto done 跳过初始化（C++ 禁止 goto 跳过带初始化的声明），把声明挪到函数顶部、循环前只赋值；修后 BUILD SUCCESSFUL（28s）。

待真机验证：点转码是否还闪退；若闪退，日志里“上次 FFmpeg 追踪”回读到了哪一步（最后一条就是崩溃点）。r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r156（我改，2026-11-23）版本号 115 + 诊断版：临时禁用 FFmpeg 重封装，定位“点转码闪退”

背景：r155 刚接入 FFmpeg（NAPI 桥接 libentry.so，重封装走流复制），用户装上后点转码连续闪退 4 次（2026-11-23 12:29:17 / 12:29:28 / 12:29:55 / 12:29:57），每次都是 APP_CRASH，应用能正常重启。r154 的系统转码没报过这个闪退，所以嫌疑在 r155 新增的 FFmpeg 路径（.so 加载或重封装调用），但没有堆栈，只能用诊断定位。

改动（只在 MediaConverter.ets，FFmpeg C++ 代码和其他逻辑不动）：
- 新增开关 `private static readonly FFMPEG_REMUX_ENABLED = false;`（注释写明 r156 诊断：临时禁用，确认闪退是否来自 FFmpeg 重封装）。
- convertToMp4 的重封装分支改成 `if (bridge && MediaConverter.FFMPEG_REMUX_ENABLED)`，分支不进时记一条 logWarn「FFmpeg 重封装已临时禁用（r156 诊断），走系统转码」。
- getFfmpeg 加诊断里程碑：动态 import 之前记「FFmpeg: 开始加载模块」，import 成功后记「FFmpeg: 模块已加载」。
- getFfmpeg 仍然照常调（动态 import 照常执行并记里程碑），只是重封装不跑；remuxWithProgress 与 mergeVideoAudio 原样保留（合并还没接 UI，不用动）。

诊断逻辑：若 r156 不再闪退且日志有「FFmpeg: 模块已加载」，说明 .so 加载没问题、闪退在重封装执行里；若 r156 仍闪退，说明闪退在 .so 加载阶段。

## 3.1.80-r155（我改，2026-11-23）版本号 114 + 接入 FFmpeg：TS→MP4 走流复制重封装（快且无损），音视频合并可用

背景：对照报告指出原 1DM 的转码/合并靠 FFmpeg 全套原生库；本机之前只有系统 AVTranscoder
（重编码，TS→MP4 慢且有损、不能合并）。这版把 FFmpeg 7.1.1 静态链进应用（LGPL 裁剪版，
只留重封装/合并需要的解封装/封装/解码，关掉 programs/doc/avdevice/network 等；--disable-gpl，
不勾 libx264 等 GPL 组件），NAPI 桥接暴露给 ArkTS；HAP 沙箱禁子进程，ffmpeg 以库的形式
在进程内调，文件走应用沙箱路径（不需要自定义 AVIO）。
- 工具链：本机 DevEco CLT 自带的 Native 工具链（SDK 26.0.0.105，clang 15.0.4，
  target aarch64-unknown-linux-ohos，API 26，与工程目标一致；hvigor 编 NAPI 桥接也是这套，
  ABI 一致）。另从 OpenHarmony 官方 dcp 下载了 7.1.0.26 NDK（ohos-sdk-public + LLVM-19，
  约 4 GB，存 ~/workspace/ffmpeg-ndk/）作备用，实际编译用的是 CLT 自带工具链。
- FFmpeg 编译（~/workspace/ffmpeg-ndk/ffmpeg-ohos/，静态库 .a，带 PIC）：configure 三次才过——
  (1) `--as=llvm-as` 挂住（llvm-as 是 LLVM IR→bitcode 的汇编器，configure 的汇编器类型探测
  里等输入不动；改成 clang 驱动自身作汇编器）；(2) musl 的数学函数在 libm 里，
  configure 的 math 检测没加 `-lm` 导致 HAVE_ERF/HAVE_HYPOT 等全判成 0，
  libavutil/libm.h 的 static inline 回退与 musl math.h 的声明冲突（erf/hypot 重定义）；
  加 `--extra-libs="-lm"`；(3) 直接用 ld.lld 作链接器时它收不到 sysroot 的 -L 路径，
  `-lm` 报 "unable to find library"，改用 clang 驱动作链接器。最终产物 36 MB：
  libavcodec 20M、libavformat 9.0M、libavutil 3.0M、libswscale 2.5M、libavfilter 1.4M、
  libswresample 394K（均为 elf64-littleaarch64）。
- NAPI 桥接（新增 entry/src/main/cpp/）：`ffmpeg_bridge.h/.cpp`（纯 C++，
  `ffmpeg_remux(input, output)` 与 `ffmpeg_merge(video, audio, output)`，全部流复制，
  不解码不编码）+ `napi_init.cpp`（napi_create_async_work，后台线程跑 FFmpeg，
  暴露 `remux`/`merge` 两个 Promise 函数；模块名 entry，对应 libentry.so）+
  `CMakeLists.txt`（静态链 FFmpeg 六个 .a + libace_napi.z.so + libhilog_ndk.z.so + z + m）+
  `types/libentry/Index.d.ts` + `oh-package.json5`；`entry/build-profile.json5` 加
  `buildOption.externalNativeOptions`（path ./src/main/cpp/CMakeLists.txt，abiFilters arm64-v8a）。
  FFmpeg 头文件 + 静态库拷进 `entry/src/main/cpp/ffmpeg/`（include + lib，38 MB）。
- 接线（`MediaConverter.ets`）：`convertToMp4` 先试 FFmpeg 流复制重封装（带输出文件大小轮询进度，
  与原来一致），成功直接用；失败删掉半截输出、记一条警告，再退回系统 AVTranscoder（重编码，
  行为与原来一致：成功删原文件、失败保留原文件 + 记 transcodeError）。`extractAudio` 不变，
  仍走系统转码。新增 `mergeVideoAudio(video, audio, dst)`（FFmpeg 流复制：视频轨 + 音频轨
  按 DTS 交错写进一个文件；无系统兜底——系统转码做不了合并）。
  `services/FfmpegBridge.ets` 单独一个模块做隔离：它静态 import 'libentry.so'，
  MediaConverter 用动态 import 懒加载它；.so 缺失/加载失败时 import 抛错被捕获，
  直接走系统转码，应用不会因此起不来。调用方（DownloadEngine 自动转码、
  DownloadList 手动转 MP4/提取音频）签名没变，不用改。
版本号按约定 +1：r155 = 114（三处：AppScope/app.json5、build-profile.json5、About.ets）。
待真机验证：① .ts 下完自动转 MP4 是否明显变快、画质无损（文件应与原 .ts 接近，不再是重编码的
2 Mbps）；② 合并是否可用（注：`mergeVideoAudio` 已实现，但还没接 UI 入口——需要选两个文件，
  入口形式待定，本版先不加）；③ FFmpeg 失败时是否正确退回系统转码（行为与原来一致）；
④ .so 在重签名安装后能正常加载（hap 内 libentry.so 的加载是本版最大的未验证点）。
⑤ r154 的两条卡住 HLS 任务、r153 的视口修复仍待验证。

## 3.1.80-r154（我改，2026-11-23）版本号 113 + HLS 按原版 1DM 的做法：分片 403 时重拉清单拿新地址

用户日志（onedm-log-20261123-100334，09:53–10:03）：两条 HLS 任务一直下载失败——
`1080p.h264.mp4.ts` 卡在 416/450 分片、`OnlyFans极品尤物 桥本香菜……_89f5.ts` 卡在 88/138 分片，
分片反复 HTTP 403；第三条 `_TPL_.h264.mp4.ts`（直接下的单个文件）正常下完并转码。
根因：分片地址是签过名、有时效的（清单地址里就有 `key=…&end=1795410000`），任务建得早，
旧清单里的分片地址已过期；下载器却一直用嗅探时那份旧清单正文（`playlistText`）不重拉，
重试拿的还是同一批旧地址，所以永远 403；WebView 兜底又因为浏览器页关着跑不起来。
之前 HlsDownloader 开头的注释写着“关键（1DM 的做法）：用嗅探到的清单正文、不用重新拉”——
写错了，那是绕路，不是 1DM 的做法。原 1DM 把会话（Cookie/Referer/UA）和清单地址
（`initial_url`）都存进任务，下载引擎拿着这套会话重新拉清单，拿新签名的分片地址接着下。
这版照做（`HlsDownloader.ets`）：
- 新增 `fetchPlaylistText`（原生先拉、带任务存的会话，403 再走 WebView），`parsePlaylist` 改用它；
- 新增 `refreshPlaylist`：用存的会话重拉 `task.url` 拿新清单，成功返回新清单 + 正文，失败返回 null；
- 续传时（`hlsDoneSegments > 0` 且用的是旧清单正文）先重拉一次：分片数一致就是同一份内容、
  只是重新签名，直接换新地址续下，并把新正文和新指纹写回任务落库；重拉失败用旧清单继续；
- 下载中某批分片 403 时也重拉一次（每轮最多 2 次），分片数一致就换新地址重试同一批，
  否则按原错误失败（DownloadEngine 的自动重试会再跑，续传时还会再重拉）。
版本号按约定 +1：r154 = 113（三处：AppScope/app.json5、build-profile.json5、About.ets）。
待真机验证：那两条卡住的任务恢复后能接着下完（416/450、88/138 继续走，不是从头）；
r153 的视口修复（iw 应变 366）仍待同一份日志确认。

## 3.1.80-r153（我改，2026-11-23）版本号 112 + 防左右滑第八轮：应用级默认 UA 设成移动版

用户 r152 日志（09:37:44–09:37:54）：诊断仍是 iw=1024、scrW=366、meta 正确、wideVp=true——
总览模式关掉 + metaViewport(true) 还是没起效，视口照样 1024。
再往下挖一层：华为官方文档（metaViewport）说视口 meta 是否解析，取决于 UA 里有没有 Mobile 字段。
App 的移动版 UA 是在 Web 挂载后才 setCustomUserAgent 的，视口判定那一刻走的还是 ArkWeb 默认 UA
（不含 Mobile），meta 从一开始就被禁用；之后再怎么改 meta、改总览模式，视口都已经定在 1024 了。
这版：启动时（EntryAbility.onWindowStageCreate，设置读完之后、任何 Web 创建之前）调一次
`WebviewController.setAppCustomUserAgent(移动版 UA)`（静态方法，API 20 起）——应用级默认 UA，
之后所有 Web 创建时默认 UA 就是移动版，视口 meta 从一开始就生效；
具体页面的 setCustomUserAgent 优先级更高，照常按站点/桌面模式覆盖。
r150 的 wideVp 检测与诊断保留（兜底 + 验证：修好后 iw 应变成 366）。
版本号按约定 +1：r153 = 112（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r152（我改，2026-11-23）版本号 111 + 防左右滑第七轮：照原版 1DM 的做法，总览模式关掉

用户 r151 日志（09:28:28–09:28:38）+ 原版 1DM 18.2 APK（SHA 与已分析的 krms 版完全相同，
不用重新反编译）：诊断仍是 iw=1024、scrW=366、meta 正确、wideVp=true——r151 的 metaViewport(true) 没起效，
视口还是 1024。
原版 1DM 的做法（jadx 源码，acr/browser/lightning/view/LightningView.java）：
- 初始化默认：`setUseWideViewPort(读设置,默认 false)` + `setLoadWithOverviewMode(读设置,默认 false)`，
  即默认不用宽视口、不用总览模式，viewport meta 生效、按设备宽度布局。
- 只有切桌面 UA（toggleDesktopUA）时，才临时把两个都开成 true；切回移动版再按设置恢复。
之前这里是 `.overviewModeAccess(true)`，相当于一直开着“宽视口 + 缩放适配”，
meta 里的 width=device-width 被顶掉，布局视口卡在 1024；r151 只加 metaViewport(true) 不够。
这版：`.overviewModeAccess(true)` → `.overviewModeAccess(false)`（对齐原版默认），
`.metaViewport(true)` 保留。r150 的 wideVp 检测与诊断保留（兜底 + 验证：修好后 iw 应变成 366）。
版本号按约定 +1：r152 = 111（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r151（我改，2026-11-23）版本号 110 + 防左右滑第六轮：根因找到，Web 链加 .metaViewport(true)

用户 r150 日志（09:12:09–09:12:26）：诊断终于报了——
`{"iw":1024,"sw":1024,"bw":1024,"scrW":366,"meta":"width=device-width, initial-scale=1","wideVp":true,"top":[]}`，
7 次数值完全一样。结论：meta 本来就是对的，页面也没有任何超宽元素，是 WebView 根本没解析 meta，
布局视口一直是 1024 默认值；所以 r150 改 meta 内容没用（内容本来就是对的，改了也白改）。
根因在华为官方文档里（SDK web.d.ts，metaViewport）：UA 不含 Mobile 字段时，meta 里的 viewport
默认不解析、走默认布局；显式设 metaViewport(true) 可覆盖。App 的 UA 虽然是移动版（含 Mobile），
但页面加载、视口判定那一刻走的是 WebView 默认 UA（不含 Mobile），之后 setCustomUserAgent 再改 UA 也晚了。
这版只改一处：Web 链加 `.metaViewport(true)`（API 12 起可用，目标 API 26），强制解析 viewport meta。
r150 的 wideVp 检测与诊断保留（兜底 + 验证：修好后 iw 应变成 366、wideVp 变 false）。
版本号按约定 +1：r151 = 110（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r150（我改，2026-11-23）版本号 109 + 防左右滑第五轮：布局视口本身太宽，强制重写 viewport meta

用户视频 + 日志（09:02:17–09:03:22）：分类页 https://tw.xhamster.com/categories/footjob 按桌面布局
（左侧边栏 + 内容区）约 2 倍宽渲染、能左右拖；UA 是移动版 Pixel 8（不是 UA 问题）。
关键线索：日志里“页面宽度诊断”一次没报——不是诊断坏了，是布局视口本身就宽（innerWidth 远大于屏幕宽，
页面按 980px 桌面布局渲染，文档并不溢出），所以 tooWide 是假、诊断不报、监听器也不触发，之前所有夹宽都看不见它。
这版改动（都在注入的 fixPageWidth 里）：
- 拿 window.innerWidth 跟 window.screen.width 比，视口比屏幕宽 10% 以上就判定 wideVp，不管 meta 写没写对，
  都把 viewport meta 重写成 width=device-width, initial-scale=1；只在内容真的变了才 set，避免反复触发监听器。
- tooWide 的禁横滚分支也认 wideVp；诊断在 tooWide 或 wideVp 时都报，并带上屏幕宽 scrW 和 meta 内容，
  下次日志能直接看到视口到底多宽、meta 写的是什么。
- MutationObserver 的触发条件也加上 wideVp（原来只认文档溢出，宽视口时永远不触发）。
版本号按约定 +1：r150 = 109（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r149（我改，2026-11-23）版本号 108 + 防左右滑第四轮：touch-action:pan-y + fixed 也夹宽

用户 r148 日志（08:56:25–08:56:42）+ 反馈：浏览器能进了（挂载全走完：aboutToAppear → onPageShow
全套分段里程碑 → webReady → onControllerAttached → onPageEnd，视频页正常加载并嗅探到 HLS，
全程无新崩溃——挂载时暂缓 setHttpDns 这招见效了），但页面又能左右滑。
关键线索：日志里“页面宽度诊断”一次没报，说明滑的不是文档本身（scrollWidth 没超 5%），
是固定/内层元素或手势把页面带偏了；之前 clampOverflow 又完全跳过 fixed，定宽的固定横幅/悬浮条是漏网之鱼。
这版两处改动：
- 注入里 html/body 再加 `touch-action:pan-y`（只允许纵向手势），从手势层面禁掉文档横滑；
  站内横向轮播自己就是滚动容器，不受影响。
- clampOverflow：fixed 也夹宽（只夹 max-width:100vw，不动 overflow），不再完全跳过。
版本号按约定 +1：r149 = 108（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r148（我改，2026-11-23）版本号 107 + 闪退在 onPageShow 体内：分段里程碑 + 挂载时暂缓调 setHttpDns

用户 r147 日志（08:51:25 启动时回读）：里程碑停在“onPageShow”（5 条），没有“onPageShow 完成”，
新增崩溃就是 r147 这次（08:51:24 点浏览器，事件 08:51:26 才送达）。所以闪退在 onPageShow 体内
（同步部分，不在异步的量避让区回调里——那回调跑到时“onPageShow 完成”早写进去了）。
onPageShow 体内按顺序是：刷快捷条 → 应用 DoH（setHttpDns）→ 量避让区（异步发起）→ 同步深浅与状态栏 → 应用 UA。
其中 applyUserAgent 有 controllerReady 守卫（挂载时直接返回，不碰 controller），applySecureDns 没有——
它调的是 WebviewController.setHttpDns（作用到整个 ArkWeb 内核的静态调用），而挂载时正好是
“旧 WebView 刚销毁、新 WebView 还没创建”的空窗期，调它可能撞上内核状态不稳。
这版两处改动：
- onPageShow 里挂载时（controllerReady 为假）先不调 applySecureDns，onControllerAttached 里也会调一次，
  挂载后由它来应用，不会漏；从设置页回来时 controller 已挂上，照常应用。
- onPageShow 体内加分段里程碑（快捷条已刷 / DoH 已应用 / 状态栏已同步），如果还闪，一眼看出卡在哪一步。
版本号按约定 +1：r148 = 107（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r147（我改，2026-11-23）版本号 106 + 闪退位置再缩一格：补 onPageShow 完成里程碑

用户 r146 日志（08:46:49 启动时回读）：里程碑到了“onPageShow”（5 条），仍没到“webReady=true”，
新增崩溃就是 r146 这次（08:46:48 点浏览器）。所以闪退在 onPageShow 开始之后、800ms 定时器触发之前——
build/渲染已过，定时器还没跑到。800ms 没修好，说明不是“定时器撞上首帧”（定时器根本还没触发），
闪退在 onPageShow 体内（刷新快捷条 / 应用 DoH / 量避让区写 AppStorage / 同步深浅与 UA）或它触发的重渲染里。
这版在 onPageShow 末尾补“onPageShow 完成”：下次若停在“onPageShow”就是卡在它体内，
到了“onPageShow 完成”就是卡在它之后的重渲染/定时器窗口。
版本号按约定 +1：r147 = 106（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r146（我改，2026-11-23）版本号 105 + 闪退又回来了，里程碑已定位到 aboutToAppear 之后、webReady 之前

用户 r145 日志（08:43:05 启动时回读）：新增一条崩溃 08:43:00，里程碑停在“aboutToAppear 完成”
（4 条：开始 / 设置已读 / 标签已算 xhamster 视频页 / aboutToAppear 完成），没有“webReady=true”。
所以闪退在 aboutToAppear 完成之后、300ms 定时器触发之前——Web 还没开始挂载，首绘注入还没跑到，
r145 的宽修复与闪退无关；闪退是时有时无的挂载时序问题（r143/r144 正常、r145 又闪）。
这版补两个里程碑缩小范围 + 一个防御性改动：
- build() 开头记“build 开始”（只记第一次，build 会在每次 @State 变化时重跑）；
  （注：这条没法加——ArkTS 规定 @Entry 的 build() 只能有一个根容器节点，build 里放 if 语句编译失败
  10905210，r146 构建时已撤掉；只用 onPageShow 区分：没到 onPageShow 就是卡在 build/渲染，到了就是卡在定时器窗口）；
- onPageShow() 开头记“onPageShow”；
- webReady 延后 300ms → 800ms（假设，待验证）：这台设备算力层级 0，首帧渲染慢，
  300ms 的定时器可能撞上还没画完的首帧、触发重入渲染。先放宽到 800ms，让首帧画完再挂 Web，
  打开浏览器只慢 0.5 秒，感觉不到。
如果 r146 还闪，里程碑会精确指出是卡在 build、onPageShow 还是定时器。
版本号按约定 +1：r146 = 105（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r145（我改，2026-11-23）版本号 104 + 防左右滑第三轮：首绘注入 + absolute 夹宽 + 宽度诊断重上

用户反馈：r143 那页是正常大小，r144 又变回之前那样（能左右滑）。r143/r144 的宽修复代码是一样的
（都是 r137 那套），所以这次不是代码回退，是 r137 的守卫本身不够：它只在 onPageEnd（load 事件）才进，
页面 3 秒左右就已经按 2 倍宽渲染出来了，守卫进场太晚；而且 clampOverflow 把 absolute 和 fixed 一起跳过，
绝对定位的宽块成了漏网之鱼。这次重上 r138 那套（闪退已排除是它的问题：r139 撤掉首绘注入照样闪、
r140 整版回退照样闪、r143/r144 正常）：
- Web 链加 `.onFirstContentfulPaint(() => this.injectTopInset())`：首绘就注入，宽修复在内容画出来之前就位；
- clampOverflow：absolute 也夹宽（只夹 max-width:100vw，不动 overflow，浮层定位不破坏），只有 fixed 跳过；
- 宽度诊断重上：JsBridge 加 onWidthReport（进 methodList），页面超宽时把最宽的 5 个元素（宽/标签/class/id/定位）
  报回原生日志“页面宽度诊断: …”，2 秒内只报一次，后加载的更宽元素也能补报——如果还宽，看日志就知道是谁。
版本号按约定 +1：r145 = 104（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r144（我改，2026-11-23）版本号 103 + 恢复正常模式：r143 日志证明浏览器已能正常挂载浏览

用户发来的 r143 运行日志（onedm-log-20261123-082704，08:25:57–08:27:01）证明浏览器好了：
挂载 7 个里程碑全走完（aboutToAppear → webReady → onControllerAttached → onPageEnd），
Google 搜“百度”正常，xhamster 分类页正常加载（onPageEnd 08:26:26/32/33），最后 08:27:01 正常退到后台，
全程没有新崩溃、没有渲染进程异常退出。之前 6 次闪退（r138–r142）都没走到这一步。
为什么 r143 好了、r142 闪，说不准（两者挂载路径一样，只差里程碑写文件那点同步 I/O 改了时序，
很可能是个时序/竞态问题，也可能那次只是运气好），所以这版先把正常模式恢复回来，同时留着诊断：
- 取消强制隐私模式（回 settings.incognitoDefault），恢复历史/Cookie 正常记录；
- 恢复 saved_tabs 读取（恢复开关是开的，之前跳过是怕文件损坏；读回来才知道它到底坏没坏）；
- 取消强制空白页（恢复的标签/主页正常加载）。
MountTrace 里程碑 + onRenderExited +“浏览器启动标签”行都保留：如果 r144 又闪，里程碑会精确指出停在哪一步。
版本号按约定 +1：r144 = 103（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r143（我改，2026-11-23）版本号 102 + 挂载里程碑写文件：闪退前走到了哪一步，这次能看到了

用户确认：r142 点浏览器还是一样闪退。跳过 saved_tabs 读取、强制隐私模式、空白页、整版回退都试过了，
还是闪，说明之前一直在盲猜。换个办法：不再猜，改成让 App 自己记下闪退前走到了哪一步。
问题是内存日志随进程一起丢，崩溃前写了什么都看不到，所以新加 utils/MountTrace.ets：
浏览器页挂载的 7 个关键节点（aboutToAppear 开始 / 设置已读 / 标签已算 / aboutToAppear 完成 /
webReady=true / onControllerAttached / onPageEnd）各写一行进应用目录下的 mount-trace.txt（跨启动保留，
同时也记进内存日志）；EntryAbility.onCreate 在 CrashRecorder 之后把这个文件倒进内存日志再清空。
用法：装上 r143，点浏览器（还会闪），重启后打开“日志”页，会看到“发现 N 条挂载里程碑”+ 逐条列出，
最后一行就是闪退前走到的位置。把那几行发我，下一步就不用猜了。
r142 的安全模式（不读 saved_tabs、强制隐私模式、空白页）与 onRenderExited 诊断都保留。
版本号按约定 +1：r143 = 102（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r142（我改，2026-11-23）版本号 101 + 闪退定位到挂载阶段：跳过 saved_tabs 读取 + 强制隐私模式 Web

用户确认：r141 已装，点浏览器“没看到页面就闪退了”——空白页都没出来，说明闪在浏览器页挂载/读取阶段，
不在页面加载。r141 只拦了加载、没拦读取：aboutToAppear 里恢复标签那支仍会读 saved_tabs 偏好文件，
如果该文件损坏、读它时就闪，r141 照样闪在挂载那一刻；另外磁盘上的 WebView 数据（Cookie/缓存/存储）
损坏也会让 Web 一挂载就闪。r142 两处一起绕开（临时诊断）：
- 恢复标签那支改成不读 saved_tabs，直接开空白页，恢复开关状态记在日志里；标签本身不动。
- 强制隐私模式（临时）：隐私模式用临时数据，不读磁盘上的 Cookie/缓存/存储。附带效果是隐私模式下
  onPageEnd 不记历史、不存标签，正好保住用户原标签不被空白页覆盖。
如果 r142 点浏览器不闪了，就是这两处之一在作怪，后面逐个恢复来定罪（先恢复非隐私模式、再恢复标签读取）；
如果 r142 还闪，就是挂载本身/更底层的问题，再查别的方向。
版本号按约定 +1：r142 = 101（三处：AppScope/app.json5、build-profile.json5、About.ets）。

## 3.1.80-r141（我改，2026-11-23）版本号 99→100 + 闪退诊断：记初始标签、渲染进程退出日志、安全模式先开空白页

用户确认：r140（代码与 r137 一模一样）点浏览器还是闪，另提醒“记得更新版本号”。
两件事一起做：
① 版本号：之前 r137–r140 全是 versionCode 99，手机上分不出来是哪个包——这正是 07:47 那次分不清 r139 还是 r140 的原因。
从这版起每次交付 versionCode +1：r141 = 100。三处一起改（About 页那行是写死的文本，也得改）：AppScope/app.json5、build-profile.json5、About.ets。
② 闪退诊断（r140 证明不是 r138 的改动，问题在状态/环境，最大嫌疑是启动时恢复的那个重标签页）：
- aboutToAppear 记一行“浏览器启动标签: <地址>（共 N 个，恢复开关 开/关）”，先看清闪退时到底在开哪个页面。
- Web 链上加 onRenderExited：渲染进程异常退出时记“渲染进程异常退出，原因: <0=异常终止/1=被杀/2=崩溃/3=内存不足/4=其他>”，区分渲染进程挂了还是 App 进程挂了。
- 安全模式（临时诊断）：这次先不开恢复的页面/主页，改开空白页；跳过的地址记在日志里。标签本身不动——syncCurrentUrl 在 about:blank 时直接返回，saveTabs 仍存原标签，用户可手动从地址栏或标签页打开。
如果空白页不闪了，就是初始加载的那个页面在作怪；如果空白页也闪，就是 Web 挂载本身的问题，日志会给出下一步方向。找到原因后恢复正常加载。

## 3.1.80-r140（我改，2026-11-23）整版回退到 r137：r139 点浏览器仍闪退，首绘假说不成立

用户确认：r139 点浏览器还是一样闪退（07:41:49 启动日志：历史崩溃 3 条——01:20:55、01:20:57、01:27:08，
另有一条本次启动时补记的崩溃事件 time=1795390905251，约 07:41:45）。
r139 只撤了首绘注入仍闪，说明闪退不是首绘注入造成的，r139 的假说不成立。
r138 相对 r137 的其余改动（宽诊断桥 onWidthReport、reportWidth、absolute 夹宽）也都可能是嫌疑，
一次只动一个点来不及（用户已被堵住 6 小时），直接整版回到 r137——最后一个没报过闪退的版本。
做法：BrowserLite.ets 从 r137b 备份原样恢复（已核对：除 CHANGELOG 外，全仓与 r137 一致，
onWidthReport / onFirstContentfulPaint / reportWidth 0 处）。
如果 r140 点浏览器不闪了，就是 r138 那批改动里有东西在作怪，后面一次加回一个再测；
如果 r140 还闪，就不是这批改动的问题（可能是恢复的 xhamster 重标签页本身太重、或设备状态），再查别的。

## 3.1.80-r139（我改，2026-11-23）撤掉首绘注入：r138 点浏览器闪退的诊断性回退

用户确认：r138，点浏览器就闪退（01:20:55 一次 APP_CRASH，01:20:57 重启后初始化正常，但一点浏览器又闪）。
r138 相对 r137 只改了四处，其中唯一在“点开浏览器/页面刚画出来”这个时点跑的新原生路径，
就是新增的 `.onFirstContentfulPaint(() => this.injectTopInset())`——首绘时 controller 可能还没挂载，
代码里自己也写过“controller 未挂载时调用有风险”。其余三处（宽诊断桥、reportWidth、absolute 夹宽）
要么只在超宽页才触发、要么只是注入脚本里的字符串，不会在点开浏览器（首页 about:blank，不超宽）时跑到。
按一次只动一个嫌疑点的办法：先把首绘注入整个撤掉，回到 r137 的注入时机（onPageEnd / onRefreshAccessedHistory），
诊断上报与 absolute 夹宽保留。
如果 r139 点浏览器不闪了，就是首绘注入的问题，后面再用“controllerReady 守门”的安全方式补早注入；
如果 r139 还闪，就不是它，把完整运行日志发来再查。

## 3.1.80-r138（我改，2026-11-23）防左右滑第二轮：首绘就注入 + 宽元素诊断上报 + absolute 也夹宽

用户确认：r137 已装，录像（01:06:14 录，12 秒）里 xhamster footjob 分类页仍能左右滑。
录像逐帧所见：页面是侧栏 + 内容两列并排、总宽约 2 倍视口，整页跟着手左右平移，边缘露出黑色空区；
2 秒时页面还是白屏、3 秒才渲染出内容——r137 的 guard 只在 onPageEnd（load 事件）才注入，
重页面 load 得晚，用户在 load 完成前就能看到内容、能左右滑，guard 还没进场。
另查：这页 viewport meta 是正常的 `width=device-width, initial-scale=1.0`（curl 实测 200），
不是桌面版布局问题；是文档里有元素超宽。

改法（只改 BrowserLite.ets）：
1. 早注入：加 `.onFirstContentfulPaint(() => this.injectTopInset())`——首帧内容一画出来 guard 就进场，
   不用等 load 事件；onPageEnd / onRefreshAccessedHistory 的注入保留（injectTopInset 自带去重，重复调用无害）。
2. 宽元素诊断：JsBridge 新增 `onWidthReport`（methodList 同步加，r77 的教训：只注册了的方法才能调），
   原生侧 `onWidthReport()` 只记一条日志。注入脚本新增 `reportWidth()`：fixPageWidth 首次算出 tooWide 时
   上报一次（每页只报一次）：innerWidth / documentElement 与 body 的 scrollWidth / html 的 overflow-x 实测值 /
   最宽的 5 个元素（标签、class、宽、左偏移、position、overflow-x）。下次复现把运行日志发来，就能看到底是哪个元素。
3. clampOverflow 补洞：原来 fixed/absolute 一律跳过；absolute 元素会撑宽页面（fixed 不会），改成只跳过 fixed，
   absolute 比视口宽时只夹 `max-width:100vw`、不动 overflow-x（免得夹坏下拉菜单）。

## 3.1.80-r137（我改，2026-11-23）防左右滑通用加固 + 修 DoH 关闭时每页报 401

用户反馈：https://tw.xhamster.com/categories/footjob 这页能左右滑动，并附运行日志（00:45:37 导出）。
日志所见：这页陆续加载大量广告与推荐组件（master_cube / master_footer / for-page 推荐），内容是后进来的；
而旧的防左右滑只在页面加载完后几秒内跑几次（fixPageWidth 最晚 6 秒、clampOverflow 最晚 4 秒），
MutationObserver 只监听 body/html 的直接子节点、只跑主题检测、8 秒后还断开——后加载的宽元素没人再夹。
桌面浏览器实测这页无横向溢出（1904 宽居中布局），手机宽度的实测云端浏览器做不出来（无窗口缩放/设备模拟入口，
已让它结束诊断，没让用户接手调窗口——云端 Chrome 的量测也代表不了手机端 ArkWeb），所以按通用规则加固：

1. 监听改为持久 + 全子树：MutationObserver 改为 `{childList:true,subtree:true}`（原来没 subtree，
   深层插入的懒加载内容根本触发不了），取消 8 秒断开，页面活多久、监听就活多久；DOM 一变先跑主题检测，
   再便宜复查一次 `documentElement.scrollWidth > innerWidth×1.02`（超宽才扫全页，平时只读一次 scrollWidth，
   300ms debounce）。
2. 底线：注入时就给 html/body 加 `overflow-x:hidden !important`，不管后面加载什么，文档本身永远不能左右平移；
   站内轮播（overflow-x:auto/scroll）内部滑动不受影响。
3. clampOverflow 不再整个跳过轮播行：轮播行本身比视口宽时只夹 `max-width:100vw`，不动它的 overflow-x，
   保留内部横向滑动，只是不让它把整页撑宽。定宽容器、浮层跳过规则不变。
4. 顺手修日志里另一条警告（00:45:11 `设置安全 DNS 失败: BusinessError 401 … must start with 'http' or 'https'`）：
   DoH 开关关着时 `applySecureDns()` 传了空串 `''` 下发 OFF 模式，API 要求配置必须以 http(s) 开头，
   每次进页都报一次警告（失败后 `secureDnsApplied` 没置位，下次还报）。改成 OFF 也传合法的 DOH_SERVER 占位
   （OFF 模式不用这个 URL），去重 key 改用开关状态，避免 ON→OFF 时因 cfg 相同被跳过。

## 3.1.80-r136（我改，2026-11-23）设置页日志按钮改名并排 + 日志页顶部按钮不再溢出

用户发两张截图反馈（真机 12:44）：
1. 设置页「其他」区：「运行日志（排查问题用）」改名「日志」，与「清理临时文件」并到同一排
   （之前是上下两排独占）。改法：两处 Row 合并成一个 Row，按钮保持内容宽，与下面
   「关于 / 版本 + 按站点设置」那排写法一致。
2. 运行日志页顶部一排三个按钮（导出为文件 / 打开导出文件 / 自动刷新：开）内容宽加起来
   超出屏幕，「自动刷新：开」被顶到右边框外面。改法：三个按钮各加 `layoutWeight(1)`，
   三等分该行宽度——最长文案 6 字（14 号字约 84 + 左右内边距 36 = 120），每份约 136，
   能放下；「复制全部 / 清空」那排本身不溢出，不动。

## 3.1.80-r135（我改，2026-11-23）设置页剩下分区标题全部居中

评审方 r132 只改了 3 个分区标题居中（浏览器/下载/其他），按用户 00:40 的要求把剩下的
也改成同款写法：`.width('100%').textAlign(TextAlign.Center)`，去掉左侧 16 的内边距，
上内边距保持 20 不变。共 12 处：广告拦截、外观、搜索引擎与主页、网页内容、
标签页与地址栏、退出时清除、重试与清理、通知、通知退订、嗅探、智能下载、
拦截规则源与 Hosts。改完设置页 15 个分区标题全部居中，与「设置」标题同一条中轴。
纠正：我之前报的“14 个标题、剩 11 处”数错了，实际是 15 个、剩 12 处（已在 build log
与 MEMORY 里更正）；r132 的 3 处不动（浏览器上内边距 18 是评审方 r132 定好的，不动）。

## 3.1.80-r134（评审包 r132 原样采纳 + 我改百度图标，2026-11-23）

评审方 r132 包原样编译通过（34 秒，见 build log），采纳后按用户 00:38 的要求
（“百度透明图标也加上”）把百度图标换成透明底版：取百度官网 logo 图
（`baidu.com/img/bd_logo1.png`）里的蓝爪印，最大白色连通域去掉背景底板 + 边缘去白边，
白色的 "du" 原样保留；`engine_baidu.png` 按 r121/r122 的做法 LANCZOS 缩到 256×256
（26,418 B）替换进 `resources/base/media/`，文件名不变，不用改代码。与 r128/r131/r133 版
逐像素一致（平均绝对差 0.0），四角 alpha 0。

## 3.1.80-r133（我改，2026-11-23）百度图标换成透明底版（重做）

评审方分支不含百度透明图标（包内仍是带白底板版），按用户 00:30 的同意在 r132 基础上
重做一次：取百度官网 logo 图（`baidu.com/img/bd_logo1.png`）里的蓝爪印，最大白色连通域
去掉背景底板 + 边缘去白边，白色的 "du" 原样保留；`engine_baidu.png` 按 r121/r122 的做法
LANCZOS 缩到 256×256（26,418 B）替换进 `resources/base/media/`，文件名不变，不用改代码。
与 r128/r131 版逐像素一致（平均绝对差 0.0），四角 alpha 0。

## 3.1.80-r132（2026-11-22）标题对齐纠正

r131 把「设置」撑满整行改成了左对齐，方向搞反了——原本它是居中的。这一版：

- 「设置」标题**恢复居中**（撤掉 `Blank()` 与 `width('100%')`）；
- 分区标题「浏览器 / 下载 / 其他」改为 `.width('100%').textAlign(TextAlign.Center)`，
  并去掉左侧 16 的内边距 —— 之前它们虽然居中，但 `padding({left:16})` 把文字整体右推 16，
  所以看着偏右、和「设置」对不上；
- 现在标题与三个分区标题在同一条中轴上。

## 3.1.80-r131（2026-11-22）对齐与间距

1. **标签页弹窗 × 按钮被裁**：两行标题/地址在 `layoutWeight(1)` 的 Column 里又写了 `width('100%')`，
   内容溢出把右侧 40 宽的 × 挤到弹窗边缘外，看着像被啃掉一块。去掉那两个 `width('100%')`，
   × 改为固定 32×32、圆角 16、字号 16、`margin({left:4})`。
2. **设置页「设置」与分区标题「浏览器」不对齐**：标题所在 Row 没有宽度，在居中的 Column 里被挤成内容宽
   → 标题居中、下面分区标题左对齐。改法：标题 Row 加 `Blank()` + `width('100%')`，与分区标题同为左 16 基线。
3. **浏览器 UA 输入框与「恢复默认 UA」黏在一起**：输入框补 `margin({top:6})`，按钮补
   `margin({top:8, bottom:4})`。
4. **运行日志页标题行**：补 `width('100%')`（同一类问题：行没有宽度就会缩成内容宽居中）。

## 3.1.80-r130（2026-11-22）修 r129 的两处语法错 + 版本号

1. **BrowserLite.ets 2455/2460 语法错**：r129 批量补 padding 时插到了 `Button()` 和它的
   `{ SymbolGlyph(...) }` 内容块之间，ArkTS 里内容块必须紧跟 `Button()`，导致 `}.width(36)` 悬空。
   已把这两处的 padding 整个去掉（它们是 36×32 的固定尺寸图标按钮，本来就不需要内边距）。
   已全仓复查，只有这两处是“内容块按钮”。
2. **本站设置弹窗 6 个按钮重复 padding**：`.padding({left:18,right:18})` 出现两次（值相同），
   去掉后一次。
3. **关于页版本号**：`versionCode 98` → `99`，与 `AppScope/app.json5` 一致（app.json5 里是 99）。

## 3.1.80-r129（2026-11-22）全应用按钮统一为内容宽（细胶囊）

r128 只改了设置页底部那几个，这一版把**所有页面**的按钮都改了：

- 剥离按钮上的 `layoutWeight(1)` / `width('100%')`：共 37 处（Bookmarks 2、BrowserLite 8、
  DownloadList 13、Logs 5、Shortcuts 1、SiteSettingsList 2、UrlAppMapping 6）；
- 没有内边距的按钮补上 `.padding({ left: 18, right: 18 })`：共 143 处，16 个页面全覆盖；
- 结果：所有按钮都是「文字 + 左右 18」的内容宽胶囊，高 40、圆角 20（局部仍是 13/15 号字），
  不再有任何整行长条。弹窗里纵向排列的操作按钮也一并变成内容宽（行内居中）。

## 3.1.80-r128（2026-11-22）按钮改回内容宽 + 修“打开就自动开始下载”

1. **按钮不再撑满整行**：r124 把动作按钮的 `layoutWeight(1)` 留着，单按钮独占一行时就被拉满
   （清理临时文件 / 运行日志 / 关于 / 按站点设置都是整行长条）。现在改成**内容宽 + 左右 18 内边距**，
   高仍 40、圆角 20，一排多个按钮时自然并排，不再有长条。
   弹窗里纵向排列的操作按钮（复制链接/分享/重命名/删除、退出并保存/取消）保持整行，那是列表面板，不是动作按钮。
2. **修 bug：用户点过暂停的任务，重开 App 会自动开始下载**
   - 原因：`DownloadList` 启动时把所有 `PAUSED && downloadedSize > 0` 的任务都续传了，
     而“用户手动暂停”和“关应用打断”在库里都是 PAUSED，分不出来；
   - 改法：`DownloadTaskInfo` 增加内存字段 `interruptedByRestart`（不落库），
     `DownloadEngine.init` 只给“上次退出时还是 下载中/排队”的任务打标；
     自动续传条件加上这个标记 → 用户点过暂停的不会被续传。
   - 代价：老版本里已经处于 PAUSED 的任务（包括被打断的）这次不会自动续，手动点「继续」一次即可；
     之后的新任务行为正常。

## 3.1.80-r127（2026-11-22）删掉重复的崩溃日志入口

- `Settings`：删除「查看崩溃日志」按钮（崩溃记录已并入「运行日志」，两个入口看到的结果不一致）；
  同排的「清理临时文件」自动占满整行。
- 删除 `pages/CrashLog.ets`（基于 `@ohos.faultLogger`，普通应用查不到东西）并从 `main_pages.json` 注销。
- 顺手清掉 r124 批量插入留下的重复 `height(40)`（`.borderRadius(20).layoutWeight(1).height(40)` 这类）。

## 3.1.80-r125（2026-11-22）修 r123/r124 的 28 个编译错误

1. `BrowserLite.ets`：`const DOH_SERVER` 被插在 import 之间（ArkTS 要求 import 在所有语句之前）→ 挪到全部 import 之后。
2. `CrashRecorder.ets`：
   - 去掉 `errorManager.registerErrorObserver`（API 26 无此接口，10505001）；崩溃改由 `APP_CRASH` 覆盖；
   - `eventTypes` 改用 `hiAppEvent.EventType.APP_CRASH` / `APP_FREEZE` 枚举值；
   - `group.eventType` 改为 `info.name`（`AppEventGroup` 没有 eventType，事件在 `AppEventInfo` 上）。
3. `BrowserLite.ets`：`setHttpDns` 是 `WebviewController` 的**静态**方法，改 `webview.WebviewController.setHttpDns(...)`；
   同时去掉 `applySecureDns()` 里“controller 未挂载就返回”的判断（静态调用不需要）。

## 3.1.80-r124（2026-11-22）按钮/输入框尺寸全应用统一

统一规格（所有页面一致）：
- 按钮：**高 40、圆角 20、左右内边距 18、字号 14**；同一排里的按钮用 `layoutWeight(1)` 等分宽度，
  单行独占的按钮 `width('100%')`，所以同一屏里的按钮宽度只有「等分」和「整行」两种，不再有 32/34/36/40 混用；
- 输入框（TextInput）：**高 44、圆角 22、左右内边距 16**；
- 加减号按钮（线程数/任务数）单独做成 **44×40 方形胶囊**，不会被拉成很宽的条。

落地范围：`Settings`（31 个按钮 / 15 个输入框）、`DownloadList`（30 个按钮 / 4 个输入框）、
`Logs`（5 个按钮）、`CrashLog`（2 个按钮）、`BrowserLite` 的「本站设置」弹窗（按钮 34→40、圆角 17→20、最小宽 96）。

## 3.1.80-r123（2026-11-22）崩溃日志并入运行日志 + 本站设置排版 + 安全 DNS

1. **崩溃日志集成**（`utils/CrashRecorder.ets` 新增）：
   - `errorManager.ErrorObserver.onUnhandledException` 抓 JS/ArkTS 未捕获异常（本项目闪退的主因）；
   - `hiAppEvent` 监听 `APP_CRASH` / `APP_FREEZE`，进程崩溃/卡死这类 native 问题下次启动时补记；
   - 记录同时写入 `files/crash-log.txt`（最多 60 行，不用权限）与内存日志，
     `EntryAbility.onCreate` 启动时把历史崩溃倒进缓冲 → 「运行日志」页直接能看到，
     清空时连文件一起清；导出 txt 也包含崩溃记录。
2. **本站设置弹窗排版**：原来 6 个 Row 没有 `width('100%')`，Column 默认居中收缩，
   标签和「跟随全局」按钮挤在一起、右侧还被裁掉。改成每行 100% 宽 + SpaceBetween，
   按钮 `minWidth 92` 固定宽度（在 开/关/跟随全局 之间切换不再跳），行高 46、弹窗 88% 宽。
3. **主文档加载失败日志**：原来打印 `this.currentUrl`，导航在 onPageBegin 前就失败时记的是上一页
   （18sht 的 -102 被记成了 duckduckgo.com）。改用 `request.getRequestUrl()`，并按错误码给方向：
   -102 连接被拒绝 / -105 解析失败 / -6、-7 超时。
4. **安全 DNS（DoH）开关**（设置 → 浏览器，默认关）：`WebviewController.setHttpDns`
   （`SecureDnsMode.AUTO` / `OFF`，服务器 `https://dns.alidns.com/dns-query`）。
   域名被本地网络/运营商/系统风险库拦掉时，DNS 会解析到错误地址，表现正是 `ERR_CONNECTION_REFUSED`；
   打开后解析走 HTTPS，部分站点可直接恢复。改完返回浏览器即生效（onPageShow 应用）。

## 3.1.80-r122（2026-11-22）引擎图标改用透明版

用户提供 `engine-icons-transparent-512.zip`（去白盘版），直接替换 r121 的 8 张：
- 8 张均为 512×512 RGBA、带 alpha（全透明像素占 43%–82%），确认为“抠掉白盘、只留 logo”的版本；
- 同样 LANCZOS 缩到 256×256，8 张合计约 198 KB（r121 白盘版约 156 KB，差 42 KB）；
- 浅色/深色底对比验证：8 个在两种底色上都清晰，深色模式不再出现白色圆点。
- 仍保留品牌自带底板的两张：百度（白色圆角方块 + 蓝爪印 + "du"）、Yandex（红色方块），这是品牌图本身，未改动。
- 雅虎仍是单独的紫色“!”（源图如此，无“y”）。

## 3.1.80-r121（2026-11-22）换成官方引擎图标

用户提供了 8 张 512×512 官方图标（`engine-icons-official-512.zip`），逐张核对无误后替换：
- 8 张全部 **512×512 RGBA、含透明通道、27–80 KB**，文件名与 `iconForEngine()` 里的一致，直接覆盖；
- 为了不让 HAP 白胖，统一用 LANCZOS 缩到 **256×256**（界面只显示 22vp，256 已远超 3.5 倍屏所需），
  8 张合计约 156 KB；
- 预览见 `引擎图标-已替换预览.png`。

两点如实记录：
1. **雅虎那张只有紫色“!”**，没有“y”——源图如此（可能裁切，或“y”与白盘同色）。要完整 `y!` 请再给一张。
2. 8 张都自带**白色圆盘底**：浅色模式下没问题；深色模式下按钮背景是半透明黑，会显得有一圈白点。
   如果觉得刺眼，可以把按钮底色改成固定的浅色，或者我给你做一版去白盘的（会改动 logo 边缘，需你确认）。

## 3.1.80-r120（2026-11-22）图标字体修复：r118 那 8 个图标有 7 个是空白圆

做图标清单时才发现：r118 生成 PNG 用的拉丁字体路径（`DejaVuSans-Bold.ttf`）在这台机器上不存在，
`ImageFont` 回落成默认位图字体，于是**除了“百”以外 7 个图标都是纯色圆、没有字符**（r119 也带着这个问题）。

改法：统一用系统里真实存在的 `HarmonyOS_Sans_SC.ttf` 重新画（它同时覆盖拉丁与中文），
8 个图标现在分别是 `G / b / D / 百 / Я / B / S / Y!`，风格、尺寸、留白一致。

## 3.1.80-r119（2026-11-22）没改过搜索引擎时默认就是 Google

默认值本来就是 `Google`（`searchEngineName = 'Google'`、读取时 `get('search_engine_name', 'Google')`），
但存下来的值如果**不在内置列表里**（老版本遗留、或名字被改过），顶栏图标会退成 Google 的样子、
而 `getSearchEngine()` 又回落到 `SEARCH_ENGINES[0]`，两边看着一致但记录是脏的。

改法：`SettingsStore` 读取时校验一次——存的名字必须在 `SEARCH_ENGINES` 里，否则回落 `Google`。
于是：**没改过 = Google；存的值不认识 = Google；只有你主动选过别的才会变。**

## 3.1.80-r118（2026-11-22）引擎图标：过一会才出现 / 切换不刷新 / 发虚

用户反馈三点，根因各不相同：

1. **过一会才出现**：r117 用的是各站 favicon 网络地址，`Image` 要等下载完才有内容。
2. **切换引擎后要退出重进才变**：UI 里调的是方法 `currentEngineIconUrl()`（内部读单例），
   ArkUI 只跟踪 `@State` 变量本身，方法里的读数变了不会触发重建。
3. **发虚**：favicon 多是 16×16，放到 20vp（3.5 倍屏≈70px）必然糊。

改法：**图标本地化**。
- 新增 8 个 160×160 的 PNG 到 `resources/base/media/`：`engine_google/bing/duckduckgo/baidu/
  yandex/brave/startpage/yahoo.png`（品牌色圆底 + 白色字符，4 倍超采样后 LANCZOS 缩小，边缘平滑）。
- 顶栏改成 `@State engineIcon: Resource`，`aboutToAppear` 与弹窗 `onPick` 里都
  `this.engineIcon = this.iconForEngine(name)`，**切换即时生效**、首帧就有、不依赖网络。
- 尺寸从 20 提到 22vp，本地 160px 源图缩放后清晰。
- `SearchEngine.iconUrl` 字段与网络地址一并去掉（模型回归干净）。

## 3.1.80-r117（2026-11-22）顶栏引擎按钮改成显示引擎图标

用户要求：那个按钮别显示文字（`Go`/`百度`），显示搜索引擎的图标。

- `SearchEngine` 新增 `iconUrl`，8 个内置引擎各配自己的 favicon
  （`https://www.google.com/favicon.ico`、`https://www.baidu.com/favicon.ico` …）。
- 顶栏按钮改成 `Image(iconUrl)` 20×20；`onError` 时置 `engineIconOk=false`，
  退回系统放大镜图标（离线/被墙/被规则拦时不会留个空白格子）。
- 切换引擎后重置 `engineIconOk`，用新引擎的图标重新拉。

## 3.1.80-r116（2026-11-22）r115 编译失败修复：`Text.fontColor` 不接受数组

r115 报 `10505001`：`BrowserLite.ets:1761 Argument of type 'string[]' is not assignable to
parameter of type 'ResourceColor'`。原因是顶栏那个搜索引擎按钮写成了
`.fontColor([this.isPageDark ? '#FFFFFF' : '#18181B'])`——**数组形式只适用于 `SymbolGlyph.fontColor`**，
`Text.fontColor` 只吃单个 `ResourceColor`。

改法：去掉方括号。全仓再扫一遍 `.fontColor([` 的用法，剩下的 3 处都在 `SymbolGlyph` 上（合法）：
`icon`、放大镜、`plus`、`gearshape`。

> 说明：由于 r113/r114/r115 都没交付成功，本包实际是 **r113 + r114 + r115 + 本修复** 合并后的首个可交付版本，
> 内容见下面三节。

## 3.1.80-r115（2026-11-22）搜索引擎切换挪到浏览器顶栏

用户要求：设置页那一排引擎按钮删掉，改到浏览器顶部输入框旁边，加个按钮自己切。

- `pages/Settings.ets`：删掉“搜索引擎”标题与 8 个引擎按钮（`Flex` + `ForEach(SEARCH_ENGINES)`），
  “搜索建议 / 主页地址”保留；同时去掉不再使用的 `SEARCH_ENGINES / SearchEngine` 导入。
- `pages/BrowserLite.ets`：
  - 顶栏搜索框右侧、搜索按钮左边新增一个圆形按钮，显示当前引擎的**前两个字符**（Google → Go、百度 → 百度）；
  - 点击弹出 `SearchEngineDialog`（沉浸光感的 `CustomDialog`）：8 个引擎按当前选中高亮，
    点一下立即生效、写入 `SettingsStore.searchEngineName` 并落盘，同时 toast 提示；
  - `aboutToAppear` 里读一次当前引擎，保证进页面时按钮显示正确。

## 3.1.80-r114（2026-11-22）自动转码默认打开，不再弹窗询问

用户要求：不要在“打开”时问要不要转码，**下载完成就直接自动转**。

- `SettingsStore.autoTranscodeMp4` 默认值 `false → true`；老安装一次性迁移（`auto_transcode_v2` 标记），
  之后仍可在「设置 → 下载 → 下载完成后自动转 MP4」里关掉。
- `DownloadList.openFile`：`.ts/.m2ts/.flv/.rmvb/.vob` 不再弹“转成 MP4 / 仍然尝试”的选择，
  直接开始转码并提示 `这是 HLS 的 .ts，正在转成 MP4，转好后点“打开”即可播放`；返回，不再去调系统打开。

## 3.1.80-r113（2026-11-22）日志里成片的“报错”其实是噪音；顺手修 .ts 打不开

实机日志（`onedm-log-20261122-213835.txt`）里两类 W 占了 90%：
- `W 子资源加载失败(-2): ERR_FAILED` —— 被拦掉的广告/埋点、以及站点自己的 404 图片都会触发，
  一页几百条；
- `W 广告拦截: <url>` —— 每拦一条记一行。

都不是故障，但把真正要看的信息（抓取完成 / 页面探测 / 下载失败原因）全顶掉了。改法：
- 子资源失败**只计数**，不再逐条记；
- 广告拦截**每页最多记 10 条**，之后只计数，并打一句 `本页广告拦截日志已记满 10 条`；
- `onPageEnd` 输出一条汇总：`本页统计: 广告拦截 N 条，子资源加载失败 M 个（多为被拦广告/埋点/404，不影响页面）`；
- 换页时计数清零。

另外这份日志还证明 PornHub 的 HLS **下载成功了**（`下载完成: …_720p_1a00.ts`），但点“打开”时
系统弹“暂无可用打开方式”——`.ts` 是 HLS 分片合并的传输流，系统播放器认不出。改法：
- 点“打开”时若已有转好的 `.mp4/.m4a`，**优先打开那个**；
- 没有且是 `.ts/.m2ts/.flv/.rmvb/.vob` 时，先弹选择：**转成 MP4**（重新编码）或 **仍然尝试**；
  最终失败时提示“没有能打开 .ts 的应用，先转 MP4 再打开”。

## 3.1.80-r112（2026-11-22）返回 Google 还是被拦（URL 比不稳）；百度整页白板是规则源误杀

日志（`onedm-log-20261122-212104.txt`）两件事：

1. `21:20:52 拦截跨站导航（无手势、也不在返回栈）: https://www.google.com/search?q=%E7%99%BE%E5%BA%A6`
   —— r111 已经改成 `samePageUrl`（忽略 query），还是没放行。问题不在比较规则，而在**历史栈本身**：
   `syncCurrentUrl` 只在“非回退导航”时把旧地址压栈，回退/重载/SPA 时机一变，栈里就可能没有那条记录。
   改法：**按 host 放行**——本标签访问过的 host 集合（`visitedHosts`，`syncCurrentUrl` 与 `loadUrlApp` 里记录），
   返回/前进到任何“来过的站”都放行；广告跳转去的是没见过的域，仍然拦。
2. 百度整页白板：`广告拦截: https://ms.bdstatic.com/se/wiseindex/...css/js` 一串，随后一堆
   `子资源加载失败 ERR_FAILED`。用户订阅的规则源（4 个）把百度的基础 CSS/JS 也当成广告域拦了。
   改法：加**基础资源 CDN 白名单**（`bdstatic.com`、`bcebos.com`、`gtimg.com`、`alicdn.com`、
   `byteimg.com`、`sinaimg.cn`、`zhimg.com`、`hdslb.com`、`gstatic.com` 等），命中就放行，
   优先级高于规则源与内置表。

## 3.1.80-r111（2026-11-22）返回 Google 仍被拦（地址多了 &sei=）+ 日志被嗅探刷满

日志（`onedm-log-20261122-211534.txt`）：
`21:15:03 / 21:15:06 拦截跨站导航: https://www.google.com/search?q=pornhub&sei=teoCa…`
—— r110 的“返回栈放行”没生效。原因是比较用的 `sameUrl` 是**整串严格比较**：
返回栈里记的是 `…/search?q=pornhub`，而谷歌返回时地址被追加了 `&sei=…`，两者不相等。

改法：新增 `samePageUrl()`——只比 `协议+主机+路径`，忽略查询串与锚点；返回栈放行改用它。
（顺带：拦截日志现在写明原因 `无手势、也不在返回栈`，以后能直接看出为什么拦。）

另外日志被“嗅探到”刷满的问题：pornhub 一个首页就有上百条封面 mp4，每条都记一行。
现在 `onMediaFound` 的日志**按地址去重 + 每页最多 40 条**，记满后打一句
`本页嗅探日志已记满 40 条…`，翻页自动清零。抓取结果不受影响，只是日志干净了。

## 3.1.80-r110（2026-11-22）仍能左右滑；从 pornhub 退回 Google 被当成广告拦掉

日志（`onedm-log-20261122-211026.txt`）两条：

1. 21:10:12 / 21:10:13 两次 `拦截跨站导航: https://www.google.com/search?q=pornhub`
   —— 这是**返回**（浏览器后退到上一页共搜索），既没有用户手势、也没有 5 秒内的点击记录，
   于是被跨站规则当广告拦掉。现在放行“目标地址在本标签返回栈里”的导航（返回/前进到走过的页面）。
2. 页面仍可左右滑。`fixPageWidth()` 只夹了 `html`/`body`，而这类站点的横向滚动其实发生在
   **内部的定宽容器**上，夹根元素没用。新增 `clampOverflow()`：扫一遍 DOM，把“比视口宽”的元素
   逐个 `max-width:100vw` + `overflow-x:hidden`（`position:fixed/absolute` 的浮层与
   `overflow-x:auto/scroll` 的站内轮播跳过，避免夹死轮播），页面加载后 1.5s / 4s 各跑一次，resize 也跑。

## 3.1.80-r109（2026-11-22）手机版回来了，但页面仍然太宽；本站设置按钮挤在一起

日志（`onedm-log-20261122-202228.txt`）确认 r108 生效：
`浏览器 UA: Mozilla/5.0 (Linux; Android 14; Pixel 8) …`、广告请求里 `device_type=mobile` —— 站点已按手机排版。

剩下两处：

1. **页面还是超宽、能左右拖**：`fixPageWidth()` 里早有“禁横向滚动”，但写的是
   `documentElement.style.overflowX='hidden'`——普通赋值压不住站点自己 `html{overflow-x:visible}` 这条规则，
   而且只夹了 `html` 没夹 `body`，懒加载图片 3 秒后才把页面撑宽的那次也没再管。
   现在改成 `style.setProperty(..., 'important')`，`html` 与 `body` 一起夹，并加 `max-width:100vw`；
   重试时点补到 6 秒一次。
2. **本站设置弹窗里按钮边缘挤在一起**：6 行都是 `Row()`（无行距），按钮只有 `height(32)` 没有左右内边距，
   文字直接贴着圆角边。现在 `Row({ space: 12 })`、按钮加 `padding({left:14,right:14})`，
   副标题加 `margin({top:4,bottom:8})`。

## 3.1.80-r108（2026-11-22）PornHub 变成电脑版：ArkWeb 自带 UA 被当成桌面/平板

日志（`onedm-log-20261122-200311.txt`）里两处 `浏览器 UA: 系统默认`，广告请求里还带着
`device_type=tablet`——站点认出来的不是手机。

原因：r92 为了让 Cloudflare 验证能过，把 UA 换成 ArkWeb 自带的那个：
`Mozilla/5.0 (Phone; OpenHarmony 7.0) AppleWebKit/537.36 … ArkWeb/…`。
这个串里**既没有 `Android`，也没有 `Mobile`**，很多站点（PornHub 就是典型）据此判成桌面/平板，
直接下发电脑版布局。r92 之前用伪装 UA（`Linux; Android 14; Pixel 8 … Mobile`）时是正常的手机版。

改法：
- **默认改回“伪装移动版 Chrome UA”**（`browserRealUa = false`），老安装做一次性迁移
  （`ua_default_v2` 标记，只翻一次，之后尊重用户手动选择）。
- Cloudflare 类站点仍然靠页面自动切回系统 UA——把识别措辞放宽，补上
  `attention required` / `checking your browser` / `正在验证` / `验证成功` / `正在等待`，
  这样 missav 那类“验证成功、等响应”的页面也能被认出来并切回 native。
- 设置页开关文案改为「浏览器使用系统 UA（默认关；Cloudflare 验证页会自动开）」。

## 3.1.80-r107（2026-11-22）“HLS 下载失败: HTTP 403”没有任何上下文：WebView 分支失败是静默的

第三份日志（`onedm-log-20261122-193719.txt`）里，r104 的重试已经正常：
`自动重试 … 20 秒后（第 3/3 次）` → `自动重试已达上限（3 次），停止重试`，不再无限循环。

但失败本身仍然只有一句 `HLS 下载失败: HTTP 403`，**前面没有任何“分片 403 / 等 30s / 改走 WebView”的日志**。
原因在 `fetchSegment` 开头：

```ts
if (this.webViewPreferredTasks.has(task.id)) {
  return await this.fetchSegmentViaWebView(...);   // 直接 return，失败没有 try/catch、没有日志
}
```

一旦某个分片走过一次 WebView 兜底，后续所有分片都走 WebView；等站点开始按 IP 限速、WebView 也 403 时，
这里直接把异常抛给上层，日志里就只剩一句 HTTP 403 —— 看起来像“什么都没试就失败了”。

改法：
- WebView 分支加 `try/catch`：失败记 `分片 WebView 拉取失败（HTTP 403），改回原生再试: …`，
  并**退回原生**再试一轮（站点风控有波动，原生有时反而能过），同时清掉 `webViewPreferredTasks` 标记。
- 失败原因里带上处理建议：403 时任务卡片显示
  `HTTP 403（站点限速/风控，建议等 10–30 分钟再点重试，或换 Wi-Fi/流量）`。

## 3.1.80-r106（2026-11-22）r105 编译失败修复：两处新日志调用没补 import

r105 报两个 `10505001`，都是同一类毛病——新加的日志调用用了所在文件没 import 的函数：

- `services/PublicDownloadDir.ets:138` `Cannot find name 'logInfo'`：文件只 `import { logWarn }`，
  新增的“导出前复用失败记一条 I”却调了 `logInfo`；
- `entryability/EntryAbility.ets:80` `Cannot find name 'logWarn'`：文件只 `import { logError, logInfo }`，
  新增的空消息错误降级却调了 `logWarn`。

改法：两个文件的 Logger 导入补齐（`{ logInfo, logWarn }` / `{ logError, logInfo, logWarn }`）。
另外全仓扫了一遍 `logInfo/logWarn/logError` 的使用与 import：除这两个文件外没有别的缺口
（`HttpClient.ets` 用的是 `'./Logger'` 相对路径，已 import；`Logger.ets` 是定义处，不算）。

## 3.1.80-r105（2026-11-22）启动日志里那两条“吓人”的错误，改成自愈 + 分级

日志开头的两条：
`W 激活授权失败：Operation not permitted`、`E 加载首页失败：`（消息为空）。都不是真故障，但写法有问题：

1. **公共下载目录授权失效**（覆盖安装 / 清数据 / 目录被删 / 系统不允许复用该 URI）时，
   以前只打一行 W，**缓存不清**——于是每次启动都 W 一遍，导出到系统下载目录时还拿着失效 URI 白试。
   现在：激活失败就 `clearCache()` 清掉 URI/目录缓存，日志改成
   `公共下载目录授权已失效，已清除缓存；下次导出时会重新获取（不影响应用内下载）`；
   `activate()` 本身不再打日志（避免同一次失败打两条），导出前复用时失败记一条 `I`。
2. **`loadContent` 回调带回空 message 的错误**：首页其实已经正常显示，却按 `E` 记「加载首页失败」。
   现在回调按 `BusinessError` 取值：`message` 为空 → `W 首页加载回调带回一个空消息的错误（code=…），首页已正常显示，继续`；
   有 message 才按 `E` 记，并带上 `code`。

## 3.1.80-r104（2026-11-22）下到 884/1731 被 403 打断，然后无限重试

实机日志（`onedm-log-20261122-185833.txt`）：
`HLS 断点续传：跳过已下 884/1731 个分片，文件已有 654870347 B` → 紧接着 `HLS 下载失败: HTTP 403` →
`自动重试 … 5 秒后（第 1 次）`，然后每 5 秒重复同样一轮，永远停在 884。

两个问题：
1. **403 直接判失败**：`fetchSegment` 见到 403 就跳出重试循环，只在“浏览器页还开着”时才走 WebView 兜底；
   而这次下拉列表时浏览器页已关，兜底不可用（`hasWebController()` 为 false），于是立刻失败。
   654 MB 是**原生**下下来的——说明 CDN 是**中途开始限速/风控**，不是一开始就拦指纹，等一会儿是有救的。
2. **自动重试无限循环**：`retryTask` 一进来就 `task.failCount = 0`，所以 `failCount <= retryCount` 永远成立，
   日志里永远是“第 1 次”。每一轮还要重新拉两次清单（原生 403 + WebView），纯属给站点送请求。

改法：
- `retryTask(taskId, resetCount)`：只有**用户手动重试**才清零；自动重试传 `false`，计数真实累加，
  到 `retryCount` 就停（日志会写“自动重试已达上限”）。
- 自动重试间隔改成指数退避：`5s → 10s → 20s → 40s …` 最多 5 分钟（站点限速需要冷却窗口）。
- `fetchSegment` 遇 403：
  - 浏览器页还在 → 立刻改走 WebView（原逻辑）；
  - 浏览器页已关（兜底不可用）→ **不立刻失败**，进“慢速模式”并退避重试（8s、16s、24s），
    同时把该任务并发降到 **1**、批间加 600ms 延时，避免把风控越惹越凶；
  - 只在每任务记一次“限速/风控”日志；WebView 兜底若也失败，会明确写 `分片 WebView 兜底也失败`。

## 3.1.80-r103（2026-11-22）主清单取到了，但广告 CDN 换了一批域名

第二份日志（`onedm-log-20261122-183850.txt`）证明 r102 生效：

```
18:38:42 I 清单改走浏览器上下文: https://surrit.com/…/playlist.m3u8
18:38:42 I 清单已取到: https://surrit.com/…/playlist.m3u8（346 字符）
```

**主清单正文用浏览器上下文拿到了**（346 字符），路径是对的。

但同一份日志里 `抓取完成: 候选 85 条，视频 21 条，广告标记 37 条` —— 又冒出 21 条“视频”。
原因很直白：这批 LIVE 广告换了 CDN 域名，`growcdnssedge.com`（连带 `media-hls.` / `edge-hls.`）
不在上一版的广告域名表里，于是它们的 master/media 清单也被当成真视频、还各自拉到了正文。

改法：
- 广告域名表补 `growcdnssedge.com`、`es344.com`、`rallytrck.website`、`topcams.tv`、`doppiostreams.com`
  （前两轮日志里出现的全部广告域）。
- 已知广告域**不再浪费时间去拉清单**（`needPlaylist` 里跳过），抓取更快、也不会把广告的时长算进来。
- 顺手修掉日志里那条噪音：`W WebView 拉取结果解码失败: Parameter error…`，
  空正文时直接返回空 buffer，不再拿空串去 `Base64Helper.decodeSync`。

## 3.1.80-r102（2026-11-22）广告过滤生效了，但清单正文没拉到：原生 403，改走浏览器上下文

实机日志（`onedm-log-20261122-183059.txt`）证据：
`抓取完成: 候选 84 条，视频 2 条，广告标记 56 条，页面时长 0 秒`
—— r100 的**域名级广告过滤生效**（56 条被标广告），只剩 2 条真视频：
`surrit.com/<uuid>/playlist.m3u8` 与 `surrit.com/<uuid>/640x360/video.m3u8`。

但两处不理想：
1. **清单正文没取到**：抓取时拉清单走的是原生 `HttpClient.fetchText`，日志里没有 `清单已取到`，
   说明 403 失败（surrit 在 Cloudflare WAF 后面）。没有正文 → 时长算 0 → 只有域名过滤在起作用。
2. **主清单和变体各占一条**：`playlist.m3u8`（主）与 `640x360/video.m3u8`（变体）是同一个视频，
   却因为 URL 不同分成两个候选，还互相压分。

改法：
- 抓清单时**原生失败自动改走浏览器上下文**（`WebViewFetcher.fetchText`，带浏览器 Cookie 与指纹），
  成功会记 `清单改走浏览器上下文: …` 与 `清单已取到: …（N 字符）`；拿到的正文直接存进任务，
  下载时就不用再拉一次（少一次 403 机会）。
- `grabVideoKey` 认 **UUID 路径段**：`<uuid>/playlist.m3u8` 与 `<uuid>/640x360/video.m3u8`
  归为同一视频，只留最优一条（主清单优先）。

## 3.1.80-r101（2026-11-22）运行日志支持导出为文件

上一版只能“复制全部”，几十上百行粘到聊天里很别扭。这版在「设置 → 运行日志」加两个按钮：

- **导出为文件**：把当前缓冲写成 `onedm-log-YYYYMMDD-HHMMSS.txt`，
  先尝试导出到系统“下载”目录（手机走 `DocumentViewPicker` DOWNLOAD 模式 + 持久化授权，
  与下载任务的“导出”同一套逻辑）；没有权限就退回应用专属目录，并在按钮下方显示**完整路径**（可长按复制）。
- **打开导出文件**：用应用内的文本阅读器（`pages/TextViewer`）直接打开刚导出的日志，
  可以滚动查看、全选复制，不必再去文件管理器找。

## 3.1.80-r100（2026-11-22）日志到手：主视频能嗅到，但被广告域挤掉；播放器在跨域 iframe 里播不了

用户贴的运行日志把链路说清楚了：

1. `嗅探到: https://surrit.com/3bd53db5…/playlist.m3u8`、`…/640x360/video.m3u8` —— **主视频地址是嗅到了的**，
   说明嗅探管线没问题；反复请求同一地址（每隔 2~4 秒）说明播放器在失败重试，也就是“一直缓冲”。
2. `页面探测: 页面里没有 <video>（播放器可能在跨域 iframe 里）` —— 播放器在跨域 iframe，
   所以 r95 那条“按页面 <video> 时长判广告”的判据**永远拿不到时长**（一直是 0），等于没生效。
3. 同屏嗅到一堆 `sabtpledge.com / myavlive.com / mayzaent.com / greentrafsa.com / magsrv.com` 的 m3u8
   和分片——这些是页面上的 LIVE 广告位 / smartpop，它们**也发真 m3u8**，而且带清晰的 480p、240p 名字，
   在没有时长信号时按“分辨率加分”就把 `playlist.m3u8`（主清单）挤掉了，于是下到 910 KB 广告。
4. 我按同一地址实测（两种 UA 都一样，含系统浏览器式 UA）：`surrit.com` 本身在 Cloudflare WAF 后面，
   直接返回 `403 Attention Required! | You have been blocked`。这不是应用能绕的（TLS/指纹/会话层面），
   也解释了播放器为什么一直重试。

改法（目标是“播放器放不了，也能抓对、下对”）：
- 新增**广告联盟域名表**（来自实机日志）：`sabtpledge.com / myavlive.com / mayzaent.com / greentrafsa.com /
  gasipedibexide.com / whitetrafsa.com / magsrv.com / tsyndicate.com / recombee.com / strpst.com /
  stripchat.mov / doppiocdn.com / dopiocdn.com / snaptrckr.fun` 等，命中就直接标 `广告/预览`，
  **不再依赖页面 <video> 时长**（跨域 iframe 拿不到）。
- `playlist.m3u8` 也算主清单加分（missav 的主清单就叫这个名字），不会被 480p 的广告清单按分辨率挤掉。
- 顺手修掉日志里那条 `设置 UA 失败: Init error. The WebviewController must be associated with a Web component`：
  控制器没挂载时不再调 `setCustomUserAgent`，挂载回调里用 force 补一次。

## 3.1.80-r99（2026-11-22）加“运行日志”页：真机上看不到 hilog，只能靠猜

用户反馈：设置里没有能看运行日志的地方，出问题只能截图描述现象，来回几轮都定位不到根因。

改法：
- `utils/Logger.ets` 除 hilog 外再留一份**内存环形缓冲**（800 条，带时分秒与级别），
  新增 `getRecentLogs() / clearLogs()`；
- 新增页面 `pages/Logs.ets`（已注册进 `main_pages.json`）：列表按时间倒序、1.5 秒自动刷新，
  三个按钮「复制全部 / 清空 / 自动刷新开关」，级别用颜色区分（E 红、W 橙）；
- 设置页「清理临时文件 / 查看崩溃日志」下面新增 **运行日志（排查问题用）** 入口；
- 补几条关键日志：`嗅探到: <url>`、`页面探测: 页面视频 N 个，最长 X 秒，readyState R，错误码 E`、
  `抓取完成: 候选 N 条，视频 M 条，广告标记 K 条，页面时长 X 秒`、`广告拦截: <url>`、
  `浏览器 UA 已按站点切换: …`。

这样下次出问题，进「设置 → 运行日志 → 复制全部」就能把现场发出来，不用再靠现象反推。

## 3.1.80-r98（2026-11-22）主视频一直缓冲：带签名的清单地址没有后缀，照样被广告拦截误杀

现象：视频页播放器停在 00:00 一直转，点放大镜只闪一下封面；抓取结果只有广告，下下来 910 KB；
页面上还会弹“已拦截跳转到 go.myavlive.com”（那是下面 LIVE 广告卡在抢主框导航，拦掉是对的）。

r97 只放行了**文档**请求（Accept: text/html），但播放器真正要的是**清单和分片**：
MissAV 这类站的清单地址常是带签名的**无后缀**地址，`shouldBlock` 里按 `.m3u8/.ts` 后缀豁免时匹配不上，
于是被规则源命中、返回空 200 —— 播放器拿不到清单就一直缓冲，主视频从头到尾没被请求过，
嗅探自然只剩自动播的广告。

改法：
1. `onInterceptRequest` 里连同 `Accept` 一起看：含 `mpegurl / video/ / audio/ / dash+xml / octet-stream`
   的请求**不参与广告拦截**（清单、分片都是这些 Accept）。
2. 抓取弹窗的提示里加上现场摘要：`页面视频 N 个，最长 X 秒，readyState R，错误码 E`
   （读取 `<video>.duration / readyState / error.code`）。
   - `readyState 0、错误 0` → 数据/清单根本没下来（网络层被拦或 CDN 拒）；
   - `错误 4` → 源不支持或被 CORS 拒（编解码/跨域）；
   - `错误 3` → 解码问题。
   三种情况修法完全不同，先把现场写在界面上，不再靠猜。

## 3.1.80-r97（2026-11-22）r96 编译失败修复：getRequestHeader() 返回的是 Array<Header>

r96 编译不过，`10505001 ArkTS Compiler Error: Type 'Header[]' is missing the following properties
from type 'Map<string, string>': clear, delete, get, has, and 3 more.`
位置 `pages/BrowserLite.ets` 的 `onInterceptRequest`。

两处都错：
1. `event.request.getRequestHeader()` 返回 `Array<Header>`（`{ headerKey, headerValue }`），写成 `Map` 直接类型不匹配；
2. 就算类型改对，`forEach((value, key) => …)` 的第二个参数是**下标**，`key.toLowerCase()` 是拿数字比 `'accept'`，
   永远不命中——也就是说 r96 那个“文档请求放行”即使编译过也是空实现，iframe 被拦的问题一点没修。

改法：按数组遍历，`headerKey` 不区分大小写等于 `accept` 时读 `headerValue`，判含不含 `text/html`；
类型不显式写 `Array<Header>`，让编译器从接口签名推断，避免不同 SDK 版本里 `Header` 的导出路径差异。

## 3.1.80-r96（2026-11-22）主视频一直缓冲 → 播放器 iframe 被广告拦截拦成空响应

现象：视频页播放器一直在缓冲、时间 00:00，页面下方两个 LIVE 广告却在播；嗅探只拿到广告，下下来 910 KB。

根因不在嗅探，在**广告拦截拦过头**：`onInterceptRequest` 里对 `shouldBlock()` 命中的请求统一返回
`AdBlocker.emptyResponse()`（空 200）。播放器是**跨站 iframe**，它的**文档请求**同样会走这个回调——
一旦这个域的文档请求被规则命中，iframe 就只拿到一个空响应，播放器永远等不到内容：
界面是黑/一直缓冲，主视频的清单自然也从没被请求过，于是列表里只剩自动播的广告。

改法（三处）：
1. **文档请求一律不拦**：读 `event.request.getRequestHeader()` 的 `Accept`，含 `text/html` 就放行
   （广告拦截只该管脚本/图片/埋点这类资源，不该管页面与 iframe 文档）。
2. **同站资源不拦**改成按“可注册域名”比较：以前只比 host 完全相等，
   `cdn.example.com` 与 `example.com` 会被当成第三方拦掉，播放器/接口正好常在同站子域上。
3. 被拦的地址写一条警告日志（`广告拦截: <url>`），以后再出这类问题能直接从日志看出来。

## 3.1.80-r95（2026-11-22）Google 还是拦截页；★ 主视频其实是 910 KB 的广告

### 1. Google 还是“更新浏览器”：只在挂载/回到页面时设过 UA，页内导航不会重设
r94 的自动切换仍然不生效，原因不是识别，而是**时机**：`applyUserAgent()` 只在
`onControllerAttached`、`onPageShow` 调过。在同一个 Web 组件里从 A 站点到 Google（或地址栏输入），
是页内导航，不会重新走一遍挂载/显示流程，UA 就一直停留在上一个站的那一种。
r94 的正文探测又依赖 `runJavaScript`，页面被 Google 拦成静态页时也不一定读得到。

改法（不再依赖“检测”）：
- **域名级预设**：`google.*`（含 google.com.hk 这类）固定用伪装 UA——Google 只按 UA 里的
  Chrome 版本判断，系统 UA 必然被判过期；其余站点按站点记忆/全局开关。
- `loadUrlApp()` 在 `loadUrl` 之前先按**目标地址**切 UA；`syncCurrentUrl()` 在地址变化后再校正一次，
  保证“Google ↔ Cloudflare 站点互跳”时 UA 也跟着换。切过的记录按**可注册域名**存
  （`google.com` 而不是 `www.google.com`），换子域不会失忆。

### 2. 嗅到的 ★ 主视频其实是 910 KB 的广告
这条之前一直在“选谁”上打补丁（master 加分、时长加分），但根子是**列表里只有广告**：
正片播放器用 MSE 拉流，地址是 `blob:`，钩子和资源计时都拿不到；页面上真正在播的那个 `<video>`
还在拉广告/预览分片，于是广告成了唯一候选、还被标成 ★。

改法：**用页面里 `<video>` 的真实时长当判据**。
- 页面加载后探测 `document.querySelectorAll('video')`，记下最长 `duration`（MSE 的 blob 也能读）
  和最大那个 video 的 `currentSrc`（http 直链时直接当候选）；
- 抓取时给每条候选算清单总时长（`#EXTINF` 累加）。若页面视频 ≥ 300 秒、而候选清单
  < min(180, 页面时长/4)，就标成 `广告/预览`：
  - 有真候选时把广告直接踢掉；
  - 只剩广告时**不默认勾选**，提示“只抓到广告/预览分片，先点一下播放器让正片开始播，再点放大镜”；
- 列表第二行现在会显示时长（如 `HLS 视频 · 480P · 27 秒`）和 `广告/预览` 标签，
  广告不会再顶着 ★ 主视频。

## 3.1.80-r94（2026-11-22）r93 的自动切 UA 根本没跑起来 + /pop 跳转器把页面卡在验证页

用户实测：Google 还是「更新浏览器」，missav 卡在「验证成功。正在等待 missav.ws 响应」。两个都是真 bug：

### 1. 自动切 UA 一次都没触发（r93 的死穴）
`probePageAfterLoad()` 里 `runJavaScript` 拿到的是 **被再包一层引号的字符串**（`"{\"t\":…}"`），
直接 `JSON.parse` 得到的是字符串而不是对象，取 `info.t` 全是 undefined，随后 `return`——
所以“识别到 Google 拦截页 → 换成伪装 UA”这条逻辑从来没执行过。
（同一个坑浏览器里早就有先例：抓 `navigator.userAgent` 时写过 `.replace(/^"|"$/g,'')`，这次忘了。）
改法：先判断首字符是不是 `"`，是就先 `JSON.parse` 解一层再解析；解析失败也不再直接返回，
标题从标签页状态兜底。另外 `onTitleReceive` 里加一条只认标题的快路径（标题含“更新浏览器/不再受支持”立即切）。

### 2. `/pop?url=` 跳转器页：进了它就会卡在“验证成功，正在等待响应”
missav 的 `/pop?url=<外站>` 只做一件事——把主框跳到 `url=` 里那个地址。流程是：
进 `/pop` → Cloudflare 验一次 → 验证成功后页面跳外站 → 被跨站拦截拦掉
→ 页面停在“等待 missav.ws 响应”，永远不动。
改法：**根本不进这类页面**。
- `onLoadIntercept`：目标路径是 `/pop`、`/go`、`/out`、`/redirect` 这类跳转器时，先把 `url=` 解出来：
  内层是外站 → 直接拦掉（提示“已拦截跳转到 x”），当前页不动；
  内层是同站真实页面 → 跳过跳转器，直接打开内层地址。
- `onWindowNew`：弹窗目标是跳转器时同样处理，不再“在当前页打开它”。
- 谷歌搜索结果的 `/url?q=` 不在这个名单里（那是正常跳转），点结果照旧放行。

## 3.1.80-r93（2026-11-22）r92 的两个副作用：Google 报“浏览器已不再受支持”、抓取 0 条 / 播放器黑屏

r92 把浏览器 UA 改成 ArkWeb 自带的那一个，Cloudflare 验证能过了，但立刻暴露两个新问题：

### 1. Google 只显示“更新浏览器 / 您使用的浏览器已不再受支持”
ArkWeb 自带的 UA 里 Chrome 版本比较旧，Google 按 UA 版本判断就直接给拦截页。
这和 Cloudflare 的要求正好相反：**Google 要“新版本号”，Cloudflare 要“UA 与 UA-CH 自洽”**，改一个坏另一个。

改法：UA 改成**按站点记忆**（`SettingsStore.siteUaModes`，host → `native` / `fake`）。
页面加载完后用一次 JS 读标题 + 正文前 400 字：
- 命中 `Just a moment` / `安全验证` / `cf-mitigated` → 该站切 `native`（系统 UA），重载；
- 命中 `不再受支持` / `update your browser` / `unsupported browser` → 该站切 `fake`（伪装新 Chrome），重载。
同一站点同一种模式只自动试一次（`uaAutoTried`），不会来回重载。切过的站点会记住，
下次打开直接用对的那一种，不再闪一下拦截页。

### 2. “抓取本页链接”0 条、播放器黑屏、一条视频也嗅不到
- **抓取 0 条**：`Grabber.grab` 一直用原生 `HttpClient.fetchText` 拉页面。原生 http 的 TLS 指纹和
  Cookie 都跟浏览器不一样，MissAV 这种站直接 403（或返回挑战页），解析出来自然是 0 条——
  页面在 WebView 里明明是能看的。现在原生拉失败 / 正文过短 / 正文是挑战页时，**改走浏览器上下文**
  （`WebViewFetcher.fetchText`，带浏览器 Cookie 与指纹）再拉一次。
- **播放器黑屏**：广告拦截会把规则源里误判的媒体域名拦掉，返回空响应，播放器拿不到分片就一片黑，
  界面上什么提示都没有。现在 `.m3u8 / .mp4 / .ts / .m4s / .mp3 / .m4a / .aac / .webm / .flv / .mov`
  一律不拦。
- **嗅探不到**：播放器往往在我们注入钩子之前就把清单拉了（钩子是页面加载完才注的）。
  新增 `probePageAfterLoad()`：页面加载完读一次 `performance.getEntriesByType('resource')`，
  把已经拉过的 m3u8/mp4 补进嗅探结果；这一步只读，不改页面的 fetch/XHR，不会被指纹检测认出来。

## 3.1.80-r92（2026-11-22）Cloudflare 验证页进不去（MissAV 这类站）

用户反馈：`https://missav.ws/...`（艺人页）在系统浏览器能进，在本应用里进不去。抓了一次响应头：
`HTTP 403` + `cf-mitigated: challenge` + 标题 `Just a moment...`，就是 Cloudflare 的托管验证页。
系统浏览器能过、我们过不去，差别不在网络，在于**我们把自己伪装成了另一个浏览器**。

根因：`setCustomUserAgent` 只改 UA 字符串，改不了引擎自己发出去的 **UA-CH（Sec-CH-UA /
UA-Platform / UA-Model 这一组客户端提示）**。我们写的是 `Android 14; Pixel 8; Chrome/131`，
而 ArkWeb 实际发出的是它自己的版本与平台（OpenHarmony）。Cloudflare 的托管验证会交叉比这两者，
对不上就直接判机器人——验证页一直转，页面永远进不去。r88 那次“先认验证页、不装钩子”只是没干扰它，
但挑战本身仍然过不去。

改法：
- 新增设置 **浏览器使用系统 UA（Cloudflare 验证页需要）**，默认开。开了就不调
  `setCustomUserAgent`（空串 = 用 ArkWeb 自带 UA），UA 与 UA-CH 自洽，验证能过。
- 设置页那条自定义 UA 保留：只有被站点按“旧浏览器”拒绝时才关掉上面的开关改用自定义 UA。
  原来的“修复 Cloudflare 验证问题（改 Chrome 版本号）”留着，但它治不了 UA-CH 这一层。
- 下载器不再只认第一次抓到的 UA：浏览器 UA 变化后（切桌面模式 / 改上面那个开关）跟着更新，
  `navigator.userAgent` 每次页面加载都重新取一次，避免“浏览器换了身份、下载还发旧 UA”导致 CDN 403。
- 广告拦截不再拦 Cloudflare 验证流量：`/cdn-cgi/`、`challenges.cloudflare.com`、`*.cloudflare.com`
  在 `AdBlocker.shouldBlock` 里直接放行（用户订阅的规则源常把 challenges.cloudflare.com 当追踪域拦掉，
  拦了挑战脚本就永远停在验证页）。
- 验证页期间不拦主导航：按标题认出验证页后，`onLoadIntercept` 一律放行（挑战流程会跳自己的中间页，
  拦掉就卡在“验证成功、等响应”），也不往页面注嗅探/弹窗/密码脚本。
- 地址栏加载前对地址做最小编码：把中文、空格这些非 ASCII 字符转成 `%XX`（已经是 `%XX` 的不动），
  从系统浏览器复制来的解码后中文地址不会再白屏。

## 3.1.80-r91（2026-11-22）按代码评审修的五处硬伤

评审报告（`harmony-1dm-lite-3.1.80-r90-评审报告.md`）里的 P0/P1，逐条改：

1. **无后缀 HLS 在建任务这一跳被打回普通文件**：`DownloadEngine.addTask` 只看 `url.endsWith('.m3u8')`，
   把嗅探层（r81–r86）靠正文 / Content-Type 认出来的无后缀正片当普通文件下——最后“下载完成”的
   其实是一个内容是 `#EXTM3U` 的几百字节 `.ts`。现在按 **后缀 / 清单正文开头 `#EXTM3U` /
   Content-Type（mpegurl）/ 调用方显式标记** 四者取或；`Grabber` 与“重新下载”都把 `isM3u8`、`contentType`
   透传进来。顺手补一件事：无后缀地址识别成 HLS 后，文件名没有媒体后缀就补 `.ts`/`.mp4`，
   不然文件管理器和播放器都认不出类型。
2. **`compatibleSdkVersion` 与代码用到的 API 26 能力不匹配**：声明 `5.0.0(12)` 而代码无条件
   `import { uiMaterial }`、用 `startWindow`。改成 `26.0.0`，和 `compileSdkVersion/targetSdkVersion` 对齐。
3. **删除正在下载的任务，下载不会停**：`deleteTask` 设完 `cancelFlags/pauseFlags` 立刻又删掉，
   worker 循环里 `has()` 永远 false，会接着把剩下的分段全下完（写进已 unlink 的 fd）。改成
   “跑着的任务只设不清，统一由 `startTask` 的 finally 在真正停下来后清”。
4. **HLS 断点续传不校验清单身份**：原来只判“分片数 < 新清单长度 + 文件非空”，清单换内容
   （换变体 / 换 CDN / 插广告分片）会把另一条流的分片追加到旧文件后面，产出花屏文件却显示“完成”；
   而“写完最后一片就被杀”又会走 else 截断重下。现在：
   - 新增 `hls_playlist_key` 列存**清单指纹**（分片数 + 首/尾分片地址 + 密钥地址 + 初始化分片），
     指纹不符就放弃续传、整任务重下（迁移方式与 r89 一致：建表 + `ALTER TABLE` 逐列尝试）；
   - 新增 `hls_bytes_done` 列记**真实落盘字节**，续传前把文件截断到该长度，
     清掉“writeSync 与落库之间被杀”留下的半截分片；
   - `hlsDoneSegments == 分片总数` 且文件在 → 直接按文件大小收尾，不再重下几十 MB；
   - 每片落库改走 `DownloadStore.updateHlsProgress`：只写分片数/落盘字节/已下载，
     **不再每个分片把 `playlist_text` 整份重写一遍**（清单几百 KB 时那是几百 MB 的重复写盘）。
5. **同名文件没有去重**：`getDownloadPath` 只拼目录，两条同名任务并发写同一个文件必然损坏，
   删其中一个还会把另一个的文件删掉。新增 `uniquePathFor()`：同名任务/同名文件已存在就依次
   加 ` (1)`、` (2)`…，`addTask` 与 HLS 的 `.ts → .mp4` 改名都走它。
   另外把“If-Range 失效”和“服务器不支持 Range”分开：前者回 200 抛 `REMOTE_CHANGED` 整任务重下，
   后者才降级单次整文件下载——`ERR_REMOTE_CHANGED` 这条分支以前是死代码；删掉只写不读的
   `HttpClient.lastKnownTotal`，补上 `Content-Range` 总大小与声明总量不一致的校验。

## 3.1.80-r89（2026-11-22）

两件事，都是用户 15:25–15:27 在真机上报的：

- **Pornhub 点视频后返回变刷新**：`syncCurrentUrl()` 只在 `onPageEnd` 里调，SPA 跳转（`history.pushState`）只走 `onRefreshAccessedHistory`，那里只调了 `injectTopInset`，地址和返回栈从不同步——返回栈里没有上一级，`onBackPress` 兜底拿不到上一页。`onRefreshAccessedHistory` 里也调一次 `syncCurrentUrl()`，SPA 跳转同样压栈。
- **后台下载丢进度（下到 50 多 MB，挂后台一会再回来从头下）**：根因是 `HlsDownloader.start` 每次都 `truncateSync` + `downloadedSize = 0`，没有断点续传，注释还写着“下次重跑会从头再来”。改成真正的断点续传：
  - `DownloadTaskInfo` 新增 `hlsDoneSegments`（已完成分片数），`downloads` 表新增 `hls_done_segments INTEGER` 列（建表 + 老库 `ALTER TABLE` 迁移；`TASK_COLUMNS`/`TASK_COLUMNS_LITE`/`taskFromRow` 下标同步，`playlist_text` 仍在最后），`clone()`/`taskValues` 同步。
  - `HlsDownloader.start` 解析清单后看库里记的 `hlsDoneSegments`：文件还在且有内容、且分片数没超过清单，就跳过已下分片、文件用 `APPEND` 模式续写，`downloadedSize` 从已有文件大小起算；fMP4 的初始化分片续传时不重写；否则才截断从头下。
  - 每写完一个分片就更新 `hlsDoneSegments` 并落库一次（不只按批落库），批中间被杀/挂后台回来时落库数和文件里已写分片数一致，续传不重复、不漏下。
  - “重新下载”是建新任务（`hlsDoneSegments` 默认 0），仍从头下，不受续传影响。

## 3.1.80-r88（2026-11-22）

MissAV 仍卡在 Cloudflare 验证页（r87 的 onInterceptRequest 排除没解决）：
SNIFF_SCRIPT 把 `window.fetch` 和 `XMLHttpRequest.prototype.open` 都换掉了，
验证页的 JS 要靠原生 fetch/XHR 把结果发回服务端，改过的函数会被机器人检测认出来，
验证发不出去就一直卡在“验证成功、等响应”。改成 SNIFF_SCRIPT 开头先认验证页
（标题/正文含 Cloudflare / 正在进行安全验证 / Ray ID / Just a moment 等），
是验证页就直接不装钩子；验证页本来也没有视频可嗅。不设 `__onedmHooked`，
验证通过后若是同文档切回正片内容、脚本被重新注入时还能再装钩子。

---
## 3.1.80-r87（2026-11-22）

MissAV 卡在 Cloudflare 验证页（验证成功、等源站响应）：
`onInterceptRequest` 会把主框页面地址本身（无后缀）也当成“视频”报上来，
还可能干扰验证后的页面加载。改成主框请求直接放行（`event.request.isMainFrame()`），
Cloudflare 验证流量（`/cdn-cgi/`、`challenges.cloudflare.com`、`cloudflare.com`）
也不碰，验证流程完全不受嗅探管线干扰。广告拦截（shouldBlock）在前，不受影响。

---
## 3.1.80-r86（2026-11-22）

两件事，都是看原版 1DM+ 的做法改的：

### 1. MissAV 主视频：响应一到就按 Content-Type 认（原版做法）
原版 `handleM3u8Url` 在 fetch/XHR 响应一到就立刻上报，带 content-type，
原生用 Content-Type（`application/vnd.apple.mpegurl`、video/*、DASH）判定是不是媒体，
不等 body 被读成 text。我这边只等 `.text()`/`.arrayBuffer()` 且正文以 `#EXTM3U` 开头才报，
播放器用 arrayBuffer 读清单时正文拿不到，无后缀地址就全漏了。
- SNIFF_SCRIPT 新增 `reportMedia(url, contentType, headersJson)`：响应一到就按
  Content-Type 报（fetch 包装里 `await origFetch` 后立刻报，XHR load 里拿
  `getResponseHeader('content-type')` 报），直接调 `onMediaFound`，不走 report() 的后缀/正文检查。
- `GrabbedLink` 加 `contentType` 字段：m3u8 的 MIME 也算 HLS；`isVideoLink` 里
  Content-Type 是 video/audio/m3u8/DASH 也算视频；`onMediaFound`/`addFoundMediaToGrabList`
  全程透传 contentType，队列里后到的信息会补记。

### 2. 谷歌搜 Pornhub 点结果还是被拦
r68/r71/r72 的点链接上报走异步 JS 桥，导航可能比 `onLinkClick` 消息先到，
`onLoadIntercept` 里就看不到点击记录，直接按跨站拦掉。改成用浏览器同步信号：
`onLoadIntercept` 里 `req.isRequestGesture()` 为真（用户真点了链接）就放行，
不走异步桥。JS 代码 `window.location` 跳广告不是用户直接点的链接，不带手势，
仍会被跨站规则拦掉。点链接记录的 5 秒窗口保留作兜底。

（r85 的 onInterceptRequest 放宽无后缀上报已包含在本版。）

---
## 3.1.80-r85（下载下来还是下面的广告、但名字是主视频的名字：广告地址被按页面标题兜了名）

用户反馈：下下来还是下面的广告，但名字是主视频的名字。广告地址本身是通用名，文件名按页面标题兜底（ATID-471…），看着像主视频、内容却是广告。根子还是主视频地址没被嗅到：播放器可能在跨域 iframe 里（页面 JS 钩子看不到它），网络层拦截又只认后缀，无后缀的流地址全漏了。

改法：`onInterceptRequest` 放宽——无后缀的请求也报上来（静态资源 css/js/图片/字体/html/json 排除；`/api/`、统计、埋点特征的排除，避免灌满已捕获列表）。报上来后抓取时拉正文认是不是清单（r81 的 needPlaylist），不是清单的自然拿不到时长、不会被当主视频。

## 3.1.80-r84（点嗅探按钮视频会暂停、480P 下下来是下面两个广告）

用户反馈：点嗅探按钮视频会暂停播放；480P 下下来是下面那两个 LIVE 广告。两件事连在一起：弹窗一开页面失焦、主播放器自己暂停，主视频一停就不再拉清单，正片地址嗅不到；抓到的就只剩自动播的广告（小缩略图），`reportVideoSrc` 不分大小全报上来，广告就被当主视频抓下来。

改法：① `openGrabDialog` 里弹窗打开后（500ms，等暂停发生）用 `runJavaScript` 把所有暂停的 `<video>` 恢复播放，主视频不停、清单才能继续拉；② `reportVideoSrc` 加尺寸过滤——视频元素宽度不到视口宽度的 1/3 就不报（主播放器接近满宽，广告缩略图只有一两百宽），`scanVideos` 与 `play` 事件都把元素传进去。

## 3.1.80-r83（点嗅探先出 360P、过一会才出 480P：播放器用 fetch + arrayBuffer() 读清单时 text() 不会被调）

用户反馈：点嗅探先有同名 360P，过一会有 480P，但下下来还是预览片。播放器是先拉预览（360P），后拉正片（480P）；正片的清单如果用 `fetch` + `arrayBuffer()` 读，包的 `response.text()` 不会被调，正文就拿不到，正片一直没时长、被预览挤掉。

改法：SNIFF_SCRIPT 的 fetch 包装里再包一层 `response.arrayBuffer()`——读回 ArrayBuffer 后先认头 7 个字节是不是 `#EXTM3U`，是就解码整段当清单正文报上去（和 XHR 那路的 r82 补丁同理）。

## 3.1.80-r82（还是预览片：无后缀正片走原生 HLS 时三条嗅探路全漏）

用户反馈：r81 还是下到预览片（920.2 KB）。根子在嗅探：① `scanVideos` / `play` 事件报的是 `report(s, '', '')`，无后缀地址没正文会被 `report()` 直接丢掉；② 网络层拦截只认后缀；③ XHR 的 `load` 只读 `responseText`，播放器用 `arrayBuffer` 读清单时拿不到正文。主视频如果是原生 HLS（`<video src>` 直接是无后缀地址）或用 `arrayBuffer` 读清单，三条路全漏，只有带后缀的预览被报上来。另：抓清单拉正文时没带嗅探到的原请求头，清单要特定头才给时会拉不到。

改法：① SNIFF_SCRIPT 新增 `reportVideoSrc`（`video` 标签的 src 直接报给原生，不走 `report()` 的后缀检查；`blob:`/`data:` 跳过），`scanVideos` 与 `play` 事件都改走它；② XHR `load` 里 `responseText` 拿不到时，再从 `response` 的 ArrayBuffer 头里认 `#EXTM3U` 再解码；③ 抓清单拉正文时带上 `l.headersJson`（嗅探到的原请求头）。

## 3.1.80-r81（换 r79 又下到预览片：无后缀正片在抓取里根本不算视频）

用户反馈：换 r79 又下到预览片。根子在三处都只认地址后缀：① `GrabbedLink.isM3u8` 只看地址是不是 `.m3u8` 结尾，无后缀的正片地址 `isM3u8` 就是 false；② `isVideoLink` 也不认无后缀地址，它连视频候选都进不去；③ `grabVideoScore` 的 master 判定也要 `.m3u8`，无后缀主清单拿不到加分。另有一个竞态：`onMediaFound` 是单个 `pendingMediaUrl` + `setTimeout(0)`，正片和预览前后脚报上来，后到的会覆盖先到的、先到的就丢了。

改法：① `GrabbedLink` 构造里 `isM3u8` 按正文认（地址 `.m3u8` 结尾，或正文以 `#EXTM3U` 开头）；② `grabVideoScore` 的 master 判定也按正文认（正文含 `#EXT-X-STREAM-INF` 就是主清单）；③ `onMediaFound` 的单条 pending 改成队列（`PendingMedia[]`），前后脚报上来的都处理；补记清单正文时（`onMediaFound` / `addFoundMediaToGrabList` / 抓清单拉回正文三处）都把 `isM3u8` 立起来；④ 抓清单那步也给无后缀候选拉正文（没已知二进制后缀的才拉，`.mp4`/`.jpg` 这些不拉）。

## 3.1.80-r80（不是不动、是太慢：逐字节拼 base64 + 每个分片白等原生重试）

用户反馈：r79 动了，但太慢。慢有两个原因：① 每个分片都要先原生重试 3 次（403 是确定的，重试纯浪费时间，还有 1+2+3 秒的退避）；② JS 里 base64 是逐字节 `String.fromCharCode` 拼字符串，几 MB 的数据要拼几百万次。

改法：① JS 的 base64 改成分块 `String.fromCharCode.apply` 一次转一截（Node 验过：3MB 数据逐字节拼 284ms、分块 apply 39ms，快 7 倍，结果一致）；② `HlsDownloader.fetchSegment` 里 403 不再原生重试（确定的拦，原生重试没用，直接跳出走 WebView）；③ 走过一次 WebView 兜底的任务记下来，后面分片直接走 WebView（`webViewPreferredTasks`，兜底抽成 `fetchSegmentViaWebView`）。

## 3.1.80-r79（下载中但一直 0 B、看着像卡死：WebView 兜底的进度是整段拉完才跳变）

用户反馈（截图 13:22）：r78 的 ATID-471 已是“下载中”，但一直 0 B、一动不动。

根因：WebView 兜底是整段拉完才一次性加 `downloadedSize`。一段几 MB 靠 base64 逐截回传要很久，期间界面一直 0 B，看着像卡死，其实可能正在传。

改法（`WebViewFetcher.ets` + `HlsDownloader.ets`）：`fetchArrayBuffer` 加可选 `onProgress`，base64 截到达就回调已收字节数（4 字符 = 3 字节，末尾补位的零头最后校准）；`fetchSegment` 的 WebView 兜底接上它，边收边加进度、边推 `onBytes`。如果这版进度还是不动，那就是 WebView 拉流本身卡住了（不是显示问题），到时再看是超时还是桥没通。

## 3.1.80-r78（WebView 拉流报 Failed to fetch：credentials:include 触发 CORS 拦截）

用户反馈（截图 13:12）：r77 的 ATID-471 不再报 HTTP 403，改报 `Failed to fetch`，0 B。兜底已经跑起来了（`__onedmWebFetch` 在跑），但里面的 `fetch` 本身被拦了。

根因：`__onedmWebFetch` 写了 `credentials: 'include'`。跨站带 Cookie 拉流时，CDN 必须回 `Access-Control-Allow-Credentials` 才放行，视频 CDN 一般不回，浏览器直接以 CORS 失败拒掉（`Failed to fetch` 是 JS fetch 的网络/CORS 错误，不是 HTTP 状态码）；播放器本身就是裸拉签名地址，不带 Cookie。

改法（只动 `BrowserLite.ets` 里 `SNIFF_SCRIPT` 的 `__onedmWebFetch`）：`credentials` 改成 `same-origin`（默认，跨站不带 Cookie，同站才带）；带头拉失败时再裸拉一次（自定义头可能触发 CORS 预检被拒，裸拉没有预检）。

## 3.1.80-r77（r76 还是 403：改走 WebView 拉流兜底）

用户反馈：r76 还是 403。头、Cookie 都对齐了还 403，r69 交代过的退路只剩这一条：CDN 的 TLS 指纹检测——原生 `@ohos.net.http` 的握手和浏览器不一样，头和 Cookie 修不好；浏览器本身能播，说明 WebView 的 fetch 能拿到数据。

改法（新增 `WebViewFetcher.ets` + `BrowserLite.ets` + `HlsDownloader.ets`）：原生拿到 HTTP 403 时改走页面 WebView 的 fetch 兜底。`WebViewFetcher`：`BrowserLite` 在 `onControllerAttached` 把 WebController 交进来；`fetchArrayBuffer` / `fetchText` 经 `runJavaScript` 调页面里的 `window.__onedmWebFetch(id, url, headersJson)`（由 `SNIFF_SCRIPT` 注入，用未被包装过的原生 fetch + `credentials:include` 带页面 Cookie，ArrayBuffer 转 base64、约 43KB 一截经 JS 桥推回来），这里拼起来解码（`Base64Helper.decodeSync`），一次请求 90 秒超时。`HlsDownloader` 四处接兜底：清单拉取、分片拉取（原生三次失败且 403 时）、初始化分片（BYTERANGE 补 Range 头）、密钥拉取；WebView 不在时直接走原错误。另修一个顺带发现的 bug：`methodList` 只有 3 个方法，`onLinkClick` / `onUserAgent` 根本没注册上（JS 里调了也到不了原生，r68/r72 的链路可能因此不通），这版补全到 7 个。

注意：WebView 拉流比原生慢（base64 要多传 33%，还要经 JS 桥逐段回传），几百 MB 的正片会明显慢一些，但能下下来；先保证能下，速度后面再看。

## 3.1.80-r76（r75 还是 403：分片域的 Cookie 没带上）

用户反馈：r75 还是 403。头已经和浏览器对齐了还 403，说明不是 `Sec-Fetch-Site` 的事。

根因：入队时只取了清单域 + 页面主域的 Cookie（`Grabber.addAllToQueue` 里 `fetchCookieSync(link.url)` + `fetchCookieSync(referer)`），而 `HlsDownloader` 建一份共用请求头全程复用。分片如果在另一个 CDN 域上，那个域的 Cookie 从来没取过，段一拉就 403。预览和正片可能不在同一个 CDN 上，所以预览能下、正片 403。

改法（只动 `HlsDownloader.ets`）：请求头从“建一次全程复用”改成“每个地址现取现拼”——新增 `headersFor(task, url)`：先按这次要拉的地址取该域的 Cookie（浏览器拉分片时自动带这个域的 Cookie），和任务自带的 Cookie 合并（分片域的优先），再拼 Referer/Origin/Sec-Fetch-*（`Sec-Fetch-Site` 也按这个地址算，r75 的逻辑不变）；`parsePlaylist` / `parsePlaylistContent` / `fetchInitSegment` / `fetchSegment` / `decryptSegment` 全改传 `task`，内部按清单地址、变体地址、初始化分片地址、分片地址、密钥地址各自现拼头。`mergeCookies` 就地写了一份，不引 `Grabber` 以免和 `DownloadEngine` 成环。

注意：如果这版还 403，剩下的就只有 CDN 的 TLS 指纹检测（原生 HttpClient 的握手和浏览器不一样，头和 Cookie 都修不好），那时只能把拉流改走 WebView 本身——r69 交代过这条退路。

## 3.1.80-r75（正片 HLS 下来就 HTTP 403、0 B）

用户反馈（截图 12:49）：r74 修好“没有选中任何链接”后，ATID-471 点下载能加上了，但立刻失败，`失败HLS 流 · 已下载 0 B`，红字 `HTTP 403`。预览（884.6 KB）能下，正片 403。

根因：`Sec-Fetch-Site` 被写死成 `cross-site`。浏览器是按目标地址和来源页的实际关系发的：同 host → `same-origin`，同注册域的子域 → `same-site`，否则 `cross-site`。正片 CDN 如果是页面同站的子域，浏览器发的是 `same-site`，下载器发 `cross-site` 会被严的 CDN 当成伪造直接 403；预览走的另一个 CDN 不查这个，所以能下。头本身是全的（`fetchArrayBuffer` 会并上默认头 + 浏览器真实 UA + Accept），只差这一个值。

改法（`HttpClient.ets` + 各调用处）：新增 `secFetchSite(targetUrl, referer)`（同 host → same-origin，同注册域 → same-site，否则 cross-site；Node 验过三种情况）；`buildDownloadHeaders` / `downloadHeaders` 加可选参数 `targetUrl`，`Sec-Fetch-Site` 按它算，不传时默认 cross-site（保持旧行为）；五处调用全把目标地址传进去——`HlsDownloader` 传 `task.url`，`DownloadEngine` 的探测/分段/单次三处传 `task.url`，抓清单那处传 `l.url`（清单地址，不是页面地址）。

注意：如果这版还 403，剩下的可能就是 CDN 的 TLS 指纹检测（原生 HttpClient 的握手和浏览器不一样，头修不好），那时只能把拉流改走 WebView 本身——r69 交代过这条退路。

## 3.1.80-r74（点“下载选中”报“没有选中任何链接”）

用户反馈（截图 12:44）：抓取弹窗明明显示“已选 1 个”，点“下载选中”却报“没有选中任何链接”，下载没加上；另提点放大镜视频会暂停播放。

根因：弹窗只把选中的 URL 传回页面，页面再按 URL 回查 `grabItems` 拿完整链接对象（带请求头/清单正文/文件名）。后台抓回来一旦换了新签名地址（r65 的同分换新），弹窗里的 URL 和页面的 `grabItems` 就对不上，回查不到，`links` 为空就报“没有选中任何链接”。

改法（`BrowserLite.ets`）：`GrabListDialog.onDownload` 改成直接传选中的链接对象（`GrabbedLink[]`，头/清单/文件名都在），“下载选中”传勾选的、`全部加入`传全部的；`addGrabUrlsToQueue` 直接用传进来的链接对象，不再按 URL 回查 `grabItems`。回查这个脱节的环节删掉，勾选是什么就下什么。

点放大镜视频暂停：弹窗打开时页面失焦、播放器自己停了（平台行为），这版没动；先验下载能加上，暂停的事如果还碍事再单独处理。

## 3.1.80-r73（删除确认没接沉浸材质 + 正片只嗅到预览片）

两件事。

**① 删除确认窗口没有沉浸光感材质**（用户反馈，截图 12:38）：删除确认是 DownloadList 里自绘的遮罩层，`.systemMaterial()` 挂在自绘卡片上不渲染（只在弹窗类组件里生效），`Theme.glass()` 又只是半透明纯色，所以看起来是实心白卡。改法（`DownloadList.ets`）：新增真 `@CustomDialog` 结构 `DeleteConfirmDialog`（标题 + 文案 + 确认删除/取消，按钮样式与其它弹窗一致），材质挂 Controller 上（`systemMaterial: Theme.materialOrFallback()`，和任务菜单、新建下载同一种玻璃）；`onDelete` 改走 `openDeleteConfirm()`，`closeTopDialog` 改走 `closeDeleteConfirm()`；删掉自绘遮罩整块。

**② ATID-471 能播但还是只嗅到预览片**（用户反馈，截图 12:38：视频播到 00:04 有画面，抓取结果只有 1 条，下载完 899.2 KB）：`SNIFF_SCRIPT` 的 `report()` 先卡 `isMediaUrl`（地址里必须带 `.m3u8/.mp4` 后缀），不带后缀的流地址哪怕响应正文就是 `#EXTM3U` 清单也会被直接丢掉——有些站的正片流地址就是无后缀的干净地址（带签名的动态地址），只看后缀会把正片漏掉，只嗅到带后缀的预览片。改法（`BrowserLite.ets`）：`report()` 里正文以 `#EXTM3U` 开头就认（哪怕地址没后缀）；没正文时仍按后缀认，不会把所有请求都报上来；`type` 也按正文认（清单正文 → `m3u8`，不然 HLS 下载路径走不对）。Node 验过：无后缀+清单正文 → m3u8，无后缀+无正文 → 不报，`.m3u8`+无正文 → m3u8，普通图片 → 不报。

## 3.1.80-r72（r71 点的链接还是没报上来：只听 click 会漏）

用户反馈（12:32）：装的就是 r71，谷歌搜结果还是被拦。Node 验过 r71 的逻辑是对的——`redirectorTarget` 能从 `/url?q=` 里解出 pornhub.com，`sameUrl` 也对得上。所以问题不在比对，在上报：点的链接根本没报到原生。

根因：谷歌这类站移动端常在 `touchend` / `mousedown` 就跳走，`click` 还没派发页面就走了，只听 `click` 会漏报。

改法（`BrowserLite.ets`，`injectTopInset` 里的链接监听）：`click` + `touchend` + `mousedown` 三个事件都听，谁先摸到 `<a>` 谁报（原生只记最近一次，重复报无害）。`window.__onedmLinkClick` 守卫不变。

## 3.1.80-r71（谷歌搜 Pornhub 点结果还是被拦：点的链接本身就是跳转器）

用户反馈（截图 12:22）：谷歌搜 pornhub，点结果还是被拦，提示“已拦截跳转到 www.pornhub.com”。r68 的放行没起作用。

根因：谷歌搜索结果的链接本身就是跳转器（`/url?q=目标地址`）。点的时候 JS 报的是跳转器地址，拦的时候导航目标已经是最终地址（pornhub.com），拿跳转器地址和最终地址对，对不上就误拦。而且 `redirectorTarget` 的参数表里没有谷歌用的 `q`，解不出来。

改法（`UrlUtils.ets` + `BrowserLite.ets`）：`redirectorTarget` 的参数表加 `q`（只认值是 `http(s)` 开头的，搜索框的 `q=关键词` 不受影响）。`onLoadIntercept` 里对点的链接也先解一层跳转器再对：点的 `href` 是跳转器就解出它包的最终地址，拿最终地址和导航目标对，对上就放行。

## 3.1.80-r70（ATID-539 只下到 893.6 KB 预览：没清单正文的地址时长算 0，预览赢了正片）

用户反馈（截图 12:01）：ATID-539 下完了但只有 893.6 KB，不是正片；另：点播放一直缓冲。

根因：`grabVideoScore` 按清单正文里的 `#EXTINF` 算时长。`<video>` 标签 / 静态抓取拿到的 m3u8 地址没有 `playlistText`，时长算 0；地址里又不带 `master` / `index.m3u8`，拿不到 1 小时兜底，分数只有 500。几秒的预览是播放器经 XHR/fetch 拉的、有清单正文、有时长，直接 1 万多分，预览赢了正片。`Grabber.grab` 只抓 HTML 链接，不拉清单正文。

改法（`Grabber.ets` + `BrowserLite.ets`）：`grabCurrentPage` 里比时长之前，先把没正文的 m3u8 清单拉回来——并行拉、4 秒封顶，拉不到（403/超时）就保持空正文、不堵住抓取。每条链接按自己的 CDN 域取 Cookie，再和页面主域的合并（`Grabber.mergeCookies` 改公开），带 Referer/UA/`Accept`/Sec-Fetch 去拉；拉回来的正文是 `#EXTM3U` 开头才填进去。拉完再比，正片 2 小时就赢了预览。

点播放一直缓冲：和下载不到正片是同一个根——正片的流地址没加载出来，播放器一直在等，嗅探也拿不到正片清单。这版抓取时自己去拉清单比时长，不依赖播放器先播起来。装完先验下载：ATID-539 回浏览器刷新、点放大镜重新抓，下出来的应该是几百 MB 以上的正片，不再是 893.6 KB。如果播放还是一直缓冲，换个视频试试（可能是这条的 CDN 节点问题），告诉我。

## 3.1.80-r69（ATID-539 还是 403：下载器缺浏览器味儿的头）

用户反馈（截图 11:37）：ATID-539 还是失败 HLS 流 HTTP 403，“还是会拦截而且还是下载不了”。

根因：嗅探只抓得到页面 JS 显式设的头，浏览器自动加的头（`Accept`、`Sec-Fetch-*`）抓不到；下载器发过去的头比浏览器少一截。MissAV 的 CDN 比 Pornhub 严，缺这些就像机器人，直接 403。r66 的 Cookie、r67 的 UA 都补上了，但头还是不全。

改法（`HttpClient.ets` + `BrowserLite.ets`）：
- 默认头补 `Accept: */*`（浏览器拉媒体一定带，不带会被当成非浏览器客户端）；去掉 `Cache-Control: no-cache`（浏览器拉媒体不发这个，显眼；下载地址都是带签名的唯一地址，不怕缓存）。
- `buildDownloadHeaders` 补 `Sec-Fetch-Dest: empty` / `Sec-Fetch-Mode: cors` / `Sec-Fetch-Site: cross-site`（浏览器 fetch/XHR 拉媒体时带的，播放器拉流是跨站 CORS）。
- UA 再加一道兜底：嗅探脚本开头直接报一次 `navigator.userAgent`（新增 `JsBridge.onUserAgent`），防 `onPageEnd` 的 `runJavaScript` 万一抓不到。

## 3.1.80-r68（搜出来的结果点了也被拦：跨站拦截分不清用户点的链接和广告跳转）

用户反馈（截图 10:31）：谷歌搜“百度”，点搜索结果也被拦，提示“已拦截跳转到 www.baidu.com”。

根因：r62/r63 的 `onLoadIntercept` 只认两类放行——应用自己 `loadUrl`（500ms 内）、同站导航；用户点的跨站链接（搜索结果、站内外链）既不是应用发起、又跨站，一律当广告跳转拦掉。`onLoadIntercept` 的事件里没有“用户触发”标记，分不出来。

改法（`UrlUtils.ets` + `BrowserLite.ets`）：JS 监听点的链接——`injectTopInset` 里加 `document.addEventListener('click', …, true)`，点到 `<a>` 就把 `href` 经 `JSInterface.onLinkClick` 报给原生（`JsBridge` 加 `linkClickHandler`，记 `lastLinkClickHref` / `lastLinkClickAt`）。`onLoadIntercept` 里跨站拦之前先对一下：5 秒内点的链接，导航目标（跳转器就解出最终地址）与点的 `href` 对上（新增 `sameUrl`，忽略末尾 `/`）就放行；对不上才是广告跳转，照旧拦。JS 的 `click` 先于导航触发，桥调用排在拦截回调前面，到拦截时点击记录已经在了。点播放跳广告站不受影响：点的是播放按钮不是链接，没有点击记录，照旧拦。

## 3.1.80-r60（只抓取时间最长的那个媒体文件）

用户反馈：抓取结果里不要一堆短片、变体和分片，只抓时间最长的那个媒体文件。

改法（`BrowserLite.ets`，三处入口同一条规则）：
- 先踢掉 HLS 初始化分片：`init-*.mp4` / `init.mp4` 是 fMP4 清单的初始化分片（只含编码器信息，几 KB），不是能播的视频，不进列表。新 helper `isHlsInitSegment`（文件名以 `init-` / `init.` 开头或恰好是 `init`）。
- 有视频时只留得分最高的那一条（主清单 = 正在播的、时间最长的主视频）：`grabCurrentPage` 组装结果时，`ordered` 不再是全部视频 + 非视频，只剩 `[bestVideos[0]]`；`startGrab` 快填时同样只留得分最高的嗅探视频；弹窗开着时嗅探到新视频，分低的（短片、变体）不加，分更高的替换掉现有视频而不是再加一条，非视频媒体也不再往里加。
- 没视频时保持原样（全列出来、全勾），不受影响。

## 3.1.80-r59（抓取结果里主视频认不出名字、★ 主视频标在 30 秒短片上）

用户反馈（两张截图）：正在播的 8 分 22 秒主视频不是 ★ 主视频，而且没识别到名字；另外两个只有 30 秒的短篇倒是识别出名字，但那两个不是要下载的。

根因（两处）：
- 名字：主视频是 HLS 流，抓出来叫 `master.ts` / `index-v1-a1.ts`。`isGenericMediaName` 只认格式/清晰度/码率/纯数字/`fb` 这些词，`master`、`index`、`v1`、`a1` 这些 HLS 清单/分片词不在里面，所以这两个名字没被换成标题兜底，一直显示 `master.ts`、`index-v1-a1.ts`，主视频认不出名字。反倒是 30 秒短片的 MP4 文件名是哈希/通用名，走兜底拿到了页面标题，看起来像主视频。
- ★ 主视频标错：`grabVideoScore` 只认 `'master.m3u8'` 整个子串才给 10 万分，`master_720p.m3u8`、`master-720.m3u8` 这种带清晰度后缀的主清单拿不到分，就被短片 MP4 挤到后面，★ 主视频标到短片上。

改法：
- `UrlUtils.isGenericMediaName`：通用词里加 HLS 清单/分片词（master / index / playlist / chunk / chunks / seg / segment / segments / media）与变体号（`v1` / `v2` / `a1` / `a2`，`^[va]\d+$`）。这样 `master.ts`、`index-v1-a1.ts`、`index.m3u8`、`playlist.ts` 都会走标题兜底（标题 + 清晰度 + 4 位短码），主视频的 HLS 项显示标题。Node 按同样逻辑验过：真标题（如 `【個人撮影】…`、`myvideo_2024.mp4`）不受影响，仍保留原名。
- `BrowserLite.grabVideoScore`：主清单放宽成正则——`master` 开头的 `.m3u8`/`.mpd` 文件名（`master.m3u8`、`master_720p.m3u8`、`master-720.m3u8`）与恰好叫 `index.m3u8` 的主清单都给 10 万分；`index-v1-a1.m3u8` 是变体清单不算。Node 验过：变体与短片 MP4 不加分。主清单排第一，★ 主视频与默认勾选就落在主视频上。

## 3.1.80-r58（长按删除后文件管理器里文件还在）

用户反馈：长按删除下载的文件，系统文件管理器里面文件还在，没有删除。

根因（`DownloadEngine.deleteTask`）：默认下载位置是沙箱（文件管理器看不到），用户点过“导出”后公共目录里会多一份同名副本；以前删任务只删了下载本体（`task.filePath`），导出的副本就留在文件管理器里，看起来像“删了文件还在”。另外以前 `unlinkSync` 失败是静默吞掉的，删没删掉用户也不知道。

改法（`DownloadEngine.ets`）：
- 删任务时本体 + 公共目录里的导出副本一起删：`task.filePath`、公共目录里同名文件、还有导出时优先导的转码后 MP4（原文件是 .ts 这类时公共目录里留的是同名 .mp4）。三个都是“存在才删”，路径和本体相同的不重复删。
- 新 helper `deleteFileIfExists`：先判存在再删，删失败记一条警告（以前是静默吞掉）。

## 3.1.80-r57（下载设置里两个步进器并成一排）

用户反馈（一张设置页截图）：“这两个调整成一排”。

改法（`Settings.ets`，下载组）：「单任务并行线程数」和「同时下载任务数」原来是上下叠着的两组（标题 + −/数字/+ 各占一行），现在各包进一个 `Column`（`layoutWeight(1)`，左右均分），两个 `Column` 并进一个 `Row({ space: 16 })`，标题和按钮都左对齐。数字两边的留白从 16 收成 8（个位数用不着那么宽，免得一排挤不下）。下面的说明文字（“超出‘同时下载任务数’的任务会排队……”）和三个开关不动。−/+ 的逻辑、上下限（线程 1–8、任务 1–5）都没动。

## 3.1.80-r48（顶部抖动：滚动方向加死区）

用户反馈（视频 23:13，搜 pornhub 下滑时）：顶部有抖动。

原因：`Web.onScroll` 里滚动方向是拿当前 `yOffset` 跟上一次 `yOffset` 直接比大小，没有死区。滚动时 y 会有微小回弹/舍入波动（哪怕 0.1vp），方向就翻一次；标题栏是靠 `@State` 布尔 + 250ms 高度动画显隐的，布尔反复翻转，高度动画被反复打断重播，顶上就一跳一跳的。底部栏同一套方向判断，也受影响。另外 `y` 不变时（视口变化引起的一次 onScroll）旧逻辑会当成“向上滚”，也会把标题栏弹回来。

改法（只改 `entry/src/main/ets/pages/BrowserLite.ets`）：方向改成锚点 + 8vp 死区——记一个方向锚点（当前方向确立时的 y），只有朝反方向滚出 8vp 以上才改认方向；同方向继续滚时锚点跟进。`lastScrollY` 删掉，换成 `scrollDirAnchorY` + `scrollDirDown`。阈值不变（下滑超 100vp 藏、上滑现），底部栏与标题栏共用同一个方向判断。谷歌自己的顶栏（logo 行）下滑时收起是谷歌页面的行为，不是抖动，没动它。
