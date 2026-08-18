# SPLICE(list, begin, end, ...) panics when begin > end (usize subtraction overflow)

**Found by:** `fuzz_execute`, within ~30s of fuzzing the freshly-integrated target locally
(seed corpus + dictionary, `-debug-assertions` build — the same flags `mayhem/build.sh` uses).

**Reproducer:** `repro.sql` in this directory (the raw, un-minimized fuzzer artifact). Minimized:

```sql
SELECT SPLICE(CAST('[1,2,3]' AS LIST), 4, 2)
```

**Crash:**

```
thread '<unnamed>' panicked at core/src/executor/evaluate/function.rs:1069:44:
attempt to subtract with overflow
```

stack: `splice` -> `evaluate_function` -> `evaluate_inner` -> `evaluate` -> ... -> `execute_query`

**Cause:** `core/src/executor/evaluate/function.rs`, `splice()`:

```rust
let begin_index = eval_to_int(name, begin_index)?.max(0);
let begin_index = usize::try_from(begin_index)...;
let end_index = eval_to_int(name, end_index)?.max(0);
let end_index = usize::try_from(end_index)...;

let (left, right) = {
    let mut list_iter = list_data.into_iter();
    let left: Vec<_> = list_iter.by_ref().take(begin_index).collect();
    let right: Vec<_> = list_iter.skip(end_index - begin_index).collect();  // <-- here
    (left, right)
};
```

`begin_index` and `end_index` are each independently clamped to `>= 0` and converted to
`usize`, but nothing checks `end_index >= begin_index` before computing
`end_index - begin_index`. When the caller passes `begin > end` (`SPLICE(list, 4, 2)`), this
`usize` subtraction underflows:

- **Debug-assertions build (this is what `mayhem/build.sh` produces via `--debug-assertions`,
  and what OSS-Fuzz-style Rust fuzz builds always use):** panics ("attempt to subtract with
  overflow"), which `libfuzzer-sys` reports as a crash (`SUMMARY: libFuzzer: deadly signal`).
- **Release build without debug-assertions** (verified separately, not the fuzz build): the
  subtraction silently wraps to a huge `usize`, `.skip(huge)` just drains the rest of the
  iterator, and `SPLICE` returns `[1, 2, 3]` unchanged — a *silent wrong-answer* for an
  out-of-order range, not just a debug-only crash.

**Impact:** a query containing `SPLICE` with a caller-supplied `begin > end` reaches this path
directly (no other validation rejects it first) — denial of service (process abort) on a
debug-assertions build, or silently wrong results on a release build.

**Suggested upstream fix:** validate `end_index >= begin_index` (or clamp
`end_index = end_index.max(begin_index)`) before the subtraction, returning a proper
`EvaluateError` for an inverted range — analogous to how `begin_index`/`end_index` are already
validated for negativity a few lines above.

**Not guarded in the harness:** this is a normal crash (a real upstream bug), not a
non-terminating precondition — `fuzz_execute` intentionally does NOT suppress it (SPEC §6b:
"do NOT guard crashes or OOMs"). The reproducer is kept here, not under
`mayhem/fuzz_execute/testsuite/` (seeds are replayed every run; a crashing seed would fail
every future run's regression pass instead of being triaged once).
