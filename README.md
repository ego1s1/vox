# Vox

Minimal, zero-bloat macOS menu-bar dictation app running [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) in-process on Apple Neural Engine (CoreML) + Metal via [`transcribe.cpp`](https://github.com/handy-computer/transcribe.cpp).

Built as a single Objective-C++ source file (`vox.mm`) with zero third-party runtime dependencies — links only Apple system frameworks + statically linked `libtranscribe.a` / `libggml*.a`.

## Performance (Apple M4 Pro, with custom vocabulary phrase-boosting)

| Clip | Bucket | Inference | Decoder |
|---|---|---:|---:|
| 3.6 s (`turn-complete-en.wav`) | `T60` (ANE) | **8 ms** | 1.0 ms |
| 11.0 s (`jfk.wav`) | `T144` (ANE) | **21 ms** | 4.1 ms |

- **Footprint:** ~260 MB RSS, 0% idle CPU, 11 MB self-contained app binary
- **ANE keepalive:** wakes `T60` on `Fn` press and keeps ANE warm every ~1.8 s only while speaking (switches to `T144` past 3.8 s), so Apple's ~3–6 s `aned` idle sleep never hits key-release latency
- **Non-blocking audio teardown:** `AudioQueueStop` flushes immediately on release while `AudioQueueDispose` runs asynchronously off the critical path
- **User-Interactive QoS** on the audio/event loop and inference worker thread

## Controls

- **Hold `Fn`** — dictate, release to transcribe and paste
- **Double-tap `Fn`** — lock hands-free recording; tap `Fn` again to finish
- **`Esc`** — cancel active recording
- **`Option + Shift + V`** — paste last dictation
- **Menu bar icon** — recent 5 dictations (click to copy), live transform toggles, latency readout, config reload

## Configuration & History

- Config: `~/.config/vox/config.json` (see `config.example.json`)
- Models: `~/.local/share/vox/models/` (`parakeet-unified-en-0.6b-Q8_0.gguf` + `parakeet-unified-en-0.6b.ane/{T60,T144}.mlmodelc`)
- History: `~/.local/share/vox/history.ndjson` (mode `0600`, appended asynchronously after paste)
- CLI helpers:
  - `vox --history [N]` — print recent dictations
  - `vox --bench <16k-wav>` — run 3 warm in-process inference benchmarks with your active config

## Building

Place the static libraries built from `transcribe.cpp` (`libtranscribe.a`, `libggml.a`, `libggml-cpu.a`, `libggml-base.a`, `libggml-metal.a`) into `lib/`, then run:

```bash
make
```

This generates `AppIcon.icns`, compiles and bundles `~/Applications/Vox.app`, and symlinks `~/.local/bin/vox`.

## Auto-start at login

Install a LaunchAgent at `~/Library/LaunchAgents/com.local.vox.plist` with `ProcessType = Interactive` and `RunAtLoad = true` pointing to `~/Applications/Vox.app/Contents/MacOS/vox`.
