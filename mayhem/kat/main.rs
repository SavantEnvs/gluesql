// mayhem/kat — known-answer-test probe for mayhem/test.sh.
//
// WHY A SEPARATE BINARY (SPEC §6.3 anti-reward-hacking): `cargo test`'s own test-harness binary
// runs every #[test] in-process from a single entrypoint, so the sabotage shim's process-wide
// `_exit(0)` just looks like "the test binary produced no output" — easy to conflate with a
// build failure, and not a clean, unconditional, VALUE-asserting probe. `/mayhem/kat` is a
// small, purpose-built, dynamically-linked binary (mayhem/build.sh asserts `file` reports
// "dynamically linked") whose entire job is to run a FIXED sequence of SQL against a fresh
// in-memory database and print exact `KAT_<NAME>=<value>` lines. A neutered binary (the
// LD_PRELOAD shim `_exit(0)`s it before any of this runs) prints nothing, so every
// `grep -qxF` in test.sh fails — and a patch that stubs planning/execution to dodge a crash
// still can't reproduce these exact values.
//
// Fixed sequence (mirrors mayhem/fuzz/fuzz_targets/fuzz_execute.rs's seed table exactly):
//   CREATE TABLE users (id INTEGER, name TEXT, age INTEGER);
//   INSERT INTO users VALUES (1, 'alice', 30), (2, 'bob', 25), (3, 'carol', 40);
//
// Prints, matched EXACTLY by test.sh:
//   KAT_INSERTED=<n>             — rows reported by the INSERT payload
//   KAT_COUNT=<n>                — SELECT COUNT(*) FROM users
//   KAT_SUM=<n>                  — SELECT SUM(age) FROM users  (30 + 25 + 40 = 95)
//   KAT_NAME=<name>              — SELECT name FROM users WHERE id = 1  (planner filter/lookup)
//   KAT_PARSE_STMT_COUNT=<n>     — parse-only fact: statement-boundary splitting, no storage
use gluesql_core::{data::Value, executor::Payload, parse_sql::parse, prelude::Glue};
use gluesql_memory_storage::MemoryStorage;

fn exec_one(glue: &mut Glue<MemoryStorage>, sql: &str) -> Payload {
    let mut payloads = glue.execute(sql).unwrap_or_else(|e| {
        eprintln!("kat: execute failed for `{sql}`: {e}");
        std::process::exit(1);
    });
    if payloads.len() != 1 {
        eprintln!(
            "kat: expected exactly 1 payload for `{sql}`, got {}",
            payloads.len()
        );
        std::process::exit(1);
    }
    payloads.remove(0)
}

fn expect_single_value(payload: Payload, sql: &str) -> Value {
    match payload {
        Payload::Select { rows, .. } if rows.len() == 1 && rows[0].len() == 1 => {
            rows.into_iter().next().unwrap().into_iter().next().unwrap()
        }
        other => {
            eprintln!("kat: expected a single-row/single-column Select for `{sql}`, got {other:?}");
            std::process::exit(1);
        }
    }
}

fn main() {
    let storage = MemoryStorage::default();
    let mut glue = Glue::new(storage);

    exec_one(
        &mut glue,
        "CREATE TABLE users (id INTEGER, name TEXT, age INTEGER)",
    );

    let inserted = exec_one(
        &mut glue,
        "INSERT INTO users VALUES (1, 'alice', 30), (2, 'bob', 25), (3, 'carol', 40)",
    );
    let n_inserted = match inserted {
        Payload::Insert(n) => n,
        other => {
            eprintln!("kat: expected Payload::Insert, got {other:?}");
            std::process::exit(1);
        }
    };
    println!("KAT_INSERTED={n_inserted}");

    let count_sql = "SELECT COUNT(*) AS c FROM users";
    let count_payload = exec_one(&mut glue, count_sql);
    let count = match expect_single_value(count_payload, count_sql) {
        Value::I64(n) => n,
        other => {
            eprintln!("kat: expected I64 count, got {other:?}");
            std::process::exit(1);
        }
    };
    println!("KAT_COUNT={count}");

    let sum_sql = "SELECT SUM(age) AS s FROM users";
    let sum_payload = exec_one(&mut glue, sum_sql);
    let sum = match expect_single_value(sum_payload, sum_sql) {
        Value::I64(n) => n,
        other => {
            eprintln!("kat: expected I64 sum, got {other:?}");
            std::process::exit(1);
        }
    };
    println!("KAT_SUM={sum}");

    let name_sql = "SELECT name FROM users WHERE id = 1";
    let name_payload = exec_one(&mut glue, name_sql);
    let name = match expect_single_value(name_payload, name_sql) {
        Value::Str(s) => s,
        other => {
            eprintln!("kat: expected Str name, got {other:?}");
            std::process::exit(1);
        }
    };
    println!("KAT_NAME={name}");

    // Parse-only fact: no storage involved, exercises statement-boundary splitting.
    let stmts = parse("SELECT 1; SELECT 2; SELECT 3;").unwrap_or_else(|e| {
        eprintln!("kat: parse failed: {e}");
        std::process::exit(1);
    });
    println!("KAT_PARSE_STMT_COUNT={}", stmts.len());
}
