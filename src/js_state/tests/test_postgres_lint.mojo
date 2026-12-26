# =============================================================================
# test_postgres_lint.mojo: the Postgres back end's migrations and their lint,
# which need no server: the lint of a migration file, the refusals of
# `Migration`, the start check (`judge`), the numbering of a set, the texts of
# `Outcome` and `SchemaError`, and the identity of the embedded files.
#
# Ports the tests of crates/js-state/src/postgres/schema_tests.rs
# (`every_embedded_migration_is_numbered_in_order_and_expand_only`,
# `an_extension_continues_the_numbering_and_leaves_the_base_as_it_was`,
# `an_extension_that_repeats_or_skips_a_number_is_refused`,
# `an_expand_migration_that_removes_or_changes_something_is_refused`,
# `an_expand_migration_that_can_still_break_the_serving_release_is_refused`,
# `additive_statements_pass_and_words_in_text_or_comments_do_not_count`,
# `transaction_control_and_dynamic_sql_are_refused_even_in_a_contract_step`,
# `a_migration_must_say_what_kind_it_is`,
# `a_contract_step_may_drop_but_is_not_an_expand_step`,
# `a_schema_behind_the_newest_but_in_range_is_accepted`,
# `a_migration_reports_its_name_and_the_kind_text_recorded`,
# `the_outcome_says_created_current_or_migrated`,
# `the_scanner_handles_nested_comments_doubled_quotes_and_unterminated_text`,
# `alter_type_beside_create_is_not_a_type_change_and_nested_updates_are_refused`,
# `a_unique_index_on_a_table_with_a_quoted_name_is_refused`) and of
# crates/js-state/tests/migration_identity.rs (the three tests of the
# migrations' identity).
#
# Differences from the Rust tests:
# - an error is compared by its text (`String(error)`), which is the Rust
#   `Display` text byte for byte, so each refusal is pinned by its message;
# - the SHA-256 of an embedded file is computed with komira's `crypto`, and the
#   file texts `MIGRATION_0001` and `MIGRATION_0002` are also compared byte for
#   byte with the files this package's BUCK file stages in `migrations/` (the
#   Rust crate's own files), so a copy that drifted from them fails here;
# - the Rust test of the connect settings (`connect_settings`, a `postgres`
#   crate type) has no Mojo counterpart: `CONNECT_LIMIT_NS` is asserted to be
#   10 s, and the dial itself is tested with a server;
# - the Rust `Migration` has no public `sql` accessor, and neither has this one:
#   an extended set is compared by version, name and kind.
# =============================================================================

from crypto import sha256
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_state.postgres.lint import lint
from js_state.postgres.migrations import MIGRATION_0001, MIGRATION_0002
from js_state.postgres.schema import (
    CONNECT_LIMIT_NS,
    Kind,
    MIN_SUPPORTED,
    Migration,
    Outcome,
    SchemaError,
    SchemaRow,
    Supported,
    contiguous,
    embedded,
    extend,
    judge,
    latest,
    latest_of,
    numbered,
)

# The SHA-256 of `migrations/0001_state.sql` and of
# `migrations/0002_writer_generation.sql`, as the Rust test writes them out.
comptime _SHA256_0001 = "be91e62432579bb5436d97c3e2a8caeedea18a3eca5377a0771f768111b50f79"
comptime _SHA256_0002 = "113608367cd707522aea1f25ef5383c22a447e60665c05b822be4cadb4da5670"


def _hex(text: String) -> String:
    """The lower-case hex of SHA-256 of the bytes of `text`."""
    var digest = sha256(Span(text.as_bytes()))
    var out = List[UInt8]()
    for i in range(32):
        var hi = Int(digest[i] >> 4)
        var lo = Int(digest[i] & 0xF)
        out.append(UInt8(48 + hi if hi < 10 else 87 + hi))
        out.append(UInt8(48 + lo if lo < 10 else 87 + lo))
    return String(unsafe_from_utf8=Span(out))


def _new(version: UInt32, name: String, sql: String) -> Optional[String]:
    """The text of the refusal of `Migration(version, name, sql)`, or `None`
    when it is accepted."""
    try:
        _ = Migration(version, name, sql)
    except e:
        return Optional[String](String(e))
    return None


def _expand(body: String) -> Optional[String]:
    """The refusal of an expand migration number 2, named `t`, with `body`."""
    return _new(2, "t", String("-- kbf-migration: expand\n") + body)


def _destructive(what: String) -> String:
    """The text of `SchemaError::Destructive` for migration 2."""
    return (
        "migration 2 is marked expand but has "
        + what
        + ": expand-only, contract comes in a later release"
    )


def _extra(version: UInt32, name: String) raises -> Migration:
    """A migration of a crate that extends the schema, as such a crate ships
    it."""
    return Migration(
        version,
        name,
        "-- kbf-migration: expand\nCREATE TABLE extra_t (id bigint PRIMARY KEY);\n",
    )


def _extended(base: List[Migration], more: Migration) -> Optional[String]:
    """The refusal of `extend(base, [more])`, or `None`."""
    try:
        var m = List[Migration]()
        m.append(more.copy())
        _ = extend(base.copy(), m^)
    except e:
        return Optional[String](String(e))
    return None


def _rows(kinds: List[String]) -> List[SchemaRow]:
    """The `schema_version` rows 1, 2, 3 ... of the given kinds."""
    var out = List[SchemaRow]()
    for i in range(len(kinds)):
        out.append(SchemaRow(UInt32(i + 1), kinds[i]))
    return out^


def _judged(rows: List[SchemaRow], range_: Supported) -> String:
    """`judge(rows, range_)`: the version as text, or the refusal's text."""
    try:
        return String(judge(rows, range_))
    except e:
        return String(e)


def _expect_refused(sql: String, what: String) raises:
    """Asserts that an expand migration of `sql` is refused for `what`."""
    var refusal = _expand(sql)
    assert_true(Bool(refusal), "accepted: " + sql)
    assert_equal(refusal.value(), _destructive(what), sql)


def _expect_accepted(sql: String) raises:
    """Asserts that an expand migration of `sql` is accepted."""
    var refusal = _expand(sql)
    if refusal:
        assert_true(False, sql + ": " + refusal.value())


def test_every_embedded_migration_is_numbered_in_order_and_expand_only() raises:
    """The embedded set is numbered 1, 2, ... up to `latest()`, every one an
    expand step, and `MIN_SUPPORTED` lies in 1 to `latest()`. Catches an
    embedded file that is a contract step or a set with a hole in its
    numbering shipping in a release."""
    var set = embedded()
    assert_equal(UInt32(len(set)), latest())
    for i in range(len(set)):
        assert_equal(set[i].version(), UInt32(i + 1))
        assert_true(set[i].kind() == Kind.EXPAND, set[i].name())
    assert_true(MIN_SUPPORTED >= 1 and MIN_SUPPORTED <= latest())


def test_an_extension_continues_the_numbering_and_leaves_the_base_as_it_was() raises:
    """`extend` keeps the base migrations (version, name, kind) in front and
    appends the extension; `latest_of` is the newest of the set and 0 of an
    empty one. Catches an extension that reorders or renames the base, or a
    `latest_of` that reads the wrong end of the set."""
    var base = embedded()
    var more = List[Migration]()
    more.append(_extra(latest() + 1, "extra"))
    var set = extend(base.copy(), more^)
    assert_equal(len(set), len(base) + 1)
    for i in range(len(base)):
        assert_equal(set[i].version(), base[i].version())
        assert_equal(set[i].name(), base[i].name())
        assert_true(set[i].kind() == base[i].kind())
    assert_equal(set[len(base)].name(), "extra")
    assert_equal(latest_of(set), latest() + 1)
    assert_equal(latest_of(List[Migration]()), UInt32(0))


def test_an_extension_that_repeats_or_skips_a_number_is_refused() raises:
    """An extension numbered like the last base migration, or two past it, is
    refused with the numbering text naming the number that belongs and the one
    found. Catches a repeated or skipped number being accepted (the runner
    records a migration by its number, so either would skip or collide)."""
    var repeated = _extended(embedded(), _extra(latest(), "extra"))
    assert_true(Bool(repeated))
    assert_equal(
        repeated.value(),
        "the migrations are not numbered 1, 2, 3 in order (found "
        + String(latest())
        + " where "
        + String(latest() + 1)
        + " belongs)",
    )
    var gap = _extended(embedded(), _extra(latest() + 2, "extra"))
    assert_true(Bool(gap))
    assert_equal(
        gap.value(),
        "the migrations are not numbered 1, 2, 3 in order (found "
        + String(latest() + 2)
        + " where "
        + String(latest() + 1)
        + " belongs)",
    )


def test_numbered_names_the_first_number_out_of_place() raises:
    """`numbered` accepts an empty set and the set 1, 2, 3, and refuses the
    first migration out of place with the number that belongs there. Catches a
    check that looks only at the last migration or counts from 0."""
    numbered(List[Migration]())
    var ok = List[Migration]()
    ok.append(_extra(1, "a"))
    ok.append(_extra(2, "b"))
    ok.append(_extra(3, "c"))
    numbered(ok)
    var bad = List[Migration]()
    bad.append(_extra(1, "a"))
    bad.append(_extra(3, "c"))
    bad.append(_extra(3, "d"))
    var text = String()
    try:
        numbered(bad)
    except e:
        text = String(e)
    assert_equal(
        text,
        "the migrations are not numbered 1, 2, 3 in order (found 3 where 2 belongs)",
    )
    var from_zero = List[Migration]()
    from_zero.append(_extra(0, "z"))
    text = String()
    try:
        numbered(from_zero)
    except e:
        text = String(e)
    assert_equal(
        text,
        "the migrations are not numbered 1, 2, 3 in order (found 0 where 1 belongs)",
    )


def test_an_expand_migration_that_removes_or_changes_something_is_refused() raises:
    """Each statement the previous release cannot run on (a DROP, a RENAME, a
    TRUNCATE, a DELETE, a column type change, SET NOT NULL, a NOT NULL column
    with no default, and a DROP inside a DO block or behind a comment) is
    refused with the text naming it. Catches an expand migration that drops or
    renames being accepted."""
    _expect_refused("DROP TABLE kv;", "a DROP")
    _expect_refused("drop index kv_expiry;", "a DROP")
    _expect_refused("ALTER TABLE kv DROP COLUMN expires_us;", "a DROP")
    _expect_refused("ALTER TABLE kv RENAME COLUMN value TO v;", "a RENAME")
    _expect_refused("ALTER TABLE kv RENAME TO kv2;", "a RENAME")
    _expect_refused("TRUNCATE feed;", "a TRUNCATE")
    _expect_refused("DELETE FROM counters;", "a DELETE")
    _expect_refused(
        "ALTER TABLE kv ALTER COLUMN version TYPE integer;",
        "a column type change",
    )
    _expect_refused(
        "ALTER TABLE kv ALTER COLUMN expires_us SET NOT NULL;", "SET NOT NULL"
    )
    _expect_refused(
        "ALTER TABLE kv ADD COLUMN note text NOT NULL;",
        "a NOT NULL column added without a default",
    )
    _expect_refused("DO $$ BEGIN DROP TABLE kv; END $$;", "a DROP")
    _expect_refused("/* hidden */ DROP TABLE kv;", "a DROP")


def test_an_expand_migration_that_can_still_break_the_serving_release_is_refused() raises:
    """A constraint added to rows that exist, a unique index on a table the
    file did not create, an UPDATE of rows (also in a CTE and a DO block), a
    CREATE OR REPLACE, a changed default, and a NOT NULL column that a default
    on another clause of the same ALTER used to excuse are each refused with the
    text naming them. Catches a statement that neither drops nor renames but
    breaks the serving release passing the lint."""
    var constraint = "ADD CONSTRAINT on an existing table"
    _expect_refused("ALTER TABLE kv ADD CONSTRAINT v CHECK (version > 0);", constraint)
    _expect_refused("ALTER TABLE kv ADD UNIQUE (value);", constraint)
    _expect_refused(
        "ALTER TABLE kv ADD COLUMN a int, ADD FOREIGN KEY (a) REFERENCES feed (rev);",
        constraint,
    )
    var unique = "a CREATE UNIQUE INDEX on a table not created in this file"
    _expect_refused("CREATE UNIQUE INDEX kv_value ON kv (value);", unique)
    _expect_refused(
        "CREATE TABLE a (x int);\nCREATE UNIQUE INDEX kv_value ON kv (value);",
        unique,
    )
    _expect_refused(
        'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS i ON "kv" (value);',
        unique,
    )
    var update = "an UPDATE of rows"
    _expect_refused("UPDATE counters SET value = 0;", update)
    _expect_refused(
        "WITH u AS (UPDATE counters SET value = 0 RETURNING 1) SELECT * FROM u;",
        update,
    )
    _expect_refused(
        "DO $$ BEGIN UPDATE counters SET value = 0; END $$;", update
    )
    _expect_refused(
        "CREATE OR REPLACE FUNCTION f() RETURNS int AS $$ SELECT 1 $$ LANGUAGE sql;",
        "CREATE OR REPLACE",
    )
    _expect_refused("CREATE OR REPLACE VIEW v AS SELECT 1;", "CREATE OR REPLACE")
    _expect_refused(
        "ALTER TABLE kv ALTER COLUMN version SET DEFAULT 7;", "SET DEFAULT"
    )
    var no_default = "a NOT NULL column added without a default"
    _expect_refused(
        "ALTER TABLE kv ADD COLUMN a bigint DEFAULT 0, ADD COLUMN b text NOT NULL;",
        no_default,
    )
    _expect_refused(
        "ALTER TABLE kv ADD COLUMN a bigint NOT NULL, ADD COLUMN b text DEFAULT 'x';",
        no_default,
    )


def test_additive_statements_pass_and_words_in_text_or_comments_do_not_count() raises:
    """Additive statements, and the words DROP, RENAME, DELETE and UPDATE inside
    a string, a comment, a quoted name or an ON CONFLICT or ON UPDATE clause,
    are accepted. Catches a lint that refuses what an expand migration is for,
    which would make every release a refusal."""
    _expect_accepted("ALTER TABLE kv ADD COLUMN note text;")
    _expect_accepted("ALTER TABLE kv ADD COLUMN n bigint NOT NULL DEFAULT 0;")
    _expect_accepted(
        "CREATE TABLE extra (id bigint PRIMARY KEY, a text NOT NULL);"
    )
    _expect_accepted("CREATE INDEX kv_note ON kv (key);")
    _expect_accepted("CREATE TYPE flavour AS ENUM ('drop', 'rename');")
    _expect_accepted("COMMENT ON TABLE kv IS 'we never DROP or RENAME this';")
    _expect_accepted(
        "-- DROP TABLE kv;\nALTER TABLE kv ADD COLUMN x text; /* DELETE */"
    )
    _expect_accepted('ALTER TABLE kv ADD COLUMN "drop" text;')
    _expect_accepted(
        "INSERT INTO counters (name, value) VALUES ('a', 1) ON CONFLICT (name)"
        " DO UPDATE SET value = 2;"
    )
    _expect_accepted(
        "CREATE TABLE ref (k text REFERENCES kv (key) ON UPDATE CASCADE);"
    )
    _expect_accepted("SELECT value FROM counters FOR UPDATE;")
    _expect_accepted(
        "ALTER TABLE kv ADD COLUMN a bigint DEFAULT 0, ADD COLUMN b text;"
    )
    _expect_accepted(
        "ALTER TABLE kv ADD COLUMN a bigint NOT NULL DEFAULT 0, ADD COLUMN b"
        " text NOT NULL DEFAULT '';"
    )
    _expect_accepted(
        "CREATE TABLE extra (id bigint PRIMARY KEY, a text);\nCREATE UNIQUE"
        " INDEX extra_a ON extra (a);"
    )
    _expect_accepted(
        "CREATE TABLE IF NOT EXISTS extra (id bigint);\nCREATE UNIQUE INDEX"
        " extra_id ON ONLY extra USING btree (id);"
    )
    _expect_accepted("CREATE INDEX kv_value ON kv (value);")


def test_transaction_control_and_dynamic_sql_are_refused_even_in_a_contract_step() raises:
    """COMMIT, ROLLBACK and EXECUTE are refused in an expand and in a contract
    migration alike, with the text `migration 2 has {what}, which a migration
    may not`. Catches a file that can end the runner's transaction or hide a
    statement in a string."""
    var bodies = List[String]()
    bodies.append("COMMIT;")
    bodies.append("ALTER TABLE kv ADD COLUMN a text; ROLLBACK;")
    bodies.append("DO $$ BEGIN EXECUTE 'DROP TABLE kv'; END $$;")
    var whats = List[String]()
    whats.append("transaction control")
    whats.append("transaction control")
    whats.append("dynamic SQL (EXECUTE)")
    var kinds = List[String]()
    kinds.append("expand")
    kinds.append("contract")
    for i in range(len(bodies)):
        for k in range(len(kinds)):
            var sql = "-- kbf-migration: " + kinds[k] + "\n" + bodies[i]
            var refusal = _new(2, "t", sql)
            assert_true(Bool(refusal), kinds[k] + ": " + bodies[i])
            assert_equal(
                refusal.value(),
                "migration 2 has " + whats[i] + ", which a migration may not",
                kinds[k] + ": " + bodies[i],
            )


def test_a_migration_must_say_what_kind_it_is() raises:
    """An empty file, a file with no kind line and one with an unknown kind are
    refused with `migration 2 must start with ...`. Catches a migration with no
    declared kind being accepted (the lint would not know what to hold it to)."""
    var files = List[String]()
    files.append("")
    files.append("ALTER TABLE kv ADD COLUMN a text;")
    files.append("-- kbf-migration: shrink\nSELECT 1;")
    for i in range(len(files)):
        var refusal = _new(2, "t", files[i])
        assert_true(Bool(refusal), files[i])
        assert_equal(
            refusal.value(),
            "migration 2 must start with `-- kbf-migration: expand` or"
            " `contract`",
        )


def test_a_contract_step_may_drop_but_is_not_an_expand_step() raises:
    """A contract migration with a DROP is accepted and reports kind contract,
    and its name and number read back; `Kind` writes as `expand` and
    `contract`, the texts the database records. Catches a contract step held to
    the expand rules, an accessor reading the wrong field, or a kind recorded
    under the wrong name."""
    var m = Migration(
        2,
        "widen",
        "-- kbf-migration: contract\nALTER TABLE kv DROP COLUMN expires_us;",
    )
    assert_true(m.kind() == Kind.CONTRACT)
    assert_false(m.kind() == Kind.EXPAND)
    assert_equal(m.name(), "widen")
    assert_equal(m.version(), UInt32(2))
    assert_equal(String(Kind.EXPAND), "expand")
    assert_equal(String(Kind.CONTRACT), "contract")


def test_a_schema_behind_the_newest_but_in_range_is_accepted() raises:
    """With the range 2 to 4, versions 2, 3 and 4 are accepted, and so is an
    expand row above 4 (a reverted release); version 1 is too old, no rows is
    not initialised, and a contract row above 4 is too new, each with its exact
    text. Catches the start check tightened to `found == max`, which refuses a
    release on the schema its predecessor left, or any other edge of the range
    moved."""
    var range_ = Supported(2, 4)
    var ex = String("expand")
    var one = List[String]()
    one.append(ex)
    var two = List[String]()
    two.append(ex)
    two.append(ex)
    var three = two.copy()
    three.append(ex)
    var four = three.copy()
    four.append(ex)
    var five = four.copy()
    five.append(ex)
    assert_equal(_judged(_rows(two), range_), "2", "at min, behind max")
    assert_equal(_judged(_rows(three), range_), "3", "in range, behind")
    assert_equal(_judged(_rows(four), range_), "4", "at max")
    assert_equal(_judged(_rows(five), range_), "5", "an expand row above max")
    assert_equal(
        _judged(_rows(one), range_),
        "the state schema is version 1 and this kbf supports 2 to 4: run"
        " `kbf-installer setup`, or update this host's kbf-installer first",
    )
    assert_equal(
        _judged(List[SchemaRow](), range_),
        "the state database has no schema: run `kbf-installer setup`",
    )
    var contract = four.copy()
    contract.append("contract")
    assert_equal(
        _judged(_rows(contract), range_),
        "the state schema is version 5, past the 2 to 4 this kbf supports, and"
        " version 5 removed something this kbf uses: run the kbf release that"
        " matches the database",
    )


def test_a_contract_row_names_the_first_contract_version_above_the_range() raises:
    """With a contract row at version 4 and another at 6 above the range 2 to
    3, the refusal names version 4, the first above the range, while the found
    version is 6. Catches a refusal that names the newest row, and a contract
    row inside the range being refused."""
    var kinds = List[String]()
    kinds.append("expand")
    kinds.append("contract")  # 2: inside the range, fine
    kinds.append("expand")
    kinds.append("contract")  # 4: the first above max 3
    kinds.append("expand")
    kinds.append("contract")
    assert_equal(
        _judged(_rows(kinds), Supported(2, 3)),
        "the state schema is version 6, past the 2 to 3 this kbf supports, and"
        " version 4 removed something this kbf uses: run the kbf release that"
        " matches the database",
    )
    assert_equal(_judged(_rows(List[String](kinds[:3])), Supported(2, 3)), "3")


def test_contiguous_names_the_version_the_rows_skip() raises:
    """`contiguous` accepts no rows and rows 1, 2, 3, and refuses a skip with
    the versions before and after it, also when the first row is not 1. Catches
    a gap in `schema_version` going unseen or the first row being let past."""
    contiguous(List[SchemaRow]())
    var good = List[String]()
    good.append("expand")
    good.append("expand")
    good.append("expand")
    contiguous(_rows(good))
    var skip = _rows(good)
    skip[2] = SchemaRow(4, "expand")
    var text = String()
    try:
        contiguous(skip)
    except e:
        text = String(e)
    assert_equal(text, "the schema_version table skips from 2 to 4")
    var late = List[SchemaRow]()
    late.append(SchemaRow(2, "expand"))
    text = String()
    try:
        contiguous(late)
    except e:
        text = String(e)
    assert_equal(text, "the schema_version table skips from 0 to 2")


def test_the_outcome_says_created_current_or_migrated() raises:
    """The outcome's text is `created the schema at version 3` with no version
    before, `the schema is at version 3, nothing to apply` with nothing run, and
    `migrated the schema from 1 to 3` otherwise. Catches the text of `setup`
    naming the wrong case."""
    var ran = List[UInt32]()
    ran.append(1)
    ran.append(2)
    ran.append(3)
    assert_equal(
        String(Outcome(Optional[UInt32](), 3, ran.copy())),
        "created the schema at version 3",
    )
    assert_equal(
        String(Outcome(Optional[UInt32](UInt32(3)), 3, List[UInt32]())),
        "the schema is at version 3, nothing to apply",
    )
    var later = List[UInt32]()
    later.append(2)
    later.append(3)
    assert_equal(
        String(Outcome(Optional[UInt32](UInt32(1)), 3, later^)),
        "migrated the schema from 1 to 3",
    )


def test_the_remaining_schema_errors_have_their_texts() raises:
    """The text of each case of `SchemaError` that the start check and the
    runner do not reach in these tests: database ahead, not shipped, contract
    pending, failed, busy and database. Catches a message that drifts from the
    Rust one, which operators and `update.json` read."""
    assert_equal(
        String(SchemaError.database_ahead(5, 3)),
        "the state schema is version 5 and this kbf-installer only knows up to"
        " 3: update the kbf-installer package",
    )
    assert_equal(
        String(SchemaError.not_shipped(4, 2)),
        "the release needs state schema 4 and this kbf-installer only embeds up"
        " to 2: update the kbf-installer package",
    )
    assert_equal(
        String(SchemaError.contract_pending(3)),
        "migration 3 is a contract step (it removes something) and an update"
        " never runs one: ship it in a later release",
    )
    assert_equal(
        String(SchemaError.failed(2, "writer_generation", "boom")),
        "state database: migration 2 (writer_generation) failed: boom",
    )
    assert_equal(
        String(SchemaError.busy()),
        "the state database is busy: another installer is migrating, or a"
        " table is in use, past the wait",
    )
    assert_equal(
        String(SchemaError.database("no route")), "state database: no route"
    )


def test_the_scanner_handles_nested_comments_doubled_quotes_and_unterminated_text() raises:
    """A nested block comment hides a DROP until its outer end, a doubled quote
    does not end a string early, a comment at the end of the file with no
    newline and an unterminated string end the scan with no phantom word; a
    DROP after a doubled-quote string is still seen. Catches the word scanner
    losing its place."""
    _expect_accepted(
        "ALTER TABLE kv ADD COLUMN a text; /* outer /* DROP TABLE kv */ DELETE"
        " */ SELECT 1;"
    )
    _expect_accepted("COMMENT ON TABLE kv IS 'it''s a DROP';")
    _expect_accepted("SELECT 1; -- DROP TABLE kv")
    _expect_accepted("SELECT 'DROP TABLE kv")
    _expect_refused(
        "COMMENT ON TABLE kv IS 'it''s'; DROP TABLE kv;", "a DROP"
    )


def test_alter_type_beside_create_is_not_a_type_change_and_nested_updates_are_refused() raises:
    """A statement that has the words TYPE and CREATE as column names is not a
    column type change, and an UPDATE after THEN, ELSE or LOOP inside a DO block
    is refused as an UPDATE of rows. Catches an `ALTER ... TYPE` check that
    trips on a statement that also says CREATE, and a nested UPDATE slipping
    through as not a row rewrite."""
    _expect_accepted(
        "ALTER TABLE kv ADD COLUMN type int DEFAULT 0, ADD COLUMN create int"
        " DEFAULT 0;"
    )
    var update = "an UPDATE of rows"
    _expect_refused(
        "DO $$ BEGIN IF a THEN UPDATE kv SET v = 1; END IF; END $$;", update
    )
    _expect_refused(
        "DO $$ BEGIN IF a THEN NULL; ELSE UPDATE kv SET v = 1; END IF; END $$;",
        update,
    )
    _expect_refused(
        "DO $$ BEGIN LOOP UPDATE kv SET v = 1; END LOOP; END $$;", update
    )


def test_a_unique_index_on_a_table_with_a_quoted_name_is_refused() raises:
    """A unique index on a table created with a quoted name is refused, because
    the lint cannot read the name. Catches the lint allowing what it could not
    read instead of failing closed."""
    assert_true(
        Bool(
            _expand(
                'CREATE TABLE "q" (a int);\nCREATE UNIQUE INDEX i ON "q" (a);'
            )
        )
    )


def test_lint_reports_the_always_and_breaking_findings_apart() raises:
    """`lint` puts transaction control and dynamic SQL in `always` (a contract
    step is held to them too) and a DROP in `breaking` only, and finds nothing
    in an additive file. Catches the two classes swapped, which would refuse a
    contract step's DROP or let an expand step end the runner's transaction."""
    var drop = lint("DROP TABLE kv;")
    assert_false(Bool(drop.always))
    assert_equal(drop.breaking.value(), "a DROP")
    var commit = lint("COMMIT;")
    assert_equal(commit.always.value(), "transaction control")
    var exec = lint("DO $$ BEGIN EXECUTE 'x'; END $$;")
    assert_equal(exec.always.value(), "dynamic SQL (EXECUTE)")
    var clean = lint("ALTER TABLE kv ADD COLUMN note text;")
    assert_false(Bool(clean.always))
    assert_false(Bool(clean.breaking))


def test_the_dial_of_a_schema_call_is_bounded_by_ten_seconds() raises:
    """The limit a bounded schema call puts on connecting is 10 s, in
    nanoseconds. Catches the limit changed, which would let a server that
    accepts and never answers hold an installer for ever."""
    assert_equal(CONNECT_LIMIT_NS, UInt64(10_000_000_000))


def test_the_migration_is_what_an_existing_database_recorded() raises:
    """Migration 1 is named `state`, an expand step, and its file has the
    SHA-256 the Rust constant records; the embedded text is byte for byte the
    Rust crate's file. Catches an edit to the file (even whitespace), a
    renumbering and a rename."""
    assert_equal(_hex(MIGRATION_0001), _SHA256_0001, "the migration file changed")
    var set = embedded()
    assert_equal(set[0].version(), UInt32(1))
    assert_equal(set[0].name(), "state")
    assert_true(set[0].kind() == Kind.EXPAND)
    assert_equal(
        MIGRATION_0001, Path("migrations/0001_state.sql").read_text()
    )


def test_the_writer_generation_migration_is_what_an_existing_database_recorded() raises:
    """Migration 2 is named `writer_generation`, an expand step, and its file
    has the SHA-256 the Rust constant records; the embedded text is byte for
    byte the Rust crate's file. Catches the same changes as the test of
    migration 1."""
    assert_equal(_hex(MIGRATION_0002), _SHA256_0002, "the migration file changed")
    var set = embedded()
    assert_equal(set[1].version(), UInt32(2))
    assert_equal(set[1].name(), "writer_generation")
    assert_true(set[1].kind() == Kind.EXPAND)
    assert_equal(
        MIGRATION_0002,
        Path("migrations/0002_writer_generation.sql").read_text(),
    )


def test_the_embedded_set_is_exactly_migrations_one_and_two() raises:
    """The embedded set is (1, state) and (2, writer_generation), the newest is
    2 and the oldest supported is 1. Catches a third migration added to the set,
    or a floor raised, without a deliberate change to this test."""
    var set = embedded()
    assert_equal(len(set), 2)
    assert_equal(set[0].version(), UInt32(1))
    assert_equal(set[0].name(), "state")
    assert_equal(set[1].version(), UInt32(2))
    assert_equal(set[1].name(), "writer_generation")
    assert_equal(latest(), UInt32(2))
    assert_equal(MIN_SUPPORTED, UInt32(1))


def main() raises:
    test_every_embedded_migration_is_numbered_in_order_and_expand_only()
    test_an_extension_continues_the_numbering_and_leaves_the_base_as_it_was()
    test_an_extension_that_repeats_or_skips_a_number_is_refused()
    test_numbered_names_the_first_number_out_of_place()
    test_an_expand_migration_that_removes_or_changes_something_is_refused()
    test_an_expand_migration_that_can_still_break_the_serving_release_is_refused()
    test_additive_statements_pass_and_words_in_text_or_comments_do_not_count()
    test_transaction_control_and_dynamic_sql_are_refused_even_in_a_contract_step()
    test_a_migration_must_say_what_kind_it_is()
    test_a_contract_step_may_drop_but_is_not_an_expand_step()
    test_a_schema_behind_the_newest_but_in_range_is_accepted()
    test_a_contract_row_names_the_first_contract_version_above_the_range()
    test_contiguous_names_the_version_the_rows_skip()
    test_the_outcome_says_created_current_or_migrated()
    test_the_remaining_schema_errors_have_their_texts()
    test_the_scanner_handles_nested_comments_doubled_quotes_and_unterminated_text()
    test_alter_type_beside_create_is_not_a_type_change_and_nested_updates_are_refused()
    test_a_unique_index_on_a_table_with_a_quoted_name_is_refused()
    test_lint_reports_the_always_and_breaking_findings_apart()
    test_the_dial_of_a_schema_call_is_bounded_by_ten_seconds()
    test_the_migration_is_what_an_existing_database_recorded()
    test_the_writer_generation_migration_is_what_an_existing_database_recorded()
    test_the_embedded_set_is_exactly_migrations_one_and_two()
    print("test_postgres_lint: PASS")
