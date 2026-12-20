# Build with the SDK as a named build context (it is not published to npm):
#   docker buildx build --build-context sdk=<path to durable-nats/sdks/ts> -t bench-durable-nats .
FROM node:26-slim AS sdk-build
WORKDIR /sdk
COPY --from=sdk . .
RUN npm install --no-audit --no-fund --ignore-scripts && npx tsc && npm pack --silent && mv durable-nats-sdk-*.tgz /sdk.tgz

FROM node:26-slim

# dumb-init helps handling SIGTERM and SIGINT correctly
RUN apt-get update && apt-get install -y --no-install-recommends dumb-init && rm -rf /var/lib/apt/lists/*

WORKDIR /usr/src/app

COPY package.json .
COPY --from=sdk-build /sdk.tgz vendor/sdk.tgz
RUN npm install --no-audit --no-fund

COPY --chown=node:node . .

RUN npm run build

RUN npm prune --omit=dev
ENV NODE_ENV=production

# 3000: HTTP (parent role); 9464: Prometheus metrics
EXPOSE 3000 9464
USER node
CMD ["dumb-init", "node", "./dist/main.js"]
