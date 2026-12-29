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
//   :1428-1956     VoxHudView spring physics + drawRect-> full drawRect port below;
//                                                        springs integrate in Blood
//                                                        (hud_state.blood), view renders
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
// vox_on_end, vox_on_paste_last, vox_on_live, vox_hud_tick. Exports take the
// opaque Blood hot-box handle (state). PR4b-probed on blood-0.0.26 exe:
// non-generic @exports claim shared boxes from C threads with NO Blood
// runtime context (main + fresh pthread both rc=0, state persisted);
// blood_thread_enter is not linked in exe builds and not needed — the
// Arena TLS auto-attaches. Tap-thread caveat: event_tap_cb must stay
// allocation-light and <1ms; begin-path audio start goes through
// vox_audio_start_async (serial queue) already. PATH
// note: <algorithm>/<cmath> are pulled in by the AppKit headers above; the
// explicit includes below only keep -Werror builds honest. No weak
// fallbacks: if a hook is missing the link fails, by design.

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

// ANE prewarm hook (vox.mm:503,716). Upstream declares
// transcribe_parakeet_prewarm_ane weak and calls it directly: the weak
// reference pulls model.cpp.o from libtranscribe.a at link time and binds
// locally (NULL when the library/ANE is absent -> silent-run fallback).
// PR6 measured: the previous dlsym(RTLD_DEFAULT) lookup never resolved in
// the Blood binary -- nothing referenced the symbol, so the linker dropped
// model.cpp.o's entry point and it was absent from the export trie; every
// prewarm silently took the full silent-run fallback instead of the ANE
// path (upstream logs prewarm(T60,ane) ~10ms; Blood logged nothing).
// Fix: weak reference (probe-verified: pulls the member, binds `t`, NULL
// session returns false). dlsym fallback kept for the no-libtranscribe
// configuration the original comment worried about.
extern "C" __attribute__((weak)) bool transcribe_parakeet_prewarm_ane(void * session, int long_bucket);
typedef bool (*VoxPrewarmFn)(void * session, int long_bucket);
static VoxPrewarmFn resolve_prewarm(void) {
    if (&transcribe_parakeet_prewarm_ane) {
        return reinterpret_cast<VoxPrewarmFn>(&transcribe_parakeet_prewarm_ane);
    }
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
    // Persistent tail (2026-12-29 crash logging): mirror to
    // ~/.local/share/vox/vox.log. HOME unset or open fails -> stderr
    // only (error case 7: logging must never crash the caller).
    // Per-line fopen/fclose: no shared fd, safe across threads.
    const char * home = std::getenv("HOME");
    if (home && home[0]) {
        char path[1024];
        std::snprintf(path, sizeof(path), "%s/.local/share/vox/vox.log", home);
        if (FILE * f = std::fopen(path, "a")) {
            std::fprintf(f, "vox-shim: %s\n", buf);
            std::fclose(f);
        }
    }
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
// ---------------------------------------------------------------------------
// HUD view — full drawRect port (vox.mm:1705-1956) fed by Blood-owned
// spring state. Blood (hud_state.blood) integrates tickWithBands and hands
// the shim a VoxHudState copy each frame; this view only renders. Live
// transcript text arrives via vox_hud_set_text (CStr), never through the
// snap, so it is not truncated to 7 bytes. Text measurement for the
// Blood-side scroll spring runs here (CTFramesetter, vox.mm:1590-1608)
// and is read back through vox_hud_measured_height().
// ---------------------------------------------------------------------------
constexpr CGFloat kPanelW       = 600.0;
constexpr CGFloat kPanelH       = 280.0;
constexpr CGFloat kPillBottomY  = 18.0;
constexpr CGFloat kCompactPillW = 116.0;
constexpr CGFloat kCompactPillH = 34.0;
constexpr CGFloat kLivePillW    = 540.0;
constexpr CGFloat kTextPadX     = 22.0;
constexpr CGFloat kTextPadTop   = 16.0;
constexpr CGFloat kTextPadBot   = 12.0;
constexpr CGFloat kFooterWaveH  = 34.0;
constexpr CGFloat kMaxTextVpH   = 152.0;

@interface VoxHudView : NSView {
@public
    VoxHudState _st;
    NSString *  _liveText;
    NSFont *    _liveFont;
    NSFont *    _copiedFont;
    CTParagraphStyleRef _ctPara;
}
- (void)setLiveText:(NSString *)text;
- (CGFloat)measuredHeightForText:(NSString *)text;
@end

@implementation VoxHudView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        memset(&_st, 0, sizeof(_st));
        _st.scale         = 0.72f;
        _st.pill_w        = static_cast<float>(kCompactPillW);
        _st.pill_h        = static_cast<float>(kCompactPillH);
        _st.mode          = VOX_HUD_HIDDEN;
        for (int i = 0; i < 9; ++i) {
            _st.bar_pos[i] = 0.14f;
        }
        _liveText   = @"";
        _liveFont   = [NSFont systemFontOfSize:15.0 weight:NSFontWeightMedium];
        _copiedFont = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
        CTLineBreakMode lb  = kCTLineBreakByWordWrapping;
        CGFloat lineSpacing = 4.0;
        CTParagraphStyleSetting pSettings[2] = {
            {kCTParagraphStyleSpecifierLineBreakMode, sizeof(lb), &lb},
            {kCTParagraphStyleSpecifierLineSpacingAdjustment, sizeof(lineSpacing), &lineSpacing},
        };
        _ctPara = CTParagraphStyleCreate(pSettings, 2);
    }
    return self;
}
- (void)dealloc {
    if (_ctPara) {
        CFRelease(_ctPara);
        _ctPara = nullptr;
    }
}
- (BOOL)isOpaque {
    return NO;
}
- (CGFloat)measuredHeightForText:(NSString *)text {
    if (!text || text.length == 0) {
        return 0.0;
    }
    NSDictionary * attrs = @{
        (__bridge id) kCTFontAttributeName : _liveFont,
        (__bridge id) kCTParagraphStyleAttributeName : (__bridge id) _ctPara,
    };
    NSAttributedString * attrStr = [[NSAttributedString alloc] initWithString:text attributes:attrs];
    CTFramesetterRef fs          = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef) attrStr);
    CGFloat fixedTextW           = kLivePillW - kTextPadX * 2.0;
    CGSize fit                   = CTFramesetterSuggestFrameSizeWithConstraints(
        fs, CFRangeMake(0, 0), nullptr, CGSizeMake(fixedTextW, 4000.0), nullptr);
    CFRelease(fs);
    return std::max<CGFloat>(22.0, std::ceil(fit.height) + 4.0);
}
- (void)setLiveText:(NSString *)text {
    NSString * next = text ?: @"";
    if ([next isEqualToString:_liveText]) {
        return;
    }
    _liveText = [next copy];
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void) dirtyRect;
    if (_st.opacity <= 0.005f) {
        return;
    }
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    CGRect bounds    = NSRectToCGRect(self.bounds);
    CGFloat cx       = bounds.size.width * 0.5;
    CGFloat pillW    = static_cast<CGFloat>(_st.pill_w);
    CGFloat pillH    = static_cast<CGFloat>(_st.pill_h);
    CGFloat anchorY  = kPillBottomY + kCompactPillH * 0.5;
    CGFloat liftY = (1.0f - _st.opacity) * -6.0f;

    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, _st.opacity);
    CGContextTranslateCTM(ctx, cx, anchorY + liftY);
    CGContextScaleCTM(ctx, _st.scale, _st.scale);
    CGContextTranslateCTM(ctx, -cx, -anchorY);

    CGFloat snapW      = std::round(pillW * 2.0) * 0.5;
    CGFloat snapH      = std::round(pillH * 2.0) * 0.5;
    CGFloat snapX      = std::round((cx - snapW * 0.5) * 2.0) * 0.5;
    CGRect pill        = CGRectMake(snapX, kPillBottomY, snapW, snapH);
    CGFloat radius     = std::min<CGFloat>(16.0, snapH * 0.5);
    CGPathRef pillPath = CGPathCreateWithRoundedRect(pill, radius, radius, nullptr);
    CGFloat compactCy  = kPillBottomY + kCompactPillH * 0.5;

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

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat sheenColors[8] = {
        1.0, 1.0, 1.0, 0.065,
        1.0, 1.0, 1.0, 0.00,
    };
    CGFloat sheenLocs[2] = {0.0, 1.0};
    CGGradientRef sheen  = CGGradientCreateWithColorComponents(cs, sheenColors, sheenLocs, 2);
    CGContextDrawLinearGradient(ctx, sheen, CGPointMake(cx, CGRectGetMaxY(pill)),
                                CGPointMake(cx, CGRectGetMaxY(pill) - std::min<CGFloat>(28.0, pillH * 0.5)), 0);
    CGGradientRelease(sheen);

    const bool showLive = (_st.text_alpha > 0.04f && _liveText.length > 0 && _st.mode != VOX_HUD_COPIED);
    const CGFloat morph = showLive ? std::clamp<CGFloat>((pillH - kCompactPillH) / 26.0, 0.0, 1.0) : 0.0;
    CGFloat waveCy      = showLive ? (kPillBottomY + kFooterWaveH * 0.5) : compactCy;
    CGFloat glowAlpha   = 0.03 + 0.06 * _st.aura;
    CGFloat glowColors[8] = {
        1.0, 1.0, 1.0, glowAlpha,
        1.0, 1.0, 1.0, 0.0,
    };
    CGGradientRef glow = CGGradientCreateWithColorComponents(cs, glowColors, sheenLocs, 2);
    CGContextDrawRadialGradient(ctx, glow, CGPointMake(cx, waveCy), 0.0,
                                CGPointMake(cx, waveCy), 18.0 + 8.0 * _st.aura, 0);
    CGGradientRelease(glow);

    if (_st.mode == VOX_HUD_COPIED) {
        CGFloat p1 = std::min(1.0f, _st.check_prog * 2.2f);
        CGFloat p2 = std::clamp((_st.check_prog - 0.42f) * 2.0f, 0.0f, 1.0f);
        CGPoint a  = CGPointMake(cx - 28.0, compactCy - 0.5);
        CGPoint m  = CGPointMake(cx - 24.5, compactCy - 4.0);
        CGPoint e  = CGPointMake(cx - 18.0, compactCy + 3.5);

        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.96);
        CGContextSetLineWidth(ctx, 1.9);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, a.x, a.y);
        CGContextAddLineToPoint(ctx, a.x + (m.x - a.x) * p1, a.y + (m.y - a.y) * p1);
        if (p2 > 0.0f) {
            CGContextAddLineToPoint(ctx, m.x + (e.x - m.x) * p2, m.y + (e.y - m.y) * p2);
        }
        CGContextStrokePath(ctx);

        NSDictionary * attrs = @{
            NSFontAttributeName : _copiedFont,
            NSForegroundColorAttributeName : [NSColor colorWithWhite:1.0 alpha:0.92 * _st.check_prog],
        };
        [@"copied" drawAtPoint:NSMakePoint(cx - 11.0, compactCy - 7.0) withAttributes:attrs];
    } else if (showLive) {
        constexpr int     kBars = 9;
        constexpr CGFloat kBarW = 2.3;
        constexpr CGFloat kGap  = 4.0;
        CGFloat totalW          = kBars * kBarW + (kBars - 1) * kGap;
        CGFloat startX          = cx - totalW * 0.5;
        CGFloat maxH            = kFooterWaveH - 12.0;

        for (int i = 0; i < kBars; ++i) {
            float v     = std::clamp(_st.bar_pos[i], 0.10f, 1.0f);
            CGFloat h   = std::max<CGFloat>(2.8, maxH * static_cast<CGFloat>(v));
            CGFloat x   = startX + i * (kBarW + kGap);
            CGFloat y   = waveCy - h * 0.5;
            CGRect rect = CGRectMake(x, y, kBarW, h);
            CGPathRef p = CGPathCreateWithRoundedRect(rect, kBarW * 0.5, kBarW * 0.5, nullptr);

            if (v > 0.50f) {
                CGContextSaveGState(ctx);
                CGColorRef bloomCol = CGColorCreateGenericRGB(1.0, 1.0, 1.0, 0.36 * v);
                CGContextSetShadowWithColor(ctx, CGSizeZero, 3.8 * v, bloomCol);
                CGColorRelease(bloomCol);
                CGContextAddPath(ctx, p);
                CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.65 + 0.35 * v);
                CGContextFillPath(ctx);
                CGContextRestoreGState(ctx);
            } else {
                CGContextAddPath(ctx, p);
                CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.54 + 0.46 * v);
                CGContextFillPath(ctx);
            }
            CGPathRelease(p);
        }

        if (_st.locked) {
            CGFloat pulse = 0.58 + 0.42 * std::sin(_st.phase * 1.4f);
            CGRect dot    = CGRectMake(pill.origin.x + 14.0, waveCy - 2.0, 4.0, 4.0);
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, pulse);
            CGContextFillEllipseInRect(ctx, dot);
        }

        CGFloat textVis = _st.text_alpha * morph;
        CGFloat divY    = kPillBottomY + kFooterWaveH;
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.09 * textVis);
        CGContextFillRect(ctx, CGRectMake(pill.origin.x + 14.0, divY, pillW - 28.0, 1.0));

        CGFloat fixedTextW = kLivePillW - kTextPadX * 2.0;
        CGFloat fixedTextX = cx - fixedTextW * 0.5;
        CGFloat vpX        = pill.origin.x + kTextPadX;
        CGFloat vpW        = std::max<CGFloat>(1.0, pillW - kTextPadX * 2.0);
        CGFloat vpY        = divY + kTextPadBot;
        CGFloat vpH        = std::max<CGFloat>(1.0, CGRectGetMaxY(pill) - kTextPadTop - vpY);
        CGRect textVp      = CGRectMake(vpX, vpY, vpW, vpH);

        if (textVis > 0.02 && vpH > 10.0) {
            CGContextSaveGState(ctx);
            CGContextClipToRect(ctx, textVp);

            CGFloat lum         = 0.96 * textVis;
            CGColorRef whiteCol = CGColorCreateGenericRGB(1.0, 1.0, 1.0, lum);
            NSDictionary * attrs = @{
                (__bridge id) kCTFontAttributeName : _liveFont,
                (__bridge id) kCTForegroundColorAttributeName : (__bridge id) whiteCol,
                (__bridge id) kCTParagraphStyleAttributeName : (__bridge id) _ctPara,
            };
            NSAttributedString * attrStr = [[NSAttributedString alloc] initWithString:_liveText attributes:attrs];
            CTFramesetterRef fs = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef) attrStr);
            CGFloat frameH      = std::max<CGFloat>(vpH, _st.measured_text_h + 8.0);
            CGFloat frameTop    = vpY + vpH + static_cast<CGFloat>(_st.scroll_y);
            CGRect frameRect    = CGRectMake(fixedTextX, frameTop - frameH, fixedTextW, frameH);
            CGPathRef textPath  = CGPathCreateWithRect(frameRect, nullptr);
            CTFrameRef ctFrame  = CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), textPath, nullptr);

            CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
            CTFrameDraw(ctFrame, ctx);

            CFRelease(ctFrame);
            CGPathRelease(textPath);
            CFRelease(fs);
            CGColorRelease(whiteCol);

            if (_st.scroll_y > 2.0f) {
                CGFloat fadeH      = std::min<CGFloat>(22.0, vpH * 0.30);
                CGFloat fadeAlpha  = std::min<CGFloat>(0.96, static_cast<CGFloat>(_st.scroll_y) / 14.0);
                CGFloat fColors[8] = {
                    0.04, 0.04, 0.04, fadeAlpha,
                    0.04, 0.04, 0.04, 0.00,
                };
                CGGradientRef fade = CGGradientCreateWithColorComponents(cs, fColors, sheenLocs, 2);
                CGContextDrawLinearGradient(ctx, fade,
                                            CGPointMake(cx, CGRectGetMaxY(textVp)),
                                            CGPointMake(cx, CGRectGetMaxY(textVp) - fadeH), 0);
                CGGradientRelease(fade);
            }
            CGContextRestoreGState(ctx);
        }
    } else {
        constexpr int     kBars = 9;
        constexpr CGFloat kBarW = 2.6;
        constexpr CGFloat kGap  = 4.6;
        CGFloat totalW          = kBars * kBarW + (kBars - 1) * kGap;
        CGFloat startX          = cx - totalW * 0.5;
        CGFloat maxH            = kCompactPillH - 11.0;

        for (int i = 0; i < kBars; ++i) {
            float v     = std::clamp(_st.bar_pos[i], 0.08f, 1.0f);
            CGFloat h   = std::max<CGFloat>(3.0, maxH * static_cast<CGFloat>(v));
            CGFloat x   = startX + i * (kBarW + kGap);
            CGFloat y   = compactCy - h * 0.5;
            CGRect rect = CGRectMake(x, y, kBarW, h);
            CGPathRef p = CGPathCreateWithRoundedRect(rect, kBarW * 0.5, kBarW * 0.5, nullptr);

            if (v > 0.45f) {
                CGContextSaveGState(ctx);
                CGColorRef bloomCol = CGColorCreateGenericRGB(1.0, 1.0, 1.0, 0.42 * v);
                CGContextSetShadowWithColor(ctx, CGSizeZero, 4.5 * v, bloomCol);
                CGColorRelease(bloomCol);
                CGContextAddPath(ctx, p);
                CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.62 + 0.38 * v);
                CGContextFillPath(ctx);
                CGContextRestoreGState(ctx);
            } else {
                CGContextAddPath(ctx, p);
                CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.56 + 0.44 * v);
                CGContextFillPath(ctx);
            }
            CGPathRelease(p);
        }

        if (_st.locked) {
            CGFloat pulse = 0.60 + 0.40 * std::sin(_st.phase * 1.4f);
            CGRect dot    = CGRectMake(pill.origin.x + 11.0, compactCy - 2.0, 4.0, 4.0);
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, pulse);
            CGContextFillEllipseInRect(ctx, dot);
        }
    }
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);

    CGRect rimRect    = CGRectInset(pill, 0.5, 0.5);
    CGFloat rimRadius = std::max<CGFloat>(0.0, radius - 0.5);
    CGPathRef rimPath = CGPathCreateWithRoundedRect(rimRect, rimRadius, rimRadius, nullptr);
    CGContextAddPath(ctx, rimPath);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, _st.locked ? 0.24 : 0.16);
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

// Pre-app-run icon state (2026-12-29 crashfix): Blood calls vox_set_icon
// BEFORE vox_app_run (engine-ready bit), when no controller exists yet.
// setupStatusItem reads this so launch does not clobber engine-ready
// back to NO/NO (the ellipsis.circle-at-launch bug). Defined above the
// controller interface; vox_set_icon below writes it.
static int32_t g_icon_probe_state = -1;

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
    vlog("tap_cb entry type=%u keycode=%lld flags=%llu tagged=%d",
         static_cast<unsigned>(type), static_cast<long long>(ev.keycode),
         static_cast<unsigned long long>(ev.flags), static_cast<int>(ev.tagged));
    int32_t act = vox_tap_event(state, &ev);
    vlog("tap_cb act=%d type=%u keycode=%lld", act, static_cast<unsigned>(type),
         static_cast<long long>(ev.keycode));
    if (act == 1) {
        return nullptr;
    }
    if (act == 2) {
        (void) vox_on_paste_last(state);
        return nullptr;
    }
    return event;
}

// Synthetic trampoline entry for --shim-probe2 (see header). Mirrors the
// event_tap_cb tail: forwards to Blood vox_tap_event(state, ev), rings
// paste-last on act==2. No Accessibility trust needed to call this.
extern "C" int32_t vox_tap_trampoline_for_test(VoxTapEvent * ev, uint64_t state) {
    if (!ev) {
        return 0;
    }
    vlog("tap_trampoline_for_test entry type=%u keycode=%lld", ev->type,
         static_cast<long long>(ev->keycode));
    int32_t act = vox_tap_event(state, ev);
    vlog("tap_trampoline_for_test act=%d", act);
    if (act == 2) {
        (void) vox_on_paste_last(state);
    }
    return act;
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
    NSStatusItem *     _statusItem;
    BOOL               _showMenuBar;
    BOOL               _iconActive;
    BOOL               _iconReady;
    NSTimer *          _permTimer;
    int                _lastStatusPacked;
    int                _permTicks;
}
- (void)installEventTap;
- (void)setupHudPanel;
- (NSPanel *)createHudPanelWithFrame:(NSRect)frame;
- (void)recreateHudPanel;
- (void)positionHudOnActiveScreen;
- (void)presentHudPanelOnActiveSpace;
- (void)onHudDisplayLink:(CADisplayLink *)link;
- (void)ensureHudTimerRunning;
- (void)setupStatusItem;
- (void)setIconActive:(BOOL)active ready:(BOOL)ready;
- (void)notifyStatusChanged;
- (int)statusPacked;
- (void)onMenuToggle:(NSMenuItem *)sender;
- (void)onMenuCopy:(NSMenuItem *)sender;
- (void)onMenuQuit:(NSMenuItem *)sender;
- (void)onMenuStub:(NSMenuItem *)sender;
- (void)onMenuOpen:(NSMenuItem *)sender;
- (void)onMenuReload:(NSMenuItem *)sender;
- (void)onMenuPermissions:(NSMenuItem *)sender;
- (void)onMenuCopyDiag:(NSMenuItem *)sender;
- (void)onMenuRevealLog:(NSMenuItem *)sender;
- (void)onMenuRetryTap:(NSMenuItem *)sender;
@end

static void vox_menu_ring_drain(uint64_t state);
static void vox_menu_ring_push(int32_t kind, int32_t id);

@implementation VoxController

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void) note;
    setvbuf(stderr, nullptr, _IOLBF, 0);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    vlog("launch QoS=USER_INTERACTIVE state=%llu", static_cast<unsigned long long>(_state));
    [self setupHudPanel];
    // Status item only when Blood passed show_menu_bar (vox.mm:2117-2119).
    if (_showMenuBar) {
        [self setupStatusItem];
        // FIRST menu push at launch (2026-12-29 crashfix): nothing in
        // the old shim ever assigned _statusItem.menu before a user
        // action rebuilt it, so the status item had NO menu at all.
        // vox_on_status_changed rebuilds from live probes + pushes.
        [self notifyStatusChanged];
        _lastStatusPacked = [self statusPacked];
    }

    // Mic permission prompt mirrors upstream ensurePermissionsAndTap
    // (vox.mm:2475-2478): ask once when undetermined, never block.
    // Completion refreshes the menu so a grant/deny shows immediately.
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
        __weak VoxController * weakMic = self;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            vlog("mic requestAccess done granted=%d status=%ld", granted ? 1 : 0,
                 static_cast<long>([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]));
            VoxController * s = weakMic;
            if (s && s->_statusItem) {
                [s notifyStatusChanged];
            }
        }];
    }
    NSDictionary * opts = @{(__bridge id) kAXTrustedCheckOptionPrompt : @YES};
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) opts)) {
        vlog("waiting for Accessibility permission (tap deferred; polling)");
        // REPEATING 1s poll, packed-status compare ONLY (crashfix):
        // cheap + idempotent — no menu rebuild per tick, no log per
        // tick. It notifies Blood solely when the packed ax/mic/tap
        // status changes. Tap (re)install is MANUAL-only (the menu's
        // "Retry Fn tap" item) — never auto-spam CGEventTapCreate
        // from a timer. Invalidated only in applicationWillTerminate;
        // the block captures weakSelf (no retain cycle).
        // MAIN-QUEUE invariant: NSTimer on the main run loop; all
        // NSStatusItem/NSMenu mutation stays on the main queue.
        __weak VoxController * weakSelf = self;
        _permTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                     repeats:YES
                                                       block:^(NSTimer * t) {
                                                           (void) t;
                                                           VoxController * s = weakSelf;
                                                           if (!s) {
                                                               return;
                                                           }
                                                           int packed = [s statusPacked];
                                                           if (packed != s->_lastStatusPacked) {
                                                               s->_lastStatusPacked = packed;
                                                               if (s->_statusItem) {
                                                                   [s notifyStatusChanged];
                                                               }
                                                           }
                                                       }];
        return;
    }
    [self installEventTap];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    (void) note;
    if (_permTimer) {
        [_permTimer invalidate];
        _permTimer = nil;
    }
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
    // Crashfix: a successful install flips the Fn-tap status line; push
    // a rebuilt diagnostic menu so the user sees "listening" at once.
    if (_statusItem) {
        [self notifyStatusChanged];
    }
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

    VoxHudState st = _hudView->_st;
    (void) vox_hud_tick(_state, &st, dt);
    float measured = [_hudView measuredHeightForText:_hudView->_liveText];
    st.measured_text_h = measured;
    _hudView->_st = st;
    BOOL alive = !(st.mode == VOX_HUD_CLOSING && st.opacity < 0.015f);
    [_hudView setNeedsDisplay:YES];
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

// ---- Menu bar (vox.mm:2290-2307 icons, 2650-2788 actions/rebuild) ----
// Blood owns every decision (menu_state list); the shim only renders.
- (void)setupStatusItem {
    if (_statusItem) {
        return;
    }
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    // Crashfix: preserve a pre-app-run vox_set_icon (Blood marks engine
    // readiness before vox_app_run). The old NO/NO here clobbered the
    // ready bit back to ellipsis.circle at every launch.
    if (g_icon_probe_state >= 0) {
        [self setIconActive:(g_icon_probe_state & 1) ? YES : NO
                      ready:(g_icon_probe_state & 2) ? YES : NO];
    } else {
        [self setIconActive:NO ready:NO];
    }
}

- (void)setIconActive:(BOOL)active ready:(BOOL)ready {
    _iconActive = active;
    _iconReady  = ready;
    if (!_statusItem) {
        return;
    }
    NSStatusBarButton * btn = _statusItem.button;
    NSString * sym          = active ? @"waveform.circle.fill" : (ready ? @"waveform" : @"ellipsis.circle");
    NSImage * img           = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Vox"];
    if (img) {
        [img setTemplate:YES];
        btn.image = img;
        btn.title = @"";
    } else {
        btn.title = active ? @"●" : @"V";
    }
}

- (void)onMenuToggle:(NSMenuItem *)sender {
    int32_t rc = vox_on_menu_toggle(_state, static_cast<int32_t>([sender tag]));
    if (rc == 3) {
        // Box mid-claim on another thread: queue instead of dropping.
        vox_menu_ring_push(2, static_cast<int32_t>([sender tag]));
    } else if (rc == 0) {
        vox_menu_ring_drain(_state);
    }
}

- (void)onMenuCopy:(NSMenuItem *)sender {
    (void) vox_on_menu_copy(_state, static_cast<int32_t>([sender tag]));
}

- (void)onMenuQuit:(NSMenuItem *)sender {
    (void) sender;
    (void) vox_on_menu_quit(_state);
    [NSApp terminate:nil];
}

- (void)onMenuStub:(NSMenuItem *)sender {
    // Unknown kinds only; open/reload now route through real exports.
    vlog("menu stub tapped title=%s (no export bound)", [[sender title] UTF8String] ?: "");
}

// PR7: open/reload exports (vox_on_menu_open/reload) provide real
// Env/Fs host layers in Blood (probe7: export + std.sys.Host persists
// to disk from main + fresh pthread), so — exactly like upstream
// openConfig/reloadConfig on the main thread — they run inline here.
- (void)onMenuOpen:(NSMenuItem *)sender {
    (void) sender;
    (void) vox_on_menu_open(_state);
}

- (void)onMenuReload:(NSMenuItem *)sender {
    (void) sender;
    (void) vox_on_menu_reload(_state);
    // Claim succeeded: replay any Busy-queued actions in order.
    vox_menu_ring_drain(_state);
}

// ---- Diagnostics fix actions (2026-12-29 crashfix) ----
// Packed ax/mic/tap status for change detection: bit0 ax,
// bits1-2 mic (2 bits), bit3 tap.
- (int)statusPacked {
    int mic = vox_mic_status();
    return (vox_ax_trusted() ? 1 : 0) | (((mic < 0 ? 0 : mic) & 3) << 1) |
           (vox_tap_installed() ? 8 : 0);
}

// Rebuild + push the diagnostic menu from live probes (Blood-side
// vox_on_status_changed). Only meaningful with a status item.
// MAIN-QUEUE invariant: callers are launch/timer/menu actions on the
// main run loop; vox_menu_set_items itself hops when called off-main.
- (void)notifyStatusChanged {
    if (!_statusItem) {
        return;
    }
    int32_t rc = vox_on_status_changed(_state);
    vlog("notify_status_changed rc=%d", rc);
}

- (void)onMenuPermissions:(NSMenuItem *)sender {
    int32_t which = static_cast<int32_t>([sender tag]);
    int32_t rc    = vox_on_menu_permissions(_state, which);
    if (rc == 3) {
        vox_menu_ring_push(7, which);
    }
}

- (void)onMenuCopyDiag:(NSMenuItem *)sender {
    (void) sender;
    int32_t rc = vox_on_menu_copy_diag(_state);
    if (rc == 3) {
        vox_menu_ring_push(8, -1);
    }
}

- (void)onMenuRevealLog:(NSMenuItem *)sender {
    (void) sender;
    int32_t rc = vox_on_menu_reveal_log(_state);
    if (rc == 3) {
        vox_menu_ring_push(9, -1);
    }
}

- (void)onMenuRetryTap:(NSMenuItem *)sender {
    (void) sender;
    int32_t rc = vox_on_menu_retry_tap(_state);
    if (rc == 3) {
        vox_menu_ring_push(10, -1);
    } else if (rc == 0) {
        vox_menu_ring_drain(_state);
    }
}

@end

// ---- PR7 bounded menu-action ring (Busy backpressure) ----
// Blood exports claim the hot box; a contended claim returns 3 (Busy)
// and the action would silently vanish. Instead the shim dispatch
// (below) enqueues (kind,id) into this bounded ring (16 slots) and
// replays after the next successful reload/toggle claim. Drops past
// capacity are counted, never silent. `drained` counts replayed
// actions (the menu-probe2 drain drives replay explicitly).
static constexpr int32_t kMenuRingCap = 16;
static int32_t g_menu_ring_kind[kMenuRingCap];
static int32_t g_menu_ring_id[kMenuRingCap];
static int32_t g_menu_ring_head = 0;
static int32_t g_menu_ring_tail = 0;
static int32_t g_menu_ring_dropped = 0;
static int32_t g_menu_ring_enqueued = 0;
static int32_t g_menu_ring_drained = 0;
static int32_t g_probe_open_enabled = -1;
static int32_t g_probe_reload_enabled = -1;

static void vox_menu_ring_push(int32_t kind, int32_t id) {
    int32_t next = (g_menu_ring_tail + 1) % kMenuRingCap;
    if (next == g_menu_ring_head) {
        ++g_menu_ring_dropped;
        vlog("menu ring full: dropped kind=%d id=%d dropped_total=%d", kind, id, g_menu_ring_dropped);
        return;
    }
    g_menu_ring_kind[g_menu_ring_tail] = kind;
    g_menu_ring_id[g_menu_ring_tail]   = id;
    g_menu_ring_tail                   = next;
    ++g_menu_ring_enqueued;
}

static int32_t vox_menu_dispatch(uint64_t state, int32_t kind, int32_t id);
static void vox_menu_ring_drain(uint64_t state);

static VoxController * g_controller = nil;

// ---------------------------------------------------------------------------
// C ABI implementations
// ---------------------------------------------------------------------------
extern "C" {

int32_t vox_app_run(uint64_t state, bool show_menu_bar) {
    @autoreleasepool {
        NSApplication * app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        VoxController * ctrl = [[VoxController alloc] init];
        ctrl->_state         = state;
        ctrl->_showMenuBar   = show_menu_bar ? YES : NO;
        g_controller         = ctrl;
        app.delegate         = ctrl;
        vlog("vox_app_run enter (state=%llu show_menu_bar=%d)", static_cast<unsigned long long>(state), show_menu_bar ? 1 : 0);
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
    // VOX_SYNTHETIC_TAG is 0x564F5831 (1448040497 decimal). Compare as int64_t.
    return ud == static_cast<int64_t>(VOX_SYNTHETIC_TAG);
}

static dispatch_queue_t vox_audio_queue() {
    static dispatch_queue_t q = nullptr;
    static dispatch_once_t once = 0;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        q = dispatch_queue_create("com.local.vox.audio", attr);
    });
    return q;
}

bool vox_audio_start(uint32_t sid, const char * mic_uid) {
    // Serial audio queue like upstream (vox.mm:2542): AudioQueueStart can
    // block on a cold mic prompt, so this never runs on main/tap threads.
    std::string uid = mic_uid ? mic_uid : "";
    __block bool ok = false;
    dispatch_sync(vox_audio_queue(), ^{
        ok = g_recorder.start(uid, sid);
    });
    return ok;
}

bool vox_audio_start_async(uint32_t sid, const char * mic_uid) {
    vlog("audio_start_async sid=%u", sid);
    std::string uid = mic_uid ? mic_uid : "";
    dispatch_async(vox_audio_queue(), ^{
        (void)g_recorder.start(uid, sid);
    });
    return true;
}

uint64_t vox_audio_pcm_len(void) {
    return static_cast<uint64_t>(g_recorder.pcm_len());
}

uint64_t vox_audio_pcm_copy(float * out, uint64_t cap) {
    uint64_t n = static_cast<uint64_t>(g_recorder.pcm_copy(out, static_cast<size_t>(cap)));
    vlog("audio_pcm_copy cap=%llu copied=%llu", static_cast<unsigned long long>(cap),
         static_cast<unsigned long long>(n));
    return n;
}

void vox_audio_levels(float * bands9, float * level) {
    g_recorder.levels(bands9, level);
}

uint64_t vox_audio_stop(uint32_t sid) {
    vlog("audio_stop begin sid=%u", sid);
    // Bounded stop: the serial audio queue can be wedged inside
    // AudioQueueStart awaiting an XPC reply (headless hosts; sample-
    // verified mach_msg park). dispatch_sync behind it never returns.
    // Run the stop on a detached worker with a 3 s deadline, mirroring
    // vox_audio_probe; on timeout return the last copied-out length
    // (stopped_pcm / pcm) so callers take the drop path instead of
    // hanging. stop() itself only touches recorder state under locks.
    struct StopState {
        uint32_t sid = 0;
        std::atomic<int> done{0};
        uint64_t n = 0;
    };
    auto * st = new StopState();
    st->sid = sid;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::vector<float> pcm = g_recorder.stop(st->sid);
        {
            std::lock_guard<std::mutex> lk(g_recorder.pcm_mu);
            g_recorder.stopped_pcm = pcm;
        }
        st->n = static_cast<uint64_t>(pcm.size());
        st->done.store(1, std::memory_order_release);
    });
    uint64_t waited = 0;
    while (waited < 3000) {
        if (st->done.load(std::memory_order_acquire)) {
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(25));
        waited += 25;
    }
    if (st->done.load(std::memory_order_acquire)) {
        uint64_t n = st->n;
        delete st;
        vlog("audio_stop done sid=%u n=%llu", sid, static_cast<unsigned long long>(n));
        return n;
    }
    vlog("audio_stop TIMEOUT sid=%u after 3000ms (queue wedged; returning cached len)", sid);
    uint64_t n = static_cast<uint64_t>(g_recorder.pcm_len());
    // Leak st deliberately (mirrors vox_audio_probe): the detached
    // worker may still write st->n/done after we give up.
    return n;
}

bool vox_audio_snapshot(uint32_t sid, uint64_t last_snap, uint64_t min_delta,
                        float * out, uint64_t cap, uint64_t * out_voice, uint64_t * out_len) {
    vlog("audio_snapshot begin sid=%u last_snap=%llu min_delta=%llu cap=%llu", sid,
         static_cast<unsigned long long>(last_snap), static_cast<unsigned long long>(min_delta),
         static_cast<unsigned long long>(cap));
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
    vlog("audio_snapshot done ok=%d voice=%llu len=%llu", ok ? 1 : 0,
         static_cast<unsigned long long>(voice), static_cast<unsigned long long>(len));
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
    vlog("deliver_text len=%llu target=%d", text ? static_cast<unsigned long long>(std::strlen(text)) : 0ULL, target);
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
    // Async play: the tap thread budget is <1ms and NSSound [play] can
    // block on an audio XPC round-trip (headless hosts wedge forever).
    // Upstream plays on the main queue path; here a utility-queue hop
    // keeps the call non-blocking from any caller thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSString * name = start_sound ? @"Tink" : @"Pop";
            NSSound * s     = [NSSound soundNamed:name];
            if (s) {
                [s stop];
                s.volume = volume;
                [s play];
            }
        }
    });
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
    if (dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL) == dispatch_queue_get_label(dispatch_get_main_queue())) {
        g_controller->_state = state;
        g_controller->_hudVisible = YES;
        [g_controller presentHudPanelOnActiveSpace];
        [g_controller ensureHudTimerRunning];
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
    if (dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL) == dispatch_queue_get_label(dispatch_get_main_queue())) {
        VoxHudState st = g_controller->_hudView->_st;
        (void) vox_hud_tick(state, &st, 1.0f / 120.0f);
        st.measured_text_h = [g_controller->_hudView measuredHeightForText:g_controller->_hudView->_liveText];
        g_controller->_hudView->_st = st;
        bool alive_now = !(st.mode == VOX_HUD_CLOSING && st.opacity < 0.015f);
        [g_controller->_hudView setNeedsDisplay:YES];
        if (alive_now) {
            [g_controller presentHudPanelOnActiveSpace];
            [g_controller ensureHudTimerRunning];
        }
        return alive_now;
    }
    __block bool alive = false;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!g_controller || !g_controller->_hudView) {
            return;
        }
        VoxHudState st = g_controller->_hudView->_st;
        (void) vox_hud_tick(state, &st, 1.0f / 120.0f);
        st.measured_text_h = [g_controller->_hudView measuredHeightForText:g_controller->_hudView->_liveText];
        g_controller->_hudView->_st = st;
        alive = !(st.mode == VOX_HUD_CLOSING && st.opacity < 0.015f);
        [g_controller->_hudView setNeedsDisplay:YES];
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
    if (dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL) == dispatch_queue_get_label(dispatch_get_main_queue())) {
        VoxHudState st = g_controller->_hudView->_st;
        st.mode = VOX_HUD_CLOSING;
        (void) vox_hud_tick(g_controller->_state, &st, 1.0f / 120.0f);
        g_controller->_hudView->_st = st;
        [g_controller->_hudView setNeedsDisplay:YES];
        [g_controller ensureHudTimerRunning];
        return;
    }
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!g_controller || !g_controller->_hudView) {
            return;
        }
        // Drive one closing tick synchronously, then let the link finish it.
        VoxHudState st = g_controller->_hudView->_st;
        st.mode = VOX_HUD_CLOSING;
        (void) vox_hud_tick(g_controller->_state, &st, 1.0f / 120.0f);
        g_controller->_hudView->_st = st;
        [g_controller->_hudView setNeedsDisplay:YES];
        [g_controller ensureHudTimerRunning];
    });
}

void vox_hud_set_text(const char * text) {
    vlog("hud_set_text len=%llu %.80s", text ? static_cast<unsigned long long>(std::strlen(text)) : 0ULL,
         text ? text : "");
    if (!g_controller) {
        return;
    }
    NSString * ns_text = text ? [NSString stringWithUTF8String:text] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_controller && g_controller->_hudView) {
            [g_controller->_hudView setLiveText:ns_text];
        }
    });
}

float vox_hud_measured_height(void) {
    if (!g_controller || !g_controller->_hudView) {
        return 0.0f;
    }
    if (dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL) == dispatch_queue_get_label(dispatch_get_main_queue())) {
        return static_cast<float>([g_controller->_hudView measuredHeightForText:g_controller->_hudView->_liveText]);
    }
    __block float h = 0.0f;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (g_controller && g_controller->_hudView) {
            h = static_cast<float>([g_controller->_hudView measuredHeightForText:g_controller->_hudView->_liveText]);
        }
    });
    return h;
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

// ---- Vocabulary arena (single slot, worker-confined; see header) ----
// Mirrors vox.mm:740-751: the pointer array and every pointed-to string
// outlive the transcribe_run call.
namespace {
std::vector<std::string> g_vocab_words;
std::vector<const char *> g_vocab_ptrs;
}  // namespace

const char ** vox_vocab_begin(const char * blob, int32_t len) {
    vlog("vocab_begin len=%d", len);
    g_vocab_words.clear();
    g_vocab_ptrs.clear();
    if (len <= 0 || !blob) {
        return nullptr;
    }
    const char * p   = blob;
    const char * end = blob + len;
    while (p < end) {
        const char * nul = static_cast<const char *>(std::memchr(p, '\0', static_cast<size_t>(end - p)));
        const char * seg_end = nul ? nul : end;
        if (seg_end > p) {
            g_vocab_words.emplace_back(p, static_cast<size_t>(seg_end - p));
        }
        if (!nul) {
            break;
        }
        p = nul + 1;
    }
    if (g_vocab_words.empty()) {
        return nullptr;
    }
    g_vocab_ptrs.reserve(g_vocab_words.size());
    for (const std::string & w : g_vocab_words) {
        g_vocab_ptrs.push_back(w.c_str());
    }
    return g_vocab_ptrs.data();
}

void vox_vocab_free(void) {
    g_vocab_words.clear();
    g_vocab_ptrs.clear();
    g_vocab_words.shrink_to_fit();
    g_vocab_ptrs.shrink_to_fit();
}

// ---- Menu rendering (Blood decides, shim renders) ----
// Renders one Blood item list into `menu`. Returns rendered count.
static int32_t render_menu_items(NSMenu * menu, const VoxMenuItem * items, int32_t n, VoxController * target) {
    if (!menu || !items || n <= 0) {
        return 0;
    }
    int32_t count = 0;
    for (int32_t i = 0; i < n; ++i) {
        const VoxMenuItem & it = items[i];
        NSString * title = it.title ? [NSString stringWithUTF8String:it.title] : @"";
        if (it.kind == 6) {
            [menu addItem:[NSMenuItem separatorItem]];
            ++count;
            continue;
        }
        SEL sel = nil;
        if (it.kind == 1) {
            sel = @selector(onMenuCopy:);
        } else if (it.kind == 2) {
            sel = @selector(onMenuToggle:);
        } else if (it.kind == 5) {
            sel = @selector(onMenuQuit:);
        } else if (it.kind == 3) {
            sel = @selector(onMenuOpen:);
        } else if (it.kind == 4) {
            sel = @selector(onMenuReload:);
        } else if (it.kind == 7) {
            sel = @selector(onMenuPermissions:);
        } else if (it.kind == 8) {
            sel = @selector(onMenuCopyDiag:);
        } else if (it.kind == 9) {
            sel = @selector(onMenuRevealLog:);
        } else if (it.kind == 10) {
            sel = @selector(onMenuRetryTap:);
        }
        NSMenuItem * mi = [[NSMenuItem alloc] initWithTitle:title action:sel keyEquivalent:(it.kind == 5 ? @"q" : @"")];
        if (target) {
            mi.target = target;
        }
        mi.tag = static_cast<NSInteger>(it.id);
        // Blood owns the decision (menu_state): header disabled, every
        // actionable item enabled (upstream rebuildMenu defaults).
        mi.enabled = it.enabled ? YES : NO;
        if (it.kind == 2) {
            mi.state = it.on ? NSControlStateValueOn : NSControlStateValueOff;
        }
        if (it.kind == 3) {
            g_probe_open_enabled = it.enabled ? 1 : 0;
        } else if (it.kind == 4) {
            g_probe_reload_enabled = it.enabled ? 1 : 0;
        }
        [menu addItem:mi];
        ++count;
    }
    return count;
}

int32_t vox_menu_set_items(const VoxMenuItem * items, int32_t n) {
    if (!g_controller) {
        return -1;
    }
    if (!g_controller->_statusItem) {
        return -1;
    }
    if (dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL) == dispatch_queue_get_label(dispatch_get_main_queue())) {
        NSMenu * menu = [[NSMenu alloc] init];
        int32_t c     = render_menu_items(menu, items, n, g_controller);
        g_controller->_statusItem.menu = menu;
        // Refresh icon from the last setIconActive state (ready until an
        // explicit active=true arrives; hud begin/end drive this in the
        // live app via vox_hud_show paths — keep menu rebuild icon-neutral).
        vlog("menu set_items rendered=%d", c);
        return c;
    }
    __block int32_t c = -1;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!g_controller || !g_controller->_statusItem) {
            c = -1;
            return;
        }
        NSMenu * menu = [[NSMenu alloc] init];
        c             = render_menu_items(menu, items, n, g_controller);
        g_controller->_statusItem.menu = menu;
        vlog("menu set_items rendered=%d", c);
    });
    return c;
}

int32_t vox_menu_probe_render(const VoxMenuItem * items, int32_t n) {
    // Offscreen build only: no status item, no run loop, no AX trust.
    @autoreleasepool {
        NSMenu * menu = [[NSMenu alloc] init];
        return render_menu_items(menu, items, n, nil);
    }
}


// ---- PR7: Blood-driven icon + open + action seams ----

static int32_t g_last_open_result = -1;  // packed last request (probe)

void vox_set_icon(bool active, bool ready) {
    g_icon_probe_state = (active ? 1 : 0) | (ready ? 2 : 0);
    if (!g_controller) {
        return;
    }
    if (dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL) == dispatch_queue_get_label(dispatch_get_main_queue())) {
        [g_controller setIconActive:active ? YES : NO ready:ready ? YES : NO];
        return;
    }
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (g_controller) {
            [g_controller setIconActive:active ? YES : NO ready:ready ? YES : NO];
        }
    });
}

int32_t vox_icon_state(void) {
    if (!g_controller) {
        return g_icon_probe_state < 0 ? 0 : g_icon_probe_state;
    }
    return (g_controller->_iconActive ? 1 : 0) | (g_controller->_iconReady ? 2 : 0);
}

int32_t vox_open_config(const char * path) {
    if (!path || !path[0]) {
        return 0;
    }
    // Probe-safe: NSWorkspace openURL needs a running NSApplication;
    // without one (menu-probe2 has no [app run]) it raises. Lacking an
    // app, return 2 = "path valid, would open" so probes can assert
    // the Blood->shim handoff without an app. In the live app
    // g_controller exists only while [app run] is active.
    if (!g_controller) {
        NSString * p = [NSString stringWithUTF8String:path];
        g_last_open_result = p ? 2 : 0;
        return g_last_open_result;
    }
    __block int32_t opened = 0;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSString * ns_path = [NSString stringWithUTF8String:path];
        if (ns_path) {
            opened = [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:ns_path]] ? 1 : 0;
        }
    });
    return opened;
}

int32_t vox_menu_probe_enabled_packed(void) {
    return (g_probe_open_enabled < 0 ? 0 : g_probe_open_enabled) | ((g_probe_reload_enabled < 0 ? 0 : g_probe_reload_enabled) << 1);
}

void vox_menu_probe_enabled(int32_t * open_enabled, int32_t * reload_enabled) {
    if (open_enabled) {
        *open_enabled = g_probe_open_enabled;
    }
    if (reload_enabled) {
        *reload_enabled = g_probe_reload_enabled;
    }
}

int32_t vox_last_open_result(void) { return g_last_open_result; }

// ---- Live permission/tap/bundle probes (2026-12-29 crashfix) ----
// Callable from any thread without a running NSApplication (probes run
// app-less). vox_ax_trusted is the NO-PROMPT variant only —
// AXIsProcessTrustedWithOptions(.., prompt=YES) must never run here or
// the poll would spam the system prompt every second.
bool vox_ax_trusted(void) { return AXIsProcessTrusted(); }

int32_t vox_mic_status(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
        case AVAuthorizationStatusNotDetermined: return 0;
        case AVAuthorizationStatusRestricted:    return 1;
        case AVAuthorizationStatusDenied:        return 2;
        case AVAuthorizationStatusAuthorized:    return 3;
        default:                                 return -1;
    }
}

bool vox_tap_installed(void) { return g_event_tap_port != nullptr; }

const char * vox_bundle_path(void) {
    static std::string cached;
    static dispatch_once_t once = 0;
    dispatch_once(&once, ^{
        NSString * p = [[NSBundle mainBundle] bundlePath];
        cached = ns_to_std(p);
    });
    return cached.empty() ? "" : cached.c_str();
}

static int32_t g_last_perm_result = -1;
static int32_t g_last_reveal_result = -1;

int32_t vox_open_permissions_screen(int32_t which) {
    const char * url = (which == 1)
        ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        : "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
    // Probe-safe like vox_open_config: without a live app (no
    // g_controller) the URL cannot open; report 2 = valid, app-less.
    if (!g_controller) {
        g_last_perm_result = 2;
        vlog("open_permissions_screen which=%d result=2 (no app; probe)", which);
        return g_last_perm_result;
    }
    __block int32_t opened = 0;
    // MAIN-QUEUE invariant: NSWorkspace open hops to the main queue
    // (dispatch_sync) exactly like vox_open_config. Accessory app:
    // after openURL we deliberately do NOT activate ourselves —
    // System Settings fronts itself.
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSURL * u = [NSURL URLWithString:@(url)];
        if (u) {
            opened = [[NSWorkspace sharedWorkspace] openURL:u] ? 1 : 0;
        }
    });
    g_last_perm_result = opened;
    vlog("open_permissions_screen which=%d result=%d", which, opened);
    return opened;
}

int32_t vox_last_perm_result(void) { return g_last_perm_result; }

int32_t vox_reveal_in_finder(const char * path) {
    if (!path || !path[0]) {
        g_last_reveal_result = 0;
        vlog("reveal_in_finder failed (empty path)");
        return 0;
    }
    if (!g_controller) {
        g_last_reveal_result = 2;
        vlog("reveal_in_finder path=%s result=2 (no app; probe)", path);
        return g_last_reveal_result;
    }
    __block int32_t done = 0;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSURL * u = [NSURL fileURLWithPath:@(path)];
        if (u) {
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[u]];
            done = 1;
        }
    });
    g_last_reveal_result = done;
    vlog("reveal_in_finder path=%s result=%d", path, done);
    return done;
}

int32_t vox_last_reveal_result(void) { return g_last_reveal_result; }

int32_t vox_menu_drops(void) {
    // Packed: dropped[0..16) | enqueued[16..24) | drained[24..32).
    return (g_menu_ring_dropped & 0xFFFF) | ((g_menu_ring_enqueued & 0xFF) << 16) |
           ((g_menu_ring_drained & 0xFF) << 24);
}

static int32_t vox_menu_dispatch(uint64_t state, int32_t kind, int32_t id) {
    if (kind == 3) {
        // The Blood export returns its own claim code (0 ok); the
        // NSWorkspace open result (1/0/2) is reported via a static
        // so probes need not conflate the two. Probe2 asserts the
        // export ran (rc 0) + path handoff via vox_open_config's
        // return recorded here.
        return vox_on_menu_open(state);
    }
    if (kind == 4) {
        return vox_on_menu_reload(state);
    }
    if (kind == 2) {
        int32_t rc = vox_on_menu_toggle(state, id);
        if (rc == 3) {
            vox_menu_ring_push(2, id);
        } else if (rc == 0) {
            vox_menu_ring_drain(state);
        }
        return rc;
    }
    if (kind == 7) {
        int32_t rc = vox_on_menu_permissions(state, id);
        if (rc == 3) {
            vox_menu_ring_push(7, id);
        }
        return rc;
    }
    if (kind == 8) {
        int32_t rc = vox_on_menu_copy_diag(state);
        if (rc == 3) {
            vox_menu_ring_push(8, -1);
        }
        return rc;
    }
    if (kind == 9) {
        int32_t rc = vox_on_menu_reveal_log(state);
        if (rc == 3) {
            vox_menu_ring_push(9, -1);
        }
        return rc;
    }
    if (kind == 10) {
        int32_t rc = vox_on_menu_retry_tap(state);
        if (rc == 3) {
            vox_menu_ring_push(10, -1);
        } else if (rc == 0) {
            vox_menu_ring_drain(state);
        }
        return rc;
    }
    return -100;
}

static void vox_menu_ring_drain(uint64_t state) {
    while (g_menu_ring_head != g_menu_ring_tail) {
        int32_t kind = g_menu_ring_kind[g_menu_ring_head];
        int32_t id   = g_menu_ring_id[g_menu_ring_head];
        int32_t rc   = vox_menu_dispatch(state, kind, id);
        if (rc == 3) {
            return;
        }
        g_menu_ring_head = (g_menu_ring_head + 1) % kMenuRingCap;
        ++g_menu_ring_drained;
    }
}

int32_t vox_menu_action_for_test(int32_t kind, int32_t id, int32_t on, uint64_t state) {
    (void) on;
    static NSMenuItem * probe_item = nil;
    static dispatch_once_t probe_once = 0;
    @autoreleasepool {
        dispatch_once(&probe_once, ^{
            probe_item = [[NSMenuItem alloc] initWithTitle:@"probe" action:nil keyEquivalent:@""];
        });
        probe_item.tag = static_cast<NSInteger>(id);
        if (!g_controller) {
            return vox_menu_dispatch(state, kind, id);
        }
        probe_item.target = g_controller;
        if (kind == 3) {
            probe_item.action = @selector(onMenuOpen:);
        } else if (kind == 4) {
            probe_item.action = @selector(onMenuReload:);
        } else if (kind == 2) {
            probe_item.action = @selector(onMenuToggle:);
        } else if (kind == 7) {
            probe_item.action = @selector(onMenuPermissions:);
        } else if (kind == 8) {
            probe_item.action = @selector(onMenuCopyDiag:);
        } else if (kind == 9) {
            probe_item.action = @selector(onMenuRevealLog:);
        } else if (kind == 10) {
            probe_item.action = @selector(onMenuRetryTap:);
        } else {
            return -100;
        }
        (void) [g_controller performSelector:probe_item.action withObject:probe_item];
        return 0;
    }
}

}  // extern "C"
