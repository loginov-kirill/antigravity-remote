.PHONY: all mac ios-sim ios-device watch-sim clean install-mac restart-mac test-python test-swift test-apps test-page-editor doctor test-doctor release audit-day phone-status phone-ship phone-watch phone-ota phone-testflight pod pod-install pod-build pod-pair pod-test pod-app pod-install-app

XCODE_APP := $(firstword $(wildcard /Applications/Xcode*.app))
ifneq ($(XCODE_APP),)
XCODEBUILD := DEVELOPER_DIR="$(XCODE_APP)/Contents/Developer" xcodebuild
else
XCODEBUILD := xcodebuild
endif

XCCONFIG_FLAG := $(if $(wildcard antigravity-watch/LocalSigning.xcconfig),-xcconfig antigravity-watch/LocalSigning.xcconfig,)

all: mac

mac:
	$(MAKE) -C antigravity-hud

install-mac:
	$(MAKE) -C antigravity-hud install

restart-mac:
	$(MAKE) -C antigravity-hud restart

ios-sim:
	$(XCODEBUILD) \
		-project antigravity-watch/AntigravityWatch.xcodeproj \
		-scheme AntigravityRemote \
		-destination 'generic/platform=iOS Simulator' \
		CODE_SIGNING_ALLOWED=NO \
		build

watch-sim:
	$(XCODEBUILD) \
		-project antigravity-watch/AntigravityWatch.xcodeproj \
		-scheme AntigravityWatch \
		-destination 'generic/platform=watchOS Simulator' \
		CODE_SIGNING_ALLOWED=NO \
		build

ios-device:
	$(XCODEBUILD) \
		-project antigravity-watch/AntigravityWatch.xcodeproj \
		-scheme AntigravityRemote \
		-configuration Release \
		-destination 'generic/platform=iOS' \
		$(XCCONFIG_FLAG) \
		-allowProvisioningUpdates \
		build

clean:
	$(MAKE) -C antigravity-hud clean
	rm -rf antigravity-watch/build

# The macOS CI job's first step: the pure derivation logic behind the recorded regressions
# (transcript parsing, status derivation, TL;DR extraction, LWW sync, feed composition).
test-swift:
	$(MAKE) -C antigravity-hud test

# The same kind of runner for the iPhone and Watch apps: plain swiftc, no Xcode test target, seconds.
# Everything in Shared/Logic may import Foundation and CryptoKit only. To add a suite, drop
# Tests/<Name>Tests.swift in and add one line to Tests/main.swift.
APP_TEST_DIR := antigravity-watch
APP_TEST_SRCS = $(wildcard $(APP_TEST_DIR)/Shared/Logic/*.swift) $(APP_TEST_DIR)/AntigravityWatch/Models.swift $(wildcard $(APP_TEST_DIR)/Tests/*.swift)
APP_TEST_BIN := $(APP_TEST_DIR)/build/agy-app-logic-tests
ifneq ($(XCODE_APP),)
APP_TEST_SWIFTC := $(XCODE_APP)/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc -sdk $(XCODE_APP)/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
else
APP_TEST_SWIFTC := swiftc
endif

$(APP_TEST_BIN): $(APP_TEST_SRCS)
	@mkdir -p $(dir $@)
	SDKROOT= $(APP_TEST_SWIFTC) -swift-version 5 -target arm64-apple-macosx14.0 $(APP_TEST_SRCS) -o $@

# The signature vectors live with the HUD suite, both sides have to agree on them.
test-apps: $(APP_TEST_BIN)
	@AGY_TEST_FIXTURES="$(CURDIR)/antigravity-hud/tests/fixtures" $(APP_TEST_BIN)

# The Safari page editor: geometry, dictation and the message for the code agent. Needs only node.
test-page-editor:
	node --test antigravity-watch/Tests/PageEditor/*.test.mjs

# Everything the ubuntu CI job runs, so a local pass means the same thing.
test-python:
	for f in $$(git ls-files '*.sh'); do bash -n "$$f"; done
	python3 -m unittest discover -s tests -p "test_*.py"
	python3 -m unittest discover -s cloud-hetzner/tests

# Bump MARKETING_VERSION, CURRENT_PROJECT_VERSION and every Info.plist in one
# go, and turn the CHANGELOG's Unreleased section into a dated release.
# Defaults to a dry run that prints the diff; add CONFIRM=1 to write.
# See docs/RELEASING.md.
release:
	@test -n "$(VERSION)" || { echo "usage: make release VERSION=1.1.0 [CONFIRM=1]"; exit 1; }
	CONFIRM="$(CONFIRM)" ALLOW_INCONSISTENT="$(ALLOW_INCONSISTENT)" BUILD="$(BUILD)" \
		./scripts/agy-release.sh "$(VERSION)"

doctor:
	/usr/bin/python3 harness_doctor.py

# Who edited what today, what got overwritten, and which commit swallowed whose
# work. Defaults to today, `make audit-day DAY=2026-12-30` for another day, and
# `make audit-day AUDIT_ARGS=--json` for the machine readable form. Exits
# non-zero when something needs a look, so it can be scheduled.
DAY ?= today
audit-day:
	python3 scripts/agy_edit_audit.py --day $(DAY) $(AUDIT_ARGS)

test-doctor:
	/usr/bin/python3 -m unittest discover -s tests -p "test_*.py" -v

# Ship a Release build to the iPhone over whichever transport is alive: USB,
# Wi-Fi via CoreDevice, or over the internet with an OTA manifest on the Mac's
# Tailscale HTTPS name. `phone-status` explains what each tier can do right now.
phone-status:
	./scripts/agy-phone-install.sh status

phone-ship:
	./scripts/agy-phone-install.sh ship

phone-watch:
	./scripts/agy-phone-install.sh watch

phone-ota:
	./scripts/agy-phone-install.sh ota

# The default way to ship: carries the Watch app, and the phone updates itself.
phone-testflight:
	./scripts/agy-phone-install.sh testflight

# The web cockpit in agent-pod/: one window that runs Claude Code sessions
# through the Agent SDK and drives Antigravity conversations in the desktop
# app, on this Mac and on the phone over Tailscale. POD_PORT and POD_HOME pick
# the instance, so a second one can run next to the one already serving your
# live sessions. See agent-pod/README.md.
POD_PORT ?= 7717
POD_HOME ?= $(HOME)/.agent-pod

pod-install:
	cd agent-pod && npm install

pod-build:
	cd agent-pod && npm run build

# Build the web app, then serve it and the API on POD_PORT.
pod: pod-build
	cd agent-pod && POD_HOME="$(POD_HOME)" POD_PORT="$(POD_PORT)" npm start

# Print the pairing links for a running instance. The link carries a secret
# token, treat it like a password.
pod-pair:
	cd agent-pod && POD_HOME="$(POD_HOME)" POD_PORT="$(POD_PORT)" node apps/server/bin/pod.mjs pair

pod-test:
	cd agent-pod && npm run typecheck
	cd agent-pod && POD_HOME="$(TMPDIR)pod-test-home" npm test

# The native Mac shell around the cockpit.
pod-app:
	$(MAKE) -C agent-pod/apps/desktop app

# Put the built shell in /Applications, over an older copy. Quit a running Pod
# first: the app stops the daemon it started, and a session started from Pod
# runs as a child of that daemon.
pod-install-app: pod-app
	rm -rf /Applications/Pod.app /Applications/Agentwhistle.app
	cp -R agent-pod/apps/desktop/build/Agentwhistle.app /Applications/Agentwhistle.app
	@echo "Installed /Applications/Agentwhistle.app (daemon from $(CURDIR)/agent-pod)"
