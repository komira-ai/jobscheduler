# =============================================================================
# migrations.mojo: the text of the two embedded migration files.
#
# The port of the `include_str!` of `EMBEDDED` in
# crates/js-state/src/postgres/schema.rs: `MIGRATION_0001` is the text of
# migrations/0001_state.sql and `MIGRATION_0002` of
# migrations/0002_writer_generation.sql, byte for byte (the final newline
# included): a database records a migration by number and name, and the tests
# hold the SHA-256 of each text.
#
# Differences from the Rust code: Mojo has no `include_str!`, so each file's
# lines are written out here as string literals, one per line, each ending in
# `\n`.
# =============================================================================

comptime MIGRATION_0001 = (
    "-- kbf-migration: expand\n"
    "-- The state store's tables (docs/design/architecture-v2.md section 4.3): the key/value\n"
    "-- rows, the change feed, the counters, the commit head and the revision sequence. Names\n"
    "-- are unqualified; the runner sets the search path to the store's schema.\n"
    "CREATE TABLE kv (\n"
    "    key text COLLATE \"C\" PRIMARY KEY,\n"
    "    value bytea NOT NULL,\n"
    "    version bigint NOT NULL,\n"
    "    expires_us bigint);\n"
    "CREATE INDEX kv_expiry ON kv (expires_us) WHERE expires_us IS NOT NULL;\n"
    "CREATE TABLE feed (\n"
    "    rev bigint PRIMARY KEY,\n"
    "    key text NOT NULL,\n"
    "    kind smallint NOT NULL,\n"
    "    value bytea);\n"
    "CREATE TABLE counters (\n"
    "    name text PRIMARY KEY,\n"
    "    value bigint NOT NULL);\n"
    "CREATE TABLE head (\n"
    "    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),\n"
    "    rev bigint NOT NULL);\n"
    "INSERT INTO head (rev) VALUES (0);\n"
    "CREATE SEQUENCE rev_seq;\n"
)

comptime MIGRATION_0002 = (
    "-- kbf-migration: expand\n"
    "-- The writer generation (one row): the writer lock's holder increments it as it takes the\n"
    "-- lock, and the holder's store checks it, held shared, in every commit, so a writer that\n"
    "-- lost the lock commits nothing once another has taken it. A release that does not fence\n"
    "-- never reads it.\n"
    "CREATE TABLE writer_generation (\n"
    "    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),\n"
    "    generation bigint NOT NULL);\n"
    "INSERT INTO writer_generation (generation) VALUES (0);\n"
)
