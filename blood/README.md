# vox (Blood port) — PR2: transcribe binding + --bench error-path parity

Bare Blood package `vox`, entry `vox.main`. No `pkg/objc` dep (bare
`blood check` refuses fetched objc on 0.0.26). Links the vendored static
libs in `vendor/lib/` via `Ffi { symbols: ["transcribe_*", "setenv"],
macos: Link { libs: [...bare names...], ld_flags: ["-Lvendor/lib"],
frameworks: [12 baseline frameworks] }}`. No `-Wl,-ObjC` equivalent exists
in Blood's Link; the baseline links with it, this port does not (documented
deviation — symbols resolve without it on this host, proven by
`nm -u` showing no unresolved `transcribe_*`).

## Files

- `package.blood` — manifest (bare libs + `-Lvendor/lib` + frameworks).
- `transcribe_svc.blood` — `extern service Transcribe` (11 symbols) +
  `EnvSet.setenv`. `@repr(C)` structs field-for-field from
  `include/transcribe.h`; `Status` enum `@repr(i32)` L197-321.
  Pointer fields Blood refuses in mut records use raw `u64` (0 = NULL):
  `device`, `family`, `vocabulary`, `allowed_languages`, and the
  `language`/`target_language`/`prompt`/`prefix`/`fallback_language`
  CStr slots (always NULL in PR2).
- `engine.blood` — `load`/`free`/`run_once`. Single-session ownership:
  the engine owns model+session handles; a model must outlive its
  sessions and only one `transcribe_run` may be in flight per model
  (`transcribe.h` L11-27). `load` mirrors `vox.mm` L610-646 MINUS the
  prewarm + dummy-run steps (`transcribe_parakeet_prewarm_ane` is a weak
  symbol in vox.mm; PR3 shims it — PR2 does not call it). Out-params use
  `mut Option<H>`: `MutPtr<H>` traps when C writes NULL on failure
  (probed live); `Option<H>` writes back `.None` cleanly.
- `wav.blood` — hand-rolled RIFF parser mirroring `vox.mm` L1362-1420
  (fmt1/16 + fmt3/32f, channel-mean, odd-pad, 8-bit zeros quirk,
  rate-not-enforced).
- `main.blood` — `--bench`/`--bench-cold` error-path parity only.
  `--history` is a STUB (prints nothing, rc 0): PR1 (`blood/pure-core`)
  owns the real history impl; PR2 keeps dispatch so the PRs stack.
  Config: PR2 hardcodes compiled-in defaults (baseline reads
  `~/.config/vox/config.json` silently); `VOX_MODEL_PATH`/`VOX_ANE_DIR`
  env overrides exist for tests. No-arg/unknown args exit 0 silently
  (baseline falls through to the GUI; PR3+ owns the AppKit host).
- `transcribe_tests.blood` — struct_size discipline, live status=3
  (missing model) and status=14 (zeroed params) against the real `.a`,
  wav fixtures, vlog format. No mocks.

## Build / verify

```sh
make deps            # builds lib/*.a from transcribe.cpp (vox-ane)
make blood-vendor    # copies the 5 .a into blood/vendor/lib/ (tracked)
make blood-bench-check
```

Gate (pinned toolchain binary; PATH `blood` needs
`BLOOD_STD_STORE=~/git/vox-blood/toolchain/blood-0.0.26/std-store` on
this host because `~/.blood/std-store` lacks the `k2` slice):

```sh
cd blood
blood check && blood test && blood lint && blood build -o ./vox-blood-bin
./vox-blood-bin --bench /nonexistent/nope.wav   # rc1, voy: failed to load wav
./vox-blood-bin --bench /tmp/empty.wav          # rc1
./vox-blood-bin --bench <dots.wav>              # rc1 status=3 vlog line
nm -u ./vox-blood-bin | grep transcribe         # (empty: fully resolved)
otool -L ./vox-blood-bin                        # 12 frameworks present
```

Full inference needs the 1.7GB models (parent-gated download, not done
here). If load unexpectedly succeeds, `--bench` prints
`vox: inference gated on models (PR2 bench error-path only)` rc 1.

## Stacking

PR2 branches off `origin/main` (`blood/transcribe` @ 2e6e5e7); the parent
rebases it onto PR1 (`blood/pure-core`) at merge time. PR1's `--history`
impl replaces the stub arm in `main.blood`.

## Known deviations

- No `-Wl,-ObjC` (unavailable in Blood Link).
- Vocabulary bias not wired: non-empty vocab needs a `const char**`
  address; Blood 0.0.26 exposes no slice-data-address helper (probed).
  `run_once` fails closed (`.None`) for non-empty vocab; the `--bench`
  default config vocab is empty, so parity is unaffected.
- `set_ane_dir` runs inside an Arena region in `engine.load`; CStr
  storage is arena-backed for the load call duration.
