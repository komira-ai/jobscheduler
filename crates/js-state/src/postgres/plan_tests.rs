//! The plans of the statements that read the keys under a prefix: in a table holding many
//! keys on both sides of the prefix, each walks the primary key's index between a lower
//! and an upper bound, in the generic plan the server may choose for a prepared statement
//! after a few calls, and reads no other row.

use postgres::Statement;

use super::session::Statements;
use super::{PostgresConfig, PostgresStore};

/// The prefix whose plans are asked for.
const PREFIX: &str = "alloc/";

/// How many keys each of [`FILLERS`] holds.
const PER_FILLER: i32 = 50_000;

/// Prefixes around [`PREFIX`]: `aa/` and `alloc.` sort before it (`.` is before `/`),
/// `alloc0` and `job/` after it.
const FILLERS: [&str; 4] = ["aa/", "alloc.", "alloc0", "job/"];

/// The statements under test, by name: the prefix scan and both claims, each in the form a
/// prefix with an upper bound runs.
fn under_prefix(st: &Statements) -> [(&'static str, &Statement); 3] {
    [
        ("scan", &st.scan.bounded),
        ("claim", &st.claim.bounded),
        ("claim_waiting", &st.claim_waiting.bounded),
    ]
}

/// A store on a fresh schema whose `kv` holds [`PER_FILLER`] keys under each filler prefix
/// and a thousand under [`PREFIX`], written in key order, with the table's statistics taken.
fn filled(schema: &str) -> PostgresStore {
    let url = js_testkit::database::server_url();
    let config = PostgresConfig::parse(&url)
        .and_then(|config| config.with_schema(schema))
        .expect("a usable URL and schema");
    let mut client = postgres::Client::connect(&url, postgres::NoTls).expect("connects");
    client
        .batch_execute(&format!("DROP SCHEMA IF EXISTS {schema} CASCADE"))
        .expect("a clean schema");
    super::schema::apply(&config, &super::schema::embedded(), super::schema::latest())
        .expect("the installer's step");
    let fill = format!(
        "INSERT INTO {schema}.kv (key, value, version, expires_us) \
         SELECT p || lpad(n::text, 9, '0'), '\\x00'::bytea, 1, NULL \
         FROM unnest($1::text[], $2::int4[]) AS f(p, how_many), generate_series(1, how_many) AS n \
         ORDER BY 1"
    );
    let mut prefixes = vec![PREFIX];
    let mut counts = vec![1_000];
    prefixes.extend(FILLERS);
    counts.extend([PER_FILLER; FILLERS.len()]);
    client
        .execute(&fill, &[&prefixes, &counts])
        .expect("fills the table");
    client
        .batch_execute(&format!("ANALYZE {schema}.kv"))
        .expect("takes the statistics");
    PostgresStore::open(&config).expect("opens")
}

/// The name the server knows a prepared statement by. The client keeps it to itself, but
/// its `Debug` form starts with it: `Statement { name: "s3", params: ... }`.
fn server_name(statement: &Statement) -> String {
    let debug = format!("{statement:?}");
    debug
        .split('"')
        .nth(1)
        .unwrap_or_else(|| panic!("a statement's Debug form names it, said {debug}"))
        .to_owned()
}

/// The generic plan of the prepared statement `statement` on its session, one line a row.
fn generic_plan(client: &mut super::conn::Conn, statement: &Statement) -> Vec<String> {
    let nulls = vec!["NULL"; statement.params().len()].join(", ");
    client
        .batch_execute("SET plan_cache_mode = force_generic_plan")
        .expect("sets the plan mode");
    let rows = client
        .query(
            &format!("EXPLAIN EXECUTE {}({nulls})", server_name(statement)),
            &[],
        )
        .expect("explains the statement");
    client
        .batch_execute("RESET plan_cache_mode")
        .expect("resets the plan mode");
    rows.iter()
        .map(|row| row.get::<_, String>(0).trim().to_owned())
        .collect()
}

// Catches a statement over a prefix whose conditions the index cannot bound above (such as
// `key >= $1 AND starts_with(key, $1)`): its generic plan reads every key past the prefix
// (a sequential scan of the table, or an index scan from the prefix to the table's end).
// Each must be an index scan of the primary key whose index condition is the prefix below
// and its successor, the statement's last parameter, above.
#[test]
fn each_prefix_statement_walks_the_index_between_the_prefix_and_its_successor() {
    let store = filled("kbf_unit_prefix_plans");
    store
        .read(|s| {
            for (name, statement) in under_prefix(&s.st) {
                let plan = generic_plan(&mut s.client, statement);
                let upper = statement.params().len();
                assert!(
                    plan.iter().all(|line| !line.contains("Seq Scan")),
                    "{name}: no sequential scan, planned {plan:#?}"
                );
                assert!(
                    plan.iter()
                        .any(|line| line.contains("Index Scan using kv_pkey on kv")
                            || line.contains("Index Only Scan using kv_pkey on kv")),
                    "{name}: an index scan of the primary key, planned {plan:#?}"
                );
                let conds: Vec<&String> = plan
                    .iter()
                    .filter(|line| line.starts_with("Index Cond:"))
                    .collect();
                assert_eq!(
                    conds,
                    [&format!("Index Cond: ((key >= $1) AND (key < ${upper}))")],
                    "{name}: the index is bounded by the prefix below and its successor above, planned {plan:#?}"
                );
            }
            Ok(())
        })
        .expect("the plans are read");
}
