// @windowkit/appkit videocodec.mm — H.264 and HEVC encoded and decoded a
// frame at a time by VideoToolbox, for a renderer's real-time video: a
// WebRTC sender and receiver, which hand a codec one frame and want its
// bytes back, where player.mm plays a whole file.
//
// - videoCodecSupport() -> { encode: [Codec], decode: [Codec] }, synchronous,
//   asking nothing that prompts: `Codec` is { codec: 'h264'|'hevc', profiles,
//   hardware }. Encoders from VTCopyVideoEncoderList; decoders H.264 always
//   (VideoToolbox decodes it in software where no hardware does), HEVC where
//   VTIsHardwareDecodeSupported says so.
// - createVideoEncoder({ codec, profile, width, height, frameRate, bitRate,
//   maxBitRate, keyFrameInterval, maxSliceBytes, realTime, hardware },
//   onOutput) -> id. `profile` is 'constrained-baseline', 'baseline', 'main'
//   or 'high' for H.264 and 'main' for HEVC; `hardware` is 'prefer' (the
//   default), 'require' or 'deny'. onOutput(null, { data, key, time }) for
//   each frame it codes, `data` Annex-B with the parameter sets (SPS and PPS,
//   or VPS, SPS and PPS) in front of every key frame, `time` the number the
//   frame was handed in with; onOutput(null, { dropped: true, time }) for one
//   the encoder let go; onOutput(error) where a frame failed. One answer a
//   frame, in the order they were handed in. `maxSliceBytes` is a limit the
//   encoder has to hold H.264's slices to, for RTP's packetization mode 0;
//   an encoder that has no such limit refuses it with a throw rather than
//   ignore it, and no H.264 encoder on macOS 26 has one: each answers
//   kVTPropertyNotSupportedErr. Nor does HEVC take it.
// - videoEncode(id, frame, time, { key }) -> bool: `frame` is { format:
//   'I420'|'NV12', width, height, planes: [Uint8Array], strides: [number] },
//   copied before the call returns. `key` asks for a key frame. True when it
//   was taken, and its answer will come; false where the encoder is closed,
//   and none will; a throw where it was refused at the call, saying why.
// - videoEncoderConfigure(id, { bitRate, maxBitRate, frameRate }).
// - closeVideoEncoder(id).
// - createVideoDecoder({ codec }, onOutput) -> id. onOutput(null, { format:
//   'I420', width, height, planes, strides, time }) for each picture, {
//   dropped: true, time } for a frame it let go; onOutput(error) where a frame
//   did not decode, which is a decoder's ask for a key frame. One answer a
//   frame, in order: WebRTC's streams have no frames out of order.
// - videoDecode(id, data, time) -> bool: one access unit, Annex-B, as
//   videoEncode answers: true taken, false closed, a throw refused. The
//   decoder makes its format description from the parameter sets it finds,
//   and makes it again where they change, which a new size does.
// - closeVideoDecoder(id).
//
// Nothing here needs AppKit, the UI thread or a window server: the verbs run
// on the calling thread, a worker's or a process's with no NSApplication (a
// react-x11 <Frame> pane), and VideoToolbox codes on threads of its own. What
// it codes is handed back through a threadsafe function of the calling
// environment's, which holds that environment's loop open only while frames
// are in flight, so a codec left open keeps no process alive.

#include <napi.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <atomic>
#include <cmath>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "channel.h"

// ---------------------------------------------------------------------------
// small things
// ---------------------------------------------------------------------------

static const uint8_t kStartCode[4] = {0, 0, 0, 1};

static bool OptNum(Napi::Object o, const char* k, double* out) {
  if (!o.Has(k)) return false;
  Napi::Value v = o.Get(k);
  if (!v.IsNumber()) return false;
  double d = v.As<Napi::Number>().DoubleValue();
  if (!std::isfinite(d)) return false;
  *out = d;
  return true;
}

static std::string OptStr(Napi::Object o, const char* k, const char* fallback) {
  if (!o.Has(k)) return fallback;
  Napi::Value v = o.Get(k);
  return v.IsString() ? v.As<Napi::String>().Utf8Value() : fallback;
}

static std::string StatusText(const char* what, OSStatus st) {
  return std::string(what) + " failed (OSStatus " + std::to_string((int)st) + ")";
}

// The NAL units of an Annex-B stream, start codes taken off: each [begin, end).
static std::vector<std::pair<const uint8_t*, const uint8_t*>> NalUnits(const uint8_t* p,
                                                                      size_t n) {
  std::vector<std::pair<const uint8_t*, const uint8_t*>> out;
  size_t i = 0;
  auto startAt = [&](size_t at, size_t* len) -> bool {
    if (at + 3 <= n && p[at] == 0 && p[at + 1] == 0 && p[at + 2] == 1) {
      *len = 3;
      return true;
    }
    if (at + 4 <= n && p[at] == 0 && p[at + 1] == 0 && p[at + 2] == 0 && p[at + 3] == 1) {
      *len = 4;
      return true;
    }
    return false;
  };
  size_t len = 0;
  while (i < n && !startAt(i, &len)) i++;
  while (i < n) {
    size_t begin = i + len;
    size_t j = begin;
    size_t next = 0;
    while (j < n && !startAt(j, &next)) j++;
    size_t end = j;
    // trailing zeros belong to the next start code
    while (end > begin && p[end - 1] == 0) end--;
    if (end > begin) out.push_back({p + begin, p + end});
    i = j;
    len = next;
  }
  return out;
}

// ---------------------------------------------------------------------------
// what a codec hands back, across to its environment
// ---------------------------------------------------------------------------

struct Output {
  std::string error;  // empty when it is a frame
  std::vector<uint8_t> data;  // an encoder's bytes
  bool key = false;
  double time = 0;
  // a decoder's picture, I420
  int width = 0, height = 0;
  std::vector<uint8_t> planes[3];
  int strides[3] = {0, 0, 0};
  bool picture = false;
  bool dropped = false;  // the codec let the frame go, with no error
};

// One codec's line to the environment that made it: a threadsafe function
// over its onOutput, ref'd while frames are in flight and unref'd when none
// are, so an idle codec holds nobody's loop open.
class Line : public std::enable_shared_from_this<Line> {
 public:
  bool Open(Napi::Env env, Napi::Function cb, const char* name) {
    env_ = env;
    tsfn_ = CALTsfn::New(env, cb, name);
    if (env.IsExceptionPending()) return false;
    Unref();
    return true;
  }
  // On the environment's thread, as a frame is handed over, and Idle as one
  // the codec refused at the call is taken back.
  void Busy() {
    if (inFlight_++ == 0) Ref();
  }
  void Idle() { Done(); }
  // From any thread: the output queued for the environment's thread. The
  // frame it answers is done with there.
  void Send(Output* out, std::shared_ptr<std::atomic<bool>> closed) {
    struct Box {
      Output* out;
      std::shared_ptr<Line> line;
      std::shared_ptr<std::atomic<bool>> closed;
    };
    Box* box = new Box{out, shared_from_this(), closed};
    bool queued = tsfn_.Use(false, [box](napi_threadsafe_function f) {
      return Napi::ThreadSafeFunction(f).NonBlockingCall(
          box, [](Napi::Env env, Napi::Function cb, Box* b) {
            std::unique_ptr<Box> hold(b);
            std::unique_ptr<Output> out(b->out);
            if (b->closed->load()) return;
            b->line->Done();
            if (!CALCanCallIntoJS(env)) return;
            Napi::Value v = Materialize(env, *out);
            if (!out->error.empty()) {
              CALCallJS(env, cb, {Napi::Error::New(env, out->error).Value()});
            } else {
              CALCallJS(env, cb, {env.Null(), v});
            }
          });
    });
    if (!queued) {
      delete box->out;
      delete box;
    }
  }
  // On the environment's thread: the function let go, after the codec.
  void Close() { tsfn_.Release(); }

 private:
  void Done() {
    if (inFlight_ > 0 && --inFlight_ == 0) Unref();
  }
  void Ref() {
    napi_env e = env_;
    tsfn_.Use(false, [e](napi_threadsafe_function f) { return napi_ref_threadsafe_function(e, f); });
  }
  void Unref() {
    napi_env e = env_;
    tsfn_.Use(false,
              [e](napi_threadsafe_function f) { return napi_unref_threadsafe_function(e, f); });
  }
  static Napi::Value Materialize(Napi::Env env, const Output& o) {
    if (!o.error.empty()) return env.Undefined();
    Napi::Object r = Napi::Object::New(env);
    if (o.dropped) {
      r.Set("dropped", true);
    } else if (o.picture) {
      r.Set("format", "I420");
      r.Set("width", o.width);
      r.Set("height", o.height);
      Napi::Array planes = Napi::Array::New(env, 3);
      Napi::Array strides = Napi::Array::New(env, 3);
      for (uint32_t i = 0; i < 3; i++) {
        Napi::Uint8Array a = Napi::Uint8Array::New(env, o.planes[i].size());
        if (!o.planes[i].empty()) memcpy(a.Data(), o.planes[i].data(), o.planes[i].size());
        planes.Set(i, a);
        strides.Set(i, o.strides[i]);
      }
      r.Set("planes", planes);
      r.Set("strides", strides);
    } else {
      Napi::Uint8Array a = Napi::Uint8Array::New(env, o.data.size());
      if (!o.data.empty()) memcpy(a.Data(), o.data.data(), o.data.size());
      r.Set("data", a);
      r.Set("key", o.key);
    }
    r.Set("time", o.time);
    return r;
  }

  napi_env env_ = nullptr;
  CALTsfn tsfn_;
  int inFlight_ = 0;  // the environment's thread only
};

// ---------------------------------------------------------------------------
// support
// ---------------------------------------------------------------------------

static Napi::Object CodecRow(Napi::Env env, const char* codec,
                             std::initializer_list<const char*> profiles, bool hardware) {
  Napi::Object o = Napi::Object::New(env);
  o.Set("codec", codec);
  Napi::Array p = Napi::Array::New(env, profiles.size());
  uint32_t i = 0;
  for (const char* name : profiles) p.Set(i++, name);
  o.Set("profiles", p);
  o.Set("hardware", hardware);
  return o;
}

static Napi::Value VideoCodecSupport(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  bool h264 = false, h264Hw = false, hevc = false, hevcHw = false;
  CFArrayRef list = nullptr;
  if (VTCopyVideoEncoderList(nullptr, &list) == noErr && list) {
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
      CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
      CFNumberRef type = (CFNumberRef)CFDictionaryGetValue(d, kVTVideoEncoderList_CodecType);
      int32_t t = 0;
      if (!type || !CFNumberGetValue(type, kCFNumberSInt32Type, &t)) continue;
      bool hw = false;
      if (@available(macOS 10.15, *)) {
        CFBooleanRef b =
            (CFBooleanRef)CFDictionaryGetValue(d, kVTVideoEncoderList_IsHardwareAccelerated);
        hw = b && CFBooleanGetValue(b);
      }
      if (t == kCMVideoCodecType_H264) {
        h264 = true;
        h264Hw = h264Hw || hw;
      } else if (t == kCMVideoCodecType_HEVC) {
        hevc = true;
        hevcHw = hevcHw || hw;
      }
    }
    CFRelease(list);
  }
  Napi::Array encode = Napi::Array::New(env);
  uint32_t n = 0;
  if (h264) {
    encode.Set(n++, CodecRow(env, "h264", {"constrained-baseline", "baseline", "main", "high"},
                             h264Hw));
  }
  if (hevc) encode.Set(n++, CodecRow(env, "hevc", {"main"}, hevcHw));

  Napi::Array decode = Napi::Array::New(env);
  n = 0;
  decode.Set(n++, CodecRow(env, "h264", {"constrained-baseline", "baseline", "main", "high"},
                           VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)));
  if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
    decode.Set(n++, CodecRow(env, "hevc", {"main"}, true));
  }
  Napi::Object r = Napi::Object::New(env);
  r.Set("encode", encode);
  r.Set("decode", decode);
  return r;
}

// ---------------------------------------------------------------------------
// the encoder
// ---------------------------------------------------------------------------

struct Encoder {
  VTCompressionSessionRef session = nullptr;
  CMVideoCodecType type = kCMVideoCodecType_H264;
  int width = 0, height = 0;
  std::shared_ptr<Line> line = std::make_shared<Line>();
  std::shared_ptr<std::atomic<bool>> closed = std::make_shared<std::atomic<bool>>(false);
};

static std::mutex gCodecsMu;
static std::map<double, std::shared_ptr<Encoder>> gEncoders;
static std::atomic<double> gNextCodec{0};
static double NextId() {
  double next = gNextCodec.load();
  while (!gNextCodec.compare_exchange_weak(next, next + 1)) {
  }
  return next + 1;
}

static std::shared_ptr<Encoder> FindEncoder(double id) {
  std::lock_guard<std::mutex> l(gCodecsMu);
  auto it = gEncoders.find(id);
  return it == gEncoders.end() ? nullptr : it->second;
}

// The parameter sets of a format description, each written Annex-B.
static void AppendParameterSets(CMFormatDescriptionRef fmt, CMVideoCodecType type,
                                std::vector<uint8_t>& out) {
  size_t count = 0;
  OSStatus st;
  if (type == kCMVideoCodecType_HEVC) {
    if (@available(macOS 10.13, *)) {
      st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, nullptr, nullptr, &count,
                                                              nullptr);
    } else {
      return;
    }
  } else {
    st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, nullptr, nullptr, &count,
                                                            nullptr);
  }
  if (st != noErr) return;
  for (size_t i = 0; i < count; i++) {
    const uint8_t* p = nullptr;
    size_t n = 0;
    if (type == kCMVideoCodecType_HEVC) {
      if (@available(macOS 10.13, *)) {
        st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &p, &n, nullptr, nullptr);
      }
    } else {
      st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &p, &n, nullptr, nullptr);
    }
    if (st != noErr || !p) continue;
    out.insert(out.end(), kStartCode, kStartCode + 4);
    out.insert(out.end(), p, p + n);
  }
}

static void EncodedFrame(void* outputRef, void* frameRef, OSStatus status,
                         VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
  Encoder* enc = static_cast<Encoder*>(outputRef);
  std::unique_ptr<double> time(static_cast<double*>(frameRef));
  if (enc->closed->load()) return;
  Output* out = new Output();
  out->time = time ? *time : 0;
  if (status != noErr) {
    out->error = StatusText("VTCompressionSessionEncodeFrame", status);
    enc->line->Send(out, enc->closed);
    return;
  }
  if (!sample || (flags & kVTEncodeInfo_FrameDropped)) {
    // a frame the encoder dropped is answered as dropped: nothing to send
    out->dropped = true;
    enc->line->Send(out, enc->closed);
    return;
  }
  bool key = true;
  CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sample, false);
  if (atts && CFArrayGetCount(atts) > 0) {
    CFDictionaryRef a = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
    CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(a, kCMSampleAttachmentKey_NotSync);
    key = !(notSync && CFBooleanGetValue(notSync));
  }
  out->key = key;
  CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sample);
  int lengthSize = 4;
  if (key && fmt) AppendParameterSets(fmt, enc->type, out->data);
  if (fmt) {
    int nal = 0;
    OSStatus st;
    if (enc->type == kCMVideoCodecType_HEVC) {
      if (@available(macOS 10.13, *)) {
        st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, nullptr, nullptr, nullptr,
                                                                &nal);
      } else {
        st = -1;
      }
    } else {
      st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, nullptr, nullptr, nullptr,
                                                              &nal);
    }
    if (st == noErr && nal > 0) lengthSize = nal;
  }
  CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
  size_t total = block ? CMBlockBufferGetDataLength(block) : 0;
  std::vector<uint8_t> avcc(total);
  if (total && CMBlockBufferCopyDataBytes(block, 0, total, avcc.data()) != kCMBlockBufferNoErr) {
    out->error = "the encoded frame could not be read";
    enc->line->Send(out, enc->closed);
    return;
  }
  // AVCC's length-prefixed units, written with start codes
  size_t i = 0;
  while (i + lengthSize <= total) {
    uint32_t len = 0;
    for (int b = 0; b < lengthSize; b++) len = (len << 8) | avcc[i + b];
    i += lengthSize;
    if (len > total - i) break;
    out->data.insert(out->data.end(), kStartCode, kStartCode + 4);
    out->data.insert(out->data.end(), avcc.begin() + i, avcc.begin() + i + len);
    i += len;
  }
  enc->line->Send(out, enc->closed);
}

static CFStringRef ProfileLevel(CMVideoCodecType type, const std::string& profile) {
  if (type == kCMVideoCodecType_HEVC) return kVTProfileLevel_HEVC_Main_AutoLevel;
  if (profile == "constrained-baseline") {
    if (@available(macOS 12.0, *)) return kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel;
    return kVTProfileLevel_H264_Baseline_AutoLevel;
  }
  if (profile == "main") return kVTProfileLevel_H264_Main_AutoLevel;
  if (profile == "high") return kVTProfileLevel_H264_High_AutoLevel;
  return kVTProfileLevel_H264_Baseline_AutoLevel;
}

static void SetNumber(VTSessionRef s, CFStringRef key, double v, bool integer = true) {
  int64_t whole = (int64_t)v;
  CFNumberRef n = integer ? CFNumberCreate(nullptr, kCFNumberSInt64Type, &whole)
                          : CFNumberCreate(nullptr, kCFNumberDoubleType, &v);
  VTSessionSetProperty(s, key, n);
  CFRelease(n);
}

static void SetRates(VTCompressionSessionRef s, double bitRate, double maxBitRate,
                     double frameRate) {
  if (bitRate > 0) SetNumber(s, kVTCompressionPropertyKey_AverageBitRate, bitRate);
  if (maxBitRate > 0) {
    // bytes over one second
    double bytes = maxBitRate / 8, seconds = 1;
    CFNumberRef b = CFNumberCreate(nullptr, kCFNumberDoubleType, &bytes);
    CFNumberRef sec = CFNumberCreate(nullptr, kCFNumberDoubleType, &seconds);
    const void* pair[2] = {b, sec};
    CFArrayRef limits = CFArrayCreate(nullptr, pair, 2, &kCFTypeArrayCallBacks);
    VTSessionSetProperty(s, kVTCompressionPropertyKey_DataRateLimits, limits);
    CFRelease(limits);
    CFRelease(b);
    CFRelease(sec);
  }
  if (frameRate > 0) SetNumber(s, kVTCompressionPropertyKey_ExpectedFrameRate, frameRate, false);
}

static Napi::Value CreateVideoEncoder(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (info.Length() < 2 || !info[0].IsObject() || !info[1].IsFunction()) {
    Napi::TypeError::New(env, "createVideoEncoder(config, onOutput)").ThrowAsJavaScriptException();
    return env.Undefined();
  }
  Napi::Object c = info[0].As<Napi::Object>();
  std::string codec = OptStr(c, "codec", "h264");
  CMVideoCodecType type;
  if (codec == "h264") {
    type = kCMVideoCodecType_H264;
  } else if (codec == "hevc") {
    type = kCMVideoCodecType_HEVC;
  } else {
    Napi::TypeError::New(env, "createVideoEncoder: codec is 'h264' or 'hevc', not '" + codec + "'")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  double width = 0, height = 0;
  if (!OptNum(c, "width", &width) || !OptNum(c, "height", &height) || width < 1 || height < 1 ||
      width > 16384 || height > 16384) {
    Napi::TypeError::New(env, "createVideoEncoder: width and height are numbers from 1 to 16384")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  double frameRate = 30, bitRate = 0, maxBitRate = 0, keyInterval = 0, sliceBytes = 0;
  OptNum(c, "frameRate", &frameRate);
  OptNum(c, "bitRate", &bitRate);
  OptNum(c, "maxBitRate", &maxBitRate);
  OptNum(c, "keyFrameInterval", &keyInterval);
  OptNum(c, "maxSliceBytes", &sliceBytes);
  bool realTime = true;
  if (c.Has("realTime") && c.Get("realTime").IsBoolean()) {
    realTime = c.Get("realTime").As<Napi::Boolean>().Value();
  }
  std::string hardware = OptStr(c, "hardware", "prefer");
  std::string profile = OptStr(c, "profile", type == kCMVideoCodecType_HEVC ? "main" : "constrained-baseline");

  auto enc = std::make_shared<Encoder>();
  enc->type = type;
  enc->width = (int)width;
  enc->height = (int)height;
  if (!enc->line->Open(env, info[1].As<Napi::Function>(), "appkit:video-encoder")) {
    return env.Undefined();
  }

  NSMutableDictionary* spec = [NSMutableDictionary dictionary];
  if (hardware == "require") {
    spec[(__bridge NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] =
        @YES;
  } else {
    spec[(__bridge NSString*)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] =
        @(hardware != "deny");
  }
  if (realTime && type == kCMVideoCodecType_H264) {
    if (@available(macOS 11.3, *)) {
      // the low-latency rate control a video call wants: no frame held back,
      // each frame near the rate asked
      spec[(__bridge NSString*)kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = @YES;
    }
  }
  NSDictionary* source = @{
    (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey :
        @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    (__bridge NSString*)kCVPixelBufferWidthKey : @(enc->width),
    (__bridge NSString*)kCVPixelBufferHeightKey : @(enc->height),
    (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  OSStatus st = VTCompressionSessionCreate(
      nullptr, enc->width, enc->height, type, (__bridge CFDictionaryRef)spec,
      (__bridge CFDictionaryRef)source, nullptr, EncodedFrame, enc.get(), &enc->session);
  if (st != noErr || !enc->session) {
    enc->line->Close();
    Napi::Error::New(env, StatusText("VTCompressionSessionCreate", st))
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  VTCompressionSessionRef s = enc->session;
  VTSessionSetProperty(s, kVTCompressionPropertyKey_RealTime,
                       realTime ? kCFBooleanTrue : kCFBooleanFalse);
  VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
  VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel, ProfileLevel(type, profile));
  if (type == kCMVideoCodecType_H264 && profile != "baseline" &&
      profile != "constrained-baseline") {
    VTSessionSetProperty(s, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC);
  }
  // key frames on request: a call asks for one where a decoder lost its way
  SetNumber(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyInterval > 0 ? keyInterval : 3600);
  SetRates(s, bitRate, maxBitRate, frameRate);
  if (sliceBytes > 0) {
    // a limit mode 0 sends each NAL unit under, so one that is not held is
    // packets too large to send: refused, not ignored. The H.264 encoders of
    // macOS 26 answer kVTPropertyNotSupportedErr, and the only knob they have,
    // a slice count, stops at a slice a macroblock row, which a detailed
    // frame makes several kilobytes of
    OSStatus set = kVTPropertyNotSupportedErr;
    if (type == kCMVideoCodecType_H264) {
      int64_t limit = (int64_t)sliceBytes;
      CFNumberRef n = CFNumberCreate(nullptr, kCFNumberSInt64Type, &limit);
      set = VTSessionSetProperty(s, kVTCompressionPropertyKey_MaxH264SliceBytes, n);
      CFRelease(n);
    }
    if (set != noErr) {
      VTCompressionSessionInvalidate(s);
      CFRelease(s);
      enc->session = nullptr;
      enc->line->Close();
      Napi::Error::New(env, "createVideoEncoder: this encoder holds no slice to maxSliceBytes "
                            "(OSStatus " +
                                std::to_string((int)set) + ")")
          .ThrowAsJavaScriptException();
      return env.Undefined();
    }
  }
  VTCompressionSessionPrepareToEncodeFrames(s);

  double id = NextId();
  {
    std::lock_guard<std::mutex> l(gCodecsMu);
    gEncoders[id] = enc;
  }
  return Napi::Number::New(env, id);
}

// A frame's planes into one of the session's NV12 buffers.
static bool FillNV12(CVPixelBufferRef pb, const std::string& format, int width, int height,
                     const uint8_t* const planes[3], const int strides[3]) {
  if (CVPixelBufferLockBaseAddress(pb, 0) != kCVReturnSuccess) return false;
  uint8_t* y = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  uint8_t* uv = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
  size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  int cw = (width + 1) / 2, ch = (height + 1) / 2;
  for (int r = 0; r < height; r++) memcpy(y + r * yStride, planes[0] + r * strides[0], width);
  if (format == "NV12") {
    for (int r = 0; r < ch; r++) memcpy(uv + r * uvStride, planes[1] + r * strides[1], cw * 2);
  } else {
    for (int r = 0; r < ch; r++) {
      const uint8_t* u = planes[1] + r * strides[1];
      const uint8_t* v = planes[2] + r * strides[2];
      uint8_t* d = uv + r * uvStride;
      for (int c = 0; c < cw; c++) {
        d[2 * c] = u[c];
        d[2 * c + 1] = v[c];
      }
    }
  }
  CVPixelBufferUnlockBaseAddress(pb, 0);
  return true;
}

static Napi::Value VideoEncode(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (info.Length() < 3 || !info[0].IsNumber() || !info[1].IsObject() || !info[2].IsNumber()) {
    Napi::TypeError::New(env, "videoEncode(id, frame, time, { key })").ThrowAsJavaScriptException();
    return env.Undefined();
  }
  auto enc = FindEncoder(info[0].As<Napi::Number>().DoubleValue());
  if (!enc || enc->closed->load()) return Napi::Boolean::New(env, false);
  Napi::Object f = info[1].As<Napi::Object>();
  std::string format = OptStr(f, "format", "I420");
  double width = 0, height = 0;
  OptNum(f, "width", &width);
  OptNum(f, "height", &height);
  if (format != "I420" && format != "NV12") {
    Napi::TypeError::New(env, "videoEncode: a frame's format is 'I420' or 'NV12'")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  if ((int)width != enc->width || (int)height != enc->height) {
    Napi::RangeError::New(env, "videoEncode: the frame is " + std::to_string((int)width) + "x" +
                                   std::to_string((int)height) + ", the encoder " +
                                   std::to_string(enc->width) + "x" +
                                   std::to_string(enc->height))
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  Napi::Value pv = f.Get("planes"), sv = f.Get("strides");
  if (!pv.IsArray() || !sv.IsArray()) {
    Napi::TypeError::New(env, "videoEncode: a frame has planes and strides")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  Napi::Array pa = pv.As<Napi::Array>(), sa = sv.As<Napi::Array>();
  uint32_t count = format == "NV12" ? 2 : 3;
  const uint8_t* planes[3] = {nullptr, nullptr, nullptr};
  int strides[3] = {0, 0, 0};
  int w = enc->width, h = enc->height, cw = (w + 1) / 2, ch = (h + 1) / 2;
  for (uint32_t i = 0; i < count; i++) {
    Napi::Value p = pa.Get(i), s = sa.Get(i);
    if (!p.IsTypedArray() || p.As<Napi::TypedArray>().TypedArrayType() != napi_uint8_array ||
        !s.IsNumber()) {
      Napi::TypeError::New(env, "videoEncode: each plane is a Uint8Array with a stride")
          .ThrowAsJavaScriptException();
      return env.Undefined();
    }
    Napi::Uint8Array a = p.As<Napi::Uint8Array>();
    int stride = s.As<Napi::Number>().Int32Value();
    int rowBytes = i == 0 ? w : (format == "NV12" ? cw * 2 : cw);
    int rows = i == 0 ? h : ch;
    if (stride < rowBytes || a.ByteLength() < (size_t)stride * (rows - 1) + rowBytes) {
      Napi::RangeError::New(env, "videoEncode: plane " + std::to_string(i) +
                                     " is shorter than its stride and size say")
          .ThrowAsJavaScriptException();
      return env.Undefined();
    }
    planes[i] = a.Data();
    strides[i] = stride;
  }
  double time = info[2].As<Napi::Number>().DoubleValue();
  bool key = false;
  if (info.Length() > 3 && info[3].IsObject()) {
    Napi::Object o = info[3].As<Napi::Object>();
    key = o.Has("key") && o.Get("key").ToBoolean().Value();
  }

  CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(enc->session);
  CVPixelBufferRef pb = nullptr;
  CVReturn cr = pool ? CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &pb) : kCVReturnInvalidArgument;
  if (cr != kCVReturnSuccess || !pb) {
    Napi::Error::New(env, "videoEncode: no pixel buffer (CVReturn " + std::to_string((int)cr) + ")")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  if (!FillNV12(pb, format, w, h, planes, strides)) {
    CVPixelBufferRelease(pb);
    Napi::Error::New(env, "videoEncode: the pixel buffer could not be written")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  NSDictionary* props =
      key ? @{(__bridge NSString*)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
  // the time is the frame's presentation time too, in microseconds: it only
  // has to rise, and it carries the caller's number back exactly
  CMTime pts = CMTimeMake((int64_t)llround(time * 1000), 1000000);
  double* ref = new double(time);
  enc->line->Busy();
  OSStatus st = VTCompressionSessionEncodeFrame(enc->session, pb, pts, kCMTimeInvalid,
                                                (__bridge CFDictionaryRef)props, ref, nullptr);
  CVPixelBufferRelease(pb);
  if (st != noErr) {
    // refused at the call: no answer comes, so it is thrown here
    delete ref;
    enc->line->Idle();
    Napi::Error::New(env, StatusText("VTCompressionSessionEncodeFrame", st))
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  return Napi::Boolean::New(env, true);
}

static Napi::Value VideoEncoderConfigure(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (info.Length() < 2 || !info[0].IsNumber() || !info[1].IsObject()) {
    Napi::TypeError::New(env, "videoEncoderConfigure(id, { bitRate, maxBitRate, frameRate })")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  auto enc = FindEncoder(info[0].As<Napi::Number>().DoubleValue());
  if (!enc || enc->closed->load()) return env.Undefined();
  Napi::Object c = info[1].As<Napi::Object>();
  double bitRate = 0, maxBitRate = 0, frameRate = 0;
  OptNum(c, "bitRate", &bitRate);
  OptNum(c, "maxBitRate", &maxBitRate);
  OptNum(c, "frameRate", &frameRate);
  SetRates(enc->session, bitRate, maxBitRate, frameRate);
  return env.Undefined();
}

static Napi::Value CloseVideoEncoder(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (info.Length() < 1 || !info[0].IsNumber()) return env.Undefined();
  double id = info[0].As<Napi::Number>().DoubleValue();
  std::shared_ptr<Encoder> enc;
  {
    std::lock_guard<std::mutex> l(gCodecsMu);
    auto it = gEncoders.find(id);
    if (it == gEncoders.end()) return env.Undefined();
    enc = it->second;
    gEncoders.erase(it);
  }
  enc->closed->store(true);
  // waits for the callbacks under way, which find it closed
  VTCompressionSessionInvalidate(enc->session);
  CFRelease(enc->session);
  enc->session = nullptr;
  enc->line->Close();
  return env.Undefined();
}

// ---------------------------------------------------------------------------
// the decoder
// ---------------------------------------------------------------------------

struct Decoder {
  CMVideoCodecType type = kCMVideoCodecType_H264;
  VTDecompressionSessionRef session = nullptr;
  CMVideoFormatDescriptionRef format = nullptr;
  std::vector<std::vector<uint8_t>> sets;  // the parameter sets `format` was made of
  std::shared_ptr<Line> line = std::make_shared<Line>();
  std::shared_ptr<std::atomic<bool>> closed = std::make_shared<std::atomic<bool>>(false);
  std::mutex mu;  // the session, against a close from another call
};

static std::map<double, std::shared_ptr<Decoder>> gDecoders;

static std::shared_ptr<Decoder> FindDecoder(double id) {
  std::lock_guard<std::mutex> l(gCodecsMu);
  auto it = gDecoders.find(id);
  return it == gDecoders.end() ? nullptr : it->second;
}

static void DecodedFrame(void* outputRef, void* frameRef, OSStatus status,
                         VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime, CMTime) {
  Decoder* dec = static_cast<Decoder*>(outputRef);
  std::unique_ptr<double> time(static_cast<double*>(frameRef));
  if (dec->closed->load()) return;
  Output* out = new Output();
  out->time = time ? *time : 0;
  if (status != noErr) {
    out->error = StatusText("VTDecompressionSessionDecodeFrame", status);
    dec->line->Send(out, dec->closed);
    return;
  }
  if (!image) {
    // dropped, with no error: no picture for this one
    out->dropped = true;
    dec->line->Send(out, dec->closed);
    return;
  }
  CVPixelBufferRef pb = (CVPixelBufferRef)image;
  if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
    out->error = "the decoded picture could not be read";
    dec->line->Send(out, dec->closed);
    return;
  }
  int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
  int cw = (w + 1) / 2, ch = (h + 1) / 2;
  out->picture = true;
  out->width = w;
  out->height = h;
  out->strides[0] = w;
  out->strides[1] = out->strides[2] = cw;
  out->planes[0].resize((size_t)w * h);
  out->planes[1].resize((size_t)cw * ch);
  out->planes[2].resize((size_t)cw * ch);
  OSType fmt = CVPixelBufferGetPixelFormatType(pb);
  const uint8_t* y = (const uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  for (int r = 0; r < h; r++) memcpy(&out->planes[0][(size_t)r * w], y + r * ys, w);
  if (fmt == kCVPixelFormatType_420YpCbCr8Planar) {
    for (int p = 1; p < 3; p++) {
      const uint8_t* src = (const uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb, p);
      size_t ss = CVPixelBufferGetBytesPerRowOfPlane(pb, p);
      for (int r = 0; r < ch; r++) memcpy(&out->planes[p][(size_t)r * cw], src + r * ss, cw);
    }
  } else {
    // NV12, either range
    const uint8_t* uv = (const uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t us = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int r = 0; r < ch; r++) {
      const uint8_t* s = uv + r * us;
      for (int c = 0; c < cw; c++) {
        out->planes[1][(size_t)r * cw + c] = s[2 * c];
        out->planes[2][(size_t)r * cw + c] = s[2 * c + 1];
      }
    }
  }
  CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
  dec->line->Send(out, dec->closed);
}

static Napi::Value CreateVideoDecoder(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (info.Length() < 2 || !info[0].IsObject() || !info[1].IsFunction()) {
    Napi::TypeError::New(env, "createVideoDecoder({ codec }, onOutput)")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  std::string codec = OptStr(info[0].As<Napi::Object>(), "codec", "h264");
  auto dec = std::make_shared<Decoder>();
  if (codec == "h264") {
    dec->type = kCMVideoCodecType_H264;
  } else if (codec == "hevc") {
    dec->type = kCMVideoCodecType_HEVC;
  } else {
    Napi::TypeError::New(env, "createVideoDecoder: codec is 'h264' or 'hevc', not '" + codec + "'")
        .ThrowAsJavaScriptException();
    return env.Undefined();
  }
  if (!dec->line->Open(env, info[1].As<Napi::Function>(), "appkit:video-decoder")) {
    return env.Undefined();
  }
  double id = NextId();
  {
    std::lock_guard<std::mutex> l(gCodecsMu);
    gDecoders[id] = dec;
  }
  return Napi::Number::New(env, id);
}

static bool IsParameterSet(CMVideoCodecType type, const uint8_t* nal) {
  if (type == kCMVideoCodecType_HEVC) {
    int t = (nal[0] >> 1) & 0x3f;
    return t == 32 || t == 33 || t == 34;  // VPS, SPS, PPS
  }
  int t = nal[0] & 0x1f;
  return t == 7 || t == 8;
}

static bool IsDropped(CMVideoCodecType type, const uint8_t* nal) {
  if (type == kCMVideoCodecType_HEVC) {
    int t = (nal[0] >> 1) & 0x3f;
    return t == 35;  // an access unit delimiter
  }
  int t = nal[0] & 0x1f;
  return t == 9;
}

// The session for these parameter sets: the one there is where they are
// what it was made of, a new one where they changed.
static OSStatus SessionFor(Decoder* dec, const std::vector<std::vector<uint8_t>>& sets) {
  if (dec->session && sets == dec->sets) return noErr;
  if (sets.empty()) return dec->session ? noErr : kVTVideoDecoderBadDataErr;
  std::vector<const uint8_t*> ptrs;
  std::vector<size_t> sizes;
  for (auto& s : sets) {
    ptrs.push_back(s.data());
    sizes.push_back(s.size());
  }
  CMVideoFormatDescriptionRef fmt = nullptr;
  OSStatus st;
  if (dec->type == kCMVideoCodecType_HEVC) {
    if (@available(macOS 10.13, *)) {
      st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(nullptr, ptrs.size(), ptrs.data(),
                                                               sizes.data(), 4, nullptr, &fmt);
    } else {
      st = kVTCouldNotFindVideoDecoderErr;
    }
  } else {
    st = CMVideoFormatDescriptionCreateFromH264ParameterSets(nullptr, ptrs.size(), ptrs.data(),
                                                             sizes.data(), 4, &fmt);
  }
  if (st != noErr) return st;
  if (dec->session && VTDecompressionSessionCanAcceptFormatDescription(dec->session, fmt)) {
    if (dec->format) CFRelease(dec->format);
    dec->format = fmt;
    dec->sets = sets;
    return noErr;
  }
  if (dec->session) {
    VTDecompressionSessionWaitForAsynchronousFrames(dec->session);
    VTDecompressionSessionInvalidate(dec->session);
    CFRelease(dec->session);
    dec->session = nullptr;
  }
  NSDictionary* dest = @{
    (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey :
        @(kCVPixelFormatType_420YpCbCr8Planar),
  };
  VTDecompressionOutputCallbackRecord cb = {DecodedFrame, dec};
  st = VTDecompressionSessionCreate(nullptr, fmt, nullptr, (__bridge CFDictionaryRef)dest, &cb,
                                    &dec->session);
  if (st != noErr) {
    CFRelease(fmt);
    return st;
  }
  VTSessionSetProperty(dec->session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
  if (dec->format) CFRelease(dec->format);
  dec->format = fmt;
  dec->sets = sets;
  return noErr;
}

static Napi::Value VideoDecode(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (info.Length() < 3 || !info[0].IsNumber() || !info[1].IsTypedArray() || !info[2].IsNumber()) {
    Napi::TypeError::New(env, "videoDecode(id, data, time)").ThrowAsJavaScriptException();
    return env.Undefined();
  }
  auto dec = FindDecoder(info[0].As<Napi::Number>().DoubleValue());
  if (!dec || dec->closed->load()) return Napi::Boolean::New(env, false);
  Napi::TypedArray ta = info[1].As<Napi::TypedArray>();
  const uint8_t* p = (const uint8_t*)ta.ArrayBuffer().Data() + ta.ByteOffset();
  size_t n = ta.ByteLength();
  double time = info[2].As<Napi::Number>().DoubleValue();

  std::vector<std::vector<uint8_t>> sets;
  std::vector<uint8_t> avcc;
  for (auto& nal : NalUnits(p, n)) {
    size_t len = nal.second - nal.first;
    if (len < 1) continue;
    if (IsParameterSet(dec->type, nal.first)) {
      sets.emplace_back(nal.first, nal.second);
      continue;
    }
    if (IsDropped(dec->type, nal.first)) continue;
    uint8_t be[4] = {(uint8_t)(len >> 24), (uint8_t)(len >> 16), (uint8_t)(len >> 8),
                     (uint8_t)len};
    avcc.insert(avcc.end(), be, be + 4);
    avcc.insert(avcc.end(), nal.first, nal.second);
  }

  // refused at the call: no answer comes, so it is thrown here
  auto fail = [&](std::string message) -> Napi::Value {
    Napi::Error::New(env, message).ThrowAsJavaScriptException();
    return env.Undefined();
  };

  std::lock_guard<std::mutex> l(dec->mu);
  if (dec->closed->load()) return Napi::Boolean::New(env, false);
  if (!sets.empty() || !dec->session) {
    // a key frame's parameter sets, or none yet: the session is made from them
    OSStatus st = SessionFor(dec.get(), sets.empty() ? dec->sets : sets);
    if (st != noErr) return fail(StatusText("making a decoder", st));
  }
  if (avcc.empty()) return fail("videoDecode: no picture in the access unit, only parameter sets");

  CMBlockBufferRef block = nullptr;
  OSStatus st = CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, avcc.size(), nullptr,
                                                   nullptr, 0, avcc.size(), 0, &block);
  if (st == kCMBlockBufferNoErr) {
    st = CMBlockBufferReplaceDataBytes(avcc.data(), block, 0, avcc.size());
  }
  if (st != kCMBlockBufferNoErr) {
    if (block) CFRelease(block);
    return fail(StatusText("CMBlockBufferCreateWithMemoryBlock", st));
  }
  CMSampleBufferRef sample = nullptr;
  size_t size = avcc.size();
  CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMake((int64_t)llround(time * 1000), 1000000),
                               kCMTimeInvalid};
  st = CMSampleBufferCreateReady(nullptr, block, dec->format, 1, 1, &timing, 1, &size, &sample);
  CFRelease(block);
  if (st != noErr) return fail(StatusText("CMSampleBufferCreateReady", st));
  double* ref = new double(time);
  dec->line->Busy();
  VTDecodeInfoFlags out = 0;
  st = VTDecompressionSessionDecodeFrame(dec->session, sample,
                                         kVTDecodeFrame_EnableAsynchronousDecompression, ref, &out);
  CFRelease(sample);
  if (st != noErr) {
    delete ref;
    dec->line->Idle();
    return fail(StatusText("VTDecompressionSessionDecodeFrame", st));
  }
  return Napi::Boolean::New(env, true);
}

static Napi::Value CloseVideoDecoder(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (info.Length() < 1 || !info[0].IsNumber()) return env.Undefined();
  double id = info[0].As<Napi::Number>().DoubleValue();
  std::shared_ptr<Decoder> dec;
  {
    std::lock_guard<std::mutex> l(gCodecsMu);
    auto it = gDecoders.find(id);
    if (it == gDecoders.end()) return env.Undefined();
    dec = it->second;
    gDecoders.erase(it);
  }
  dec->closed->store(true);
  {
    std::lock_guard<std::mutex> l(dec->mu);
    if (dec->session) {
      VTDecompressionSessionWaitForAsynchronousFrames(dec->session);
      VTDecompressionSessionInvalidate(dec->session);
      CFRelease(dec->session);
      dec->session = nullptr;
    }
    if (dec->format) CFRelease(dec->format);
    dec->format = nullptr;
  }
  dec->line->Close();
  return env.Undefined();
}

void InitVideoCodec(Napi::Env env, Napi::Object exports) {
  exports.Set("videoCodecSupport", Napi::Function::New(env, VideoCodecSupport));
  exports.Set("createVideoEncoder", Napi::Function::New(env, CreateVideoEncoder));
  exports.Set("videoEncode", Napi::Function::New(env, VideoEncode));
  exports.Set("videoEncoderConfigure", Napi::Function::New(env, VideoEncoderConfigure));
  exports.Set("closeVideoEncoder", Napi::Function::New(env, CloseVideoEncoder));
  exports.Set("createVideoDecoder", Napi::Function::New(env, CreateVideoDecoder));
  exports.Set("videoDecode", Napi::Function::New(env, VideoDecode));
  exports.Set("closeVideoDecoder", Napi::Function::New(env, CloseVideoDecoder));
}
