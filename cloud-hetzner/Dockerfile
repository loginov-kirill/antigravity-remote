FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    AGY_CLI_DISABLE_AUTO_UPDATE=true \
    DISPLAY=:99

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    dbus \
    dbus-x11 \
    ffmpeg \
    fonts-liberation \
    fonts-noto-color-emoji \
    git \
    gnome-keyring \
    gnupg \
    iproute2 \
    jq \
    libasound2t64 \
    libatk-bridge2.0-0 \
    libgbm1 \
    libgl1 \
    libgl1-mesa-dri \
    libgtk-3-0 \
    libnss3 \
    libpq-dev \
    libsecret-1-0 \
    libsecret-tools \
    libssl-dev \
    openbox \
    openssh-client \
    python3 \
    python3-cryptography \
    python3-pip \
    python3-venv \
    sqlite3 \
    x11vnc \
    xvfb \
    zlib1g-dev \
    && ARCH="$(dpkg --print-architecture)" \
    && if [ "$ARCH" = "amd64" ]; then \
         curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg \
         && echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" > /etc/apt/sources.list.d/google-chrome.list \
         && apt-get update && apt-get install -y --no-install-recommends google-chrome-stable; \
       fi \
    && curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -m -u 1000 -s /bin/bash agy \
    && mkdir -p /var/lib/antigravity-cloud/bridge /var/lib/antigravity-cloud/lifelog /var/lib/antigravity-cloud/day-copilot \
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
    agy_sidecar_scheduler.py \
    chrome_proxy_forwarder.py \
    mcp_sidecar_migrator.py \
    agent_chrome_xvfb.sh \
    chrome_failclosed_launcher.sh \
    /opt/agy-cloud-bridge/

RUN chmod +x /opt/agy-cloud-bridge/*.sh /opt/agy-cloud-bridge/*.py

EXPOSE 17389
CMD ["python3", "/opt/agy-cloud-bridge/agy_linux_bridge.py", "--bind", "0.0.0.0", "--port", "17389"]
