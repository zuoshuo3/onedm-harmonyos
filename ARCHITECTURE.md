# OneDM Lite 架构说明（3.1.80）

## 1. 分层

```
pages (ArkUI)  ──调用──▶  services (能力/持久化)  ──调用──▶  utils (无状态工具)
     ▲                        │
     └──── 事件回调 ◀─────────┘   (progress / status / remove 三类监听)
```

- **页面不直接访问数据库**，只通过 `DownloadEngine` 单例与各 `*Store` 单例。
- **`DownloadEngine` 不依赖页面**：所有 UI 更新通过监听器回调（`ProgressEvent` / 任务快照）。
  因此后台通知、定时任务、外部分享链接都能直接驱动引擎。
- `getAllTasks()` / `getTask()` 返回**副本（clone）**，页面改字段不会污染引擎内部状态（3.1.80 起）。

## 2. 下载引擎

### 2.1 任务状态机

```
QUEUED ──(有空位)──▶ DOWNLOADING ──完成──▶ COMPLETED
   │                    │  ▲
   │                    │  └──(retry)── FAILED
   └──(用户暂停)──▶ PAUSED ◀──(暂停标志)──┘
                     │
                     └──(取消/删除)──▶ CANCELED / 移除
```

- `QUEUED` 在 3.1.80 之前是个“摆设”（`startTask` 无条件开跑）。现在它表示**真的在排队**：
  `acquireSlot()` 在 `activeCount >= maxParallelTasks` 时阻塞等待，`releaseSlot()` 唤醒下一个。
- 暂停/取消用**标志位**而不是强杀：正在跑的分段写完当前块后看到标志才停；
  收尾统一在 `startTask` 尾部判定（`pauseFlags` → PAUSED，否则 COMPLETED）。

### 2.2 分段下载的正确性约束（3.1.80 重点）

| 约束 | 实现位置 |
|---|---|
| 分段请求必须返回 206 | `HttpClient.fetchRange`：带 `If-Range` 却回 200 → `REMOTE_CHANGED`（整任务重下）；没带才 → `RANGE_UNSUPPORTED`（降级单次） |
| `Content-Range` 起点必须等于请求起点 | 同上 |
| 返回字节数必须等于区间长度 | 同上（`SHORT_READ`） |
| 写盘前再校验一次长度 | `DownloadEngine.downloadSegment` |
| 完成前校验磁盘文件大小 == totalSize | `DownloadEngine.runSegmented` 收尾 |
| 续传带 `If-Range`，远端变了整任务重下 | `etag`/`lastModified` → `resetForFullRestart`；`Content-Range` 总大小与声明不符同样抛 `REMOTE_CHANGED` |
| 服务器不支持 Range | 自动降级为单次整文件下载（并保留失败原因） |

一个 worker 抛错不会立刻中断其它 worker：错误先收集到数组，等所有 worker 退出后再统一抛出，
避免“标了失败但还有线程在写盘”。

## 3. 数据模型

`DownloadTaskInfo`（`models/DownloadTask.ets`）关键字段：

- 身份：`id / url / fileName / filePath / createdAt`
- 进度：`totalSize / downloadedSize / speed / status / failCount / errorMessage`
- 续传与一致性：`etag / lastModified`、`segments: SegmentInfo[]`
- 相机身份（1DM 做法）：`referer / cookies / additionalHeaders / playlistText`
- HLS：`isM3u8 / isM3u8Encrypted / hlsDoneSegments（已完成分片）/ hlsPlaylistKey（清单指纹）/ hlsBytesDone（真实落盘字节）`
- 转码：`transcodeError`
- 运行时：`playlistLoaded`（表示清单正文是否已从库里加载）

数据库（`relationalStore`，`onedm_lite.db`）：

```
downloads(id PK, url, file_name, file_path, total_size, downloaded_size, status, speed,
          created_at, error_message, is_m3u8, is_m3u8_encrypted, m3u8_key_hex, m3u8_iv_hex,
          fail_count, referer, cookies, additional_headers, playlist_text,
          transcode_error, etag, last_modified)
segments(task_id, seg_index, start_pos, end_pos, downloaded, status, fail_count,
         PRIMARY KEY(task_id, seg_index))            -- 另有 idx_segments_task 索引
```

- 老库升级靠 `ALTER TABLE ADD COLUMN` 逐列尝试（失败即“已存在”）；
- 列表查询走 `TASK_COLUMNS_LITE`（不含 `playlist_text`）：清单正文可能几百 KB/条，
  启动时全读会白吃几十 MB 内存；HLS 任务启动前用 `getTaskById` 单独补读。
- 分段写入用事务批量提交。

## 4. HLS 下载

```
清单来源：优先 task.playlistText（浏览器嗅探时抓到的正文，最不容易 403）
        └ 没有则重新拉
解析：主列表 → 选 BANDWIDTH 最高变体；媒体列表 → EXTINF + EXT-X-KEY
并发：每批 min(maxThreads*2, 8) 个分片 Promise.all
解密：AES-128-CBC（IV 取 KEY 标签，缺省用 mediaSequence+index 大端 16 字节）
合并：按顺序写盘；续传时校验清单指纹 → 截断到 hlsBytesDone → APPEND 续写
```

支持：fMP4（`#EXT-X-MAP` 初始化分片先写文件头）、AES-128。
不支持项一律**抛错**：媒体分片上的 `#EXT-X-BYTERANGE`、`SAMPLE-AES`/AES-256、
清单不是 `#EXTM3U`（被 CDN 换成 HTML 错误页时能立刻看出来）。

## 5. 限速

`SpeedLimiter` 是全局令牌桶：`nextAt[key]` 记录该桶“下一个可用时间”，
本次要消耗 `bytes/limit` 秒额度。全局限速共用一个桶（多任务共享额度），
按站点限速按域名各一个桶。引擎在限速开启时会缩小分段粒度（约 3 秒额度，最小 256 KB），
让等待平滑、暂停更快生效。

## 6. 浏览器与嗅探

- `Web` 组件 + `javaScriptProxy`（`JSInterface.onMediaFound / onLoginForm / onPageThemeDetected`）。
- 注入脚本三件套：`SNIFF_SCRIPT`（hook XHR/fetch + 扫 video）、`PASSWORD_SCRIPT`（表单提交）、
  `injectTopInset`（顶部安全区 + 固定页头位移 + 页面深浅检测）。
- **注入脚本最小化（r21 起）**：`injectTopInset` 只做一件事——给 `body` 加 `padding-top` 做顶部避让，
  且**输入框聚焦期间 padding 归零**；不再注入 `html{width:100vw}`、不再改写站点 viewport meta、
  不再对 fixed/sticky 元素做 translate。历史教训：对页面布局动得越多，站点自绘的整屏浮层
  （搜索框、图片预览）越容易错位。
- **性能约束**：`injectTopInset` 里两处全 DOM `getComputedStyle` 循环已加护栏——
  节点数 > 3000 直接跳过，单次最多扫 1200 个；页头深浅检测只查
  `header/nav/[role=banner]` 等候选（最多 40 个），MutationObserver 防抖 250 ms。
- 错误可见性：`onErrorReceive / onHttpErrorReceive / onSslErrorEventReceive / onRenderExited`
  都有处理（之前是白屏无提示；证书错误一律拒绝，不提供“继续访问”）。
- **命中测试（重要）**：底部栏、快捷条是根 `Stack` 的直接子节点并设 `HitTestMode.Default`，
  只在自己的矩形内挡住 Web；不要再用“整屏 Column + `HitTestMode.Transparent`”去包浮层——
  Transparent 不阻塞兄弟节点，会导致点底栏按钮时网页同时收到同一笔点击（点放大镜会连带
  触发网页自己的订阅/登录浮层）。根 Stack 用 `alignContent(Alignment.Bottom)` 让底栏贴底。
- **抓取结果**是应用内自绘覆盖层（`showGrabDialog` 单一状态），不是 `CustomDialog`：
  这样不会重复打开叠层，关闭路径统一为“侧滑/返回键 → `onBackPress` → `closeTopDialog`”或点遮罩空白。
- **错误提示只针对主文档**：`onErrorReceive / onHttpErrorReceive` 都先判 `request.isMainFrame()`，
  子资源失败只写日志。不做这个判断的话，广告/埋点请求失败会让页面一直弹 `ERR_FAILED`。
- **抓取先开窗后加载**：`startGrab()` 立即打开覆盖层并填入已嗅探到的媒体，`Grabber.grab` 后台跑、
  8 秒上限（`Promise.race`），结果回来再刷新列表；`grabHint` 负责显示“抓取中/没抓到/失败原因”。
- **弹窗材质**：全部走 API 26 的沉浸光感。
  - 应用级：`module.json5` 的 `metadata.ohos.arkui.UIMaterial.state = enable`（Dialog/Toast/菜单自动带）；
  - 组件级：`.systemMaterial(Theme.material())`（`Theme.material()` 里用 `isImmersiveMaterialSupported()` 判断、
    缓存 `ImmersiveMaterial(THICK, interactive, lightEffect, applyShadow)`，不支持时返回 `undefined`）；
  - `CustomDialogControllerOptions.systemMaterial` 同理（浏览器那 5 个弹窗）；
  - `Theme.glass()` + `BlurStyle.COMPONENT_THICK` 只是低算力/旧系统的兜底：材质生效时系统会把
    `backgroundColor` 置透明、`borderWidth` 置无边框。HDS 组件走 `hdsMaterial`，两套枚举不可混用。
  - **按钮**：全部 `Button` 也在属性链尾挂了 `.systemMaterial(...)`；强调色按钮用
    `Theme.material(Theme.accent())`（`materialColor` 上色），其余用 `Theme.material()`。
    新增按钮时记得照这个样子补一行，否则会和其它按钮长得不一样。
  - **强度**：`SettingsStore.materialStrength`（thin/regular/thick/ultra）→ `Theme.styleOf()`；
    材质实例按 `强度|色调` 缓存，切换时 `Theme.clearMaterialCache()` 并广播主题变化。
    设置页有一行 `Theme.materialDiagnostic()` 显示「是否生效 / 设备档位 / 当前强度」。

- **功耗约束（别改回去）**：
  - `injectTopInset` 的 MutationObserver 只观察 `childList`（不观察 `style/class`），且 8 秒后 disconnect；
  - 嗅探的 `setInterval(scanVideos, …)` 是 5 秒且 `document.hidden` 时跳过；
  - 引擎 `emitProgress` 节流 1000 ms；通知节流 2000 ms；
  - HLS 分片并发 = 设置里的 `maxThreads`（不再 ×2）；
  - 自动转码默认关闭（重新编码满载 CPU），码率 2 Mbps。

## 7. 存储与公共目录

- 默认写应用沙箱 `filesDir/downloads`（无需授权）。
- 手机写系统“下载”：`DocumentViewPicker` DOWNLOAD 模式拿目录 URI →
  `fileShare.persistPermission` → 重启后 `activatePermission` 激活 → 按路径直接读写。
- 平板 / 2in1：`Environment.getUserDownloadDir()` + `READ_WRITE_DOWNLOAD_DIRECTORY`。

## 8. 后台与通知

- `backgroundTaskManager.startBackgroundRunning(DATA_TRANSFER)`：有活动任务时申请，结束时释放；
  申请失败会 toast（不再静默）。
- `DownloadNotifier` 使用 `notificationManager`，显式 `slotType = SERVICE_INFORMATION`；
  `EntryAbility` 启动后调用 `ensureEnabled()` 申请通知授权，发布失败只记一次日志。

## 9. 启动页（StartWindow）

- `color.json` 的 `start_window_background = #FFFFFF`；启动页图标用专用小图 `media/start_icon.png`（256×256、圆角）。
- `module.json5` 同时配了简易字段（`startWindowIcon/startWindowBackground`，兼容旧系统）与
  **增强启动页** `"startWindow": "$profile:start_window"`（API 19+ 生效，优先级更高）：
  `start_window.json` 里只有 `startWindowAppIcon` + `startWindowBackgroundColor`。
- 启动耗时优化：`onWindowStageCreate` 里 `loadContent` **之前**只初始化
  `SettingsStore / DownloadEngine / PublicDownloadDir`；其余 store 在 `initDeferred()` 里首帧后异步初始化。
  新增 store 时按这个规则放：首页首屏要用的放前面，其他的放 `initDeferred`。
