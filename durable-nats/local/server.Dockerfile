# durable-nats server, built from source. The source tree is a named build context `src`:
#   docker buildx build --build-context src=$DURABLE_NATS_SRC \
#     --build-context rsworkspace=$DURABLE_NATS_SRC/../../rsworkspace -f server.Dockerfile .
# trogon-nats is a path dependency inside the rsworkspace workspace, so both trees keep their relative layout.
FROM rust:1-bookworm AS build
RUN apt-get update && apt-get install -y --no-install-recommends protobuf-compiler cmake clang && rm -rf /var/lib/apt/lists/*
COPY --from=rsworkspace . /w/rsworkspace
WORKDIR /w/projects/durable-nats
COPY --from=src . .
ENV CARGO_INCREMENTAL=0
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/w/projects/durable-nats/target \
    cargo build --release --bin durable-nats && cp target/release/durable-nats /durable-nats

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=build /durable-nats /usr/local/bin/durable-nats
EXPOSE 8080
ENTRYPOINT ["durable-nats"]
