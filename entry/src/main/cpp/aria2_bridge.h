/**
 * Aria2 下载桥接（C++，无 NAPI 依赖）
 * 用 libaria2（静态链入）下载单个文件。跑在 NAPI 后台线程里，同步阻塞直到完成。
 *
 * 配置照搬用户实测能下通的那套（奇妙下载截图，2026-11-24）：
 * User-Agent: Transmission/2.94，单任务 16 线程，最小分片 20MB，
 * 单服务器最大连接 16，断点续传开，连接/下载超时 60s，最大重试 5 次，
 * 文件预分配 none，磁盘缓存 16MB。
 * r253：会话选项由 ArkTS 侧按设置现拼后传进来（options 参数），不再写死在 C++ 里；
 * 传空串时用下面这套默认值。check-certificate 仍在 C++ 里硬编码 false，不接受传入值。
 *
 * 注意：aria2::libraryInit 是进程级全局状态（Platform 单例 + OpenSSL provider），
 * r250 起进程内只初始化一次、不再每轮调 libraryDeinit——每轮都 init→deinit→再 init
 * 会在第二次调用时把进程直接搞死在 native 层（r249 日志 15:15:39 第二次 Aria2 调用无返回）。
 * 同一时间只能有一个会话在跑，这里用全局互斥锁串行化所有下载
 * （HLS 分片会因此串行下——单文件内部仍是 16 线程分段，速度不受大影响）。
 */
#ifndef ARIA2_BRIDGE_H
#define ARIA2_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * 下载进度回调（r253 补修下载进度实时化）：completed 已下载字节，
 * total 总字节（未知为 0），userData 透传。由 aria2 的工作线程调用，
 * 只做排队/上报，不阻塞、不调回 aria2。
 */
typedef void (*Aria2ProgressCallback)(int64_t completed, int64_t total, void *userData);

/**
 * 用 Aria2 下载一个 URL 到 outPath。
 * url：下载地址；outPath：完整输出路径（父目录须已存在）；
 * headers：请求头串，"Key: Value\r\n..."，空串表示不带头；
 * range："" 表示整文件，否则 "start-end"（如 "0-1023"），会转成 Range 请求头；
 * options：会话选项串，"key=value\n..."（如 "split=16\nmin-split-size=20M"），
 * 空串表示用默认配置；check-certificate 不接受传入值，固定 false。
 * progressCb：进度回调（可空），下载进行中约每 200ms 报一次（已下载、总字节）；
 * progressUserData：回调透传指针。
 * 成功返回 0；失败返回 <0 并写 errbuf。
 */
int aria2_download(const char *url, const char *outPath, const char *headers,
                   const char *range, const char *options,
                   Aria2ProgressCallback progressCb, void *progressUserData,
                   char *errbuf, size_t errbuf_size);

#ifdef __cplusplus
}
#endif

#endif
