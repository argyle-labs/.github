# ci-rust — prebuilt Rust toolchain image for orca plugin CI + release.
#
# Bakes everything a plugin CI/release job re-acquired per run (rustup, the
# toolchain, cross tooling, sccache) so job-time never touches
# static.rust-lang.org / sh.rustup.rs / github release curls — the recurring
# Fastly-egress failure the `Ensure rustup (resilient bootstrap)` hack works
# around. Pulled from the internal Gitea registry, so the hot path stays on-LAN.
#
# The pin MUST track orca's rust-toolchain.toml (channel + components). Bump
# RUST_VERSION here when that file bumps; the image tag is the rust version.
#
#   docker build -t ci-rust:1.95.0 --build-arg RUST_VERSION=1.95.0 ci-image/
#
# Published for linux/amd64 and linux/arm64; each serves every Linux target:
# the host's native gnu target plus cross (other-arch gnu, x86_64/aarch64-musl)
# via cargo-zigbuild. macOS is not a
# container target — the mint-macos runner is prebaked separately.

ARG RUST_VERSION=1.95.0
FROM docker.io/library/rust:${RUST_VERSION}-bookworm
ARG TARGETARCH

# Cross linkers/toolchains come from zig (via cargo-zigbuild), so the OS layer
# only needs the basics + musl headers for anything that probes them.
RUN set -eux; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl git jq perl xz-utils zstd musl-tools pkg-config sudo \
        libssl-dev mold; \
    rm -rf /var/lib/apt/lists/*
# libssl-dev + mold serve the CI compile-speed path:
#   - libssl-dev lets `OPENSSL_NO_VENDOR=1` link the system OpenSSL on the PR
#     gate instead of compiling openssl-src from source every cold build (the
#     single biggest cold-compile cost — pulled in twice, via git2's
#     vendored-openssl and rusqlite's bundled-sqlcipher-vendored-openssl).
#     Release/cross builds do NOT set OPENSSL_NO_VENDOR, so they keep vendoring
#     the static lib for musl — libssl-dev's mere presence changes nothing there.
#   - mold is the fast linker (was best-effort apt at job time); baking it in
#     makes it guaranteed and removes a per-job install.

# Node.js — required by the CI job runner, NOT by the build. Gitea/act runs
# JavaScript actions (actions/checkout@v4, upload-artifact, etc.) by exec'ing
# `node` INSIDE the job container; without it every container job dies at the
# first `uses:` step ("job not started" / checkout failure). Official static
# build, pinned; matches the image arch.
ARG NODE_VERSION=24.21.0
RUN set -eux; \
    case "${TARGETARCH}" in arm64) arch=arm64 ;; *) arch=x64 ;; esac; \
    curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${arch}.tar.xz" \
        | tar -xJ -C /usr/local --strip-components=1 \
            --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/LICENSE'; \
    node --version; npm --version

# Playwright Chromium + its OS deps for UI journey jobs. PLAYWRIGHT_VERSION must
# equal the consuming repo's locked @playwright/test; jobs compare it against
# /usr/local/share/ci-playwright-version and fail on drift.
ARG PLAYWRIGHT_VERSION=1.63.0
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
RUN set -eux; \
    npx -y "playwright@${PLAYWRIGHT_VERSION}" install --with-deps chromium; \
    rm -rf /var/lib/apt/lists/* /root/.npm; \
    echo "${PLAYWRIGHT_VERSION}" > /usr/local/share/ci-playwright-version

# Toolchain components (match orca/rust-toolchain.toml) + every Linux target the
# release matrix builds. `rust:<ver>` already carries the pinned rustc/cargo.
RUN set -eux; \
    rustup component add clippy rustfmt llvm-tools-preview; \
    rustup target add \
        x86_64-unknown-linux-gnu \
        aarch64-unknown-linux-gnu \
        x86_64-unknown-linux-musl \
        aarch64-unknown-linux-musl

# zig: the cross linker/sysroot cargo-zigbuild drives. Pinned; matches the image arch.
ARG ZIG_VERSION=0.13.0
RUN set -eux; \
    case "${TARGETARCH}" in arm64) arch=aarch64 ;; *) arch=x86_64 ;; esac; \
    curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-linux-${arch}-${ZIG_VERSION}.tar.xz" \
        | tar -xJ -C /opt; \
    ln -s "/opt/zig-linux-${arch}-${ZIG_VERSION}/zig" /usr/local/bin/zig; \
    zig version

# sccache (shared Garage S3 compile cache) + cargo-zigbuild + the coverage/test
# runners CI uses (`cargo llvm-cov nextest`). Prebuilt binaries where available
# to keep the image build cheap.
ARG SCCACHE_VERSION=v0.8.2
RUN set -eux; \
    case "${TARGETARCH}" in arm64) arch=aarch64 ;; *) arch=x86_64 ;; esac; \
    curl -fsSL "https://github.com/mozilla/sccache/releases/download/${SCCACHE_VERSION}/sccache-${SCCACHE_VERSION}-${arch}-unknown-linux-musl.tar.gz" \
        | tar -xz --strip-components=1 -C /usr/local/bin --wildcards '*/sccache'; \
    chmod +x /usr/local/bin/sccache; \
    sccache --version
RUN set -eux; \
    case "${TARGETARCH}" in arm64) plat=linux-arm ;; *) plat=linux ;; esac; \
    curl -fsSL "https://get.nexte.st/latest/${plat}" | tar -xz -C /usr/local/cargo/bin; \
    cargo-nextest --version
ARG CARGO_HACK_VERSION=0.6.45
ARG CARGO_HAKARI_VERSION=0.9.39
RUN set -eux; \
    cargo install --locked cargo-zigbuild cargo-llvm-cov; \
    cargo install --locked "cargo-hack@${CARGO_HACK_VERSION}"; \
    cargo install --locked "cargo-hakari@${CARGO_HAKARI_VERSION}"; \
    cargo hack --version; \
    cargo hakari --version

# orca declares sibling deps with `registry = "gitea"`; cargo needs it defined.
ENV CARGO_REGISTRIES_GITEA_INDEX=sparse+https://gitea.scottkey.me/api/packages/argyle-labs/cargo/

# Warm CARGO_HOME: the sparse index entries + .crate files for the union of
# plugin dependencies at orca-plugin-toolkit TOOLKIT_VERSION and
# orca-plugin-toolkit-build TOOLKIT_BUILD_VERSION. Both are required;
# ci-image.yml passes the highest published versions so the layer cache busts
# when a new toolkit ships. A job then downloads only what drifted from this lock.
# Extracted sources are dropped; re-extracting a .crate is cheap.
ARG TOOLKIT_VERSION=
ARG TOOLKIT_BUILD_VERSION=
COPY warm /tmp/ci-warm
RUN set -eux; \
    : "${TOOLKIT_VERSION:?pass --build-arg TOOLKIT_VERSION=<highest published orca-plugin-toolkit>}"; \
    : "${TOOLKIT_BUILD_VERSION:?pass --build-arg TOOLKIT_BUILD_VERSION=<highest published orca-plugin-toolkit-build>}"; \
    export CARGO_NET_RETRY=5; \
    retry() { \
        n=1; \
        until timeout "${T:-120}" "$@" > /tmp/retry.log 2>&1; do \
            rc=$?; cat /tmp/retry.log; \
            if [ "$rc" -ne 124 ] && ! grep -qiE 'network|timed? ?out|connection|could not resolve|failed to (download|get|fetch|query|update)|spurious|tls|ssl|reset by peer|50[234]' /tmp/retry.log; then return "$rc"; fi; \
            [ "$n" -ge 3 ] && return "$rc"; \
            sleep $((n * 15)); n=$((n + 1)); \
        done; \
        cat /tmp/retry.log; \
    }; \
    m=/tmp/ci-warm/Cargo.toml; \
    sed -i -E '/package = "orca-plugin-toolkit"/ s/version = "[^"]*"/version = "='"${TOOLKIT_VERSION}"'"/' "$m"; \
    grep -F 'package = "orca-plugin-toolkit"' "$m" | grep -qF "version = \"=${TOOLKIT_VERSION}\""; \
    sed -i -E '/package = "orca-plugin-toolkit-build"/ s/version = "[^"]*"/version = "='"${TOOLKIT_BUILD_VERSION}"'"/' "$m"; \
    grep -F 'package = "orca-plugin-toolkit-build"' "$m" | grep -qF "version = \"=${TOOLKIT_BUILD_VERSION}\""; \
    retry cargo update --manifest-path "$m" -p orca-plugin-toolkit --precise "${TOOLKIT_VERSION}"; \
    retry cargo update --manifest-path "$m" -p orca-plugin-toolkit-build --precise "${TOOLKIT_BUILD_VERSION}"; \
    T=600 retry cargo fetch --locked --manifest-path "$m"; \
    v=$(awk '/^name = "orca-plugin-toolkit"$/ { getline; gsub(/"/, "", $3); print $3; exit }' /tmp/ci-warm/Cargo.lock); \
    [ "$v" = "${TOOLKIT_VERSION}" ]; \
    echo "$v" > /usr/local/share/ci-warm-toolkit-version; \
    rm -rf /tmp/ci-warm /tmp/retry.log "${CARGO_HOME}/registry/src"

LABEL org.opencontainers.image.source="https://github.com/argyle-labs/.github" \
      org.opencontainers.image.description="orca plugin CI/release toolchain (rust ${RUST_VERSION} + linux targets + zig + sccache + warm CARGO_HOME at orca-plugin-toolkit ${TOOLKIT_VERSION})" \
      org.opencontainers.image.licenses="MIT"
