FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    AGY_CLI_DISABLE_AUTO_UPDATE=true

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    dbus \
    ffmpeg \
    git \
    gnome-keyring \
    iproute2 \
    jq \
    libsecret-1-0 \
    libsecret-tools \
    openssh-client \
    python3 \
    python3-cryptography \
    python3-venv \
    sqlite3 \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -m -u 1000 -s /bin/bash agy \
    && mkdir -p /var/lib/antigravity-cloud/bridge /var/lib/antigravity-cloud/lifelog /var/lib/antigravity-cloud/day-copilot \
    && chown -R agy:agy /var/lib/antigravity-cloud

USER agy
WORKDIR /home/agy

RUN curl -fsSL https://antigravity.google/cli/install.sh | bash -- -s --skip-aliases --skip-path || \
    curl -fsSL https://antigravity.google/cli/install.sh | bash

ENV PATH="/home/agy/.local/bin:${PATH}"

COPY --chown=agy:agy agy_bridge_crypto.py agy_bridge_web.py agy_linux_bridge.py /opt/agy-cloud-bridge/

EXPOSE 17389
CMD ["python3", "/opt/agy-cloud-bridge/agy_linux_bridge.py", "--bind", "0.0.0.0", "--port", "17389"]
