FROM docker.io/library/debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

# Match other agents: uid 1000 user at /home/node so --userns=keep-id works
# identically across agents and toolchain layers can assume this user.
RUN groupadd -g 1000 node \
    && useradd -u 1000 -g 1000 -m -d /home/node -s /bin/bash node \
    && mkdir -p /home/node/.gemini/antigravity-cli /home/node/.config/gcloud /app \
    && chmod -R 777 /home/node \
    && chown node:node /app

# Install the Antigravity CLI (agy) binary into /usr/local/bin using the
# official SHA512-verified bootstrapper (supports linux amd64 and arm64).
RUN curl -fsSL https://antigravity.google/cli/install.sh | bash -s -- --dir /usr/local/bin \
    && rm -rf /root/.cache/antigravity

USER node
WORKDIR /app

CMD ["agy", "--dangerously-skip-permissions"]
