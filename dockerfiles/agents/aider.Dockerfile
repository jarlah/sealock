ARG HERDR_IMAGE=sealock-herdr
FROM ${HERDR_IMAGE} AS herdr-src

FROM docker.io/library/python:3.12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

# Match other agents: uid 1000 user at /home/node so --userns=keep-id works
# identically across agents and toolchain layers can assume this user.
RUN groupadd -g 1000 node \
    && useradd -u 1000 -g 1000 -m -d /home/node -s /bin/bash node \
    && chmod 777 /home/node \
    && mkdir -p /app && chown node:node /app

RUN pip install --no-cache-dir --break-system-packages aider-chat

COPY --from=herdr-src /usr/local/bin/herdr /usr/local/bin/herdr
COPY --from=herdr-src /usr/local/bin/sealock-herdr-launch /usr/local/bin/sealock-herdr-launch
COPY --from=herdr-src /usr/local/bin/sealock-agent /usr/local/bin/sealock-agent
COPY --from=herdr-src /etc/sealock/herdr-config.toml /home/node/.config/herdr/config.toml
RUN chmod -R 777 /home/node/.config

USER node
WORKDIR /app

CMD ["aider", "--yes-always"]
