// vox_shim.h — C ABI between the Blood app (package `vox`) and the native shim.
// Ported from vox.mm (read-only upstream reference) — see header in vox_shim.mm
// for the full line map. This header is the single source of truth for the
// Blood <-> C boundary: every symbol, struct layout and enum value exists in
// exactly one place here and is mirrored in main.blood by hand (Blood has no
// header importer; the sizes are asserted in main_tests.blood).
//
// Ownership: strings are borrowed NUL-terminated `char*` for the duration of
// the call. Audio PCM is copied out into a caller-owned buffer. Tap/HUD
// structs are stack values passed by pointer. The `state` handle in
// vox_app_run is an opaque u64 Blood owns (std.hot box handle); the shim only
// forwards it to the Blood exports.
#ifndef VOX_SHIM_H
#define VOX_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// Blood-side exports the shim calls (must exist in the Blood package).
// Declared here so the required surface is a compile error if missing.
// `@export` symbols in Blood land as plain C symbols (probe-verified).
// ---------------------------------------------------------------------------

// Menu exports (vox.mm:2659-2788): status-item menu actions call back into
// Blood, which owns config/recent state. ids: 0 min-punct, 1 lowercase,
// 2 clean-fillers, 3 live-transcript, 4 sounds (rebuildMenu order).
// vox_on_menu_copy(idx): idx is the recent-list index (tag), upstream
// copyHistoryItem (vox.mm:2650-2657) — clipboard-only, no paste.
// vox_on_menu_quit: upstream quitApp (vox.mm:2708-2712) -> [NSApp terminate:].
// vox_on_menu_open / vox_on_menu_reload (PR7): upstream openConfig /
// reloadConfig (vox.mm:2698-2709). PR7 probe7 proved an @export CAN
// provide real Env/Fs layers (std.sys.Host) and persist to disk from
// any thread, so both run synchronously in Blood like upstream's
// main-thread handlers: reload loads fresh + swaps boxed cfg + rebuilds;
// open hands the Blood-computed config path to vox_open_config below.
// Returns are ignored by the shim except as diagnostics.
int32_t vox_on_menu_toggle(uint64_t state, int32_t toggle_id);
int32_t vox_on_menu_copy(uint64_t state, int32_t idx);
int32_t vox_on_menu_quit(uint64_t state);
int32_t vox_on_menu_open(uint64_t state);
int32_t vox_on_menu_reload(uint64_t state);

// Diagnostics exports (2026-12-29 permission crashfix): the shim poll
// timer + menu fix items call these so the menu shows live AX/mic/tap/
// engine state and one-click fixes. vox_on_status_changed pushes a
// rebuilt menu + icon from current_diag (controller.blood). The other
// four mirror the open/copy patterns: permissions opens the System
// Settings privacy pane (which 0=Accessibility, 1=Microphone),
// copy_diag puts diagnostics_text on the clipboard, reveal_log selects
// vox.log in Finder, retry_tap re-runs vox_tap_install then refreshes.
// Returns: 0 ok, 3 Busy (shim rings the action), 4 Invalid, 6 shim fail.
int32_t vox_on_status_changed(uint64_t state);
int32_t vox_on_menu_permissions(uint64_t state, int32_t which);
int32_t vox_on_menu_copy_diag(uint64_t state);
int32_t vox_on_menu_reveal_log(uint64_t state);
int32_t vox_on_menu_retry_tap(uint64_t state);

// Tap trampoline calls this for every CGEvent-tap event. Return value:
//   0 = pass event through unchanged
//   1 = swallow (NULL) the event
//   2 = swallow and ring the paste-last hook (vox_on_paste_last)
// The shim also handles tap-disabled re-enable and the synthetic-tag filter
// itself before calling; tagged (synthetic) events still reach Blood with
// `tagged=1` so Blood sequencing can observe them if it wants.
typedef struct VoxTapEvent {
    uint32_t type;      // CGEventType raw value (kCGEventKeyDown=10, FlagsChanged=12, ...)
    int64_t  keycode;   // kCGKeyboardEventKeycode, 0 for non-key events
    uint64_t flags;     // CGEventFlags raw bitmask (incl. kCGEventFlagMaskSecondaryFn)
    uint8_t  tagged;    // 1 iff kCGEventSourceUserData == VOX_SYNTHETIC_TAG
    uint8_t  _pad[7];
} VoxTapEvent;

int32_t vox_tap_event(uint64_t state, VoxTapEvent * ev);

// App-level hooks. Return value is ignored except where noted; stubs return 0.
int32_t vox_on_begin(uint64_t state, int32_t locked);
int32_t vox_on_end(uint64_t state, int32_t commit, const char * reason);
int32_t vox_on_paste_last(uint64_t state);
int32_t vox_on_live(uint64_t state, float level, const float * bands9);

// HUD tick: Blood fills `snap` (mode/bands/level/text) from its own state.
// The shim reads the struct after the call. Text is a borrowed CStr or NULL.
typedef struct VoxHudSnap {
    uint32_t mode;            // 0 hidden, 1 recording, 2 processing, 3 copied, 4 closing
    float    bands[9];
    float    level;
    uint8_t  locked;
    uint8_t  _pad0[3];
    uint8_t  text[8];         // inline bytes, shim reads to first NUL
} VoxHudSnap;

// Blood-owned HUD spring state mirroring hud_state.blood HudState field for
// field. Blood integrates tickWithBands (vox.mm:1611-1703); the shim view
// renders this copy. Transcript text never crosses in this struct: it is
// handed separately through vox_hud_set_text (CStr) on live updates, so the
// old inline text[8] truncation (7 usable bytes) is gone. Layout asserted
// in main_tests.blood (size 152, align 4).
typedef struct VoxHudState {
    float    bar_pos[9];
    float    bar_vel[9];
    float    scale;
    float    scale_vel;
    float    opacity;
    float    rim_flash;
    float    aura;
    float    phase;
    float    check_prog;
    float    pill_w;
    float    pill_w_vel;
    float    pill_h;
    float    pill_h_vel;
    float    text_alpha;
    float    text_pulse;
    float    scroll_y;
    float    scroll_vel;
    float    measured_text_h;
    float    peak_text_h;
    uint8_t  has_live_text;
    uint8_t  _pad0[3];
    uint32_t mode;
    uint8_t  locked;
    uint8_t  _pad1[3];
} VoxHudState;

int32_t vox_hud_tick(uint64_t state, VoxHudState * snap, float dt);

// ---------------------------------------------------------------------------
// Shim-side API (implemented in vox_shim.mm, declared `extern service` in Blood)
// ---------------------------------------------------------------------------

// Tag stamped on the synthetic Cmd+V paste events (vox.mm:40, 'VOX1').
#define VOX_SYNTHETIC_TAG 0x564F5831LL

// Input target enum (vox.mm:505-509): 0 NativeEditable, 1 MaybeEditable, 2 NotEditable.
enum {
    VOX_TARGET_NATIVE_EDITABLE = 0,
    VOX_TARGET_MAYBE_EDITABLE  = 1,
    VOX_TARGET_NOT_EDITABLE    = 2
};

// HUD modes (vox.mm:1428-1434): 0 Hidden, 1 Recording, 2 Processing, 3 Copied, 4 Closing.
enum {
    VOX_HUD_HIDDEN     = 0,
    VOX_HUD_RECORDING  = 1,
    VOX_HUD_PROCESSING = 2,
    VOX_HUD_COPIED     = 3,
    VOX_HUD_CLOSING    = 4
};

// Runs the accessory NSApplication with VoxController as delegate.
// Returns 0 on clean termination. Blocks until the app quits.
// `show_menu_bar` mirrors upstream launch gate (vox.mm:2117-2119): the
// status item is created ONLY when true, at app-run time. Flipping the
// config later does not create/remove it (upstream requires relaunch).
int32_t vox_app_run(uint64_t state, bool show_menu_bar);

// Vocabulary bias arena (vox.mm:735-751 lifetime contract): upstream keeps
// `std::vector<const char*>` + the config strings alive for the whole
// transcribe_run call. Blood 0.0.26 marshals [CStr] slices as an offset
// view (probed: w[0]=NULL, shifted by one slot — unusable), so Blood
// passes ONE NUL-joined blob instead and the shim splits it here.
//   vox_vocab_begin(blob, len): splits blob[0..len] on NUL bytes (a
//     trailing NUL terminates the last word; empty segments skipped)
//     into stable shim storage, REPLACING any previous contents, and
//     returns `const char**` to the slot (NULL when no words). The
//     returned pointer and every string stay valid until the next
//     vox_vocab_begin / vox_vocab_free call. `len` is the byte length
//     INCLUDING the NUL separators (not NUL-terminated C string).
//   vox_vocab_free(): releases the slot; subsequent calls see NULL/0.
// Threading: single-owner only. transcribe_run has at most one call in
// flight per model (include/transcribe.h), and the Blood engine worker is
// the sole owner task, so the slot is worker-confined by design. Do NOT
// call concurrently from multiple threads. No lock is taken (deliberate).
const char ** vox_vocab_begin(const char * blob, int32_t len);
void vox_vocab_free(void);

// Menu-bar status item (vox.mm:2293-2307 icons, 2716-2788 rebuildMenu):
// Blood owns the decision list (menu_state); the shim only renders it.
// Packed item mirrors vox.menu.MenuItem (24 B). kind: 0=header(disabled),
// 1=history-copy, 2=toggle(checkable), 3=open-config, 4=reload, 5=quit,
// 6=separator, 7=permissions (id 0=Accessibility, 1=Microphone),
// 8=copy-diagnostics, 9=reveal-log, 10=retry-tap. `id` carries toggle_id
// (kind 2), recent idx (kind 1) or permission which (kind 7); `on` is
// the check state for toggles. Title is a borrowed CStr valid for the
// call (shim copies it).
typedef struct VoxMenuItem {
    const char * title;
    int32_t      kind;
    int32_t      id;
    int32_t      on;
    int32_t      enabled;
} VoxMenuItem;

// Creates the status item (no-op when show_menu_bar is false or already
// created) and rebuilds its NSMenu from `items[0..n)`. Safe no-op when
// there is no status item (show_menu_bar=false): returns 0. Returns the
// item count rendered, or -1 when no status item exists. Must be called
// on the main queue (hops when needed).
int32_t vox_menu_set_items(const VoxMenuItem * items, int32_t n);

// Probe: builds a throwaway menu offscreen from the same item list and
// returns the rendered count (-1 on failure). Does not touch the live
// status item. Used by --menu-probe without clicking/AX trust.
int32_t vox_menu_probe_render(const VoxMenuItem * items, int32_t n);

// Icon state (vox.mm:2293-2307 setIconActive; call sites 2289/2221/
// 2451/2472/2558): Blood drives via vox_set_icon; vox_icon_state packs
// (active?1:0)|(ready?2:0) for probes. Fallback titles ●/V stay
// shim-side exactly as upstream.
void    vox_set_icon(bool active, bool ready);
int32_t vox_icon_state(void);

// Open config.json (vox.mm:2705-2709 openConfig): opens the given path
// (Blood-computed, mirrors config_file_path()) via NSWorkspace.
// Returns 1 opened, 0 failed/nil. Main-queue hopped.
int32_t vox_open_config(const char * path);

// Menu-probe2 seams (PR7): drive the REAL shim action dispatch
// (onMenuToggle/onMenuOpen/onMenuReload selectors incl. enabled +
// target wiring) without AX clicking, and read back oracle counters.
// kind: 3=open, 4=reload, 2=toggle(id=toggle_id, on=unused).
// Returns the Blood export rc, or -100 when no controller/menu exists.
// *enabled_out (either may be NULL) receives the rendered Open/Reload
// enabled flags of the last built offscreen menu (probe_render stamps
// them; live set_items stamps them too).
int32_t vox_menu_action_for_test(int32_t kind, int32_t id, int32_t on, uint64_t state);
void    vox_menu_probe_enabled(int32_t * open_enabled, int32_t * reload_enabled);
int32_t vox_menu_probe_enabled_packed(void);
int32_t vox_last_open_result(void);  // 2 = path valid (no app), 1 opened, 0 failed  // bit0 open, bit1 reload

// Live permission/tap/bundle probes (2026-12-29 crashfix): all callable
// from any thread (main/worker/tap) without a running NSApplication —
// vox_ax_trusted is the no-prompt AXIsProcessTrusted() only (the
// WithOptions prompt variant must never run in getters/poll).
// vox_mic_status maps AVAuthorizationStatus: 0 notDetermined,
// 1 restricted, 2 denied, 3 authorized, -1 other/unknown.
// vox_bundle_path is cached for process life (NULL-safe). The open/
// reveal pair mirror vox_open_config: main-queue hop, 1 opened /
// 0 failed / 2 = valid but no app (probe-safe); last-result getters
// mirror vox_last_open_result for probes.
bool        vox_ax_trusted(void);
int32_t     vox_mic_status(void);
bool        vox_tap_installed(void);
const char * vox_bundle_path(void);
int32_t     vox_open_permissions_screen(int32_t which);  // 0=Accessibility, 1=Microphone
int32_t     vox_last_perm_result(void);
int32_t     vox_reveal_in_finder(const char * path);
int32_t     vox_last_reveal_result(void);
// Bounded ring of pending menu actions when the box is Busy/Invalid:
// shim enqueues (kind,id) instead of dropping silently; drops counted.
// vox_menu_drops packs dropped|enqueued<<16|drained<<24 — drained counts
// enqueue slots consumed by the probe drain; in the live app the
// export-claim path runs inline and the ring only backs Busy races
// (replayed by the next successful action; see vox_shim.mm).
int32_t vox_menu_drops(void);  // packed dr|en<<16|dn<<24

// Installs the CGEventTap (session/head/default, FlagsChanged|KeyDown) on the
// main run loop. Returns true iff the tap port was created and enabled.
// Safe to call when already installed (returns true).
bool vox_tap_install(uint64_t state);

// True iff `ud` equals the synthetic paste tag (vox.mm:2021).
bool vox_is_synthetic(int64_t ud);

// Audio (owns the AudioQueue; RT callback stays in C++):
//   start: begin capture for `sid`, pinning `mic_uid` when non-NULL/non-empty.
//   pcm_len/pcm_copy: copy-out of captured samples since start.
//   levels: read the 9 live bands + RMS level (NULL-out allowed).
//   stop: stop capture for `sid` (0 = any), copies PCM out, returns count.
//   snapshot: gated live copy-out (>=3840 samples + voice, settled >=voice+1920).
//   last_voice: sample index of last voiced window.
bool     vox_audio_start(uint32_t sid, const char * mic_uid);
bool     vox_audio_start_async(uint32_t sid, const char * mic_uid);
uint64_t vox_audio_pcm_len(void);
uint64_t vox_audio_pcm_copy(float * out, uint64_t cap);
void     vox_audio_levels(float * bands9, float * level);
uint64_t vox_audio_stop(uint32_t sid);
bool     vox_audio_snapshot(uint32_t sid, uint64_t last_snap, uint64_t min_delta,
                            float * out, uint64_t cap, uint64_t * out_voice, uint64_t * out_len);
uint64_t vox_audio_last_voice(void);
// Probe helper: start+stop on a detached worker with a bounded wait, so a
// blocking mic-permission prompt cannot wedge the caller. Returns 1 started,
// 0 start-failed, -1 timed-out(blocked). Encodes poll result in *len_out.
int32_t vox_audio_probe(const char * mic_uid, uint32_t sid, uint64_t wait_ms, uint64_t * len_out);

// Focused-input detection (AX system-wide, 15 ms timeouts, vox.mm:1210-1295).
// Writes the frontmost app name into `buf` (always NUL-terminated when cap>0),
// returns the target enum above.
int32_t vox_detect_target(char * buf, uint64_t cap);

// Paste `text` per `target` (pasteboard transient types + save/restore with
// 350 ms changeCount guard, vox.mm:1297-1343). Returns true if text was handed
// to the pasteboard (NotEditable leaves it on the clipboard without Cmd+V).
bool vox_deliver_text(const char * text, int32_t target);

// Tink/Pop blip (vox.mm:1345-1356). No-op when `enabled` is false.
void vox_play_blip(bool start_sound, bool enabled, float volume);

// ANE prewarm via the weak transcribe symbol (vox.mm:503, 716).
// Returns false when the symbol is absent (Blood falls back to a silent run).
bool vox_prewarm_ane(uint64_t session_raw, bool long_bucket);

// Live transcript text + CT measurement (vox.mm:1584-1609): Blood pushes
// cleaned live text here on updates; the shim measures it for the Blood
// scroll spring and draws it at full width (no inline truncation).
void  vox_hud_set_text(const char * text);
float vox_hud_measured_height(void);

// HUD panel lifecycle:
//   show: present the borderless ScreenSaver-level panel on the mouse screen.
//   tick: one CADisplayLink step — calls vox_hud_tick, advances the spring
//         state, redraws. Returns false when fully hidden/closed.
//   hide: begin close animation.
// Synthetic trampoline entry for --shim-probe2: runs the exact
// event_tap_cb tail (vox_tap_event + paste-last) without a real tap.
int32_t vox_tap_trampoline_for_test(VoxTapEvent * ev, uint64_t state);
void vox_hud_show(uint64_t state);
bool vox_hud_tick_once(uint64_t state);
void vox_hud_hide(void);
bool vox_hud_visible(void);

#ifdef __cplusplus
}
#endif

#endif  // VOX_SHIM_H
