ARG HERDR_IMAGE=sealock-herdr
FROM ${HERDR_IMAGE} AS herdr-src

FROM docker.io/library/node:22-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g opencode-ai

COPY --from=herdr-src /usr/local/bin/herdr /usr/local/bin/herdr
COPY --from=herdr-src /usr/local/bin/sealock-herdr-launch /usr/local/bin/sealock-herdr-launch
COPY --from=herdr-src /usr/local/bin/sealock-agent /usr/local/bin/sealock-agent
COPY --from=herdr-src /etc/sealock/herdr-config.toml /home/node/.config/herdr/config.toml

# Pre-create XDG config/data/state/cache dirs writable for any host uid/gid so
# bind mounts and non-1000 Docker users never hit root-owned parent directories.
RUN mkdir -p \
        /home/node/.config/opencode \
        /home/node/.local/share/opencode \
        /home/node/.local/state/opencode \
        /home/node/.cache/opencode \
        /app \
    && chmod -R 777 /home/node \
    && chown node:node /app

# Auto-approve tool permissions inside the disposable sandbox container.
ENV OPENCODE_PERMISSION='{"*":"allow"}'

USER node
WORKDIR /app

CMD ["opencode", "--auto"]
