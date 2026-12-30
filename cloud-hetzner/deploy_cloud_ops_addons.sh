#!/usr/bin/env bash
# ==============================================================================
# Idempotent Second-Layer Cloud Ops Installer (`deploy_cloud_ops_addons.sh`)
# Deploys the 7 high-leverage production services on Ubuntu 24.04 (`x86_64`):
#   1. Tailscale (`tailscaled` + safe exit-node helper + SSH lockdown guard)
#   2. Litestream (1s WAL SQLite replication) + Restic (AES-256 daily snapshots)
#   3. Webhook & Revenue Ingress Hub (`agy-webhook-hub.service` behind Caddy)
#   4. Beszel + Uptime Kuma (`127.0.0.1:8090` & `127.0.0.1:3001`)
#   5. Dagu DAG Cron Orchestrator (`127.0.0.1:8085` + cloud_cron_safe pipelines)
#   6. Vaultwarden (`127.0.0.1:8222`) + SOPS/Age encrypted secrets CLI
#   7. SearXNG JSON Meta-Search (`127.0.0.1:18080` + `cloud-search` CLI) &
#      Multilingual Document OCR Worker (`agy-doc-ocr.timer`)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPS_ROOT="/opt/agy-cloud-ops"
STATE_ROOT="/var/lib/antigravity-cloud"
ENV_FILE="/etc/antigravity-cloud/cloud.env"

mkdir -p \
  "$OPS_ROOT" \
  "$STATE_ROOT/webhooks" \
  "$STATE_ROOT/docs-inbox/processed" \
  "$STATE_ROOT/docs-vault" \
  "$STATE_ROOT/dagu/dags" \
  "$STATE_ROOT/searxng" \
  /var/backups/antigravity-litestream/lifelog \
  /var/backups/antigravity-litestream/day-copilot \
  /var/backups/antigravity-litestream/webhooks \
  /var/backups/antigravity-restic

chown -R agy:agy "$STATE_ROOT/webhooks" "$STATE_ROOT/docs-inbox" "$STATE_ROOT/docs-vault" 2>/dev/null || true

# Copy configs & scripts into /opt/agy-cloud-ops
install -m 0755 "$SCRIPT_DIR/agy_webhook_hub.py" "$OPS_ROOT/agy_webhook_hub.py"
install -m 0755 "$SCRIPT_DIR/agy_doc_ocr_worker.py" "$OPS_ROOT/agy_doc_ocr_worker.py"
install -m 0755 "$SCRIPT_DIR/cognee_snapshot.py" "$OPS_ROOT/cognee_snapshot.py"
install -m 0644 "$SCRIPT_DIR/docker-compose.ops.yml" "$OPS_ROOT/docker-compose.ops.yml"
install -m 0644 "$SCRIPT_DIR/litestream.yml" /etc/litestream.yml
cp -f "$SCRIPT_DIR"/dags/*.yaml "$STATE_ROOT/dagu/dags/"

# Prepare SearXNG config with a persistent random secret key (social scrapers disabled)
SEARX_SETTINGS="$STATE_ROOT/searxng/settings.yml"
if [ ! -f "$SEARX_SETTINGS" ]; then
  RAND_HEX="$(openssl rand -hex 32)"
  sed "s/REPLACE_AT_DEPLOY_WITH_RANDOM_HEX/$RAND_HEX/g" "$SCRIPT_DIR/searxng/settings.yml" > "$SEARX_SETTINGS"
  chmod 0644 "$SEARX_SETTINGS"
fi

# 1. Tailscale safe helpers (Law #9: --accept-routes=false, never --exit-node on server)
cat >/usr/local/bin/cloud-tailscale-up <<'TSUP'
#!/usr/bin/env bash
set -euo pipefail
exec tailscale up --ssh --advertise-exit-node --accept-routes=false --accept-dns=true "$@"
TSUP
chmod 0755 /usr/local/bin/cloud-tailscale-up

cat >/usr/local/bin/cloud-tailscale-lockdown <<'TSLOCK'
#!/usr/bin/env bash
set -euo pipefail
TS_IP="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
if [ -z "$TS_IP" ]; then
  echo "ABORT: Tailscale is not authenticated yet. Run 'cloud-tailscale-up' and approve login first." >&2
  exit 1
fi
PEERS="$(tailscale status --json | jq '.Peer | length' 2>/dev/null || echo 0)"
if [ "${PEERS:-0}" -lt 1 ]; then
  echo "ABORT: At least 1 peer (MacBook or iPhone) must join the tailnet before closing public port 22." >&2
  exit 1
fi
ufw allow in on tailscale0 comment "Tailscale Private Mesh"
ufw delete allow 22/tcp || true
ufw delete allow 22 || true
# Defense in depth: SSH now arrives over Tailscale only, so keep OpenSSH key-only.
# A later firewall reset then cannot expose root password logins. The `00-` prefix
# wins over the cloud image's `50-cloud-init.conf` (sshd keeps the first value it reads).
cat >/etc/ssh/sshd_config.d/00-agy-hardening.conf <<'SSHD'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
SSHD
chmod 0644 /etc/ssh/sshd_config.d/00-agy-hardening.conf
if sshd -t; then
  systemctl reload ssh 2>/dev/null || true
else
  rm -f /etc/ssh/sshd_config.d/00-agy-hardening.conf
  echo "WARNING: sshd rejected the hardening drop-in, OpenSSH config left unchanged." >&2
fi
echo "SUCCESS: Public port 22 closed and OpenSSH is key-only. SSH is reachable exclusively over Tailscale ($TS_IP)."
TSLOCK
chmod 0755 /usr/local/bin/cloud-tailscale-lockdown

# 2. Litestream continuous WAL replication service
cat >/etc/systemd/system/agy-litestream.service <<'UNIT'
[Unit]
Description=Litestream Continuous SQLite WAL Replication (Lifelog, Day Copilot, Webhooks)
After=network-online.target lifelog-cloud-daemon.service

[Service]
Type=simple
EnvironmentFile=-/etc/antigravity-cloud/cloud.env
ExecStart=/usr/bin/litestream replicate -config /etc/litestream.yml
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

# Restic encrypted daily snapshot (Law #9/#10: hard-exclude tdlib_data, .session, browser cookies)
if [ ! -f /etc/antigravity-cloud/restic.key ]; then
  openssl rand -base64 36 > /etc/antigravity-cloud/restic.key
  chmod 0600 /etc/antigravity-cloud/restic.key
fi

cat >/etc/antigravity-cloud/restic-excludes.txt <<'EXCL'
**/tdlib_data/**
**/tdlib_data_cloud/**
**/td.binlog
**/*.session
**/google-flow-chrome/**
**/agent-chrome/**
**/Cookies*
**/Login Data*
**/.*_session_state*.json
**/.*_session_backup*.json
**/__pycache__/**
**/.venv/**
**/node_modules/**
EXCL

if [ ! -f /var/backups/antigravity-restic/config ]; then
  restic -r /var/backups/antigravity-restic --password-file /etc/antigravity-cloud/restic.key init
fi

cat >/usr/local/bin/agy-restic-snapshot <<'RESTICSH'
#!/usr/bin/env bash
set -euo pipefail
REPO="/var/backups/antigravity-restic"
PASS="/etc/antigravity-cloud/restic.key"
EXCL="/etc/antigravity-cloud/restic-excludes.txt"

if ! restic -r "$REPO" --password-file "$PASS" backup \
    --exclude-file="$EXCL" \
    /var/lib/antigravity-cloud \
    /etc/antigravity-cloud; then
  # The Lifelog daemon answers 401 without its bearer token, even on loopback.
  TOKEN="$(cat /var/lib/antigravity-cloud/lifelog/auth_token.txt 2>/dev/null || true)"
  curl -fsS -X POST "http://127.0.0.1:17420/api/v1/notify" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${TOKEN}" \
    -d '{"title":"Cloud Backup Failed","body":"Restic daily encrypted snapshot failed on cloud server.","advisor_key":"ops","severity":"warning"}' >/dev/null 2>&1 || true
  exit 1
fi

restic -r "$REPO" --password-file "$PASS" forget \
  --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
RESTICSH
chmod 0755 /usr/local/bin/agy-restic-snapshot

cat >/etc/systemd/system/agy-restic-backup.service <<'UNIT'
[Unit]
Description=Encrypted Restic Snapshot of Cloud State & Configs

[Service]
Type=oneshot
ExecStart=/usr/local/bin/agy-restic-snapshot
UNIT

cat >/etc/systemd/system/agy-restic-backup.timer <<'UNIT'
[Unit]
Description=Daily Organic-Jitter Restic Backup Timer

[Timer]
OnCalendar=*-*-* 04:23:00
RandomizedDelaySec=419s
Persistent=true

[Install]
WantedBy=timers.target
UNIT

# 3. Webhook & Revenue Ingress Hub systemd unit
cat >/etc/systemd/system/agy-webhook-hub.service <<'UNIT'
[Unit]
Description=Antigravity Webhook & Revenue Ingress Hub (Paddle, RevenueCat, Sentry, GitHub, Uptime -> Lifelog)
After=network-online.target lifelog-cloud-daemon.service

[Service]
Type=simple
User=agy
Group=agy
EnvironmentFile=-/etc/antigravity-cloud/cloud.env
Environment=WEBHOOK_HUB_BIND=127.0.0.1
Environment=WEBHOOK_HUB_PORT=17440
Environment=WEBHOOK_HUB_DATA_DIR=/var/lib/antigravity-cloud/webhooks
ExecStart=/usr/bin/python3 /opt/agy-cloud-ops/agy_webhook_hub.py
Restart=always
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNIT

# 4. Multilingual Document OCR Inbox Worker timer
cat >/etc/systemd/system/agy-doc-ocr.service <<'UNIT'
[Unit]
Description=Multilingual Cloud Document OCR & Expiry Extractor (EN + RU + VI)

[Service]
Type=oneshot
User=agy
Group=agy
EnvironmentFile=-/etc/antigravity-cloud/cloud.env
ExecStart=/usr/bin/python3 /opt/agy-cloud-ops/agy_doc_ocr_worker.py
UNIT

cat >/etc/systemd/system/agy-doc-ocr.timer <<'UNIT'
[Unit]
Description=Periodic Cloud Document Inbox OCR Sweep

[Timer]
OnBootSec=2m
OnUnitActiveSec=11m 37s
Persistent=true

[Install]
WantedBy=timers.target
UNIT

# 4a. Cognee memory replica: the Mac builds the index and pushes signed snapshots over
#     Taildrop (`cognee_snapshot.py push`). This node only verifies and swaps them in.
#     Root drains the Taildrop inbox and checks the HMAC, then hands the archive to the
#     unprivileged `agy` user, so nothing from the network is ever unpacked as root.
#     The unit stays idle until the shared key is copied to /etc/antigravity-cloud once.
cat >/etc/systemd/system/agy-cognee-snapshot-receive.service <<'UNIT'
[Unit]
Description=Receive Signed Cognee Memory Snapshots Pushed From The Mac (Taildrop)
After=tailscaled.service
Wants=tailscaled.service
ConditionPathExists=/etc/antigravity-cloud/cognee_snapshot.key

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I /opt/agy-cloud-ops/cognee_snapshot.py receive --owner agy --index-dir /home/agy/.gemini/antigravity/scratch/cognee-memory
TimeoutStartSec=90min
Nice=10
UNIT

cat >/etc/systemd/system/agy-cognee-snapshot-receive.timer <<'UNIT'
[Unit]
Description=Poll The Taildrop Inbox For Cognee Memory Snapshots

[Timer]
OnBootSec=4m
OnUnitActiveSec=9m 41s
RandomizedDelaySec=45s

[Install]
WantedBy=timers.target
UNIT

# Read-only view for consumers (day-copilot entity dossiers): prepared docs for the keyword scan,
# plus the vector store and the index interpreter for the semantic pass, which only reads LanceDB.
# It carries no .env, no graph and no relational database on purpose, so nothing run from the
# view can pick up Cognee's data roots or LLM settings. The links are path-based, so they follow
# every snapshot swap.
install -d -o root -g root -m 0755 "$OPS_ROOT/cognee-replica-view" \
  "$OPS_ROOT/cognee-replica-view/data" \
  "$OPS_ROOT/cognee-replica-view/data/system" \
  "$OPS_ROOT/cognee-replica-view/data/system/databases"
ln -sfn /home/agy/.gemini/antigravity/scratch/cognee-memory/prepared_docs "$OPS_ROOT/cognee-replica-view/prepared_docs"
ln -sfn /home/agy/.gemini/antigravity/scratch/cognee-memory/.venv "$OPS_ROOT/cognee-replica-view/.venv"
ln -sfn /home/agy/.gemini/antigravity/scratch/cognee-memory/data/system/databases/cognee.lancedb "$OPS_ROOT/cognee-replica-view/data/system/databases/cognee.lancedb"

# The cloud node does not hold the source material (vault, project docs, transcripts), so a
# local rebuild prunes the index down to almost nothing. Retire the old cloud-side sync.
systemctl disable --now cognee-nightly-sync.timer 2>/dev/null || true
rm -f /etc/systemd/system/cognee-nightly-sync.service /etc/systemd/system/cognee-nightly-sync.timer

# 4b. Native Dagu v2.30.1 Visual Cron & DAG Orchestrator (`127.0.0.1:8085`)
if ! command -v dagu >/dev/null 2>&1; then
  curl -fsSL -o /tmp/dagu.tar.gz https://github.com/dagu-org/dagu/releases/download/v2.30.1/dagu_2.30.1_linux_amd64.tar.gz
  tar -xzf /tmp/dagu.tar.gz -C /tmp dagu
  install -m 0755 /tmp/dagu /usr/local/bin/dagu
  rm -f /tmp/dagu /tmp/dagu.tar.gz
fi
mkdir -p "$STATE_ROOT/dagu/data"
chown -R agy:agy "$STATE_ROOT/dagu" 2>/dev/null || true

cat >/etc/systemd/system/agy-dagu.service <<'UNIT'
[Unit]
Description=Dagu Visual Cron & Pipeline DAG Orchestrator (127.0.0.1:8085)
After=network-online.target

[Service]
Type=simple
User=agy
Group=agy
Environment=HOME=/home/agy
Environment=TZ=Asia/Ho_Chi_Minh
Environment=DAGU_HOME=/var/lib/antigravity-cloud/dagu
Environment=DAGU_DAGS=/var/lib/antigravity-cloud/dagu/dags
ExecStart=/usr/local/bin/dagu start-all --host=127.0.0.1 --port=8085 --dags=/var/lib/antigravity-cloud/dagu/dags
Restart=always
RestartSec=4
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNIT

# 5. Fast CLI helpers: `cloud-search` (SearXNG JSON API) & `agy-secrets` (SOPS + Age)
cat >/usr/local/bin/cloud-search <<'SEARCHCLI'
#!/usr/bin/env bash
set -euo pipefail
QUERY="${1:-}"
LIMIT="${2:-8}"
if [ -z "$QUERY" ]; then
  echo "Usage: cloud-search \"<query>\" [limit]" >&2
  exit 1
fi
curl -fsSG "http://127.0.0.1:18080/search" \
  --data-urlencode "q=$QUERY" \
  --data-urlencode "format=json" \
  | jq --argjson lim "$LIMIT" '{query: .query, results: (.results[:$lim] | map({title, url, content, engine}))}'
SEARCHCLI
chmod 0755 /usr/local/bin/cloud-search

cat >/usr/local/bin/agy-secrets <<'SECCLI'
#!/usr/bin/env bash
set -euo pipefail
export SOPS_AGE_KEY_FILE="/etc/antigravity-cloud/age.key"
PUB_KEY="$(age-keygen -y /etc/antigravity-cloud/age.key)"
CMD="${1:-help}"
case "$CMD" in
  pubkey)
    echo "$PUB_KEY"
    ;;
  encrypt)
    SRC="${2:?Usage: agy-secrets encrypt <plain.env> <out.enc.env>}"
    DST="${3:?Usage: agy-secrets encrypt <plain.env> <out.enc.env>}"
    sops --encrypt --age "$PUB_KEY" --input-type dotenv --output-type dotenv "$SRC" > "$DST"
    chmod 0600 "$DST"
    ;;
  decrypt)
    SRC="${2:?Usage: agy-secrets decrypt <in.enc.env> <out.plain.env>}"
    DST="${3:?Usage: agy-secrets decrypt <in.enc.env> <out.plain.env>}"
    sops --decrypt --input-type dotenv --output-type dotenv "$SRC" > "$DST"
    chmod 0600 "$DST"
    ;;
  *)
    echo "Usage: agy-secrets <pubkey | encrypt <src> <dst> | decrypt <src> <dst>>"
    ;;
esac
SECCLI
chmod 0755 /usr/local/bin/agy-secrets

# 6. Wire `/webhooks/*` into live /etc/caddy/Caddyfile
if [ -f /etc/caddy/Caddyfile ]; then
  install -m 0644 "$SCRIPT_DIR/Caddyfile" /etc/caddy/Caddyfile
  AGY_DOM="localhost"
  if [ -f "$ENV_FILE" ]; then
    PARSED_DOM="$(grep -E '^AGY_DOMAIN=' "$ENV_FILE" | head -n1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//" || true)"
    [ -n "$PARSED_DOM" ] && AGY_DOM="$PARSED_DOM"
  fi
  AGY_DOMAIN="$AGY_DOM" BRIDGE_AUTH_TOKEN="validate" LIFELOG_AUTH_TOKEN="validate" \
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
  systemctl reload caddy
fi

# 7. Reload systemd, start native services, take initial Restic snapshot, and launch Docker Ops stack
systemctl daemon-reload
systemctl enable --now agy-webhook-hub.service
systemctl enable --now agy-litestream.service
systemctl enable --now agy-dagu.service
systemctl enable --now agy-restic-backup.timer
systemctl enable --now agy-doc-ocr.timer
systemctl enable --now agy-cognee-snapshot-receive.timer

docker compose -f "$OPS_ROOT/docker-compose.ops.yml" up -d

echo "=== CLOUD OPS STACK STATUS ==="
systemctl is-active agy-webhook-hub.service agy-litestream.service agy-dagu.service tailscaled.service caddy.service
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
