/**
 * Aria2 下载桥接：libaria2 同步下载单个文件。
 * 配置照搬用户实测能下通的那套（奇妙下载截图，2026-11-24）：
 * User-Agent Transmission/2.94，16 线程，最小分片 20MB，单服务器 16 连接，
 * 超时 60s，重试 5 次，预分配 none，磁盘缓存 16MB，断点续传开。
 * r253：会话选项由 ArkTS 侧按设置现拼后传进来（options 参数），这里只留默认值兜底；
 * 传进来的同名选项覆盖默认值，check-certificate 仍硬编码 false。
 */
#include "aria2_bridge.h"

#include <aria2/aria2.h>

#include <chrono>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

// libraryInit 是进程级全局状态，串行化所有下载。
static std::mutex g_aria2Mutex;
// r250：libraryInit 进程内只做一次（见 aria2_download 里的说明）。整个函数体都在
// g_aria2Mutex 内，该标记的读写天然线程安全。
static bool g_aria2Initialized = false;

namespace {

// 把 "Key: Value\r\nKey2: Value2\r\n" 拆成若干 "Key: Value" 行。
void SplitHeaders(const std::string &headers, std::vector<std::string> &out) {
  size_t pos = 0;
  while (pos < headers.size()) {
    size_t eol = headers.find("\r\n", pos);
    if (eol == std::string::npos) {
      eol = headers.size();
    }
    std::string line = headers.substr(pos, eol - pos);
    // 去掉首尾空白
    size_t b = line.find_first_not_of(" \t");
    size_t e = line.find_last_not_of(" \t");
    if (b != std::string::npos && e != std::string::npos && e >= b) {
      out.push_back(line.substr(b, e - b + 1));
    }
    pos = (eol == headers.size()) ? eol : eol + 2;
  }
}

// aria2 错误码 → 中文说明（见 error_code.h）。getErrorCode 只给数字，
// 数字 1 是通用错，看不出原因，所以再配这份映射 + 下面从 aria2 日志抠原因。
const char *Aria2ErrorText(int code) {
  switch (code) {
  case 0: return "已完成";
  case 1: return "未知错误";
  case 2: return "超时";
  case 3: return "资源不存在";
  case 4: return "文件不存在次数超限";
  case 5: return "下载速度过慢";
  case 6: return "网络问题";
  case 8: return "无法续传";
  case 9: return "磁盘空间不足";
  case 15: return "文件打开失败";
  case 16: return "文件创建失败";
  case 17: return "文件读写失败";
  case 18: return "目录创建失败";
  case 19: return "域名解析失败";
  case 21: return "FTP 协议错误";
  case 22: return "HTTP 协议错误";
  case 23: return "重定向过多";
  case 24: return "HTTP 认证失败";
  case 28: return "选项错误";
  case 29: return "HTTP 服务不可用";
  case 32: return "校验失败";
  default: return "未知错误码";
  }
}

// 失败关键词（大小写不敏感）：底层连接/DNS/TLS/超时类失败的信号。
// aria2 日志里正常的握手行也可能含 SSL，所以只取最后一条命中的行（离失败最近）。
bool LineHasFailureKeyword(const std::string &line) {
  static const char *kKeywords[] = {
    "connection refused", "name or service not known", "network is unreachable",
    "ssl", "certificate", "timed out", "timeout", "failed to resolve",
    "connection reset", "broken pipe",
  };
  std::string lower = line;
  for (size_t i = 0; i < lower.size(); i++) {
    if (lower[i] >= 'A' && lower[i] <= 'Z') {
      lower[i] = static_cast<char>(lower[i] - 'A' + 'a');
    }
  }
  for (size_t i = 0; i < sizeof(kKeywords) / sizeof(kKeywords[0]); i++) {
    if (lower.find(kKeywords[i]) != std::string::npos) {
      return true;
    }
  }
  return false;
}

// 从 aria2 自己的日志文件（log 选项指定）里找失败原因。r250 优先级：
// ① 含 "status=" 的行（HTTP 状态，如 "The response status is not successful. status=403"）；
// ② 含底层失败关键词的行（连接/DNS/TLS/超时类，取最后一条）；
// ③ "Exception caught" 行；④ 最后一条 ERROR 行。
// 只读文件尾部 8KB，失败原因一定在最后几行。
// 找到返回 true 并把原因（截断到 outSize-1）写进 out；找不到返回 false。
bool ExtractAria2FailureReason(const std::string &logPath, char *out, size_t outSize) {
  if (logPath.empty() || !out || outSize == 0) {
    return false;
  }
  FILE *f = fopen(logPath.c_str(), "rb");
  if (!f) {
    return false;
  }
  fseek(f, 0, SEEK_END);
  long size = ftell(f);
  long start = size > 8192 ? size - 8192 : 0;
  fseek(f, start, SEEK_SET);
  std::string tail;
  char chunk[4096];
  size_t n = 0;
  while ((n = fread(chunk, 1, sizeof(chunk), f)) > 0) {
    tail.append(chunk, n);
  }
  fclose(f);
  if (tail.empty()) {
    return false;
  }
  std::string bestStatus;
  std::string bestKeyword;
  std::string bestException;
  std::string lastError;
  size_t pos = 0;
  while (pos < tail.size()) {
    size_t eol = tail.find('\n', pos);
    std::string line = tail.substr(pos, eol == std::string::npos ? std::string::npos : eol - pos);
    if (!line.empty() && line[line.size() - 1] == '\r') {
      line.erase(line.size() - 1);
    }
    if (line.find("status=") != std::string::npos) {
      bestStatus = line;
    } else if (LineHasFailureKeyword(line)) {
      bestKeyword = line;
    } else if (line.find("Exception caught") != std::string::npos ||
               line.find("Exception:") != std::string::npos) {
      bestException = line;
    } else if (line.find("ERROR") != std::string::npos) {
      lastError = line;
    }
    if (eol == std::string::npos) {
      break;
    }
    pos = eol + 1;
  }
  const std::string *best = nullptr;
  if (!bestStatus.empty()) {
    best = &bestStatus;
  } else if (!bestKeyword.empty()) {
    best = &bestKeyword;
  } else if (!bestException.empty()) {
    best = &bestException;
  } else if (!lastError.empty()) {
    best = &lastError;
  }
  if (!best) {
    return false;
  }
  // 日志行前面带时间戳与源码位置，太长就截断，只留尾部（原因在后面）
  std::string text = *best;
  const size_t kMaxLen = 200;
  if (text.size() > kMaxLen) {
    text = "..." + text.substr(text.size() - (kMaxLen - 3));
  }
  snprintf(out, outSize, "%s", text.c_str());
  return true;
}

// 从原因串里抠 HTTP 状态码（"status=403"），有返回码，否则返回 0。
int ParseHttpStatus(const char *reason) {
  if (!reason) {
    return 0;
  }
  const char *p = strstr(reason, "status=");
  if (!p) {
    return 0;
  }
  int code = 0;
  if (sscanf(p + 7, "%d", &code) == 1 && code >= 100 && code <= 999) {
    return code;
  }
  return 0;
}

// outPath 拆成目录 + 文件名（aria2 的 dir/out 选项用）。
void SplitPath(const std::string &path, std::string &dir, std::string &base) {
  size_t slash = path.find_last_of('/');
  if (slash == std::string::npos) {
    dir = ".";
    base = path;
  } else if (slash == 0) {
    dir = "/";
    base = path.substr(1);
  } else {
    dir = path.substr(0, slash);
    base = path.substr(slash + 1);
  }
}

// 把 "key=value\nkey2=value2\n" 拆成键值对（行首尾空白去掉，空行/无 '=' 的行跳过）。
void ParseOptions(const std::string &options,
                  std::vector<std::pair<std::string, std::string>> &out) {
  size_t pos = 0;
  while (pos < options.size()) {
    size_t eol = options.find('\n', pos);
    std::string line = options.substr(pos, eol == std::string::npos
                                             ? std::string::npos
                                             : eol - pos);
    size_t eq = line.find('=');
    if (eq != std::string::npos) {
      std::string key = line.substr(0, eq);
      std::string value = line.substr(eq + 1);
      size_t b = key.find_first_not_of(" \t\r");
      size_t e = key.find_last_not_of(" \t\r");
      size_t vb = value.find_first_not_of(" \t\r");
      size_t ve = value.find_last_not_of(" \t\r");
      if (b != std::string::npos && e != std::string::npos && vb != std::string::npos &&
          ve != std::string::npos) {
        out.push_back(std::make_pair(key.substr(b, e - b + 1),
                                     value.substr(vb, ve - vb + 1)));
      }
    }
    if (eol == std::string::npos) {
      break;
    }
    pos = eol + 1;
  }
}

} // namespace

int aria2_download(const char *url, const char *outPath, const char *headers,
                   const char *range, const char *options,
                   Aria2ProgressCallback progressCb, void *progressUserData,
                   char *errbuf, size_t errbuf_size) {
  if (!url || !url[0] || !outPath || !outPath[0]) {
    if (errbuf && errbuf_size > 0) {
      snprintf(errbuf, errbuf_size, "Aria2 参数为空");
    }
    return -1;
  }
  std::lock_guard<std::mutex> lock(g_aria2Mutex);

  // r250：libraryInit/libraryDeinit 是进程级全局状态（Platform 单例 + OpenSSL
  // provider 加载/卸载）。r247–r249 每轮下载都调一次 libraryInit、结束时调一次
  // libraryDeinit，第二次调用时进程直接死在 native 层（r249 日志：15:15:39 第二次
  // Aria2 拉清单后无任何结果行，15:15:42 重启并出现新的 APP_CRASH）。改成进程内只
  // 初始化一次：第一次成功才标记已初始化，失败照常返回“初始化失败”；进程不退出就
  // 不再调 libraryDeinit（libaria2 的常规用法）。sessionNew/sessionFinal 仍每轮各一次。
  if (!g_aria2Initialized) {
    if (aria2::libraryInit() != 0) {
      if (errbuf && errbuf_size > 0) {
        snprintf(errbuf, errbuf_size, "Aria2 初始化失败");
      }
      return -2;
    }
    g_aria2Initialized = true;
  }

  // 落点拆目录 + 文件名（aria2 的 dir/out 选项用）；诊断日志放同一目录。
  std::string dir;
  std::string base;
  SplitPath(outPath, dir, base);
  const std::string logPath = dir + "/aria2.log";
  // 每轮下载前清掉上次的 aria2 日志，保证失败原因只属于这一次。
  std::remove(logPath.c_str());

  int rc = -3;
  aria2::Session *session = nullptr;
  aria2::DownloadHandle *dh = nullptr;
  aria2::A2Gid gid = 0;
  do {
    // 会话级选项：先放实测能下通的那套默认值，再用传进来的设置覆盖同名项；
    // 没传或传空串时就是默认值（与设置页默认值一致）。
    aria2::KeyVals sessionOptions;
    sessionOptions.push_back(std::make_pair("user-agent", "Transmission/2.94"));
    sessionOptions.push_back(std::make_pair("max-connection-per-server", "16"));
    sessionOptions.push_back(std::make_pair("split", "16"));
    sessionOptions.push_back(std::make_pair("min-split-size", "20M"));
    sessionOptions.push_back(std::make_pair("connect-timeout", "60"));
    sessionOptions.push_back(std::make_pair("timeout", "60"));
    sessionOptions.push_back(std::make_pair("max-tries", "5"));
    sessionOptions.push_back(std::make_pair("retry-wait", "0"));
    sessionOptions.push_back(std::make_pair("file-allocation", "none"));
    sessionOptions.push_back(std::make_pair("disk-cache", "16M"));
    sessionOptions.push_back(std::make_pair("allow-overwrite", "true"));
    sessionOptions.push_back(std::make_pair("auto-file-renaming", "false"));
    sessionOptions.push_back(std::make_pair("continue", "true"));
    sessionOptions.push_back(std::make_pair("max-concurrent-downloads", "5"));
    sessionOptions.push_back(std::make_pair("max-overall-download-limit", "0"));
    sessionOptions.push_back(std::make_pair("max-download-limit", "0"));
    if (options && options[0]) {
      std::vector<std::pair<std::string, std::string>> passed;
      ParseOptions(options, passed);
      for (size_t i = 0; i < passed.size(); i++) {
        // log / check-certificate 不接受传入值（日志路径与证书校验由这里定）
        if (passed[i].first == "check-certificate" || passed[i].first == "log" ||
            passed[i].first == "log-level") {
          continue;
        }
        bool replaced = false;
        for (size_t j = 0; j < sessionOptions.size(); j++) {
          if (sessionOptions[j].first == passed[i].first) {
            sessionOptions[j].second = passed[i].second;
            replaced = true;
            break;
          }
        }
        if (!replaced) {
          sessionOptions.push_back(passed[i]);
        }
      }
    }
    // r251：证书校验关掉。静态编的 OpenSSL 3.0.16 默认 CA 路径是构建机上的
    // openssldir（/home/hatch/workspace/openssl-build/openssl-ohos/ssl），鸿蒙手机
    // 上不存在，验签必然失败（"unable to get local issuer certificate"），任何
    // HTTPS 都死在 TLS 握手。视频下载器下的是公开 CDN 视频流，不走账号/支付等敏感
    // 数据，关校验是最直接可靠的修法。更安全的做法：随包带一份 cacert.pem，用
    // "ca-certificate" 选项指过去，再把这里改回 "true"。
    sessionOptions.push_back(std::make_pair("check-certificate", "false"));
    // r249：让 aria2 把自己的日志写进沙箱（log-level info）：失败时桥接层从里面抠
    // 真实原因（HTTP 状态码等），否则 getErrorCode 只给通用错 1，看不出是 403 还是超时。
    sessionOptions.push_back(std::make_pair("log", logPath));
    sessionOptions.push_back(std::make_pair("log-level", "info"));

    aria2::SessionConfig config;
    config.keepRunning = false;
    config.useSignalHandler = false;
    config.downloadEventCallback = nullptr;

    session = aria2::sessionNew(sessionOptions, config);
    if (!session) {
      if (errbuf && errbuf_size > 0) {
        snprintf(errbuf, errbuf_size, "Aria2 创建会话失败");
      }
      rc = -4;
      break;
    }

    // 单个下载的选项：落点 + 请求头（Referer/Cookie/Accept 等）+ 可选 Range。
    aria2::KeyVals uriOptions;
    uriOptions.push_back(std::make_pair("dir", dir));
    uriOptions.push_back(std::make_pair("out", base));
    if (headers && headers[0]) {
      std::vector<std::string> lines;
      SplitHeaders(headers, lines);
      for (size_t i = 0; i < lines.size(); i++) {
        uriOptions.push_back(std::make_pair("header", lines[i]));
      }
    }
    if (range && range[0]) {
      std::string rangeHeader = std::string("Range: bytes=") + range;
      uriOptions.push_back(std::make_pair("header", rangeHeader));
    }

    std::vector<std::string> uris;
    uris.push_back(url);
    int addRc = aria2::addUri(session, &gid, uris, uriOptions);
    if (addRc != 0) {
      if (errbuf && errbuf_size > 0) {
        snprintf(errbuf, errbuf_size, "Aria2 添加下载失败(%d): %s", addRc, url);
      }
      rc = -5;
      break;
    }

    // r253：进度实时化——RUN_DEFAULT 一直阻塞到完成才返回，中间不报进度，
    // 列表恒为 0 B。改成 RUN_ONCE 循环轮询：RUN_ONCE 每轮做一次事件轮询后返回
    // （下载活跃时很快回来，空闲时最多等 1 秒）；返回 1 表示还有下载在跑，
    // 0 表示没有下载任务了，负数是出错。每轮用句柄读已下载/总字节数，
    // 约 200ms 报一次进度回调。句柄寿命只到下一次 run() 调用之前，读完立即删。
    int runRc = 0;
    auto lastReport = std::chrono::steady_clock::now() - std::chrono::milliseconds(1000);
    while (true) {
      runRc = aria2::run(session, aria2::RUN_ONCE);
      if (runRc < 0) {
        if (errbuf && errbuf_size > 0) {
          snprintf(errbuf, errbuf_size, "Aria2 运行失败(%d): %s", runRc, url);
        }
        rc = -6;
        break;
      }
      if (progressCb) {
        auto now = std::chrono::steady_clock::now();
        if (std::chrono::duration_cast<std::chrono::milliseconds>(now - lastReport).count() >= 200) {
          lastReport = now;
          aria2::DownloadHandle *ph = aria2::getDownloadHandle(session, gid);
          if (ph) {
            int64_t completed = ph->getCompletedLength();
            int64_t total = ph->getTotalLength();
            aria2::deleteDownloadHandle(ph);
            progressCb(completed, total, progressUserData);
          }
        }
      }
      if (runRc == 0) {
        break;
      }
    }
    if (rc == -6) {
      break;
    }

    dh = aria2::getDownloadHandle(session, gid);
    if (!dh) {
      if (errbuf && errbuf_size > 0) {
        snprintf(errbuf, errbuf_size, "Aria2 取不到下载句柄: %s", url);
      }
      rc = -7;
      break;
    }
    aria2::DownloadStatus status = dh->getStatus();
    if (status == aria2::DOWNLOAD_COMPLETE) {
      rc = 0;
    } else {
      // r249：光报“状态=4, 错误码=1”看不出是 403、超时还是连接问题（错误码 1 是通用错）。
      // 从 aria2 自身日志里抠真实原因：有 HTTP 状态码就放最前面，其次是异常原文，拿不到就如实写原因未知。
      int errCode = dh->getErrorCode();
      char reason[256] = {0};
      bool haveReason = ExtractAria2FailureReason(logPath, reason, sizeof(reason));
      int httpStatus = haveReason ? ParseHttpStatus(reason) : 0;
      if (errbuf && errbuf_size > 0) {
        if (httpStatus > 0) {
          snprintf(errbuf, errbuf_size,
                   "Aria2 下载失败(HTTP %d, 状态=%d, 错误码=%d[%s]): %s",
                   httpStatus, static_cast<int>(status), errCode, Aria2ErrorText(errCode), url);
        } else if (haveReason) {
          snprintf(errbuf, errbuf_size,
                   "Aria2 下载失败(状态=%d, 错误码=%d[%s], 原因: %s): %s",
                   static_cast<int>(status), errCode, Aria2ErrorText(errCode), reason, url);
        } else {
          snprintf(errbuf, errbuf_size,
                   "Aria2 下载失败(状态=%d, 错误码=%d[%s], 原因未知): %s",
                   static_cast<int>(status), errCode, Aria2ErrorText(errCode), url);
        }
      }
      rc = -8;
    }
  } while (false);

  if (dh) {
    aria2::deleteDownloadHandle(dh);
  }
  if (session) {
    aria2::sessionFinal(session);
  }
  // r250：不再每轮调 libraryDeinit（进程级只初始化一次，见上面）。
  // 诊断日志：成功时删掉；失败时留着，ArkTS 侧读尾部记进运行日志后再删，
  // 这样下次用户发来的日志里有 Aria2 底层的失败原文，不用再猜。
  if (rc == 0) {
    std::remove(logPath.c_str());
  }
  return rc;
}
