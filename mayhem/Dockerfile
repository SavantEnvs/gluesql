# syntax=docker/dockerfile:1.7
#
# Commit-image Dockerfile — RUST target (cargo / cargo-fuzz) for gluesql/gluesql. Builds ON TOP
# of the org base (ghcr.io/savantenvs/base) — clang is needed both to link the ASan-instrumented
# cargo-fuzz binaries and to compile the DWARF3 anchor object below — adding a pinned Rust
# nightly + cargo-fuzz under /opt/toolchains/rust, then runs the repo's mayhem/build.sh.
#
# GlueSQL is a pure-Rust embeddable SQL engine (workspace: core/, storages/*, cli/,
# test-suite/). It ships NO upstream fuzz harness at all, so mayhem/fuzz/ (an ADDITIVE
# libfuzzer-sys crate) and mayhem/kat/ (the oracle probe) are both new, isolated cargo
# workspaces layered on top — see the header comment in mayhem/fuzz/Cargo.toml for why each
# needs its own empty `[workspace]` table even though the real gluesql root Cargo.toml is
# itself a workspace.
#
# WHY a Rust-specific template (SPEC §6.2 items 8/9, §6.5):
#   The Rust toolchain and its package cache (the cargo registry) are NOT in the base. We
#   install them at a FIXED, $HOME-independent prefix (/opt/toolchains/rust) and pin
#   CARGO_HOME/RUSTUP_HOME there as ENV, so the cargo registry the FIRST (online) build
#   populates is found again — by the SAME absolute CARGO_HOME — when the PATCH RL tier
#   re-runs build.sh with NO network.
#
# Build (from the repo root, on the `mayhem` branch):
#   DOCKER_BUILDKIT=1 docker build -f mayhem/Dockerfile \
#       --build-arg COMMIT=$(git rev-parse HEAD) \
#       [--build-arg SOURCE_DATE_EPOCH=$(date +%s)] -t gluesql-commit:test .

FROM ghcr.io/savantenvs/base:20260621

ARG COMMIT
ARG REPO_URL
# SOURCE_DATE_EPOCH stays an ARG (never an ENV — an empty ENV breaks clang). build.sh unsets it when empty.
ARG SOURCE_DATE_EPOCH
# Undefaulted (no '=') so the base ENV default flows through unless --build-arg overrides it.
ARG SANITIZER_FLAGS

# ── Rust toolchain @ a FIXED, lockable, $HOME-independent prefix ───────────────────────────
# Nightly is required for -Zsanitizer=address (the OSS-Fuzz Rust ASan path). Pinned by DATE
# for a reproducible build; nightly-2025-06-01 is the fleet-proven "doesn't ICE compiling
# common dev-deps under -Zsanitizer=address" pin (see docs/netnew-worker-prompt.md §6); we use
# the slightly newer nightly-2025-09-05 (also fleet-proven, on zeekstd in this same cohort),
# recent enough to build gluesql's `edition = "2024"` workspace comfortably.
ARG RUST_CHANNEL=nightly-2025-09-05
ARG CARGO_FUZZ_VERSION=0.12.0

ENV RUSTUP_HOME=/opt/toolchains/rust/rustup \
    CARGO_HOME=/opt/toolchains/rust/cargo \
    PATH=/opt/toolchains/rust/cargo/bin:${PATH} \
    RUST_FUZZ_TOOLCHAIN=${RUST_CHANNEL}

USER root
RUN install -d /opt/toolchains/rust \
 && curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs -o /tmp/rustup-init.sh \
 && sh /tmp/rustup-init.sh -y --no-modify-path --profile minimal \
        --default-toolchain "${RUST_CHANNEL}" \
 && rustup component add rust-src --toolchain "${RUST_CHANNEL}" \
 && cargo install cargo-fuzz --version "${CARGO_FUZZ_VERSION}" --locked \
 && rm -f /tmp/rustup-init.sh \
 # The commit build AND the air-gapped PATCH re-run run as `mayhem` (2000): it must read the
 # toolchain and read/refresh the cargo registry cache, so hand the whole prefix to 2000.
 && chown -R 2000:2000 /opt/toolchains/rust

# ── DWARF<4 anchor object (SPEC §6.2 item 10) ──────────────────────────────────────────────
# cargo-fuzz's ASan runtime archive and rustc's own code generation both emit CUs at
# DWARF4/5; Mayhem's triage reads DWARF<=3, and the gate reads the FIRST .debug_info CU only.
# Compile a tiny, real (non-empty — a CU DIE is only emitted when the TU defines something)
# translation unit at -gdwarf-3 once here; mayhem/build.sh links it in FIRST via a `-Clinker`
# cc-wrapper that PREPENDS this object ahead of every other link input — empirically, prepend
# (not append) is required for its CU to land at .debug_info offset 0, which is what
# `readelf --debug-dump=info | grep -m1 Version:` (the gate's check) reads.
RUN install -d /opt/toolchains/rust/dwarf3 \
 && printf 'int __mayhem_dwarf3_anchor;\n' > /tmp/anchor.c \
 && clang -g -gdwarf-3 -c /tmp/anchor.c -o /opt/toolchains/rust/dwarf3/anchor.o \
 && rm -f /tmp/anchor.c \
 && printf '#!/bin/sh\nexec clang /opt/toolchains/rust/dwarf3/anchor.o "$@"\n' \
        > /opt/toolchains/rust/dwarf3/cc-wrapper.sh \
 && chmod +x /opt/toolchains/rust/dwarf3/cc-wrapper.sh \
 && chown -R 2000:2000 /opt/toolchains/rust/dwarf3

# Source enters from the build CONTEXT (CI checkout): the FULL repo (incl. .git) → /mayhem.
USER mayhem
WORKDIR /mayhem
COPY --chown=2000:2000 . /mayhem

# ── upstream's OWN rust-toolchain.toml pins a second toolchain (STABLE, not our nightly) ──
# gluesql's repo root ships `rust-toolchain.toml` (channel = "1.94", an upstream file we never
# edit). rustup's directory-override lookup applies that file to EVERY cargo invocation
# anywhere under this tree — including our additive mayhem/fuzz and mayhem/kat crates — so a
# BARE `cargo fuzz build` here would silently run under upstream's stable 1.94 instead of the
# nightly this Dockerfile just installed, and die with "the option `Z` is only accepted on the
# nightly compiler" (confirmed empirically). Fix, applied in mayhem/build.sh / mayhem/test.sh:
# ALWAYS pass an explicit `+<toolchain>` — `+$RUST_FUZZ_TOOLCHAIN` for the fuzz/KAT builds,
# and `+<upstream's own pin>` for the oracle build/test (read dynamically from
# rust-toolchain.toml, so it tracks upstream automatically across a `sync`). That second
# toolchain must be installed HERE, online, one-time: `rustup toolchain install <channel>` for
# a bare-minor channel like "1.94" (no patch suffix) always performs an online
# "syncing channel updates" check to resolve the latest patch — which the air-gapped PATCH
# re-run cannot do — whereas a `+<channel>` reference to an ALREADY-installed toolchain needs
# no such check (verified empirically under `unshare -n`).
RUN STABLE_CHANNEL="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' rust-toolchain.toml)" \
 && [ -n "$STABLE_CHANNEL" ] || { echo "ERROR: could not read channel from rust-toolchain.toml" >&2; exit 1; } \
 && echo "installing upstream-pinned toolchain for the oracle build: $STABLE_CHANNEL" \
 && rustup toolchain install "$STABLE_CHANNEL" --profile minimal

# Populates $CARGO_HOME (online, this first build) and builds the sanitized fuzz target(s).
RUN bash mayhem/build.sh

# Run the project's functional suite at build time IF present (a failing suite fails the build).
RUN if [ -f mayhem/test.sh ]; then bash mayhem/test.sh; else echo "no mayhem/test.sh — repo ships no functional tests"; fi

LABEL org.opencontainers.image.source="${REPO_URL}" \
      org.opencontainers.image.revision="${COMMIT}" \
      rlenv.tier="commit" \
      rlenv.source_date_epoch="${SOURCE_DATE_EPOCH}" \
      rlenv.user="mayhem"

USER mayhem
WORKDIR /mayhem
