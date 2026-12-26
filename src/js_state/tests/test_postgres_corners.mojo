# =============================================================================
# test_postgres_corners.mojo: the corners of the server-free parts of the
# Postgres back end that the other tests of those parts leave out: a limit of
# none in the printed configuration, a root certificate file that starts like
# a certificate and is not one, the connection settings the configuration
# gives komira's client for each TLS mode, server error texts that are cut
# short, a failure that is not the server's written out, a `Heard` that is not
# the kind asked for, a unique index on a schema-qualified table the file
# created, a migration whose first line ends in blanks, and the SQLSTATE of a
# failure that has none. No test here starts a server or opens a connection.
#
# Not ported from the Rust tests: these are the Mojo port's own branches (its
# hand-written reading of komira's error text, its own reading of a PEM file,
# its own `PgConfig`).
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_state import Notice, StoreError
from js_state.postgres import ConfigError, Heard, PostgresConfig, Timeouts, TlsMode
from js_state.postgres.fail import Fail, server_error
from js_state.postgres.lint import lint
from js_state.postgres.schema import Kind, Migration, _code

comptime _PEM = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
comptime _FOUND = "a CREATE UNIQUE INDEX on a table not created in this file"


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _write(path: String, text: String) raises:
    """Writes `text` to the file `path`."""
    var data = _bytes(text)
    Path(path).write_bytes(Span(data))


def _root_refusal(
    config: PostgresConfig, mode: TlsMode, path: String
) -> Optional[ConfigError]:
    """Why `config` does not take `mode` with the root file `path`, or `None`
    when it does."""
    try:
        var taken = config.copy().with_tls(mode, Optional[String](path))
        _ = taken^
    except e:
        return Optional[ConfigError](e.copy())
    return None


# ---- the configuration ------------------------------------------------------------------


def test_a_limit_of_none_is_printed_as_none() raises:
    """A limit that is none is printed `None` in the limits and in the printed
    configuration, and a limit that is set is printed `Some(..)` with its
    duration. Catches a none printed as a duration or as nothing, which would
    hide that a statement has no time limit."""
    var limits = Timeouts.default()
    limits.statement = None
    limits.idle_in_transaction = None
    assert_equal(
        String(limits),
        "Timeouts { statement: None, idle_in_transaction: None, checkout: 10s }",
    )
    assert_true(
        String(Timeouts.default()).startswith("Timeouts { statement: Some(30s), "),
        String(Timeouts.default()),
    )
    var config = PostgresConfig.parse("postgres://u@db.example/kbf").with_timeouts(limits)
    assert_true("statement: None, idle_in_transaction: None" in String(config), String(config))


def test_a_root_file_that_starts_like_a_certificate_and_is_not_one_is_refused() raises:
    """A root file whose text starts the `-----BEGIN CERTIFICATE-----` line
    and then differs (a private key, a header that is another word, a text cut
    off in the middle of it) is refused as holding no certificate, and a file
    that has such a start and later holds the whole line is taken. Catches a
    root file judged by its first bytes only, and one that gives up at the
    first near miss."""
    var dir = mkdtemp()
    var config = PostgresConfig.parse("postgres://u@db.example/kbf")
    var refused = List[String]()
    refused.append("-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n")
    refused.append("-----BEGIN CERTIFICAXE-----\nAAAA\n")
    refused.append("-----BEGIN CERTIFI")
    refused.append("-----BEGIN ")
    for i in range(len(refused)):
        var path = dir + "/refused" + String(i) + ".pem"
        _write(path, refused[i])
        var why = _root_refusal(config, TlsMode.VERIFY_CA, path)
        assert_true(Bool(why), refused[i])
        assert_equal(why.value(), ConfigError.root_cert(path + ": holds no certificate"))
    var later = dir + "/later.pem"
    _write(later, "-----BEGIN CERTIFICAXE-----\n" + _PEM)
    assert_false(Bool(_root_refusal(config, TlsMode.VERIFY_FULL, later)))
    _remove_tree(dir)


def test_the_connection_settings_follow_the_url_and_each_tls_mode() raises:
    """The settings handed to komira's client carry the host, port, role,
    password (percent-decoded), database and application name of the
    configuration, for each of the five TLS modes (the two verify modes with a
    root file); a URL without a database names the role's, and one without a
    role names an empty one. Catches a mode that has no settings (a store that
    cannot connect with `prefer`, `require` or a verify mode), and a password
    or database that is not the URL's."""
    var dir = mkdtemp()
    var root = dir + "/ca.pem"
    _write(root, _PEM)
    var config = PostgresConfig.parse(
        "postgres://svc:pw%2Fx@127.0.0.1:5433/kbfdb"
    ).with_application_name("corners")
    var modes = List[TlsMode]()
    modes.append(TlsMode.DISABLE)
    modes.append(TlsMode.PREFER)
    modes.append(TlsMode.REQUIRE)
    modes.append(TlsMode.VERIFY_CA)
    modes.append(TlsMode.VERIFY_FULL)
    for i in range(len(modes)):
        var tuned = config.copy().with_tls(modes[i], Optional[String](root))
        assert_equal(tuned.tls_mode(), modes[i])
        var pg = tuned.pg_config()
        assert_equal(pg.host, "127.0.0.1", String(modes[i]))
        assert_equal(Int(pg.port), 5433, String(modes[i]))
        assert_equal(pg.user, "svc", String(modes[i]))
        assert_equal(pg.password, "pw/x", String(modes[i]))
        assert_equal(pg.database, "kbfdb", String(modes[i]))
        assert_equal(pg.session.application_name.value(), "corners", String(modes[i]))
    var role_only = PostgresConfig.parse("postgres://svc@127.0.0.1").pg_config()
    assert_equal(role_only.user, "svc")
    assert_equal(role_only.database, "svc")
    assert_equal(role_only.password, "")
    var nobody = PostgresConfig.parse("postgres://127.0.0.1/").pg_config()
    assert_equal(nobody.user, "")
    assert_equal(nobody.database, "")
    _remove_tree(dir)


# ---- how an error is read and told --------------------------------------------------------


def test_a_server_error_text_that_is_cut_short_or_malformed_is_not_the_servers() raises:
    """Texts that start like a server's error and are not one (no closing
    bracket, nothing or no colon after it, no blank after the colon, a bracket
    with no blank or a blank at either end) are read as no server error, and
    a text with a code and no message is read with an empty message. Catches a
    free text that happens to start `PgError[` taken for a server's error, with
    a code that is not one."""
    var bad = List[String]()
    bad.append("PgError[ERROR 23505")
    bad.append("PgError[ERROR 23505]")
    bad.append("PgError[ERROR 23505]x")
    bad.append("PgError[ERROR 23505]:x")
    bad.append("PgError[ERROR]: a message")
    bad.append("PgError[]: a message")
    bad.append("PgError[ ERROR]: a message")
    bad.append("PgError[ERROR ]: a message")
    for i in range(len(bad)):
        assert_false(Bool(server_error(bad[i])), bad[i])
    var empty = server_error("PgError[ERROR 23505]:")
    assert_true(Bool(empty), "a code with no message is read")
    assert_equal(empty.value().severity, "ERROR")
    assert_equal(empty.value().code, "23505")
    assert_equal(empty.value().message, "")


def test_a_failure_that_is_not_the_servers_is_written_as_its_words() raises:
    """A failure the store made itself, a TLS failure and a busy pool are
    written as the words they carry, with nothing added. Catches a refusal
    written as a server's error, with a severity and a code it does not
    have."""
    assert_equal(String(Fail.refused("the store said no")), "the store said no")
    assert_equal(String(Fail.tls("no root certificate")), "no root certificate")
    assert_equal(
        String(Fail.busy("every one of the store's 1 connections stayed in use for 0ns")),
        "every one of the store's 1 connections stayed in use for 0ns",
    )


def test_the_sqlstate_of_a_failure_that_is_not_the_servers_is_empty() raises:
    """The SQLSTATE read out of a failure is the server's code for a server's
    error and empty for a refusal of the store and a transport failure.
    Catches a code invented for a failure the server never saw, which the
    installer would take for a lock timeout or a duplicate table."""
    assert_equal(_code(Fail.pg("PgError[ERROR 23505]: duplicate key", False)), "23505")
    assert_equal(_code(Fail.refused("the store said no")), "")
    assert_equal(_code(Fail.pg("PgError[transport]: reset by peer", True)), "")


# ---- what a listener heard ------------------------------------------------------------------


def test_a_heard_that_is_not_the_kind_asked_for_holds_an_empty_one() raises:
    """The notice of a `Heard` that is not a notice is empty, and the error of
    one that is not a loss is `failed` with no words; a notice and a loss each
    answer their own and leave the other empty. Catches a quiet wait that
    carries the last notice or error."""
    var none = Notice(String(), String())
    var no_error = StoreError.failed(String())
    var quiet = Heard.nothing()
    assert_equal(quiet.notice(), none)
    assert_equal(quiet.lost(), no_error)
    var made = Heard.made()
    assert_equal(made.notice(), none)
    assert_equal(made.lost(), no_error)
    var told = Heard.got(Notice("channel", "payload"))
    assert_true(told.is_notice())
    assert_equal(told.notice(), Notice("channel", "payload"))
    assert_equal(told.lost(), no_error)
    var gone = Heard.gone(StoreError.failed("the connection ended"))
    assert_true(gone.is_lost())
    assert_equal(gone.lost(), StoreError.failed("the connection ended"))
    assert_equal(gone.notice(), none)


# ---- migrations ------------------------------------------------------------------------------


def test_a_unique_index_on_a_schema_qualified_table_the_file_created_is_accepted() raises:
    """A unique index on a table that the same file created under a
    schema-qualified name (also `IF NOT EXISTS`, also `ON ONLY`) is not
    breaking, and one on a table of the same name in another schema is.
    Catches the qualified name cut at its dot, which would refuse every such
    index or let one on another schema's table pass."""
    var same = lint(
        "CREATE TABLE app.t (a int);\n"
        "CREATE UNIQUE INDEX i ON app.t (a);\n"
        "CREATE TABLE IF NOT EXISTS app.u (a int);\n"
        "CREATE UNIQUE INDEX j ON ONLY app.u (a);\n"
    )
    assert_false(Bool(same.always))
    assert_false(Bool(same.breaking))
    var other = lint(
        "CREATE TABLE app.t (a int);\nCREATE UNIQUE INDEX i ON other.t (a);\n"
    )
    assert_equal(other.breaking.value(), _FOUND)


def test_the_first_line_of_a_migration_may_end_in_blanks() raises:
    """The kind line of a migration may end in blanks, a carriage return
    included, and may have blanks between the colon and the kind, and blank
    lines may precede it. Catches a file saved with Windows line ends refused
    as one that does not say what kind it is."""
    var crlf = Migration(1, "t", "-- kbf-migration: expand\r\nCREATE TABLE t (a int);\r\n")
    assert_true(crlf.kind() == Kind.EXPAND)
    var spaced = Migration(2, "t", "-- kbf-migration:  contract \t \nSELECT 1;\n")
    assert_true(spaced.kind() == Kind.CONTRACT)
    var after_blanks = Migration(
        3, "t", "  \n\t\r\n-- kbf-migration: expand  \nCREATE TABLE u (a int);"
    )
    assert_true(after_blanks.kind() == Kind.EXPAND)


def main() raises:
    test_a_limit_of_none_is_printed_as_none()
    test_a_root_file_that_starts_like_a_certificate_and_is_not_one_is_refused()
    test_the_connection_settings_follow_the_url_and_each_tls_mode()
    test_a_server_error_text_that_is_cut_short_or_malformed_is_not_the_servers()
    test_a_failure_that_is_not_the_servers_is_written_as_its_words()
    test_the_sqlstate_of_a_failure_that_is_not_the_servers_is_empty()
    test_a_heard_that_is_not_the_kind_asked_for_holds_an_empty_one()
    test_a_unique_index_on_a_schema_qualified_table_the_file_created_is_accepted()
    test_the_first_line_of_a_migration_may_end_in_blanks()
    print("test_postgres_corners: PASS")
