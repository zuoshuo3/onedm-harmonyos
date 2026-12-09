# entry 模块的 Native 部分：FFmpeg NAPI 桥接
# 产物 libentry.so（含静态链入的 FFmpeg），ArkTS 侧 import 'libentry.so' 调用 remux/merge。
cmake_minimum_required(VERSION 3.5.0)
project(entry)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

# FFmpeg 静态库（aarch64-linux-ohos 交叉编译，LGPL 裁剪版），由脚本编好后拷到这里
set(FFMPEG_ROOT ${NATIVERENDER_ROOT_PATH}/ffmpeg)
# r247：Aria2 静态库（SwimmingTiger/aria2 1.37.0-ohos 分支编出，--strip-debug 后 11.6MB，
# OpenSSL/zlib/expat 已静态链进 libaria2.a；链接时仍需补 expat，zlib 用系统 z）
set(ARIA2_ROOT ${NATIVERENDER_ROOT_PATH}/aria2)
include_directories(${NATIVERENDER_ROOT_PATH})
include_directories(${FFMPEG_ROOT}/include)
include_directories(${ARIA2_ROOT}/include)

add_library(entry SHARED
  napi_init.cpp
  ffmpeg_bridge.cpp
  aria2_bridge.cpp
)

target_link_libraries(entry PUBLIC
  ${FFMPEG_ROOT}/lib/libavformat.a
  ${FFMPEG_ROOT}/lib/libavcodec.a
  ${FFMPEG_ROOT}/lib/libavutil.a
  ${FFMPEG_ROOT}/lib/libswscale.a
  ${FFMPEG_ROOT}/lib/libswresample.a
  # r228：FFmpeg 带 OpenSSL（HTTPS 拉 HLS 用），libavformat 依赖 libssl/libcrypto
  ${FFMPEG_ROOT}/lib/libssl.a
  ${FFMPEG_ROOT}/lib/libcrypto.a
  # r247：Aria2（libaria2.a 静态链入；expat 需单独链，zlib 走系统 z）
  ${ARIA2_ROOT}/lib/libaria2.a
  ${ARIA2_ROOT}/lib/libexpat.a
  libace_napi.z.so
  libhilog_ndk.z.so
  z
  m
)

# r530：uTLS 指纹探针桥（独立库 libutlsprobe.so，源文件为新增的
# utls_probe_bridge.cpp；运行时 dlopen 同包 entry/libs 里的 libfetcher.so，
# 与 libentry.so 无链接关系。仅追加登记，既有条目未动）
add_library(utlsprobe SHARED
  utls_probe_bridge.cpp
)

target_link_libraries(utlsprobe PUBLIC
  libace_napi.z.so
)
