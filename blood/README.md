# Vox Blood shim probe (PR3)

Minimal Blood package `vox` + native shim the final Blood app links.
`blood/main.blood` only calls the shim; full app logic lands in later PRs.

## Build + run

```sh
cd blood
blood check && blood lint && blood test
blood build -o probe-bin .
./probe-bin --shim-probe   # headless: tap/audio/prewarm/target one-liner
./probe-bin                # GUI: accessory app, stays alive until quit
```

Assemble the `.app` the Makefile way (Info.plist + AppIcon.icns from repo
root, ad-hoc codesign):

```sh
mkdir -p /tmp/VoxProbe.app/Contents/MacOS /tmp/VoxProbe.app/Contents/Resources
cp probe-bin /tmp/VoxProbe.app/Contents/MacOS/vox
cp ../Info.plist /tmp/VoxProbe.app/Contents/Info.plist
cp ../AppIcon.icns /tmp/VoxProbe.app/Contents/Resources/AppIcon.icns
codesign --force --sign - --identifier com.local.vox /tmp/VoxProbe.app
codesign --verify --verbose /tmp/VoxProbe.app
```

## Probe results (this machine, bare binary + .app, no TCC grants)

- `--shim-probe`: `tap=false audio=true audio_code=1 prewarm_ane=false
  synthetic=true target=1` — tap creation fails without Accessibility trust
  (expected for an ungranted binary; GUI path polls like upstream). Audio
  `BuiltInMicrophoneDevice` start/stop succeeds via the bounded worker
  probe; a cold mic-permission prompt blocks `AudioQueueStart` indefinitely
  (proven by `sample`: HALC `mach_msg`), hence the 3 s detached timeout.
  `target=1` (MaybeEditable) with empty app name: AX queries need the same
  trust. `prewarm_ane=false`: libtranscribe not linked in this probe.
- GUI (no arg): logs `vox_app_run enter` + `launch QoS=USER_INTERACTIVE` +
  `waiting for Accessibility permission`, then stays alive until killed
  (3 s timeout, rc124-equivalent). Decisive shim-only difference: upstream
  self-terminates on model-load failure; this probe has no engine load.

## Layout gotchas (verified on blood 0.0.26)

- `HudSnap` transcript is an inline `[u8; 8]`, not a `CStr`: Blood refuses
  `mut` struct params carrying opaque handles (`extern_signature`). Inline
  bytes cross freely; full port needs a Blood-side string pool + handle.
- `vox_*` C calling Blood `@export` needs no `allow_callbacks` for an
  own-package shim (probe-verified: C `main`->`@export` round-trip links
  and runs). `transcribe_parakeet_prewarm_ane` is resolved via
  `dlsym(RTLD_DEFAULT)`: `weak`/`weak_import` decls still emit strong
  undefineds here and fail to link without libtranscribe.

## Follow-ups (line-mapped, upstream vox.mm)

1. **Full HUD `drawRect` + spring physics** (vox.mm:1428-1956). Port
   `VoxHudView` verbatim: `beginEnterLocked/beginCopied/beginClose/
   setLiveText/tickWithBands` (1536-1703), pill morph + CT transcript
   viewport + copied checkmark (1705-1956). Needs the Blood transcript
   pool (above) + `HudSnap.text` widening. Panel/link lifecycle
   (2309-2427) and mouse-screen positioning (2361-2381) already ported.
2. **Controller sequencing** (vox.mm:1964-2790). Blood `vox_on_begin/end`
   must own: Fn-down/up + 350 ms double-tap lock window, <160 ms short-tap,
   <300 ms chord aborts, Esc cancel, locked-recording across Spaces/wake
   (2006-2098, 2519-2640). Shim tap trampoline already forwards
   type/keycode/flags/tagged and honours swallow/paste-last returns.
3. **Engine callbacks** (vox.mm:2122-2224). `fetch_live_pcm` ->
   `vox_audio_snapshot` (ported, gating 3840/+1920), `on_live_text` ->
   `vox_on_live` (stub; wire HUD setLiveText), `on_result` -> AX probe +
   `vox_deliver_text` (both ported) + history/config/menu (Blood-side).
4. **Audio start threading**: upstream starts on a serial audio queue
   (2542); move `vox_audio_start` off the tap thread likewise. Probe
   helper (`vox_audio_probe`) is test-only.
5. **Tap install in probe mode**: `--shim-probe` installs directly (no run
   loop). GUI path polls for trust then installs (2475-2516 mirror).
