FROM docker.io/library/debian:bookworm-slim AS builder

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

# Install the Herdr terminal workspace manager via its official SHA-256
# verified release installer (supports linux x86_64 and aarch64).
RUN curl -fsSL https://herdr.dev/install.sh | HERDR_INSTALL_DIR=/usr/local/bin sh \
    && /usr/local/bin/herdr --version

COPY config.toml /etc/sealock/herdr-config.toml
COPY launch.sh /usr/local/bin/sealock-herdr-launch
COPY agent-helper.sh /usr/local/bin/sealock-agent
RUN chmod 644 /etc/sealock/herdr-config.toml \
    && chmod 755 /usr/local/bin/sealock-herdr-launch /usr/local/bin/sealock-agent

FROM scratch
COPY --from=builder /usr/local/bin/herdr /usr/local/bin/herdr
COPY --from=builder /usr/local/bin/sealock-herdr-launch /usr/local/bin/sealock-herdr-launch
COPY --from=builder /usr/local/bin/sealock-agent /usr/local/bin/sealock-agent
COPY --from=builder /etc/sealock/herdr-config.toml /etc/sealock/herdr-config.toml
