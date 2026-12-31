XCODE_APP := $(firstword $(wildcard /Applications/Xcode*.app))
ifneq ($(XCODE_APP),)
SWIFTC := $(XCODE_APP)/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc
SDK_PATH := $(XCODE_APP)/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
SDK_FLAG := -sdk $(SDK_PATH)
else
SWIFTC := swiftc
SDK_FLAG :=
endif

SWIFT_FLAGS = -O -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 $(SDK_FLAG)
FRAMEWORKS = -framework Cocoa -framework Carbon -framework SwiftUI -framework Network -framework AVFoundation -framework CoreAudio -framework AudioToolbox -framework CoreML -framework ApplicationServices -framework Speech -framework CoreImage -framework CryptoKit -framework Security -framework IOKit -framework ScreenCaptureKit -lsqlite3 -lz

BIN_DIR = bin
APP_BUNDLE = $(BIN_DIR)/AntigravityHUD.app
APP_MACOS = $(APP_BUNDLE)/Contents/MacOS
APP_RESOURCES = $(APP_BUNDLE)/Contents/Resources
TARGET = $(APP_MACOS)/AntigravityHUD
SRCS = $(wildcard src/*.swift)

# Pure-logic test runner. It compiles only the sources under test plus the test files, so it
# builds in seconds, needs no Xcode project and no network, and never links the UI or SQLite.
TEST_SRCS = $(wildcard tests/*.swift)
TEST_UNDER_TEST = src/DerivationCore.swift src/AssistantTurn.swift src/DesktopLabelScript.swift src/PairingPage.swift src/ProductName.swift src/BridgeRequestGuard.swift src/PodLinkCore.swift src/PodSessionCore.swift src/ClaudeSessionSupervisor.swift src/ChromeWindowList.swift src/PageEditCore.swift
TEST_BIN = $(BIN_DIR)/agy-logic-tests
# No -O: the suite is about behaviour, and -Onone keeps the compile under a few seconds.
TEST_FLAGS = -swift-version 5 -target arm64-apple-macosx14.0 $(SDK_FLAG)

all: $(TARGET)

$(TARGET): $(SRCS) Info.plist $(wildcard resources/*)
	@mkdir -p $(APP_MACOS) $(APP_RESOURCES)
	SDKROOT= $(SWIFTC) $(SWIFT_FLAGS) $(FRAMEWORKS) $(SRCS) -o $(TARGET)
	@cp Info.plist $(APP_BUNDLE)/Contents/Info.plist
	@if [ -f "resources/AppIcon.icns" ]; then \
		cp "resources/AppIcon.icns" "$(APP_RESOURCES)/AppIcon.icns"; \
	fi
	@if [ -f "resources/local_voice_daemon.py" ]; then \
		cp "resources/local_voice_daemon.py" "$(APP_RESOURCES)/local_voice_daemon.py"; \
		chmod +x "$(APP_RESOURCES)/local_voice_daemon.py"; \
	fi
	@SIGN_HASH=$$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development:/ {print $$2; exit}'); \
	if [ -n "$$SIGN_HASH" ]; then \
		codesign --force --deep --sign "$$SIGN_HASH" $(APP_BUNDLE); \
	else \
		codesign --force --deep --sign - -r='designated => identifier "com.solotounicorn.AntigravityHUD"' $(APP_BUNDLE); \
	fi
	@ln -sf AntigravityHUD.app/Contents/MacOS/AntigravityHUD $(BIN_DIR)/AntigravityHUD

$(TEST_BIN): $(TEST_UNDER_TEST) $(TEST_SRCS)
	@mkdir -p $(BIN_DIR)
	SDKROOT= $(SWIFTC) $(TEST_FLAGS) $(TEST_UNDER_TEST) $(TEST_SRCS) -o $(TEST_BIN)

test: $(TEST_BIN)
	@AGY_TEST_FIXTURES="$(CURDIR)/tests/fixtures" $(TEST_BIN)

# Manual tool, not part of `make test`: it spawns a real `claude` session to prove the
# supervisor survives its parent. Lives under tools/ so the logic suite glob ignores it.
SESSION_HARNESS_BIN = $(BIN_DIR)/agy-session-harness

$(SESSION_HARNESS_BIN): src/ClaudeSessionSupervisor.swift tools/session_supervisor_harness.swift
	@mkdir -p $(BIN_DIR)
	SDKROOT= $(SWIFTC) $(TEST_FLAGS) -framework Foundation \
		src/ClaudeSessionSupervisor.swift tools/session_supervisor_harness.swift -o $(SESSION_HARNESS_BIN)

session-harness: $(SESSION_HARNESS_BIN)

# Not part of `make test`: starts a second Pod daemon with its own home and port, needs `npm ci` in
# agent-pod. The harness runs inside a bundle so that App Transport Security applies as in the HUD.
POD_HARNESS_APP = $(BIN_DIR)/PodForwardHarness.app
POD_HARNESS_BIN = $(POD_HARNESS_APP)/Contents/MacOS/AntigravityHUD
POD_HARNESS_SRCS = src/DerivationCore.swift src/ClaudeSessionSupervisor.swift src/PodLink.swift src/PodLinkCore.swift src/PodSessionCore.swift src/PodLive.swift tests/TestHarness.swift tools/pod_forward_harness.swift

$(POD_HARNESS_BIN): $(POD_HARNESS_SRCS) Info.plist
	@mkdir -p $(dir $(POD_HARNESS_BIN))
	@cp Info.plist $(POD_HARNESS_APP)/Contents/Info.plist
	@/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.antigravity.pod-forward-harness" $(POD_HARNESS_APP)/Contents/Info.plist
	SDKROOT= $(SWIFTC) $(TEST_FLAGS) -parse-as-library -framework Cocoa $(POD_HARNESS_SRCS) -o $(POD_HARNESS_BIN)

pod-e2e: $(POD_HARNESS_BIN)
	node tools/pod_forward_e2e.mjs $(POD_HARNESS_BIN)
	node tools/pod_forward_e2e.mjs $(POD_HARNESS_BIN) -forwardClaudeChatsToPodV1 "<false/>"

run: $(TARGET)
	@pkill -x AntigravityHUD 2>/dev/null || true
	@if launchctl print gui/$$(id -u)/com.solotounicorn.AntigravityHUD >/dev/null 2>&1; then \
		launchctl kickstart -k gui/$$(id -u)/com.solotounicorn.AntigravityHUD; \
	else \
		sleep 0.2; \
		open $(APP_BUNDLE); \
	fi

clean:
	rm -rf $(BIN_DIR)

install: $(TARGET)
	@mkdir -p /Applications
	rm -rf /Applications/AntigravityHUD.app
	cp -R $(APP_BUNDLE) /Applications/

restart: install
	@# Claude Code sessions are spawned detached by ClaudeSessionSupervisor: own session group
	@# (POSIX_SPAWN_SETSID), stdin on an O_RDWR FIFO and stdout on an append-only file, so they
	@# keep running and keep writing their transcript across a HUD restart, and the fresh HUD
	@# reattaches them on launch. A session still parented to this HUD comes from a build made
	@# before the supervisor and would die with it, so those still block the restart unless FORCE=1.
	@# `pgrep`/`pkill` see nothing from a sandboxed agent shell, so discover the HUD with `ps`.
	@hud_pid=$$(ps -ax -o pid=,command= | awk '/Antigravity[H]UD\.app\/Contents\/MacOS\/AntigravityHUD/ {print $$1; exit}'); \
	if [ -n "$$hud_pid" ] && [ "$(FORCE)" != "1" ]; then \
		attached=$$(ps -ax -o ppid=,command= | awk -v hud="$$hud_pid" '$$1 == hud && /\.local\/bin\/[c]laude/' | wc -l | tr -d ' '); \
		if [ "$$attached" != "0" ]; then \
			echo "restart: $$attached Claude Code session(s) still hang off this notch app process (pre-supervisor build)."; \
			echo "restart: restarting now would kill them mid-turn. Wait for them or run: make restart FORCE=1"; \
			exit 1; \
		fi; \
	fi
	@detached=$$(ps -ax -o ppid=,command= | awk '$$1 == 1 && /\.local\/bin\/[c]laude .*--input-format stream-json/' | wc -l | tr -d ' '); \
	if [ "$$detached" != "0" ]; then \
		echo "restart: $$detached supervised Claude Code session(s) keep running and get reattached on launch."; \
	fi
	@hud_pid=$$(ps -ax -o pid=,command= | awk '/Antigravity[H]UD\.app\/Contents\/MacOS\/AntigravityHUD/ {print $$1; exit}'); \
	if [ -n "$$hud_pid" ]; then kill "$$hud_pid" 2>/dev/null || true; fi
	@if launchctl print gui/$$(id -u)/com.solotounicorn.AntigravityHUD >/dev/null 2>&1; then \
		launchctl kickstart -k gui/$$(id -u)/com.solotounicorn.AntigravityHUD; \
	else \
		sleep 0.2; \
		open /Applications/AntigravityHUD.app; \
	fi

.PHONY: all test session-harness pod-e2e run clean install restart
