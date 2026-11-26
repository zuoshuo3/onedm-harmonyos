/**
 * FFmpeg NAPI 桥接的 ArkTS 侧声明（与 entry/src/main/cpp/napi_init.cpp 对应）。
 * 两个函数都是异步的，返回 Promise；失败时 reject 一个 Error（message 是 FFmpeg 的错误文本）。
 */
export const remux: (input: string, output: string) => Promise<void>;
export const merge: (video: string, audio: string, output: string) => Promise<void>;
/** r247：Aria2 下载单个文件；r253：可选第 6 个参数 onProgress，下载进行中约每 200ms 报一次（已下载字节、总字节，总字节未知为 0）。 */
export const downloadAria2: (url: string, outPath: string, headers: string, range: string,
  options: string, onProgress?: (completed: number, total: number) => void) => Promise<void>;
