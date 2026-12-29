APP       := $(HOME)/Applications/Vox.app
BIN       := $(APP)/Contents/MacOS/vox
CLI_LINK  := $(HOME)/.local/bin/vox
CPU_FLAGS ?= -mcpu=native

TRANSCRIBE_REPO   ?= https://github.com/vee1e/transcribe.cpp.git
TRANSCRIBE_BRANCH ?= vox-ane
TRANSCRIBE_DIR    := .deps/transcribe.cpp
TRANSCRIBE_BUILD  := $(TRANSCRIBE_DIR)/build-ane

MODELS_DIR := $(HOME)/.local/share/vox/models
GGUF_URL   := https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/main/parakeet-unified-en-0.6b-Q8_0.gguf
ANE_URL    := https://huggingface.co/veele/parakeet-unified-en-0.6b-ane/resolve/main/parakeet-unified-en-0.6b.ane.tar.gz

LIBS := \
	lib/libtranscribe.a \
	lib/libggml.a \
	lib/libggml-cpu.a \
	lib/libggml-base.a \
	lib/libggml-metal.a

FRAMEWORKS := \
	-framework Accelerate \
	-framework AppKit \
	-framework AudioToolbox \
	-framework AVFoundation \
	-framework CoreAudio \
	-framework CoreGraphics \
	-framework CoreML \
	-framework CoreText \
	-framework Foundation \
	-framework Metal \
	-framework MetalKit \
	-framework QuartzCore

.PHONY: all icon deps models release clean

all: $(BIN)

icon: AppIcon.icns

deps:
	@mkdir -p .deps lib
	@if [ ! -d "$(TRANSCRIBE_DIR)/.git" ]; then \
		git clone --depth 1 --branch "$(TRANSCRIBE_BRANCH)" "$(TRANSCRIBE_REPO)" "$(TRANSCRIBE_DIR)"; \
	else \
		git -C "$(TRANSCRIBE_DIR)" fetch origin "$(TRANSCRIBE_BRANCH)" --depth 1 && \
		git -C "$(TRANSCRIBE_DIR)" checkout -B "$(TRANSCRIBE_BRANCH)" "origin/$(TRANSCRIBE_BRANCH)"; \
	fi
	cmake -S "$(TRANSCRIBE_DIR)" -B "$(TRANSCRIBE_BUILD)" \
		-DCMAKE_BUILD_TYPE=Release \
		-DBUILD_SHARED_LIBS=OFF \
		-DTRANSCRIBE_BUILD_CLI=OFF \
		-DTRANSCRIBE_BUILD_TESTS=OFF \
		-DTRANSCRIBE_BUILD_EXAMPLES=OFF \
		-DGGML_METAL=ON \
		-DCMAKE_CXX_FLAGS="-O3 $(CPU_FLAGS)" \
		-DCMAKE_C_FLAGS="-O3 $(CPU_FLAGS)"
	cmake --build "$(TRANSCRIBE_BUILD)" --target transcribe -j "$$(sysctl -n hw.ncpu)"
	cp "$(TRANSCRIBE_BUILD)/src/libtranscribe.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/libggml.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/libggml-cpu.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/libggml-base.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/ggml-metal/libggml-metal.a" \
	   lib/

models:
	@mkdir -p "$(MODELS_DIR)"
	@if [ ! -f "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf" ]; then \
		echo "Downloading parakeet-unified-en-0.6b-Q8_0.gguf (698 MB)..."; \
		curl -fL --progress-bar "$(GGUF_URL)" -o "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf.part"; \
		mv "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf.part" "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf"; \
	else \
		echo "GGUF already present: $(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf"; \
	fi
	@if [ ! -f "$(MODELS_DIR)/parakeet-unified-en-0.6b.ane/T60.mlmodelc/weights/weight.bin" ] || [ ! -f "$(MODELS_DIR)/parakeet-unified-en-0.6b.ane/T144.mlmodelc/weights/weight.bin" ]; then \
		echo "Downloading parakeet-unified-en-0.6b.ane.tar.gz (1.0 GB)..."; \
		curl -fL --progress-bar "$(ANE_URL)" | tar -xz -C "$(MODELS_DIR)"; \
	else \
		echo "ANE buckets already present: $(MODELS_DIR)/parakeet-unified-en-0.6b.ane"; \
	fi

AppIcon.icns: scripts/make_icon.swift
	swift scripts/make_icon.swift AppIcon.icns

$(BIN): vox.mm Info.plist AppIcon.icns $(LIBS)
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(HOME)/.local/bin"
	clang++ -std=c++17 -O3 $(CPU_FLAGS) -DNDEBUG -fobjc-arc \
		-Iinclude vox.mm $(LIBS) $(FRAMEWORKS) -Wl,-ObjC \
		-o "$(BIN).tmp"
	mv "$(BIN).tmp" "$(BIN)"
	cp Info.plist "$(APP)/Contents/Info.plist"
	cp AppIcon.icns "$(APP)/Contents/Resources/AppIcon.icns"
	@KC="$(HOME)/Library/Keychains/vox-codesign.keychain-db"; \
	if [ -f "$$KC" ]; then \
		security unlock-keychain -p "vox" "$$KC" 2>/dev/null || true; \
		HASH=$$(security find-identity -p codesigning "$$KC" 2>/dev/null | awk '/"Vox Local Signing"/{print $$2; exit}'); \
		if [ -n "$$HASH" ]; then \
			codesign --force --keychain "$$KC" --sign "$$HASH" --identifier com.local.vox "$(APP)"; \
		else \
			codesign --force --sign - --identifier com.local.vox "$(APP)"; \
		fi; \
	else \
		codesign --force --sign - --identifier com.local.vox "$(APP)"; \
	fi
	ln -sf "$(BIN)" "$(CLI_LINK)"

release: vox.mm Info.plist AppIcon.icns $(LIBS)
	@rm -rf dist && mkdir -p dist/Vox.app/Contents/MacOS dist/Vox.app/Contents/Resources
	clang++ -std=c++17 -O3 -mcpu=apple-m1 -DNDEBUG -fobjc-arc \
		-Iinclude vox.mm $(LIBS) $(FRAMEWORKS) -Wl,-ObjC \
		-o dist/Vox.app/Contents/MacOS/vox
	cp Info.plist dist/Vox.app/Contents/Info.plist
	cp AppIcon.icns dist/Vox.app/Contents/Resources/AppIcon.icns
	codesign --force --sign - --identifier com.local.vox dist/Vox.app
	ditto -c -k --sequesterRsrc --keepParent dist/Vox.app dist/Vox-macos-arm64.zip
	@ls -lh dist/Vox-macos-arm64.zip

clean:
	rm -rf "$(APP)" dist

# PATH `blood` (~/.blood/bin) cannot load std on this host without
# BLOOD_STD_STORE (unbound_name: Vec); the pinned toolchain binary works
# bare. blood-core uses the toolchain binary when present.
BLOOD ?= $(shell if [ -x "$(HOME)/git/vox-blood/toolchain/blood-0.0.26/blood" ]; then echo "$(HOME)/git/vox-blood/toolchain/blood-0.0.26/blood"; else echo "blood"; fi)

blood-core:
	cd blood && "$(BLOOD)" check && "$(BLOOD)" test && "$(BLOOD)" lint
# --- Blood PR2 (added targets only; vox.mm targets above are untouched) ---
# Pinned toolchain binary. PATH `blood` shares the version but its home
# std-store lacks the k2 slice on this host; the toolchain store is complete.
BLOOD_TOOLCHAIN ?= $(HOME)/git/vox-blood/toolchain/blood-0.0.26/blood
BLOOD_BIN := blood/vox-blood-bin
BASELINE_BIN ?= $(HOME)/git/vox-blood/baseline-out/Vox.app/Contents/MacOS/vox

.PHONY: blood-vendor blood-bench-check

# Vendor the 5 static libs the Blood FFI manifest links (-Lvendor/lib).
# Run `make deps` first (builds lib/*.a), then `make blood-vendor`.
blood-vendor:
	@mkdir -p blood/vendor/lib
	@for f in libtranscribe libggml libggml-cpu libggml-base libggml-metal; do \
		if [ -f "lib/$$f.a" ]; then cp "lib/$$f.a" "blood/vendor/lib/$$f.a"; \
		elif [ -f "$(HOME)/git/vox-blood/vox/lib/$$f.a" ]; then cp "$(HOME)/git/vox-blood/vox/lib/$$f.a" "blood/vendor/lib/$$f.a"; \
		else echo "missing lib/$$f.a (run make deps first)"; exit 1; fi; \
	done
	@ls -lh blood/vendor/lib/

# Build + 3 smoke runs comparing rc/stderr shape vs the baseline binary on
# the same inputs (nonexistent wav, empty wav, valid wav + missing model).
# Requires models ABSENT for the status=3 case; with models present case 3
# prints the gated line instead (still rc 1). Override BASELINE_BIN=... to
# point at another baseline; DOTS_WAV=... to override the sample.
DOTS_WAV ?= $(HOME)/git/vox-blood/vox/.deps/transcribe.cpp/samples/dots.wav
blood-bench-check:
	@cd blood && "$(BLOOD_TOOLCHAIN)" check && "$(BLOOD_TOOLCHAIN)" test && "$(BLOOD_TOOLCHAIN)" lint && "$(BLOOD_TOOLCHAIN)" build -o ./vox-blood-bin
	@echo "== blood --bench /nonexistent/nope.wav =="
	@"$(BLOOD_BIN)" --bench /nonexistent/nope.wav > /tmp/vox-s1.out 2> /tmp/vox-s1.err; echo "rc=$$? err=[`cat /tmp/vox-s1.err`]"
	@"$(BASELINE_BIN)" --bench /nonexistent/nope.wav > /tmp/vox-b1.out 2> /tmp/vox-b1.err; echo "rc=$$? err=[`cat /tmp/vox-b1.err`]"
	@echo "== blood --bench <empty> =="
	@: > /tmp/vox-empty.wav
	@"$(BLOOD_BIN)" --bench /tmp/vox-empty.wav > /tmp/vox-s2.out 2> /tmp/vox-s2.err; echo "rc=$$? err=[`cat /tmp/vox-s2.err`]"
	@"$(BASELINE_BIN)" --bench /tmp/vox-empty.wav > /tmp/vox-b2.out 2> /tmp/vox-b2.err; echo "rc=$$? err=[`cat /tmp/vox-b2.err`]"
	@echo "== blood --bench dots.wav (missing model -> status=3) =="
	@"$(BLOOD_BIN)" --bench "$(DOTS_WAV)" > /tmp/vox-s3.out 2> /tmp/vox-s3.err; echo "rc=$$? err=[`cat /tmp/vox-s3.err`]"
	@"$(BASELINE_BIN)" --bench "$(DOTS_WAV)" > /tmp/vox-b3.out 2> /tmp/vox-b3.err; echo "rc=$$? err=[`cat /tmp/vox-b3.err`]"
	@diff /tmp/vox-s1.err /tmp/vox-b1.err && diff /tmp/vox-s2.err /tmp/vox-b2.err && \
		sed 's/^[0-9][0-9]:[0-9][0-9]:[0-9][0-9].[0-9][0-9][0-9] /TS /' /tmp/vox-s3.err > /tmp/vox-s3n.err && \
		sed 's/^[0-9][0-9]:[0-9][0-9]:[0-9][0-9].[0-9][0-9][0-9] /TS /' /tmp/vox-b3.err > /tmp/vox-b3n.err && \
		diff /tmp/vox-s3n.err /tmp/vox-b3n.err && echo "blood-bench-check: PASS (stderr shapes match baseline)"

# --- Blood PR6 (perf parity: chosen build config + .app assembly) ---
# PR6 measured (2026-12-29, interleaved A/B, n=11 --history; see
# blood/README.md "Performance (PR6)"): default / --opt=3 / --opt=3
# --lto=full / stripped are statistically indistinguishable on --history
# (~5.2-5.5 ms median, spread ~1-4 ms; dyld + the shared 17-framework
# closure dominate). Ship the DEFAULT build flags (no --opt/--lto: fewer
# moving parts, identical measured startup); strip is applied to the
# assembled .app binary (saves ~6 KB, codesign verified). BLOOD_BUILD_FLAGS
# is the single documented knob if a future toolchain changes the verdict.
BLOOD_BUILD_FLAGS ?=
BLOOD_APP         ?= /tmp/VoxBlood.app

.PHONY: blood-app
blood-app:
	@cd blood && "$(BLOOD_TOOLCHAIN)" build $(BLOOD_BUILD_FLAGS) -o ./vox-blood-bin
	@rm -rf "$(BLOOD_APP)" && mkdir -p "$(BLOOD_APP)/Contents/MacOS" "$(BLOOD_APP)/Contents/Resources"
	@cp "$(BLOOD_BIN)" "$(BLOOD_APP)/Contents/MacOS/vox"
	@cp Info.plist "$(BLOOD_APP)/Contents/Info.plist"
	@cp AppIcon.icns "$(BLOOD_APP)/Contents/Resources/AppIcon.icns"
	@strip "$(BLOOD_APP)/Contents/MacOS/vox" || true
	@codesign --force --sign - --identifier com.local.vox "$(BLOOD_APP)" && codesign --verify --verbose "$(BLOOD_APP)"
	@ls -lh "$(BLOOD_APP)/Contents/MacOS/vox"
