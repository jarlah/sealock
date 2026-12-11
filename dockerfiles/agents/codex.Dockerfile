ARG HERDR_IMAGE=sealock-herdr
FROM ${HERDR_IMAGE} AS herdr-src

FROM docker.io/library/node:22-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g @openai/codex

COPY --from=herdr-src /usr/local/bin/herdr /usr/local/bin/herdr
COPY --from=herdr-src /usr/local/bin/sealock-herdr-launch /usr/local/bin/sealock-herdr-launch
COPY --from=herdr-src /usr/local/bin/sealock-agent /usr/local/bin/sealock-agent
COPY --from=herdr-src /etc/sealock/herdr-config.toml /home/node/.config/herdr/config.toml

RUN chmod 777 /home/node \
    && chmod -R 777 /home/node/.config \
    && mkdir -p /app && chown node:node /app

USER node
WORKDIR /app

CMD ["codex", "--dangerously-bypass-approvals-and-sandbox"]
