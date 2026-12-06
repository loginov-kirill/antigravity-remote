.PHONY: all mac ios watch clean install-mac

all: mac

mac:
	$(MAKE) -C antigravity-hud

install-mac:
	$(MAKE) -C antigravity-hud install

clean:
	$(MAKE) -C antigravity-hud clean
	rm -rf antigravity-watch/build
