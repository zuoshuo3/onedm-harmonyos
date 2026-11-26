/**
 * FFmpeg NAPI 桥接：把重封装/合并暴露给 ArkTS。
 * 两个函数都是异步的（napi_create_async_work，后台线程跑 FFmpeg，完成后 resolve/reject Promise），
 * 不会卡 ArkTS 主线程。进度不需要 NAPI 回调：ArkTS 侧沿用现成的输出文件大小轮询。
 *
 * 模块名必须是 "entry"：和 CMake 产物 libentry.so 对应，ArkTS 侧 import 'libentry.so'。
 */
#include <napi/native_api.h>
#include <string>
#include <cstring>

#include "ffmpeg_bridge.h"
#include "aria2_bridge.h"

namespace {

struct AsyncCtx {
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
  std::string input;
  std::string input2; // merge 时的第二路（音频）
  std::string output;
  std::string headers; // r228：downloadHls 的请求头（"Key: Value\r\n..."）
  std::string range; // r247：Aria2 的 Range（"" 或 "start-end"）
  std::string options; // r253：Aria2 的会话选项（"key=value\n..."，按设置现拼）
  // r253：Aria2 下载进度回调（线程安全函数，工作线程调、JS 线程执行）；没传回调时为空。
  napi_threadsafe_function progressTsfn = nullptr;
  bool is_merge = false;
  bool is_hls = false; // r228：FFmpeg 直接拉 HLS
  bool is_aria2 = false; // r247：Aria2 下载单个文件
  int result = 0;
  char errbuf[512] = {0};
};

// r253：Aria2 进度回调在工作线程上报的数据（已下载字节、总字节，总字节未知为 0）。
struct Aria2ProgressData {
  int64_t completed;
  int64_t total;
};

// r253：在 JS 线程执行进度回调（tsfn 的 call_js）：把字节数调回 ArkTS 传进来的
// 回调函数。data 是 Aria2ProgressData*（本函数内释放）；回调里抛错也不影响下载。
void ProgressCallJs(napi_env env, napi_value jsCallback, void * /*context*/, void *data) {
  Aria2ProgressData *p = static_cast<Aria2ProgressData *>(data);
  if (p && jsCallback) {
    napi_value argv[2] = {nullptr, nullptr};
    napi_create_double(env, static_cast<double>(p->completed), &argv[0]);
    napi_create_double(env, static_cast<double>(p->total), &argv[1]);
    napi_value global = nullptr;
    napi_get_global(env, &global);
    napi_value result = nullptr;
    napi_call_function(env, global, jsCallback, 2, argv, &result);
  }
  delete p;
}

// r253：aria2_download 的进度回调（工作线程调用）：把字节数排进 tsfn 队列，
// 非阻塞——JS 线程忙、队列满时丢掉这条进度，不阻塞下载线程。
void Aria2ProgressBridge(int64_t completed, int64_t total, void *userData) {
  napi_threadsafe_function tsfn = static_cast<napi_threadsafe_function>(userData);
  if (!tsfn) {
    return;
  }
  Aria2ProgressData *p = new Aria2ProgressData{completed, total};
  if (napi_call_threadsafe_function(tsfn, p, napi_tsfn_nonblocking) != napi_ok) {
    delete p;
  }
}

bool GetStringArg(napi_env env, napi_value value, std::string &out) {
  size_t len = 0;
  napi_status st = napi_get_value_string_utf8(env, value, nullptr, 0, &len);
  if (st != napi_ok) {
    return false;
  }
  out.resize(len);
  // 用 &out[0] 而不用 out.data()：C++17 之前 data() 只返回 const char*，
  // 传给 napi_get_value_string_utf8（要 char*）会报 no matching function。
  st = napi_get_value_string_utf8(env, value, &out[0], len + 1, &len);
  if (st != napi_ok) {
    return false;
  }
  out.resize(len);
  return true;
}

napi_value MakeError(napi_env env, const char *msg) {
  napi_value message = nullptr;
  napi_value error = nullptr;
  napi_create_string_utf8(env, msg, NAPI_AUTO_LENGTH, &message);
  napi_create_error(env, nullptr, message, &error);
  return error;
}

void ExecuteWork(napi_env /*env*/, void *data) {
  AsyncCtx *ctx = static_cast<AsyncCtx *>(data);
  if (ctx->is_aria2) {
    // r247：Aria2 下载单个文件到 output（input 是 URL，headers 是请求头，range 可空）；
    // r253：options 是按设置现拼的会话选项串（空串用默认配置）；
    // progressTsfn 为空时不报进度（调 downloadAria2 没传回调的情况）。
    ctx->result = aria2_download(ctx->input.c_str(), ctx->output.c_str(),
                                 ctx->headers.c_str(), ctx->range.c_str(),
                                 ctx->options.c_str(),
                                 ctx->progressTsfn ? Aria2ProgressBridge : nullptr,
                                 ctx->progressTsfn,
                                 ctx->errbuf, sizeof(ctx->errbuf));
  } else if (ctx->is_hls) {
    // r228：FFmpeg 直接拉 HLS（HTTPS）并转 MP4
    ctx->result = ffmpeg_download_hls(ctx->input.c_str(), ctx->output.c_str(),
                                      ctx->headers.c_str(), ctx->errbuf, sizeof(ctx->errbuf));
  } else if (ctx->is_merge) {
    ctx->result = ffmpeg_merge(ctx->input.c_str(), ctx->input2.c_str(),
                               ctx->output.c_str(), ctx->errbuf, sizeof(ctx->errbuf));
  } else {
    ctx->result = ffmpeg_remux(ctx->input.c_str(), ctx->output.c_str(),
                               ctx->errbuf, sizeof(ctx->errbuf));
  }
}

void CompleteWork(napi_env env, napi_status /*status*/, void *data) {
  AsyncCtx *ctx = static_cast<AsyncCtx *>(data);
  if (ctx->result == 0) {
    napi_value undefined = nullptr;
    napi_get_undefined(env, &undefined);
    napi_resolve_deferred(env, ctx->deferred, undefined);
  } else {
    const char *msg = ctx->errbuf[0] ? ctx->errbuf
        : (ctx->is_aria2 ? "Aria2 下载失败" : "FFmpeg 操作失败");
    napi_reject_deferred(env, ctx->deferred, MakeError(env, msg));
  }
  // r253：下载已结束（成功/失败都一样），释放进度回调：排队的进度一律丢弃，
  // 失败/取消/暂停后不再触发，不留僵尸回调。在 JS 线程释放，避免工作线程
  // 与正在执行的进度回调抢 tsfn 的析构。
  if (ctx->progressTsfn) {
    napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    ctx->progressTsfn = nullptr;
  }
  napi_delete_async_work(env, ctx->work);
  delete ctx;
}

napi_value StartAsync(napi_env env, napi_callback_info info, bool is_merge, bool is_hls = false) {
  // remux 2 个参数（input, output）；merge 3 个（video, audio, output）；
  // r228 downloadHls 3 个（url, output, headers）
  size_t argc = (is_merge || is_hls) ? 3 : 2;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  napi_value this_arg = nullptr;
  if (napi_get_cb_info(env, info, &argc, args, &this_arg, nullptr) != napi_ok) {
    return nullptr;
  }
  size_t need = (is_merge || is_hls) ? 3 : 2;
  if (argc < need) {
    napi_throw_type_error(env, nullptr, is_hls
        ? "downloadHls(url, output, headers) 需要 3 个字符串参数"
        : (is_merge
          ? "merge(video, audio, output) 需要 3 个字符串参数"
          : "remux(input, output) 需要 2 个字符串参数"));
    return nullptr;
  }
  AsyncCtx *ctx = new AsyncCtx();
  ctx->is_merge = is_merge;
  ctx->is_hls = is_hls;
  // 参数顺序：remux(input, output)；merge(video, audio, output)；
  // r228 downloadHls(url, output, headers)——output 在 args[1]，headers 在 args[2]
  if (!GetStringArg(env, args[0], ctx->input) ||
      (is_merge && !GetStringArg(env, args[1], ctx->input2)) ||
      !GetStringArg(env, args[is_merge ? 2 : 1], ctx->output) ||
      (is_hls && !GetStringArg(env, args[2], ctx->headers))) {
    delete ctx;
    napi_throw_type_error(env, nullptr, "参数必须是字符串");
    return nullptr;
  }

  napi_value promise = nullptr;
  if (napi_create_promise(env, &ctx->deferred, &promise) != napi_ok) {
    delete ctx;
    return nullptr;
  }
  napi_value resource_name = nullptr;
  napi_create_string_utf8(env, is_hls ? "ffmpegDownloadHls" : (is_merge ? "ffmpegMerge" : "ffmpegRemux"),
                          NAPI_AUTO_LENGTH, &resource_name);
  if (napi_create_async_work(env, nullptr, resource_name, ExecuteWork, CompleteWork,
                             static_cast<void *>(ctx), &ctx->work) != napi_ok) {
    delete ctx;
    return nullptr;
  }
  if (napi_queue_async_work(env, ctx->work) != napi_ok) {
    napi_delete_async_work(env, ctx->work);
    delete ctx;
    return nullptr;
  }
  return promise;
}

napi_value Remux(napi_env env, napi_callback_info info) {
  return StartAsync(env, info, false);
}

napi_value Merge(napi_env env, napi_callback_info info) {
  return StartAsync(env, info, true);
}

/** r228：FFmpeg 直接拉 HLS（url, output, headers） */
napi_value DownloadHls(napi_env env, napi_callback_info info) {
  return StartAsync(env, info, false, true);
}

/** r247：Aria2 下载单个文件 downloadAria2(url, outPath, headers, range, options)，返回 Promise<void>。
 *  headers 是 "Key: Value\r\n..." 串；range 是 "" 或 "start-end"；
 *  r253：options 是 "key=value\n..." 的会话选项串（按设置现拼），空串用默认配置；
 *  r253：可选第 6 个参数 onProgress(completed, total)——下载进行中约每 200ms
 *  报一次已下载/总字节（total 未知为 0），不传则不报进度。 */
napi_value DownloadAria2(napi_env env, napi_callback_info info) {
  size_t argc = 6;
  napi_value args[6] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
  napi_value this_arg = nullptr;
  if (napi_get_cb_info(env, info, &argc, args, &this_arg, nullptr) != napi_ok) {
    return nullptr;
  }
  if (argc < 5) {
    napi_throw_type_error(env, nullptr,
        "downloadAria2(url, outPath, headers, range, options) 需要 5 个字符串参数");
    return nullptr;
  }
  AsyncCtx *ctx = new AsyncCtx();
  ctx->is_aria2 = true;
  if (!GetStringArg(env, args[0], ctx->input) ||
      !GetStringArg(env, args[1], ctx->output) ||
      !GetStringArg(env, args[2], ctx->headers) ||
      !GetStringArg(env, args[3], ctx->range) ||
      !GetStringArg(env, args[4], ctx->options)) {
    delete ctx;
    napi_throw_type_error(env, nullptr, "参数必须是字符串");
    return nullptr;
  }
  // r253：可选进度回调（第 6 个参数，必须是函数才建 tsfn；没传/不是函数就不报进度）。
  if (argc >= 6 && args[5]) {
    napi_valuetype argType = napi_undefined;
    if (napi_typeof(env, args[5], &argType) == napi_ok && argType == napi_function) {
      napi_value resourceName = nullptr;
      napi_create_string_utf8(env, "aria2Progress", NAPI_AUTO_LENGTH, &resourceName);
      // 队列只留最新一条进度（maxQueueSize=1）：JS 线程忙时旧进度直接丢，
      // 进度只求最新值，不求每一条都送达。
      if (napi_create_threadsafe_function(env, args[5], nullptr, resourceName,
          1, 1, nullptr, nullptr, nullptr, ProgressCallJs,
          &ctx->progressTsfn) != napi_ok) {
        ctx->progressTsfn = nullptr;
      }
    }
  }

  napi_value promise = nullptr;
  if (napi_create_promise(env, &ctx->deferred, &promise) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    delete ctx;
    return nullptr;
  }
  napi_value resource_name = nullptr;
  napi_create_string_utf8(env, "aria2Download", NAPI_AUTO_LENGTH, &resource_name);
  if (napi_create_async_work(env, nullptr, resource_name, ExecuteWork, CompleteWork,
                             static_cast<void *>(ctx), &ctx->work) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    delete ctx;
    return nullptr;
  }
  if (napi_queue_async_work(env, ctx->work) != napi_ok) {
    if (ctx->progressTsfn) {
      napi_release_threadsafe_function(ctx->progressTsfn, napi_tsfn_abort);
    }
    napi_delete_async_work(env, ctx->work);
    delete ctx;
    return nullptr;
  }
  return promise;
}

/** r157：设置 native 里程碑追踪文件路径（同步调用，不返回 Promise）。 */
napi_value SetTracePath(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 1) {
    return nullptr;
  }
  std::string path;
  if (!GetStringArg(env, args[0], path)) {
    return nullptr;
  }
  ffmpeg_set_trace_path(path.c_str());
  napi_value undefined = nullptr;
  napi_get_undefined(env, &undefined);
  return undefined;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"remux", nullptr, Remux, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"merge", nullptr, Merge, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"downloadHls", nullptr, DownloadHls, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"downloadAria2", nullptr, DownloadAria2, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setTracePath", nullptr, SetTracePath, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

napi_module g_module = {
  .nm_version = 1,
  .nm_flags = 0,
  .nm_filename = nullptr,
  .nm_register_func = Init,
  .nm_modname = "entry",
  .nm_priv = nullptr,
  .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterEntryModule() {
  napi_module_register(&g_module);
}
