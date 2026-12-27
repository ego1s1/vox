APP      := $(HOME)/Applications/Vox.app
BIN      := $(APP)/Contents/MacOS/vox
CLI_LINK := $(HOME)/.local/bin/vox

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
	-framework Foundation \
	-framework Metal \
	-framework MetalKit \
	-framework QuartzCore

.PHONY: all icon clean install

all: $(BIN)

icon: AppIcon.icns

AppIcon.icns: scripts/make_icon.swift
	swift scripts/make_icon.swift AppIcon.icns

$(BIN): vox.mm Info.plist AppIcon.icns $(LIBS)
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(HOME)/.local/bin"
	clang++ -std=c++17 -O3 -mcpu=native -DNDEBUG -fobjc-arc \
		-Iinclude vox.mm $(LIBS) $(FRAMEWORKS) -Wl,-ObjC \
		-o "$(BIN).tmp"
	mv "$(BIN).tmp" "$(BIN)"
	cp Info.plist "$(APP)/Contents/Info.plist"
	cp AppIcon.icns "$(APP)/Contents/Resources/AppIcon.icns"
	codesign --force --sign - --identifier com.local.vox "$(APP)"
	ln -sf "$(BIN)" "$(CLI_LINK)"

clean:
	rm -rf "$(APP)"
