# Headless Linux Bridge (`cloud-hetzner/`)

Run the official Antigravity CLI (`agy`) on your own Ubuntu 24.04 server and let the unmodified iPhone and Watch apps talk to it while your Mac is asleep or powered off. The bridge serves the same REST and SSE protocol as the notch app (`AntigravityHUD`) on the Mac, and it can drive Claude Code on the server too.

It is optional. Without it the suite works the same, the phone just waits for the Mac.

The folder is named after the first provider it ran on. Nothing in it is specific to Hetzner: any Ubuntu 24.04 VPS will do.

---

## 1. What is in here

| File | Role |
| :--- | :--- |
| `agy_linux_bridge.py` | The bridge server: REST, SSE, sessions, voice, uploads. Listens on `127.0.0.1:17389`. |
| `agy_bridge_crypto.py` | AES-256-GCM pairing and rendezvous beacon, compatible with the phone app. |
| `agy_bridge_web.py` | The web dashboard served at `/`. |
| `Caddyfile` | HTTPS and bearer auth at the edge, unbuffered SSE. |
| `Dockerfile`, `docker-compose.yml` | The same thing in containers. |
| `bootstrap_hetzner_ubuntu.sh` | One-shot setup of a fresh server. |
| `systemd/` | `agy-keyring-unlock.service` and `agy-linux-bridge.service`. |
| `.env.example` | Settings template. |

```text
  iPhone, Apple Watch, widgets, Share Extension
                     |
      HTTPS (Caddy :443, bearer auth, unbuffered SSE)
                     v
       agy_linux_bridge.py (127.0.0.1:17389)
                     |
        official `agy` CLI, optional `claude` CLI
```

---

## 2. Quick start on a fresh server

Copy this folder to the server and run the bootstrap as root:

```bash
scp -r cloud-hetzner root@<SERVER_IPV4>:/root/cloud-hetzner
ssh root@<SERVER_IPV4> "bash /root/cloud-hetzner/bootstrap_hetzner_ubuntu.sh --domain agy.example.com"
```

Without `--domain` it uses `<SERVER_IPV4>.sslip.io`, which gets a real certificate too. The script is meant for a new machine: it resets the UFW rules and writes `/etc/antigravity-cloud/cloud.env` and `/etc/caddy/Caddyfile`.

Then sign in to Antigravity once:

```bash
ssh root@<SERVER_IPV4> "sudo -iu agy bash -lc '
  export XDG_RUNTIME_DIR=/run/user/\$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$(id -u)/bus
  printf \"\" | gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1 || true
  agy login --no-browser
'"
```

The pairing token is `BRIDGE_AUTH_TOKEN` in `/etc/antigravity-cloud/cloud.env`. Treat it like a password.

With Docker instead: put your settings into `cloud.env` next to `docker-compose.yml`, then run `docker compose up -d --build`.

---

## 3. Optional dashboard settings

Set these in `/etc/antigravity-cloud/cloud.env` when the bridge sits next to other dashboards of yours, then restart `agy-linux-bridge`:

| Variable | Effect |
| :--- | :--- |
| `BRIDGE_HQ_URL` | Adds "HQ" links that lead to your main dashboard, for example `https://hq.example.com`. |
| `BRIDGE_WEB_LABEL` | Host label at the bottom of the sidebar. |
| `BRIDGE_DOCK_HOST_SUFFIX` | On hostnames with this suffix, for example `.example.com`, the page also loads `/__hq_dock.js` from the same host. Your reverse proxy has to serve that file. |

---

## 4. Tests

```bash
bash -n cloud-hetzner/bootstrap_hetzner_ubuntu.sh
python3 -m unittest discover -s cloud-hetzner/tests
```
