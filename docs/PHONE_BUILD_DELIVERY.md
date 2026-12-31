# Shipping a Build to the iPhone: Cable, Wi-Fi, or Anywhere

Three transports can carry a Release build of `AntigravityRemote` to the
physical iPhone. They are not interchangeable, and only one of them works from
another country. `./scripts/agy-phone-install.sh status` prints which tier is
live right now and what is blocking the others.

## Tier 1: USB cable (always available)

`xcrun devicectl device install app` over Apple's wired CoreDevice tunnel. The
Mac sees the phone as an `ncm-*` peer in `remotectl list` and
`connectionProperties.transportType` reads `wired`. Nothing to configure, and it
is the only tier that works while the phone is locked, asleep, or off Wi-Fi.

## Tier 2: Wi-Fi on the same network

Same `devicectl` command, same CoreDevice stack, different discovery path. The
Mac finds the phone through the Bonjour service `_remotepairing._tcp` on a local
interface and opens a `RemoteXPC` tunnel to its link-local IPv6 address.

Two conditions, both easy to miss:

1. **Network pairing has to be enabled once.** Xcode, Window, Devices and
   Simulators, select the phone, tick **Connect via network** while the cable is
   plugged in. Until that happens the phone advertises `_remotepairing._tcp`
   only on the USB interfaces (`anri0`, `en9`), never on `en0`. The status
   command reports exactly this as `_remotepairing._tcp: no, cable interfaces
   only`.
2. **The phone has to be awake and unlocked.** iOS withdraws the Bonjour
   advertisement when the screen locks, so a waiter that polls for the device
   can sit for hours and then install the second the phone is picked up.

Also note that AP client isolation on a guest or hotel Wi-Fi kills this tier
outright: no multicast means no discovery, even with everything paired.

## Tier 3: OTA over the internet (Tailscale)

Tailscale does **not** rescue tiers 1 and 2. CoreDevice discovers devices only
via mDNS on local interfaces and tunnels over link-local IPv6, and a WireGuard
overlay carries neither. Pointing `devicectl` at a tailnet name fails with
`com.apple.dt.CoreDeviceError error 1000, The specified device was not found`.

The transport that does work from any network is Apple's own over-the-air
install: a development-signed `.ipa` plus an `itms-services` manifest, both
fetched by the phone over publicly trusted HTTPS. `agy-phone-install.sh ota`
builds that bundle, asks Tailscale for the real Let's Encrypt certificate issued
for this Mac's tailnet name, and serves the three files from the Mac itself
(`scripts/agy_ota_server.py`). The phone pulls the bytes straight over
WireGuard, so nothing crosses a cloud hop and nothing is uploaded to the Hetzner
box.

One prerequisite: **HTTPS certificates must be enabled for the tailnet** at
`https://login.tailscale.com/admin/dns`. iOS rejects an `itms-services` manifest
served from a self-signed origin, and `tailscale cert` refuses to issue until
the toggle is on. `status` reports `tailscale HTTPS: off` until then.

## TestFlight: the default, and the only path that carries the Watch app

`make phone-testflight` archives the committed HEAD and uploads it with the
account signed in to Xcode. Internal testers get every build, and with
**Automatic Updates** on in the TestFlight app the phone installs it by itself.

Tiers 1 to 3 are development-signed, so the Watch app inside them only installs
on a watch that is registered in the development profile. When it is not, a
direct install can take the Watch app and its widget away. Use those tiers for
debugging on the phone, then ship through TestFlight.

- **The build number is chosen by Xcode** at upload time, the next free one.
- **"Upload succeeded" is not the verdict.** Apple processes the build
  afterwards and can still reject it. Read the final state on the TestFlight
  page in App Store Connect.
- **App Intent titles and descriptions must not name an Apple device** (error
  90626). The command checks this before it builds.

## Pinning, and why it matters

Every session in this checkout builds into the same DerivedData folder. A
deferred install, "install it when the phone shows up", would otherwise ship
whatever landed in that folder in the meantime, which has already happened once
and carried another session's uncommitted work under an unchanged build number.
`agy-phone-install.sh build` therefore copies the `.app` into
`antigravity-watch/build/phone-pins/<utc>-v<version>-b<build>/` and writes a
`PIN.txt` recording the version, the build number, the git HEAD, and whether the
tree was dirty. `install`, `watch` and `ota` all operate on a pin, never on
DerivedData.

## Commands

| Command | What it does |
| --- | --- |
| `make phone-status` | What each tier can do right now, and what is blocking the rest |
| `make phone-testflight` | Archive the committed HEAD and upload it to TestFlight, Watch app included |
| `make phone-ship` | Build, pin, install over the live transport, otherwise wait for the phone |
| `make phone-watch` | Poll for the phone and install the latest pin the moment it appears |
| `make phone-ota` | Package the latest pin and serve the install link over Tailscale HTTPS |
| `./scripts/agy-phone-install.sh ota-stop` | Stop the OTA server |
