#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>

#include "transcribe.h"

#include <fcntl.h>
#include <pthread/qos.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <functional>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

using Clock = std::chrono::steady_clock;

constexpr int64_t kSyntheticEventTag = 0x564F5831;  // 'VOX1'

void vlog(const char * fmt, ...) {
    struct timeval tv{};
    gettimeofday(&tv, nullptr);
    struct tm tm_now{};
    localtime_r(&tv.tv_sec, &tm_now);
    char prefix[32];
    std::snprintf(prefix, sizeof(prefix), "%02d:%02d:%02d.%03d vox: ",
                  tm_now.tm_hour, tm_now.tm_min, tm_now.tm_sec, static_cast<int>(tv.tv_usec / 1000));
    std::fputs(prefix, stderr);
    va_list ap;
    va_start(ap, fmt);
    std::vfprintf(stderr, fmt, ap);
    va_end(ap);
    std::fputc('\n', stderr);
    std::fflush(stderr);
}

std::string expand_tilde(const std::string & p) {
    if (!p.empty() && p[0] == '~') {
        const char * home = std::getenv("HOME");
        if (home) {
            return std::string(home) + p.substr(1);
        }
    }
    return p;
}

std::string trim_ws(const std::string & s) {
    size_t a = 0;
    while (a < s.size() && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) {
        ++a;
    }
    size_t b = s.size();
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) {
        --b;
    }
    return s.substr(a, b - a);
}

std::string to_lower_ascii(std::string s) {
    for (char & c : s) {
        if (c >= 'A' && c <= 'Z') {
            c = static_cast<char>(c - 'A' + 'a');
        }
    }
    return s;
}

std::string json_escape(const std::string & in) {
    std::string out;
    out.reserve(in.size() + 16);
    for (unsigned char c : in) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
        }
    }
    return out;
}

struct Config {
    std::string model_path =
        expand_tilde("~/.local/share/vox/models/parakeet-unified-en-0.6b-Q8_0.gguf");
    std::string ane_dir =
        expand_tilde("~/.local/share/vox/models/parakeet-unified-en-0.6b.ane");
    std::string mic_uid             = "BuiltInMicrophoneDevice";
    bool        minimal_punctuation = true;
    bool        lowercase           = true;
    bool        clean_fillers       = true;
    bool        sounds              = true;
    float       sound_volume        = 0.35f;
    bool        double_tap_lock     = true;
    bool        live_transcript     = true;
    bool        show_menu_bar       = false;
    std::vector<std::string>                         vocabulary;
    std::vector<std::pair<std::string, std::string>> replacements;
};

std::string config_file_path() {
    return expand_tilde("~/.config/vox/config.json");
}

std::string history_file_path() {
    return expand_tilde("~/.local/share/vox/history.ndjson");
}

Config load_config() {
    Config cfg;
    @autoreleasepool {
        NSString * path = [NSString stringWithUTF8String:config_file_path().c_str()];
        NSData * data   = [NSData dataWithContentsOfFile:path];
        if (!data) {
            return cfg;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            return cfg;
        }
        NSDictionary * d = (NSDictionary *) obj;
        if ([d[@"model"] isKindOfClass:[NSString class]]) {
            cfg.model_path = expand_tilde([d[@"model"] UTF8String]);
        }
        if ([d[@"ane_dir"] isKindOfClass:[NSString class]]) {
            cfg.ane_dir = expand_tilde([d[@"ane_dir"] UTF8String]);
        }
        if ([d[@"mic_uid"] isKindOfClass:[NSString class]]) {
            cfg.mic_uid = [d[@"mic_uid"] UTF8String];
        }
        if ([d[@"minimal_punctuation"] isKindOfClass:[NSNumber class]]) {
            cfg.minimal_punctuation = [d[@"minimal_punctuation"] boolValue];
        }
        if ([d[@"lowercase"] isKindOfClass:[NSNumber class]]) {
            cfg.lowercase = [d[@"lowercase"] boolValue];
        }
        if ([d[@"clean_fillers"] isKindOfClass:[NSNumber class]]) {
            cfg.clean_fillers = [d[@"clean_fillers"] boolValue];
        }
        if ([d[@"sounds"] isKindOfClass:[NSNumber class]]) {
            cfg.sounds = [d[@"sounds"] boolValue];
        }
        if ([d[@"sound_volume"] isKindOfClass:[NSNumber class]]) {
            cfg.sound_volume = [d[@"sound_volume"] floatValue];
        }
        if ([d[@"double_tap_lock"] isKindOfClass:[NSNumber class]]) {
            cfg.double_tap_lock = [d[@"double_tap_lock"] boolValue];
        }
        if ([d[@"live_transcript"] isKindOfClass:[NSNumber class]]) {
            cfg.live_transcript = [d[@"live_transcript"] boolValue];
        }
        if ([d[@"show_menu_bar"] isKindOfClass:[NSNumber class]]) {
            cfg.show_menu_bar = [d[@"show_menu_bar"] boolValue];
        }
        if ([d[@"vocabulary"] isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *) d[@"vocabulary"]) {
                if ([item isKindOfClass:[NSString class]]) {
                    std::string term = trim_ws([item UTF8String]);
                    if (!term.empty()) {
                        cfg.vocabulary.push_back(std::move(term));
                    }
                }
            }
        }
        if ([d[@"replacements"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary * reps = (NSDictionary *) d[@"replacements"];
            for (id k in reps) {
                id v = reps[k];
                if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSString class]]) {
                    std::string ks = trim_ws([k UTF8String]);
                    std::string vs = trim_ws([v UTF8String]);
                    if (!ks.empty()) {
                        cfg.replacements.emplace_back(std::move(ks), std::move(vs));
                    }
                }
            }
        }
    }
    return cfg;
}

void save_config_toggles(const Config & cfg) {
    @autoreleasepool {
        NSString * path = [NSString stringWithUTF8String:config_file_path().c_str()];
        NSData * data   = [NSData dataWithContentsOfFile:path];
        NSMutableDictionary * d = [NSMutableDictionary dictionary];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                [d addEntriesFromDictionary:(NSDictionary *) obj];
            }
        }
        d[@"minimal_punctuation"] = @(cfg.minimal_punctuation);
        d[@"lowercase"]           = @(cfg.lowercase);
        d[@"clean_fillers"]       = @(cfg.clean_fillers);
        d[@"sounds"]              = @(cfg.sounds);
        d[@"live_transcript"]     = @(cfg.live_transcript);
        NSData * out = [NSJSONSerialization dataWithJSONObject:d
                                                       options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                         error:nil];
        if (out) {
            [out writeToFile:path atomically:YES];
        }
    }
}

bool is_word_char(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

std::string apply_replacements(const std::string & in,
                               const std::vector<std::pair<std::string, std::string>> & reps) {
    if (reps.empty() || in.empty()) {
        return in;
    }
    std::string out = in;
    for (const auto & kv : reps) {
        std::string needle = to_lower_ascii(kv.first);
        if (needle.empty()) {
            continue;
        }
        std::string low = to_lower_ascii(out);
        std::string next;
        next.reserve(out.size());
        size_t pos = 0;
        while (pos < out.size()) {
            size_t found = low.find(needle, pos);
            if (found == std::string::npos) {
                next.append(out, pos, std::string::npos);
                break;
            }
            bool left_ok  = (found == 0 || !is_word_char(out[found - 1]));
            size_t end    = found + needle.size();
            bool right_ok = (end == out.size() || !is_word_char(out[end]));
            if (left_ok && right_ok) {
                next.append(out, pos, found - pos);
                next.append(kv.second);
                pos = end;
            } else {
                next.append(out, pos, found - pos + 1);
                pos = found + 1;
            }
        }
        out = std::move(next);
    }
    return out;
}

bool is_filler_word(const std::string & tok) {
    std::string low = to_lower_ascii(tok);
    while (!low.empty() && (low.back() == ',' || low.back() == '.' || low.back() == ';' || low.back() == '!')) {
        low.pop_back();
    }
    return low == "uh" || low == "um" || low == "uhh" || low == "umm" || low == "uhhh" || low == "ummm";
}

bool looks_like_url_or_email(const std::string & tok) {
    std::string low = to_lower_ascii(tok);
    if (low.rfind("http://", 0) == 0 || low.rfind("https://", 0) == 0 || low.rfind("www.", 0) == 0) {
        return true;
    }
    size_t at = low.find('@');
    if (at != std::string::npos && at > 0 && at + 3 < low.size()) {
        size_t dot = low.find('.', at + 1);
        if (dot != std::string::npos && dot > at + 1 && dot + 1 < low.size()) {
            return true;
        }
    }
    return false;
}

bool is_trim_punct_ascii(char c) {
    return c == '.' || c == ',' || c == ';' || c == ':' || c == '!' || c == '"' || c == '\'';
}

bool starts_with_smart_quote(const std::string & s) {
    if (s.size() >= 3 && static_cast<uint8_t>(s[0]) == 0xE2 && static_cast<uint8_t>(s[1]) == 0x80) {
        uint8_t b = static_cast<uint8_t>(s[2]);
        return b == 0x9C || b == 0x9D || b == 0x98 || b == 0x99;
    }
    return false;
}

bool ends_with_smart_quote(const std::string & s) {
    if (s.size() >= 3 && static_cast<uint8_t>(s[s.size() - 3]) == 0xE2 &&
        static_cast<uint8_t>(s[s.size() - 2]) == 0x80) {
        uint8_t b = static_cast<uint8_t>(s.back());
        return b == 0x9C || b == 0x9D || b == 0x98 || b == 0x99;
    }
    return false;
}

std::string clean_token_minimal_punct(std::string tok) {
    if (tok.empty()) {
        return "";
    }
    if (looks_like_url_or_email(tok)) {
        while (!tok.empty()) {
            if (is_trim_punct_ascii(tok.back())) {
                tok.pop_back();
            } else if (ends_with_smart_quote(tok)) {
                tok.resize(tok.size() - 3);
            } else {
                break;
            }
        }
        return tok;
    }
    while (!tok.empty()) {
        if (is_trim_punct_ascii(tok.front())) {
            tok.erase(tok.begin());
        } else if (starts_with_smart_quote(tok)) {
            tok.erase(0, 3);
        } else {
            break;
        }
    }
    while (!tok.empty()) {
        if (is_trim_punct_ascii(tok.back())) {
            tok.pop_back();
        } else if (ends_with_smart_quote(tok)) {
            tok.resize(tok.size() - 3);
        } else {
            break;
        }
    }
    while (tok.size() >= 2 && ((tok[tok.size() - 2] == '!' && tok.back() == '?') ||
                               (tok[tok.size() - 2] == '?' && tok.back() == '!'))) {
        tok.resize(tok.size() - 2);
        tok.push_back('?');
    }
    if (tok.size() >= 2 && (tok.back() == ')' || tok.back() == ']')) {
        char close = tok.back();
        tok.pop_back();
        while (!tok.empty() && (tok.back() == '.' || tok.back() == ',' || tok.back() == ';' ||
                                tok.back() == ':' || tok.back() == '!')) {
            tok.pop_back();
        }
        tok.push_back(close);
    }
    bool only_punct = !tok.empty() && tok != "?";
    for (char c : tok) {
        if (!is_trim_punct_ascii(c) && c != '?' && c != '-') {
            only_punct = false;
            break;
        }
    }
    if (only_punct) {
        return "";
    }
    return tok;
}

std::string postprocess_text(std::string text, const Config & cfg) {
    text = trim_ws(text);
    if (text.empty()) {
        return "";
    }
    text = apply_replacements(text, cfg.replacements);

    if (cfg.minimal_punctuation) {
        std::string no_dash;
        no_dash.reserve(text.size());
        for (size_t i = 0; i < text.size();) {
            if (i + 2 < text.size() && static_cast<uint8_t>(text[i]) == 0xE2 &&
                static_cast<uint8_t>(text[i + 1]) == 0x80 &&
                (static_cast<uint8_t>(text[i + 2]) == 0x93 || static_cast<uint8_t>(text[i + 2]) == 0x94)) {
                no_dash.push_back(' ');
                i += 3;
            } else {
                no_dash.push_back(text[i++]);
            }
        }
        text = std::move(no_dash);
    }

    if (cfg.clean_fillers || cfg.minimal_punctuation) {
        std::istringstream iss(text);
        std::string tok;
        std::string joined;
        joined.reserve(text.size());
        while (iss >> tok) {
            if (cfg.clean_fillers && is_filler_word(tok)) {
                continue;
            }
            if (cfg.minimal_punctuation) {
                tok = clean_token_minimal_punct(std::move(tok));
                if (tok.empty()) {
                    continue;
                }
            }
            if (tok == "?" && !joined.empty()) {
                joined.push_back('?');
            } else {
                if (!joined.empty()) {
                    joined.push_back(' ');
                }
                joined.append(tok);
            }
        }
        text = std::move(joined);
    }

    if (cfg.lowercase) {
        text = to_lower_ascii(std::move(text));
    }
    return trim_ws(text);
}

void append_history_async(std::string app_name,
                          std::string raw_text,
                          std::string final_text,
                          int audio_ms,
                          int infer_ms,
                          int total_ms) {
    int64_t ts_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::system_clock::now().time_since_epoch())
                        .count();
    std::thread([=, app = std::move(app_name), raw = std::move(raw_text), txt = std::move(final_text)]() {
        std::string path = history_file_path();
        std::string dir  = expand_tilde("~/.local/share/vox");
        mkdir(dir.c_str(), 0700);
        int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0600);
        if (fd < 0) {
            return;
        }
        std::string line = "{\"ts\":" + std::to_string(ts_ms) +
                           ",\"app\":\"" + json_escape(app) +
                           "\",\"raw\":\"" + json_escape(raw) +
                           "\",\"text\":\"" + json_escape(txt) +
                           "\",\"audio_ms\":" + std::to_string(audio_ms) +
                           ",\"infer_ms\":" + std::to_string(infer_ms) +
                           ",\"total_ms\":" + std::to_string(total_ms) + "}\n";
        (void) write(fd, line.data(), line.size());
        close(fd);
    }).detach();
}

std::vector<std::string> load_recent_history(size_t max_items) {
    std::deque<std::string> ring;
    @autoreleasepool {
        std::ifstream f(history_file_path());
        std::string line;
        while (std::getline(f, line)) {
            if (line.empty()) {
                continue;
            }
            NSData * d = [NSData dataWithBytes:line.data() length:line.size()];
            id obj     = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                id t = ((NSDictionary *) obj)[@"text"];
                if ([t isKindOfClass:[NSString class]]) {
                    std::string s = trim_ws([t UTF8String]);
                    if (!s.empty()) {
                        ring.push_back(std::move(s));
                        if (ring.size() > max_items) {
                            ring.pop_front();
                        }
                    }
                }
            }
        }
    }
    return std::vector<std::string>(ring.rbegin(), ring.rend());
}

// ============================================================================
// In-process ANE Parakeet Engine + Keepalive Prewarmer
// ============================================================================

extern "C" __attribute__((weak)) bool transcribe_parakeet_prewarm_ane(struct transcribe_session * session, int long_bucket);

enum class InputTarget {
    NativeEditable,
    MaybeEditable,
    NotEditable,
};

struct TargetProbe {
    std::mutex              mu;
    std::condition_variable cv;
    bool                    ready  = false;
    InputTarget             target = InputTarget::MaybeEditable;
    std::string             app_name;
    int                     ax_ms = 0;

    void finish(InputTarget t, std::string app, int ms) {
        {
            std::lock_guard<std::mutex> lk(mu);
            target   = t;
            app_name = std::move(app);
            ax_ms    = ms;
            ready    = true;
        }
        cv.notify_all();
    }

    InputTarget wait(std::string & app_inout, int & ax_ms_out) {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait_for(lk, std::chrono::milliseconds(20), [&]() { return ready; });
        if (ready) {
            if (app_inout.empty() && !app_name.empty()) {
                app_inout = app_name;
            }
            ax_ms_out = ax_ms;
            return target;
        }
        ax_ms_out = 20;
        return InputTarget::MaybeEditable;
    }
};

struct StageTimings {
    float mel_ms    = 0.0f;
    float encode_ms = 0.0f;
    float decode_ms = 0.0f;
};

struct DictationJob {
    uint64_t                     session_id;
    std::vector<float>           pcm;
    size_t                       last_voice_sample;
    Clock::time_point            released_at;
    std::string                  front_app;
    int                          stop_ms;
    std::shared_ptr<TargetProbe> probe;
};

struct VoxEngine {
    struct transcribe_model *   model   = nullptr;
    struct transcribe_session * session = nullptr;

    std::mutex               mu;
    std::condition_variable  cv;
    bool                     stop              = false;
    bool                     recording_active  = false;
    uint64_t                 recording_sid     = 0;
    Clock::time_point        recording_started{};
    uint64_t                 last_live_sid     = 0;
    size_t                   last_live_samples = 0;
    bool                     last_live_settled = false;
    Clock::time_point        last_live_at{};
    std::string              last_live_raw;
    std::string              last_live_text;
    std::deque<DictationJob> queue;

    Clock::time_point last_run{};
    bool              has_run = false;

    std::vector<float> short_silence = std::vector<float>(24000, 0.0f);  // 1.5 s -> T60
    std::vector<float> long_silence  = std::vector<float>(80000, 0.0f);  // 5.0 s -> T144

    std::mutex cfg_mu;
    Config     cfg;

    std::function<bool(uint64_t sid,
                       size_t last_snap,
                       size_t min_delta,
                       std::vector<float> & out_pcm,
                       size_t & out_voice_sample)>
        fetch_live_pcm;
    std::function<void(uint64_t sid, std::string text)> on_live_text;

    std::function<void(uint64_t sid,
                       std::string raw,
                       std::string text,
                       std::string app,
                       int audio_ms,
                       int stop_ms,
                       int infer_ms,
                       StageTimings stg,
                       std::shared_ptr<TargetProbe> probe,
                       Clock::time_point released_at)>
        on_result;

    std::thread worker;

    bool load(const Config & c) {
        {
            std::lock_guard<std::mutex> lk(cfg_mu);
            cfg = c;
        }
        if (!c.ane_dir.empty()) {
            setenv("TRANSCRIBE_PARAKEET_ANE_DIR", c.ane_dir.c_str(), 1);
        }
        struct transcribe_model_load_params lp;
        transcribe_model_load_params_init(&lp);
        lp.backend = TRANSCRIBE_BACKEND_AUTO;

        transcribe_status st = transcribe_model_load_file(c.model_path.c_str(), &lp, &model);
        if (st != TRANSCRIBE_OK || !model) {
            vlog("failed to load model %s (status=%d)", c.model_path.c_str(), static_cast<int>(st));
            return false;
        }

        struct transcribe_session_params sp;
        transcribe_session_params_init(&sp);
        sp.n_threads = 4;
        st           = transcribe_session_init(model, &sp, &session);
        if (st != TRANSCRIBE_OK || !session) {
            vlog("failed to init session (status=%d)", static_cast<int>(st));
            return false;
        }

        prewarm_sync(false, true);
        prewarm_sync(true, true);
        // Compile & cache VocabularyBias + warm decoder weights once at startup
        {
            int dummy_ms = 0;
            StageTimings dummy_stg{};
            (void) run_once(short_silence, c, dummy_ms, &dummy_stg);
        }
        return true;
    }

    void start_worker() {
        worker = std::thread([this]() {
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
            loop();
        });
    }

    void shutdown() {
        {
            std::lock_guard<std::mutex> lk(mu);
            stop = true;
        }
        cv.notify_all();
        if (worker.joinable()) {
            worker.join();
        }
        if (session) {
            transcribe_session_free(session);
            session = nullptr;
        }
        if (model) {
            transcribe_model_free(model);
            model = nullptr;
        }
    }

    void update_config(const Config & c) {
        std::lock_guard<std::mutex> lk(cfg_mu);
        cfg = c;
    }

    void notify_recording_started(uint64_t sid) {
        {
            std::lock_guard<std::mutex> lk(mu);
            recording_active  = true;
            recording_sid     = sid;
            recording_started = Clock::now();
            last_live_sid     = 0;
            last_live_samples = 0;
            last_live_settled = false;
            last_live_at      = recording_started;
            last_live_raw.clear();
            last_live_text.clear();
        }
        cv.notify_one();
    }

    void notify_recording_cancelled() {
        std::lock_guard<std::mutex> lk(mu);
        recording_active = false;
    }

    void enqueue(DictationJob job) {
        {
            std::lock_guard<std::mutex> lk(mu);
            recording_active = false;
            queue.push_back(std::move(job));
        }
        cv.notify_one();
    }

    void prewarm_sync(bool long_bucket, bool force, bool double_wake = false) {
        auto now = Clock::now();
        if (!force && has_run &&
            std::chrono::duration_cast<std::chrono::milliseconds>(now - last_run).count() < 900) {
            return;
        }
        auto t0 = Clock::now();
        bool ok = transcribe_parakeet_prewarm_ane ? transcribe_parakeet_prewarm_ane(session, long_bucket ? 1 : 0) : false;
        if (ok && double_wake) {
            // Second immediate call ramps ANE into full turbo clock (6.4 ms)
            transcribe_parakeet_prewarm_ane(session, long_bucket ? 1 : 0);
        }
        if (!ok) {
            const auto & pcm = long_bucket ? long_silence : short_silence;
            struct transcribe_run_params rp;
            transcribe_run_params_init(&rp);
            rp.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
            transcribe_run(session, pcm.data(), static_cast<int>(pcm.size()), &rp);
        }
        auto dt  = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
        last_run = Clock::now();
        has_run  = true;
        vlog("prewarm(%s,%s%s) %lldms", long_bucket ? "T144" : "T60", ok ? "ane" : "full",
             (ok && double_wake) ? "x2" : "", static_cast<long long>(dt));
    }

    std::string run_once(std::vector<float> pcm, const Config & c, int & infer_ms_out,
                         StageTimings * stg_out = nullptr) {
        if (pcm.size() < 8000) {
            pcm.resize(8000, 0.0f);
        }
        std::vector<const char *> vptrs;
        vptrs.reserve(c.vocabulary.size());
        for (const auto & s : c.vocabulary) {
            vptrs.push_back(s.c_str());
        }
        struct transcribe_run_params rp;
        transcribe_run_params_init(&rp);
        rp.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
        if (!vptrs.empty()) {
            rp.vocabulary   = vptrs.data();
            rp.n_vocabulary = static_cast<int32_t>(vptrs.size());
        }
        auto t0              = Clock::now();
        transcribe_status st = transcribe_run(session, pcm.data(), static_cast<int>(pcm.size()), &rp);
        infer_ms_out =
            static_cast<int>(std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count());
        last_run = Clock::now();
        has_run  = true;
        if (stg_out) {
            struct transcribe_timings tm;
            transcribe_timings_init(&tm);
            if (transcribe_get_timings(session, &tm) == TRANSCRIBE_OK) {
                stg_out->mel_ms    = tm.mel_ms;
                stg_out->encode_ms = tm.encode_ms;
                stg_out->decode_ms = tm.decode_ms;
            }
        }
        if (st != TRANSCRIBE_OK) {
            vlog("transcribe_run failed (%d)", static_cast<int>(st));
            return "";
        }
        const char * txt = transcribe_full_text(session);
        return trim_ws(txt ? txt : "");
    }

    void loop() {
        while (true) {
            DictationJob job;
            bool has_job     = false;
            bool do_prewarm  = false;
            bool do_live     = false;
            bool long_bkt    = false;
            bool force_warm  = false;
            bool double_wake = false;
            uint64_t live_sid   = 0;
            size_t   live_prev  = 0;
            size_t   live_delta = 0;

            bool live_enabled = false;
            {
                std::lock_guard<std::mutex> clk(cfg_mu);
                live_enabled = cfg.live_transcript;
            }

            {
                std::unique_lock<std::mutex> lk(mu);
                if (!queue.empty()) {
                    job     = std::move(queue.front());
                    queue.pop_front();
                    has_job = true;
                } else if (stop) {
                    return;
                } else if (recording_active) {
                    auto now     = Clock::now();
                    auto held_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                                       now - recording_started)
                                       .count();
                    auto since_last = has_run
                                          ? std::chrono::duration_cast<std::chrono::milliseconds>(
                                                now - last_run)
                                                .count()
                                          : 999999;
                    const long long max_active_ms = live_enabled ? 60000 : 12000;
                    if (held_ms > max_active_ms) {
                        recording_active = false;
                        continue;
                    }
                    // Immediate ANE wake on fn_down before enough speech arrives
                    if (held_ms < 320 && since_last >= 900) {
                        do_prewarm  = true;
                        long_bkt    = false;
                        force_warm  = true;
                        double_wake = (since_last >= 2000);
                    } else if (live_enabled && fetch_live_pcm) {
                        const bool is_metal    = (last_live_samples > 177600 || held_ms > 11000);
                        const bool is_long     = (!is_metal && (last_live_samples > 70400 || held_ms > 4300));
                        const long long period = is_metal ? 550 : (is_long ? 180 : 80);
                        const size_t min_delta = is_metal ? 6400 : (is_long ? 2880 : 1440);
                        auto since_live        = std::chrono::duration_cast<std::chrono::milliseconds>(
                                                     now - last_live_at)
                                                     .count();
                        if (held_ms >= 240 && since_live >= period) {
                            do_live    = true;
                            live_sid   = recording_sid;
                            live_prev  = last_live_samples;
                            live_delta = min_delta;
                        } else if (!is_metal && since_last >= 900) {
                            do_prewarm  = true;
                            long_bkt    = (held_ms >= 3800);
                            force_warm  = false;
                            double_wake = false;
                        } else {
                            long long until_live = (held_ms < 240) ? (240 - held_ms)
                                                                   : std::max<long long>(16, period - since_live);
                            long long wait_ms    = std::min<long long>(until_live, std::max<long long>(20, 920 - since_last));
                            cv.wait_for(lk, std::chrono::milliseconds(wait_ms), [&]() {
                                return stop || !queue.empty() || !recording_active;
                            });
                            continue;
                        }
                    } else if (since_last >= 900) {
                        do_prewarm  = true;
                        long_bkt    = (held_ms >= 3800);
                        force_warm  = (held_ms < 400);
                        double_wake = (held_ms < 400 && since_last >= 2000);
                    } else {
                        auto wait_ms = std::max<long long>(50, 920 - since_last);
                        cv.wait_for(lk, std::chrono::milliseconds(wait_ms), [&]() {
                            return stop || !queue.empty() || !recording_active;
                        });
                        continue;
                    }
                } else {
                    cv.wait(lk, [&]() { return stop || !queue.empty() || recording_active; });
                    continue;
                }
            }

            if (do_prewarm) {
                prewarm_sync(long_bkt, force_warm, double_wake);
                continue;
            }
            if (do_live) {
                std::vector<float> live_pcm;
                size_t snap_voice = 0;
                bool ok           = fetch_live_pcm(live_sid, live_prev, live_delta, live_pcm, snap_voice);
                {
                    std::lock_guard<std::mutex> lk(mu);
                    last_live_at = Clock::now();
                }
                if (!ok || live_pcm.size() > 16000 * 60) {
                    continue;
                }
                Config c;
                {
                    std::lock_guard<std::mutex> lk(cfg_mu);
                    c = cfg;
                }
                size_t snap_n     = live_pcm.size();
                bool is_settled   = (snap_voice > 0 && snap_n >= snap_voice + 1920);
                int live_ms       = 0;
                std::string raw   = run_once(std::move(live_pcm), c, live_ms, nullptr);
                std::string clean = postprocess_text(raw, c);
                bool emit         = false;
                {
                    std::lock_guard<std::mutex> lk(mu);
                    if (recording_sid == live_sid || (!queue.empty() && queue.front().session_id == live_sid)) {
                        last_live_sid     = live_sid;
                        last_live_samples = snap_n;
                        last_live_settled = is_settled;
                        last_live_at      = Clock::now();
                        last_live_raw     = raw;
                        if (!clean.empty() && clean != last_live_text) {
                            last_live_text = clean;
                            emit           = recording_active && queue.empty();
                        }
                    }
                }
                if (emit && on_live_text) {
                    on_live_text(live_sid, std::move(clean));
                }
                continue;
            }
            if (has_job) {
                Config c;
                {
                    std::lock_guard<std::mutex> lk(cfg_mu);
                    c = cfg;
                }
                int audio_ms = static_cast<int>((job.pcm.size() * 1000) / 16000);
                int infer_ms = 0;
                StageTimings stg{};
                std::string raw;
                std::string final;
                bool reused = false;
                {
                    std::lock_guard<std::mutex> lk(mu);
                    if (last_live_sid == job.session_id && last_live_settled && !last_live_text.empty() &&
                        job.last_voice_sample > 0 && job.last_voice_sample <= last_live_samples) {
                        raw    = last_live_raw;
                        final  = last_live_text;
                        reused = true;
                    }
                }
                if (!reused) {
                    raw   = run_once(std::move(job.pcm), c, infer_ms, &stg);
                    final = postprocess_text(raw, c);
                }
                if (on_result) {
                    on_result(job.session_id, std::move(raw), std::move(final), std::move(job.front_app),
                              audio_ms, job.stop_ms, infer_ms, stg, std::move(job.probe), job.released_at);
                }
            }
        }
    }
};

// ============================================================================
// Race-free 16 kHz Mono Float32 AudioQueue Recorder + Live RMS Level Meter
// ============================================================================

struct AudioRecorder {
    static constexpr int    kNumBuffers   = 6;
    static constexpr UInt32 kBufferFrames = 160;  // 10 ms per buffer (lower tail stop latency + 100 Hz HUD)
    static constexpr double kSampleRate   = 16000.0;
    static constexpr size_t kMaxSamples   = 16000 * 300;  // 5 min safety cap
    static constexpr int    kBands        = 9;

    std::mutex          dispose_mu;   // serializes async dispose vs next start (0 ms on stop!)
    AudioQueueRef       queue = nullptr;
    AudioQueueBufferRef bufs[kNumBuffers]{};
    std::mutex          pcm_mu;
    std::vector<float>  pcm;
    std::atomic<bool>   active{false};
    std::atomic<bool>   voice_dirty{false};
    std::atomic<size_t> last_voice_sample{0};
    std::atomic<float>  live_level{0.0f};
    std::atomic<float>  live_bands[kBands]{};
    uint64_t            active_sid = 0;

    static void callback(void * user_data,
                         AudioQueueRef q,
                         AudioQueueBufferRef buf,
                         const AudioTimeStamp *,
                         UInt32,
                         const AudioStreamPacketDescription *) {
        auto * self = static_cast<AudioRecorder *>(user_data);
        if (buf->mAudioDataByteSize > 0) {
            const auto * samples = static_cast<const float *>(buf->mAudioData);
            size_t count         = buf->mAudioDataByteSize / sizeof(float);

            // Real-time 9-band energy + transient analyzer (zero alloc, < 0.02 ms)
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
            // Symmetric-yet-organic 9-band spread: bass/body in center, crisp transients on edges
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
        auto t0 = Clock::now();
        {
            std::lock_guard<std::mutex> lk(pcm_mu);
            pcm.clear();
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
            vlog("[#%llu] AudioQueueNewInput failed (%d)", static_cast<unsigned long long>(sid),
                 static_cast<int>(st));
            return false;
        }

        if (!mic_uid.empty()) {
            CFStringRef uid_ref = CFStringCreateWithCString(nullptr, mic_uid.c_str(), kCFStringEncodingUTF8);
            if (uid_ref) {
                OSStatus pst = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid_ref,
                                                     sizeof(uid_ref));
                if (pst != noErr) {
                    vlog("[#%llu] mic_uid '%s' unavailable (%d), using default input",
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
                vlog("[#%llu] AudioQueueAllocateBuffer failed", static_cast<unsigned long long>(sid));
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
            vlog("[#%llu] AudioQueueStart failed (%d)", static_cast<unsigned long long>(sid),
                 static_cast<int>(st));
            return false;
        }
        auto dt = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
        vlog("[#%llu] audio_start %lldms", static_cast<unsigned long long>(sid), static_cast<long long>(dt));
        return true;
    }

    bool snapshot_pcm(uint64_t sid,
                      size_t last_snap,
                      size_t min_delta,
                      std::vector<float> & out_pcm,
                      size_t & out_voice_sample) {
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
        // Trigger either on fresh speech OR once on post-speech silence (>=120 ms) so HUD settles cleanly
        const bool settled_due = (last_snap < vs + 2400) && (pcm.size() >= vs + 1920);
        const bool active_due  = voice_dirty.load(std::memory_order_relaxed) &&
                                 (pcm.size() >= std::max<size_t>(3840, last_snap + min_delta));
        if (!active_due && !settled_due) {
            return false;
        }
        voice_dirty.store(false, std::memory_order_relaxed);
        out_voice_sample = vs;
        out_pcm          = pcm;
        return true;
    }

    std::vector<float> stop(uint64_t expected_sid, int * stop_ms_out = nullptr, size_t * last_voice_out = nullptr) {
        auto t0 = Clock::now();
        std::vector<float> out;
        if (last_voice_out) {
            *last_voice_out = 0;
        }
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
            if (last_voice_out) {
                *last_voice_out = last_voice_sample.load(std::memory_order_relaxed);
            }
        }
        int dt = static_cast<int>(
            std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count());
        if (stop_ms_out) {
            *stop_ms_out = dt;
        }
        if (old_q) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                std::lock_guard<std::mutex> dlk(this->dispose_mu);
                AudioQueueDispose(old_q, true);
            });
        }
        return out;
    }
};

// ============================================================================
// Safe UTF-8 Helper + Focused Input Detection + Instant Paste / Clipboard Fallback
// ============================================================================

NSString * to_ns(const std::string & s) {
    if (s.empty()) {
        return @"";
    }
    NSString * ns = [[NSString alloc] initWithBytes:s.data()
                                             length:s.size()
                                           encoding:NSUTF8StringEncoding];
    return ns ?: @"";
}

const char * input_target_name(InputTarget t) {
    switch (t) {
        case InputTarget::NativeEditable: return "editable";
        case InputTarget::MaybeEditable:  return "maybe+clip";
        case InputTarget::NotEditable:    return "clip_only";
    }
}

InputTarget detect_focused_target(std::string * app_name_out) {
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    if (!sys) {
        return InputTarget::MaybeEditable;
    }
    // Hard 15 ms timeout so a busy/hung Electron or browser tab can never stall paste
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
        return InputTarget::MaybeEditable;
    }

    AXUIElementRef elem = static_cast<AXUIElementRef>(focused_ref);
    AXUIElementSetMessagingTimeout(elem, 0.015f);
    InputTarget result = InputTarget::MaybeEditable;

    // Role-first 1-IPC fast path: avoids 2 extra Mach IPCs on native text fields & buttons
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
        result = InputTarget::NativeEditable;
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
        result = InputTarget::NotEditable;
    } else {
        Boolean val_settable = false;
        Boolean sel_settable = false;
        bool is_settable =
            (AXUIElementIsAttributeSettable(elem, kAXValueAttribute, &val_settable) == kAXErrorSuccess &&
             val_settable) ||
            (AXUIElementIsAttributeSettable(elem, kAXSelectedTextAttribute, &sel_settable) == kAXErrorSuccess &&
             sel_settable);
        result = is_settable ? InputTarget::NativeEditable : InputTarget::MaybeEditable;
    }

    if (role_ref) {
        CFRelease(role_ref);
    }
    CFRelease(focused_ref);
    return result;
}

void deliver_text_now(NSString * ns_text, InputTarget target) {
    if (!ns_text || ns_text.length == 0) {
        return;
    }
    NSPasteboard * pb   = [NSPasteboard generalPasteboard];
    NSString * prev_str = (target == InputTarget::NativeEditable)
                              ? [pb stringForType:NSPasteboardTypeString]
                              : nil;

    [pb clearContents];
    [pb setString:ns_text forType:NSPasteboardTypeString];
    if (target == InputTarget::NativeEditable) {
        [pb setData:[NSData data] forType:@"org.nspasteboard.TransientType"];
        [pb setData:[NSData data] forType:@"org.nspasteboard.AutoGeneratedType"];
    }
    NSInteger our_change = [pb changeCount];

    if (target == InputTarget::NotEditable) {
        return;  // Leave text on clipboard without causing a macOS Cmd+V beep
    }

    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    CGEventRef down      = CGEventCreateKeyboardEvent(src, 9, true);   // 'v'
    CGEventRef up        = CGEventCreateKeyboardEvent(src, 9, false);
    CGEventSetFlags(down, kCGEventFlagMaskCommand);
    CGEventSetFlags(up, kCGEventFlagMaskCommand);
    CGEventSetIntegerValueField(down, kCGEventSourceUserData, kSyntheticEventTag);
    CGEventSetIntegerValueField(up, kCGEventSourceUserData, kSyntheticEventTag);
    CGEventPost(kCGHIDEventTap, down);
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(down);
    CFRelease(up);
    if (src) {
        CFRelease(src);
    }

    if (prev_str) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            NSPasteboard * pb2 = [NSPasteboard generalPasteboard];
            if ([pb2 changeCount] == our_change) {
                [pb2 clearContents];
                [pb2 setString:prev_str forType:NSPasteboardTypeString];
            }
        });
    }
}

void play_blip(bool start_sound, bool enabled, float volume) {
    if (!enabled) {
        return;
    }
    NSString * name = start_sound ? @"Tink" : @"Pop";
    NSSound * s     = [NSSound soundNamed:name];
    if (s) {
        [s stop];
        s.volume = volume;
        [s play];
    }
}

// ============================================================================
// WAV Loader for --bench CLI mode
// ============================================================================

bool load_wav_16k(const std::string & path, std::vector<float> & out) {
    std::ifstream f(path, std::ios::binary);
    if (!f) {
        return false;
    }
    std::vector<uint8_t> d((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    if (d.size() < 44 || std::memcmp(d.data(), "RIFF", 4) != 0) {
        return false;
    }
    auto u16 = [&](size_t o) { return static_cast<uint16_t>(d[o] | (d[o + 1] << 8)); };
    auto u32 = [&](size_t o) {
        return static_cast<uint32_t>(d[o] | (d[o + 1] << 8) | (d[o + 2] << 16) | (d[o + 3] << 24));
    };
    uint16_t fmt = 0, ch = 0, bits = 0;
    uint32_t sr = 0;
    size_t off = 12;
    const uint8_t * pcm = nullptr;
    size_t pcm_sz = 0;
    while (off + 8 <= d.size()) {
        uint32_t sz = u32(off + 4);
        size_t pay  = off + 8;
        if (pay + sz > d.size()) {
            sz = static_cast<uint32_t>(d.size() - pay);
        }
        if (std::memcmp(d.data() + off, "fmt ", 4) == 0 && sz >= 16) {
            fmt  = u16(pay);
            ch   = u16(pay + 2);
            sr   = u32(pay + 4);
            bits = u16(pay + 14);
        } else if (std::memcmp(d.data() + off, "data", 4) == 0) {
            pcm    = d.data() + pay;
            pcm_sz = sz;
            break;
        }
        off = pay + sz + (sz & 1);
    }
    if (!pcm || ch == 0 || sr == 0) {
        return false;
    }
    size_t bps    = bits / 8;
    size_t frames = pcm_sz / (bps * ch);
    out.resize(frames);
    for (size_t i = 0; i < frames; ++i) {
        float acc = 0.0f;
        for (uint16_t c = 0; c < ch; ++c) {
            const uint8_t * p = pcm + (i * ch + c) * bps;
            if (fmt == 3 && bits == 32) {
                float v;
                std::memcpy(&v, p, 4);
                acc += v;
            } else if (fmt == 1 && bits == 16) {
                int16_t v = static_cast<int16_t>(p[0] | (p[1] << 8));
                acc += static_cast<float>(v) / 32768.0f;
            }
        }
        out[i] = acc / static_cast<float>(ch);
    }
    return true;
}

}  // namespace

// ============================================================================
// Pure Monochrome Black-and-White Spring-Physics 9-Band Animated HUD
// ============================================================================

enum class HudMode {
    Hidden,
    Recording,
    Processing,
    Copied,
    Closing,
};

@interface VoxHudView : NSView {
@public
    float      _barPos[9];
    float      _barVel[9];
    float      _scale;
    float      _scaleVel;
    float      _opacity;
    float      _rimFlash;
    float      _aura;
    float      _phase;
    float      _checkProg;
    float      _pillW;
    float      _pillWVel;
    float      _pillH;
    float      _pillHVel;
    float      _textAlpha;
    float      _textPulse;
    float      _scrollY;
    float      _scrollVel;
    CGFloat    _measuredTextH;
    CGFloat    _peakTextH;
    NSString * _liveText;
    NSFont *   _liveFont;
    NSFont *   _copiedFont;
    CTParagraphStyleRef _ctPara;
    HudMode    _mode;
    BOOL       _locked;
}
- (void)beginEnterLocked:(BOOL)locked;
- (void)beginCopied;
- (void)beginClose;
- (void)setLiveText:(NSString *)text;
- (BOOL)tickWithBands:(const float *)bands level:(float)level mode:(HudMode)mode locked:(BOOL)locked dt:(float)dt;
@end

@implementation VoxHudView

static constexpr CGFloat kPanelW       = 600.0;
static constexpr CGFloat kPanelH       = 280.0;
static constexpr CGFloat kPillBottomY  = 18.0;
static constexpr CGFloat kCompactPillW = 116.0;
static constexpr CGFloat kCompactPillH = 34.0;
static constexpr CGFloat kLivePillW    = 540.0;  // fixed width: zero horizontal shift or re-wrap jitter
static constexpr CGFloat kTextPadX     = 22.0;
static constexpr CGFloat kTextPadTop   = 16.0;
static constexpr CGFloat kTextPadBot   = 12.0;
static constexpr CGFloat kFooterWaveH  = 34.0;
static constexpr CGFloat kMaxTextVpH   = 152.0;  // ~6 generous lines before smooth vertical scroll

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        _scale          = 0.72f;
        _scaleVel       = 0.0f;
        _opacity        = 0.0f;
        _rimFlash       = 0.0f;
        _aura           = 0.0f;
        _phase          = 0.0f;
        _checkProg      = 0.0f;
        _pillW          = static_cast<float>(kCompactPillW);
        _pillWVel       = 0.0f;
        _pillH          = static_cast<float>(kCompactPillH);
        _pillHVel       = 0.0f;
        _textAlpha      = 0.0f;
        _textPulse      = 0.0f;
        _scrollY        = 0.0f;
        _scrollVel      = 0.0f;
        _measuredTextH  = 0.0;
        _peakTextH      = 0.0;
        _liveText       = @"";
        _liveFont       = [NSFont systemFontOfSize:15.0 weight:NSFontWeightMedium];
        _copiedFont     = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
        CTLineBreakMode lb  = kCTLineBreakByWordWrapping;
        CGFloat lineSpacing = 4.0;
        CTParagraphStyleSetting pSettings[2] = {
            {kCTParagraphStyleSpecifierLineBreakMode, sizeof(lb), &lb},
            {kCTParagraphStyleSpecifierLineSpacingAdjustment, sizeof(lineSpacing), &lineSpacing},
        };
        _ctPara = CTParagraphStyleCreate(pSettings, 2);
        _mode   = HudMode::Hidden;
        for (int i = 0; i < 9; ++i) {
            _barPos[i] = 0.14f;
            _barVel[i] = 0.0f;
        }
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

- (void)beginEnterLocked:(BOOL)locked {
    _locked        = locked;
    _liveText      = @"";
    _measuredTextH = 0.0;
    _peakTextH     = 0.0;
    _textAlpha     = 0.0f;
    _textPulse     = 0.0f;
    _scrollY       = 0.0f;
    _scrollVel     = 0.0f;
    _pillW         = static_cast<float>(kCompactPillW);
    _pillWVel      = 0.0f;
    _pillH         = static_cast<float>(kCompactPillH);
    _pillHVel      = 0.0f;
    if (_mode == HudMode::Hidden || _mode == HudMode::Closing || _mode == HudMode::Copied) {
        _scale    = 0.76f;
        _scaleVel = 4.0f;  // punchy spring pop
        _opacity  = 0.0f;
        _rimFlash = 1.0f;
        for (int i = 0; i < 9; ++i) {
            _barPos[i] = 0.12f;
            _barVel[i] = 1.8f + 0.5f * std::sin(static_cast<float>(i) * 0.9f);
        }
    } else {
        _rimFlash = 0.75f;
    }
    _mode      = HudMode::Recording;
    _checkProg = 0.0f;
}

- (void)beginCopied {
    _mode          = HudMode::Copied;
    _liveText      = @"";
    _measuredTextH = 0.0;
    _peakTextH     = 0.0;
    _textAlpha     = 0.0f;
    _scrollY       = 0.0f;
    _scrollVel     = 0.0f;
    _checkProg     = 0.0f;
    _rimFlash      = 1.0f;
    _scaleVel     += 2.2f;
}

- (void)beginClose {
    if (_mode != HudMode::Hidden) {
        _mode = HudMode::Closing;
    }
}

- (void)setLiveText:(NSString *)text {
    NSString * next = text ?: @"";
    if ([next isEqualToString:_liveText]) {
        return;
    }
    _liveText = [next copy];
    if (_liveText.length > 0) {
        NSDictionary * attrs = @{
            (__bridge id) kCTFontAttributeName : _liveFont,
            (__bridge id) kCTParagraphStyleAttributeName : (__bridge id) _ctPara,
        };
        NSAttributedString * attrStr = [[NSAttributedString alloc] initWithString:_liveText attributes:attrs];
        CTFramesetterRef fs          = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef) attrStr);
        CGFloat fixedTextW           = kLivePillW - kTextPadX * 2.0;
        CGSize fit                   = CTFramesetterSuggestFrameSizeWithConstraints(
            fs, CFRangeMake(0, 0), nullptr, CGSizeMake(fixedTextW, 4000.0), nullptr);
        CFRelease(fs);
        _measuredTextH = std::max<CGFloat>(22.0, std::ceil(fit.height) + 4.0);
        // Monotonic height within a session so minor word edits never bounce the card height down and back up
        _peakTextH = std::max(_peakTextH, _measuredTextH);
        _textPulse = 1.0f;
    } else {
        _measuredTextH = 0.0;
        _peakTextH     = 0.0;
    }
}

- (BOOL)tickWithBands:(const float *)bands level:(float)level mode:(HudMode)mode locked:(BOOL)locked dt:(float)dt {
    dt      = std::clamp(dt, 1.0f / 240.0f, 1.0f / 30.0f);
    _mode   = mode;
    _locked = locked;
    _phase += ((mode == HudMode::Processing) ? 21.6f : 9.0f) * dt;

    const bool hasLiveText = (_liveText.length > 0) && (mode != HudMode::Copied);

    // Critically-damped 120 Hz spring (zeta = 1.0, zero overshoot jitter)
    float targetW    = static_cast<float>(kCompactPillW);
    float targetH    = static_cast<float>(kCompactPillH);
    CGFloat visTextH = 0.0;
    if (hasLiveText) {
        targetW  = static_cast<float>(kLivePillW);
        visTextH = std::min<CGFloat>(_peakTextH, kMaxTextVpH);
        targetH  = static_cast<float>(kFooterWaveH + kTextPadBot + visTextH + kTextPadTop);
    }
    {
        // Critically damped: c = 2 * sqrt(k) -> zero wobble or overshoot
        float accW = (targetW - _pillW) * 324.0f - _pillWVel * 36.0f;
        _pillWVel += accW * dt;
        _pillW     = std::clamp(_pillW + _pillWVel * dt, static_cast<float>(kCompactPillW),
                                static_cast<float>(kLivePillW));

        float accH = (targetH - _pillH) * 324.0f - _pillHVel * 36.0f;
        _pillHVel += accH * dt;
        _pillH     = std::clamp(_pillH + _pillHVel * dt, static_cast<float>(kCompactPillH),
                                static_cast<float>(kFooterWaveH + kTextPadBot + kMaxTextVpH + kTextPadTop));
    }

    // Critically-damped 120 Hz vertical scroll past 6 visible lines
    float targetScrl = hasLiveText ? static_cast<float>(std::max<CGFloat>(0.0, _measuredTextH - kMaxTextVpH)) : 0.0f;
    {
        float accS = (targetScrl - _scrollY) * 256.0f - _scrollVel * 32.0f;
        _scrollVel += accS * dt;
        _scrollY    = std::max(0.0f, _scrollY + _scrollVel * dt);
    }

    // Clean enter/exit scale only (no voice-volume border pulse/shimmer while recording)
    float targetScale = (mode == HudMode::Closing) ? 0.90f : 1.0f;
    float stiffness   = (mode == HudMode::Closing) ? 280.0f : 360.0f;
    float damping     = (mode == HudMode::Closing) ? 30.0f : 38.0f;
    float acc         = (targetScale - _scale) * stiffness - _scaleVel * damping;
    _scaleVel        += acc * dt;
    _scale            = std::clamp(_scale + _scaleVel * dt, 0.55f, 1.05f);
    if (mode != HudMode::Closing && std::fabs(_scale - 1.0f) < 0.001f && std::fabs(_scaleVel) < 0.01f) {
        _scale    = 1.0f;
        _scaleVel = 0.0f;
    }

    // Frame-rate independent exponential smoothing (identical feel at 60 Hz & 120 Hz)
    auto exp_lerp = [dt](float cur, float target, float rate) {
        float a = 1.0f - std::exp(-rate * dt);
        return cur + (target - cur) * a;
    };
    float targetAlpha = (mode == HudMode::Closing) ? 0.0f : 1.0f;
    _opacity          = exp_lerp(_opacity, targetAlpha, (mode == HudMode::Closing) ? 20.0f : 25.0f);
    _rimFlash        *= std::exp(-7.6f * dt);
    _textPulse       *= std::exp(-9.0f * dt);
    _textAlpha        = exp_lerp(_textAlpha, hasLiveText ? 1.0f : 0.0f, 18.0f);
    float targetAura  = (mode == HudMode::Recording) ? level : ((mode == HudMode::Processing) ? 0.55f : 0.35f);
    _aura             = exp_lerp(_aura, targetAura, 15.0f);

    if (mode == HudMode::Copied) {
        _checkProg = std::min(1.0f, _checkProg + dt * 5.8f);
    }

    // Per-bar spring physics (independent velocity per band for punchy tactile motion)
    static constexpr float kEnvelope[9] = {0.36f, 0.58f, 0.80f, 0.94f, 1.00f, 0.94f, 0.80f, 0.58f, 0.36f};
    for (int i = 0; i < 9; ++i) {
        float target = 0.14f;
        if (mode == HudMode::Processing) {
            float d    = std::fabs(static_cast<float>(i) - 4.0f);
            float wave = 0.5f + 0.5f * std::sin(_phase * 1.35f - d * 0.95f);
            target     = 0.18f + 0.78f * wave * kEnvelope[i];
        } else if (mode == HudMode::Recording) {
            float breathe = 0.12f + 0.055f * (0.5f + 0.5f * std::sin(_phase + static_cast<float>(i) * 0.75f));
            float energy  = bands ? bands[i] : level;
            float flutter = 0.84f + 0.16f * std::sin(_phase * 2.2f + static_cast<float>(i) * 1.7f);
            target        = std::min(1.0f, breathe + energy * 0.92f * kEnvelope[i] * flutter);
        } else {
            target = 0.10f;
        }
        float k    = (target > _barPos[i]) ? 420.0f : 190.0f;
        float c    = (target > _barPos[i]) ? 20.0f : 16.0f;
        float bAcc = (target - _barPos[i]) * k - _barVel[i] * c;
        _barVel[i] += bAcc * dt;
        _barPos[i] = std::clamp(_barPos[i] + _barVel[i] * dt, 0.08f, 1.05f);
    }

    [self setNeedsDisplay:YES];
    return !(mode == HudMode::Closing && _opacity < 0.015f);
}

- (void)drawRect:(NSRect)dirtyRect {
    (void) dirtyRect;
    if (_opacity <= 0.005f) {
        return;
    }

    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    CGRect bounds    = NSRectToCGRect(self.bounds);
    CGFloat cx       = bounds.size.width * 0.5;
    CGFloat pillW    = static_cast<CGFloat>(_pillW);
    CGFloat pillH    = static_cast<CGFloat>(_pillH);
    CGFloat anchorY  = kPillBottomY + kCompactPillH * 0.5;

    CGFloat liftY = (1.0f - _opacity) * -6.0f;

    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, _opacity);
    CGContextTranslateCTM(ctx, cx, anchorY + liftY);
    CGContextScaleCTM(ctx, _scale, _scale);
    CGContextTranslateCTM(ctx, -cx, -anchorY);

    // Bottom-anchored pill snapped to Retina half-points so hairline border never aliases/shimmers
    CGFloat snapW      = std::round(pillW * 2.0) * 0.5;
    CGFloat snapH      = std::round(pillH * 2.0) * 0.5;
    CGFloat snapX      = std::round((cx - snapW * 0.5) * 2.0) * 0.5;
    CGRect pill        = CGRectMake(snapX, kPillBottomY, snapW, snapH);
    CGFloat radius     = std::min<CGFloat>(16.0, snapH * 0.5);
    CGPathRef pillPath = CGPathCreateWithRoundedRect(pill, radius, radius, nullptr);
    CGFloat compactCy  = kPillBottomY + kCompactPillH * 0.5;

    // Crisp pure-black drop shadow
    CGContextSaveGState(ctx);
    CGColorRef shadowCol = CGColorCreateGenericRGB(0.0, 0.0, 0.0, 0.58);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, -4.0), 12.0, shadowCol);
    CGColorRelease(shadowCol);
    CGContextAddPath(ctx, pillPath);
    CGContextSetRGBFillColor(ctx, 0.04, 0.04, 0.04, 0.96);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // Clip interior for monochrome sheen, waveform & live transcript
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

    // Subtle radial glow behind the waveform bars (kept tight so it never bleeds into the outer border)
    const bool showLive = (_textAlpha > 0.04f && _liveText.length > 0 && _mode != HudMode::Copied);
    const CGFloat morph = showLive ? std::clamp<CGFloat>((pillH - kCompactPillH) / 26.0, 0.0, 1.0) : 0.0;
    CGFloat waveCy      = showLive ? (kPillBottomY + kFooterWaveH * 0.5) : compactCy;
    CGFloat glowAlpha   = 0.03 + 0.06 * _aura;
    CGFloat glowColors[8] = {
        1.0, 1.0, 1.0, glowAlpha,
        1.0, 1.0, 1.0, 0.0,
    };
    CGGradientRef glow = CGGradientCreateWithColorComponents(cs, glowColors, sheenLocs, 2);
    CGContextDrawRadialGradient(ctx, glow, CGPointMake(cx, waveCy), 0.0,
                                CGPointMake(cx, waveCy), 18.0 + 8.0 * _aura, 0);
    CGGradientRelease(glow);

    if (_mode == HudMode::Copied) {
        // Animated crisp white checkmark + "copied" monochrome badge
        CGFloat p1 = std::min(1.0f, _checkProg * 2.2f);
        CGFloat p2 = std::clamp((_checkProg - 0.42f) * 2.0f, 0.0f, 1.0f);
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
            NSForegroundColorAttributeName : [NSColor colorWithWhite:1.0 alpha:0.92 * _checkProg],
        };
        [@"copied" drawAtPoint:NSMakePoint(cx - 11.0, compactCy - 7.0) withAttributes:attrs];
    } else if (showLive) {
        // Bottom-anchored 9-bar live monochrome waveform (stays rock-steady as text grows upward)
        constexpr int     kBars = 9;
        constexpr CGFloat kBarW = 2.3;
        constexpr CGFloat kGap  = 4.0;
        CGFloat totalW          = kBars * kBarW + (kBars - 1) * kGap;
        CGFloat startX          = cx - totalW * 0.5;
        CGFloat maxH            = kFooterWaveH - 12.0;

        for (int i = 0; i < kBars; ++i) {
            float v     = std::clamp(_barPos[i], 0.10f, 1.0f);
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

        if (_locked) {
            CGFloat pulse = 0.58 + 0.42 * std::sin(_phase * 1.4f);
            CGRect dot    = CGRectMake(pill.origin.x + 14.0, waveCy - 2.0, 4.0, 4.0);
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, pulse);
            CGContextFillEllipseInRect(ctx, dot);
        }

        // Subtle horizontal hairline separating transcript area from footer waveform
        CGFloat textVis = _textAlpha * morph;
        CGFloat divY    = kPillBottomY + kFooterWaveH;
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.09 * textVis);
        CGContextFillRect(ctx, CGRectMake(pill.origin.x + 14.0, divY, pillW - 28.0, 1.0));

        // Multi-line wrapped transcript viewport above the waveform
        // Always lay out at fixed kLivePillW measure so text never re-wraps while the card opens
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
            CGFloat frameH      = std::max<CGFloat>(vpH, _measuredTextH + 8.0);
            CGFloat frameTop    = vpY + vpH + static_cast<CGFloat>(_scrollY);
            CGRect frameRect    = CGRectMake(fixedTextX, frameTop - frameH, fixedTextW, frameH);
            CGPathRef textPath  = CGPathCreateWithRect(frameRect, nullptr);
            CTFrameRef ctFrame  = CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), textPath, nullptr);

            CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
            CTFrameDraw(ctFrame, ctx);

            CFRelease(ctFrame);
            CGPathRelease(textPath);
            CFRelease(fs);
            CGColorRelease(whiteCol);

            // Soft matte-black top fade when scrolled past 4 lines so older lines dissolve gracefully
            if (_scrollY > 2.0f) {
                CGFloat fadeH      = std::min<CGFloat>(22.0, vpH * 0.30);
                CGFloat fadeAlpha  = std::min<CGFloat>(0.96, static_cast<CGFloat>(_scrollY) / 14.0);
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
        // Compact centered 9-bar spring-physics monochrome waveform
        constexpr int     kBars = 9;
        constexpr CGFloat kBarW = 2.6;
        constexpr CGFloat kGap  = 4.6;
        CGFloat totalW          = kBars * kBarW + (kBars - 1) * kGap;
        CGFloat startX          = cx - totalW * 0.5;
        CGFloat maxH            = kCompactPillH - 11.0;

        for (int i = 0; i < kBars; ++i) {
            float v     = std::clamp(_barPos[i], 0.08f, 1.0f);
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

        if (_locked) {
            CGFloat pulse = 0.60 + 0.40 * std::sin(_phase * 1.4f);
            CGRect dot    = CGRectMake(pill.origin.x + 11.0, compactCy - 2.0, 4.0, 4.0);
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, pulse);
            CGContextFillEllipseInRect(ctx, dot);
        }
    }
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);

    // Static, flicker-free 1 pt monochrome hairline rim inset cleanly inside the pill edge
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

// ============================================================================
// Native AppKit Controller (Menu Bar + Monochrome HUD + Zero-Race CGEventTap)
// ============================================================================

@interface VoxController : NSObject <NSApplicationDelegate> {
@public
    VoxEngine          _engine;
    AudioRecorder      _recorder;
    Config             _cfg;
    dispatch_queue_t   _audioQueue;

    NSStatusItem *     _statusItem;
    NSPanel *          _hudPanel;
    VoxHudView *       _hudView;
    CADisplayLink *    _hudLink;
    CFTimeInterval     _hudLastTs;
    HudMode            _hudMode;
    BOOL               _hudLocked;
    uint64_t           _copiedToken;

    CFMachPortRef      _eventTap;
    CFRunLoopSourceRef _tapSource;
    NSTimer *          _permTimer;

    bool               _fnDown;
    bool               _recording;
    bool               _locked;
    uint64_t           _sessionId;
    Clock::time_point  _recStarted;
    Clock::time_point  _lastTapUp;
    bool               _hasLastTap;

    std::vector<std::string> _recent;
    int                      _lastTotalMs;
    int                      _lastInferMs;
    id<NSObject>             _latencyActivity;
}
- (void)rebuildMenu;
- (void)beginSessionLocked:(BOOL)locked;
- (void)endSessionCommit:(BOOL)commit reason:(const char *)reason;
- (void)pasteLast;
- (void)showHudProcessing:(BOOL)processing locked:(BOOL)locked;
- (void)showHudCopied;
- (void)hideHud;
@end

static CGEventRef event_tap_cb(CGEventTapProxy, CGEventType type, CGEventRef event, void * refcon) {
    VoxController * self = (__bridge VoxController *) refcon;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        vlog("tap_reenable (type=%u)", static_cast<unsigned>(type));
        if (self->_eventTap) {
            CGEventTapEnable(self->_eventTap, true);
        }
        if (!self->_recording) {
            self->_fnDown = false;
        }
        return event;
    }

    // Never react to our own synthetic Cmd+V paste events
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kSyntheticEventTag) {
        return event;
    }

    CGEventFlags flags = CGEventGetFlags(event);
    constexpr CGEventFlags kOtherMods =
        kCGEventFlagMaskCommand | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;

    if (type == kCGEventKeyDown) {
        int64_t keycode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        // Option + Shift + V -> paste last dictation
        if (keycode == 9 && (flags & kCGEventFlagMaskAlternate) && (flags & kCGEventFlagMaskShift) &&
            !(flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl))) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self pasteLast]; });
            return nullptr;
        }
        // Esc while recording -> cancel
        if (keycode == 53 && self->_recording) {
            [self endSessionCommit:NO reason:"esc"];
            return nullptr;
        }
        // Another key pressed right after Fn -> Fn chord (e.g. Fn+Delete / Fn+Arrow), abort cleanly
        if (self->_recording && !self->_locked) {
            auto held = std::chrono::duration_cast<std::chrono::milliseconds>(
                            Clock::now() - self->_recStarted)
                            .count();
            if (held < 300) {
                [self endSessionCommit:NO reason:"fn_chord_key"];
            }
        }
        return event;
    }

    if (type == kCGEventFlagsChanged) {
        int64_t keycode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        bool is_fn_key  = (keycode == 63 || keycode == 179);
        bool fn_now     = (flags & kCGEventFlagMaskSecondaryFn) != 0;
        bool other_mod  = (flags & kOtherMods) != 0;

        if (is_fn_key && fn_now && !self->_fnDown) {
            self->_fnDown = true;
            if (other_mod) {
                return event;
            }
            if (self->_recording && self->_locked) {
                [self endSessionCommit:YES reason:"unlock_tap"];
                return event;
            }
            auto now     = Clock::now();
            bool dbl_tap = self->_cfg.double_tap_lock && self->_hasLastTap &&
                           std::chrono::duration_cast<std::chrono::milliseconds>(now - self->_lastTapUp).count() < 350;
            self->_hasLastTap = false;
            [self beginSessionLocked:dbl_tap];
        } else if (!fn_now && (self->_fnDown || (self->_recording && !self->_locked))) {
            self->_fnDown = false;
            if (self->_recording && !self->_locked) {
                auto held = std::chrono::duration_cast<std::chrono::milliseconds>(
                                Clock::now() - self->_recStarted)
                                .count();
                if (held < 160 && self->_cfg.double_tap_lock) {
                    self->_lastTapUp  = Clock::now();
                    self->_hasLastTap = true;
                    [self endSessionCommit:NO reason:"short_tap"];
                } else {
                    [self endSessionCommit:YES reason:"fn_up"];
                }
            }
        } else if (fn_now && other_mod && self->_recording && !self->_locked) {
            auto held = std::chrono::duration_cast<std::chrono::milliseconds>(
                            Clock::now() - self->_recStarted)
                            .count();
            if (held < 300) {
                [self endSessionCommit:NO reason:"fn_chord_mod"];
            }
        }
    }
    return event;
}

@implementation VoxController

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void) note;
    setvbuf(stderr, nullptr, _IOLBF, 0);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    _audioQueue = dispatch_queue_create("com.local.vox.audio", attr);

    _cfg         = load_config();
    _recent      = load_recent_history(8);
    _lastTotalMs = 0;
    _lastInferMs = 0;
    _sessionId   = 0;

    if (_cfg.show_menu_bar) {
        [self setupStatusItem];
    }
    [self setupHudPanel];

    __weak VoxController * weakSelf = self;
    _engine.fetch_live_pcm = [weakSelf](uint64_t sid,
                                        size_t last_snap,
                                        size_t min_delta,
                                        std::vector<float> & out_pcm,
                                        size_t & out_voice_sample) -> bool {
        VoxController * s = weakSelf;
        if (!s) {
            return false;
        }
        return s->_recorder.snapshot_pcm(sid, last_snap, min_delta, out_pcm, out_voice_sample);
    };
    _engine.on_live_text = [weakSelf](uint64_t sid, std::string text) {
        NSString * nsLive = to_ns(text);
        dispatch_async(dispatch_get_main_queue(), ^{
            VoxController * s = weakSelf;
            if (s && s->_recording && s->_sessionId == sid && s->_cfg.live_transcript) {
                [s->_hudView setLiveText:nsLive];
            }
        });
    };
    _engine.on_result = [weakSelf](uint64_t sid,
                                   std::string raw,
                                   std::string text,
                                   std::string app,
                                   int audio_ms,
                                   int stop_ms,
                                   int infer_ms,
                                   StageTimings stg,
                                   std::shared_ptr<TargetProbe> probe,
                                   Clock::time_point released_at) {
        // Convert to ARC-retained NSStrings BEFORE crossing threads — zero C++ reference UAF!
        NSString * nsRaw  = to_ns(raw);
        NSString * nsText = to_ns(text);
        NSString * nsApp  = to_ns(app);
        dispatch_async(dispatch_get_main_queue(), ^{
            VoxController * s = weakSelf;
            if (!s) {
                return;
            }
            if (nsText.length == 0) {
                if (!s->_recording) {
                    [s hideHud];
                }
                vlog("[#%llu] empty transcript (audio=%.2fs infer=%dms mel=%.1f enc=%.1f dec=%.1f)",
                     static_cast<unsigned long long>(sid), audio_ms / 1000.0, infer_ms,
                     stg.mel_ms, stg.encode_ms, stg.decode_ms);
                return;
            }
            std::string app_str = nsApp.length ? [nsApp UTF8String] : "";
            int ax_ms           = 0;
            InputTarget target  = probe ? probe->wait(app_str, ax_ms) : detect_focused_target(&app_str);

            auto p0 = Clock::now();
            deliver_text_now(nsText, target);
            int paste_ms = static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - p0).count());
            int total_ms = static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - released_at).count());

            if (!s->_recording) {
                if (target == InputTarget::NotEditable) {
                    [s showHudCopied];
                } else {
                    if (s->_cfg.live_transcript) {
                        [s->_hudView setLiveText:nsText];
                    }
                    [s hideHud];
                }
            }

            std::string raw_str  = [nsRaw UTF8String];
            std::string text_str = [nsText UTF8String];
            vlog("[#%llu] done audio=%.2fs stop=%dms infer=%dms(mel=%.1f enc=%.1f dec=%.1f) ax=%dms paste=%dms total=%dms target=%s app=\"%s\"",
                 static_cast<unsigned long long>(sid), audio_ms / 1000.0,
                 stop_ms, infer_ms, stg.mel_ms, stg.encode_ms, stg.decode_ms,
                 ax_ms, paste_ms, total_ms, input_target_name(target), app_str.c_str());

            s->_lastInferMs = infer_ms;
            s->_lastTotalMs = total_ms;
            s->_recent.insert(s->_recent.begin(), text_str);
            if (s->_recent.size() > 8) {
                s->_recent.resize(8);
            }
            [s rebuildMenu];
            append_history_async(std::move(app_str), std::move(raw_str), std::move(text_str),
                                 audio_ms, infer_ms, total_ms);
        });
    };

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        if (!self->_engine.load(self->_cfg)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSApp terminate:nil];
            });
            return;
        }
        self->_engine.start_worker();
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setIconActive:NO ready:YES];
            [self rebuildMenu];
        });
    });

    [self ensurePermissionsAndTap];

    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:self
           selector:@selector(handleSystemWake:)
               name:NSWorkspaceDidWakeNotification
             object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:self
           selector:@selector(handleActiveSpaceChange:)
               name:NSWorkspaceActiveSpaceDidChangeNotification
             object:nil];
}

- (void)handleSystemWake:(NSNotification *)note {
    (void) note;
    vlog("system_wake: resetting fn state and re-enabling event tap");
    _fnDown = false;
    if (_recording) {
        [self endSessionCommit:NO reason:"system_wake"];
    }
    if (_eventTap) {
        CGEventTapEnable(_eventTap, true);
    }
}

- (void)handleActiveSpaceChange:(NSNotification *)note {
    (void) note;
    if (_hudMode != HudMode::Hidden && _hudPanel && !_hudPanel.onActiveSpace) {
        [self presentHudPanelOnActiveSpace];
        [self ensureHudTimerRunning];
    }
}

- (void)applicationWillTerminate:(NSNotification *)note {
    (void) note;
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    if (_permTimer) {
        [_permTimer invalidate];
        _permTimer = nil;
    }
    if (_hudLink) {
        [_hudLink invalidate];
        _hudLink = nil;
    }
    if (_eventTap) {
        CGEventTapEnable(_eventTap, false);
        if (_tapSource) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
            CFRelease(_tapSource);
            _tapSource = nullptr;
        }
        CFRelease(_eventTap);
        _eventTap = nullptr;
    }
    dispatch_sync(_audioQueue, ^{
        (void) self->_recorder.stop(0);
    });
    _engine.shutdown();
}

- (void)setupStatusItem {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    [self setIconActive:NO ready:NO];
    [self rebuildMenu];
}

- (void)setIconActive:(BOOL)active ready:(BOOL)ready {
    if (!_statusItem) {
        return;
    }
    NSStatusBarButton * btn = _statusItem.button;
    NSString * sym          = active ? @"waveform.circle.fill" : (ready ? @"waveform" : @"ellipsis.circle");
    NSImage * img           = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Vox"];
    if (img) {
        [img setTemplate:YES];  // Pure monochrome black & white menu-bar icon
        btn.image = img;
        btn.title = @"";
    } else {
        btn.title = active ? @"●" : @"V";
    }
}

- (NSPanel *)createHudPanelWithFrame:(NSRect)frame {
    NSPanel * panel = [[NSPanel alloc] initWithContentRect:frame
                                                 styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
    panel.opaque                       = NO;
    panel.backgroundColor              = [NSColor clearColor];
    panel.hasShadow                    = NO;  // custom monochrome shadow rendered inside VoxHudView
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
    NSRect frame          = NSMakeRect(0, 0, kPanelW, kPanelH);
    _hudView              = [[VoxHudView alloc] initWithFrame:frame];
    _hudPanel             = [self createHudPanelWithFrame:frame];
    _hudPanel.contentView = _hudView;
    _hudMode              = HudMode::Hidden;
    _hudLastTs            = 0.0;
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
    _hudView.frame        = NSMakeRect(0, 0, kPanelW, kPanelH);
    _hudPanel             = [self createHudPanelWithFrame:frame];
    _hudPanel.contentView = _hudView;
}

- (void)positionHudOnActiveScreen {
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
    if (scr) {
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

    float bands[AudioRecorder::kBands];
    for (int k = 0; k < AudioRecorder::kBands; ++k) {
        bands[k] = _recorder.live_bands[k].load(std::memory_order_relaxed);
    }
    float lvl  = _recorder.live_level.load(std::memory_order_relaxed);
    BOOL alive = [_hudView tickWithBands:bands level:lvl mode:_hudMode locked:_hudLocked dt:dt];
    if (!alive) {
        [_hudLink invalidate];
        _hudLink   = nil;
        _hudLastTs = 0.0;
        _hudMode   = HudMode::Hidden;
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

- (void)showHudProcessing:(BOOL)processing locked:(BOOL)locked {
    _hudLocked = locked;
    ++_copiedToken;

    if (!processing) {
        _hudMode = HudMode::Recording;
        [_hudView beginEnterLocked:locked];
    } else {
        _hudMode = HudMode::Processing;
    }

    [self presentHudPanelOnActiveSpace];
    [self ensureHudTimerRunning];
}

- (void)showHudCopied {
    _hudLocked   = NO;
    _hudMode     = HudMode::Copied;
    uint64_t tok = ++_copiedToken;
    [_hudView beginCopied];
    [self presentHudPanelOnActiveSpace];
    [self ensureHudTimerRunning];
    [self setIconActive:NO ready:(_engine.session != nullptr)];

    __weak VoxController * weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 520 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        VoxController * s = weakSelf;
        if (s && s->_copiedToken == tok && !s->_recording) {
            [s hideHud];
        }
    });
}

- (void)hideHud {
    if (_hudMode != HudMode::Hidden) {
        _hudMode = HudMode::Closing;
        [_hudView beginClose];
        [self ensureHudTimerRunning];
    }
    if (!_recording && _latencyActivity) {
        [[NSProcessInfo processInfo] endActivity:_latencyActivity];
        _latencyActivity = nil;
    }
    [self setIconActive:NO ready:(_engine.session != nullptr)];
}

- (void)ensurePermissionsAndTap {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL) {}];
    }
    NSDictionary * opts = @{(__bridge id) kAXTrustedCheckOptionPrompt : @YES};
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) opts)) {
        vlog("waiting for Accessibility permission...");
        _permTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                     repeats:YES
                                                       block:^(NSTimer * t) {
            if (AXIsProcessTrusted()) {
                [t invalidate];
                self->_permTimer = nil;
                [self installEventTap];
                [self rebuildMenu];
            }
        }];
        return;
    }
    [self installEventTap];
}

- (void)installEventTap {
    if (_eventTap) {
        return;
    }
    CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown);
    _eventTap = CGEventTapCreate(kCGSessionEventTap,
                                 kCGHeadInsertEventTap,
                                 kCGEventTapOptionDefault,
                                 mask,
                                 event_tap_cb,
                                 (__bridge void *) self);
    if (!_eventTap) {
        vlog("failed to create CGEventTap (check Accessibility)");
        return;
    }
    _tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _eventTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(_eventTap, true);
    vlog("listening (hold Fn / double-tap Fn / Esc cancel / Opt+Shift+V paste last)");
}

// Called synchronously from event_tap_cb (main thread) — must return in < 1 ms!
- (void)beginSessionLocked:(BOOL)locked {
    if (_recording || !_engine.session) {
        if (!_engine.session) {
            vlog("ignored fn_down (model still loading)");
        }
        return;
    }
    _recording  = true;
    _locked     = locked;
    _recStarted = Clock::now();
    uint64_t sid = ++_sessionId;

    // Tell XNU not to throttle or place Vox on E-cores during active dictation
    if (!_latencyActivity) {
        _latencyActivity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:(NSActivityUserInitiated | NSActivityLatencyCritical)
                              reason:@"Vox active dictation"];
    }
    // Wake ANE + P-cores immediately in parallel before mic opens
    _engine.notify_recording_started(sid);
    vlog("[#%llu] fn_down (locked=%d)", static_cast<unsigned long long>(sid), locked ? 1 : 0);

    std::string mic_uid = _cfg.mic_uid;
    dispatch_async(_audioQueue, ^{
        bool ok = self->_recorder.start(mic_uid, sid);
        if (!ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_sessionId == sid && self->_recording) {
                    self->_recording = false;
                    self->_locked    = false;
                    self->_engine.notify_recording_cancelled();
                    [self hideHud];
                }
            });
        }
    });

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_sessionId == sid && self->_recording) {
            [self setIconActive:YES ready:YES];
            [self showHudProcessing:NO locked:locked];
            play_blip(true, self->_cfg.sounds, self->_cfg.sound_volume);
        }
    });
}

// Called synchronously from event_tap_cb (main thread) — must return in < 1 ms!
- (void)endSessionCommit:(BOOL)commit reason:(const char *)reason {
    if (!_recording) {
        return;
    }
    _recording = false;
    _locked    = false;

    uint64_t sid     = _sessionId;
    auto released_at = Clock::now();
    auto held_ms     = std::chrono::duration_cast<std::chrono::milliseconds>(released_at - _recStarted).count();
    vlog("[#%llu] %s (%s, held=%lldms)", static_cast<unsigned long long>(sid),
         commit ? "commit" : "cancel", reason, static_cast<long long>(held_ms));

    NSRunningApplication * front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    NSString * ns_app            = front.localizedName ?: front.bundleIdentifier;
    std::string app_name         = ns_app ? [ns_app UTF8String] : "";

    if (!commit) {
        _engine.notify_recording_cancelled();
        dispatch_async(_audioQueue, ^{
            (void) self->_recorder.stop(sid);
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self->_recording) {
                [self hideHud];
            }
        });
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        play_blip(false, self->_cfg.sounds, self->_cfg.sound_volume);
        if (!self->_recording) {
            [self showHudProcessing:YES locked:NO];
        }
    });

    // Probe focused AX target in parallel while audio stops & ANE runs (0 ms critical-path AX cost)
    auto probe = std::make_shared<TargetProbe>();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        auto ax0        = Clock::now();
        std::string app = app_name;
        InputTarget t   = detect_focused_target(&app);
        int ax_ms       = static_cast<int>(
            std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - ax0).count());
        probe->finish(t, std::move(app), ax_ms);
    });

    dispatch_async(_audioQueue, ^{
        int stop_ms            = 0;
        size_t last_voice      = 0;
        std::vector<float> pcm = self->_recorder.stop(sid, &stop_ms, &last_voice);

        float peak = 0.0f;
        for (float s : pcm) {
            float a = std::fabs(s);
            if (a > peak) {
                peak = a;
            }
        }
        // Only drop true silence / empty buffers (< 50 ms or peak < -66 dBFS)
        if (pcm.size() < 800 || peak < 0.0005f) {
            vlog("[#%llu] drop (samples=%zu peak=%.5f stop=%dms)",
                 static_cast<unsigned long long>(sid), pcm.size(), peak, stop_ms);
            self->_engine.notify_recording_cancelled();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self->_recording) {
                    [self hideHud];
                }
            });
            return;
        }
        self->_engine.enqueue(DictationJob{sid, std::move(pcm), last_voice, released_at, app_name, stop_ms, probe});
    });
}

- (void)pasteLast {
    if (_recent.empty()) {
        return;
    }
    InputTarget target = detect_focused_target(nullptr);
    deliver_text_now(to_ns(_recent.front()), target);
}

- (void)copyHistoryItem:(NSMenuItem *)sender {
    NSInteger idx = sender.tag;
    if (idx >= 0 && static_cast<size_t>(idx) < _recent.size()) {
        NSPasteboard * pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:to_ns(_recent[idx]) forType:NSPasteboardTypeString];
    }
}

- (void)toggleMinPunct:(id)sender {
    (void) sender;
    _cfg.minimal_punctuation = !_cfg.minimal_punctuation;
    _engine.update_config(_cfg);
    save_config_toggles(_cfg);
    [self rebuildMenu];
}

- (void)toggleLowercase:(id)sender {
    (void) sender;
    _cfg.lowercase = !_cfg.lowercase;
    _engine.update_config(_cfg);
    save_config_toggles(_cfg);
    [self rebuildMenu];
}

- (void)toggleFillers:(id)sender {
    (void) sender;
    _cfg.clean_fillers = !_cfg.clean_fillers;
    _engine.update_config(_cfg);
    save_config_toggles(_cfg);
    [self rebuildMenu];
}

- (void)toggleSounds:(id)sender {
    (void) sender;
    _cfg.sounds = !_cfg.sounds;
    save_config_toggles(_cfg);
    [self rebuildMenu];
}

- (void)toggleLiveTranscript:(id)sender {
    (void) sender;
    _cfg.live_transcript = !_cfg.live_transcript;
    _engine.update_config(_cfg);
    save_config_toggles(_cfg);
    [self rebuildMenu];
}

- (void)reloadConfig:(id)sender {
    (void) sender;
    _cfg = load_config();
    _engine.update_config(_cfg);
    [self rebuildMenu];
}

- (void)openConfig:(id)sender {
    (void) sender;
    [[NSWorkspace sharedWorkspace]
        openURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:config_file_path().c_str()]]];
}

- (void)quitApp:(id)sender {
    (void) sender;
    [NSApp terminate:nil];
}

- (void)rebuildMenu {
    if (!_statusItem) {
        return;
    }
    NSMenu * menu = [[NSMenu alloc] init];
    NSString * status;
    if (!_engine.session) {
        status = @"Vox — Loading ANE model…";
    } else if (!_eventTap) {
        status = @"Vox — Waiting for Accessibility…";
    } else if (_lastTotalMs > 0) {
        status = [NSString stringWithFormat:@"Vox — Ready (last: %dms infer / %dms total)",
                                            _lastInferMs, _lastTotalMs];
    } else {
        status = @"Vox — Ready (hold Fn)";
    }
    NSMenuItem * hdr = [[NSMenuItem alloc] initWithTitle:status action:nil keyEquivalent:@""];
    hdr.enabled      = NO;
    [menu addItem:hdr];
    [menu addItem:[NSMenuItem separatorItem]];

    if (!_recent.empty()) {
        size_t n = std::min<size_t>(5, _recent.size());
        for (size_t i = 0; i < n; ++i) {
            NSString * title = to_ns(_recent[i]);
            if (title.length > 54) {
                NSRange r = [title rangeOfComposedCharacterSequenceAtIndex:54];
                title     = [[title substringToIndex:r.location] stringByAppendingString:@"…"];
            }
            NSMenuItem * it = [[NSMenuItem alloc] initWithTitle:title
                                                         action:@selector(copyHistoryItem:)
                                                  keyEquivalent:@""];
            it.target = self;
            it.tag    = static_cast<NSInteger>(i);
            [menu addItem:it];
        }
        [menu addItem:[NSMenuItem separatorItem]];
    }

    auto add_toggle = [&](NSString * title, SEL sel, bool on) {
        NSMenuItem * it = [[NSMenuItem alloc] initWithTitle:title action:sel keyEquivalent:@""];
        it.target       = self;
        it.state        = on ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:it];
    };
    add_toggle(@"Minimal punctuation", @selector(toggleMinPunct:), _cfg.minimal_punctuation);
    add_toggle(@"Lowercase", @selector(toggleLowercase:), _cfg.lowercase);
    add_toggle(@"Clean fillers (uh/um)", @selector(toggleFillers:), _cfg.clean_fillers);
    add_toggle(@"Live transcript", @selector(toggleLiveTranscript:), _cfg.live_transcript);
    add_toggle(@"Sounds", @selector(toggleSounds:), _cfg.sounds);
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem * ed = [[NSMenuItem alloc] initWithTitle:@"Open config.json"
                                                 action:@selector(openConfig:)
                                          keyEquivalent:@""];
    ed.target       = self;
    [menu addItem:ed];

    NSMenuItem * rl = [[NSMenuItem alloc] initWithTitle:@"Reload config"
                                                 action:@selector(reloadConfig:)
                                          keyEquivalent:@""];
    rl.target       = self;
    [menu addItem:rl];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem * q = [[NSMenuItem alloc] initWithTitle:@"Quit Vox"
                                                action:@selector(quitApp:)
                                         keyEquivalent:@"q"];
    q.target       = self;
    [menu addItem:q];

    _statusItem.menu = menu;
}

@end

int main(int argc, const char ** argv) {
    if (argc >= 2 && std::strcmp(argv[1], "--history") == 0) {
        size_t n = (argc >= 3) ? static_cast<size_t>(std::max(1, std::atoi(argv[2]))) : 10;
        auto items = load_recent_history(n);
        for (size_t i = 0; i < items.size(); ++i) {
            std::printf("%zu. %s\n", i + 1, items[i].c_str());
        }
        return 0;
    }

    if (argc >= 3 && (std::strcmp(argv[1], "--bench") == 0 || std::strcmp(argv[1], "--bench-cold") == 0)) {
        const bool cold_mode = (std::strcmp(argv[1], "--bench-cold") == 0);
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        Config cfg = load_config();
        std::vector<float> pcm;
        if (!load_wav_16k(argv[2], pcm)) {
            std::fprintf(stderr, "vox: failed to load wav %s\n", argv[2]);
            return 1;
        }
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        VoxEngine engine;
        if (!engine.load(cfg)) {
            return 1;
        }
        for (int i = 1; i <= 3; ++i) {
            id<NSObject> act = nil;
            if (cold_mode) {
                std::this_thread::sleep_for(std::chrono::milliseconds(3000));
                act = [[NSProcessInfo processInfo]
                    beginActivityWithOptions:(NSActivityUserInitiated | NSActivityLatencyCritical)
                                      reason:@"Vox bench cold"];
                engine.prewarm_sync(pcm.size() > 70400, true, true);
            }
            int ms = 0;
            StageTimings stg{};
            auto t0         = Clock::now();
            std::string raw = engine.run_once(pcm, cfg, ms, &stg);
            double wall_ms  = std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
            if (act) {
                [[NSProcessInfo processInfo] endActivity:act];
            }
            std::string out = postprocess_text(raw, cfg);
            std::printf("run %d: wall=%.2f ms (mel=%.2f enc=%.2f dec=%.2f) | raw=\"%s\" | final=\"%s\"\n",
                        i, wall_ms, stg.mel_ms, stg.encode_ms, stg.decode_ms, raw.c_str(), out.c_str());
        }
        engine.shutdown();
        return 0;
    }

    @autoreleasepool {
        NSApplication * app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        VoxController * ctrl = [[VoxController alloc] init];
        app.delegate         = ctrl;
        [app run];
    }
    return 0;
}
