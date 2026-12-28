// vox_shim.mm — native shim for the Blood Vox app.
//
// Ported by hand from /Users/priyanshu/git/vox-blood/worktrees/pr3-shim/vox.mm
// (upstream, read-only; this file reuses its logic with attribution).
//
// Line map (upstream vox.mm -> here):
//   :40            synthetic tag 0x564F5831            -> VOX_SYNTHETIC_TAG (header)
//   :503, :705-732 weak prewarm symbol + fallback     -> vox_prewarm_ane (fallback is
//                                                        Blood-side; shim only forwards)
//   :505-509       InputTarget enum                   -> header enum
//   :951-1186      AudioRecorder (6x160f, pin-mic,    -> shim-owned recorder below;
//                  RMS/voice gate, snapshot gating,     RT callback NEVER in Blood,
//                  dispose mutex :958/:1179-1182)      dispose serialised by mutex
//   :1210-1295     detect_focused_target (AX 15 ms)   -> vox_detect_target
//   :1297-1343     deliver_text_now (transient types, -> vox_deliver_text
//                  350 ms changeCount restore)
//   :1345-1356     play_blip                          -> vox_play_blip
//   :1428-1956     VoxHudView spring physics + drawRect-> MINIMAL probe port below
//                                                        (panel lifecycle + pill +
//                                                        waveform bars; full CT
//                                                        transcript drawRect is a
//                                                        follow-up, see README)
//   :1964-2790     VoxController (launch QoS, tap cb, -> VoxController here: accessory
//                  menu/panel/display-link lifecycle)   policy + tap + HUD panel/link;
//                                                        engine callbacks are Blood
//                                                        @export hooks (vox_on_*)
//   :2497-2516     installEventTap mirror             -> vox_tap_install
//   :2009-2018     tap-disabled re-enable             -> event_tap_cb
//   :2361-2381     mouse-screen HUD positioning       -> positionHudOnActiveScreen
//   :2792-2849     main()                             -> vox_app_run (Blood main calls it)
//
// Contract: the Blood package must export vox_tap_event, vox_on_begin,
// vox_on_end, vox_on_paste_last, vox_on_live, vox_hud_tick (stubs in this
// probe package; real sequencing lands in later PRs). No weak fallbacks:
// if a hook is missing the link fails, by design.

#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>

#include <algorithm>
#include <atomic>
#include <cstdarg>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <dlfcn.h>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <pthread/qos.h>
#include <string>
#include <thread>
#include <vector>

#include "vox_shim.h"

// Weak ANE prewarm hook (vox.mm:503). Absent unless libtranscribe is linked.
// NOTE: upstream declares this weak (vox.mm:503), but on this toolchain a
// weak_import declaration still emits a strong undefined symbol and fails
// to link when libtranscribe is absent. Resolve via dlsym(RTLD_DEFAULT)
// instead: identical semantics (NULL when absent -> Blood silent-run
// fallback), links in both configurations.
typedef bool (*VoxPrewarmFn)(void * session, int long_bucket);
static VoxPrewarmFn resolve_prewarm(void) {
    static VoxPrewarmFn cached = nullptr;
    static int tried = 0;
    if (!tried) {
        tried  = 1;
        cached = reinterpret_cast<VoxPrewarmFn>(dlsym(RTLD_DEFAULT, "transcribe_parakeet_prewarm_ane"));
    }
    return cached;
}

namespace {

void vlog(const char * fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    std::fprintf(stderr, "vox-shim: %s\n", buf);
    std::fflush(stderr);
}

std::string ns_to_std(NSString * s) {
    return s ? std::string([s UTF8String]) : std::string();
}

// ---------------------------------------------------------------------------
// Audio recorder — port of vox.mm:951-1186 (AudioRecorder).
// ---------------------------------------------------------------------------
struct AudioRecorder {
    static constexpr int    kNumBuffers   = 6;
    static constexpr UInt32 kBufferFrames = 160;  // 10 ms per buffer
    static constexpr double kSampleRate   = 16000.0;
    static constexpr size_t kMaxSamples   = 16000 * 300;  // 5 min safety cap
    static constexpr int    kBands        = 9;

    std::mutex          dispose_mu;  // serialises async dispose vs next start
    AudioQueueRef       queue = nullptr;
    AudioQueueBufferRef bufs[kNumBuffers]{};
    std::mutex          pcm_mu;
    std::vector<float>  pcm;
    std::vector<float>  stopped_pcm;
    std::atomic<bool>   active{false};
    std::atomic<bool>   voice_dirty{false};
    std::atomic<size_t> last_voice_sample{0};
    std::atomic<float>  live_level{0.0f};
    std::atomic<float>  live_bands[kBands]{};
    uint64_t            active_sid = 0;

    static void callback(void * user_data, AudioQueueRef q, AudioQueueBufferRef buf,
                         const AudioTimeStamp *, UInt32, const AudioStreamPacketDescription *) {
        auto * self = static_cast<AudioRecorder *>(user_data);
        if (buf->mAudioDataByteSize > 0) {
            const auto * samples = static_cast<const float *>(buf->mAudioData);
            size_t count         = buf->mAudioDataByteSize / sizeof(float);

            double sum_sq  = 0.0;
            double diff_sq = 0.0;
            float  sub[5]{};
            size_t chunk = std::max<size_t>(1, count / 5);
            for (size_t i = 0; i < count; ++i) {
                float s = samples[i];
                double sq = static_cast<double>(s) * static_cast<double>(s);
                sum_sq += sq;
                if (i > 0) {
                    double d = static_cast<double>(s - samples[i - 1]);
                    diff_sq += d * d;
                }
                size_t bi = std::min<size_t>(4, i / chunk);
                sub[bi] += static_cast<float>(sq);
            }
            float inv_n = count > 0 ? 1.0f / static_cast<float>(count) : 0.0f;
            float rms   = std::sqrt(static_cast<float>(sum_sq) * inv_n);
            float hi    = std::sqrt(static_cast<float>(diff_sq) * inv_n);
            float norm  = std::min(1.0f, std::pow(rms * 11.5f, 0.65f));
            float hnorm = std::min(1.0f, std::pow(hi * 14.0f, 0.68f));
            self->live_level.store(norm, std::memory_order_relaxed);
            const bool voiced = (rms > 0.003f);
            if (voiced) {
                self->voice_dirty.store(true, std::memory_order_relaxed);
            }

            float e[5];
            for (int k = 0; k < 5; ++k) {
                float r = std::sqrt(sub[k] / static_cast<float>(chunk));
                e[k]    = std::min(1.0f, std::pow(r * 12.0f, 0.65f));
            }
            float b[kBands] = {
                0.35f * e[0] + 0.65f * hnorm,
                0.55f * e[1] + 0.45f * hnorm,
                0.70f * e[2] + 0.30f * norm,
                0.65f * e[3] + 0.35f * norm,
                0.80f * norm + 0.20f * e[2],
                0.65f * e[4] + 0.35f * norm,
                0.70f * e[1] + 0.30f * norm,
                0.55f * e[3] + 0.45f * hnorm,
                0.35f * e[4] + 0.65f * hnorm,
            };
            for (int k = 0; k < kBands; ++k) {
                self->live_bands[k].store(std::min(1.0f, b[k]), std::memory_order_relaxed);
            }

            std::lock_guard<std::mutex> lk(self->pcm_mu);
            if (self->pcm.size() + count <= kMaxSamples) {
                self->pcm.insert(self->pcm.end(), samples, samples + count);
                if (voiced) {
                    self->last_voice_sample.store(self->pcm.size(), std::memory_order_relaxed);
                }
            }
        }
        if (self->active.load(std::memory_order_acquire)) {
            AudioQueueEnqueueBuffer(q, buf, 0, nullptr);
        }
    }

    bool start(const std::string & mic_uid, uint64_t sid) {
        std::lock_guard<std::mutex> dlk(dispose_mu);
        if (active.load()) {
            return true;
        }
        {
            std::lock_guard<std::mutex> lk(pcm_mu);
            pcm.clear();
            stopped_pcm.clear();
            pcm.reserve(240000);
        }
        live_level.store(0.0f, std::memory_order_relaxed);
        voice_dirty.store(false, std::memory_order_relaxed);
        last_voice_sample.store(0, std::memory_order_relaxed);
        for (int k = 0; k < kBands; ++k) {
            live_bands[k].store(0.0f, std::memory_order_relaxed);
        }

        AudioStreamBasicDescription fmt{};
        fmt.mSampleRate       = kSampleRate;
        fmt.mFormatID         = kAudioFormatLinearPCM;
        fmt.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
        fmt.mFramesPerPacket  = 1;
        fmt.mChannelsPerFrame = 1;
        fmt.mBitsPerChannel   = 32;
        fmt.mBytesPerFrame    = 4;
        fmt.mBytesPerPacket   = 4;

        OSStatus st = AudioQueueNewInput(&fmt, callback, this, nullptr, nullptr, 0, &queue);
        if (st != noErr || !queue) {
            vlog("audio_start sid=%llu AudioQueueNewInput failed (%d)",
                 static_cast<unsigned long long>(sid), static_cast<int>(st));
            return false;
        }

        if (!mic_uid.empty()) {
            CFStringRef uid_ref = CFStringCreateWithCString(nullptr, mic_uid.c_str(), kCFStringEncodingUTF8);
            if (uid_ref) {
                OSStatus pst = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid_ref,
                                                     sizeof(uid_ref));
                if (pst != noErr) {
                    vlog("audio_start sid=%llu mic_uid '%s' unavailable (%d), using default input",
                         static_cast<unsigned long long>(sid), mic_uid.c_str(), static_cast<int>(pst));
                }
                CFRelease(uid_ref);
            }
        }

        UInt32 byte_sz = kBufferFrames * fmt.mBytesPerFrame;
        for (int i = 0; i < kNumBuffers; ++i) {
            if (AudioQueueAllocateBuffer(queue, byte_sz, &bufs[i]) != noErr) {
                AudioQueueDispose(queue, true);
                queue = nullptr;
                vlog("audio_start sid=%llu AudioQueueAllocateBuffer failed",
                     static_cast<unsigned long long>(sid));
                return false;
            }
            AudioQueueEnqueueBuffer(queue, bufs[i], 0, nullptr);
        }

        active_sid = sid;
        active.store(true, std::memory_order_release);
        st = AudioQueueStart(queue, nullptr);
        if (st != noErr) {
            active.store(false, std::memory_order_release);
            AudioQueueDispose(queue, true);
            queue = nullptr;
            vlog("audio_start sid=%llu AudioQueueStart failed (%d)",
                 static_cast<unsigned long long>(sid), static_cast<int>(st));
            return false;
        }
        vlog("audio_start sid=%llu ok", static_cast<unsigned long long>(sid));
        return true;
    }

    // Copy-out snapshot mirroring upstream gating (vox.mm:1117-1144):
    // >=3840 samples + voice>0, trigger on fresh speech or settled >=voice+1920.
    bool snapshot_copy(uint64_t sid, size_t last_snap, size_t min_delta,
                       float * out, size_t cap, size_t * out_voice, size_t * out_len) {
        *out_len = 0;
        if (!active.load(std::memory_order_acquire)) {
            return false;
        }
        std::lock_guard<std::mutex> lk(pcm_mu);
        if (!active.load(std::memory_order_relaxed) || active_sid != sid || pcm.size() < 3840) {
            return false;
        }
        size_t vs = last_voice_sample.load(std::memory_order_relaxed);
        if (vs == 0) {
            return false;
        }
        const bool settled_due = (last_snap < vs + 2400) && (pcm.size() >= vs + 1920);
        const bool active_due  = voice_dirty.load(std::memory_order_relaxed) &&
                                 (pcm.size() >= std::max<size_t>(3840, last_snap + min_delta));
        if (!active_due && !settled_due) {
            return false;
        }
        voice_dirty.store(false, std::memory_order_relaxed);
        *out_voice = vs;
        size_t n = std::min(cap, pcm.size());
        if (out && n > 0) {
            std::memcpy(out, pcm.data(), n * sizeof(float));
        }
        *out_len = n;
        return true;
    }

    std::vector<float> stop(uint64_t expected_sid) {
        std::vector<float> out;
        if (!active.load(std::memory_order_acquire)) {
            return out;
        }
        if (expected_sid != 0 && active_sid != expected_sid) {
            return out;
        }
        active.store(false, std::memory_order_release);
        live_level.store(0.0f, std::memory_order_relaxed);

        AudioQueueRef old_q = queue;
        queue               = nullptr;
        if (old_q) {
            AudioQueueStop(old_q, true);
        }
        {
            std::lock_guard<std::mutex> lk(pcm_mu);
            out.swap(pcm);
        }
        if (old_q) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                std::lock_guard<std::mutex> dlk(this->dispose_mu);
                AudioQueueDispose(old_q, true);
            });
        }
        return out;
    }

    size_t pcm_len() {
        std::lock_guard<std::mutex> lk(pcm_mu);
        if (active.load(std::memory_order_relaxed) || !pcm.empty()) {
            return pcm.size();
        }
        return stopped_pcm.size();
    }

    size_t pcm_copy(float * out, size_t cap) {
        std::lock_guard<std::mutex> lk(pcm_mu);
        const std::vector<float> & src =
            (!pcm.empty() || active.load(std::memory_order_relaxed)) ? pcm : stopped_pcm;
        size_t n = std::min(cap, src.size());
        if (out && n > 0) {
            std::memcpy(out, src.data(), n * sizeof(float));
        }
        return n;
    }

    void levels(float * bands9, float * level_out) {
        if (bands9) {
            for (int k = 0; k < kBands; ++k) {
                bands9[k] = live_bands[k].load(std::memory_order_relaxed);
            }
        }
        if (level_out) {
            *level_out = live_level.load(std::memory_order_relaxed);
        }
    }

    uint64_t last_voice() {
        return static_cast<uint64_t>(last_voice_sample.load(std::memory_order_relaxed));
    }
};

AudioRecorder g_recorder;

// ---------------------------------------------------------------------------
// Focused-input detection — port of vox.mm:1210-1295.
// ---------------------------------------------------------------------------
int32_t detect_target(std::string * app_name_out) {
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    if (!sys) {
        return VOX_TARGET_MAYBE_EDITABLE;
    }
    AXUIElementSetMessagingTimeout(sys, 0.015f);

    if (app_name_out && app_name_out->empty()) {
        CFTypeRef app_ref = nullptr;
        if (AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute, &app_ref) == kAXErrorSuccess &&
            app_ref) {
            pid_t pid = 0;
            if (AXUIElementGetPid(static_cast<AXUIElementRef>(app_ref), &pid) == kAXErrorSuccess && pid > 0) {
                NSRunningApplication * ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                NSString * nm             = ra.localizedName ?: ra.bundleIdentifier;
                if (nm) {
                    *app_name_out = [nm UTF8String];
                }
            }
            CFRelease(app_ref);
        }
    }

    CFTypeRef focused_ref = nullptr;
    AXError err           = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, &focused_ref);
    CFRelease(sys);
    if (err != kAXErrorSuccess || !focused_ref) {
        return VOX_TARGET_MAYBE_EDITABLE;
    }

    AXUIElementRef elem = static_cast<AXUIElementRef>(focused_ref);
    AXUIElementSetMessagingTimeout(elem, 0.015f);
    int32_t result = VOX_TARGET_MAYBE_EDITABLE;

    CFTypeRef role_ref = nullptr;
    NSString * role    = nil;
    if (AXUIElementCopyAttributeValue(elem, kAXRoleAttribute, &role_ref) == kAXErrorSuccess && role_ref) {
        if (CFGetTypeID(role_ref) == CFStringGetTypeID()) {
            role = (__bridge NSString *) role_ref;
        }
    }

    if ([role isEqualToString:@"AXTextField"] ||
        [role isEqualToString:@"AXTextArea"] ||
        [role isEqualToString:@"AXComboBox"] ||
        [role isEqualToString:@"AXSearchField"]) {
        result = VOX_TARGET_NATIVE_EDITABLE;
    } else if ([role isEqualToString:@"AXButton"] ||
               [role isEqualToString:@"AXCheckBox"] ||
               [role isEqualToString:@"AXRadioButton"] ||
               [role isEqualToString:@"AXImage"] ||
               [role isEqualToString:@"AXStaticText"] ||
               [role isEqualToString:@"AXList"] ||
               [role isEqualToString:@"AXOutline"] ||
               [role isEqualToString:@"AXTable"] ||
               [role isEqualToString:@"AXRow"] ||
               [role isEqualToString:@"AXCell"] ||
               [role isEqualToString:@"AXBrowser"] ||
               [role isEqualToString:@"AXIcon"] ||
               [role isEqualToString:@"AXMenu"] ||
               [role isEqualToString:@"AXMenuItem"] ||
               [role isEqualToString:@"AXToolbar"] ||
               [role isEqualToString:@"AXSlider"] ||
               [role isEqualToString:@"AXTabGroup"] ||
               [role isEqualToString:@"AXFinderDesktop"] ||
               [role isEqualToString:@"AXSplitGroup"]) {
        result = VOX_TARGET_NOT_EDITABLE;
    } else {
        Boolean val_settable = false;
        Boolean sel_settable = false;
        bool is_settable =
            (AXUIElementIsAttributeSettable(elem, kAXValueAttribute, &val_settable) == kAXErrorSuccess &&
             val_settable) ||
            (AXUIElementIsAttributeSettable(elem, kAXSelectedTextAttribute, &sel_settable) == kAXErrorSuccess &&
             sel_settable);
        result = is_settable ? VOX_TARGET_NATIVE_EDITABLE : VOX_TARGET_MAYBE_EDITABLE;
    }

    if (role_ref) {
        CFRelease(role_ref);
    }
    CFRelease(focused_ref);
    return result;
}

}  // namespace (audio/detect helpers above; ObjC classes must be at global scope)

// ---------------------------------------------------------------------------
// Minimal HUD view — probe port. Full spring physics + CT transcript
// drawRect (vox.mm:1705-1956) is a follow-up; see README "Follow-ups".
// This port keeps the panel lifecycle, 9-bar waveform pill and mouse-screen
// positioning so the Blood tick path is exercised end-to-end.
// ---------------------------------------------------------------------------
constexpr CGFloat kPanelW       = 600.0;
constexpr CGFloat kPanelH       = 280.0;
constexpr CGFloat kPillBottomY  = 18.0;
constexpr CGFloat kCompactPillW = 116.0;
constexpr CGFloat kCompactPillH = 34.0;

@interface VoxHudView : NSView {
@public
    float    _barPos[9];
    float    _opacity;
    uint32_t _mode;
    BOOL     _locked;
    NSString * _text;
}
- (BOOL)tickWithSnap:(const VoxHudSnap *)snap dt:(float)dt;
@end

@implementation VoxHudView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        _opacity = 0.0f;
        _mode    = VOX_HUD_HIDDEN;
        _locked  = NO;
        _text    = @"";
        for (int i = 0; i < 9; ++i) {
            _barPos[i] = 0.14f;
        }
    }
    return self;
}
- (BOOL)isOpaque {
    return NO;
}
- (BOOL)tickWithSnap:(const VoxHudSnap *)snap dt:(float)dt {
    (void) dt;
    if (snap) {
        _mode   = snap->mode;
        _locked = snap->locked ? YES : NO;
        {
            char buf[9] = {0};
            std::memcpy(buf, snap->text, 8);
            buf[8] = 0;
            _text = buf[0] ? [NSString stringWithUTF8String:buf] : @""; // probe: inline text truncated; full port uses a pool
        }
        for (int i = 0; i < 9; ++i) {
            _barPos[i] = std::min(1.05f, std::max(0.08f, snap->bands[i]));
        }
    }
    float target = (_mode == VOX_HUD_CLOSING || _mode == VOX_HUD_HIDDEN) ? 0.0f : 1.0f;
    _opacity += (target - _opacity) * 0.35f;
    [self setNeedsDisplay:YES];
    return !((_mode == VOX_HUD_CLOSING || _mode == VOX_HUD_HIDDEN) && _opacity < 0.015f);
}
- (void)drawRect:(NSRect)dirtyRect {
    (void) dirtyRect;
    if (_opacity <= 0.005f) {
        return;
    }
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    CGRect bounds    = NSRectToCGRect(self.bounds);
    CGFloat cx       = bounds.size.width * 0.5;
    CGFloat pillW    = kCompactPillW;
    CGFloat pillH    = kCompactPillH;

    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, _opacity);
    CGFloat snapX = std::round(cx - pillW * 0.5);
    CGRect pill   = CGRectMake(snapX, kPillBottomY, pillW, pillH);
    CGFloat radius = std::min<CGFloat>(16.0, pillH * 0.5);
    CGPathRef pillPath = CGPathCreateWithRoundedRect(pill, radius, radius, nullptr);

    CGContextSaveGState(ctx);
    CGColorRef shadowCol = CGColorCreateGenericRGB(0.0, 0.0, 0.0, 0.58);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, -4.0), 12.0, shadowCol);
    CGColorRelease(shadowCol);
    CGContextAddPath(ctx, pillPath);
    CGContextSetRGBFillColor(ctx, 0.04, 0.04, 0.04, 0.96);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, pillPath);
    CGContextClip(ctx);

    // Compact 9-bar waveform (mirrors the compact branch of vox.mm:1900-1939).
    constexpr int     kBars = 9;
    constexpr CGFloat kBarW = 2.6;
    constexpr CGFloat kGap  = 4.6;
    CGFloat totalW          = kBars * kBarW + (kBars - 1) * kGap;
    CGFloat startX          = cx - totalW * 0.5;
    CGFloat maxH            = kCompactPillH - 11.0;
    CGFloat compactCy       = kPillBottomY + kCompactPillH * 0.5;
    for (int i = 0; i < kBars; ++i) {
        float v     = std::min(1.0f, std::max(0.08f, _barPos[i]));
        CGFloat h   = std::max<CGFloat>(3.0, maxH * static_cast<CGFloat>(v));
        CGFloat x   = startX + i * (kBarW + kGap);
        CGFloat y   = compactCy - h * 0.5;
        CGRect rect = CGRectMake(x, y, kBarW, h);
        CGPathRef p = CGPathCreateWithRoundedRect(rect, kBarW * 0.5, kBarW * 0.5, nullptr);
        CGContextAddPath(ctx, p);
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.56 + 0.44 * v);
        CGContextFillPath(ctx);
        CGPathRelease(p);
    }

    if (_locked) {
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.9);
        CGContextFillEllipseInRect(ctx, CGRectMake(pill.origin.x + 11.0, compactCy - 2.0, 4.0, 4.0));
    }
    CGContextRestoreGState(ctx);

    CGRect rimRect    = CGRectInset(pill, 0.5, 0.5);
    CGFloat rimRadius = std::max<CGFloat>(0.0, radius - 0.5);
    CGPathRef rimPath = CGPathCreateWithRoundedRect(rimRect, rimRadius, rimRadius, nullptr);
    CGContextAddPath(ctx, rimPath);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, _locked ? 0.24 : 0.16);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextStrokePath(ctx);
    CGPathRelease(rimPath);
    CGPathRelease(pillPath);

    CGContextRestoreGState(ctx);
}
@end

// ---------------------------------------------------------------------------
// Tap trampoline + dispatch. Upstream event_tap_cb (vox.mm:2006-2098) mixed
// policy (Fn chords, lock timing) into the C callback; here policy moves to
// Blood. The shim only: filters synthetic tags, re-enables on tap-disabled,
// builds VoxTapEvent, forwards to Blood, and swallows when Blood says so.
// ---------------------------------------------------------------------------
CFMachPortRef g_event_tap_port = nullptr;
static CFRunLoopSourceRef g_tap_source = nullptr;
static uint64_t g_tap_state = 0;

static CGEventRef event_tap_cb(CGEventTapProxy, CGEventType type, CGEventRef event, void * refcon) {
    uint64_t state = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(refcon));

    // Re-enable on tap-disabled (vox.mm:2009-2018).
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        vlog("tap_reenable (type=%u)", static_cast<unsigned>(type));
        if (g_event_tap_port) {
            CGEventTapEnable(g_event_tap_port, true);
        }
        return event;
    }

    VoxTapEvent ev{};
    ev.type    = static_cast<uint32_t>(type);
    ev.keycode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    ev.flags   = static_cast<uint64_t>(CGEventGetFlags(event));
    int64_t ud = CGEventGetIntegerValueField(event, kCGEventSourceUserData);
    ev.tagged  = (ud == VOX_SYNTHETIC_TAG) ? 1 : 0;

    // Never react to our own synthetic Cmd+V (forwarded with tagged=1 so
    // Blood can ignore too, but we do not swallow: upstream passes through).
    int32_t act = vox_tap_event(&ev);
    if (act == 1) {
        return nullptr;
    }
    if (act == 2) {
        (void) vox_on_paste_last(state);
        return nullptr;
    }
    return event;
}


// ---------------------------------------------------------------------------
// Controller (probe scope): accessory app, launch QoS, tap install,
// HUD panel + display link. Engine/menu/config responsibilities stay
// Blood-side in later PRs (see README follow-ups).
// ---------------------------------------------------------------------------
// (VoxController is at global scope like VoxHudView above.)
@interface VoxController : NSObject <NSApplicationDelegate> {
@public
    uint64_t           _state;
    NSPanel *          _hudPanel;
    VoxHudView *       _hudView;
    CADisplayLink *    _hudLink;
    CFTimeInterval     _hudLastTs;
    BOOL               _hudVisible;
}
- (void)installEventTap;
- (void)setupHudPanel;
- (NSPanel *)createHudPanelWithFrame:(NSRect)frame;
- (void)recreateHudPanel;
- (void)positionHudOnActiveScreen;
- (void)presentHudPanelOnActiveSpace;
- (void)onHudDisplayLink:(CADisplayLink *)link;
- (void)ensureHudTimerRunning;
@end

@implementation VoxController

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void) note;
    setvbuf(stderr, nullptr, _IOLBF, 0);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    vlog("launch QoS=USER_INTERACTIVE state=%llu", static_cast<unsigned long long>(_state));
    [self setupHudPanel];

    // Mic permission prompt mirrors upstream ensurePermissionsAndTap
    // (vox.mm:2475-2478): ask once when undetermined, never block.
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL) {}];
    }
    NSDictionary * opts = @{(__bridge id) kAXTrustedCheckOptionPrompt : @YES};
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) opts)) {
        vlog("waiting for Accessibility permission (tap deferred; polling)");
        __weak VoxController * weakSelf = self;
        [NSTimer scheduledTimerWithTimeInterval:1.0
                                         repeats:YES
                                           block:^(NSTimer * t) {
                                               if (AXIsProcessTrusted()) {
                                                   [t invalidate];
                                                   VoxController * s = weakSelf;
                                                   if (s) {
                                                       [s installEventTap];
                                                   }
                                               }
                                           }];
        return;
    }
    [self installEventTap];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    (void) note;
    if (_hudLink) {
        [_hudLink invalidate];
        _hudLink = nil;
    }
    if (g_event_tap_port) {
        CGEventTapEnable(g_event_tap_port, false);
        if (g_tap_source) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), g_tap_source, kCFRunLoopCommonModes);
            CFRelease(g_tap_source);
            g_tap_source = nullptr;
        }
        CFRelease(g_event_tap_port);
        g_event_tap_port = nullptr;
    }
    (void) g_recorder.stop(0);
}

- (void)installEventTap {
    if (g_event_tap_port) {
        return;
    }
    // Mirror of vox.mm:2501-2514: session/head/default, FlagsChanged|KeyDown.
    CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown);
    void * refcon    = reinterpret_cast<void *>(static_cast<uintptr_t>(_state));
    g_event_tap_port = CGEventTapCreate(kCGSessionEventTap,
                                        kCGHeadInsertEventTap,
                                        kCGEventTapOptionDefault,
                                        mask,
                                        event_tap_cb,
                                        refcon);
    if (!g_event_tap_port) {
        vlog("failed to create CGEventTap (check Accessibility)");
        return;
    }
    g_tap_source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_event_tap_port, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), g_tap_source, kCFRunLoopCommonModes);
    CGEventTapEnable(g_event_tap_port, true);
    g_tap_state = _state;
    vlog("tap installed (state=%llu)", static_cast<unsigned long long>(_state));
}

- (NSPanel *)createHudPanelWithFrame:(NSRect)frame {
    NSPanel * panel = [[NSPanel alloc] initWithContentRect:frame
                                                 styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
    panel.opaque                       = NO;
    panel.backgroundColor              = [NSColor clearColor];
    panel.hasShadow                    = NO;
    panel.ignoresMouseEvents           = YES;
    panel.alphaValue                   = 1.0;
    panel.hidesOnDeactivate            = NO;
    panel.floatingPanel                = YES;
    panel.level                        = NSScreenSaverWindowLevel;
    panel.worksWhenModal               = YES;
    panel.becomesKeyOnlyIfNeeded       = YES;
    panel.canBecomeVisibleWithoutLogin = YES;
    panel.releasedWhenClosed           = NO;
    panel.collectionBehavior           = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                         NSWindowCollectionBehaviorFullScreenAuxiliary |
                                         NSWindowCollectionBehaviorStationary |
                                         NSWindowCollectionBehaviorIgnoresCycle |
                                         NSWindowCollectionBehaviorCanJoinAllApplications;
    return panel;
}

- (void)setupHudPanel {
    NSRect frame    = NSMakeRect(0, 0, kPanelW, kPanelH);
    _hudView        = [[VoxHudView alloc] initWithFrame:frame];
    _hudPanel       = [self createHudPanelWithFrame:frame];
    _hudPanel.contentView = _hudView;
    _hudLastTs      = 0.0;
    _hudVisible     = NO;
}

- (void)recreateHudPanel {
    if (_hudLink) {
        [_hudLink invalidate];
        _hudLink   = nil;
        _hudLastTs = 0.0;
    }
    NSRect frame = _hudPanel ? _hudPanel.frame : NSMakeRect(0, 0, kPanelW, kPanelH);
    if (_hudPanel) {
        _hudPanel.contentView = nil;
        [_hudPanel orderOut:nil];
        [_hudPanel close];
        _hudPanel = nil;
    }
    _hudView.frame            = NSMakeRect(0, 0, kPanelW, kPanelH);
    _hudPanel                 = [self createHudPanelWithFrame:frame];
    _hudPanel.contentView     = _hudView;
}

- (void)positionHudOnActiveScreen {
    // Port of vox.mm:2361-2381: mouse screen, else main screen.
    NSPoint mouse  = [NSEvent mouseLocation];
    NSScreen * scr = nil;
    for (NSScreen * s in [NSScreen screens]) {
        NSRect f = s.frame;
        if (mouse.x >= f.origin.x && mouse.x <= NSMaxX(f) &&
            mouse.y >= f.origin.y && mouse.y <= NSMaxY(f)) {
            scr = s;
            break;
        }
    }
    if (!scr) {
        scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    }
    if (scr && _hudPanel) {
        NSRect vf = scr.visibleFrame;
        CGFloat x = vf.origin.x + (vf.size.width - kPanelW) * 0.5;
        CGFloat y = vf.origin.y + 8.0;
        [_hudPanel setFrameOrigin:NSMakePoint(x, y)];
    }
}

- (void)presentHudPanelOnActiveSpace {
    [self positionHudOnActiveScreen];
    if (!_hudPanel || !_hudPanel.onActiveSpace) {
        [self recreateHudPanel];
        [self positionHudOnActiveScreen];
    }
    [_hudPanel orderFrontRegardless];
    if (!_hudPanel.onActiveSpace) {
        [self recreateHudPanel];
        [self positionHudOnActiveScreen];
        [_hudPanel orderFrontRegardless];
    }
}

- (void)onHudDisplayLink:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    float dt           = (_hudLastTs > 0.0) ? static_cast<float>(now - _hudLastTs) : (1.0f / 120.0f);
    _hudLastTs         = now;

    VoxHudSnap snap{};
    snap.mode = _hudView->_mode;
    (void) vox_hud_tick(_state, &snap);
    BOOL alive = [_hudView tickWithSnap:&snap dt:dt];
    if (!alive) {
        [_hudLink invalidate];
        _hudLink    = nil;
        _hudLastTs  = 0.0;
        _hudVisible = NO;
        [_hudPanel orderOut:nil];
    }
}

- (void)ensureHudTimerRunning {
    if (_hudLink) {
        return;
    }
    _hudLastTs = 0.0;
    _hudLink   = [_hudView displayLinkWithTarget:self selector:@selector(onHudDisplayLink:)];
    if (@available(macOS 14.0, *)) {
        _hudLink.preferredFrameRateRange = CAFrameRateRangeMake(80.0f, 120.0f, 120.0f);
    }
    [_hudLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

@end

static VoxController * g_controller = nil;

// ---------------------------------------------------------------------------
// C ABI implementations
// ---------------------------------------------------------------------------
extern "C" {

int32_t vox_app_run(uint64_t state) {
    @autoreleasepool {
        NSApplication * app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        VoxController * ctrl = [[VoxController alloc] init];
        ctrl->_state         = state;
        g_controller         = ctrl;
        app.delegate         = ctrl;
        vlog("vox_app_run enter (state=%llu)", static_cast<unsigned long long>(state));
        [app run];
        vlog("vox_app_run exit");
        g_controller = nil;
    }
    return 0;
}

bool vox_tap_install(uint64_t state) {
    // No main queue exists in --shim-probe mode (no NSApplication run loop).
    // Installing the tap needs CFRunLoopGetMain() + a running loop to deliver
    // events; without [app run] dispatch_sync(deadlock-free on a cold main
    // queue that never drains) would hang, and the tap would never fire.
    // Probe path: create the port directly (validates Accessibility trust),
    // attach the source to the main run loop so a later vox_app_run delivers.
    if (!g_event_tap_port) {
        CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown);
        void * refcon    = reinterpret_cast<void *>(static_cast<uintptr_t>(state));
        g_event_tap_port = CGEventTapCreate(kCGSessionEventTap,
                                            kCGHeadInsertEventTap,
                                            kCGEventTapOptionDefault,
                                            mask,
                                            event_tap_cb,
                                            refcon);
        if (!g_event_tap_port) {
            vlog("tap install failed (no Accessibility trust)");
            return false;
        }
        g_tap_source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_event_tap_port, 0);
        CFRunLoopAddSource(CFRunLoopGetMain(), g_tap_source, kCFRunLoopCommonModes);
        CGEventTapEnable(g_event_tap_port, true);
        g_tap_state = state;
        vlog("tap installed (probe, state=%llu)", static_cast<unsigned long long>(state));
        return true;
    }
    vlog("tap already installed (probe)");
    return true;
}

bool vox_is_synthetic(int64_t ud) {
    // VOX_SYNTHETIC_TAG is 0x564F5831 (1442834993 decimal). Compare as int64_t.
    return ud == static_cast<int64_t>(VOX_SYNTHETIC_TAG);
}

bool vox_audio_start(uint32_t sid, const char * mic_uid) {
    std::string uid = mic_uid ? mic_uid : "";
    return g_recorder.start(uid, sid);
}

uint64_t vox_audio_pcm_len(void) {
    return static_cast<uint64_t>(g_recorder.pcm_len());
}

uint64_t vox_audio_pcm_copy(float * out, uint64_t cap) {
    return static_cast<uint64_t>(g_recorder.pcm_copy(out, static_cast<size_t>(cap)));
}

void vox_audio_levels(float * bands9, float * level) {
    g_recorder.levels(bands9, level);
}

uint64_t vox_audio_stop(uint32_t sid) {
    std::vector<float> pcm = g_recorder.stop(sid);
    {
        std::lock_guard<std::mutex> lk(g_recorder.pcm_mu);
        g_recorder.stopped_pcm = pcm;
    }
    return static_cast<uint64_t>(pcm.size());
}

bool vox_audio_snapshot(uint32_t sid, uint64_t last_snap, uint64_t min_delta,
                        float * out, uint64_t cap, uint64_t * out_voice, uint64_t * out_len) {
    size_t voice = 0;
    size_t len   = 0;
    bool ok      = g_recorder.snapshot_copy(sid, static_cast<size_t>(last_snap),
                                            static_cast<size_t>(min_delta), out,
                                            static_cast<size_t>(cap), &voice, &len);
    if (out_voice) {
        *out_voice = static_cast<uint64_t>(voice);
    }
    if (out_len) {
        *out_len = static_cast<uint64_t>(len);
    }
    return ok;
}


int32_t vox_audio_probe(const char * mic_uid, uint32_t sid, uint64_t wait_ms, uint64_t * len_out) {
    // AudioQueueStart can block indefinitely awaiting mic permission
    // (proven by `sample` on the bare binary: HALC -> mach_msg, 1389/1389).
    // Run start+stop on a detached thread and wait with a deadline.
    struct ProbeState {
        std::string uid;
        uint32_t sid = 1;
        std::atomic<int> state{0};  // 0 pending, 1 ok, 2 fail
        uint64_t stopped = 0;
    };
    auto * st = new ProbeState();
    st->uid = mic_uid ? mic_uid : "";
    st->sid = sid;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        bool ok = g_recorder.start(st->uid, st->sid);
        uint64_t n = 0;
        if (ok) {
            n = static_cast<uint64_t>(g_recorder.stop(st->sid).size());
            // stop() above already moved PCM out; len is diagnostic only.
            std::lock_guard<std::mutex> lk(g_recorder.pcm_mu);
            g_recorder.stopped_pcm.clear();
        }
        st->stopped = n;
        st->state.store(ok ? 1 : 2, std::memory_order_release);
        // Intentionally leak `st` on timeout path (worker may still run);
        // delete on completion is unsafe if caller already gave up.
    });
    uint64_t waited = 0;
    const uint64_t step_ms = 50;
    while (waited < wait_ms) {
        if (st->state.load(std::memory_order_acquire) != 0) {
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(step_ms));
        waited += step_ms;
    }
    int s = st->state.load(std::memory_order_acquire);
    if (len_out) {
        *len_out = st->stopped;
    }
    if (s == 1) {
        delete st;
        return 1;
    }
    if (s == 2) {
        delete st;
        return 0;
    }
    vlog("audio_probe TIMEOUT after %llu ms (BLOCKED-mic likely; worker detached)",
         static_cast<unsigned long long>(wait_ms));
    return -1;  // st leaked deliberately
}

uint64_t vox_audio_last_voice(void) {
    return g_recorder.last_voice();
}

int32_t vox_detect_target(char * buf, uint64_t cap) {
    std::string app;
    int32_t target = detect_target(&app);
    if (buf && cap > 0) {
        std::snprintf(buf, static_cast<size_t>(cap), "%s", app.c_str());
    }
    return target;
}

bool vox_deliver_text(const char * text, int32_t target) {
    if (!text || !text[0]) {
        return false;
    }
    @autoreleasepool {
        NSString * ns_text = [NSString stringWithUTF8String:text];
        if (!ns_text || ns_text.length == 0) {
            return false;
        }
        NSPasteboard * pb   = [NSPasteboard generalPasteboard];
        NSString * prev_str = (target == VOX_TARGET_NATIVE_EDITABLE)
                                  ? [pb stringForType:NSPasteboardTypeString]
                                  : nil;

        [pb clearContents];
        [pb setString:ns_text forType:NSPasteboardTypeString];
        if (target == VOX_TARGET_NATIVE_EDITABLE) {
            [pb setData:[NSData data] forType:@"org.nspasteboard.TransientType"];
            [pb setData:[NSData data] forType:@"org.nspasteboard.AutoGeneratedType"];
        }
        NSInteger our_change = [pb changeCount];

        if (target == VOX_TARGET_NOT_EDITABLE) {
            return true;  // leave on clipboard, no Cmd+V beep
        }

        CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
        CGEventRef down      = CGEventCreateKeyboardEvent(src, 9, true);   // 'v'
        CGEventRef up        = CGEventCreateKeyboardEvent(src, 9, false);
        CGEventSetFlags(down, kCGEventFlagMaskCommand);
        CGEventSetFlags(up, kCGEventFlagMaskCommand);
        CGEventSetIntegerValueField(down, kCGEventSourceUserData, VOX_SYNTHETIC_TAG);
        CGEventSetIntegerValueField(up, kCGEventSourceUserData, VOX_SYNTHETIC_TAG);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(down);
        CFRelease(up);
        if (src) {
            CFRelease(src);
        }

        if (prev_str) {
            NSString * prev = [prev_str copy];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                               NSPasteboard * pb2 = [NSPasteboard generalPasteboard];
                               if ([pb2 changeCount] == our_change) {
                                   [pb2 clearContents];
                                   [pb2 setString:prev forType:NSPasteboardTypeString];
                               }
                           });
        }
    }
    return true;
}

void vox_play_blip(bool start_sound, bool enabled, float volume) {
    if (!enabled) {
        return;
    }
    @autoreleasepool {
        NSString * name = start_sound ? @"Tink" : @"Pop";
        NSSound * s     = [NSSound soundNamed:name];
        if (s) {
            [s stop];
            s.volume = volume;
            [s play];
        }
    }
}

bool vox_prewarm_ane(uint64_t session_raw, bool long_bucket) {
    VoxPrewarmFn fn = resolve_prewarm();
    if (!fn) {
        return false;
    }
    void * session = reinterpret_cast<void *>(static_cast<uintptr_t>(session_raw));
    return fn(session, long_bucket ? 1 : 0);
}

void vox_hud_show(uint64_t state) {
    if (!g_controller) {
        return;
    }
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!g_controller) {
            return;
        }
        g_controller->_state = state;
        g_controller->_hudVisible = YES;
        [g_controller presentHudPanelOnActiveSpace];
        [g_controller ensureHudTimerRunning];
    });
}

bool vox_hud_tick_once(uint64_t state) {
    if (!g_controller) {
        return false;
    }
    __block bool alive = false;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!g_controller || !g_controller->_hudView) {
            return;
        }
        VoxHudSnap snap{};
        (void) vox_hud_tick(state, &snap);
        alive = [g_controller->_hudView tickWithSnap:&snap dt:1.0f / 120.0f];
        if (alive) {
            [g_controller presentHudPanelOnActiveSpace];
            [g_controller ensureHudTimerRunning];
        }
    });
    return alive;
}

void vox_hud_hide(void) {
    if (!g_controller) {
        return;
    }
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!g_controller || !g_controller->_hudView) {
            return;
        }
        // Drive one closing tick synchronously, then let the link finish it.
        VoxHudSnap snap{};
        snap.mode = VOX_HUD_CLOSING;
        [g_controller->_hudView tickWithSnap:&snap dt:1.0f / 120.0f];
        [g_controller ensureHudTimerRunning];
    });
}

bool vox_hud_visible(void) {
    if (!g_controller) {
        return false;
    }
    __block bool v = false;
    dispatch_sync(dispatch_get_main_queue(), ^{
        v = g_controller ? g_controller->_hudVisible : NO;
    });
    return v;
}

}  // extern "C"
