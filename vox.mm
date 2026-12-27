#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

#include "transcribe.h"

#include <fcntl.h>
#include <pthread/qos.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

using Clock = std::chrono::steady_clock;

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
    // UTF-8 “ (E2 80 9C), ” (E2 80 9D), ‘ (E2 80 98), ’ (E2 80 99)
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
    // Turn "!?" or "?!" into "?"
    while (tok.size() >= 2 && ((tok[tok.size() - 2] == '!' && tok.back() == '?') ||
                               (tok[tok.size() - 2] == '?' && tok.back() == '!'))) {
        tok.resize(tok.size() - 2);
        tok.push_back('?');
    }
    // Strip punctuation directly before closing ')' or ']'
    if (tok.size() >= 2 && (tok.back() == ')' || tok.back() == ']')) {
        char close = tok.back();
        tok.pop_back();
        while (!tok.empty() && (tok.back() == '.' || tok.back() == ',' || tok.back() == ';' ||
                                tok.back() == ':' || tok.back() == '!')) {
            tok.pop_back();
        }
        tok.push_back(close);
    }
    // Drop pure-punctuation / standalone-dash tokens (except "?")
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

    // Replace UTF-8 em-dash (E2 80 94) and en-dash (E2 80 93) with spaces when minimal_punctuation is on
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

struct DictationJob {
    std::vector<float> pcm;
    Clock::time_point  released_at;
    std::string        front_app;
};

struct VoxEngine {
    struct transcribe_model *   model   = nullptr;
    struct transcribe_session * session = nullptr;

    std::mutex              mu;
    std::condition_variable cv;
    bool                    stop             = false;
    bool                    recording_active = false;
    Clock::time_point       recording_started{};
    std::deque<DictationJob> queue;

    Clock::time_point last_run{};
    bool              has_run = false;

    std::vector<float> short_silence = std::vector<float>(24000, 0.0f);  // 1.5 s -> T60
    std::vector<float> long_silence  = std::vector<float>(80000, 0.0f);  // 5.0 s -> T144

    std::mutex cfg_mu;
    Config     cfg;

    std::function<void(const std::string & raw,
                       const std::string & text,
                       const std::string & app,
                       int audio_ms,
                       int infer_ms,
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
            std::fprintf(stderr, "vox: failed to load model %s (status=%d)\n",
                         c.model_path.c_str(), static_cast<int>(st));
            return false;
        }

        struct transcribe_session_params sp;
        transcribe_session_params_init(&sp);
        sp.n_threads = 1;
        st           = transcribe_session_init(model, &sp, &session);
        if (st != TRANSCRIBE_OK || !session) {
            std::fprintf(stderr, "vox: failed to init session (status=%d)\n", static_cast<int>(st));
            return false;
        }

        prewarm_sync(false, true);
        prewarm_sync(true, true);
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

    void notify_recording_started() {
        {
            std::lock_guard<std::mutex> lk(mu);
            recording_active  = true;
            recording_started = Clock::now();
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

    void prewarm_sync(bool long_bucket, bool force) {
        auto now = Clock::now();
        if (!force && has_run &&
            std::chrono::duration_cast<std::chrono::milliseconds>(now - last_run).count() < 1800) {
            return;
        }
        const auto & pcm = long_bucket ? long_silence : short_silence;
        struct transcribe_run_params rp;
        transcribe_run_params_init(&rp);
        rp.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
        auto t0 = Clock::now();
        transcribe_run(session, pcm.data(), static_cast<int>(pcm.size()), &rp);
        auto dt = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
        last_run = Clock::now();
        has_run  = true;
        std::fprintf(stderr, "vox: prewarm(%s) %lld ms\n", long_bucket ? "T144" : "T60",
                     static_cast<long long>(dt));
    }

    std::string run_once(std::vector<float> pcm, const Config & c, int & infer_ms_out) {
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
        if (st != TRANSCRIBE_OK) {
            std::fprintf(stderr, "vox: transcribe_run failed (%d)\n", static_cast<int>(st));
            return "";
        }
        const char * txt = transcribe_full_text(session);
        return trim_ws(txt ? txt : "");
    }

    void loop() {
        while (true) {
            DictationJob job;
            bool has_job    = false;
            bool do_prewarm = false;
            bool long_bkt   = false;
            bool force_warm = false;

            {
                std::unique_lock<std::mutex> lk(mu);
                if (!queue.empty()) {
                    job     = std::move(queue.front());
                    queue.pop_front();
                    has_job = true;
                } else if (stop) {
                    return;
                } else if (recording_active) {
                    auto held_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                                       Clock::now() - recording_started)
                                       .count();
                    auto since_last = has_run
                                          ? std::chrono::duration_cast<std::chrono::milliseconds>(
                                                Clock::now() - last_run)
                                                .count()
                                          : 999999;
                    if (held_ms > 20000) {
                        recording_active = false;
                        continue;
                    }
                    if (since_last >= 1800) {
                        do_prewarm = true;
                        long_bkt   = (held_ms >= 3800);
                        force_warm = (held_ms < 400);
                    } else {
                        auto wait_ms = std::max<long long>(50, 1850 - since_last);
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
                prewarm_sync(long_bkt, force_warm);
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
                std::string raw   = run_once(std::move(job.pcm), c, infer_ms);
                std::string final = postprocess_text(raw, c);
                if (on_result) {
                    on_result(raw, final, job.front_app, audio_ms, infer_ms, job.released_at);
                }
            }
        }
    }
};

// ============================================================================
// Low-latency 16 kHz Mono Float32 AudioQueue Recorder
// ============================================================================

struct AudioRecorder {
    static constexpr int    kNumBuffers    = 3;
    static constexpr UInt32 kBufferFrames  = 320;  // 20 ms per buffer for instant stop flush
    static constexpr double kSampleRate    = 16000.0;

    AudioQueueRef       queue = nullptr;
    AudioQueueBufferRef bufs[kNumBuffers]{};
    std::mutex          pcm_mu;
    std::vector<float>  pcm;
    std::atomic<bool>   active{false};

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
            std::lock_guard<std::mutex> lk(self->pcm_mu);
            self->pcm.insert(self->pcm.end(), samples, samples + count);
        }
        if (self->active.load(std::memory_order_acquire)) {
            AudioQueueEnqueueBuffer(q, buf, 0, nullptr);
        }
    }

    bool start(const std::string & mic_uid) {
        if (active.load()) {
            return true;
        }
        {
            std::lock_guard<std::mutex> lk(pcm_mu);
            pcm.clear();
            pcm.reserve(240000);  // 15 s pre-reserved, zero realloc during recording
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
            std::fprintf(stderr, "vox: AudioQueueNewInput failed (%d)\n", static_cast<int>(st));
            return false;
        }

        if (!mic_uid.empty()) {
            CFStringRef uid_ref = CFStringCreateWithCString(nullptr, mic_uid.c_str(), kCFStringEncodingUTF8);
            if (uid_ref) {
                (void) AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid_ref,
                                             sizeof(uid_ref));
                CFRelease(uid_ref);
            }
        }

        UInt32 byte_sz = kBufferFrames * fmt.mBytesPerFrame;
        for (int i = 0; i < kNumBuffers; ++i) {
            if (AudioQueueAllocateBuffer(queue, byte_sz, &bufs[i]) != noErr) {
                AudioQueueDispose(queue, true);
                queue = nullptr;
                return false;
            }
            AudioQueueEnqueueBuffer(queue, bufs[i], 0, nullptr);
        }

        active.store(true, std::memory_order_release);
        st = AudioQueueStart(queue, nullptr);
        if (st != noErr) {
            active.store(false, std::memory_order_release);
            AudioQueueDispose(queue, true);
            queue = nullptr;
            std::fprintf(stderr, "vox: AudioQueueStart failed (%d)\n", static_cast<int>(st));
            return false;
        }
        return true;
    }

    std::vector<float> stop() {
        std::vector<float> out;
        if (!active.exchange(false, std::memory_order_acq_rel)) {
            return out;
        }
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
                AudioQueueDispose(old_q, true);
            });
        }
        return out;
    }
};

// ============================================================================
// Instant Paste + Clipboard Restore (off Universal Clipboard)
// ============================================================================

void paste_text_now(const std::string & text) {
    if (text.empty()) {
        return;
    }
    NSPasteboard * pb         = [NSPasteboard generalPasteboard];
    NSString * prev_str       = [pb stringForType:NSPasteboardTypeString];
    NSString * ns_text        = [NSString stringWithUTF8String:text.c_str()];

    [pb clearContents];
    [pb setString:ns_text forType:NSPasteboardTypeString];
    [pb setData:[NSData data] forType:@"org.nspasteboard.TransientType"];
    [pb setData:[NSData data] forType:@"org.nspasteboard.AutoGeneratedType"];
    NSInteger our_change = [pb changeCount];

    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef down      = CGEventCreateKeyboardEvent(src, 9, true);   // 'v'
    CGEventRef up        = CGEventCreateKeyboardEvent(src, 9, false);
    CGEventSetFlags(down, kCGEventFlagMaskCommand);
    CGEventSetFlags(up, kCGEventFlagMaskCommand);
    CGEventPost(kCGHIDEventTap, down);
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(down);
    CFRelease(up);
    if (src) {
        CFRelease(src);
    }

    if (prev_str) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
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
// Minimal Native AppKit Controller (Menu Bar + Tiny Floating Pill + CGEventTap)
// ============================================================================

@interface VoxController : NSObject <NSApplicationDelegate> {
@public
    VoxEngine        _engine;
    AudioRecorder    _recorder;
    Config           _cfg;
    NSStatusItem *   _statusItem;
    NSPanel *        _hudPanel;
    NSView *         _hudDot;
    CFMachPortRef    _eventTap;
    CFRunLoopSourceRef _tapSource;
    NSTimer *        _permTimer;

    bool              _fnDown;
    bool              _recording;
    bool              _locked;
    Clock::time_point _recStarted;
    Clock::time_point _lastTapUp;
    bool              _hasLastTap;

    std::vector<std::string> _recent;
    int                      _lastTotalMs;
    int                      _lastInferMs;
}
- (void)rebuildMenu;
- (void)startRecordingLocked:(BOOL)locked;
- (void)finishRecording;
- (void)cancelRecording;
- (void)pasteLast;
@end

static CGEventRef event_tap_cb(CGEventTapProxy, CGEventType type, CGEventRef event, void * refcon) {
    VoxController * self = (__bridge VoxController *) refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (self->_eventTap) {
            CGEventTapEnable(self->_eventTap, true);
        }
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
            dispatch_async(dispatch_get_main_queue(), ^{ [self cancelRecording]; });
            return nullptr;
        }
        // Another key pressed right after Fn -> Fn chord (e.g. Fn+Delete / Fn+Arrow), abort silently
        if (self->_recording && !self->_locked) {
            auto held = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - self->_recStarted).count();
            if (held < 300) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self cancelRecording]; });
            }
        }
        return event;
    }

    if (type == kCGEventFlagsChanged) {
        bool fn_now    = (flags & kCGEventFlagMaskSecondaryFn) != 0;
        bool other_mod = (flags & kOtherMods) != 0;

        if (fn_now && !self->_fnDown) {
            self->_fnDown = true;
            if (other_mod) {
                return event;
            }
            if (self->_recording && self->_locked) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self finishRecording]; });
                return event;
            }
            auto now      = Clock::now();
            bool dbl_tap  = self->_cfg.double_tap_lock && self->_hasLastTap &&
                           std::chrono::duration_cast<std::chrono::milliseconds>(now - self->_lastTapUp).count() < 350;
            self->_hasLastTap = false;
            dispatch_async(dispatch_get_main_queue(), ^{ [self startRecordingLocked:dbl_tap]; });
        } else if (!fn_now && self->_fnDown) {
            self->_fnDown = false;
            if (self->_recording && !self->_locked) {
                auto held = std::chrono::duration_cast<std::chrono::milliseconds>(
                                Clock::now() - self->_recStarted)
                                .count();
                if (held < 180 && self->_cfg.double_tap_lock) {
                    self->_lastTapUp  = Clock::now();
                    self->_hasLastTap = true;
                    dispatch_async(dispatch_get_main_queue(), ^{ [self cancelRecording]; });
                } else {
                    dispatch_async(dispatch_get_main_queue(), ^{ [self finishRecording]; });
                }
            }
        } else if (fn_now && other_mod && self->_recording && !self->_locked) {
            auto held = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - self->_recStarted).count();
            if (held < 300) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self cancelRecording]; });
            }
        }
    }
    return event;
}

@implementation VoxController

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void) note;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    _cfg         = load_config();
    _recent      = load_recent_history(8);
    _lastTotalMs = 0;
    _lastInferMs = 0;

    [self setupStatusItem];
    [self setupHudPanel];

    __weak VoxController * weakSelf = self;
    _engine.on_result = [weakSelf](const std::string & raw,
                                   const std::string & text,
                                   const std::string & app,
                                   int audio_ms,
                                   int infer_ms,
                                   Clock::time_point released_at) {
        dispatch_async(dispatch_get_main_queue(), ^{
            VoxController * s = weakSelf;
            if (!s) {
                return;
            }
            [s hideHud];
            if (text.empty()) {
                return;
            }
            auto p0 = Clock::now();
            paste_text_now(text);
            int paste_ms = static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - p0).count());
            int total_ms = static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - released_at).count());

            std::fprintf(stderr, "vox: audio=%.2fs infer=%dms paste=%dms total=%dms\n",
                         audio_ms / 1000.0, infer_ms, paste_ms, total_ms);

            s->_lastInferMs = infer_ms;
            s->_lastTotalMs = total_ms;
            s->_recent.insert(s->_recent.begin(), text);
            if (s->_recent.size() > 8) {
                s->_recent.resize(8);
            }
            [s rebuildMenu];
            append_history_async(app, raw, text, audio_ms, infer_ms, total_ms);
        });
    };

    // Load model off main thread so menu bar appears instantly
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
}

- (void)applicationWillTerminate:(NSNotification *)note {
    (void) note;
    if (_permTimer) {
        [_permTimer invalidate];
        _permTimer = nil;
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
    _recorder.stop();
    _engine.shutdown();
}

- (void)setupStatusItem {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    [self setIconActive:NO ready:NO];
    [self rebuildMenu];
}

- (void)setIconActive:(BOOL)active ready:(BOOL)ready {
    NSStatusBarButton * btn = _statusItem.button;
    NSString * sym          = active ? @"waveform.circle.fill" : (ready ? @"waveform" : @"ellipsis.circle");
    NSImage * img           = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Vox"];
    if (img) {
        [img setTemplate:!active];
        btn.image = img;
        btn.title = @"";
    } else {
        btn.title = active ? @"●" : @"V";
    }
}

- (void)setupHudPanel {
    NSRect frame = NSMakeRect(0, 0, 56, 18);
    _hudPanel    = [[NSPanel alloc] initWithContentRect:frame
                                           styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
    _hudPanel.level                  = kCGStatusWindowLevel + 1;
    _hudPanel.opaque                 = NO;
    _hudPanel.backgroundColor        = [NSColor clearColor];
    _hudPanel.hasShadow              = YES;
    _hudPanel.ignoresMouseEvents     = YES;
    _hudPanel.collectionBehavior     = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                       NSWindowCollectionBehaviorFullScreenAuxiliary |
                                       NSWindowCollectionBehaviorStationary;

    NSVisualEffectView * bg = [[NSVisualEffectView alloc] initWithFrame:frame];
    bg.material             = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode         = NSVisualEffectBlendingModeBehindWindow;
    bg.state                = NSVisualEffectStateActive;
    bg.wantsLayer           = YES;
    bg.layer.cornerRadius   = 9.0;
    bg.layer.masksToBounds  = YES;

    _hudDot                      = [[NSView alloc] initWithFrame:NSMakeRect(24, 5, 8, 8)];
    _hudDot.wantsLayer           = YES;
    _hudDot.layer.cornerRadius   = 4.0;
    _hudDot.layer.backgroundColor = [NSColor systemRedColor].CGColor;
    [bg addSubview:_hudDot];

    _hudPanel.contentView = bg;
}

- (void)showHudProcessing:(BOOL)processing {
    NSScreen * scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    if (scr) {
        NSRect vf = scr.visibleFrame;
        CGFloat x = vf.origin.x + (vf.size.width - 56.0) * 0.5;
        CGFloat y = vf.origin.y + 24.0;
        [_hudPanel setFrameOrigin:NSMakePoint(x, y)];
    }
    _hudDot.layer.backgroundColor =
        (processing ? [NSColor systemOrangeColor] : [NSColor systemRedColor]).CGColor;
    [_hudPanel orderFrontRegardless];
}

- (void)hideHud {
    [_hudPanel orderOut:nil];
    [self setIconActive:NO ready:(_engine.session != nullptr)];
}

- (void)ensurePermissionsAndTap {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL) {}];
    }
    NSDictionary * opts = @{(__bridge id) kAXTrustedCheckOptionPrompt : @YES};
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) opts)) {
        std::fprintf(stderr, "vox: waiting for Accessibility permission...\n");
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
        std::fprintf(stderr, "vox: failed to create CGEventTap (check Accessibility)\n");
        return;
    }
    _tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _eventTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(_eventTap, true);
    std::fprintf(stderr, "vox: listening (hold Fn / double-tap Fn / Esc cancel / Opt+Shift+V paste last)\n");
}

- (void)startRecordingLocked:(BOOL)locked {
    if (_recording || !_engine.session) {
        return;
    }
    _recording  = true;
    _locked     = locked;
    _recStarted = Clock::now();
    // Wake ANE in parallel BEFORE mic opens!
    _engine.notify_recording_started();
    [self setIconActive:YES ready:YES];
    [self showHudProcessing:NO];
    play_blip(true, _cfg.sounds, _cfg.sound_volume);
    if (!_recorder.start(_cfg.mic_uid)) {
        _recording = false;
        _locked    = false;
        _engine.notify_recording_cancelled();
        [self hideHud];
    }
}

- (void)cancelRecording {
    if (!_recording) {
        return;
    }
    _recording = false;
    _locked    = false;
    _engine.notify_recording_cancelled();
    (void) _recorder.stop();
    [self hideHud];
}

- (void)finishRecording {
    if (!_recording) {
        return;
    }
    _recording = false;
    _locked    = false;
    auto released_at = Clock::now();
    play_blip(false, _cfg.sounds, _cfg.sound_volume);
    std::vector<float> pcm = _recorder.stop();

    // Silence / accidental tap check (< 120 ms or peak < -55 dBFS)
    float peak = 0.0f;
    for (float s : pcm) {
        float a = std::fabs(s);
        if (a > peak) {
            peak = a;
        }
    }
    if (pcm.size() < 1920 || peak < 0.0018f) {
        _engine.notify_recording_cancelled();
        [self hideHud];
        return;
    }

    [self showHudProcessing:YES];
    NSRunningApplication * front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    std::string app_name         = front.localizedName ? [front.localizedName UTF8String] : "";
    _engine.enqueue(DictationJob{std::move(pcm), released_at, std::move(app_name)});
}

- (void)pasteLast {
    if (_recent.empty()) {
        return;
    }
    paste_text_now(_recent.front());
}

- (void)copyHistoryItem:(NSMenuItem *)sender {
    NSInteger idx = sender.tag;
    if (idx >= 0 && static_cast<size_t>(idx) < _recent.size()) {
        NSPasteboard * pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:[NSString stringWithUTF8String:_recent[idx].c_str()] forType:NSPasteboardTypeString];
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
            std::string label = _recent[i];
            if (label.size() > 54) {
                label = label.substr(0, 54) + "…";
            }
            NSMenuItem * it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithUTF8String:label.c_str()]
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

    if (argc >= 3 && std::strcmp(argv[1], "--bench") == 0) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        Config cfg = load_config();
        std::vector<float> pcm;
        if (!load_wav_16k(argv[2], pcm)) {
            std::fprintf(stderr, "vox: failed to load wav %s\n", argv[2]);
            return 1;
        }
        VoxEngine engine;
        if (!engine.load(cfg)) {
            return 1;
        }
        for (int i = 1; i <= 3; ++i) {
            int ms = 0;
            std::string raw = engine.run_once(pcm, cfg, ms);
            std::string out = postprocess_text(raw, cfg);
            std::printf("run %d: infer=%d ms | raw=\"%s\" | final=\"%s\"\n", i, ms, raw.c_str(), out.c_str());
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
