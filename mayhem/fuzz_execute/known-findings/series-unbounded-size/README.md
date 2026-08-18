# SERIES(n) has no upper bound on `n` — unbounded row materialization

**Found by:** manual code review while integrating the `fuzz_execute` Mayhem target
(the same class of issue `fuzz_execute`'s hang guard defends against; not a Mayhem-reported
crash, since we guard it in the harness before dispatch — see below).

**Cause:** `core/src/executor/query/source/series.rs::rows()`:

```rust
let value: Value = evaluate_stateless(None, &series.size)?.try_into()?;
let size: i64 = value.try_into()?;
if size < 0 {
    return Err(QueryError::InvalidSeriesSize(size).into());
}
let rows = (1..=size).map(...);
```

`size` is only checked against `< 0`. There is no upper bound, so a query such as

```sql
SELECT * FROM SERIES(10000000000)
```

builds a `(1..=10_000_000_000)` iterator and — because `SELECT` with no `LIMIT` fully
materializes its result into a `Vec<Row>` (`Payload::Select { rows: Vec<Vec<Value>>, .. }`) —
forces the executor to allocate/iterate on the order of `n` rows.

**Impact:** measured locally in a release build (no sanitizer, no fuzzing overhead), against
`gluesql-core` directly:

| `n` in `SERIES(n)` | wall time |
| --- | --- |
| 1,000,000 | 0.19s |
| 10,000,000 | 1.8s |
| 50,000,000 | did not finish in 5s (timed out) |

An ASan-instrumented build (what actually runs under Mayhem/libFuzzer) is meaningfully slower
again. libFuzzer's default per-input timeout is 1200s and it cannot interrupt an in-flight
iteration, so a single `SERIES(<huge n>)` input — trivially discoverable by mutation, since it's
just a digit run after a keyword — can stall an entire fuzzing campaign (this is exactly the
class of finding `docs/netnew-worker-prompt.md` §6b calls out). Depending on how large `n` gets
before the loop finishes, this resolves either as a very slow query or (for large enough `n`) an
OOM abort once the accumulated `Vec<Row>` exceeds available memory / libFuzzer's `-rss_limit_mb`
— i.e., this is a genuine resource-exhaustion bug, not a benign slow path.

**Suggested upstream fix:** clamp `size` to a sane maximum in `rows()`, analogous to the
existing negative-size rejection, e.g.:

```rust
const MAX_SERIES_SIZE: i64 = 10_000_000; // or whatever the project considers reasonable
if size < 0 || size > MAX_SERIES_SIZE {
    return Err(QueryError::InvalidSeriesSize(size).into());
}
```

**Why this is guarded, not left to crash freely (SPEC §6b):** this is a genuine
non-terminating/resource-exhaustion *precondition*, not a normal crash — one such input burns
the whole campaign instead of being recorded and moved past. `mayhem/fuzz/fuzz_targets/fuzz_execute.rs`
therefore skips *execution* (never parsing/translation — `fuzz_parse` still fuzzes `SERIES(...)`
freely) for any input containing `SERIES` together with an 8-or-more-digit run, which only cuts
off the multi-ten-million-row case while leaving small `SERIES(..)` calls (as used throughout
upstream's own `test-suite/fixtures/series.sql`) fuzzable. No reproducer is kept under
`mayhem/fuzz_execute/testsuite/` (seeds are replayed every run — a slow/hanging seed would stall
every future run too).
