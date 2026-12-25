# syntax=docker/dockerfile:1.7

ARG OPENCHAMBER_REPOSITORY=https://github.com/openchamber/openchamber.git
ARG OPENCHAMBER_REF=main
ARG OPENCHAMBER_VERSION=unknown
ARG OPENCODE_VERSION=unknown
# npm package that ships the OpenCode CLI: OpenChamber 2.x uses @opencode/cli,
# 1.x uses the legacy opencode-ai package. "auto" derives it from the versions above.
ARG OPENCODE_PACKAGE=auto
ARG DOTNET_VERSION=8.0
# Bun base image tag. The upstream Dockerfile pins the exact Bun that the app
# was built and tested against; scripts/resolve-toolchain.py reads that pin and
# passes it as a build arg, so this default only covers local builds.
ARG BUN_VERSION=1.4.4
# Flutter SDK for the PiliPlus TV build. Pinned like REA/jadx (not auto-resolved):
# TV needs exactly 3.47.9 (newer majors drop the Impeller opt-out). PILIPLUS_PATCH_REF
# is a pinned upstream PiliPlus commit; its GPL-3.0 patches are fetched at build
# time rather than vendored into this MIT repo.
ARG FLUTTER_VERSION=3.47.9
ARG PILIPLUS_PATCH_REF=217fb54f51f6764176319bbdedab2a7522d75401

FROM alpine:3.22 AS source
ARG OPENCHAMBER_REPOSITORY
ARG OPENCHAMBER_REF
WORKDIR /src
RUN apk add --no-cache ca-certificates git \
    && git clone --depth 1 --branch "${OPENCHAMBER_REF}" "${OPENCHAMBER_REPOSITORY}" .

FROM oven/bun:${BUN_VERSION} AS base
WORKDIR /app

FROM base AS deps
WORKDIR /app
COPY --from=source /src/package.json ./package.json
COPY --from=source /src/bun.lock ./bun.lock
COPY --from=source /src/bun-patches ./bun-patches
# Workspaces are globbed by the root package.json (packages/*, packages/sdk/examples/*);
# copy the whole tree so bun.lock's workspace set always matches on-disk package.json files.
COPY --from=source /src/packages ./packages
RUN bun install --frozen-lockfile --ignore-scripts

FROM deps AS builder
WORKDIR /app
COPY --from=source /src/ .
# Temporary workaround for an upstream v2.10.0+ declaration-emit bug (TS4023):
# worktree-creation.ts re-exports a function whose inferred type uses
# RESOLVED_WORKTREE_START_COMMIT from service-contracts.ts, but imports that
# symbol with `import type`; with declaration:true tsc cannot name it in the
# emitted .d.ts and `bun run build:web` dies, so v2.10.0/v2.10.1 never produced
# images. Both the explicit `unique symbol` type and a *value* import are
# needed (the annotation alone was tried first and still failed, release run
# 49461879960). Remove this block once upstream fixes its imports.
# This stage runs as root (unlike the runtime stage's USER openchamber), so
# COPY'd root-owned sources can be edited in place here.
RUN set -eu; \
    contracts='packages/web/server/lib/git/service-contracts.ts'; \
    creation='packages/web/server/lib/git/worktree-creation.ts'; \
    test -f "${contracts}" && test -f "${creation}" \
      || { echo 'upstream git TS sources not found' >&2; exit 1; }; \
    sed -i "s#^export const RESOLVED_WORKTREE_START_COMMIT = Symbol('resolvedWorktreeStartCommit');#export const RESOLVED_WORKTREE_START_COMMIT: unique symbol = Symbol('resolvedWorktreeStartCommit');#" "${contracts}"; \
    if grep -q 'RESOLVED_WORKTREE_START_COMMIT' "${contracts}"; then \
      grep -q "^export const RESOLVED_WORKTREE_START_COMMIT: unique symbol = Symbol('resolvedWorktreeStartCommit');" "${contracts}" \
        || { echo 'TS4023 workaround: symbol annotation did not land' >&2; exit 1; }; \
    fi; \
    if ! grep -q "^import { RESOLVED_WORKTREE_START_COMMIT } from './service-contracts.js';" "${creation}"; then \
      sed -i "s#^import type { PlannedRemote, WorktreeCreateInput, WorktreeServerOptions } from './service-contracts.js';#import { RESOLVED_WORKTREE_START_COMMIT } from './service-contracts.js';\nimport type { PlannedRemote, WorktreeCreateInput, WorktreeServerOptions } from './service-contracts.js';#" "${creation}"; \
    fi; \
    grep -q "^import { RESOLVED_WORKTREE_START_COMMIT } from './service-contracts.js';" "${creation}" \
      || { echo 'TS4023 workaround: value import did not land' >&2; exit 1; }; \
    echo 'TS4023 workaround applied: symbol typed + value import for declaration emit'
RUN if [ -f packages/account-core/package.json ]; then \
      bun run --cwd packages/account-core build; \
    fi \
    && bun run build:web \
    && bun run --cwd packages/sdk build

# ============================================
# Runtimes Stage - 下载所有 SDK
# ============================================
# Each ARG below is a *family baseline*, not a hard pin: scripts/resolve-toolchain.py
# resolves the newest release inside that family at build time (Node 24.x,
# Python 3.13.x, Go 1.27.x, Gradle 8.x, current rust stable, latest gh/tea) and
# CI passes the result as build args. Raise a baseline here to move families.
# Android SDK is the exception: platform/build-tools changes are cross-family and
# stay a reviewed edit, currently Android 16 / API 36 for both.
FROM debian:bookworm-slim AS runtimes
ARG NODE_VERSION=24.22.3
ARG PYTHON_VERSION=3.13.18
ARG GO_VERSION=1.27.4
ARG RUST_VERSION=1.100.0
ARG JAVA_VERSION=17
ARG GH_VERSION=2.104.0
ARG TEA_VERSION=0.16.0
ARG ANDROID_CMDLINE_VERSION=15859902
ARG ANDROID_BUILD_TOOLS_VERSION=36.0.0
ARG ANDROID_PLATFORM_VERSION=36
ARG GRADLE_VERSION=8.14.7

WORKDIR /opt

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl ca-certificates build-essential zlib1g-dev libffi-dev libssl-dev unzip xz-utils \
    && update-ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# ---- Node.js ----
RUN curl -fsSL https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz | tar -xJC /usr/local --strip-components=1

# ---- Python ----
RUN curl -fsSL https://www.python.org/ftp/python/${PYTHON_VERSION}/Python-${PYTHON_VERSION}.tgz | tar -xzC /opt \
    && cd /opt/Python-${PYTHON_VERSION} \
    && ./configure --enable-optimizations --prefix=/usr/local \
    && make -j$(nproc) \
    && make install \
    && cd / && rm -rf /opt/Python-${PYTHON_VERSION} \
    && ln -s /usr/local/bin/python3 /usr/local/bin/python

# ---- Go ----
RUN curl -fsSL https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz | tar -xzC /usr/local

# ---- Rust ----
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- --default-toolchain ${RUST_VERSION} -y --profile minimal
ENV PATH="/root/.cargo/bin:${PATH}"

# ---- Java JDK ----
# Temurin JDK17 via Adoptium API (Debian trixie repos no longer ship openjdk-17).
# Extracted with --strip-components=1 so JAVA_HOME is a stable path.
RUN mkdir -p /opt/java \
    && curl -fsSL 'https://api.adoptium.net/v3/binary/latest/17/ga/linux/x64/jdk/hotspot/normal/eclipse' \
       | tar -xzC /opt/java --strip-components=1
ENV JAVA_HOME=/opt/java
ENV PATH="${JAVA_HOME}/bin:${PATH}"

# ---- Android SDK ----
ENV ANDROID_HOME=/opt/android-sdk
ENV PATH="${ANDROID_HOME}/cmdline-tools/latest/bin:${ANDROID_HOME}/platform-tools:${PATH}"
RUN mkdir -p ${ANDROID_HOME}/cmdline-tools \
    && curl -fsSL https://dl.google.com/android/repository/commandlinetools-linux-${ANDROID_CMDLINE_VERSION}_latest.zip -o /tmp/cmdline-tools.zip \
    && unzip -q /tmp/cmdline-tools.zip -d ${ANDROID_HOME}/cmdline-tools \
    && mv ${ANDROID_HOME}/cmdline-tools/cmdline-tools ${ANDROID_HOME}/cmdline-tools/latest \
    && rm /tmp/cmdline-tools.zip \
    && yes | sdkmanager --licenses > /dev/null 2>&1 \
    && sdkmanager "build-tools;${ANDROID_BUILD_TOOLS_VERSION}" "platforms;android-${ANDROID_PLATFORM_VERSION}"

# ---- Gradle ----
RUN curl -fsSL https://services.gradle.org/distributions/gradle-${GRADLE_VERSION}-bin.zip -o /tmp/gradle.zip \
    && unzip -q /tmp/gradle.zip -d /opt \
    && mv /opt/gradle-${GRADLE_VERSION} /opt/gradle \
    && rm /tmp/gradle.zip
ENV PATH="/opt/gradle/bin:${PATH}"

# ============================================
# .NET SDK Stage - 自包含 SDK，供最终镜像整体复制
# ============================================
FROM mcr.microsoft.com/dotnet/sdk:${DOTNET_VERSION} AS dotnet

# ============================================
# Flutter SDK Stage - dedicated stage so bumps to Node/Go/Gradle/Android SDK
# never invalidate the 1.58 GB tarball download. Engine artifacts are precached
# here so the first `flutter build` in a fresh container needs no network.
# App-level caches (pub cache / Gradle) stay on host volumes, see compose.
# ============================================
FROM debian:bookworm-slim AS flutter
ARG FLUTTER_VERSION
ARG PILIPLUS_PATCH_REF
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git unzip xz-utils \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${FLUTTER_VERSION}-stable.tar.xz" -o /tmp/flutter.tar.xz \
    && tar -xf /tmp/flutter.tar.xz -C /opt \
    && rm /tmp/flutter.tar.xz \
    && git config --global --add safe.directory /opt/flutter \
    && /opt/flutter/bin/flutter --version \
    && /opt/flutter/bin/flutter precache --android
# Fetch patches from the pinned upstream commit (no GPL source in this repo).
# Keep the files in the image: `piliplus-patches material` re-applies them to
# the host-mounted pub cache, whose contents a container rebuild cannot preserve.
RUN mkdir -p /opt/piliplus-patches/sdk /opt/piliplus-patches/material \
    && for p in modal_barrier.patch text_selection.patch mouse_cursor.patch image_anim.patch \
                layout_builder.patch navigation_drawer.patch popup_menu.patch fab.patch \
                null_safety_for_selectable_region.patch selectable_region.patch \
                editable_text.patch text_field.patch scroll_position.patch scrollable.patch \
                scrollable_gesture.patch draggable_scrollable_sheet.patch scaffold.patch \
                text.patch text_painter.patch sliver.patch refresh_indicator.patch \
                double_tap_gesture.patch media_query.patch bottom_sheet_android.patch \
                scroll_view.patch navigator.patch; do \
         curl -fsSL "https://raw.githubusercontent.com/bggRGjQaUbCoE/PiliPlus/${PILIPLUS_PATCH_REF}/lib/scripts/${p}" \
           -o "/opt/piliplus-patches/sdk/${p}"; \
       done \
    && for p in modal_barrier_material.patch navigation_drawer.patch popup_menu.patch fab.patch \
                text_field.patch scaffold.patch refresh_indicator.patch tabs.patch \
                bottom_sheet_android.patch; do \
         curl -fsSL "https://raw.githubusercontent.com/bggRGjQaUbCoE/PiliPlus/${PILIPLUS_PATCH_REF}/lib/scripts/material/${p}" \
           -o "/opt/piliplus-patches/material/${p}"; \
       done
COPY tool/apply-piliplus-patches.sh /tmp/apply-piliplus-patches.sh
# Keep /opt/flutter/.git: the flutter tool refuses to run ("The Flutter
# directory is not a clone of the GitHub project") without it, even for
# `flutter --version`. It also lets the patches be reverted if needed.
RUN bash /tmp/apply-piliplus-patches.sh sdk \
    && rm /tmp/apply-piliplus-patches.sh \
    && chown -R 1000:1000 /opt/flutter /opt/piliplus-patches

# ============================================
# Final Runtime Image
# ============================================
FROM oven/bun:${BUN_VERSION} AS runtime
ARG OPENCHAMBER_VERSION
ARG OPENCHAMBER_REF
ARG OPENCODE_VERSION=unknown
ARG OPENCODE_PACKAGE=auto
ARG BUN_VERSION=1.4.4
ARG NODE_VERSION=24.22.3
ARG PYTHON_VERSION=3.13.18
ARG GO_VERSION=1.27.4
ARG RUST_VERSION=1.100.0
ARG GRADLE_VERSION=8.14.7
ARG GH_VERSION=2.104.0
ARG TEA_VERSION=0.16.0
ARG ANDROID_CMDLINE_VERSION=15859902
ARG ANDROID_BUILD_TOOLS_VERSION=36.0.0
ARG ANDROID_PLATFORM_VERSION=36
# Reverse-engineering / auxiliary tooling. Pinned here (like the Android SDK
# versions) rather than auto-resolved: these are reviewed cross-version bumps,
# and the jadx MCP JAR is content-verified against the publisher's checksum.
# The REA npm prefix is /home/openchamber/.npm-global, matching the persistent
# mcp.rea registration in ~/.config/opencode/opencode.json exactly, so a rebuilt
# container recovers the MCP server without any config change.
ARG REA_VERSION=6.9.0
ARG JADX_VERSION=1.5.6
ARG JADX_MCP_VERSION=0.7.1
ARG AWSCLI_VERSION=2.42.5
ARG ACTIONLINT_VERSION=1.7.7
ARG FLUTTER_VERSION=3.47.9
ARG PILIPLUS_PATCH_REF=217fb54f51f6764176319bbdedab2a7522d75401
# Huawei Cloud KooCLI (command `hcloud`), all services incl. DNS. Its official
# install script is interactive, so the tarball is unpacked here instead.
# Tracks whatever /cli/latest/ serves: the RUN below reads the shipped binary's
# --help banner (hcloud has no --version) and records it in ~/.hcloud-version,
# which CI logs and the release notes report. Nothing is pinned here on purpose.
#
# On a first run hcloud asks for the privacy statement and prints nothing else
# without a TTY, so the version probe feeds it "y"; that state lands in
# /root/.hcloud and is removed again so no agreement is baked into the image.
# /cli/latest/ is resolved at build time, so this layer is rebuilt only when the
# base image or this line changes; bump nothing to pick up a newer KooCLI, and
# remember a cached layer can hold an older build.
WORKDIR /home/openchamber

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    git \
    jq \
    less \
    openssh-client \
    unzip \
    wget \
    yq \
    zip \
    apktool \
    procps \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz | tar -xz -C /tmp \
    && mv /tmp/gh_${GH_VERSION}_linux_amd64/bin/gh /usr/local/bin/gh \
    && rm -rf /tmp/gh_${GH_VERSION}_linux_amd64 \
    && curl -fsSL https://dl.gitea.com/tea/${TEA_VERSION}/tea-${TEA_VERSION}-linux-amd64 -o /usr/local/bin/tea \
    && chmod +x /usr/local/bin/tea \
    && curl -fsSL https://cn-north-4-hdn-koocli.obs.cn-north-4.myhuaweicloud.com/cli/latest/huaweicloud-cli-linux-amd64.tar.gz | tar -xz -C /tmp \
    && mv /tmp/hcloud /usr/local/bin/hcloud \
    && chmod +x /usr/local/bin/hcloud \
    && hcloud_ver="$(printf 'y\n' | hcloud --help 2>&1 | sed -nE 's/^KooCLI Version ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1)" \
    && test -n "${hcloud_ver}" || { echo "Could not read the KooCLI version banner from hcloud --help" >&2; exit 1; } \
    && rm -rf /root/.hcloud \
    && printf '%s' "${hcloud_ver}" > /home/openchamber/.hcloud-version \
    && echo "Bundled KooCLI: hcloud ${hcloud_ver}" \
    && rm -f /tmp/README.md /tmp/OpenSourceSoftwareNotice.md

# Reverse-engineering helpers and auxiliary CLIs.
# jadx ships a flat bin/ + lib/ layout: keep it under /opt/jadx and put bin on
# PATH instead of symlinking, since its launch script resolves lib/ relative to itself.
# The jadx MCP JAR is caller-supplied (REA does not download it), so verify it
# against the upstream checksum. It lives outside ~/.local/share/opencode because
# that directory is a bind-mounted persistent volume, which would hide a
# packaged copy; the volume copy remains the one referenced by mcp.rea.
# AWS CLI is self-contained and ships no credentials. actionlint replaces the
# old /tmp/opencode copy, which a bind mount can wipe.
RUN mkdir -p /opt/jadx /opt/rea \
    && curl -fsSL "https://github.com/skylot/jadx/releases/download/v${JADX_VERSION}/jadx-${JADX_VERSION}.zip" -o /tmp/jadx.zip \
    && unzip -q /tmp/jadx.zip -d /opt/jadx \
    && rm /tmp/jadx.zip \
    && chmod +x /opt/jadx/bin/jadx /opt/jadx/bin/jadx-gui \
    && curl -fsSL "https://github.com/1013503897/jadx-headless-mcp/releases/download/v${JADX_MCP_VERSION}/jadx-headless-mcp-${JADX_MCP_VERSION}-all.jar" -o "/opt/rea/jadx-headless-mcp-${JADX_MCP_VERSION}-all.jar" \
    && curl -fsSL "https://github.com/1013503897/jadx-headless-mcp/releases/download/v${JADX_MCP_VERSION}/jadx-headless-mcp.sha256" -o /tmp/jadx-headless-mcp.sha256 \
    && (cd /opt/rea && sha256sum -c /tmp/jadx-headless-mcp.sha256) \
    && rm /tmp/jadx-headless-mcp.sha256 \
    && curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip" -o /tmp/awscliv2.zip \
    && unzip -q /tmp/awscliv2.zip -d /tmp \
    && /tmp/aws/install --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli \
    && rm -rf /tmp/aws /tmp/awscliv2.zip \
    && curl -fsSL "https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_linux_amd64.tar.gz" \
       | tar -xz -C /usr/local/bin actionlint \
    && echo "Bundled auxiliary tools: rea ${REA_VERSION}, jadx ${JADX_VERSION}, jadx-mcp ${JADX_MCP_VERSION}, awscli ${AWSCLI_VERSION}, actionlint ${ACTIONLINT_VERSION}"

COPY --from=cloudflare/cloudflared@sha256:6d91c121b803126f7a5344005d17a9324788fc09d305b6e2560ec6040a7ae283 /usr/local/bin/cloudflared /usr/local/bin/cloudflared

# Temurin JDK is self-contained; ship it from the runtimes stage
COPY --from=runtimes /opt/java /opt/java

COPY --from=runtimes /usr/local/bin/ /usr/local/bin/
COPY --from=runtimes /usr/local/lib/ /usr/local/lib/
COPY --from=runtimes /usr/local/go /usr/local/go
COPY --from=runtimes /root/.cargo /home/openchamber/.cargo
COPY --from=runtimes /root/.rustup /home/openchamber/.rustup
COPY --from=runtimes /opt/android-sdk /opt/android-sdk
COPY --from=runtimes /opt/gradle /opt/gradle
# Flutter SDK (pinned 3.47.9, engine artifacts precached, SDK patches applied).
# The patch files stay in the image so `piliplus-patches material` can restore
# material_ui patches on a fresh host-mounted pub cache before each build.
COPY --chown=1000:1000 --from=flutter /opt/flutter /opt/flutter
COPY --chown=1000:1000 --from=flutter /opt/piliplus-patches /opt/piliplus-patches
COPY --chmod=755 tool/apply-piliplus-patches.sh /usr/local/bin/piliplus-patches
# Container helpers that keep state and ad-hoc tooling alive across rebuilds:
# persist.map links CLI profiles/login caches into the mounted persist volume,
# openchamber-provision replays provision.d/*.sh, openchamber-doctor self-checks
# the bundle. They are read-only tools (root-owned), never state or secrets.
COPY --chmod=755 scripts/openchamber-bootstrap.sh /usr/local/bin/openchamber-bootstrap
COPY --chmod=755 scripts/openchamber-provision.sh /usr/local/bin/openchamber-provision
COPY --chmod=755 scripts/openchamber-doctor.sh /usr/local/bin/openchamber-doctor
COPY scripts/persist.map /usr/local/share/openchamber/persist.map
COPY scripts/provision/ /usr/local/share/openchamber/provision.d/
# .NET SDK is self-contained under /usr/share/dotnet
COPY --from=dotnet /usr/share/dotnet /usr/share/dotnet

ENV JAVA_HOME=/opt/java
ENV DOTNET_ROOT=/usr/share/dotnet
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1
ENV DOTNET_NOLOGO=1
ENV NPM_CONFIG_PREFIX=/home/openchamber/.npm-global
ENV PATH="${NPM_CONFIG_PREFIX}/bin:/usr/local/bin:/opt/jadx/bin:/opt/flutter/bin:${DOTNET_ROOT}:${JAVA_HOME}/bin:/opt/gradle/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:/usr/local/go/bin:/home/openchamber/.cargo/bin:${PATH}"
# Optional host-provided CLI directory (bind-mount host tools to /opt/extra-tools).
ENV PATH="/opt/extra-tools/bin:${PATH}"
ENV GOPATH=/home/openchamber/go
ENV RUSTUP_HOME=/home/openchamber/.rustup
ENV ANDROID_HOME=/opt/android-sdk
ENV NODE_ENV=production
ENV OPENCHAMBER_IMAGE_VERSION=${OPENCHAMBER_VERSION}
ENV OPENCODE_IMAGE_VERSION=${OPENCODE_VERSION}

RUN userdel bun \
    && groupadd -g 1000 openchamber \
    && useradd -u 1000 -g 1000 -m -s /bin/bash openchamber \
    && chown -R openchamber:openchamber /home/openchamber

# The flutter tool runs git inside /opt/flutter even for `flutter --version`;
# mark it safe system-wide so the image smoke test works for the runtime user
# (the flutter stage's --global config lands in root's home, not here).
RUN git config --system --add safe.directory /opt/flutter

USER openchamber

# Run the setup as the unprivileged user, like the upstream image does: creating
# these as root leaves them unwritable, and the CLI then fails at startup with
# EACCES when it tries to create ~/.local/share.
# REA's CLI and skill ship together in the npm package. Copy the skill into
# ~/.agents/skills (not ~/.config/opencode/skills: a symlink there is reported
# as unmanaged by `rea doctor`). The CLI lands at the exact path the persistent
# mcp.rea registration already points to.
RUN mkdir -p /home/openchamber/.npm-global \
    && git config --file /home/openchamber/.gitconfig --add safe.directory /opt/flutter \
    && mkdir -p /home/openchamber/.local /home/openchamber/.config /home/openchamber/.ssh \
    && npm config set prefix /home/openchamber/.npm-global \
    && npm install -g --allow-scripts=rea-agents rea-agents@${REA_VERSION} \
    && mkdir -p /home/openchamber/.agents/skills \
    && cp -R "${NPM_CONFIG_PREFIX}/lib/node_modules/rea-agents/skills/reverse-engineer-anything" /home/openchamber/.agents/skills/ \
    && command -v rea >/dev/null \
    && { pkg="${OPENCODE_PACKAGE}"; \
         if [ "${pkg}" = "auto" ]; then \
           ver="${OPENCHAMBER_VERSION}"; \
           if [ "${ver}" = "unknown" ] || [ -z "${ver}" ]; then ver="${OPENCHAMBER_REF#v}"; fi; \
           case "${ver}" in \
             1|1.*) pkg="opencode-ai" ;; \
             *)     pkg="@opencode/cli" ;; \
           esac; \
         fi; \
         echo "Installing OpenCode CLI from package: ${pkg} (version: ${OPENCODE_VERSION})"; \
         # npm 12 runs install scripts opt-in: without --allow-scripts the postinstall
         # is skipped, leaving the placeholder bin in place. The flag is allowed for
         # global installs; older npm ignores it and runs scripts by default.
         if [ "${OPENCODE_VERSION}" != "unknown" ]; then \
           npm install -g --allow-scripts="${pkg}" "${pkg}@${OPENCODE_VERSION}"; \
         else \
           npm install -g --allow-scripts="${pkg}" "${pkg}"; \
         fi; \
         # The CLI package ships a placeholder bin and links the real platform
         # binary in postinstall; its own verifyBinary only checks the exit code,
         # because the binary does not print a version here. Match that.
         if ! opencode --version >/dev/null 2>&1; then \
           echo "OpenCode CLI failed to run after installing ${pkg}@${OPENCODE_VERSION}." >&2; \
           exit 1; \
         fi; \
         echo "OpenCode CLI from ${pkg}@${OPENCODE_VERSION} runs as $(id -un)."; \
       }

# Audit trail: CI reads this back in the smoke test and the release body quotes
# it, so the notes describe what the image actually contains.
RUN printf 'bun=%s\nnode=%s\npython=%s\ngo=%s\nrust=%s\ngradle=%s\ngh=%s\ntea=%s\njava=17\ndotnet=8.0\nandroid_platform=%s\nandroid_build_tools=%s\nandroid_cmdline=%s\nopencode=%s@%s\nrea=%s\njadx=%s\njadx_mcp=%s\nawscli=%s\nactionlint=%s\nflutter=%s\npiliplus_patch=%s\n' \
      "${BUN_VERSION}" "${NODE_VERSION}" "${PYTHON_VERSION}" "${GO_VERSION}" "${RUST_VERSION}" "${GRADLE_VERSION}" \
      "${GH_VERSION}" "${TEA_VERSION}" "${ANDROID_PLATFORM_VERSION}" "${ANDROID_BUILD_TOOLS_VERSION}" \
      "${ANDROID_CMDLINE_VERSION}" "${OPENCODE_PACKAGE}" "${OPENCODE_VERSION}" \
      "${REA_VERSION}" "${JADX_VERSION}" "${JADX_MCP_VERSION}" "${AWSCLI_VERSION}" "${ACTIONLINT_VERSION}" \
      "${FLUTTER_VERSION}" "${PILIPLUS_PATCH_REF}" \
      > /home/openchamber/.toolchain-versions

LABEL org.opencontainers.image.title="OpenChamber" \
      org.opencontainers.image.description="OpenChamber web interface for OpenCode" \
      org.opencontainers.image.source="https://github.com/wx2020/openchamber-docker" \
      org.opencontainers.image.url="https://github.com/openchamber/openchamber" \
      org.opencontainers.image.version="${OPENCHAMBER_VERSION}" \
      org.opencontainers.image.revision="${OPENCHAMBER_REF}" \
      org.opencontainers.image.licenses="MIT" \
      org.openchamber.opencode.version="${OPENCODE_VERSION}"
# Upstream's docker-entrypoint.sh has shipped a stale CLI path (v2.8.1/v2.8.2
# point at packages/web/build/bin/cli.js while the CLI actually lives at
# packages/web/bin/cli.js). Resolve the real path from the built artifacts and
# patch it here, so any future upstream script edit cannot reintroduce a dead
# path silently. --chown is required because USER openchamber cannot write a
# root:root COPY'd file.
COPY --chown=openchamber:openchamber --from=source /src/scripts/docker-entrypoint.sh /home/openchamber/openchamber-entrypoint.sh
COPY --from=deps /app/node_modules ./node_modules
COPY --from=deps /app/packages/web/node_modules ./packages/web/node_modules
COPY --from=builder /app/package.json ./package.json
COPY --from=builder /app/packages/web/package.json ./packages/web/package.json
COPY --from=builder /app/packages/web/bin ./packages/web/bin
COPY --from=builder /app/packages/web/server ./packages/web/server
COPY --from=builder /app/packages/web/dist ./packages/web/dist
COPY --from=builder /app/packages/web/public ./packages/web/public
COPY --from=builder /app/packages/sdk/package.json ./packages/sdk/package.json
COPY --from=builder /app/packages/sdk/dist ./packages/sdk/dist
# v2.10.0 added @openchamber/account-core as a workspace package. Bun resolves
# it through packages/web/node_modules/@openchamber/account-core -> ../../account-core,
# so the runtime image must carry its built dist as well (release run
# 49462453754 died at real-startup smoke with "Cannot find module").
COPY --from=builder /app/packages/account-core/package.json ./packages/account-core/package.json
COPY --from=builder /app/packages/account-core/dist ./packages/account-core/dist

# Patch the upstream entrypoint only after every artifact is in place: resolve
# the real CLI path from the built tree and fail loudly if the patch did not
# land (a future upstream script change cannot reintroduce a dead path).
RUN set -eu; \
    cli_rel="$(cd /home/openchamber && find packages/web -path '*/node_modules' -prune -o -path '*/bin/cli.js' -print -quit)"; \
    test -n "${cli_rel}" || { echo 'No packages/web/**/bin/cli.js found in image' >&2; exit 1; }; \
    sed -i "s#packages/web/[A-Za-z0-9_/]*bin/cli.js#${cli_rel}#g" /home/openchamber/openchamber-entrypoint.sh; \
    grep -q "bun ${cli_rel}" /home/openchamber/openchamber-entrypoint.sh || { echo 'Entrypoint CLI path patch failed' >&2; exit 1; }; \
    grep -q '^echo "\[entrypoint\] starting\.\.\."$' /home/openchamber/openchamber-entrypoint.sh \
      || { echo 'Entrypoint bootstrap hook: start marker not found' >&2; exit 1; }; \
    hook='if [ -x /usr/local/bin/openchamber-bootstrap ]; then /usr/local/bin/openchamber-bootstrap || echo "[entrypoint] warning: bootstrap failed, continuing" >\&2; fi'; \
    sed -i "/^echo \"\\[entrypoint\\] starting\\.\\.\\.\"\$/i ${hook}" /home/openchamber/openchamber-entrypoint.sh; \
    grep -q '/usr/local/bin/openchamber-bootstrap' /home/openchamber/openchamber-entrypoint.sh \
      || { echo 'Entrypoint bootstrap hook patch failed' >&2; exit 1; }; \
    sh -n /home/openchamber/openchamber-entrypoint.sh

EXPOSE 3000
ENTRYPOINT ["sh", "/home/openchamber/openchamber-entrypoint.sh"]
