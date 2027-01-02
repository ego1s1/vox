# vox — integrated Blood package (slices 1–3 + controller wiring)

One Blood package `vox`, entry `vox.main`, linking the vendored
transcribe static libs and the native shim (`shim/vox_shim.mm`). No
`pkg/objc` dep. This replaces the per-slice READMEs; the root
`README-BLOOD.md` from slice 1 is removed in this branch (single
canonical doc here).

Toolchain pin: Blood 0.0.26. PATH `blood` (~/.blood/bin) cannot load
std on this host without `BLOOD_STD_STORE=~/git/vox-blood/toolchain/blood-0.0.26/std-store`
(`unbound_name: Vec`); the toolchain binary
`~/git/vox-blood/toolchain/blood-0.0.26/blood` works bare. The Makefile
targets (`blood-core`, `blood-bench-check`) use the toolchain binary via
`$(BLOOD)`/`$(BLOOD_TOOLCHAIN)`. Final gate below was run with the
toolchain binary, and `blood check` also passes with PATH blood +
`BLOOD_STD_STORE` set.

## Modules

| File | Namespace | Role (upstream anchor) |
|---|---|---|
| `main.blood` | `vox` | CLI dispatch (`--history`/`--bench`/`--bench-cold`/`--shim-probe`/GUI), bench parity, prewarm seam, shim extern services (`VoxSys`, `Prewarmer`), `TapEvent`/`HudSnap`/`VoxHudState` mirrors |
| `config.blood` | `vox.config` | Config defaults/load/save (vox.mm:115-237) |
| `text.blood` | `vox.text` | postprocess pipeline (vox.mm:386-440) |
| `wav.blood` | `vox.wav` | RIFF parser, slice-1 `Result` API (vox.mm:1362-1420) |
| `history.blood` | `vox.history` | NDJSON append/load (vox.mm:442-499) |
| `log.blood` | `vox.log` | vlog prefix formatter |
| `transcribe_svc.blood` | `vox.transcribe_svc` | transcribe extern service + `EnvSet` (include/transcribe.h) |
| `engine.blood` | `vox.engine` | load/free/run_once + silent-run prewarm fallback (vox.mm:610-773) |
| `tap.blood` | `vox.tap` | Pure Fn-tap FSM `tap_step` (vox.mm:2006-2098) |
| `session.blood` | `vox.session` | Pure gates: PCM drop (vox.mm:2619-2627), settled reuse (889, 927-932), live cadence (812-863) |
| `menu.blood` | `vox.menu` | Pure menu decision list (vox.mm:2716-2788): header/history-top5/toggles/quit, apply_toggle, copy_target |
| `hud_state.blood` | `vox.hud_state` | Pure HUD springs `step`/`begin_*` (vox.mm:1485-1703) |
| `controller.blood` | `vox.controller` | Session sequencing, engine worker, deliver path, shim `@export` hooks |
| `shim/vox_shim.{h,mm}` | C ABI | Tap trampoline, AudioQueue recorder, AX detect, paste, blips, HUD panel + full drawRect (vox.mm:1705-1956), dlsym prewarm |

Tests: `config_tests` (12), `history_tests` (5), `text_tests` (10),
`wav_tests` (5), `transcribe_tests` (11), `main_tests` (8 incl. C layout
sizes 32/56/152 + transcribe params 32/24/144/24), `tap_tests` (13),
`hud_state_tests` (13), `session_tests` (13, incl. cadence decisions),
`seam_tests` (2, PR4b), `menu_tests` (9). Total 101 picked (98 + PR7 menu truncation/enabled/sounds).

## Seams

- **Shim ↔ Blood**: shim calls six `@export`s (`vox_tap_event`,
  `vox_on_begin`, `vox_on_end`, `vox_on_paste_last`, `vox_on_live`,
  `vox_hud_tick`); Blood calls `vox_*` extern services. State crosses as
  an opaque u64 hot-box handle (`std.hot.try_box_new_shared`); each
  export claims, steps, puts back. Exports `provide` their host layers
  in-body (exports may only need extern services directly).
- **Live-callback seam (PR4b-probed, fixed)**: the earlier claim that
  `@export`s refuse without a runtime context was WRONG for exe builds.
  `/tmp/bloodprobe{,2}` (blood-0.0.26): `blood build --emit exe` binary
  exporting `probe{2}_bump`, called from C on (a) main thread with no
  enter and (b) a fresh pthread — both `rc=0`, `n_before=7 n_after=9`
  (claims succeeded, state persisted). `nm` shows NO
  `blood_thread_enter` in exe or `--export-rt` hosts (hidden runtime);
  the Arena TLS auto-attaches on first use, so no enter call exists or
  is needed (Candidate A moot; C moot). The REAL dead-path bugs were:
  (1) `vox_tap_event` took `(ev*)` only — state never reached Blood, so
  the export always returned pass; fixed to `(state, ev)` routed to
  `hook_tap_core` (Env-free core for the tap thread; exports CAN carry Env/Fs via Host — PR7 probe7 —
  probe3b: `std.sys.Env` in a fork = `worker_violation`, Fs is fine, so
  history paths are precomputed parent-side via
  `append_history_precomputed`). PR7 refined this: the fork restriction
  does NOT apply to `@export`s — probe7 shows an export providing
  `std.sys.Host` reads/writes real Env/Fs from any thread (menu
  handlers now persist inline; the worker-fork path keeps the
  precomputed-paths shape). (2) `hook_hud_tick` discarded the
  stepped springs (`let _ = snap`); now writes all fields back.
  (3) `worker_loop` was never forked; `main` now forks `worker_body`
  (single fork level) BEFORE blocking `vox_app_run` (probe3-verified:
  PoolTasks fork survives while the Blood main thread blocks in C).
  Proof: `--shim-probe2` drives `vox_tap_trampoline_for_test` (real
  trampoline tail) Fn-down/Fn-up →
  `rec_after_down=true hud_rec=true … rec_after_up=false`; HUD export
  proven by `seam_tests`. Remaining live-only gate: real tap install
  needs Accessibility trust (permission-gated like upstream); synthetic
  trampoline path needs none. Tap-thread budget: begin path does
  `vox_audio_start_async` (serial queue) + claim/put; no sync audio
  start on the tap thread.
- **Tap**: shim forwards type/keycode/flags/tagged; `tap_step` decides
  swallow/paste-last/begin/end. Shim return contract: 0 pass, 1 swallow,
  2 swallow + `vox_on_paste_last`.
- **HUD**: Blood integrates springs (`hud_state.step`); shim renders
  `VoxHudState` (152 B mirror). Transcript text goes via
  `vox_hud_set_text(CStr)` (no more 7-byte inline truncation);
  `HudSnap` survives only as a layout-tested legacy struct. CT text
  measurement stays shim-side (`vox_hud_measured_height`), feeding the
  Blood scroll spring — vox.mm:1590-1608 measurement parity is therefore
  by construction, not re-measured in Blood.
- **Audio**: `vox_audio_start`/`vox_audio_stop` run on a serial
  USER_INTERACTIVE dispatch queue (vox.mm:2542/2585/2614); start_async
  for the begin path. AudioQueueStart can block on a cold mic prompt —
  never call it on main/tap threads (probe uses a detached worker + 3 s
  deadline, `-1` = BLOCKED-mic).
- **Prewarm**: shim resolves `transcribe_parakeet_prewarm_ane` via
  `dlsym(RTLD_DEFAULT)` (weak/weak_import still emit strong undefineds
  on this toolchain); false → Blood silent-run fallback (24000/80000
  samples, vox.mm:721-727).
- **Engine worker**: single owner task (`Tasks` fork + `PoolTasks`)
  runs `run_once`; shared state via `Shared<Mutex<EngShared>>` +
  `WaitFlag`. Extern services are `shareable` (transcribe C calls are
  thread-confined by the single-worker design).
- **Bench**: wav fail → plain `vox: failed to load wav <path>` rc1;
  model fail → vlog `failed to load model <path> (status=<n>)` rc1;
  success → 3 run lines rc0 (vox.mm:2802-2839). Cold sleeps 3 s +
  double-wake prewarm of the matching bucket.

## Deviations / known issues

1. **Live tap install** (above, fixed seam): real CGEventTap still
   needs Accessibility trust (`tap_install=false` in probe2 without it,
   expected/upstream-parity). The callback→Blood chain itself is proven
   live via the synthetic trampoline; end-to-end with a real keypress
   still wants a trusted run to observe.
2. **Vocabulary bias (FIXED, PR5)**: `run_once` copies vocab words into
   the shim single-slot arena (`vox_vocab_begin/free`, NUL-joined blob —
   `[CStr]` slice marshaling is offset-shifted on 0.0.26, probed) and
   passes the address as `RunParams.vocabulary` for one `transcribe_run`.
   Empty vocab passes 0/0. `--vocab-probe` proves two sequential lists.
   `transcribe_run` itself now binds `@ptr [f32]` (bare `[f32]` shifts
   args: C saw pcm=24000 — the bench SIGSEGV at 0x5dc0; fixed, bench
   raw/final byte-equal to baseline ×3).
3. **Menu bar / toggles / open / reload / icons (FIXED, PR5 basics +
   PR7 completion)**: status item created at `vox_app_run` iff
   `show_menu_bar` (vox.mm:2117-2119; runtime flips need relaunch,
   upstream-parity). Blood `menu_state` decides items (incl. enabled
   flags: header disabled, all actionable enabled); shim renders
   (`vox_menu_set_items`). Toggle/copy/quit/open/reload call Blood
   `@export`s. PR7 probe7 (`/tmp/bloodprobe7`, blood-0.0.26): an
   `@export` providing `std.sys.Host` persists to REAL disk (`main
   rc=21 / thread rc=22`, file contained the fake HOME) from a fresh
   pthread — the PR5 "exports cannot carry Env/Fs" claim was a
   fork-context finding (`worker_violation`), not an export one. So
   live handlers run synchronously like upstream main-thread code:
   flip -> `save_config_toggles` -> rebuild (Sounds skips the engine
   update upstream, vox.mm:2683-2688; Blood's boxed cfg is re-claimed
   fresh per worker job/live snapshot, mirroring
   `VoxEngine::update_config` under `cfg_mu`, vox.mm:674-677);
   reload = `load_config` fresh + swap + rebuild, no save; open =
   Blood `config_file_path()` -> shim `vox_open_config` NSWorkspace
   (vox.mm:2705-2709). A contended (Busy) claim enqueues into a
   bounded 16-slot shim ring with a drop counter instead of
   vanishing. Icons driven from Blood at every upstream call site
   (launch NO/NO 2289, engine-ready NO/YES 2221, begin YES/YES 2558,
   hide/copied NO/session 2451/2472) via `vox_set_icon`; fallback
   titles ●/V stay shim-side. Proof: `--menu-probe2` (real shim
   selector dispatch, no AX): `menu_probe2 icons=0/2/3/2
   enabled_open=1 enabled_reload=1 toggle_rc=0 disk_minp=false
   box_minp=false box_lower_before=true open_rc=0 open_result=2
   reload_rc=0 box_minp_after=false box_lower_after=false` rc0
   (open_result=2 = path valid without a running NSApp; live app
   returns 1). History truncation now mirrors
   `rangeOfComposedCharacterSequenceAtIndex:54` exactly (UTF-16
   units, grapheme-cluster cut) — ObjC oracle + unit tests (see
   Follow-ups). Remaining: real AX-menu keypress E2E (trusted run).
4. **Live transcript cadence (FIXED, PR5)**: `cadence_decide` mirrors
   vox.mm:812-863 exactly (tables + kill 60s/12s + early/idle prewarm
   + wait arithmetic, unit-tested); the worker periodic branch runs
   it with `WaitFlag.wait_timeout(wait_ms)`, fetches gated snapshots,
   and pushes changed live text via `vox_hud_set_text` on the emit
   gate (vox.mm:885-895). Shim `vox_audio_stop`/blip are now bounded/
   async (headless XPC wedges sample-verified) so probe2 exits rc0.
5. **No `-Wl,-ObjC`** (unavailable in Blood Link); symbols resolve
   without it on this host.
6. **History append** is synchronous in the worker (upstream detaches a
   thread, vox.mm:442-469); NDJSON bytes are identical.
7. **GUI lifetime**: with models absent the upstream binary exits 0
   after two vlog lines; the shim host stays in `[app run]` (documented
   slice-3 divergence, decisive difference).

## Build / gate

```sh
make deps            # builds lib/*.a (transcribe.cpp vox-ane)
make blood-vendor    # copies the 5 .a into blood/vendor/lib/ (tracked)
make blood-core      # check + test + lint (toolchain binary)
make blood-bench-check
cd blood && blood build -o ./vox-blood-bin
```

Assemble `.app` (ad-hoc codesign):

```sh
mkdir -p /tmp/VoxBlood.app/Contents/MacOS /tmp/VoxBlood.app/Contents/Resources
cp blood/vox-blood-bin /tmp/VoxBlood.app/Contents/MacOS/vox
cp Info.plist /tmp/VoxBlood.app/Contents/Info.plist
cp AppIcon.icns /tmp/VoxBlood.app/Contents/Resources/AppIcon.icns
codesign --force --sign - --identifier com.local.vox /tmp/VoxBlood.app
```

Gate quote (this branch, toolchain binary, PR5): `blood check` ok;
`blood test` picked=98 passed=98; `blood lint` 0 warnings; `blood
build` ok (9.5 MB, 9947850 B); smokes: `--history 2` rc0, `--bench`
missing wav rc1 exact, `--bench dots.wav` rc0 raw/final byte-equal to
baseline ×3 (wall ~116 ms), `--bench-cold` rc0, `--vocab-probe` rc0,
`--menu-probe` rc0 (16/16), `--shim-probe2` rc0
`rec_after_down=true hud_rec=true rec_after_up=false`, GUI alive at
3 s (rc124), `.app` codesign verify ok. (`--shim-probe` audio leg is
headless-dependent: BLOCKED-mic -1 when the audio XPC wedges.)

## Follow-ups

- Live tap/HUD end-to-end verification with Accessibility + mic grants
  (trusted run; seam itself is probe2+seam_tests proven).
- Real AX menu keypress E2E (click/keypress in the live status menu
  under Accessibility trust): the shim selector -> Blood export chain
  is proven offscreen by `--menu-probe2`; an actual trusted click is
  the last mile, same gate as the live tap.
- (FIXED PR7) Live-export toggle persistence, icon active/ready from
  Blood, Open/Reload actions, composed-char truncation. Truncation
  oracle (`/tmp/oracle7/trunc.m`, compiled ObjC, upstream algo):
  `ascii60 utf16len=60 rangeLoc=54 outUtf8Bytes=57`,
  `flag30 utf16len=120 rangeLoc=52 outUtf8Bytes=107`,
  `zwj_family20 utf16len=160 rangeLoc=48 outUtf8Bytes=111`,
  `combining_e30 utf16len=60 rangeLoc=54 outUtf8Bytes=84`,
  `skintone30 rangeLoc=52`, `emoji30 rangeLoc=54`,
  `straddle rangeLoc=53`, `giantcluster rangeLoc=0 out=[…]` —
  `menu_tests` parity test asserts identical UTF-8 lengths for all.
- HUD CT measurement parity is shim-side by construction; if Blood-side
  measurement is ever required, port `CTFramesetterSuggestFrameSize`
  inputs (15 pt medium, 496 pt measure) into hud_state.

## Performance (PR6, 2026-12-29)

Method: interleaved A/B (round-robin, 2 warmups discarded, fresh
processes, errors counted = 0 throughout; every run rc-checked),
statistical benchmark discipline (limiter named per measurement below;
a gap inside spread is not a win). Same fixture `HOME` for both sides;
bench walls are the printed `wall=` lines (3 s cold sleep excluded);
inference runs the identical `libtranscribe.a` on both sides.

`--history 2` process start (n=11/round, 3 rounds, ms):

| config | median | range | spread |
|---|---|---|---|
| blood default | 5.27 / 5.31 / 5.52 | 5.11–5.86 / 4.98–5.95 / 4.87–8.86 | 0.75 / 0.96 / 4.00 |
| blood `--opt=3` | 5.29 | 4.92–5.78 | 0.86 |
| blood `--opt=3 --lto=full` | 5.24 | 5.03–6.11 | 1.08 |
| blood stripped | 5.35 | 5.12–6.01 | 0.90 |
| upstream vox | 5.08 / 5.21 / 5.19 | 4.78–5.94 / 4.92–5.91 / 4.76–7.72 | 1.16 / 0.99 / 2.96 |

Verdict: inconclusive — every gap (≤0.44 ms) is inside spread. Limiter:
dyld + the identical 17-framework closure both binaries link (`otool -L`
sets match; `DYLD_PRINT_LIBRARIES` closures byte-identical in count;
STOP-frozen `sample` catches both inside shared framework initializers;
trivial floor `/usr/bin/true` ≈ 2.2 ms). Blood's own `__init_offsets`:
10 entries vs upstream 8 — no eager engine/GUI init on the `--history`
path (`main.blood` checks `--history` first and returns). Chosen config:
default build flags (Makefile `BLOOD_BUILD_FLAGS`, empty); `make
blood-app` strips the assembled binary. Sizes: default 9,947,914 B,
`--opt=3` 9,947,845 B, `--opt=3 --lto=full` 9,845,565 B, stripped
9,941,808 B, upstream 10,480,192 B. `.app` codesign verify ok.

Bench walls (printed `wall=` ms, interleaved ×3 invocations = 9 runs;
same `libtranscribe.a` — inference is library-bound, no win claimed):

| mode | blood median (range) | upstream median (range) |
|---|---|---|
| `--bench` final | 117.46 (114.96–122.89) | 115.70 (115.17–120.65) |
| `--bench-cold` final | 166.97 (148.74–177.85) | 158.60 (144.66–192.18) |

Verdict: parity within spread on both. Limiter: `libtranscribe.a`
inference (enc ≈ 90 ms of each wall) plus ggml-metal shader-compile
variance in process wall time (excluded from wall= comparisons).

PR6 fixes shipped (structural, not wall-claimed): the ANE prewarm hook
never resolved in the Blood binary — shim `dlsym(RTLD_DEFAULT)` found
nothing (no reference pulled `model.cpp.o`'s entry from the archive;
absent from symtab and export trie), so every prewarm took the silent-run
fallback and `prewarm_sync` ran it twice. Now: strong Blood FFI reference
to `transcribe_parakeet_prewarm_ane` pulls the member (verified `t` in
`--symbols` build; shim disasm tail-calls it directly), shim keeps weak+
dlsym fallback, `silent_run` runs the buffer once (upstream vox.mm:
721-727 shape), `engine.load` regains upstream's dummy warmup run
(vox.mm:641-644). Upstream logs `prewarm(T60,ane) ~10ms` /
`prewarm(T144,ane) ~25ms` at load; Blood's load does the same work
silently (no vlog line — stdout/stderr parity for `--bench` is raw/final
output + rc, verified byte-equal ×3 runs).

Gate quote (PR6): `make blood-core` ok (`blood check` ok; `blood test`
picked=98 passed=98; `blood lint` rc0, advice only); smokes: `--history`
fixture rc0 byte-equal, `--bench` missing rc1 exact, `--bench dots.wav`
rc0 raw/final equal to baseline, `--shim-probe2` rc0
`rec_after_down=true hud_rec=true rec_after_up=false`, GUI alive at 3 s
(rc124), `make blood-app` codesign verify ok. No behavior changes beyond
the prewarm-path parity above.

## Logging: persistent vox.log (2026-12-29 speak crash)

Crash: `~/Library/Logs/DiagnosticReports/vox-2026-12-29-131740.ips`
(EXC_BAD_ACCESS SIGSEGV, faulting thread 10 — unnamed pthread, ~80 s after
launch; main thread was relaying a tap event, not faulting).

- **File**: `~/.local/share/vox/vox.log` (mode 0600, dir `0700`-style via
  `make_dir_all`). Every Blood `log_line_file` line and every shim `vlog()`
  line lands there AND on stderr (parity). Appends are open/write/close
  per line — no shared fd, safe from main/worker/tap threads. File-write
  failure is swallowed (logging never crashes/fails a caller); shim with
  `HOME` unset logs to stderr only.
- **Verbose gate**: high-frequency checkpoints (tap events, live
  snapshots, cadence) are `vlog_verbose` no-ops unless `VOX_VERBOSE=1`.
  Normal checkpoints (begin/end, worker job, run_once begin/after via
  `run_once_logged`, deliver, GUI startup, engine load, menu entries,
  claim Busy/Invalid) always log. `--bench` passes empty log paths, so
  bench stdout/stderr parity holds by construction (verified vs
  `baseline-out/Vox.app`: 3 runs raw/final identical, prewarm lines same).
- **Truncation**: `vox.log.trunc_msg` caps messages at 4000 bytes
  (+ `…[trunc]`) so a garbage huge string cannot wedge the logger.
- **Last-line rule**: checkpoints bracket every risky FFI call
  (audio_stop/pcm_copy/run), so on crash the tail of vox.log names the
  step that never returned.

### Crash verdict (symbol mapping, preliminary)

The shipped .app binary UUID (`e8d3548e…`, stripped) differs from a fresh
`--symbols` build (`7fcbfd79…`), so ips offsets do not map by address
against the new binary. Offset-space mapping (image base `0x100000000`,
__text at `0x100001480` in both) against `/tmp/vox-sym` is also
inconclusive at instruction level without the original symbol table:
faulting frames land in Blood runtime (`std.rt`/`std.tasks` pool code),
consistent with a pool-worker thread dying inside runtime bookkeeping
rather than inside `transcribe_run` — but this is NOT proof. The new
vox.log trail (last checkpoint before death) is the intended evidence;
re-crash with the shipped build + `blood build --symbols` of THIS source
to symbolicate exactly.

### Definite bug fixed: PCM copy-out length

Probe-verified on blood-0.0.26: `Vec.with_capacity(n)` has `len==0`;
an `@ptr` FFI copy writes into spare capacity and `len` stays 0
(probe: `after len=0 cap=6 written=3`), while a pre-filled
`Vec.filled(n, 0.0)` reads back correctly (`e0=10.0 e2=30.0`).
`hook_end`/`hook_tap_core` built `pcm_buf` with `with_capacity(n)` then
copied — every dictation therefore had length 0 and was dropped as
silence (`pcm_dropped`); live snapshots inferred on zero-padding.
Fix: `Vec.filled(n, 0.0)` + `pcm_from_copied` clamp (also guards
`plen>cap` / `copied>cap`, error case 5). Shim `pcm_copy` already
respected `cap` (`min(cap, src.size())`) — the bug was Blood-side len.
This explains silent no-output dictation; whether it also caused the
13:17 SIGSEGV is unproven — the FAULTING thread was a pool thread, so
treat the crash as still-open pending a vox.log-tailed retest.

### Error cases (all logged with codes, never silent)

1. Malformed/absent config, missing model, `session_none` — `load_config_with_log`, engine-load status, `run_once session_none`.
2. FFI status != Ok (run/load/init) — run_once result + engine load status lines.
3. Empty/short/silent PCM (<8000 pad, dropped-silence) — pcm_copy lengths + drop path.
4. Vocab arena empty/failure addr==0 — `run_once begin vocab=N` (addr 0 handled in `run_once`).
5. Audio stop timeout / snapshot gate false / plen>cap — shim stop timeout line kept; gate_skip + clamp logging.
6. Box Busy/Invalid claims on tap thread — `claim Busy/Invalid` lines.
7. Log write itself failing — swallowed by design; `make_dir_all` fix (single-level `create_dir_mode` failed on fresh HOME).
8. Oversize/garbage strings — `trunc_msg` 4000-byte cap.

## Permissions & menu diagnostics (2026-12-29 menu-bar crashfix)

Symptom: Fn did nothing, menu-bar icon was a static ellipsis, clicking
it did nothing useful — "same permission issue". Root causes fixed (all
in the Blood+shim layer; upstream vox.mm had none of these):

1. **No menu was ever pushed at launch.** `_statusItem.menu` stayed nil
   until some toggle/open/reload rebuilt it; the 1s permission poll
   only installed the tap. Fix: `applicationDidFinishLaunching` calls
   `notifyStatusChanged` → Blood `vox_on_status_changed` right after
   `setupStatusItem` (the launch `menu set_items rendered=21` log line
   proves the push). The poll timer now compares packed ax/mic/tap and
   notifies Blood on change only (cheap, no per-tick rebuild/log), and
   never invalidates on trust.
2. **`tap_ready` was hardcoded `false`** in every live menu build, so a
   rebuilt menu forever said "Waiting for Accessibility…". Fix:
   `controller.current_diag` reads live shim probes
   (`vox_ax_trusted`/`vox_mic_status`/`vox_tap_installed`); all live
   paths build via `menu.menu_state_ex(..., current_diag(...))`.
3. **`CtrlState.ready` was never set true** (icon ready stayed false →
   ellipsis.circle forever; header said "Loading…" forever). Fix:
   `controller.mark_engine_loaded` after engine load + honest
   `engine load ok|FAILED` logging; `CtrlState.engine_failed` field
   threads the outcome; pre-app-run `vox_set_icon` is no longer
   clobbered by `setupStatusItem` (reads the probe state).
4. **Poll never notified Blood** (see 1). The prompt-variant
   `AXIsProcessTrustedWithOptions(prompt:YES)` runs **only** at launch
   (upstream parity); poll/menu paths use the no-prompt getter only.

Menu now shows live diagnostics (senpai-requested deviation beyond
upstream menu parity — deliberate): header reflects engine/AX/tap
state; four disabled status lines (Accessibility / Microphone /
Engine / Fn tap, text owned solely by `menu.blood` pure helpers);
fix items — "Open Accessibility settings…" / "Open Microphone
settings…" (System Settings privacy panes), "Retry Fn tap" (only when
AX granted but tap missing; manual-only, never timer-spammed),
"Copy diagnostics" (plain-text report to clipboard), "Reveal vox.log
in Finder" — then Open config / Reload / Quit as before. All
NSStatusItem/NSMenu mutation stays on the main queue (invariant
commented at each hop). `VOX_VERBOSE=1` gates the high-frequency tap
checkpoint lines in vox.log; the status_changed summary line is
always logged.

Signing: `blood-app` still signs **ad-hoc** (`--sign -`). The upstream
APP target's "Vox Local Signing" identity lives in
`~/Library/Keychains/vox-codesign.keychain-db`, which **does not exist
on this host** (checked 2026-12-29; no Makefile change made). Ad-hoc
re-signing invalidates TCC grants every rebuild, so after each
`make blood-app` re-enable VoxBlood under Accessibility + Microphone
in System Settings. Deliver/install the .app at a STABLE path
(`~/git/vox-blood/VoxBlood.app`, never /tmp).

Manual retest (senpai): click the waveform icon in the menu bar →
check the Accessibility/Microphone/Engine/Fn-tap lines → if
Accessibility shows "not granted", click "Open Accessibility
settings…", enable **VoxBlood** (`~/git/vox-blood/VoxBlood.app`),
keep VoxBlood running — the menu should flip to "listening ✓" and
the header to Ready within ~1s (poll), icon becomes the waveform.
Hold Fn to dictate. If the menu still misbehaves, "Copy diagnostics"
and paste it, or open "Reveal vox.log in Finder" and check the tail
(`status_changed` / `menu set_items rendered=` lines name the state).
