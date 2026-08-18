// fuzz_execute: the DEEP target. Runs untrusted SQL text all the way through
// parse -> translate -> plan -> execute (`Glue::execute`) against a fresh, in-memory
// `Glue<MemoryStorage>` pre-seeded with a small fixed table, so most statements actually
// touch planning + row execution (joins, aggregates, WHERE/ORDER BY, DDL/DML) instead of
// bottoming out immediately on "table not found".
//
// GlueSQL's `Glue::execute` is a plain synchronous function on this (current, 0.19.0)
// upstream snapshot — NOT async/`Future`-returning, so no `futures::executor::block_on` (or
// any executor dependency) is needed here, unlike older GlueSQL releases.
//
// MEMORY storage only (`gluesql_memory_storage::MemoryStorage`) — no filesystem writes, so
// this is safe under Mayhem's read-only image mount (SPEC 6.2 item 13).
#![no_main]

use gluesql_core::prelude::Glue;
use gluesql_memory_storage::MemoryStorage;
use libfuzzer_sys::fuzz_target;

// Keep a single fuzz iteration cheap to build/tear down and bound worst-case multi-statement
// blobs (a huge input can chain thousands of INSERTs into one call). Not a correctness
// requirement, just fuzzing hygiene.
const MAX_LEN: usize = 4096;

fuzz_target!(|data: &[u8]| {
    if data.is_empty() || data.len() > MAX_LEN {
        return;
    }
    let sql = String::from_utf8_lossy(data);

    // ── Hang guard (SPEC 6b) — see mayhem/fuzz_execute/known-findings/series-unbounded-size/
    // for the full writeup. `SERIES(n)` builds an `(1..=n)` row iterator with NO upper bound
    // on `n` (core/src/executor/query/source/series.rs::rows()); a plain `SELECT * FROM
    // SERIES(<huge n>)` with no LIMIT forces the executor to materialize on the order of `n`
    // rows into a Vec. Measured locally (release build, no ASan): SERIES(10_000_000) already
    // takes ~1.8s and SERIES(50_000_000) exceeds 5s: this only gets worse under an
    // ASan-instrumented fuzz binary and blocks the WHOLE campaign for one input (libFuzzer
    // cannot interrupt an in-flight iteration). This is a real upstream missing-bound bug, not
    // a false alarm — see the known-findings note for the one-line fix. Guard NARROWLY: only
    // skip execution (never parsing — see fuzz_parse) when the text contains "SERIES" together
    // with an 8-or-more-digit run (>= 10_000_000) anywhere, which is deliberately generous
    // toward still fuzzing small SERIES(..) calls (upstream's own test-suite fixtures use
    // SERIES(3) etc. — those keep getting fuzzed here) while cutting off the multi-ten-million
    // row case that actually stalls the run.
    if has_oversized_series_literal(&sql) {
        return;
    }

    let storage = MemoryStorage::default();
    let mut glue = Glue::new(storage);

    // Fixed seed schema + data: untrusted SQL drives planning/execution against a real,
    // non-empty catalog (a JOIN, an aggregate, or a WHERE has something to chew on) instead of
    // only ever hitting "table not found" on an empty database.
    let _ = glue.execute(
        "CREATE TABLE users (id INTEGER, name TEXT, age INTEGER); \
         INSERT INTO users VALUES (1, 'alice', 30), (2, 'bob', 25), (3, 'carol', 40);",
    );

    let _ = glue.execute(sql.as_ref());
});

fn has_oversized_series_literal(sql: &str) -> bool {
    if !sql.to_ascii_uppercase().contains("SERIES") {
        return false;
    }
    let mut digit_run = 0usize;
    for b in sql.bytes() {
        if b.is_ascii_digit() {
            digit_run += 1;
            if digit_run >= 8 {
                return true;
            }
        } else {
            digit_run = 0;
        }
    }
    false
}
