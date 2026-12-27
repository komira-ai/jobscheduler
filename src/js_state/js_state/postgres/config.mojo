# =============================================================================
# config.mojo: where the Postgres state store is and how it connects.
#
# The port of `PostgresConfig` and `ConfigError` (crates/js-state/src/postgres/
# mod.rs), of `TlsMode` and the root certificate check of `Tls::new` (tls.rs),
# of `Timeouts` (timeouts.rs) and of the TLS-parameter half of url.rs; the
# pieces of the URL are cut by `url.mojo`.
#
# - A URL is `postgres://[user[:password]@]host[:port][/dbname][?k=v&...]`
#   (or `postgresql://`). The query takes `sslmode` (every value libpq has but
#   `allow`; none is `disable`), `sslrootcert` (the PEM file the two verify
#   modes trust), `application_name` (default `kbf-state`), and `user`,
#   `password`, `dbname`, `host` and `port`, which override or fill in what the
#   authority and path said. Values are percent-decoded; a parameter named
#   twice takes its last value.
# - The store's own settings are builders: the schema (`kbf_state`), the pool
#   size (8), the TLS mode and root, and the `Timeouts`.
# - `Debug` text of the Rust configuration leaves the connection string out,
#   because it carries a password; so does `write_to` here.
#
# Differences from the Rust code:
# - komira's client has no socket options, no Unix sockets and no host lists:
#   a URL that names `connect_timeout`, `tcp_user_timeout`, `keepalives*`,
#   `hostaddr`, `options`, `target_session_attrs`, `channel_binding` or
#   `load_balance_hosts` is refused by name (`ConfigError.unsupported`), as is
#   a host that is a socket directory (`unix_socket`) and a list of hosts
#   (`several_hosts`); Rust takes all of them. `Timeouts` therefore holds the
#   server limits and the checkout wait only.
# - The `postgres` crate's URL parser is not used: `url.mojo` splits the URL
#   and this file judges the pieces. Its texts for a malformed URL are the
#   four this port can reach: `invalid port`, `invalid value for option
#   `sslmode``, and `unknown parameter `<key>``.
# - An `sslrootcert` file is judged by its text only: it must hold a
#   `-----BEGIN CERTIFICATE-----` line. Rust parses the PEM and loads each
#   certificate.
# - `TlsMode` is a struct of constants (`TlsMode.DISABLE` ...) and `Supported`,
#   the schema range a build runs against, is defined here (the schema module
#   re-exports it).
# - Durations are `UInt64` nanoseconds and `Timeouts.default()` is a function.
# - `PostgresConfig.user()` and `dbname()` answer `None` for a URL that names
#   none; `host()` is the single host name; the password has no accessor.
# - `pg_config()` builds komira's `PgConfig` (the connection of the store's
#   own sessions); no `Dial` exists.
# =============================================================================

from std.pathlib import Path

from db_postgres.wire.pg_config import PgConfig, PgTlsMode

from .._debug import debug_quoted
from .fail import duration_text
from .url import (
    find_byte,
    host_port,
    parse_port,
    percent_decode,
    query_pairs,
    split_hosts,
    split_url,
)

# The schema a store lives in unless told otherwise.
comptime DEFAULT_SCHEMA = "kbf_state"

# The most connections a store opens unless told otherwise.
comptime DEFAULT_MAX_CONNECTIONS: Int = 8

# The application name of a URL that names none.
comptime _DEFAULT_APPLICATION_NAME = "kbf-state"

# The PEM line a root certificate file must hold.
comptime _PEM_BEGIN = "-----BEGIN CERTIFICATE-----"

# The port of a URL that names none.
comptime _DEFAULT_PORT: UInt16 = 5432


struct ConfigError(Copyable, Movable, Equatable, Writable):
    """Why a connection string or a setting is not usable. `kind` is one of
    the kind constants of this struct; `message` is the text of the kinds that
    carry one (the reason, the schema name, the parameter). It writes the Rust
    error's `Display`, and for the three kinds this port adds, its own."""

    # No URL was given.
    comptime MISSING: UInt8 = 0
    # The URL is not a `postgres://` or `postgresql://` URL.
    comptime NOT_POSTGRES: UInt8 = 1
    # The URL names no host.
    comptime NO_HOST: UInt8 = 2
    # A TLS mode that checks the certificate chain, with no root certificate.
    comptime NO_ROOT_CERT: UInt8 = 3
    # The root certificate file cannot be read or holds no certificate.
    comptime ROOT_CERT: UInt8 = 4
    # The URL does not parse.
    comptime INVALID: UInt8 = 5
    # The schema name is not lower-case letters, digits and underscores.
    comptime BAD_SCHEMA: UInt8 = 6
    # The URL's host is a Unix socket directory (Mojo only).
    comptime UNIX_SOCKET: UInt8 = 7
    # The URL names more than one host (Mojo only).
    comptime SEVERAL_HOSTS: UInt8 = 8
    # The URL sets a parameter this client does not support (Mojo only).
    comptime UNSUPPORTED: UInt8 = 9

    var kind: UInt8
    var message: String

    def __init__(out self, kind: UInt8, var message: String):
        self.kind = kind
        self.message = message^

    @staticmethod
    def missing() -> ConfigError:
        """No URL was given."""
        return ConfigError(ConfigError.MISSING, String())

    @staticmethod
    def not_postgres() -> ConfigError:
        """The URL does not start with `postgres://` or `postgresql://`."""
        return ConfigError(ConfigError.NOT_POSTGRES, String())

    @staticmethod
    def no_host() -> ConfigError:
        """The URL names no host."""
        return ConfigError(ConfigError.NO_HOST, String())

    @staticmethod
    def no_root_cert() -> ConfigError:
        """`verify-ca` or `verify-full` with no root certificate."""
        return ConfigError(ConfigError.NO_ROOT_CERT, String())

    @staticmethod
    def root_cert(why: String) -> ConfigError:
        """The root certificate file is not usable, for the reason `why`
        (which names the file)."""
        return ConfigError(ConfigError.ROOT_CERT, why.copy())

    @staticmethod
    def invalid(why: String) -> ConfigError:
        """The URL is not valid, for the reason `why`."""
        return ConfigError(ConfigError.INVALID, why.copy())

    @staticmethod
    def bad_schema(name: String) -> ConfigError:
        """The schema `name` is not 1 to 63 of `a-z`, `0-9` and `_`, not
        starting with a digit."""
        return ConfigError(ConfigError.BAD_SCHEMA, name.copy())

    @staticmethod
    def unix_socket() -> ConfigError:
        """The URL's host is a Unix socket directory; this client connects
        over TCP only."""
        return ConfigError(ConfigError.UNIX_SOCKET, String())

    @staticmethod
    def several_hosts() -> ConfigError:
        """The URL names more than one host; this client connects to one."""
        return ConfigError(ConfigError.SEVERAL_HOSTS, String())

    @staticmethod
    def unsupported(param: String) -> ConfigError:
        """The URL sets the parameter `param`, which this client does not
        support."""
        return ConfigError(ConfigError.UNSUPPORTED, param.copy())

    def is_missing(self) -> Bool:
        """Whether this is `MISSING`."""
        return self.kind == ConfigError.MISSING

    def is_not_postgres(self) -> Bool:
        """Whether this is `NOT_POSTGRES`."""
        return self.kind == ConfigError.NOT_POSTGRES

    def is_no_host(self) -> Bool:
        """Whether this is `NO_HOST`."""
        return self.kind == ConfigError.NO_HOST

    def is_no_root_cert(self) -> Bool:
        """Whether this is `NO_ROOT_CERT`."""
        return self.kind == ConfigError.NO_ROOT_CERT

    def is_root_cert(self) -> Bool:
        """Whether this is `ROOT_CERT`."""
        return self.kind == ConfigError.ROOT_CERT

    def is_invalid(self) -> Bool:
        """Whether this is `INVALID`."""
        return self.kind == ConfigError.INVALID

    def is_bad_schema(self) -> Bool:
        """Whether this is `BAD_SCHEMA`."""
        return self.kind == ConfigError.BAD_SCHEMA

    def is_unix_socket(self) -> Bool:
        """Whether this is `UNIX_SOCKET`."""
        return self.kind == ConfigError.UNIX_SOCKET

    def is_several_hosts(self) -> Bool:
        """Whether this is `SEVERAL_HOSTS`."""
        return self.kind == ConfigError.SEVERAL_HOSTS

    def is_unsupported(self) -> Bool:
        """Whether this is `UNSUPPORTED`."""
        return self.kind == ConfigError.UNSUPPORTED

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the error, as the Rust error's `Display`."""
        if self.kind == ConfigError.MISSING:
            writer.write("the postgres state store needs a URL (postgres://...)")
        elif self.kind == ConfigError.NOT_POSTGRES:
            writer.write(
                "the state store URL must start with postgres:// or"
                " postgresql://"
            )
        elif self.kind == ConfigError.NO_HOST:
            writer.write("the state store URL names no host")
        elif self.kind == ConfigError.NO_ROOT_CERT:
            writer.write(
                "the state store's sslmode verify-ca and verify-full need a"
                " root certificate (sslrootcert)"
            )
        elif self.kind == ConfigError.ROOT_CERT:
            writer.write(
                "the state store's root certificate is not usable: ",
                self.message,
            )
        elif self.kind == ConfigError.INVALID:
            writer.write("the state store URL is not valid: ", self.message)
        elif self.kind == ConfigError.BAD_SCHEMA:
            writer.write(
                "the state store schema ",
                debug_quoted(self.message),
                " must be 1 to 63 characters of a-z, 0-9 and _, not starting"
                " with a digit",
            )
        elif self.kind == ConfigError.UNIX_SOCKET:
            writer.write(
                "the state store URL names a Unix socket directory; this"
                " client connects over TCP only: give a host name or address"
            )
        elif self.kind == ConfigError.SEVERAL_HOSTS:
            writer.write(
                "the state store URL names more than one host; this client"
                " connects to one"
            )
        else:
            writer.write(
                "the state store URL sets `",
                self.message,
                "`, which this client does not support",
            )


struct TlsMode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a store's connections use TLS, by the `sslmode` value libpq gives
    each: `DISABLE` (plain only; the mode when the URL names none), `PREFER`
    (TLS when the server offers it, plain when it answers no; the certificate
    is not checked), `REQUIRE` (TLS or no connection; not checked),
    `VERIFY_CA` (as `REQUIRE`, and the chain leads to the root certificate
    the configuration names) and `VERIFY_FULL` (as `VERIFY_CA`, and the
    certificate names the host)."""

    var level: UInt8

    # Plain connections only.
    comptime DISABLE = TlsMode(UInt8(0))
    # TLS when the server offers it, plain when it does not.
    comptime PREFER = TlsMode(UInt8(1))
    # TLS or no connection, the certificate not checked.
    comptime REQUIRE = TlsMode(UInt8(2))
    # TLS with a chain that leads to the root certificate.
    comptime VERIFY_CA = TlsMode(UInt8(3))
    # TLS with a chain that leads to the root certificate and a name that
    # matches the host.
    comptime VERIFY_FULL = TlsMode(UInt8(4))

    def __init__(out self, level: UInt8):
        self.level = level

    @staticmethod
    def parse(name: String) raises ConfigError -> TlsMode:
        """Reads an `sslmode` value as libpq spells it. `allow` (plain first,
        TLS if the server insists) is not one of them: the client cannot fall
        back that way."""
        if name == "disable":
            return TlsMode.DISABLE
        if name == "prefer":
            return TlsMode.PREFER
        if name == "require":
            return TlsMode.REQUIRE
        if name == "verify-ca":
            return TlsMode.VERIFY_CA
        if name == "verify-full":
            return TlsMode.VERIFY_FULL
        raise ConfigError.invalid("invalid value for option `sslmode`")

    def checks_chain(self) -> Bool:
        """Whether the mode checks the certificate chain against a root
        certificate (`VERIFY_CA`, `VERIFY_FULL`)."""
        return self.level == UInt8(3) or self.level == UInt8(4)

    def __eq__(self, other: Self) -> Bool:
        return self.level == other.level

    def __ne__(self, other: Self) -> Bool:
        return self.level != other.level

    def write_to(self, mut writer: Some[Writer]):
        """Writes the mode as libpq spells it."""
        if self.level == UInt8(0):
            writer.write("disable")
        elif self.level == UInt8(1):
            writer.write("prefer")
        elif self.level == UInt8(2):
            writer.write("require")
        elif self.level == UInt8(3):
            writer.write("verify-ca")
        else:
            writer.write("verify-full")


def _present(var text: String) -> Optional[String]:
    """`text`, or `None` when it is empty."""
    if len(text.as_bytes()) == 0:
        return None
    return Optional[String](text^)


def _same(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    """Whether two limits are both none or both the same number."""
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


def _shown(limit: Optional[UInt64]) -> String:
    """A limit as Rust's `Debug` writes an `Option<Duration>`."""
    if limit:
        return "Some(" + duration_text(limit.value()) + ")"
    return String("None")


def _millis(limit: Optional[UInt64]) -> UInt64:
    """A limit in whole milliseconds as the server takes it: at least 1, since
    0 is none."""
    if not limit:
        return 0
    var ms = limit.value() // 1_000_000
    if ms < 1:
        return 1
    return ms


struct Timeouts(Copyable, Movable, Equatable, Writable):
    """How long the server and the pool wait, in nanoseconds, each `None` for
    none: `statement` is the server's `statement_timeout` (the longest one
    statement runs, lock waits included: past it the call fails with
    `StoreError.unavailable` and is not run again), `idle_in_transaction` the
    server's `idle_in_transaction_session_timeout` (the longest a session sits
    in an open transaction with no statement running) and `checkout` how long
    a call waits for a connection of the pool when every one is in use (past
    it the call fails with `StoreError.unavailable` and runs nothing).
    `Timeouts.default()` is what a configuration starts with; the migration
    runner takes none of them."""

    var statement: Optional[UInt64]
    var idle_in_transaction: Optional[UInt64]
    var checkout: UInt64

    def __init__(
        out self,
        statement: Optional[UInt64],
        idle_in_transaction: Optional[UInt64],
        checkout: UInt64,
    ):
        self.statement = statement
        self.idle_in_transaction = idle_in_transaction
        self.checkout = checkout

    @staticmethod
    def default() -> Timeouts:
        """30 s for a statement, a minute idle in a transaction, ten seconds
        for a connection of the pool to come free."""
        return Timeouts(
            Optional[UInt64](30_000_000_000),
            Optional[UInt64](60_000_000_000),
            10_000_000_000,
        )

    def session_sql(self) -> String:
        """The statements that set the server limits on a new session, each in
        whole milliseconds, at least 1, and 0 for none."""
        return (
            "SET statement_timeout = "
            + String(_millis(self.statement))
            + "; SET idle_in_transaction_session_timeout = "
            + String(_millis(self.idle_in_transaction))
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            _same(self.statement, other.statement)
            and _same(self.idle_in_transaction, other.idle_in_transaction)
            and self.checkout == other.checkout
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Timeouts { statement: Some(30s), ... }` as Rust's `Debug`
        does."""
        writer.write(
            "Timeouts { statement: ",
            _shown(self.statement),
            ", idle_in_transaction: ",
            _shown(self.idle_in_transaction),
            ", checkout: ",
            duration_text(self.checkout),
            " }",
        )


struct Supported(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The schema versions a binary runs against: `min` is the oldest and
    `max` the newest it embeds."""

    # The oldest.
    var min: UInt32
    # The newest it embeds.
    var max: UInt32

    def __init__(out self, min: UInt32, max: UInt32):
        self.min = min
        self.max = max

    @staticmethod
    def this_build() -> Supported:
        """What this crate's own migrations support: 1 to 2."""
        return Supported(1, 2)

    def __eq__(self, other: Self) -> Bool:
        return self.min == other.min and self.max == other.max

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Supported { min: 1, max: 2 }`."""
        writer.write("Supported { min: ", self.min, ", max: ", self.max, " }")


def _holds_certificate(data: List[UInt8]) -> Bool:
    """Whether `data` holds a `-----BEGIN CERTIFICATE-----` line."""
    var text = String(_PEM_BEGIN)
    var marker = text.as_bytes()
    var m = len(marker)
    for i in range(len(data) - m + 1):
        var same = True
        for k in range(m):
            if data[i + k] != marker[k]:
                same = False
                break
        if same:
            return True
    return False


def _read_root(path: String) raises ConfigError -> List[UInt8]:
    """The bytes of the root certificate file `path`."""
    try:
        return Path(path).read_bytes()
    except e:
        raise ConfigError.root_cert(path + ": " + String(e))


def _check_root(mode: TlsMode, root: Optional[String]) raises ConfigError:
    """Checks the root certificate of `mode`: only a mode that checks the
    chain reads the file, and it needs one that holds a certificate."""
    if not mode.checks_chain():
        return
    if not root:
        raise ConfigError.no_root_cert()
    var path = root.value().copy()
    var data = _read_root(path)
    if not _holds_certificate(data):
        raise ConfigError.root_cert(path + ": holds no certificate")


def _unsupported_key(key: String) -> Bool:
    """Whether `key` is a parameter this client knows and cannot honour."""
    return (
        key == "connect_timeout"
        or key == "tcp_user_timeout"
        or key == "keepalives"
        or key == "keepalives_idle"
        or key == "keepalives_interval"
        or key == "keepalives_retries"
        or key == "hostaddr"
        or key == "options"
        or key == "target_session_attrs"
        or key == "channel_binding"
        or key == "load_balance_hosts"
    )


def _plain_schema(name: String) -> Bool:
    """Whether `name` is 1 to 63 bytes of `a-z`, `0-9` and `_`, not starting
    with a digit."""
    var b = name.as_bytes()
    if len(b) == 0 or len(b) > 63:
        return False
    if b[0] >= UInt8(ord("0")) and b[0] <= UInt8(ord("9")):
        return False
    for i in range(len(b)):
        var c = b[i]
        var ok = (
            (c >= UInt8(ord("a")) and c <= UInt8(ord("z")))
            or (c >= UInt8(ord("0")) and c <= UInt8(ord("9")))
            or c == UInt8(ord("_"))
        )
        if not ok:
            return False
    return True


struct PostgresConfig(Copyable, Movable, Writable):
    """Where the store is and how it connects: the host, port, user and
    database of a URL, its TLS mode and root certificate, the schema the
    tables live in, the size of the pool, the schema range it accepts and the
    `Timeouts`. Builders take and return the configuration. It writes no
    password, user, host or database."""

    var _host: String
    var _port: UInt16
    var _user: Optional[String]
    var _password: Optional[String]
    var _dbname: Optional[String]
    var _application_name: String
    var _schema: String
    var _max_connections: Int
    var _supported: Supported
    var _tls: TlsMode
    var _root: Optional[String]
    var _timeouts: Timeouts

    def __init__(
        out self,
        var host: String,
        port: UInt16,
        var user: Optional[String],
        var password: Optional[String],
        var dbname: Optional[String],
        var application_name: String,
        tls: TlsMode,
        var root: Optional[String],
    ):
        """A configuration of these connection settings, with the default
        schema, pool size, schema range and limits."""
        self._host = host^
        self._port = port
        self._user = user^
        self._password = password^
        self._dbname = dbname^
        self._application_name = application_name^
        self._schema = String(DEFAULT_SCHEMA)
        self._max_connections = DEFAULT_MAX_CONNECTIONS
        self._supported = Supported.this_build()
        self._tls = tls
        self._root = root^
        self._timeouts = Timeouts.default()

    @staticmethod
    def parse(url: String) raises ConfigError -> PostgresConfig:
        """Reads a `postgres://` URL (see the banner for what it holds and
        what is refused). A verify mode reads the root certificate file.

        Raises `ConfigError` when the URL is missing, is not a Postgres URL,
        names no host, a socket or several, sets a parameter that is unknown
        or unsupported, has an `sslmode` or a port that is not valid, asks for
        a verify mode with no root certificate, or names one that cannot be
        read."""
        var text = String(url.strip())
        if len(text.as_bytes()) == 0:
            raise ConfigError.missing()
        var cut = 0
        if text.startswith("postgres://"):
            cut = 11
        elif text.startswith("postgresql://"):
            cut = 13
        else:
            raise ConfigError.not_postgres()
        var pieces = split_url(String(text[byte=cut:]))
        var user = Optional[String]()
        var password = Optional[String]()
        if pieces.userinfo:
            var info = pieces.userinfo.value().copy()
            var colon = find_byte(info, UInt8(ord(":")))
            if colon < 0:
                user = _present(percent_decode(info))
            else:
                user = _present(percent_decode(String(info[byte=0:colon])))
                password = _present(
                    percent_decode(
                        String(info[byte=colon + 1 : len(info.as_bytes())])
                    )
                )
        var dbname = _present(percent_decode(pieces.path))
        var app = String(_DEFAULT_APPLICATION_NAME)
        var mode = TlsMode.DISABLE
        var root = Optional[String]()
        var query_host = Optional[String]()
        var query_port = Optional[UInt16]()
        var pairs = query_pairs(pieces.query)
        for i in range(len(pairs)):
            var key = pairs[i].key.copy()
            var value = percent_decode(pairs[i].value)
            if key == "sslmode":
                mode = TlsMode.parse(value)
            elif key == "sslrootcert":
                root = Optional[String](value^)
            elif key == "application_name":
                app = value^
            elif key == "user":
                user = _present(value^)
            elif key == "password":
                password = _present(value^)
            elif key == "dbname":
                dbname = _present(value^)
            elif key == "host":
                query_host = _present(value^)
            elif key == "port":
                var parsed = parse_port(value)
                if not parsed:
                    raise ConfigError.invalid("invalid port")
                query_port = parsed
            elif _unsupported_key(key):
                raise ConfigError.unsupported(key)
            else:
                raise ConfigError.invalid(
                    "unknown parameter `" + key + "`"
                )
        var entries = split_hosts(pieces.hosts)
        if len(entries) > 1:
            raise ConfigError.several_hosts()
        var host = String()
        var port_text = Optional[String]()
        var named = host_port(entries[0])
        if query_host:
            host = query_host.value().copy()
        else:
            host = percent_decode(named.host)
        port_text = named.port.copy()
        if len(host.as_bytes()) == 0:
            raise ConfigError.no_host()
        if find_byte(host, UInt8(ord(","))) >= 0:
            raise ConfigError.several_hosts()
        if host.as_bytes()[0] == UInt8(ord("/")):
            raise ConfigError.unix_socket()
        var port = _DEFAULT_PORT
        if query_port:
            port = query_port.value()
        elif port_text:
            var parsed = parse_port(port_text.value())
            if not parsed:
                raise ConfigError.invalid("invalid port")
            port = parsed.value()
        _check_root(mode, root)
        var kept = Optional[String]()
        if mode.checks_chain():
            kept = root^
        return PostgresConfig(
            host^, port, user^, password^, dbname^, app^, mode, kept^
        )

    def with_tls(
        var self, mode: TlsMode, var root: Optional[String]
    ) raises ConfigError -> Self:
        """Connects with TLS as `mode` says, trusting the certificates of the
        PEM file `root` when one is given (a verify mode needs one; the others
        do not read it). It replaces what the URL said.

        Raises `ConfigError.no_root_cert` for a verify mode without `root`,
        and `ConfigError.root_cert` when the file cannot be read or holds no
        certificate."""
        _check_root(mode, root)
        self._tls = mode
        if mode.checks_chain():
            self._root = root^
        else:
            self._root = Optional[String]()
        return self^

    def with_timeouts(var self, timeouts: Timeouts) -> Self:
        """Replaces every limit with those of `timeouts`."""
        self._timeouts = timeouts.copy()
        return self^

    def with_schema(var self, name: String) raises ConfigError -> Self:
        """Keeps the store's tables in the schema `name`.

        Raises `ConfigError.bad_schema` when the name is not 1 to 63 bytes of
        `a-z`, `0-9` and `_`, not starting with a digit."""
        if not _plain_schema(name):
            raise ConfigError.bad_schema(name)
        self._schema = name.copy()
        return self^

    def with_supported_schema(var self, min: UInt32, max: UInt32) -> Self:
        """Makes the store accept schema versions `min` to `max` instead of
        what this build embeds. For tests that play another release."""
        self._supported = Supported(min, max)
        return self^

    def with_application_name(var self, name: String) -> Self:
        """Names the store's sessions `name` in `pg_stat_activity`."""
        self._application_name = name.copy()
        return self^

    def with_max_connections(var self, n: Int) -> Self:
        """Sets the size of the pool: `n` sessions, at least 1."""
        self._max_connections = n if n > 1 else 1
        return self^

    def schema(self) -> String:
        """The schema the store's tables live in."""
        return self._schema.copy()

    def application_name(self) -> String:
        """The application name of the store's sessions."""
        return self._application_name.copy()

    def user(self) -> Optional[String]:
        """The role, `None` when the URL names none."""
        return self._user.copy()

    def dbname(self) -> Optional[String]:
        """The database, `None` when the URL names none."""
        return self._dbname.copy()

    def host(self) -> String:
        """The host name or address, percent-decoded."""
        return self._host.copy()

    def port(self) -> UInt16:
        """The port, 5432 when the URL names none."""
        return self._port

    def has_password(self) -> Bool:
        """Whether the URL carries a password."""
        return Bool(self._password)

    def tls_mode(self) -> TlsMode:
        """The TLS mode connections are made with."""
        return self._tls

    def timeouts(self) -> Timeouts:
        """The limits connections are made with."""
        return self._timeouts.copy()

    def max_connections(self) -> Int:
        """The size of the pool."""
        return self._max_connections

    def supported(self) -> Supported:
        """The schema versions the store accepts."""
        return self._supported

    def pg_config(self) -> PgConfig:
        """komira's configuration of a connection to this server: the host,
        port, role (empty when the URL names none), password and database (the
        role's name when the URL names none, as libpq does), with the TLS mode
        and the application name. The session limits and the search path are
        the store's own statements."""
        var user = String()
        if self._user:
            user = self._user.value().copy()
        var password = String()
        if self._password:
            password = self._password.value().copy()
        var database = user.copy()
        if self._dbname:
            database = self._dbname.value().copy()
        var out = PgConfig(self._host.copy(), self._port, user^, password^, database^)
        if self._tls == TlsMode.DISABLE:
            out.tls = PgTlsMode.disable()
        elif self._tls == TlsMode.PREFER:
            out.tls = PgTlsMode.prefer()
        elif self._tls == TlsMode.REQUIRE:
            out.tls = PgTlsMode.require()
        elif self._tls == TlsMode.VERIFY_CA:
            out.tls = PgTlsMode.verify_ca(self._root.value().copy())
        else:
            out.tls = PgTlsMode.verify_full(self._root.value().copy())
        out.session.application_name = Optional[String](
            self._application_name.copy()
        )
        return out^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the schema, the pool size, the TLS mode and the limits, and
        nothing of the connection string (it carries a password)."""
        writer.write(
            "PostgresConfig { schema: ",
            debug_quoted(self._schema),
            ", max_connections: ",
            self._max_connections,
            ", tls: ",
            self._tls,
            ", timeouts: ",
            self._timeouts,
            ", .. }",
        )
