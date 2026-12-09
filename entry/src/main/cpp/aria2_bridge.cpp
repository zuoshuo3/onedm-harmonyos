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

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// libraryInit 是进程级全局状态，串行化所有下载。
// r462：回滚 r461 的并发闸门——真机证据（2026-11-30 19:19 用户日志）显示多
// 会话并发在这套 libaria2 上必崩（6 分片并发启动后 1~2 秒内两次 APP_CRASH），
// 恢复 r250 起的全局互斥串行；init 标记仍只在锁内读写。
static std::mutex g_aria2Mutex;
// r250：libraryInit 进程内只做一次（见 aria2_download 里的说明）。整个函数体都在
// g_aria2Mutex 内，该标记的读写天然线程安全。
static bool g_aria2Initialized = false;

// ---------------------------------------------------------------------------
// r456：按“取消键”中断在途下载（HLS 暂停此前只在批次边界看标志位，正在下的一批
// 6 个分片要等整批结算完——慢 CDN 上 7~12 秒起——继续键只能等 worker 退出才生效）。
//
// 机制：登记表 键 → CancelSlot{原子取消标志, 引用计数}，由独立的 g_cancelMutex
// 保护。aria2_download 进门先按 cancelKey 登记（在抢 g_aria2Mutex 之前，所以排队
// 等锁的下载也已可取消），下载线程在自己的 RUN_ONCE 轮询里查原子标志，置位就由
// 本线程调 removeDownload 摘除本会话的下载——所有 aria2 会话调用始终只在下载
// 线程发生，不跨线程碰 Session。aria2_cancel_download 只在 g_cancelMutex 下置
// 标志、立即返回，从不碰 g_aria2Mutex、从不碰会话，所以与阻塞中的下载零死锁。
// 同键可被同一任务同一代次的多个并发调用共用（HLS 一批分片同键，一次全断）；
// 键含运行代次，新代次换新键，旧代次的取消/残留登记不会误伤新代次。
// g_cancelMutex 是叶子锁：只在登记/注销/置标志的微秒级临界区持有，持锁期间不
// 抢任何其他锁、不调 aria2；注销（RAII 析构）在 g_aria2Mutex 释放之后执行
// （声明顺序保证，见 aria2_download），全程无锁序环。
namespace {

struct CancelSlot {
  std::atomic<bool> cancelled;
  int users; // 只在 g_cancelMutex 下读写
  CancelSlot() : cancelled(false), users(0) {}
};

std::mutex g_cancelMutex;
std::map<std::string, std::shared_ptr<CancelSlot>> g_cancelSlots;

std::shared_ptr<CancelSlot> RegisterCancelSlot(const std::string &key) {
  if (key.empty()) {
    return nullptr;
  }
  std::lock_guard<std::mutex> lock(g_cancelMutex);
  auto it = g_cancelSlots.find(key);
  if (it != g_cancelSlots.end()) {
    it->second->users++;
    return it->second;
  }
  auto slot = std::make_shared<CancelSlot>();
  slot->users = 1;
  g_cancelSlots[key] = slot;
  return slot;
}

void UnregisterCancelSlot(const std::string &key,
                          const std::shared_ptr<CancelSlot> &slot) {
  if (!slot) {
    return;
  }
  std::lock_guard<std::mutex> lock(g_cancelMutex);
  auto it = g_cancelSlots.find(key);
  if (it != g_cancelSlots.end() && it->second == slot) {
    if (--(it->second->users) <= 0) {
      g_cancelSlots.erase(it);
    }
  }
}

// 注销 RAII：aria2_download 里在 g_aria2Mutex 的 lock_guard 之前声明，
// 按声明逆序析构——先释放下载锁、再注销登记（见文件头机制说明）。
struct CancelSlotGuard {
  std::string key;
  std::shared_ptr<CancelSlot> slot;
  CancelSlotGuard(const std::string &k, const std::shared_ptr<CancelSlot> &s)
      : key(k), slot(s) {}
  ~CancelSlotGuard() { UnregisterCancelSlot(key, slot); }
};

} // namespace

void aria2_cancel_download(const char *cancelKey) {
  if (!cancelKey || !cancelKey[0]) {
    return;
  }
  std::lock_guard<std::mutex> lock(g_cancelMutex);
  auto it = g_cancelSlots.find(cancelKey);
  if (it != g_cancelSlots.end()) {
    it->second->cancelled.store(true);
  }
}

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

// ---------------------------------------------------------------------------
// r463：单文件与批量共用的会话/选项组装（原来只写在 aria2_download 里，批量
// 入口共用同一套，避免两处漂移）。以下函数都假设调用方已持 g_aria2Mutex。

// ---------------------------------------------------------------------------
// r515：TLS 指纹整形（凑 Chrome 的 ClientHello）。
//
// 勘察结论（动手前已核）：libaria2.a 是预编译静态库（aria2 1.37.0-ohos 分支，
// OpenSSL 3.0.16 静态链入），aria2 源码不在工程内、无法重编——它对外没有任何
// TLS 整形配置面（无 cipher/groups/sigalg 的 aria2 选项）。唯一的配置面是
// OpenSSL 自己的：OpenSSL 3.x 在初始化时自动加载 OPENSSL_CONF 指向的配置，
// 其中 ssl_conf 的 system_default 段会在每次 SSL_CTX_new 时自动应用
// （CipherString/Ciphersuites/Curves/SignatureAlgorithms/MinProtocol）。
// 所以做法是：首次 libraryInit 之前，把下面这份 openssl.cnf 写进下载目录并
// setenv OPENSSL_CONF 指过去。时序前提：进程内 OpenSSL 的首次初始化必须发生
// 在 env 已设好之后——本进程里 FFmpeg 的 OpenSSL 只在下载完成后的转封装才用，
// 首次初始化实际总是 aria2 的 libraryInit，前提成立。
//
// 本机实测（OpenSSL 3.0.13 回环 s_client/s_server -trace）已证这份配置能让
// ClientHello 的套件顺序（4865,4866,4867,49195,49199,49196,49200,52393,
// 52392,49171,49172,156,157,47,53）、签名算法顺序、supported_versions
// {772,771}、群组 {X25519,P-256,P-384} 与目标逐项一致。但要如实记两笔：
// ① aria2 的 LibsslTLSContext 在 SSL_CTX_new 之后还会显式调
//    SSL_CTX_set_cipher_list("HIGH:!aNULL:!eNULL")（.a 里字符串与符号俱在），
//    TLS1.2 套件的“出示顺序”会被它盖掉——配置里写 CipherString 主要是给
//    同进程 FFmpeg 的 TLS 上下文和“万一 aria2 那次调用只作用于服务端”留的；
//    TLS1.3 套件、群组、签名算法、最低协议 aria2 不碰，配置说了算。
// ② 扩展集合与顺序是 OpenSSL 固定的，GREASE/ECH/证书压缩 OpenSSL 3.0 没有，
//    所以 JA3 不可能与 Chrome 完全一致——这家 CDN 的指纹校验有多严，
//    只能靠真机 200/403 判（见 r515 交付报告的验证步骤）。

/** 整形结论（给 ArkTS 打日志判读用）；只在首次 init 前由 ApplyTlsShapingBeforeInit 写一次。 */
std::string g_tlsShapingInfo;

/** 随包内嵌的 openssl.cnf 正文（内容与本机回环实测过的那份逐字一致）。 */
const char kOpensslCnfBody[] =
  "openssl_conf = openssl_init\n"
  "\n"
  "[openssl_init]\n"
  "ssl_conf = ssl_sect\n"
  "\n"
  "[ssl_sect]\n"
  "system_default = system_default_sect\n"
  "\n"
  "[system_default_sect]\n"
  "MinProtocol = TLSv1.2\n"
  "CipherString = ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:"
  "ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:"
  "ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:"
  "ECDHE-RSA-AES128-SHA:ECDHE-RSA-AES256-SHA:AES128-GCM-SHA256:"
  "AES256-GCM-SHA384:AES128-SHA:AES256-SHA\n"
  "Ciphersuites = TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:"
  "TLS_CHACHA20_POLY1305_SHA256\n"
  "Curves = X25519:P-256:P-384\n"
  "SignatureAlgorithms = ECDSA+SHA256:RSA-PSS+SHA256:RSA+SHA256:"
  "ECDSA+SHA384:RSA-PSS+SHA384:RSA+SHA384:RSA-PSS+SHA512:RSA+SHA512\n";

/**
 * libraryInit 之前把 openssl.cnf 落盘并 setenv OPENSSL_CONF。只做一次；
 * 任何一步失败都只记结论、照常初始化——整形是增益项，绝不能反过来把下载弄坏。
 * 调用方已持 g_aria2Mutex（与 EnsureAria2Init 同口径）。
 */
void ApplyTlsShapingBeforeInit(const std::string &dirHint) {
  static bool done = false;
  if (done) {
    return;
  }
  done = true;
  const char *existing = getenv("OPENSSL_CONF");
  if (existing && existing[0]) {
    g_tlsShapingInfo = "TLS 指纹整形: 环境已有 OPENSSL_CONF，跳过整形";
    return;
  }
  if (dirHint.empty()) {
    g_tlsShapingInfo = "TLS 指纹整形: 无可用目录，未启用";
    return;
  }
  const std::string cnfPath = dirHint + "/openssl.cnf";
  FILE *f = fopen(cnfPath.c_str(), "wb");
  if (!f) {
    g_tlsShapingInfo = "TLS 指纹整形: openssl.cnf 写入失败，未启用";
    return;
  }
  const size_t len = strlen(kOpensslCnfBody);
  const bool wrote = fwrite(kOpensslCnfBody, 1, len, f) == len;
  fclose(f);
  if (!wrote) {
    g_tlsShapingInfo = "TLS 指纹整形: openssl.cnf 写不完整，未启用";
    return;
  }
  setenv("OPENSSL_CONF", cnfPath.c_str(), 1);
  g_tlsShapingInfo = "TLS 指纹整形: 已在 Aria2 初始化前设置 OPENSSL_CONF=" + cnfPath +
    "（目标 TLS1.3 套件 4865/4866/4867、群组 X25519/P-256/P-384、签名算法 Chrome 顺序、"
    "最低 TLS1.2；TLS1.2 套件顺序会被 aria2 内置列表覆盖、扩展集与 GREASE 等凑不出，详见 r515 报告）";
}

// 进程内只初始化一次（r250 的规矩，见 aria2_download 里的说明）。
// 成功（含已初始化过）返回 true；失败把原因写入 errbuf 并返回 false。
// r515：dirHint 是本轮下载的落点目录，TLS 整形把 openssl.cnf 写在那里，
// 必须赶在 libraryInit 之前（见 ApplyTlsShapingBeforeInit）。
bool EnsureAria2Init(const std::string &dirHint, char *errbuf, size_t errbufSize) {
  if (g_aria2Initialized) {
    return true;
  }
  ApplyTlsShapingBeforeInit(dirHint);
  if (aria2::libraryInit() != 0) {
    if (errbuf && errbufSize > 0) {
      snprintf(errbuf, errbufSize, "Aria2 初始化失败");
    }
    return false;
  }
  g_aria2Initialized = true;
  return true;
}

// 会话级选项：先放实测能下通的那套默认值，再用传进来的设置覆盖同名项；
// check-certificate 硬编码 false、log/log-level 由这里定，不接受传入值。
// maxConcurrentOverride > 0 时（批量入口）把 max-concurrent-downloads 强制
// 设为该值（= 本批项数，让会话内全部下载项同时开跑）；<=0 时不干预。
aria2::KeyVals BuildSessionOptions(const char *options, const std::string &logPath,
                                   int maxConcurrentOverride) {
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
  if (maxConcurrentOverride > 0) {
    const std::string v = std::to_string(maxConcurrentOverride);
    bool replaced = false;
    for (size_t j = 0; j < sessionOptions.size(); j++) {
      if (sessionOptions[j].first == "max-concurrent-downloads") {
        sessionOptions[j].second = v;
        replaced = true;
        break;
      }
    }
    if (!replaced) {
      sessionOptions.push_back(std::make_pair("max-concurrent-downloads", v));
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
  return sessionOptions;
}

// 单个下载项的选项：落点（dir/out）+ 请求头 + 可选 Range（转成 Range 请求头）。
aria2::KeyVals BuildUriOptions(const std::string &dir, const std::string &base,
                               const char *headers, const char *range) {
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
  return uriOptions;
}

// 失败原因串（r249 的三档格式，单文件写进 errbuf、批量写进逐项结果，共用一份）：
// 有 HTTP 状态码放最前面；其次是 aria2 日志里抠出的原因；都没有就如实写原因未知。
std::string BuildFailureMessage(const std::string &logPath, const char *url,
                                int status, int errCode) {
  char reason[256] = {0};
  bool haveReason = ExtractAria2FailureReason(logPath, reason, sizeof(reason));
  int httpStatus = haveReason ? ParseHttpStatus(reason) : 0;
  char buf[640];
  if (httpStatus > 0) {
    snprintf(buf, sizeof(buf), "Aria2 下载失败(HTTP %d, 状态=%d, 错误码=%d[%s]): %s",
             httpStatus, status, errCode, Aria2ErrorText(errCode), url);
  } else if (haveReason) {
    snprintf(buf, sizeof(buf), "Aria2 下载失败(状态=%d, 错误码=%d[%s], 原因: %s): %s",
             status, errCode, Aria2ErrorText(errCode), reason, url);
  } else {
    snprintf(buf, sizeof(buf), "Aria2 下载失败(状态=%d, 错误码=%d[%s], 原因未知): %s",
             status, errCode, Aria2ErrorText(errCode), url);
  }
  return std::string(buf);
}

} // namespace

// OpenSSL 的版本串接口（libcrypto 导出符号，本 TU 不引 OpenSSL 头文件，直接声明）。
extern "C" const char *OpenSSL_version(int type);

/**
 * r515：TLS 指纹整形结论串（声明见 aria2_bridge.h）。初始化完成后附上进程内
 * OpenSSL 版本，便于真机对照“配置到底喂给了哪套 OpenSSL”。
 * composed 是函数内静态串：调用方（ArkTS 的一次性日志）只读一次，不跨线程并发调。
 */
const char *aria2_tls_shaping_info(void) {
  static std::string composed;
  composed = g_tlsShapingInfo;
  if (g_aria2Initialized) {
    const char *ver = OpenSSL_version(0);
    if (ver && ver[0]) {
      composed += " | 进程内 OpenSSL: ";
      composed += ver;
    }
  }
  return composed.c_str();
}

int aria2_download(const char *url, const char *outPath, const char *headers,
                   const char *range, const char *options, const char *cancelKey,
                   Aria2ProgressCallback progressCb, void *progressUserData,
                   char *errbuf, size_t errbuf_size) {
  if (!url || !url[0] || !outPath || !outPath[0]) {
    if (errbuf && errbuf_size > 0) {
      snprintf(errbuf, errbuf_size, "Aria2 参数为空");
    }
    return -1;
  }
  // r456：先按取消键登记（抢下载锁之前——排队等锁期间也已可取消），再抢锁。
  // guard 在 lock_guard 之前声明：退出时先释下载锁、再注销登记（逆序析构）。
  const std::string cancelKeyStr = cancelKey ? cancelKey : "";
  CancelSlotGuard cancelGuard(cancelKeyStr, RegisterCancelSlot(cancelKeyStr));
  const std::shared_ptr<CancelSlot> &cancelSlot = cancelGuard.slot;
  std::lock_guard<std::mutex> lock(g_aria2Mutex);

  // 落点先拆目录 + 文件名（纯字符串操作）：r515 的 TLS 整形要把 openssl.cnf
  // 写进这个目录、赶在 libraryInit 之前，所以提前到初始化之前拆。
  std::string dir;
  std::string base;
  SplitPath(outPath, dir, base);

  // r250：libraryInit/libraryDeinit 是进程级全局状态（Platform 单例 + OpenSSL
  // provider 加载/卸载）。r247–r249 每轮下载都调一次 libraryInit、结束时调一次
  // libraryDeinit，第二次调用时进程直接死在 native 层（r249 日志：15:15:39 第二次
  // Aria2 拉清单后无任何结果行，15:15:42 重启并出现新的 APP_CRASH）。改成进程内只
  // 初始化一次：第一次成功才标记已初始化，失败照常返回“初始化失败”；进程不退出就
  // 不再调 libraryDeinit（libaria2 的常规用法）。sessionNew/sessionFinal 仍每轮各一次。
  // r463：初始化逻辑抽进 EnsureAria2Init 与批量入口共用。
  {
    char initErr[64] = {0};
    if (!EnsureAria2Init(dir, initErr, sizeof(initErr))) {
      if (errbuf && errbuf_size > 0) {
        snprintf(errbuf, errbuf_size, "%s", initErr);
      }
      return -2;
    }
  }

  // r456：排队等锁期间就被取消的，拿到锁也别开下——立刻按取消返回，
  // 别让被暂停任务的分片白占一轮会话（其余任务的下载还在后面排队）。
  if (cancelSlot && cancelSlot->cancelled.load()) {
    if (errbuf && errbuf_size > 0) {
      snprintf(errbuf, errbuf_size, "ARIA2_CANCELLED: 下载已被暂停取消");
    }
    return ARIA2_RC_CANCELLED;
  }

  // 诊断日志放同一目录（dir/base 已在初始化之前拆好，见上）。
  // r462：日志名随 r461 回滚恢复固定 aria2.log（串行下同目录同时只有一个下载，
  // 共用一个日志文件无互串问题；r461 的 aria2-<base>.log 已撤销）。
  const std::string logPath = dir + "/aria2.log";
  // 每轮下载前清掉上次的 aria2 日志，保证失败原因只属于这一次。
  std::remove(logPath.c_str());

  int rc = -3;
  aria2::Session *session = nullptr;
  aria2::DownloadHandle *dh = nullptr;
  aria2::A2Gid gid = 0;
  do {
    // 会话级选项：r463 起由 BuildSessionOptions 组装（默认值 + 传入覆盖 +
    // check-certificate/log 硬编码），与批量入口共用同一套，不再在此内联。
    aria2::KeyVals sessionOptions = BuildSessionOptions(options, logPath, 0);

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
    // r463：组装抽进 BuildUriOptions 与批量入口共用。
    aria2::KeyVals uriOptions = BuildUriOptions(dir, base, headers, range);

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
      // r456：取消标志置位——由本线程（会话的唯一调用方）摘除本下载。
      // RUN_ONCE 活跃时高频返回、空闲时最多约 1 秒一轮，所以从点暂停到
      // 这里命中 ≲1 秒。removeDownload(force) 先停再摘；摘除后跳过下面
      // 的句柄/状态收尾（gid 已不存在），直接走会话收尾。
      if (cancelSlot && cancelSlot->cancelled.load()) {
        aria2::removeDownload(session, gid, true);
        if (errbuf && errbuf_size > 0) {
          snprintf(errbuf, errbuf_size, "ARIA2_CANCELLED: 下载已被暂停取消");
        }
        rc = ARIA2_RC_CANCELLED;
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
    if (rc == -6 || rc == ARIA2_RC_CANCELLED) {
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
      // r463：格式化抽进 BuildFailureMessage 与批量入口共用，文案逐字不变。
      int errCode = dh->getErrorCode();
      if (errbuf && errbuf_size > 0) {
        const std::string msg = BuildFailureMessage(logPath, url,
                                                    static_cast<int>(status), errCode);
        snprintf(errbuf, errbuf_size, "%s", msg.c_str());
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

// ---------------------------------------------------------------------------
// r463：单会话多分片批量下载（设计与纪律见 aria2_bridge.h 的函数说明）。
// 与 aria2_download 的差异只有三处：① 一个会话里 addUri 多个下载项，
// max-concurrent-downloads 强制 = 项数，aria2 引擎在会话内并发驱动；
// ② 结果逐项收集进 results[]，单项失败只记该项；③ 进度按 gid→下标逐项回调。
// 会话纪律与单文件完全一致：全程持 g_aria2Mutex（同一时刻只有一个会话）、
// libraryInit 进程内一次、取消只走 g_cancelMutex 叶子锁 + 下载线程自摘。
int aria2_download_batch(const Aria2BatchItem *items, int count, const char *options,
                         const char *cancelKey, Aria2BatchProgressCallback progressCb,
                         void *progressUserData, Aria2BatchResult *results) {
  if (!items || count <= 0 || !results) {
    return -1;
  }
  for (int i = 0; i < count; i++) {
    results[i].rc = -8;
    results[i].bytes = 0;
    results[i].error[0] = '\0';
  }
  // 取消登记与单文件同口径：抢下载锁之前登记，排队期间也可取消；
  // guard 在 lock_guard 之前声明，退出时先释下载锁、再注销登记。
  const std::string cancelKeyStr = cancelKey ? cancelKey : "";
  CancelSlotGuard cancelGuard(cancelKeyStr, RegisterCancelSlot(cancelKeyStr));
  const std::shared_ptr<CancelSlot> &cancelSlot = cancelGuard.slot;
  std::lock_guard<std::mutex> lock(g_aria2Mutex);

  // r515：TLS 整形的 openssl.cnf 落点目录从第一项的 outPath 拆（纯字符串操作，
  // 提前到初始化之前；下面的诊断日志路径复用同一份拆分结果）。
  std::string firstDir;
  std::string firstBase;
  SplitPath(items[0].outPath ? items[0].outPath : "", firstDir, firstBase);

  {
    char initErr[64] = {0};
    if (!EnsureAria2Init(firstDir, initErr, sizeof(initErr))) {
      for (int i = 0; i < count; i++) {
        results[i].rc = -2;
        snprintf(results[i].error, sizeof(results[i].error), "%s", initErr);
      }
      return 0;
    }
  }
  // 排队等锁期间就被取消：整批按取消返回，一项都不开下（同单文件口径）。
  if (cancelSlot && cancelSlot->cancelled.load()) {
    for (int i = 0; i < count; i++) {
      results[i].rc = ARIA2_RC_CANCELLED;
      snprintf(results[i].error, sizeof(results[i].error),
               "ARIA2_CANCELLED: 下载已被暂停取消");
    }
    return 0;
  }

  // 诊断日志与单文件同规矩：同目录固定名 aria2.log（本批各项的临时文件都在
  // 同一任务目录里，取第一项的目录即可；firstDir 已在初始化之前拆好）；每批开始前清掉上批的。
  const std::string logPath = firstDir + "/aria2.log";
  std::remove(logPath.c_str());

  aria2::KeyVals sessionOptions = BuildSessionOptions(options, logPath, count);
  aria2::SessionConfig config;
  config.keepRunning = false;
  config.useSignalHandler = false;
  config.downloadEventCallback = nullptr;
  aria2::Session *session = aria2::sessionNew(sessionOptions, config);
  if (!session) {
    for (int i = 0; i < count; i++) {
      results[i].rc = -4;
      snprintf(results[i].error, sizeof(results[i].error), "Aria2 创建会话失败");
    }
    return 0;
  }

  // 逐项运行态：gid + 是否已被取消摘除（摘除时记下已下字节，收尾时句柄已不存在）。
  struct ItemState {
    aria2::A2Gid gid = 0;
    bool added = false;
    bool removedByCancel = false;
    int64_t bytesAtCancel = 0;
  };
  std::vector<ItemState> states(static_cast<size_t>(count));

  for (int i = 0; i < count; i++) {
    const Aria2BatchItem &item = items[i];
    if (!item.url || !item.url[0] || !item.outPath || !item.outPath[0]) {
      results[i].rc = -1;
      snprintf(results[i].error, sizeof(results[i].error), "Aria2 参数为空");
      continue;
    }
    std::string dir;
    std::string base;
    SplitPath(item.outPath, dir, base);
    aria2::KeyVals uriOptions = BuildUriOptions(dir, base, item.headers, item.range);
    std::vector<std::string> uris;
    uris.push_back(item.url);
    aria2::A2Gid gid = 0;
    int addRc = aria2::addUri(session, &gid, uris, uriOptions);
    if (addRc != 0) {
      // 单项加不进去只记该项，不拖垮整批
      results[i].rc = -5;
      snprintf(results[i].error, sizeof(results[i].error),
               "Aria2 添加下载失败(%d): %s", addRc, item.url);
      continue;
    }
    states[static_cast<size_t>(i)].gid = gid;
    states[static_cast<size_t>(i)].added = true;
  }

  // RUN_ONCE 轮询（与单文件同款）：返回 1 = 还有下载在跑，0 = 全部到终态。
  bool runFailed = false;
  int runFailRc = 0;
  std::vector<std::chrono::steady_clock::time_point> lastReports(
      static_cast<size_t>(count),
      std::chrono::steady_clock::now() - std::chrono::milliseconds(1000));
  while (true) {
    int runRc = aria2::run(session, aria2::RUN_ONCE);
    if (runRc < 0) {
      runFailed = true;
      runFailRc = runRc;
      break;
    }
    // 取消：由本线程（会话唯一调用方）摘除未到终态的项。先逐项读状态
    // （句柄读完立即删，不跨 removeDownload 持有），已完成/已失败的保留
    // 真实结果留给收尾判定；其余先记已下字节再 force 摘除。
    if (cancelSlot && cancelSlot->cancelled.load()) {
      for (int i = 0; i < count; i++) {
        ItemState &st = states[static_cast<size_t>(i)];
        if (!st.added || st.removedByCancel) {
          continue;
        }
        bool terminal = false;
        aria2::DownloadHandle *ph = aria2::getDownloadHandle(session, st.gid);
        if (ph) {
          aria2::DownloadStatus s = ph->getStatus();
          st.bytesAtCancel = ph->getCompletedLength();
          terminal = (s == aria2::DOWNLOAD_COMPLETE || s == aria2::DOWNLOAD_ERROR ||
                      s == aria2::DOWNLOAD_REMOVED);
          aria2::deleteDownloadHandle(ph);
        }
        if (!terminal) {
          aria2::removeDownload(session, st.gid, true);
          st.removedByCancel = true;
        }
      }
      break;
    }
    if (progressCb) {
      auto now = std::chrono::steady_clock::now();
      for (int i = 0; i < count; i++) {
        ItemState &st = states[static_cast<size_t>(i)];
        if (!st.added || st.removedByCancel) {
          continue;
        }
        if (std::chrono::duration_cast<std::chrono::milliseconds>(
                now - lastReports[static_cast<size_t>(i)]).count() < 200) {
          continue;
        }
        lastReports[static_cast<size_t>(i)] = now;
        aria2::DownloadHandle *ph = aria2::getDownloadHandle(session, st.gid);
        if (ph) {
          int64_t completed = ph->getCompletedLength();
          int64_t total = ph->getTotalLength();
          aria2::deleteDownloadHandle(ph);
          progressCb(i, completed, total, progressUserData);
        }
      }
    }
    if (runRc == 0) {
      break;
    }
  }

  // 收尾逐项定结果：此后不再调 run()，句柄有效。被取消摘除的项句柄已不存在，
  // 用摘除前记下的字节 + 取消码；其余按句柄终态：完成 = 成功，失败按单文件
  // 同格式从会话日志抠原因（批量共用一个日志，原因行是会话级最近一条，
  // HTTP 状态码仍准；逐项精确原因 aria2 本就不按 gid 分日志）。
  bool allOk = true;
  for (int i = 0; i < count; i++) {
    ItemState &st = states[static_cast<size_t>(i)];
    if (!st.added) {
      if (results[i].rc == -8 && results[i].error[0] == '\0') {
        // 没进会话又没记原因（理论上到不了）：兜底一条，别留空结果
        results[i].rc = -5;
        snprintf(results[i].error, sizeof(results[i].error), "Aria2 添加下载失败: %s",
                 items[i].url ? items[i].url : "");
      }
      if (results[i].rc != 0) {
        allOk = false;
      }
      continue;
    }
    if (st.removedByCancel) {
      results[i].rc = ARIA2_RC_CANCELLED;
      results[i].bytes = st.bytesAtCancel;
      snprintf(results[i].error, sizeof(results[i].error),
               "ARIA2_CANCELLED: 下载已被暂停取消");
      allOk = false;
      continue;
    }
    aria2::DownloadHandle *dh = aria2::getDownloadHandle(session, st.gid);
    if (!dh) {
      results[i].rc = -7;
      snprintf(results[i].error, sizeof(results[i].error),
               "Aria2 取不到下载句柄: %s", items[i].url);
      allOk = false;
      continue;
    }
    aria2::DownloadStatus status = dh->getStatus();
    int errCode = dh->getErrorCode();
    int64_t completed = dh->getCompletedLength();
    aria2::deleteDownloadHandle(dh);
    if (status == aria2::DOWNLOAD_COMPLETE) {
      results[i].rc = 0;
      results[i].bytes = completed;
    } else if (runFailed) {
      results[i].rc = -6;
      results[i].bytes = completed;
      snprintf(results[i].error, sizeof(results[i].error),
               "Aria2 运行失败(%d): %s", runFailRc, items[i].url);
      allOk = false;
    } else {
      results[i].rc = -8;
      results[i].bytes = completed;
      const std::string msg = BuildFailureMessage(logPath, items[i].url,
                                                  static_cast<int>(status), errCode);
      snprintf(results[i].error, sizeof(results[i].error), "%s", msg.c_str());
      allOk = false;
    }
  }

  aria2::sessionFinal(session);
  // 诊断日志同单文件口径：全批成功删掉；有失败/取消留着，ArkTS 侧读尾部
  // 记进运行日志后再删。
  if (allOk) {
    std::remove(logPath.c_str());
  }
  return 0;
}
