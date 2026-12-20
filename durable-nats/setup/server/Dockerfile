# The durable-nats server (`durable-nats connect-serve`), built from source: no release image is published.
# The source is a named build context, `src`: the durable-nats project directory at the commit that DURABLE_NATS.md
# §1 pins (its Cargo.toml, Cargo.lock, build.rs, src/, proto/ and tests/). Build for linux/arm64 with
#   setup/build-image.sh <ecr>/bench/durable-nats-server durable-nats/setup/server \
#     --build-context "src=$DURABLE_NATS_SRC" --build-context "rsworkspace=$DURABLE_NATS_SRC/../../rsworkspace"
# Dependencies are the ones in Cargo.lock (--locked). The protocol compiler (protoc) is needed by the build script.
# rust-toolchain.toml is not copied: the toolchain is the stable one of the base image, without rustfmt and clippy.
ARG RUST_IMAGE=docker.io/library/rust:1-bookworm
ARG RUNTIME_IMAGE=docker.io/library/debian:bookworm-slim

FROM ${RUST_IMAGE} AS build
RUN apt-get update && apt-get install -y --no-install-recommends protobuf-compiler && rm -rf /var/lib/apt/lists/*
# durable-nats depends on trogon-nats by path (../../rsworkspace/crates/platform/trogon-nats), which inherits its
# dependencies from the rsworkspace workspace, so that tree is a second build context placed at the same relative path.
COPY --from=rsworkspace . /w/rsworkspace
WORKDIR /w/projects/durable-nats
COPY --from=src Cargo.toml Cargo.lock build.rs ./
COPY --from=src proto ./proto
COPY --from=src src ./src
COPY --from=src tests ./tests
RUN cargo build --release --locked --bin durable-nats \
 && install -D target/release/durable-nats /out/durable-nats

FROM ${RUNTIME_IMAGE}
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=build /out/durable-nats /usr/local/bin/durable-nats
ENTRYPOINT ["/usr/local/bin/durable-nats"]
