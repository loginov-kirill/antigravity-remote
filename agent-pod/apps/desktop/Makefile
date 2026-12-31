# Pod desktop app: plain Swift sources compiled with swiftc. No Xcode project.
#
#   make app        build build/Agentwhistle.app (optimised, ad hoc signed)
#   make debug      same, with debug info and the web inspector enabled
#   make run        build and open the app
#   make test       build and run the unit tests of the logic that needs no window
#   make self-test  run the command-line connection check of the built app
#   make clean      remove build/

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

# The executable and module keep the old name: logs, tests and saved settings hang on it.
APP_NAME := Pod
# What Finder, Spotlight and the Dock show. The same word as ProductName.display.
BUNDLE_NAME := Agentwhistle
MIN_MACOS := 14.0
# arm64 by default. For a universal binary: make app ARCHS="arm64 x86_64"
ARCHS ?= arm64
CONFIG ?= release

BUILD := build
APP := $(BUILD)/$(BUNDLE_NAME).app
ICON := ../web/public/icon.svg
OBJECTS := $(BUILD)/$(CONFIG)
PLIST := $(APP)/Contents/Info.plist

# The checkout this Makefile lives in. It is written into the built bundle only, so the app can
# start the daemon. The bundle is not committed, and the plist template keeps a placeholder.
export POD_REPO_ROOT := $(shell cd "$(CURDIR)/../.." && pwd -P)
export POD_VERSION := $(shell /usr/bin/plutil -extract version raw -o - "$(POD_REPO_ROOT)/package.json" 2>/dev/null || echo 0.0.0)

SWIFTC := xcrun swiftc
CORE_SOURCES := $(sort $(wildcard Sources/Core/*.swift))
APP_SOURCES := $(sort $(wildcard Sources/App/*.swift))
TEST_SOURCES := $(sort $(wildcard Tests/*.swift))

ifeq ($(CONFIG),debug)
OPTIMIZATION := -Onone -g -D DEBUG
else
OPTIMIZATION := -O -whole-module-optimization
endif
SWIFTFLAGS := -swift-version 6 -module-name $(APP_NAME) $(OPTIMIZATION)

.PHONY: app debug run icons test self-test clean

app:
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(OBJECTS)"
	for arch in $(ARCHS); do \
		$(SWIFTC) $(SWIFTFLAGS) -target "$$arch-apple-macos$(MIN_MACOS)" \
			-o "$(OBJECTS)/$(APP_NAME)-$$arch" $(CORE_SOURCES) $(APP_SOURCES); \
	done
	lipo -create $(foreach arch,$(ARCHS),"$(OBJECTS)/$(APP_NAME)-$(arch)") -output "$(APP)/Contents/MacOS/$(APP_NAME)"
	$(SWIFTC) -O -o "$(BUILD)/make-icon" Tools/make-icon.swift
	"$(BUILD)/make-icon" "$(ICON)" "$(BUILD)/AppIcon.iconset"
	iconutil --convert icns --output "$(APP)/Contents/Resources/AppIcon.icns" "$(BUILD)/AppIcon.iconset"
	cp Info.template.plist "$(PLIST)"
	plutil -replace CFBundleShortVersionString -string "$$POD_VERSION" "$(PLIST)"
	plutil -replace CFBundleVersion -string "$$POD_VERSION" "$(PLIST)"
	plutil -replace PodRepoRoot -string "$$POD_REPO_ROOT" "$(PLIST)"
	plutil -lint "$(PLIST)" > /dev/null
	printf 'APPL????' > "$(APP)/Contents/PkgInfo"
	codesign --force --sign - --timestamp=none "$(APP)"
	@echo "Built $(APP) ($(CONFIG), $(ARCHS), version $$POD_VERSION)"

debug:
	$(MAKE) app CONFIG=debug

# Redraw every committed icon after a change to one of the two SVG files.
WATCH_APP := ../../../antigravity-watch
HUD_RESOURCES := ../../../antigravity-hud/resources
icons:
	mkdir -p "$(BUILD)"
	$(SWIFTC) -O -o "$(BUILD)/make-icon" Tools/make-icon.swift
	for size in 192 512; do "$(BUILD)/make-icon" --flat "$(ICON)" $$size "../web/public/icon-$$size.png"; done
	"$(BUILD)/make-icon" --flat "$(ICON)" 512 ../web/public/icon-maskable-512.png
	"$(BUILD)/make-icon" --flat "$(ICON)" 180 ../web/public/apple-touch-icon.png
	for target in AntigravityRemote AntigravityWatch; do \
		"$(BUILD)/make-icon" --flat "$(ICON)" 1024 "$(WATCH_APP)/$$target/Assets.xcassets/AppIcon.appiconset/AppIcon.png"; \
	done
	"$(BUILD)/make-icon" --rounded "$(ICON)" 1024 ../../../site/assets/app-icon.png
	cp ../../../site/assets/app-icon.png ../../../docs/assets/app-icon.png
	"$(BUILD)/make-icon" "$(HUD_RESOURCES)/AppIcon.svg" "$(BUILD)/HudIcon.iconset"
	iconutil --convert icns --output "$(HUD_RESOURCES)/AppIcon.icns" "$(BUILD)/HudIcon.iconset"

run: app
	open "$(APP)"

test:
	mkdir -p "$(BUILD)/test"
	$(SWIFTC) -swift-version 6 -module-name PodTests -Onone -g \
		-target "$$(uname -m)-apple-macos$(MIN_MACOS)" \
		-o "$(BUILD)/test/pod-tests" $(CORE_SOURCES) $(TEST_SOURCES)
	"$(BUILD)/test/pod-tests"

# Needs a running daemon. Set POD_PORT and POD_HOME to point at a test instance.
self-test:
	"$(APP)/Contents/MacOS/$(APP_NAME)" --self-test

clean:
	rm -rf "$(BUILD)"
