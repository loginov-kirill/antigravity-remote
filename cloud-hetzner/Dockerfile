FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    AGY_CLI_DISABLE_AUTO_UPDATE=true

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    dbus \
    dbus-x11 \
    ffmpeg \
    git \
    gnome-keyring \
    gnupg \
    iproute2 \
    jq \
    libsecret-1-0 \
    libsecret-tools \
    openssh-client \
    python3 \
    python3-cryptography \
    python3-pip \
    python3-venv \
    sqlite3 \
    && curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -m -u 1000 -s /bin/bash agy \
    && mkdir -p /var/lib/antigravity-cloud/bridge \
    && chown -R agy:agy /var/lib/antigravity-cloud

USER agy
WORKDIR /home/agy

RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
    && (curl -fsSL https://antigravity.google/cli/install.sh | bash -- -s --skip-aliases --skip-path || \
        curl -fsSL https://antigravity.google/cli/install.sh | bash)

ENV PATH="/home/agy/.local/bin:${PATH}"

COPY --chown=agy:agy \
    agy_bridge_crypto.py \
    agy_bridge_web.py \
    agy_linux_bridge.py \
    /opt/agy-cloud-bridge/

RUN chmod +x /opt/agy-cloud-bridge/*.py

EXPOSE 17389
CMD ["python3", "/opt/agy-cloud-bridge/agy_linux_bridge.py", "--bind", "0.0.0.0", "--port", "17389"]
