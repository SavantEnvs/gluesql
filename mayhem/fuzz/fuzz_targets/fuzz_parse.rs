// mayhem/fuzz — ADDITIVE cargo-fuzz targets. GlueSQL ships NO upstream fuzz harness at all
// (there is no fuzz/ crate in the repo), so both targets here port real API surface into new,
// purpose-built harnesses; nothing upstream is touched.
//
// fuzz_parse: the SHALLOW, WIDE target. Feeds raw bytes through the tokenizer/parser
// (`gluesql_core::parse_sql::parse`, which wraps `sqlparser` under a fixed PostgreSqlDialect)
// and then GlueSQL's own AST-to-AST `translate` layer (`gluesql_core::translate::translate`),
// which does semantic/shape validation (rejecting unsupported clauses, resolving literals,
// etc.) without touching any storage. No table, no execution — this is pure syntax + shape
// validation, so it runs fast and explores broad grammar surface.
#![no_main]

use gluesql_core::{parse_sql::parse, translate::translate};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    // Lossy UTF-8 conversion (not a UTF-8-valid check-and-skip) so every byte sequence
    // libFuzzer generates exercises the tokenizer, not just the valid-UTF-8 subset.
    let sql = String::from_utf8_lossy(data);

    let Ok(statements) = parse(sql.as_ref()) else {
        return;
    };
    for statement in &statements {
        let _ = translate(statement);
    }
});
