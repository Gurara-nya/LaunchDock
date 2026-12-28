SHELL = /bin/zsh
SDK := $(shell xcrun --sdk macosx --show-sdk-path)
ARCH := $(shell uname -m)
PLATFORM = -target $(ARCH)-apple-macosx26.0
SWIFT = xcrun swiftc -swift-version 5 -sdk "$(SDK)" $(PLATFORM) -O -whole-module-optimization -parse-as-library -module-cache-path .build/modules
UI = $(SWIFT) -import-objc-header Sources/Trackpad.h -framework AppKit -framework SwiftUI -framework Carbon -framework IOKit -framework Metal -framework QuartzCore -lc++ -Xlinker -dead_strip
APP = $(wildcard Sources/*.swift)
.PHONY: all build test qa clean test-gestures
all: build

.build:
	mkdir -p .build
.build/Trackpad.o: Sources/Trackpad.mm Sources/Trackpad.h | .build
	xcrun clang++ $(PLATFORM) -isysroot "$(SDK)" -std=c++20 -O2 -fblocks -fobjc-arc -c $< -o $@
.build/LaunchDock: $(APP) .build/Trackpad.o
	$(UI) $^ -o $@
.build/LaunchDock.icns: Resources/Icon.swift | .build
	xcrun swift -module-cache-path .build/modules Resources/Icon.swift .build/LaunchDock.iconset
	iconutil -c icns .build/LaunchDock.iconset -o $@
build: .build/LaunchDock .build/LaunchDock.icns
	./package.zsh

.build/LauncherChecks: Tests/LauncherChecks.swift Sources/Applications.swift Sources/Launcher.swift Sources/Clipboard.swift Sources/Pinch.swift Sources/LocalPaths.swift Sources/SystemGestures.swift | .build
	$(SWIFT) $^ -o $@
.build/PinchTests: Tests/PinchChecks.swift Sources/Pinch.swift Sources/TouchInteraction.swift .build/Trackpad.o | .build
	$(SWIFT) -import-objc-header Sources/Trackpad.h -framework AppKit -framework IOKit -framework QuartzCore -lc++ $^ -o $@
test-gestures: .build/PinchTests
	.build/PinchTests
test: .build/LauncherChecks .build/LaunchDock.icns test-gestures
	.build/LauncherChecks
.build/HardwareCheck: Tests/Hardware.swift .build/Trackpad.o
	$(UI) $^ -o $@
.build/ClipboardPanel: Tests/Panel.swift $(filter-out Sources/Main.swift,$(APP)) .build/Trackpad.o
	$(UI) $^ -o $@
qa: .build/ClipboardPanel
	.build/ClipboardPanel
clean:
	rm -rf .build
