# Harness image: the run orchestrator and the load generator pods.
# The load generator binary comes from the loadgen/ image; the setup scripts from setup/ and
# <system>/setup. Build with ../build-harness.sh (named build contexts, linux/arm64).
FROM loadgen AS loadgen

FROM docker.io/amazon/aws-cli:2.38.6

# util-linux: nsenter, for the fault agent's scripts (../fault), which act in the host's namespaces
RUN yum install -y jq gettext tar gzip findutils procps-ng util-linux && yum clean all && rm -rf /var/cache/yum

ARG KUBECTL_VERSION=1.37.1
ARG KUBECTL_SHA256=ff749f4b78d9c4f1ec87307df9b50119ed819e2094aa9810cb9acffc3286c8c7
RUN curl -fsSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/arm64/kubectl" \
 && echo "${KUBECTL_SHA256}  /usr/local/bin/kubectl" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/kubectl

COPY --from=loadgen /loadgen /usr/local/bin/loadgen
COPY --from=orchestrator . /bench/setup/orchestrator
COPY --from=restate . /bench/restate/setup
COPY --from=temporal . /bench/temporal/setup
COPY --from=dbos . /bench/dbos/setup
COPY --from=durable-nats . /bench/durable-nats/setup
COPY --from=fault . /bench/setup/fault

WORKDIR /bench
ENTRYPOINT []
CMD ["bash", "/bench/setup/orchestrator/orchestrate.sh"]
