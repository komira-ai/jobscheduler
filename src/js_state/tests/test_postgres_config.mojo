# =============================================================================
# test_postgres_config.mojo: the configuration of the Postgres state store
# (`js_state.postgres`): the URL, `sslmode` and `sslrootcert`, the schema name,
# the pool size, the application name, the session time limits, and what the
# configuration prints. No test here starts a server or opens a connection.
#
# The ported tests of crates/js-state:
# - src/postgres/url.rs (`the_tls_parameters_come_out_and_the_rest_stay`,
#   `a_url_without_other_parameters_has_no_query`,
#   `an_unknown_sslmode_is_refused_and_a_bare_key_is_kept`),
# - src/postgres/timeouts.rs (`the_server_limits_are_whole_milliseconds_and_
#   none_is_zero`, and the defaults of
#   `the_urls_limits_replace_the_defaults_and_the_rest_stay`),
# - src/postgres/tls.rs (the parse of each `sslmode`, and the root certificate
#   file read only by the two verify modes),
# - src/postgres/tests.rs (`a_url_without_an_application_name_gets_the_crates_
#   and_keeps_its_own`, `each_way_a_url_is_refused_is_its_own_error`,
#   `a_pool_has_at_least_one_connection`, `a_schema_name_is_plain_and_at_most_
#   63_bytes`, `the_config_knows_whether_the_url_carries_a_password`,
#   `the_builders_set_the_tls_mode_and_the_limits`, `a_uri_with_no_host_is_
#   refused`),
# - tests/postgres_conformance.rs (`a_missing_url_is_rejected`,
#   `only_postgres_urls_are_accepted`, `a_schema_name_over_the_limit_is_
#   refused`, `each_sslmode_is_its_own_mode`, `schema_names_are_plain`,
#   `the_password_stays_out_of_debug_output`),
# - tests/postgres_faults/tls.rs (`a_root_certificate_file_that_cannot_be_used_
#   is_refused`).
#
# Differences from the Rust tests:
# - the network limits (`connect_timeout`, `tcp_user_timeout`, `keepalives*`)
#   are not applied by this client: a URL that names one is refused by name,
#   so the Rust tests of their merge into `Timeouts` and of their hand-over to
#   the client are replaced by the refusal test;
# - a Unix-socket host and several hosts are refused by name (the Rust client
#   takes both), so `a_socket_uri_parses_to_a_unix_host` and the recipe URLs
#   with a socket become refusal tests;
# - an `sslrootcert` file is judged by its text only: it must hold a
#   "-----BEGIN CERTIFICATE-----" line (the Rust client parses the PEM and
#   loads each certificate), so the file the usable-root tests write is a PEM
#   frame with a body that is not a real certificate;
# - the operating system's words for a file that cannot be read are not
#   pinned: the test pins the text round them and the path;
# - the password has no accessor: that it was read is seen through
#   `has_password` and that it never reaches the printed text;
# - a test removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_state.postgres import (
    ConfigError,
    DEFAULT_MAX_CONNECTIONS,
    DEFAULT_SCHEMA,
    PostgresConfig,
    Timeouts,
    TlsMode,
)

comptime _BASE = "postgres://u@db.example/kbf"
comptime _PEM = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
comptime _SCHEMA_RULE = "\" must be 1 to 63 characters of a-z, 0-9 and _, not starting with a digit"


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


def _encode(path: String) -> String:
    """`path` with each `/` percent-encoded, as a URL query holds it."""
    return path.replace("/", "%2F")


def _parse(url: String) raises -> PostgresConfig:
    """The configuration of `url`, which must parse."""
    return PostgresConfig.parse(url)


def _refusal(url: String) -> Optional[ConfigError]:
    """Why `url` does not parse, or `None` when it does."""
    try:
        var config = PostgresConfig.parse(url)
        _ = config^
    except e:
        return Optional[ConfigError](e.copy())
    return None


def _need(refused: Optional[ConfigError], what: String) raises -> ConfigError:
    """The refusal in `refused`; the test fails, naming `what`, when the call
    that should have been refused succeeded."""
    if not refused:
        raise Error(what + ": expected a refusal, the call succeeded")
    return refused.value().copy()


def _refused_text(url: String) raises -> String:
    """The text of the refusal of `url`."""
    return String(_need(_refusal(url), url))


def _schema_refusal(
    config: PostgresConfig, name: String
) -> Optional[ConfigError]:
    """Why `config` does not take the schema `name`, or `None` when it does."""
    try:
        var taken = config.copy().with_schema(name)
        _ = taken^
    except e:
        return Optional[ConfigError](e.copy())
    return None


def _tls_refusal(
    config: PostgresConfig, mode: TlsMode, root: Optional[String]
) -> Optional[ConfigError]:
    """Why `config` does not take `mode` with `root`, or `None` when it does."""
    try:
        var taken = config.copy().with_tls(mode, root.copy())
        _ = taken^
    except e:
        return Optional[ConfigError](e.copy())
    return None


def _mode_of(url: String) raises -> TlsMode:
    """The TLS mode of the configuration of `url`."""
    return _parse(url).tls_mode()


def _unsupported(param: String) -> String:
    """The text of a refusal of the unsupported parameter `param`."""
    return (
        "the state store URL sets `"
        + param
        + "`, which this client does not support"
    )


def _invalid(why: String) -> String:
    """The text of a URL that is not valid for the reason `why`."""
    return "the state store URL is not valid: " + why


# ---- the URL ------------------------------------------------------------------------------


def test_a_missing_url_is_rejected() raises:
    """An empty URL, and one of blanks, are refused as missing, with the text
    an operator reads. Catches `--state-store=postgres` accepted with no URL
    behind it, and a blank URL taken as a host name."""
    for url in ["", "  ", "\n", " \t "]:
        var refused = _need(_refusal(String(url)), String(url))
        assert_equal(refused, ConfigError.missing())
        assert_true(refused.is_missing())
        assert_equal(
            String(refused),
            "the postgres state store needs a URL (postgres://...)",
        )


def test_only_postgres_urls_are_accepted() raises:
    """A URL of another scheme is refused as not Postgres, with its exact
    text; both Postgres schemes are taken, and blanks round the URL are
    trimmed. Catches a SQLite or MySQL URL, or a bare `host:port`, read as a
    Postgres one, and `postgresql://` refused."""
    for url in ["sqlite:///tmp/x.db", "mysql://h/db", "localhost:5432"]:
        var refused = _need(_refusal(String(url)), String(url))
        assert_equal(refused, ConfigError.not_postgres())
        assert_equal(
            String(refused),
            "the state store URL must start with postgres:// or postgresql://",
        )
    _ = _parse("postgres://h/db")
    _ = _parse("postgresql://h/db")
    assert_equal(_parse("  postgres://h/kbf \n").dbname().value(), "kbf")


def test_a_uri_with_no_host_is_refused() raises:
    """A URL that names no host is refused as such, whether it has a database
    or not, with its exact text. Catches a URL with no host accepted (it would
    connect to a default the operator never chose)."""
    for url in ["postgres:///kbf", "postgres:///db", "postgres://u@/db"]:
        var refused = _need(_refusal(String(url)), String(url))
        assert_equal(refused, ConfigError.no_host())
        assert_equal(String(refused), "the state store URL names no host")


def test_each_way_a_url_is_refused_is_its_own_error() raises:
    """Each way `parse` says no is its own error value, and `prefer` on the
    `postgresql` scheme says yes. Catches one refusal reported as another
    (a bad `sslmode` as a missing host, a missing root as invalid)."""
    assert_equal(_need(_refusal(" "), "blank"), ConfigError.missing())
    assert_equal(
        _need(_refusal("mysql://h/db"), "mysql"), ConfigError.not_postgres()
    )
    assert_equal(
        _need(_refusal("postgres://h/db?sslmode=bogus"), "bogus"),
        ConfigError.invalid("invalid value for option `sslmode`"),
    )
    assert_equal(
        _need(_refusal("postgres://h/db?no_such_option=1"), "unknown"),
        ConfigError.invalid("unknown parameter `no_such_option`"),
    )
    assert_equal(
        _need(_refusal("postgres:///db"), "no host"), ConfigError.no_host()
    )
    assert_equal(
        _need(_refusal("postgres://h/db?sslmode=verify-full"), "no root"),
        ConfigError.no_root_cert(),
    )
    assert_equal(_mode_of("postgresql://h/db?sslmode=prefer"), TlsMode.PREFER)


def test_the_url_names_its_host_port_user_and_database() raises:
    """The host, port, user and database of the authority and path are read,
    the port is 5432 when the URL names none, and a user, database or port in
    the query is taken where the authority has none. Catches a port left at
    zero, a path read as part of the host, and a query `user` or `dbname`
    dropped."""
    var full = _parse("postgres://svc@db.example:5433/state")
    assert_equal(full.host(), "db.example")
    assert_equal(full.port(), UInt16(5433))
    assert_equal(full.user().value(), "svc")
    assert_equal(full.dbname().value(), "state")
    var plain = _parse("postgres://db.example/state")
    assert_equal(plain.port(), UInt16(5432))
    assert_true(not plain.user())
    var by_query = _parse("postgres://db.example/?user=kbf-server&dbname=state&port=5433")
    assert_equal(by_query.user().value(), "kbf-server")
    assert_equal(by_query.dbname().value(), "state")
    assert_equal(by_query.port(), UInt16(5433))
    assert_equal(_parse("postgres://h/db?host=other.example").host(), "other.example")


def test_a_port_that_is_not_a_port_is_refused() raises:
    """A port that is not a number, is 0, or is over 65535 is refused as an
    invalid port, in the authority and in the query, and the edges 1 and 65535
    are taken. Catches a port wrapped modulo 65536 or read as 0."""
    for url in [
        "postgres://h:abc/db",
        "postgres://h:0/db",
        "postgres://h:65536/db",
        "postgres://h:-1/db",
        "postgres://h/db?port=70000",
        "postgres://h/db?port=x",
    ]:
        assert_equal(_refused_text(String(url)), _invalid("invalid port"))
        assert_equal(
            _need(_refusal(String(url)), String(url)),
            ConfigError.invalid("invalid port"),
        )
    assert_equal(_parse("postgres://h:1/db").port(), UInt16(1))
    assert_equal(_parse("postgres://h:65535/db").port(), UInt16(65535))


def test_a_unix_socket_host_is_refused() raises:
    """A socket directory named in the query, in the shapes of the install
    recipe, is refused by name. Catches a socket URL connected over TCP to a
    host named after a directory, and a refusal that does not tell the
    operator what to give instead."""
    var text = "the state store URL names a Unix socket directory; this client connects over TCP only: give a host name or address"
    for url in [
        "postgres:///kbf?host=/run/postgresql",
        "postgresql:///kbf?host=/run/postgresql&user=kbf",
        "postgres://kbf-server@/state?host=/var/run/postgresql&port=5433",
        "postgres://h/db?host=/run/postgresql",
    ]:
        assert_equal(_refused_text(String(url)), text)
        assert_equal(
            _need(_refusal(String(url)), String(url)), ConfigError.unix_socket()
        )
    assert_true(ConfigError.unix_socket().is_unix_socket())


def test_several_hosts_are_refused() raises:
    """A host list is refused by name, in the authority and in the query.
    Catches the first host of a list taken and the rest dropped without a word."""
    var text = "the state store URL names more than one host; this client connects to one"
    for url in [
        "postgres://192.0.2.7,db-b.example/kbf",
        "postgres://u@a:5432,b:5433/kbf",
        "postgres://h/kbf?host=a,b",
    ]:
        assert_equal(_refused_text(String(url)), text)
        assert_equal(
            _need(_refusal(String(url)), String(url)),
            ConfigError.several_hosts(),
        )


def test_the_network_limits_and_other_unsupported_parameters_are_refused() raises:
    """Each parameter this client cannot honour is refused with its own name
    in the text. Catches a `connect_timeout` or `keepalives_idle` an operator
    set that is silently ignored, and a refusal that names another parameter."""
    for param in [
        "connect_timeout",
        "tcp_user_timeout",
        "keepalives",
        "keepalives_idle",
        "keepalives_interval",
        "keepalives_retries",
        "hostaddr",
        "options",
        "target_session_attrs",
        "channel_binding",
        "load_balance_hosts",
    ]:
        var url = "postgres://h/db?" + String(param) + "=1"
        assert_equal(_refused_text(url), _unsupported(String(param)))
        assert_equal(
            _need(_refusal(url), url), ConfigError.unsupported(String(param))
        )
    # The one that is refused is the one named, among parameters that are fine.
    assert_equal(
        _refused_text("postgres://h/db?sslmode=prefer&options=-c&application_name=a"),
        _unsupported("options"),
    )


def test_an_unknown_parameter_is_refused_and_a_bare_key_is_not_kept() raises:
    """A key the client does not know, with a value or bare, is refused as an
    unknown parameter naming it. Catches an unknown key passed over as if it
    were harmless (a misspelt `sslmod=require` would connect without TLS)."""
    assert_equal(
        _refused_text("postgres://h/db?sslmod=require"),
        _invalid("unknown parameter `sslmod`"),
    )
    assert_equal(
        _refused_text("postgres://h/db?flag"),
        _invalid("unknown parameter `flag`"),
    )


def test_a_url_with_an_empty_query_is_the_url_without_one() raises:
    """A trailing `?` or `&`, and a doubled `&`, leave the configuration of the
    URL without a query, and a URL with no `sslmode` is `disable`. Catches an
    empty pair refused as a parameter with no name, and a missing `sslmode`
    that is not `disable`."""
    for url in [
        "postgres://u@h/db",
        "postgres://u@h/db?",
        "postgres://u@h/db?&",
        "postgres://u@h/db?application_name=kbf-state&",
    ]:
        var config = _parse(String(url))
        assert_equal(config.dbname().value(), "db", url)
        assert_equal(config.tls_mode(), TlsMode.DISABLE, url)
        assert_equal(config.application_name(), "kbf-state", url)
    assert_equal(_mode_of("postgres://u@h/db?sslmode=require&"), TlsMode.REQUIRE)
    assert_equal(_mode_of("postgres://u@h/db?&&sslmode=require"), TlsMode.REQUIRE)


def test_the_user_password_and_database_are_percent_decoded() raises:
    """A user, a password and a database of the authority and path, and a
    value of the query, are percent-decoded once. Catches `%40` in a user left
    as it is (the server would be asked for a role with the escape in its
    name), and a decoded value decoded again."""
    var config = _parse("postgres://us%40er:p%3Aw%2Fd@h/d%62%20name")
    assert_equal(config.user().value(), "us@er")
    assert_true(config.has_password())
    assert_equal(config.dbname().value(), "db name")
    var by_query = _parse(
        "postgres://h/x?user=a%20b&dbname=%25zz&password=p%40ss&application_name=my%2Dapp"
    )
    assert_equal(by_query.user().value(), "a b")
    assert_equal(by_query.dbname().value(), "%zz")
    assert_true(by_query.has_password())
    assert_equal(by_query.application_name(), "my-app")


def test_the_config_knows_whether_the_url_carries_a_password() raises:
    """A password in the authority or in the query is reported as one, and a
    URL without one is not. Catches a URL that carries a password reported as
    one without (the flag refuses a password), and one without reported as
    having one."""
    assert_true(_parse("postgres://u:pw@h/db").has_password())
    assert_true(_parse("postgres://h/db?password=pw").has_password())
    assert_false(_parse("postgres://u@h/db").has_password())
    assert_false(_parse("postgres://h/db").has_password())


def test_a_url_without_an_application_name_gets_the_crates_and_keeps_its_own() raises:
    """A URL with no application name gets `kbf-state`, the URL's own is kept,
    and the builder replaces either. Catches connections left unnamed in
    `pg_stat_activity`, and an application name the URL set being
    overwritten."""
    assert_equal(_parse("postgres://h/db").application_name(), "kbf-state")
    assert_equal(
        _parse("postgres://h/db?application_name=mine").application_name(),
        "mine",
    )
    assert_equal(
        _parse("postgres://h/db").with_application_name("farm-2").application_name(),
        "farm-2",
    )


# ---- sslmode and the root certificate -----------------------------------------------------


def test_each_sslmode_is_its_own_mode() raises:
    """With no `sslmode` the mode is `disable`; `disable`, `prefer` and
    `require` are their own modes; the two verify modes need a root
    certificate; and a mode written in the percent form is the same mode.
    Catches `require` read as `prefer` (it would connect plain to a server
    without TLS), a URL with no `sslmode` that asks for TLS, a verify mode
    accepted with nothing to check against."""
    assert_equal(_mode_of(_BASE), TlsMode.DISABLE)
    assert_equal(_mode_of(_BASE + "?sslmode=disable"), TlsMode.DISABLE)
    assert_equal(_mode_of(_BASE + "?sslmode=prefer"), TlsMode.PREFER)
    assert_equal(_mode_of(_BASE + "?sslmode=require"), TlsMode.REQUIRE)
    assert_equal(_mode_of(_BASE + "?sslmode=re%71uire"), TlsMode.REQUIRE)
    for value in ["verify-ca", "verify-full"]:
        var refused = _need(_refusal(_BASE + "?sslmode=" + String(value)), String(value))
        assert_equal(refused, ConfigError.no_root_cert())
        assert_equal(
            String(refused),
            "the state store's sslmode verify-ca and verify-full need a root certificate (sslrootcert)",
        )


def test_the_last_sslmode_of_a_url_wins() raises:
    """A parameter named twice takes its last value. Catches the first value
    taken, which would leave a `require` after a `disable` unapplied."""
    assert_equal(_mode_of(_BASE + "?sslmode=disable&sslmode=require"), TlsMode.REQUIRE)
    assert_equal(_mode_of(_BASE + "?sslmode=require&sslmode=disable"), TlsMode.DISABLE)


def test_an_sslmode_libpq_does_not_have_is_refused() raises:
    """A value that is no mode, `allow`, an empty value, another letter case,
    and a value with a space inside are refused with the exact text. Catches `allow`
    (plain first, TLS if the server insists, which this client cannot do)
    taken as a mode, and `Require` read as `require`."""
    for value in ["bogus", "allow", "", "Require", "VERIFY-FULL", "req uire"]:
        assert_equal(
            _refused_text(_BASE + "?sslmode=" + String(value)),
            _invalid("invalid value for option `sslmode`"),
        )


def test_tls_mode_parses_and_prints_each_mode() raises:
    """Each mode's name parses to its mode and prints as the same name, the
    five are different values, and a name that is none is refused with the
    error of the URL. Catches two modes sharing a name, and a mode printed
    other than as libpq spells it."""
    var names = ["disable", "prefer", "require", "verify-ca", "verify-full"]
    var modes = [
        TlsMode.DISABLE,
        TlsMode.PREFER,
        TlsMode.REQUIRE,
        TlsMode.VERIFY_CA,
        TlsMode.VERIFY_FULL,
    ]
    for i in range(5):
        assert_equal(TlsMode.parse(String(names[i])), modes[i])
        assert_equal(String(modes[i]), String(names[i]))
        for j in range(5):
            assert_equal(modes[i] == modes[j], i == j)
    var refused = Optional[ConfigError](None)
    try:
        _ = TlsMode.parse("allow")
    except e:
        refused = Optional[ConfigError](e.copy())
    assert_equal(
        _need(refused, "allow"),
        ConfigError.invalid("invalid value for option `sslmode`"),
    )


def test_a_root_certificate_file_that_cannot_be_used_is_refused() raises:
    """With a verify mode, an `sslrootcert` that names a missing file, or a
    file with no certificate in it (empty, or text), is refused as a root
    certificate that is not usable and the text names the file; a file with a
    certificate is taken, with the path percent-decoded. Catches a root file
    that cannot be used taken as none (a verify mode would trust nothing, or
    everything), and an error that does not name the file."""
    var dir = mkdtemp()
    var missing = dir + "/absent.pem"
    var empty = dir + "/empty.pem"
    var text = dir + "/text.pem"
    var good = dir + "/ca.pem"
    _write(empty, "")
    _write(text, "not a certificate\n")
    _write(good, _PEM)
    var prefix = "the state store's root certificate is not usable: "
    for mode in ["verify-ca", "verify-full"]:
        var head = _BASE + "?sslmode=" + String(mode) + "&sslrootcert="
        var gone = _refused_text(head + missing)
        assert_true(gone.startswith(prefix + missing + ": "), gone)
        assert_true(gone.byte_length() > (prefix + missing + ": ").byte_length(), gone)
        for file in [empty, text]:
            assert_equal(
                _refused_text(head + file),
                prefix + file + ": holds no certificate",
            )
            assert_equal(
                _need(_refusal(head + file), file),
                ConfigError.root_cert(file + ": holds no certificate"),
            )
        assert_equal(_mode_of(head + good), TlsMode.parse(mode))
        assert_equal(_mode_of(head + _encode(good)), TlsMode.parse(mode))
    _remove_tree(dir)


def test_the_root_certificate_file_is_read_only_in_the_verify_modes() raises:
    """With `disable`, `prefer` and `require` an `sslrootcert` that names a
    missing or unusable file is not read and the URL is taken. Catches a
    configuration of `require` refused because of a path nobody uses, which
    would break a store whose certificate file is mounted later."""
    var dir = mkdtemp()
    var empty = dir + "/empty.pem"
    _write(empty, "")
    for mode in ["disable", "prefer", "require"]:
        for file in [dir + "/absent.pem", empty]:
            var url = _BASE + "?sslmode=" + String(mode) + "&sslrootcert=" + file
            assert_equal(_mode_of(url), TlsMode.parse(mode), url)
    assert_equal(_mode_of(_BASE + "?sslrootcert=" + dir + "/absent.pem"), TlsMode.DISABLE)
    _remove_tree(dir)


def test_the_builders_set_the_tls_mode_and_the_limits() raises:
    """`with_tls` keeps the mode, `require` needs no root, a verify mode needs
    a usable one, and `with_timeouts` keeps the limits; a configuration starts
    with `disable` and the default limits. Catches a mode or limits set
    through the builders that are not kept (a configuration file's `sslmode`
    would be ignored), and a verify mode accepted with no root certificate."""
    var config = _parse("postgres://u@127.0.0.1/db")
    assert_equal(config.tls_mode(), TlsMode.DISABLE)
    assert_equal(config.timeouts(), Timeouts.default())
    var required = config.copy().with_tls(TlsMode.REQUIRE, None)
    assert_equal(required.tls_mode(), TlsMode.REQUIRE)
    assert_equal(config.tls_mode(), TlsMode.DISABLE)
    assert_equal(
        _need(_tls_refusal(config, TlsMode.VERIFY_CA, None), "verify-ca"),
        ConfigError.no_root_cert(),
    )
    assert_equal(
        _need(_tls_refusal(config, TlsMode.VERIFY_FULL, None), "verify-full"),
        ConfigError.no_root_cert(),
    )
    var dir = mkdtemp()
    var good = dir + "/ca.pem"
    var empty = dir + "/empty.pem"
    _write(good, _PEM)
    _write(empty, "")
    var verified = config.copy().with_tls(TlsMode.VERIFY_FULL, Optional[String](good))
    assert_equal(verified.tls_mode(), TlsMode.VERIFY_FULL)
    assert_equal(
        _need(_tls_refusal(config, TlsMode.VERIFY_CA, Optional[String](empty)), "empty"),
        ConfigError.root_cert(empty + ": holds no certificate"),
    )
    var absent = dir + "/absent.pem"
    var gone = String(
        _need(_tls_refusal(config, TlsMode.VERIFY_CA, Optional[String](absent)), "absent")
    )
    assert_true(
        gone.startswith("the state store's root certificate is not usable: " + absent + ": "),
        gone,
    )
    # A mode that does not check the chain never reads the file it is given.
    assert_equal(
        config.copy().with_tls(TlsMode.PREFER, Optional[String](absent)).tls_mode(),
        TlsMode.PREFER,
    )
    var limits = Timeouts.default()
    limits.statement = None
    assert_equal(config.copy().with_timeouts(limits).timeouts(), limits)
    _remove_tree(dir)


# ---- the schema, the pool and the limits --------------------------------------------------


def test_a_schema_name_is_plain_and_at_most_63_bytes() raises:
    """The default schema is `kbf_state`; a name of 1 to 63 of a-z, 0-9 and `_`
    that does not start with a digit is taken, and anything else is refused
    with the name quoted in the text. Catches a name Postgres would truncate
    (over 63 bytes, which two stores sharing a prefix would share tables
    through), one that starts with a digit, upper case, a dash, a space, and
    an injected statement."""
    var config = _parse(_BASE)
    assert_equal(DEFAULT_SCHEMA, "kbf_state")
    assert_equal(config.schema(), "kbf_state")
    var long = String("a") * 64
    assert_equal(config.copy().with_schema(String("a") * 63).schema(), String("a") * 63)
    assert_equal(
        _need(_schema_refusal(config, long), "64 bytes"), ConfigError.bad_schema(long)
    )
    for bad in ["", "1abc", "Has-Dash", "UPPER", "a b", "x;drop", "Abc", "é"]:
        var refused = _need(_schema_refusal(config, String(bad)), String(bad))
        assert_equal(refused, ConfigError.bad_schema(String(bad)))
    assert_equal(
        String(_need(_schema_refusal(config, "1abc"), "1abc")),
        "the state store schema \"1abc" + _SCHEMA_RULE,
    )
    assert_equal(
        String(_need(_schema_refusal(config, "x\"y\\z"), "quote")),
        "the state store schema \"x\\\"y\\\\z" + _SCHEMA_RULE,
    )
    assert_equal(config.copy().with_schema("farm_2").schema(), "farm_2")
    assert_equal(config.copy().with_schema("_x9").schema(), "_x9")
    assert_equal(config.copy().with_schema("a").schema(), "a")


def test_a_pool_has_at_least_one_connection() raises:
    """The default pool is 8; a size under 1 is kept as 1; another size is
    kept. Catches a pool size of zero (a store that could never check a
    session out) and a size that is not kept."""
    var config = _parse(_BASE)
    assert_equal(DEFAULT_MAX_CONNECTIONS, 8)
    assert_equal(config.max_connections(), 8)
    assert_equal(config.copy().with_max_connections(0).max_connections(), 1)
    assert_equal(config.copy().with_max_connections(-3).max_connections(), 1)
    assert_equal(config.copy().with_max_connections(1).max_connections(), 1)
    assert_equal(config.copy().with_max_connections(5).max_connections(), 5)


def test_the_default_limits_are_the_defaults() raises:
    """A URL that names no limits has the default limits: 30 s for a
    statement, a minute idle in a transaction, 10 s for a pooled connection.
    Catches a default that moved (a statement given no limit would hold a
    scheduler tick for ever)."""
    var limits = Timeouts.default()
    assert_equal(limits.statement.value(), UInt64(30_000_000_000))
    assert_equal(limits.idle_in_transaction.value(), UInt64(60_000_000_000))
    assert_equal(limits.checkout, UInt64(10_000_000_000))
    assert_equal(_parse(_BASE).timeouts(), limits)
    assert_equal(limits, Timeouts.default())


def test_the_server_limits_are_whole_milliseconds_and_none_is_zero() raises:
    """The session statements round a limit down to whole milliseconds, never
    under 1, and give 0 for none. Catches a limit under a millisecond sent as
    0, which the server takes as no limit at all, and `None` sent as anything
    but 0."""
    var short = Timeouts.default()
    short.statement = Optional[UInt64](10_000)
    short.idle_in_transaction = None
    assert_equal(
        short.session_sql(),
        "SET statement_timeout = 1; SET idle_in_transaction_session_timeout = 0",
    )
    assert_equal(
        Timeouts.default().session_sql(),
        "SET statement_timeout = 30000; SET idle_in_transaction_session_timeout = 60000",
    )
    var odd = Timeouts.default()
    odd.statement = Optional[UInt64](2_999_999)
    odd.idle_in_transaction = Optional[UInt64](1_000_000)
    assert_equal(
        odd.session_sql(),
        "SET statement_timeout = 2; SET idle_in_transaction_session_timeout = 1",
    )
    var zero = Timeouts.default()
    zero.statement = Optional[UInt64](0)
    zero.idle_in_transaction = Optional[UInt64](999_999)
    assert_equal(
        zero.session_sql(),
        "SET statement_timeout = 1; SET idle_in_transaction_session_timeout = 1",
    )
    var none = Timeouts.default()
    none.statement = None
    none.idle_in_transaction = None
    assert_equal(
        none.session_sql(),
        "SET statement_timeout = 0; SET idle_in_transaction_session_timeout = 0",
    )


# ---- what the configuration prints --------------------------------------------------------


def test_the_password_stays_out_of_debug_output() raises:
    """The printed configuration carries the schema, pool size, TLS mode and
    limits, and none of the password (in either spelling), user, host or
    database. Catches a password in a log line, and a derived print that
    carries the whole URL."""
    var config = _parse(
        "postgres://svc_account:hunter%2D2@db.example:5433/kbfdb?password=other%40pw"
    )
    var shown = String(config)
    assert_true(
        shown.startswith(
            "PostgresConfig { schema: \"kbf_state\", max_connections: 8, tls: disable, timeouts: Timeouts {"
        ),
        shown,
    )
    assert_true(shown.endswith(", .. }"), shown)
    for secret in ["hunter", "other", "pw", "svc_account", "db.example", "kbfdb", "5433"]:
        assert_false(secret in shown, String(secret) + " in " + shown)
    var tuned = config.copy().with_schema("farm_2").with_max_connections(3).with_tls(
        TlsMode.REQUIRE, None
    )
    assert_true(
        String(tuned).startswith(
            "PostgresConfig { schema: \"farm_2\", max_connections: 3, tls: require, timeouts: Timeouts {"
        ),
        String(tuned),
    )


def main() raises:
    test_a_missing_url_is_rejected()
    test_only_postgres_urls_are_accepted()
    test_a_uri_with_no_host_is_refused()
    test_each_way_a_url_is_refused_is_its_own_error()
    test_the_url_names_its_host_port_user_and_database()
    test_a_port_that_is_not_a_port_is_refused()
    test_a_unix_socket_host_is_refused()
    test_several_hosts_are_refused()
    test_the_network_limits_and_other_unsupported_parameters_are_refused()
    test_an_unknown_parameter_is_refused_and_a_bare_key_is_not_kept()
    test_a_url_with_an_empty_query_is_the_url_without_one()
    test_the_user_password_and_database_are_percent_decoded()
    test_the_config_knows_whether_the_url_carries_a_password()
    test_a_url_without_an_application_name_gets_the_crates_and_keeps_its_own()
    test_each_sslmode_is_its_own_mode()
    test_the_last_sslmode_of_a_url_wins()
    test_an_sslmode_libpq_does_not_have_is_refused()
    test_tls_mode_parses_and_prints_each_mode()
    test_a_root_certificate_file_that_cannot_be_used_is_refused()
    test_the_root_certificate_file_is_read_only_in_the_verify_modes()
    test_the_builders_set_the_tls_mode_and_the_limits()
    test_a_schema_name_is_plain_and_at_most_63_bytes()
    test_a_pool_has_at_least_one_connection()
    test_the_default_limits_are_the_defaults()
    test_the_server_limits_are_whole_milliseconds_and_none_is_zero()
    test_the_password_stays_out_of_debug_output()
    print("test_postgres_config: PASS")
