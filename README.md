<div align="center">

# vox

**Sub-25 ms local dictation for macOS.** Hold `Fn`, speak, and release — `vox` runs [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) directly in-process on the Apple Neural Engine and pastes before your finger leaves the key.

![vox overview](assets/hero.png)

</div>

## What it does

Local dictation apps usually burn 100–250 ms on Metal GPU startup, local HTTP bridges, Electron/GPU UI shells, and synchronous audio teardown. `vox` strips everything down to a single Objective-C++ file (`vox.mm`) linked directly against Apple system frameworks and `libtranscribe`.

- **Direct Apple Neural Engine inference.** Runs quantized Parakeet (`Q8_0`) with CoreML ANE encoder buckets (`T60` for clips up to 4.4 s, `T144` up to 11.1 s, seamless Metal fallback beyond 11.1 s) in-process with zero HTTP, JSON, or base64 hops.
- **Zero idle overhead.** Sleeps at `0.0%` CPU on a native `CGEventTap` until you press `Fn`. Wakes ANE on press and keeps it warm only while you are actively speaking so Apple's ~3–6 s `aned` idle sleep never hits key-release latency.
- **Focused-input aware paste.** Inspects the active macOS Accessibility element (capped at a 15 ms timeout): pastes and restores your clipboard in native text fields, pastes while preserving clipboard in web/Electron/terminal views, and copies cleanly with a monochrome `✓ copied` confirmation (no error beep) when no text input is focused.
- **Pure monochrome HUD.** A 60 fps spring-physics black-and-white capsule with a 9-band audio-reactive waveform, pulsing hands-free lock indicator, and zero UI chrome when idle.
- **Built-in text cleanup & private history.** Custom vocabulary phrase-boosting, phrase replacements, lowercase, minimal punctuation, filler cleanup (`uh`/`um`), and owner-only (`0600`) NDJSON history appended asynchronously after paste.

## Benchmarks

Measured on Apple Silicon macOS (M4 Pro) across **433 real live dictations** with custom vocabulary phrase-boosting enabled, comparing stock [Hex](https://github.com/anomalyco/hex) (in-process Metal), Hex routed to a tuned local `parakeet-ane-server` (`opencode_remote`, `n_threads=1`, pinned mic), and `vox` running in-process on ANE:

![vox benchmarks](assets/benchmarks.png)

### Live dictations (key-release to paste)

| Workload | Stock Hex (Metal) `n=319` | Hex + Patched ANE `n=30` | **`vox` (In-Process ANE)** `n=35` | vs Stock Hex |
| --- | ---: | ---: | ---: | ---: |
| **All clips — Inference median (p90)** | 114 ms (227 ms) | 54 ms (120 ms) | **22 ms (29 ms)** | **5.2x faster** |
| **All clips — Total release → paste (p90)** | 141 ms (322 ms) | 72 ms (138 ms) | **37 ms (73 ms)** | **3.8x faster** |
| **Short clips (`≤ 4.4 s`, `T60`) — Infer / Total** | 96 ms / 118 ms | 33 ms / 53 ms | **22 ms / 36 ms** | **4.4x / 3.3x faster** |
| **Medium clips (`4.4–11.1 s`, `T144`) — Infer / Total** | 143 ms / 165 ms | 77 ms / 94 ms | **30–52 ms / 56–73 ms** | **~3.5x faster** |
| **Fastest recorded live clip — Infer / Total** | 37 ms / 58 ms | 19 ms / 32 ms | **12 ms / 23 ms** | **3.1x faster** |

### Offline benchmarks & footprint

| Metric | Stock Hex | Hex + Patched ANE | **`vox`** |
| --- | --- | --- | --- |
| **3.6 s clip (`turn-complete-en.wav`, `T60`)** | ~96 ms *(live med)* | 28 ms *(HTTP + vocab)* | **8 ms** (`1.0 ms` decoder) |
| **11.0 s clip (`jfk.wav`, `T144`)** | ~143 ms *(live med)* | 39 ms *(HTTP + vocab)* | **21 ms** (`4.1 ms` decoder) |
| **35 s clip (`dots.wav`, Metal fallback)** | — | — | **71 ms** |
| **Mic-start overhead (AirPods fallback)** | ~90 ms | 0 ms *(pinned mic)* | **0 ms** *(pinned mic)* |
| **Resident memory (RSS)** | ~450+ MB | 378 MB *(2 processes)* | **227 MB** *(single process)* |
| **Codebase size** | 2,055 files | Hex + C++ daemon | **1 file (`2,202` LOC)** |

## Why it is fast

- **Active-speech ANE keepalive:** On `Fn` press, `vox` fires a 7 ms `T60` prewarm and refreshes ANE every ~1.8 s only while you are holding the key (switching to `T144` past 3.8 s). ANE is always awake when you release, and sleeps completely when idle.
- **Non-blocking audio teardown:** `AudioQueueStop` flushes the last samples immediately (~4 ms) while `AudioQueueDispose` runs asynchronously off the critical path (serialized against rapid back-to-back presses).
- **Single-process, User-Interactive QoS:** Audio capture, `CGEventTap` state transitions, and the inference worker run at `QOS_CLASS_USER_INTERACTIVE` with zero IPC, HTTP, or WAV encoding overhead.
- **Resilient macOS plumbing:** Handles arrow/nav key `SecondaryFn` masking, wake-from-sleep event tap recovery (`NSWorkspaceDidWakeNotification`), 5-minute locked-recording cap, multi-monitor HUD placement, and 15 ms AX timeout guards.

## Controls

| Shortcut | Action |
| --- | --- |
| Hold `Fn` | Dictate; release to transcribe and paste |
| Double-tap `Fn` | Lock hands-free recording; tap `Fn` again to finish |
| `Esc` | Cancel active recording |
| `Option + Shift + V` | Paste last dictation |
| Menu bar icon | Recent 5 dictations (click to copy), transform toggles, last latency, reload config |

## CLI flags

| Flag | Meaning |
| --- | --- |
| `vox --history [N]` | Print the last `N` dictations from `~/.local/share/vox/history.ndjson` |
| `vox --bench <16k-wav>` | Run 3 warm in-process inference benchmarks with your active config |

## Configuration & data

- **Config:** `~/.config/vox/config.json` (see [`config.example.json`](config.example.json) for pinned microphone UID, vocabulary, replacements, sounds, and transform toggles)
- **Models:** `~/.local/share/vox/models/` (`parakeet-unified-en-0.6b-Q8_0.gguf` and `parakeet-unified-en-0.6b.ane/{T60,T144}.mlmodelc`)
- **History:** `~/.local/share/vox/history.ndjson` (mode `0600`)
- **Logs:** `~/Library/Logs/vox.log` (line-buffered per-dictation latency breakdown)

## Build & install

Requires Apple Silicon macOS 14+, Xcode Command Line Tools (`clang++`, `swift`), and static libraries built from [`transcribe.cpp`](https://github.com/handy-computer/transcribe.cpp) (`libtranscribe.a`, `libggml.a`, `libggml-cpu.a`, `libggml-base.a`, `libggml-metal.a`) placed in `lib/`.

```bash
git clone https://github.com/vee1e/vox.git
cd vox
make
```

`make` generates the monochrome `AppIcon.icns`, builds and bundles `~/Applications/Vox.app`, and symlinks `~/.local/bin/vox`. Grant **Microphone** and **Accessibility** permissions once when prompted.

To auto-start at login, point a LaunchAgent (`~/Library/LaunchAgents/com.local.vox.plist`) at `~/Applications/Vox.app/Contents/MacOS/vox` with `RunAtLoad = true`, `KeepAlive = true`, and `ProcessType = Interactive`.
