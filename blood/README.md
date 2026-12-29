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
`seam_tests` (2, PR4b), `menu_tests` (6). Total 98 picked.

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
  `hook_tap_core` (Env-free core; exports cannot carry Env/Fs needs —
  probe3b: `std.sys.Env` in a fork = `worker_violation`, Fs is fine, so
  history paths are precomputed parent-side via
  `append_history_precomputed`). (2) `hook_hud_tick` discarded the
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
3. **Menu bar / toggles (FIXED, PR5)**: status item created at
   `vox_app_run` iff `show_menu_bar` (vox.mm:2117-2119; runtime flips
   need relaunch, upstream-parity). Blood `menu_state` decides items;
   shim renders (`vox_menu_set_items`). Toggle/copy/quit call Blood
   `@export`s (`vox_on_menu_toggle/copy/quit`). REMAINS: toggle
   persistence from the live export seam (exports cannot carry
   Env/Fs — `hook_menu_toggle` persists, the live export flips +
   re-renders in-box); Open-config/Reload items render disabled
   (no export bound); icon active/ready state is not driven from
   Blood yet (launch-ready icon only).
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
- Live-export toggle persistence (needs an Env/Fs-capable seam or a
  Blood-owned worker drain for menu actions; pure path proven).
- Icon active/ready updates from Blood (vox.mm:2293-2307 states).
- Open-config/Reload menu actions (same Env/Fs seam).
- Title truncation is byte-based (54 B + ellipsis); upstream cuts at
  composed-character boundaries (vox.mm:2742-2747).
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
