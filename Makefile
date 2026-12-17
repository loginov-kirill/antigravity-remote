.PHONY: all mac ios-sim ios-device watch-sim clean install-mac restart-mac test-cloud-sync doctor test-doctor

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

test-cloud-sync:
	bash -n cloud-sync/sync_agents.sh
	python3 -m unittest discover -v -s cloud-sync/tests

doctor:
	/usr/bin/python3 harness_doctor.py

test-doctor:
	/usr/bin/python3 -m unittest discover -s tests -p "test_*.py" -v
