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
| `hud_state.blood` | `vox.hud_state` | Pure HUD springs `step`/`begin_*` (vox.mm:1485-1703) |
| `controller.blood` | `vox.controller` | Session sequencing, engine worker, deliver path, shim `@export` hooks |
| `shim/vox_shim.{h,mm}` | C ABI | Tap trampoline, AudioQueue recorder, AX detect, paste, blips, HUD panel + full drawRect (vox.mm:1705-1956), dlsym prewarm |

Tests: `config_tests` (12), `history_tests` (5), `text_tests` (10),
`wav_tests` (5), `transcribe_tests` (11), `main_tests` (7 incl. C layout
sizes 32/56/152), `tap_tests` (13), `hud_state_tests` (13),
`session_tests` (7), `seam_tests` (2, PR4b). Total 85 picked.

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
2. **Vocabulary bias fail-closed**: non-empty vocab needs a `const
   char**` address; 0.0.26 exposes no slice-address helper, so
   `run_once` returns `.None` (empty text) rather than passing a
   dangling pointer. Default config vocab is empty; bench parity
   unaffected. Fix = shim helper.
3. **Menu bar / config toggles**: `show_menu_bar` menu UI and toggle
   actions are not ported (config load/save primitives are). Status
   item creation lives shim-side only if enabled later.
4. **Live transcript cadence**: worker implements job/settle paths and
   the bucket tables (`session.blood`); the periodic live-snapshot
   timer branch (vox.mm:823-849) runs at idle-wait cadence, not the
   exact 80/180/550 ms period table under load. HUD `vox_on_live`
   currently records level only; live text push uses
   `vox_hud_set_text` from the deliver path.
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

Gate quote (this branch, toolchain binary, PR4b): `blood check` ok;
`blood test` picked=85 passed=85; `blood lint` 0 warnings (advice only,
pre-existing); `blood build` ok (9.9 MB); smokes: `--history 2` rc0,
`--bench` missing/bad wav rc1 exact (`vox: failed to load wav`),
`--shim-probe` rc0 `tap=false audio=true ... synthetic=true target=1`,
`--shim-probe2` rc0 `probe2 tramp_down=0 rec_after_down=true
hud_rec=true tramp_up=0 rec_after_up=false tap_install=false`, GUI
alive at 3 s timeout (rc124).

## Follow-ups

- Live tap/HUD end-to-end verification with Accessibility + mic grants
  (trusted run; seam itself is probe2+seam_tests proven).
- Menu-bar status item + toggle actions wired to
  `save_config_toggles` (vox.mm:2659-2788).
- Live cadence timer exactness (deviation 4) + `vox_on_live` text push.
- Vocabulary shim helper (deviation 2).
- Models-gated full `--bench` (needs 1.7 GB models; error paths are
  proven, inference path compiles/runs to the load gate).
- HUD CT measurement parity is shim-side by construction; if Blood-side
  measurement is ever required, port `CTFramesetterSuggestFrameSize`
  inputs (15 pt medium, 496 pt measure) into hud_state.
