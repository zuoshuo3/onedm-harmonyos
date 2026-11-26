/**
 * FFmpeg 重封装 / 合并（C++，无 NAPI 依赖）
 * 全部流复制（不解码、不编码），又快又无损。
 */
#include "ffmpeg_bridge.h"

#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <string>
#include <sys/stat.h>
#include <time.h>

extern "C" {
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/error.h>
#include <libavutil/timestamp.h>
}

namespace {

void set_err(char *errbuf, size_t size, int ret, const char *what) {
  if (!errbuf || size == 0) {
    return;
  }
  char avmsg[AV_ERROR_MAX_STRING_SIZE] = {0};
  av_strerror(ret, avmsg, sizeof(avmsg));
  snprintf(errbuf, size, "%s: %s (%d)", what, avmsg, ret);
}

/** 把 in_stream 的编解码参数拷到新 out_stream（流复制用）。 */
int copy_stream_params(AVFormatContext *out_ctx, AVStream *in_stream) {
  AVStream *out_stream = avformat_new_stream(out_ctx, nullptr);
  if (!out_stream) {
    return AVERROR(ENOMEM);
  }
  int ret = avcodec_parameters_copy(out_stream->codecpar, in_stream->codecpar);
  if (ret < 0) {
    return ret;
  }
  out_stream->codecpar->codec_tag = 0;
  // r159：显式设输出流 time_base。只拷 codecpar 时 time_base 可能留在 0/0，
  // MP4 封装器在写输出头时可能因此除零；从输入流抄，输入若是 0/0 则用 1/90000 兜底。
  if (in_stream->time_base.num != 0 && in_stream->time_base.den != 0) {
    out_stream->time_base = in_stream->time_base;
  } else {
    out_stream->time_base = av_make_q(1, 90000);
  }
  return 0;
}

/** r157 native 里程碑追踪：把重封装/合并的关键步骤逐行追加写进追踪文件（跨启动保留）。
 * 每写一行就 fclose，确保进程崩了也不丢。路径由 ArkTS 侧经 NAPI 传进来；没设路径就不写。 */
std::string g_trace_path;

void trace_line(const char *fmt, ...) {
  if (g_trace_path.empty()) {
    return;
  }
  char msg[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);
  char ts[32];
  time_t now = time(nullptr);
  struct tm tmv;
  localtime_r(&now, &tmv);
  strftime(ts, sizeof(ts), "%m-%d %H:%M:%S", &tmv);
  FILE *f = fopen(g_trace_path.c_str(), "a");
  if (!f) {
    return;
  }
  fprintf(f, "%s %s\n", ts, msg);
  fclose(f);
}

/** 追踪文件太大就截断（一次重封装十几行，100KB 够记上千次），防止无限长大。 */
void trace_maybe_truncate() {
  if (g_trace_path.empty()) {
    return;
  }
  struct stat st;
  if (stat(g_trace_path.c_str(), &st) == 0 && st.st_size > 100 * 1024) {
    FILE *f = fopen(g_trace_path.c_str(), "w");
    if (f) {
      fclose(f);
    }
  }
}

/** r160：用解析器给缺 extradata 的流补 extradata。
 * find_stream_info 没抽出 SPS/PPS（H.264）或 ASC（AAC）时，解析器在读到对应数据时会把
 * extradata 填进 AVCodecContext；补好后写回流的 codecpar。成功返回 0；补不上返回 <0
 *（不崩，调用方留给 r159 校验兜底）。进出都 seek 回文件开头，保证后续重封装从头读。 */
int fill_extradata_with_parser(AVFormatContext *in_ctx, unsigned int stream_index) {
  AVStream *st = in_ctx->streams[stream_index];
  enum AVCodecID codec_id = st->codecpar->codec_id;
  const AVCodec *dec = avcodec_find_decoder(codec_id);
  AVCodecContext *ctx = nullptr;
  AVCodecParserContext *parser = nullptr;
  AVPacket *pkt = nullptr;
  int ret = 0;
  int count = 0;
  int filled = 0;
  if (!dec) {
    trace_line("remux 流 %u 补 extradata：找不到解码器（编码=%d）", stream_index, (int)codec_id);
    return AVERROR_DECODER_NOT_FOUND;
  }
  ctx = avcodec_alloc_context3(dec);
  if (!ctx) {
    return AVERROR(ENOMEM);
  }
  ret = avcodec_parameters_to_context(ctx, st->codecpar);
  if (ret < 0) {
    avcodec_free_context(&ctx);
    return ret;
  }
  parser = av_parser_init((int)codec_id);
  if (!parser) {
    trace_line("remux 流 %u 补 extradata：解析器初始化失败（编码=%d）", stream_index, (int)codec_id);
    avcodec_free_context(&ctx);
    return AVERROR_UNKNOWN;
  }
  ret = av_seek_frame(in_ctx, -1, 0, AVSEEK_FLAG_BACKWARD);
  if (ret < 0) {
    trace_line("remux 流 %u 补 extradata：seek 到开头失败 ret=%d", stream_index, ret);
    av_parser_close(parser);
    avcodec_free_context(&ctx);
    return ret;
  }
  pkt = av_packet_alloc();
  if (!pkt) {
    av_parser_close(parser);
    avcodec_free_context(&ctx);
    return AVERROR(ENOMEM);
  }
  while (count < 200 && !filled) {
    ret = av_read_frame(in_ctx, pkt);
    if (ret < 0) {
      break;
    }
    count++;
    if ((unsigned int)pkt->stream_index != stream_index) {
      av_packet_unref(pkt);
      continue;
    }
    uint8_t *out_data = nullptr;
    int out_size = 0;
    av_parser_parse2(parser, ctx, &out_data, &out_size,
                     pkt->data, pkt->size, pkt->pts, pkt->dts, pkt->pos);
    av_packet_unref(pkt);
    if (ctx->extradata_size > 0) {
      filled = 1;
    }
  }
  av_packet_free(&pkt);
  av_parser_close(parser);
  if (filled) {
    int extradata_size = 0;
    ret = avcodec_parameters_from_context(st->codecpar, ctx);
    extradata_size = st->codecpar->extradata_size;
    avcodec_free_context(&ctx);
    if (ret < 0) {
      trace_line("remux 流 %u 补 extradata：写回流参数失败 ret=%d", stream_index, ret);
      return ret;
    }
    trace_line("remux 流 %u 补 extradata 成功：extradata=%d（读了 %d 包）", stream_index,
               extradata_size, count);
    ret = av_seek_frame(in_ctx, -1, 0, AVSEEK_FLAG_BACKWARD);
    if (ret < 0) {
      trace_line("remux 流 %u 补 extradata 后 seek 回开头失败 ret=%d", stream_index, ret);
      return ret;
    }
    return 0;
  }
  avcodec_free_context(&ctx);
  trace_line("remux 流 %u 补 extradata 失败：读了 %d 包仍无 extradata", stream_index, count);
  ret = av_seek_frame(in_ctx, -1, 0, AVSEEK_FLAG_BACKWARD);
  if (ret < 0) {
    trace_line("remux 流 %u 补 extradata 失败后 seek 回开头失败 ret=%d", stream_index, ret);
    return ret;
  }
  return AVERROR_INVALIDDATA;
}

/** r161：手动从包数据里抽 extradata（解析器那条路对这个 .ts 不起作用）。
 * r160 的解析器对 h264 与 aac 两条流都失败（各读 200 包仍无 extradata），说明不是
 * 某一路流的数据问题，而是解析器没从这路数据里抽出 extradata。直接扫包数据：
 * H.264 从 Annex B 字节流里取 SPS（NAL 7）与 PPS（NAL 8）拼 AVCC（avcC）；
 * AAC 从 ADTS 头拼 2 字节 AudioSpecificConfig。成功返回 0；补不上返回 <0
 *（不崩，调用方留给 r159 校验兜底）。进出都 seek 回文件开头。 */
int fill_extradata_manual(AVFormatContext *in_ctx, unsigned int stream_index) {
  AVStream *st = in_ctx->streams[stream_index];
  enum AVCodecID codec_id = st->codecpar->codec_id;
  AVPacket *pkt = nullptr;
  int ret = 0;
  int count = 0;
  int filled = 0;
  uint8_t *sps = nullptr;
  int sps_len = 0;
  uint8_t *pps = nullptr;
  int pps_len = 0;
  uint8_t asc0 = 0;
  uint8_t asc1 = 0;
  int profile = 0;
  int sfi = 0;
  int ch = 0;
  if (codec_id != AV_CODEC_ID_H264 && codec_id != AV_CODEC_ID_AAC) {
    trace_line("remux 流 %u 手动补 extradata：暂不支持手动补（编码=%d）", stream_index,
               (int)codec_id);
    return AVERROR_INVALIDDATA;
  }
  ret = av_seek_frame(in_ctx, -1, 0, AVSEEK_FLAG_BACKWARD);
  if (ret < 0) {
    trace_line("remux 流 %u 手动补 extradata：seek 到开头失败 ret=%d", stream_index, ret);
    return ret;
  }
  pkt = av_packet_alloc();
  if (!pkt) {
    return AVERROR(ENOMEM);
  }
  while (count < 500 && !filled) {
    ret = av_read_frame(in_ctx, pkt);
    if (ret < 0) {
      break;
    }
    count++;
    if ((unsigned int)pkt->stream_index != stream_index) {
      av_packet_unref(pkt);
      continue;
    }
    if (codec_id == AV_CODEC_ID_H264) {
      // 包数据是 Annex B 字节流：扫 0x000001 / 0x00000001 起始码，取 NAL 头字节
      // & 0x1F 得类型，收集类型 7（SPS）与类型 8（PPS）的 NAL 单元。
      uint8_t *data = pkt->data;
      int size = pkt->size;
      int pos = 0;
      while (pos + 3 < size && !filled) {
        int sc_len = 0;
        if (data[pos] == 0 && data[pos + 1] == 0 && data[pos + 2] == 1) {
          sc_len = 3;
        } else if (pos + 4 < size && data[pos] == 0 && data[pos + 1] == 0 &&
                   data[pos + 2] == 0 && data[pos + 3] == 1) {
          sc_len = 4;
        } else {
          pos++;
          continue;
        }
        int nal_start = pos + sc_len;
        int next = nal_start;
        while (next + 2 < size) {
          if (data[next] == 0 && data[next + 1] == 0 && data[next + 2] == 1) {
            break;
          }
          if (next + 3 < size && data[next] == 0 && data[next + 1] == 0 &&
              data[next + 2] == 0 && data[next + 3] == 1) {
            break;
          }
          next++;
        }
        int nal_end = (next + 2 < size) ? next : size;
        // Annex B 里 NAL 末尾可能有 0x00 填充（4 字节起始码前的 zero_byte 或
        // cabac_zero_byte），去掉尾部 0x00，避免拼进 SPS/PPS。
        while (nal_end > nal_start && data[nal_end - 1] == 0) {
          nal_end--;
        }
        int nal_len = nal_end - nal_start;
        if (nal_len > 0) {
          int nal_type = data[nal_start] & 0x1F;
          if (nal_type == 7 && !sps) {
            sps = (uint8_t *)av_malloc(nal_len);
            if (sps) {
              memcpy(sps, data + nal_start, nal_len);
              sps_len = nal_len;
            }
          } else if (nal_type == 8 && !pps) {
            pps = (uint8_t *)av_malloc(nal_len);
            if (pps) {
              memcpy(pps, data + nal_start, nal_len);
              pps_len = nal_len;
            }
          }
        }
        if (sps && pps) {
          filled = 1;
          break;
        }
        pos = (next + 2 < size) ? next : size;
      }
    } else if (codec_id == AV_CODEC_ID_AAC) {
      // 包数据是 ADTS 帧：找同步字 0xFFF，从 ADTS 头取 profile / 采样率下标 /
      // 声道配置，拼 2 字节 AudioSpecificConfig。校验 sfi 与帧长，防数据里的假同步字。
      uint8_t *data = pkt->data;
      int size = pkt->size;
      int i = 0;
      for (i = 0; i + 5 < size && !filled; i++) {
        if (data[i] == 0xFF && (data[i + 1] & 0xF0) == 0xF0) {
          int sfi_try = (data[i + 2] >> 2) & 0xF;
          int frame_len = ((data[i + 3] & 0x3) << 11) | (data[i + 4] << 3) |
                          ((data[i + 5] >> 5) & 0x7);
          if (sfi_try > 11 || frame_len < 7 || frame_len > size - i) {
            continue;
          }
          profile = (data[i + 2] >> 6) & 0x3;
          sfi = sfi_try;
          ch = ((data[i + 2] & 0x1) << 2) | ((data[i + 3] >> 6) & 0x3);
          asc0 = (uint8_t)(((profile + 1) << 3) | (sfi >> 1));
          asc1 = (uint8_t)(((sfi & 1) << 7) | (ch << 3));
          filled = 1;
        }
      }
    }
    av_packet_unref(pkt);
  }
  av_packet_free(&pkt);
  if (filled) {
    if (codec_id == AV_CODEC_ID_H264) {
      // 拼 AVCC（avcC）：1 | SPS[1..3] | 0xFF | 0xE1 | SPS 长度+SPS | PPS 个数 |
      // PPS 长度+PPS。
      int total = 6 + 2 + sps_len + 1 + 2 + pps_len;
      uint8_t *ext = (uint8_t *)av_malloc(total);
      int p = 0;
      if (!ext) {
        av_free(sps);
        av_free(pps);
        return AVERROR(ENOMEM);
      }
      ext[p++] = 1;
      ext[p++] = sps[1];
      ext[p++] = sps[2];
      ext[p++] = sps[3];
      ext[p++] = 0xFF;
      ext[p++] = 0xE1;
      ext[p++] = (uint8_t)((sps_len >> 8) & 0xFF);
      ext[p++] = (uint8_t)(sps_len & 0xFF);
      memcpy(ext + p, sps, sps_len);
      p += sps_len;
      ext[p++] = 1;
      ext[p++] = (uint8_t)((pps_len >> 8) & 0xFF);
      ext[p++] = (uint8_t)(pps_len & 0xFF);
      memcpy(ext + p, pps, pps_len);
      p += pps_len;
      if (st->codecpar->extradata) {
        av_free(st->codecpar->extradata);
      }
      st->codecpar->extradata = ext;
      st->codecpar->extradata_size = total;
      av_free(sps);
      av_free(pps);
      trace_line("remux 流 %u 手动补 extradata 成功：extradata=%d（SPS=%d 字节 PPS=%d 字节）",
                 stream_index, total, sps_len, pps_len);
    } else {
      uint8_t *ext = (uint8_t *)av_malloc(2);
      if (!ext) {
        return AVERROR(ENOMEM);
      }
      ext[0] = asc0;
      ext[1] = asc1;
      if (st->codecpar->extradata) {
        av_free(st->codecpar->extradata);
      }
      st->codecpar->extradata = ext;
      st->codecpar->extradata_size = 2;
      trace_line("remux 流 %u 手动补 extradata 成功：extradata=2（profile=%d sfi=%d ch=%d）",
                 stream_index, profile, sfi, ch);
    }
    ret = av_seek_frame(in_ctx, -1, 0, AVSEEK_FLAG_BACKWARD);
    if (ret < 0) {
      trace_line("remux 流 %u 手动补 extradata 后 seek 回开头失败 ret=%d", stream_index, ret);
      return ret;
    }
    return 0;
  }
  av_free(sps);
  av_free(pps);
  trace_line("remux 流 %u 手动补 extradata 失败：读了 %d 包仍无 extradata", stream_index, count);
  ret = av_seek_frame(in_ctx, -1, 0, AVSEEK_FLAG_BACKWARD);
  if (ret < 0) {
    trace_line("remux 流 %u 手动补 extradata 失败后 seek 回开头失败 ret=%d", stream_index, ret);
    return ret;
  }
  return AVERROR_INVALIDDATA;
}

 
/** r163：Annex B（起始码 0x000001/0x00000001）转 AVCC（4 字节大端长度 + NAL）。
 * 返回 0=已转换（*out 为 av_malloc 的新 buffer，*out_size 为其长度），
 * 1=包数据不是以起始码开头（已是 AVCC，原样不动），<0=出错。 */
static int annexb_to_avcc(const uint8_t *data, int size, uint8_t **out, int *out_size) {
  uint8_t *buf = nullptr;
  int buf_cap = 0;
  int out_pos = 0;
  int pos = 0;
  if (!data || size <= 0 || !out || !out_size) {
    return AVERROR_INVALIDDATA;
  }
  // 不是以起始码开头：已是 AVCC，不动
  if (!(size >= 3 && data[0] == 0 && data[1] == 0 && data[2] == 1) &&
      !(size >= 4 && data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1)) {
    return 1;
  }
  // 输出 <= 输入 + NAL 个数（每个 NAL 起始码 3/4 字节换成 4 字节长度）；
  // NAL 个数 <= size/4，2 倍输入一定够。
  buf_cap = size * 2 + 16;
  buf = (uint8_t *)av_malloc(buf_cap);
  if (!buf) {
    return AVERROR(ENOMEM);
  }
  while (pos + 3 <= size) {
    int sc_len = 0;
    if (data[pos] == 0 && data[pos + 1] == 0 && data[pos + 2] == 1) {
      sc_len = 3;
    } else if (pos + 4 <= size && data[pos] == 0 && data[pos + 1] == 0 &&
               data[pos + 2] == 0 && data[pos + 3] == 1) {
      sc_len = 4;
    } else {
      // 不在起始码上：Annex B 里 NAL 之间必有起始码，走到这里说明数据已损坏
      av_free(buf);
      return AVERROR_INVALIDDATA;
    }
    int nal_start = pos + sc_len;
    int next = nal_start;
    while (next + 2 < size) {
      if (data[next] == 0 && data[next + 1] == 0 && data[next + 2] == 1) {
        break;
      }
      if (next + 3 < size && data[next] == 0 && data[next + 1] == 0 &&
          data[next + 2] == 0 && data[next + 3] == 1) {
        break;
      }
      next++;
    }
    int nal_end = (next + 2 < size) ? next : size;
    // 末尾的 0x00 填充（4 字节起始码前的 zero_byte / cabac_zero_byte）去掉
    while (nal_end > nal_start && data[nal_end - 1] == 0) {
      nal_end--;
    }
    int nal_len = nal_end - nal_start;
    if (nal_len > 0) {
      if (out_pos + 4 + nal_len > buf_cap) {
        av_free(buf);
        return AVERROR_INVALIDDATA;
      }
      buf[out_pos++] = (uint8_t)((nal_len >> 24) & 0xFF);
      buf[out_pos++] = (uint8_t)((nal_len >> 16) & 0xFF);
      buf[out_pos++] = (uint8_t)((nal_len >> 8) & 0xFF);
      buf[out_pos++] = (uint8_t)(nal_len & 0xFF);
      memcpy(buf + out_pos, data + nal_start, nal_len);
      out_pos += nal_len;
    }
    pos = (next + 2 < size) ? next : size;
  }
  if (out_pos == 0) {
    av_free(buf);
    return AVERROR_INVALIDDATA;
  }
  *out = buf;
  *out_size = out_pos;
  return 0;
}

/** r163：AAC 包去 ADTS 头，只留帧负载。包内可能含一帧或多帧 ADTS，每帧去掉
 * 7 字节头（无 CRC）或 9 字节头（有 CRC），把负载拼起来。
 * 返回 0=已去头（*out 为 av_malloc 的新 buffer），1=不是 ADTS（原样不动），
 * <0=出错。 */
static int strip_adts(const uint8_t *data, int size, uint8_t **out, int *out_size) {
  uint8_t *buf = nullptr;
  int out_pos = 0;
  int pos = 0;
  if (!data || size <= 0 || !out || !out_size) {
    return AVERROR_INVALIDDATA;
  }
  if (!(size >= 2 && data[0] == 0xFF && (data[1] & 0xF0) == 0xF0)) {
    return 1; // 不是 ADTS，原样不动
  }
  buf = (uint8_t *)av_malloc(size);
  if (!buf) {
    return AVERROR(ENOMEM);
  }
  while (pos + 7 <= size) {
    if (!(data[pos] == 0xFF && (data[pos + 1] & 0xF0) == 0xF0)) {
      break; // 剩下的不是 ADTS 帧头，停下（不应该出现，防死循环）
    }
    int protection_absent = data[pos + 1] & 0x1;
    int header_len = protection_absent ? 7 : 9;
    int frame_len = ((data[pos + 3] & 0x3) << 11) | (data[pos + 4] << 3) |
                    ((data[pos + 5] >> 5) & 0x7);
    if (frame_len < header_len || pos + frame_len > size) {
      av_free(buf);
      return AVERROR_INVALIDDATA;
    }
    int payload_len = frame_len - header_len;
    memcpy(buf + out_pos, data + pos + header_len, payload_len);
    out_pos += payload_len;
    pos += frame_len;
  }
  if (out_pos == 0) {
    av_free(buf);
    return AVERROR_INVALIDDATA;
  }
  *out = buf;
  *out_size = out_pos;
  return 0;
}

/** r163：把一个包的数据就地换成 MP4 要求的样本格式。
 * H.264：Annex B（起始码）-> AVCC（4 字节大端长度 + NAL 数据）；
 * AAC：去 ADTS 头，只留帧负载。已是目标格式时原样不动。
 * 返回 0=已转换（*old_size/*new_size 为转换前后字节数），1=无需转换，
 * <0=出错（不崩，调用方走错误路径退回系统转码）。 */
static int convert_packet_for_mp4(AVPacket *pkt, enum AVCodecID codec_id,
                                  int *old_size, int *new_size) {
  uint8_t *new_buf = nullptr;
  int new_len = 0;
  int ret = 0;
  int64_t save_pts = 0;
  int64_t save_dts = 0;
  int save_stream_index = 0;
  int save_flags = 0;
  int64_t save_duration = 0;
  int64_t save_pos = 0;
  if (!pkt || !pkt->data || pkt->size <= 0) {
    return 1;
  }
  if (codec_id == AV_CODEC_ID_H264) {
    ret = annexb_to_avcc(pkt->data, pkt->size, &new_buf, &new_len);
  } else if (codec_id == AV_CODEC_ID_AAC) {
    ret = strip_adts(pkt->data, pkt->size, &new_buf, &new_len);
  } else {
    return 1;
  }
  if (ret < 0) {
    return ret;
  }
  if (ret == 1) {
    return 1; // 已是目标格式，原样不动
  }
  // 替换包数据：先保存字段，unref 后重分配，再恢复字段
  save_pts = pkt->pts;
  save_dts = pkt->dts;
  save_stream_index = pkt->stream_index;
  save_flags = pkt->flags;
  save_duration = pkt->duration;
  save_pos = pkt->pos;
  if (old_size) {
    *old_size = pkt->size;
  }
  av_packet_unref(pkt);
  ret = av_new_packet(pkt, new_len);
  if (ret < 0) {
    av_free(new_buf);
    return ret;
  }
  memcpy(pkt->data, new_buf, new_len);
  av_free(new_buf);
  pkt->pts = save_pts;
  pkt->dts = save_dts;
  pkt->stream_index = save_stream_index;
  pkt->flags = save_flags;
  pkt->duration = save_duration;
  pkt->pos = save_pos;
  if (new_size) {
    *new_size = new_len;
  }
  return 0;
}

} // namespace

extern "C" void ffmpeg_set_trace_path(const char *path) {
  if (path) {
    g_trace_path = path;
  }
}

/** r228：重封装本体（带打开参数）。ffmpeg_remux 传 nullptr；ffmpeg_download_hls
 * 传带 user_agent/headers/timeout 的字典，让 FFmpeg 自己走 HTTPS 拉 HLS。 */
static int remux_impl(const char *input, const char *output, AVDictionary *opts,
                      char *errbuf, size_t errbuf_size) {
  AVFormatContext *in_ctx = nullptr;
  AVFormatContext *out_ctx = nullptr;
  AVPacket *pkt = nullptr;
  int ret = 0;
  int pkt_count = 0; // 声明放函数顶部：后面的 goto done 不能跳过带初始化的变量声明
  int *stream_map = nullptr; // 输入流序号 -> 输出流序号（-1 表示跳过，非音视频流不进输出）
  int copied = 0;            // 实际复制的流数
  int skipped = 0;           // 跳过的流数
  int video_conv_logged = 0; // 首个视频包的 Annex B 转 AVCC 追踪只记一次
  int audio_conv_logged = 0; // 首个音频包的去 ADTS 头追踪只记一次
  int conv_old = 0;          // 样本格式转换前包字节数
  int conv_new = 0;          // 样本格式转换后包字节数

  trace_maybe_truncate();
  trace_line("remux 开始 input=%s output=%s", input, output);
  ret = avformat_open_input(&in_ctx, input, nullptr, &opts);
  // 打开时没消费完的选项（识别不了的键）由调用方留着的字典收走，这里释放剩余项
  if (opts) {
    av_dict_free(&opts);
  }
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "打开输入失败");
    trace_line("remux 打开输入失败 ret=%d", ret);
    return ret;
  }
  trace_line("remux 打开输入成功");
  // r160：加大探测。find_stream_info 默认只读少量包就停，抽不出 SPS/PPS/ASC 时 extradata
  // 为空，MP4 写头需要它；多读一些，提高抽出 extradata 的概率。
  in_ctx->probesize = 10 * 1024 * 1024;
  in_ctx->max_analyze_duration = 10 * AV_TIME_BASE;
  trace_line("remux 探测加大 probesize=10MB max_analyze_duration=10s");
  ret = avformat_find_stream_info(in_ctx, nullptr);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "读取流信息失败");
    trace_line("remux 读取流信息失败 ret=%d", ret);
    goto done;
  }
  trace_line("remux 流信息 nb_streams=%u", in_ctx->nb_streams);
  // r159：记每条输入流的 extradata 与 time_base，定位写输出头崩溃（extradata 缺失或 time_base 0/0）。
  for (unsigned int i = 0; i < in_ctx->nb_streams; i++) {
    AVStream *st = in_ctx->streams[i];
    const char *cn = avcodec_get_name(st->codecpar->codec_id);
    if (!cn) {
      cn = "?";
    }
    trace_line("remux 输入流 %u 类型=%d(%s) 编码=%d(%s) extradata=%d time_base=%d/%d", i,
               (int)st->codecpar->codec_type, av_get_media_type_string(st->codecpar->codec_type),
               (int)st->codecpar->codec_id, cn, st->codecpar->extradata_size,
               st->time_base.num, st->time_base.den);
    // r163：补记轨道参数（视频宽高 / 音频采样率与声道），定位转出 MP4 无法播放
    //（轨道头里宽高 0×0 或采样率 0 会让播放器报文件受损）。
    if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
      trace_line("remux 输入流 %u 参数：宽=%d 高=%d", i, st->codecpar->width,
                 st->codecpar->height);
    } else if (st->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
      trace_line("remux 输入流 %u 参数：采样率=%d 声道=%d", i, st->codecpar->sample_rate,
                 st->codecpar->ch_layout.nb_channels);
    }
  }
  // r160：解析器补 extradata。find_stream_info 没抽出 SPS/PPS（H.264）或 ASC（AAC）时，
  // MP4 写头需要它；用解析器读包补。补不上不崩，留给 r159 写头前校验兜底（退回系统转码）。
  for (unsigned int i = 0; i < in_ctx->nb_streams; i++) {
    AVStream *st = in_ctx->streams[i];
    enum AVCodecID codec_id = st->codecpar->codec_id;
    if ((st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO ||
         st->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) &&
        (codec_id == AV_CODEC_ID_H264 || codec_id == AV_CODEC_ID_HEVC ||
         codec_id == AV_CODEC_ID_AV1 || codec_id == AV_CODEC_ID_AAC) &&
        st->codecpar->extradata_size == 0) {
      trace_line("remux 流 %u 缺 extradata（编码=%d），尝试解析器补", i, (int)codec_id);
      ret = fill_extradata_with_parser(in_ctx, i);
      if (ret < 0) {
        // r161：解析器对这个 .ts 不起作用（h264/aac 两条流都失败），改手动从包数据里抽
        // extradata（H.264 拼 AVCC、AAC 拼 AudioSpecificConfig）；仍补不上就留给
        // r159 写头前校验兜底（退回系统转码）。
        trace_line("remux 流 %u 解析器补 extradata 失败 ret=%d，尝试手动补", i, ret);
        ret = fill_extradata_manual(in_ctx, i);
        if (ret < 0) {
          trace_line("remux 流 %u 手动补 extradata 也失败 ret=%d，继续（写头前校验会兜底）", i,
                     ret);
        }
      }
      // 位置保险：无论哪一步成败，确认回到开头；回不去就直接失败走系统转码，
      // 不从半截位置重封装（会出截断文件）。
      ret = av_seek_frame(in_ctx, -1, 0, AVSEEK_FLAG_BACKWARD);
      if (ret < 0) {
        trace_line("remux 流 %u 补 extradata 后回开头失败，主动失败走系统转码", i);
        set_err(errbuf, errbuf_size, ret, "补 extradata 后无法回到文件开头");
        goto done;
      }
    }
  }
  ret = avformat_alloc_output_context2(&out_ctx, nullptr, nullptr, output);
  if (ret < 0 || !out_ctx) {
    set_err(errbuf, errbuf_size, ret, "创建输出失败");
    trace_line("remux 创建输出失败 ret=%d", ret);
    goto done;
  }
  trace_line("remux 创建输出成功");
  // r162：alloc_output_context2 只建上下文、不打开输出文件；pb 为 NULL 时写头会崩
  //（r155/r157/r158 写头崩、r161 extradata 齐全后仍崩，都是这个原因）。必须显式打开
  // 输出文件，拿到可写的 pb，再建输出流、写头。
  ret = avio_open(&out_ctx->pb, output, AVIO_FLAG_WRITE);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "打开输出失败");
    trace_line("remux 打开输出失败 ret=%d", ret);
    goto done;
  }
  trace_line("remux 打开输出成功");
  // r158：只复制音视频流。HLS 的 .ts 里常有一条 timed ID3 元数据流（AVMEDIA_TYPE_DATA），
  // MP4 封装器处理不了这种流，avformat_write_header 里崩；直接跳过，不建输出流。
  stream_map = new int[in_ctx->nb_streams];
  for (unsigned int i = 0; i < in_ctx->nb_streams; i++) {
    AVStream *in_stream = in_ctx->streams[i];
    enum AVMediaType type = in_stream->codecpar->codec_type;
    enum AVCodecID codec_id = in_stream->codecpar->codec_id;
    const char *codec_name = avcodec_get_name(codec_id);
    if (!codec_name) {
      codec_name = "?";
    }
    trace_line("remux 流 %u 类型=%d(%s) 编码=%d(%s)", i, (int)type,
               av_get_media_type_string(type), (int)codec_id, codec_name);
    if (type != AVMEDIA_TYPE_VIDEO && type != AVMEDIA_TYPE_AUDIO) {
      stream_map[i] = -1;
      skipped++;
      trace_line("remux 跳过流 %u（类型=%d(%s) 编码=%d(%s)）", i, (int)type,
                 av_get_media_type_string(type), (int)codec_id, codec_name);
      continue;
    }
    ret = copy_stream_params(out_ctx, in_stream);
    if (ret < 0) {
      set_err(errbuf, errbuf_size, ret, "复制流参数失败");
      trace_line("remux 复制流参数失败 ret=%d", ret);
      goto done;
    }
    stream_map[i] = static_cast<int>(out_ctx->nb_streams - 1);
    copied++;
    AVStream *out_stream = out_ctx->streams[stream_map[i]];
    trace_line("remux 复制流 %u 完成（输出流 %d time_base=%d/%d）", i, stream_map[i],
               out_stream->time_base.num, out_stream->time_base.den);
    // r163：补记输出流的轨道参数，确认写进 MP4 轨道头的不是 0。
    if (in_stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
      trace_line("remux 复制流 %u 完成（输出流 %d 宽=%d 高=%d）", i, stream_map[i],
                 out_stream->codecpar->width, out_stream->codecpar->height);
    } else {
      trace_line("remux 复制流 %u 完成（输出流 %d 采样率=%d 声道=%d）", i, stream_map[i],
                 out_stream->codecpar->sample_rate, out_stream->codecpar->ch_layout.nb_channels);
    }
  }
  trace_line("remux 共复制 %d 条流，跳过 %d 条", copied, skipped);
  // r159：写输出头前校验。MP4 写 avcC/esds 需要视频/音频流的 extradata（H.264 SPS/PPS、
  // AAC AudioSpecificConfig）；缺失时 avformat_write_header 可能崩。缺了就主动失败，
  // 走系统转码兜底，不调 write_header。
  for (unsigned int i = 0; i < in_ctx->nb_streams; i++) {
    if (stream_map[i] < 0) {
      continue;
    }
    AVStream *in_stream = in_ctx->streams[i];
    enum AVCodecID codec_id = in_stream->codecpar->codec_id;
    if ((codec_id == AV_CODEC_ID_H264 || codec_id == AV_CODEC_ID_HEVC ||
         codec_id == AV_CODEC_ID_AV1 || codec_id == AV_CODEC_ID_AAC) &&
        in_stream->codecpar->extradata_size == 0) {
      trace_line("remux 流 %u 缺 extradata，主动失败走系统转码（编码=%d）", i, (int)codec_id);
      ret = AVERROR_INVALIDDATA;
      set_err(errbuf, errbuf_size, ret, "流缺 extradata，无法写 MP4 头");
      goto done;
    }
  }
  ret = avformat_write_header(out_ctx, nullptr);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "写输出头失败");
    trace_line("remux 写输出头失败 ret=%d", ret);
    goto done;
  }
  trace_line("remux 写输出头成功");
  pkt = av_packet_alloc();
  if (!pkt) {
    ret = AVERROR(ENOMEM);
    set_err(errbuf, errbuf_size, ret, "分配包失败");
    trace_line("remux 分配包失败");
    goto done;
  }
  pkt_count = 0;
  while ((ret = av_read_frame(in_ctx, pkt)) >= 0) {
    pkt_count++;
    if (pkt_count % 200 == 0) {
      trace_line("remux 已读 %d 包", pkt_count);
    }
    // r158：输出流序号与输入流序号不再一一对应（跳过的流不进输出），必须查表重映射；
    // 跳过的流（元数据等）的包直接丢弃；序号越界的包也丢弃，防损坏文件越界访问。
    if (pkt->stream_index < 0 || (unsigned int)pkt->stream_index >= in_ctx->nb_streams) {
      av_packet_unref(pkt);
      continue;
    }
    int out_index = stream_map[pkt->stream_index];
    if (out_index < 0) {
      av_packet_unref(pkt);
      continue;
    }
    AVStream *in_stream = in_ctx->streams[pkt->stream_index];
    AVStream *out_stream = out_ctx->streams[out_index];
    pkt->stream_index = out_index;
    av_packet_rescale_ts(pkt, in_stream->time_base, out_stream->time_base);
    // r163：样本格式转换。.ts 里的 H.264 是 Annex B（起始码）、AAC 是 ADTS
    //（带帧头），MP4 要求 H.264 为 AVCC（4 字节长度前缀）、AAC 为裸帧；
    // r162 把包原样写进 MP4，播放器解不出样本，报“格式不支持或文件受损”。
    // 放在 rescale 之后、写帧之前；转换失败走错误路径退回系统转码，不崩。
    ret = convert_packet_for_mp4(pkt, in_stream->codecpar->codec_id, &conv_old, &conv_new);
    if (ret < 0) {
      set_err(errbuf, errbuf_size, ret, "样本格式转换失败");
      trace_line("remux 样本格式转换失败 ret=%d", ret);
      goto done;
    }
    if (ret == 0) {
      if (in_stream->codecpar->codec_id == AV_CODEC_ID_H264) {
        if (!video_conv_logged) {
          trace_line("remux 视频包 Annex B 转 AVCC：旧=%d 字节 新=%d 字节", conv_old, conv_new);
          video_conv_logged = 1;
        }
      } else if (in_stream->codecpar->codec_id == AV_CODEC_ID_AAC) {
        if (!audio_conv_logged) {
          trace_line("remux 音频包去 ADTS 头：旧=%d 字节 新=%d 字节", conv_old, conv_new);
          audio_conv_logged = 1;
        }
      }
    }
    pkt->pos = -1;
    ret = av_interleaved_write_frame(out_ctx, pkt);
    av_packet_unref(pkt);
    if (ret < 0) {
      set_err(errbuf, errbuf_size, ret, "写分片失败");
      trace_line("remux 写分片失败 ret=%d", ret);
      goto done;
    }
  }
  // av_read_frame 返回 <0 只是读完了（EOF），不是错误；只有真正的写失败才算失败
  trace_line("remux 读完，共 %d 包", pkt_count);
  ret = av_write_trailer(out_ctx);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "写输出尾失败");
    trace_line("remux 写输出尾失败 ret=%d", ret);
    goto done;
  }
  trace_line("remux 写输出尾成功");
  ret = 0;

done:
  if (ret != 0) {
    trace_line("remux 失败 ret=%d %s", ret, errbuf);
  } else {
    trace_line("remux 正常结束");
  }
  if (pkt) {
    av_packet_free(&pkt);
  }
  delete[] stream_map;
  if (out_ctx) {
    if (out_ctx->oformat && !(out_ctx->oformat->flags & AVFMT_NOFILE)) {
      avio_closep(&out_ctx->pb);
    }
    avformat_free_context(out_ctx);
  }
  if (in_ctx) {
    avformat_close_input(&in_ctx);
  }
  trace_line("remux 清理完成");
  return ret;
}

extern "C" int ffmpeg_remux(const char *input, const char *output,
                            char *errbuf, size_t errbuf_size) {
  return remux_impl(input, output, nullptr, errbuf, errbuf_size);
}

/**
 * r228：FFmpeg 直接拉 HLS（m3u8）并流复制转 MP4。清单解析、分片拉取、AES 解密、
 * fMP4/TS 拼合全由 FFmpeg 的 HLS 解复用器做；HTTPS 走 OpenSSL（指纹常见，CDN
 * 不大可能一刀切拦；原生 @ohos.net.http 的罕见指纹才被 403）。
 * headers 是 "Key: Value\r\n..." 串（ArkTS 侧把 Referer/Cookie/UA 拼好传进来）；
 * User-Agent 单独走 user_agent 选项，其余拼进 headers 选项。成功返回 0。
 * 注意：这里不处理断点续传/暂停/取消——HLS 整条一次拉完，失败由上层落回分段流程。
 */
extern "C" int ffmpeg_download_hls(const char *url, const char *output, const char *headers,
                                   char *errbuf, size_t errbuf_size) {
  avformat_network_init();
  AVDictionary *opts = nullptr;
  // 超时 30s（微秒）；断线自动重连（HLS 分片多，偶发断线不直接失败）
  av_dict_set(&opts, "timeout", "30000000", 0);
  av_dict_set(&opts, "reconnect", "1", 0);
  av_dict_set(&opts, "reconnect_at_eof", "1", 0);
  av_dict_set(&opts, "reconnect_streamed", "1", 0);
  av_dict_set(&opts, "reconnect_delay_max", "5", 0);
  if (headers && headers[0]) {
    // 逐行拆 "Key: Value"：User-Agent 走 user_agent，其余拼进 headers 选项
    std::string all(headers);
    std::string extra;
    size_t pos = 0;
    while (pos < all.size()) {
      size_t eol = all.find("\r\n", pos);
      std::string line = (eol == std::string::npos)
          ? all.substr(pos) : all.substr(pos, eol - pos);
      if (eol == std::string::npos) {
        pos = all.size();
      } else {
        pos = eol + 2;
      }
      size_t colon = line.find(':');
      if (colon == std::string::npos) {
        continue;
      }
      std::string key = line.substr(0, colon);
      std::string val = line.substr(colon + 1);
      // 去掉值前后的空白
      size_t s = val.find_first_not_of(" \t");
      size_t e = val.find_last_not_of(" \t\r");
      if (s == std::string::npos) {
        continue;
      }
      val = val.substr(s, e - s + 1);
      // key 大小写不敏感地比 User-Agent
      std::string lower = key;
      for (size_t i = 0; i < lower.size(); i++) {
        if (lower[i] >= 'A' && lower[i] <= 'Z') {
          lower[i] = (char)(lower[i] - 'A' + 'a');
        }
      }
      if (lower == "user-agent") {
        av_dict_set(&opts, "user_agent", val.c_str(), 0);
      } else {
        extra += key + ": " + val + "\r\n";
      }
    }
    if (!extra.empty()) {
      av_dict_set(&opts, "headers", extra.c_str(), 0);
    }
  }
  trace_line("downloadHls 开始 url=%s output=%s", url, output);
  int ret = remux_impl(url, output, opts, errbuf, errbuf_size);
  if (ret < 0) {
    trace_line("downloadHls 失败 ret=%d %s", ret, errbuf ? errbuf : "");
  } else {
    trace_line("downloadHls 成功");
  }
  return ret;
}

namespace {

/** 一个输入源（视频或音频）：当前待写的那包 + 它对应的输出流序号。 */
struct MergeSource {
  AVFormatContext *ctx = nullptr;
  AVPacket *pkt = nullptr;      // 当前包（已读未写），没有为 nullptr
  bool eof = false;
  int *stream_map = nullptr;    // 输入流序号 -> 输出流序号（-1 表示不采用）
};

/** 读下一包到 src->pkt（EOF 时 eof=true）。成功/读完返回 0，真正出错返回 <0。 */
int merge_read_next(MergeSource *src) {
  if (src->eof) {
    return 0;
  }
  if (!src->pkt) {
    src->pkt = av_packet_alloc();
    if (!src->pkt) {
      return AVERROR(ENOMEM);
    }
  }
  int ret = av_read_frame(src->ctx, src->pkt);
  if (ret < 0) {
    src->eof = true;
    av_packet_unref(src->pkt);
    return 0;
  }
  return 0;
}

/** 当前包的 DTS（统一换算成微秒），没有包/EOF 返回 INT64_MAX。 */
int64_t merge_pkt_dts_us(MergeSource *src) {
  if (src->eof || !src->pkt) {
    return INT64_MAX;
  }
  AVStream *st = src->ctx->streams[src->pkt->stream_index];
  int64_t dts = src->pkt->dts;
  if (dts == AV_NOPTS_VALUE) {
    dts = src->pkt->pts;
  }
  if (dts == AV_NOPTS_VALUE) {
    return 0;
  }
  return av_rescale_q(dts, st->time_base, AV_TIME_BASE_Q);
}

} // namespace

extern "C" int ffmpeg_merge(const char *video, const char *audio, const char *output,
                            char *errbuf, size_t errbuf_size) {
  MergeSource vsrc{};
  MergeSource asrc{};
  AVFormatContext *out_ctx = nullptr;
  int ret = 0;

  trace_maybe_truncate();
  trace_line("merge 开始 video=%s audio=%s output=%s", video, audio, output);
  ret = avformat_open_input(&vsrc.ctx, video, nullptr, nullptr);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "打开视频输入失败");
    trace_line("merge 打开视频输入失败 ret=%d", ret);
    return ret;
  }
  ret = avformat_find_stream_info(vsrc.ctx, nullptr);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "读取视频流信息失败");
    goto done;
  }
  ret = avformat_open_input(&asrc.ctx, audio, nullptr, nullptr);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "打开音频输入失败");
    goto done;
  }
  ret = avformat_find_stream_info(asrc.ctx, nullptr);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "读取音频流信息失败");
    goto done;
  }
  ret = avformat_alloc_output_context2(&out_ctx, nullptr, nullptr, output);
  if (ret < 0 || !out_ctx) {
    set_err(errbuf, errbuf_size, ret, "创建输出失败");
    goto done;
  }
  // r162：同 remux，alloc_output_context2 不打开输出文件；pb 为 NULL 时写头会崩。
  ret = avio_open(&out_ctx->pb, output, AVIO_FLAG_WRITE);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "打开输出失败");
    trace_line("merge 打开输出失败 ret=%d", ret);
    goto done;
  }
  trace_line("merge 打开输出成功");
  // 视频输入的流 -> 输出（只取视频流；音频流丢弃，用音频输入那条）
  vsrc.stream_map = new int[vsrc.ctx->nb_streams];
  for (unsigned int i = 0; i < vsrc.ctx->nb_streams; i++) {
    AVStream *in_stream = vsrc.ctx->streams[i];
    if (in_stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
      ret = copy_stream_params(out_ctx, in_stream);
      if (ret < 0) {
        set_err(errbuf, errbuf_size, ret, "复制视频流参数失败");
        goto done;
      }
      vsrc.stream_map[i] = static_cast<int>(out_ctx->nb_streams - 1);
    } else {
      vsrc.stream_map[i] = -1;
    }
  }
  // 音频输入的流 -> 输出（只取音频流）
  asrc.stream_map = new int[asrc.ctx->nb_streams];
  for (unsigned int i = 0; i < asrc.ctx->nb_streams; i++) {
    AVStream *in_stream = asrc.ctx->streams[i];
    if (in_stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
      ret = copy_stream_params(out_ctx, in_stream);
      if (ret < 0) {
        set_err(errbuf, errbuf_size, ret, "复制音频流参数失败");
        goto done;
      }
      asrc.stream_map[i] = static_cast<int>(out_ctx->nb_streams - 1);
    } else {
      asrc.stream_map[i] = -1;
    }
  }
  ret = avformat_write_header(out_ctx, nullptr);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "写输出头失败");
    goto done;
  }
  // 两路按 DTS 交错写：每次写 DTS 更小的那包，再从那路读下一包
  ret = merge_read_next(&vsrc);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "读视频包失败");
    goto done;
  }
  ret = merge_read_next(&asrc);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "读音频包失败");
    goto done;
  }
  while (!vsrc.eof || !asrc.eof) {
    MergeSource *src = nullptr;
    int64_t v_dts = merge_pkt_dts_us(&vsrc);
    int64_t a_dts = merge_pkt_dts_us(&asrc);
    src = (v_dts <= a_dts) ? &vsrc : &asrc;
    if (src->eof || !src->pkt) {
      // 这一路读完了，换另一路；两路都完就退出
      if (vsrc.eof && asrc.eof) {
        break;
      }
      src = src == &vsrc ? &asrc : &vsrc;
      if (src->eof || !src->pkt) {
        break;
      }
    }
    int out_index = src->stream_map[src->pkt->stream_index];
    if (out_index < 0) {
      // 不采用的流（视频输入里的音频等）：丢弃，读下一包
      av_packet_unref(src->pkt);
      ret = merge_read_next(src);
      if (ret < 0) {
        set_err(errbuf, errbuf_size, ret, "读包失败");
        goto done;
      }
      continue;
    }
    AVStream *in_stream = src->ctx->streams[src->pkt->stream_index];
    AVStream *out_stream = out_ctx->streams[out_index];
    src->pkt->stream_index = out_index;
    av_packet_rescale_ts(src->pkt, in_stream->time_base, out_stream->time_base);
    src->pkt->pos = -1;
    ret = av_interleaved_write_frame(out_ctx, src->pkt);
    av_packet_unref(src->pkt);
    if (ret < 0) {
      set_err(errbuf, errbuf_size, ret, "写分片失败");
      goto done;
    }
    ret = merge_read_next(src);
    if (ret < 0) {
      set_err(errbuf, errbuf_size, ret, "读包失败");
      goto done;
    }
  }
  ret = av_write_trailer(out_ctx);
  if (ret < 0) {
    set_err(errbuf, errbuf_size, ret, "写输出尾失败");
    goto done;
  }
  ret = 0;

done:
  if (ret != 0) {
    trace_line("merge 失败 ret=%d %s", ret, errbuf);
  } else {
    trace_line("merge 正常结束");
  }
  if (vsrc.pkt) {
    av_packet_free(&vsrc.pkt);
  }
  if (asrc.pkt) {
    av_packet_free(&asrc.pkt);
  }
  delete[] vsrc.stream_map;
  delete[] asrc.stream_map;
  if (out_ctx) {
    if (out_ctx->oformat && !(out_ctx->oformat->flags & AVFMT_NOFILE)) {
      avio_closep(&out_ctx->pb);
    }
    avformat_free_context(out_ctx);
  }
  if (vsrc.ctx) {
    avformat_close_input(&vsrc.ctx);
  }
  if (asrc.ctx) {
    avformat_close_input(&asrc.ctx);
  }
  trace_line("merge 清理完成");
  return ret;
}
