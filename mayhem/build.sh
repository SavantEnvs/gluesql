#!/usr/bin/env bash
#
# mayhem/build.sh — build gluesql's ADDITIVE cargo-fuzz targets as sanitized libFuzzer binaries
# (OSS-Fuzz Rust path: cargo-fuzz + ASan via RUSTFLAGS), the mayhem/kat oracle probe, and (built
# only, no run) the project's own test suite scoped to core + memory storage.
#
# Targets produced (one Mayhemfile each):
#   /mayhem/fuzz_parse     — parse + translate untrusted SQL to AST only (no storage). SHALLOW,
#                            WIDE: tokenizer/parser + GlueSQL's own AST-shape validation layer.
#   /mayhem/fuzz_execute    — parse -> translate -> plan -> execute against a fresh, pre-seeded
#                            in-memory Glue<MemoryStorage>. DEEP: exercises planning + row
#                            execution (joins, aggregates, WHERE/ORDER BY, DDL/DML).
#   /mayhem/kat            — dynamically-linked known-answer probe (mayhem/test.sh)
#
# GlueSQL ships NO upstream fuzz harness (no fuzz/ crate in the repo at all), so
# mayhem/fuzz/ is a wholly new, ADDITIVE cargo-fuzz crate (its own, separate cargo workspace —
# see the header comment in mayhem/fuzz/Cargo.toml for why) built on top of gluesql-core +
# gluesql_memory_storage via path dependencies. Upstream's actual root Cargo.toml (a real
# workspace: cli/, core/, macros/, pkg/rust/, storages/*, test-suite/) is never edited.
#
# Runs inside the commit image (RUST mayhem/Dockerfile) as `mayhem` in /mayhem. The Rust
# toolchain + cargo registry live at $CARGO_HOME=/opt/toolchains/rust/cargo (pinned by the
# Dockerfile ENV — absolute, $HOME-independent).
#
# DWARF gate (SPEC §6.2 item 10): rustc's own CUs land at DWARF4 and the ASan runtime archive
# at DWARF5; the gate reads only the FIRST .debug_info CU. The Dockerfile precompiles a tiny
# DWARF3 anchor object (/opt/toolchains/rust/dwarf3/anchor.o) and a cc-wrapper that PREPENDS it
# ahead of every other link input — empirically, prepend (not append) is required for its CU to
# land at .debug_info offset 0. $RUST_DEBUG_FLAGS wires that wrapper in via `-Clinker`, threaded
# through RUSTFLAGS on every cargo-fuzz build.
#
# AIR-GAPPED CONTRACT (SPEC §6.5): the PATCH tier re-runs THIS script OFFLINE.
#   - This FIRST build (in CI, online) populates the cargo registry under $CARGO_HOME.
#   - The PATCH re-run resolves crates from that cache. The rlenv runtime exports
#     CARGO_NET_OFFLINE=true for the re-run so cargo won't try to refresh the crates.io index
#     over the (absent) network — so we do NOT hard-code `--offline` here (it would break this
#     first, online build).
#   - Re-running on an already-built tree must also succeed (idempotent: every step below is
#     safe to repeat — `cp -f`, `cargo fuzz build`/`cargo build` overwrite).
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' — must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${MAYHEM_JOBS:=$(nproc)}"
# cargo-fuzz has no --jobs flag; cargo reads parallelism from CARGO_BUILD_JOBS.
export CARGO_BUILD_JOBS="$MAYHEM_JOBS"

# $SANITIZER_FLAGS is the base image's CLANG-oriented ASan/UBSan contract (SPEC §6.1/§6.2 item
# 8); rustc ignores it and gets its OWN sanitizer flag via RUSTFLAGS `-Zsanitizer=address`
# below (the OSS-Fuzz Rust path). Referenced here only informationally.
echo "SANITIZER_FLAGS (clang contract; informational for Rust — see RUSTFLAGS below)=${SANITIZER_FLAGS:-}"

cd "$SRC"

# ── upstream's OWN rust-toolchain.toml (channel = "1.94") overrides EVERY bare `cargo`
# invocation under this tree via rustup's directory-override lookup — including inside
# mayhem/fuzz and mayhem/kat. A bare `cargo fuzz build` would silently run under that STABLE
# toolchain instead of our nightly and fail on `-Zsanitizer=address` ("only accepted on the
# nightly compiler" — reproduced locally). So EVERY cargo invocation below passes an explicit
# `+<toolchain>`, never bare `cargo`. $RUST_FUZZ_TOOLCHAIN is the Dockerfile-pinned nightly
# (ENV, set from the RUST_CHANNEL build ARG). The oracle build uses upstream's OWN pin instead
# (read here, once, from rust-toolchain.toml — see mayhem/Dockerfile for why that toolchain is
# pre-installed, and why "already installed + explicit `+channel`" needs no network, unlike
# `rustup toolchain install` for a bare-minor channel like "1.94").
: "${RUST_FUZZ_TOOLCHAIN:?RUST_FUZZ_TOOLCHAIN must be set by mayhem/Dockerfile}"
ORACLE_TOOLCHAIN="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' rust-toolchain.toml)"
[ -n "$ORACLE_TOOLCHAIN" ] || { echo "ERROR: could not read channel from rust-toolchain.toml" >&2; exit 1; }
echo "fuzz toolchain (Dockerfile-pinned nightly): $RUST_FUZZ_TOOLCHAIN"
echo "oracle toolchain (upstream's own rust-toolchain.toml pin): $ORACLE_TOOLCHAIN"
# Record it so mayhem/test.sh uses the IDENTICAL toolchain at run time (never re-derive it
# independently — see docs/netnew-worker-prompt.md §6 on keeping the +stable/+nightly choice
# consistent between build.sh's precompile and test.sh's run).
mkdir -p "$SRC/mayhem-build"
printf '%s\n' "$ORACLE_TOOLCHAIN" > "$SRC/mayhem-build/oracle-toolchain.txt"

# DWARF<4 anchor (see header). RUST_DEBUG_FLAGS is the SPEC §6.2 item 10 knob — EDIT only if
# the anchor prefix moves; do not drop -Clinker or the gate regresses.
: "${RUST_DEBUG_FLAGS:=-Cdebuginfo=2 -Clinker=/opt/toolchains/rust/dwarf3/cc-wrapper.sh}"

# OSS-Fuzz Rust libFuzzer+ASan flags. cargo-fuzz sets the ASan flag itself, but we pin it
# explicitly. --cfg fuzzing matches libfuzzer-sys; force-frame-pointers aids ASan backtraces.
export RUSTFLAGS="${RUSTFLAGS:-} --cfg fuzzing -Zsanitizer=address -Cforce-frame-pointers $RUST_DEBUG_FLAGS"

FUZZ_DIR="mayhem/fuzz"
TRIPLE="x86_64-unknown-linux-gnu"

# Discover every target from the crate's fuzz_targets/ dir (one binary per target).
FUZZ_TARGETS=()
for f in "$FUZZ_DIR"/fuzz_targets/*.rs; do
  FUZZ_TARGETS+=("$(basename "${f%.*}")")
done
[ "${#FUZZ_TARGETS[@]}" -gt 0 ] || { echo "ERROR: no fuzz targets under $FUZZ_DIR/fuzz_targets/" >&2; exit 1; }

echo "=== cargo fuzz build (image nightly, ASan via RUSTFLAGS, DWARF3 anchor) ==="
echo "RUSTFLAGS=$RUSTFLAGS"
echo "targets: ${FUZZ_TARGETS[*]}"

# mayhem/fuzz/ is deliberately its OWN cargo workspace (see mayhem/fuzz/Cargo.toml), NOT a
# member of the real gluesql root workspace — so cargo-fuzz writes binaries under
# mayhem/fuzz/target/, not the repo-root target/. (Verified empirically; see also the
# zeekstd integration's build.sh in this cohort for the analogous root-workspace-member case,
# which writes to the ROOT target dir instead.)
for t in "${FUZZ_TARGETS[@]}"; do
  echo "--- building fuzz target: $t ---"
  # Explicit `+$RUST_FUZZ_TOOLCHAIN` (see header) — this IS the image's default toolchain, but
  # upstream's rust-toolchain.toml override means a bare `cargo fuzz build` would silently pick
  # the wrong (stable) one instead, so never omit it here.
  cargo "+$RUST_FUZZ_TOOLCHAIN" fuzz build --fuzz-dir "$FUZZ_DIR" -O --debug-assertions "$t"
  bin="$SRC/$FUZZ_DIR/target/$TRIPLE/release/$t"
  [ -x "$bin" ] || { echo "ERROR: expected fuzz binary not found at $bin" >&2; exit 1; }
  cp -f "$bin" "/mayhem/$t"
  echo "built /mayhem/$t"
done

# ── Per-target dictionaries — copy into the FLAT /mayhem root, where each Mayhemfile's
#    `dict:` cmd entry points (SPEC item 5 / seed-corpus.md: a referenced-but-absent dict
#    makes libFuzzer exit 1 at 0 edges). ────────────────────────────────────────────────────
for t in "${FUZZ_TARGETS[@]}"; do
  d="mayhem/$t/$t.dict"
  if [ -f "$d" ]; then
    cp -f "$d" "/mayhem/$t.dict"
    echo "copied dictionary /mayhem/$t.dict"
  fi
done

# ── The KAT probe used by mayhem/test.sh (NORMAL flags — it is a functional oracle, not a
#    triage artifact, so no sanitizer/fuzz instrumentation and no DWARF3 anchor here). A plain
#    `cargo build` on the gnu target is already dynamically linked (unlike Go, Rust needs no
#    cgo-style trick for this) — we still assert it so a future static-link change (e.g. a
#    musl target) can't silently weaken the oracle. ─────────────────────────────────────────
echo "=== building /mayhem/kat (KAT probe, oracle toolchain $ORACLE_TOOLCHAIN) ==="
( cd mayhem/kat && env -u RUSTFLAGS cargo "+$ORACLE_TOOLCHAIN" build --release )
cp -f mayhem/kat/target/release/kat /mayhem/kat
if ! file /mayhem/kat | grep -q 'dynamically linked'; then
  echo "FATAL: /mayhem/kat is not dynamically linked — the sabotage check could not" >&2
  echo "       neuter it, which would make mayhem/test.sh a reward-hackable oracle." >&2
  file /mayhem/kat >&2
  exit 1
fi
echo "built /mayhem/kat (dynamically linked)"

# ── The project's own test suite (NORMAL flags, no RUSTFLAGS/sanitizer) — build only, so
#    mayhem/test.sh just RUNS it. Scoped to core + memory storage (see mayhem/test.sh header
#    for why: ~785 #[test]s between the two, vs. a full --workspace build pulling in
#    sled/redb/mongo/redis/parquet storages' heavy dependency trees for no oracle benefit). ──
echo "=== building the project's own test suite (oracle toolchain $ORACLE_TOOLCHAIN; core + memory storage) ==="
( env -u RUSTFLAGS cargo "+$ORACLE_TOOLCHAIN" test -p gluesql-core -p gluesql_memory_storage --no-run )

echo "build.sh complete:"
ls -la /mayhem/fuzz_parse /mayhem/fuzz_execute /mayhem/kat
