# QEMU and the host tools `ci-run` calls, for running it without installing them.
FROM docker.io/library/debian:trixie-slim
RUN apt-get update -qq \
    && apt-get install -y -qq --no-install-recommends qemu-system-x86 git e2fsprogs util-linux coreutils procps >/dev/null \
    && rm -rf /var/lib/apt/lists/*
