FROM docker.io/library/node:22-slim

COPY proxy.mjs /app/proxy.mjs
RUN chmod 444 /app/proxy.mjs

USER node
WORKDIR /app

EXPOSE 3128

ENTRYPOINT ["node", "/app/proxy.mjs"]
