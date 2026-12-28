# vox-blood — pure-Blood core (slice 1)

Pure-Blood reimplementation of vox's platform-independent core. This slice
covers config, text post-processing, WAV decoding, history, and the
`--history` / `--bench` CLI surface. GUI, microphone, HUD, and inference
are not wired yet (see Deviations).

Upstream reference: `vox.mm` at `2e6e5e7` (branch `blood/pure-core` base).
Every behavior below mirrors `vox.mm` unless listed under Deviations.

## Toolchain pin

- Blood `0.0.26` (`blood 0.0.26 (#26b18274, store vintage #33f2e756)`).
- Binary on PATH as `blood` (`~/.blood/bin/blood`). Note: that install
  expects `BLOOD_STD_STORE=~/.blood/std-store` (or the toolchain tree at
  `~/git/vox-blood/toolchain/blood-0.0.26/blood`, which finds its sibling
  `std-store/` automatically). Without it, `blood check` fails to load std.

## Layout

Flat package at repo root `blood/` (the layout `blood new` creates:
`package.blood` + files at package root, no `src/`).

```
blood/
  package.blood      Package { name: "vox", version: "0.1.0", entry: "vox.main" } — no deps, no ffi
  main.blood         namespace vox — pub fn main() -> u8, provide { std.sys.Host }
  config.blood       namespace vox.config — Config, defaults, load_config, paths, expand_tilde, save_config_toggles
  text.blood         namespace vox.text — postprocess pipeline
  wav.blood          namespace vox.wav — RIFF parser hand-rolled (no audio dep)
  history.blood      namespace vox.history — NDJSON append/load + json_escape
  log.blood          namespace vox.log — vlog prefix formatter (pure; file wiring is slice 3)
  *_tests.blood      sibling behavior tests (35 tests)
  blood-lint.json    allows unwired_export (slice-1 library surface has no production caller yet)
```

One namespace per file, `pub` exports, cross-file calls use qualified
names (`vox.config.Config`, `vox.history.load_recent_history`, …). There
is no `import` in Blood.

## Gate

```sh
make blood-core        # cd blood && blood check && blood test && blood lint
# or directly:
cd blood && blood check && blood test && blood lint
blood build -o /tmp/vox-blood-bin
```

Smoke (fake HOME):

```sh
HOME=/tmp/voxhome /tmp/vox-blood-bin --history 2
# 1. third
# 2. second entry
HOME=/tmp/voxhome /tmp/vox-blood-bin --bench /nonexistent.wav
# stderr: vox: failed to load wav /nonexistent.wav   (exit 1)
HOME=/tmp/emptyhome /tmp/vox-blood-bin --history     # empty stdout, exit 0
```

## Mirrored behavior (vox.mm anchors)

- Config defaults `vox.mm:115-131`; `load_config` `141-212` (silent
  defaults on missing/invalid/non-dict; tilde-expand `model`+`ane_dir`;
  vocabulary/replacements trim; `sound_volume 0.35`; `show_menu_bar false`).
- Paths tilde-only (`133,137`): `~/.config/vox/config.json`,
  `~/.local/share/vox/history.ndjson`. No XDG. HOME via `std.sys.Env.var("HOME")`.
- `save_config_toggles` `214-237`: whole-JSON reserialize, sorted keys,
  pretty, atomic (`Fs.write_atomic`), unknown keys preserved.
- `json_escape` `90-113` exact.
- `postprocess_text` `386-440` order: trim → replacements
  (`243-279`, case-insensitive ASCII, word-boundary left/right, sequential)
  → minimal-punct dash E2 80 93/94 → space (`393-407`) → token loop
  (fillers `281-287`; `clean_token_minimal_punct 325-384` incl.
  URL/email tail-trim-only `289-340`, smart quotes `308-323`,
  `?!` collapse `359-363`, only-punct drop except `?`/`-`) →
  standalone `?` glue (`424-425`) → lowercase ASCII-only (`436-438`, `81-88`).
- History append `442-469` (keys `ts/app/raw/text/audio_ms/infer_ms/total_ms`
  in that order); dir `0700` via `create_dir_mode(path, 448)`, file `0600`
  via `set_file_mode(fd, 384)` after open (default open creates `0644`).
  `load_recent_history 471-509`: last N valid non-empty-after-trim text, reversed.
- `load_wav_16k 1362-1420`: RIFF ≥44B, chunk walk odd-pad, fmt1-16bit +
  fmt3-32float, channel-mean downmix, sample-rate parsed-not-enforced,
  8-bit → zeros quirk (`bps==1` writes nothing).
- `vlog` format `42-57`: `HH:MM:SS.mmm vox: <msg>` — pure formatter
  `vox.log.format_vlog_line(wall_ns, zone_offset_secs, msg)`; timestamp
  from `std.sys.Clock` (`wall()` + `zone_offset()`).
- CLI `main 2792-2812`: `std.os.args()[0]` is the first user arg.
  `--history [N]` default 10, `N=max(1,atoi)` incl. atoi edges
  (non-numeric→0→1, `2x`→2, negatives→1). `--bench`/`--bench-cold`
  errors print exactly `vox: failed to load wav <path>` to stderr, exit 1.

## Deviations (documented slice interim)

- Unknown/no args (incl. `--bench` with no file): print
  `vox-blood: GUI not yet wired` to stderr, exit 2. Upstream falls
  through to the GUI runloop. Slice 2+ replaces this.
- `--bench`/`--bench-cold` with a loadable WAV: print
  `vox-blood: inference not yet wired (slice 2)` to stderr, exit 1.
  Upstream proceeds to `engine.load()` and prints model status
  (`status=3` when models are missing). Parity for the error PATH
  (wav load failure) is exact; the success-path message is interim.
- `blood-lint.json` allows `unwired_export`: `load_config`,
  `save_config_toggles`, `append_history_at`,
  `load_recent_history_at`, `format_vlog_line`, `postprocess_text`
  are the slice-1 public surface with tests but no production caller
  yet. Remove the allow when slice 2 wires them.
- `entry: "vox.main"` is satisfied by `namespace vox` + `pub fn main`
  in `main.blood` (fn `vox.main`). Build with bare `blood build -o …`
  (entry) or `blood build vox.main -o …`.

## Next slices

- Slice 2: inference (transcribe FFI / ANE), `--bench` success path.
- Slice 3: GUI/HUD, microphone capture, vlog file sink, paste/dictation flow.
