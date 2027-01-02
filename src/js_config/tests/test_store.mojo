# =============================================================================
# test_store.mojo: the `store` setting (js_config.store).
#
# The ported cases of config/store.rs: `a_file_of_another_shape_is_refused_
# without_its_content` (empty, blank, two lines, another scheme, a relative or
# empty SQLite path, bytes that are not UTF-8), `sqlite_needs_the_gate` (the
# refusal naming the flag or the key, and the read with the gate on) and the
# Postgres lines of `a_postgres_url_on_one_line_is_read` and
# `a_postgres_url_that_is_refused_is_not_repeated` (a line of either scheme is
# taken as Postgres, named `js-lease-server`, with no SQLite gate; a URL that
# does not parse is refused by kind, without the URL); and `from_flags` /
# `from_file`: the gate without `--store`, a key that is absent, and a file
# that could not be read.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.refusal import BadValue
from js_config.secret import SecretFiles
from js_state.postgres import PostgresConfig
from js_config.store import (
    ONE_LINE,
    StoreSetting,
    store_from_file,
    store_from_flags,
)

comptime STORE = "/etc/js/store"
comptime SHAPE = "/etc/js/store must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>"
comptime NOT_PARSED = "/etc/js/store: the connection URL does not parse"
comptime SQLITE_FOR = ": SQLite is for tests and single-node development"


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """Files held in memory: a path and the bytes it holds."""

    var paths: List[String]
    var contents: List[List[UInt8]]

    def __init__(out self):
        self.paths = List[String]()
        self.contents = List[List[UInt8]]()

    def add(mut self, path: String, text: String):
        var bytes = List[UInt8]()
        for b in text.as_bytes():
            bytes.append(b)
        self.add_bytes(path, bytes^)

    def add_bytes(mut self, path: String, var bytes: List[UInt8]):
        self.paths.append(path.copy())
        self.contents.append(bytes^)

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.contents[i].copy()
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return String(unsafe_from_utf8=Span(self.contents[i]))
        raise BadValue(String("No such file or directory (os error 2)"))


def _held(text: String) -> MemoryFiles:
    """A set of files with the store file `STORE` holding `text`."""
    var files = MemoryFiles()
    files.add(STORE, text)
    return files^


def _taken(setting: StoreSetting) -> String:
    """What a taken setting is: `accepted: {path}` for SQLite, or
    `postgres: {host}:{port} {application name}` for Postgres."""
    if setting.is_postgres():
        ref config = setting.postgres.value()
        return (
            "postgres: "
            + config.host()
            + ":"
            + String(config.port())
            + " "
            + config.application_name()
        )
    return "accepted: " + setting.sqlite_path


def _flags(text: String, allow_sqlite: Bool) -> String:
    """The refusal `store_from_flags` gives for a store file holding `text`
    (`flag: message`), or `accepted: {path}` when it takes it."""
    try:
        var setting = store_from_flags(
            Optional[String](String(STORE)), allow_sqlite, _held(text)
        )
        return _taken(setting.value())
    except e:
        return String(e)


def _file(text: String, allow_sqlite: Bool) -> String:
    try:
        var setting = store_from_file(
            Optional[String](String(STORE)), allow_sqlite, _held(text)
        )
        return _taken(setting.value())
    except e:
        return String(e)


def test_a_sqlite_line_with_the_gate_names_its_absolute_file() raises:
    for text in [
        "sqlite:/var/lib/js/state.db",
        "sqlite:/var/lib/js/state.db\n",
        "sqlite:/var/lib/js/state.db\r\n",
        "\n  sqlite:/var/lib/js/state.db  \n\n",
    ]:
        assert_equal(
            _flags(String(text), True), "accepted: /var/lib/js/state.db"
        )
        assert_equal(
            _file(String(text), True), "accepted: /var/lib/js/state.db"
        )


def test_a_sqlite_path_keeps_the_text_after_the_prefix_whole() raises:
    assert_equal(
        _flags("sqlite:/var/lib/with space/state.db", True),
        "accepted: /var/lib/with space/state.db",
    )
    assert_equal(_flags("sqlite:/", True), "accepted: /")


def test_a_file_of_another_shape_is_refused_without_its_content() raises:
    for text in [
        "",
        " \n\n",
        "postgres://a@h/d\npostgres://b@h/d",
        "sqlite:/a\nsqlite:/b",
        "mysql://js:pw-0123@db.example.org/js",
        "sqlite:relative/state.db",
        "sqlite:",
        "sqlite: /var/lib/js/state.db",
        " sqlite :/var/lib/js/state.db",
        "SQLITE:/var/lib/js/state.db",
    ]:
        assert_equal(
            _flags(String(text), True), "--store: " + String(SHAPE)
        )
        assert_equal(
            _file(String(text), True), "server.store: " + String(SHAPE)
        )


def test_a_file_of_bytes_that_are_not_utf8_is_refused_by_its_shape() raises:
    var files = MemoryFiles()
    var bytes = List[UInt8]()
    bytes.append(UInt8(0x70))
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    files.add_bytes(STORE, bytes^)
    var by_flag = String()
    try:
        _ = store_from_flags(Optional[String](String(STORE)), True, files)
    except e:
        by_flag = String(e)
    assert_equal(by_flag, "--store: " + String(SHAPE))
    var by_file = String()
    try:
        _ = store_from_file(Optional[String](String(STORE)), True, files)
    except e:
        by_file = String(e)
    assert_equal(by_file, "server.store: " + String(SHAPE))


def test_the_shape_text_is_what_the_refusals_say_the_file_must_hold() raises:
    assert_equal(
        String(ONE_LINE),
        "must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>",
    )


def test_sqlite_needs_the_gate() raises:
    assert_equal(
        _flags("sqlite:/var/lib/js/state.db", False),
        "--store: /etc/js/store names a sqlite: store, which is accepted only with --allow-sqlite-store"
        + SQLITE_FOR,
    )
    assert_equal(
        _file("sqlite:/var/lib/js/state.db", False),
        "server.store: /etc/js/store names a sqlite: store, which is accepted only with server.allow_sqlite_store = true"
        + SQLITE_FOR,
    )


def test_the_gate_is_asked_before_the_path_is_checked_to_be_absolute() raises:
    assert_equal(
        _flags("sqlite:relative/state.db", False),
        "--store: /etc/js/store names a sqlite: store, which is accepted only with --allow-sqlite-store"
        + SQLITE_FOR,
    )


def test_a_postgres_line_is_taken_as_postgres_without_the_sqlite_gate() raises:
    for text in [
        "postgres://js:pw-0123@db.example.org/js",
        "postgresql://js:pw-0123@db.example.org/js\n",
        "\n  postgres://js:pw-0123@db.example.org:6432/js  \n\n",
        "postgres://js:pw-0123@db.example.org/js?sslmode=require",
    ]:
        var port = "5432"
        if ":6432" in text:
            port = "6432"
        var want = "postgres: db.example.org:" + port + " js-lease-server"
        assert_equal(_flags(String(text), False), want)
        assert_equal(_file(String(text), False), want)
        assert_equal(_flags(String(text), True), want)


def test_a_postgres_setting_is_not_sqlite_and_a_sqlite_one_is_not_postgres() raises:
    var pg = store_from_flags(
        Optional[String](String(STORE)),
        False,
        _held("postgres://js:pw-0123@db.example.org/js"),
    ).value().copy()
    assert_true(pg.is_postgres())
    assert_equal(pg.sqlite_path, "")
    assert_equal(pg.postgres.value().application_name(), "js-lease-server")
    assert_equal(pg.postgres.value().user().value(), "js")
    assert_equal(pg.postgres.value().dbname().value(), "js")
    var lite = store_from_flags(
        Optional[String](String(STORE)),
        True,
        _held("sqlite:/var/lib/js/state.db"),
    ).value().copy()
    assert_false(lite.is_postgres())
    assert_false(Bool(lite.postgres))
    assert_true(pg != lite)


def test_a_postgres_url_that_does_not_parse_is_refused_without_its_url() raises:
    for text in [
        "postgres://js:pw-0123@db.example.org:port-9/js",
        "postgres://js:pw-0123@db.example.org/js?bogus-9=1",
        "postgresql://js:pw-0123@db.example.org:70000/js",
    ]:
        var by_flag = _flags(String(text), False)
        var by_file = _file(String(text), False)
        assert_equal(by_flag, "--store: " + String(NOT_PARSED))
        assert_equal(by_file, "server.store: " + String(NOT_PARSED))
        assert_equal(_flags(String(text), True), by_flag)


def test_a_postgres_url_refused_for_another_reason_says_that_reason_only() raises:
    assert_equal(
        _flags("postgres:///js", False),
        "--store: /etc/js/store: the state store URL names no host",
    )
    assert_equal(
        _file("postgres://js:pw-0123@db.example.org/js?sslmode=verify-full", False),
        "server.store: /etc/js/store: the state store's sslmode verify-ca and verify-full need a root certificate (sslrootcert)",
    )


def test_a_postgres_refusal_is_a_flag_refusal_or_a_file_refusal() raises:
    var flag = String()
    var place = String("none")
    try:
        _ = store_from_flags(
            Optional[String](String(STORE)),
            False,
            _held("postgres://js@db.example.org:port-9/js"),
        )
    except e:
        flag = e.flag.copy()
        if e.place:
            place = e.place.value().copy()
    assert_equal(flag, "--store")
    assert_equal(place, "none")
    try:
        _ = store_from_file(
            Optional[String](String(STORE)),
            False,
            _held("postgres://js@db.example.org:port-9/js"),
        )
    except e:
        flag = e.flag.copy()
        if e.place:
            place = e.place.value().copy()
    assert_equal(flag, "--config")
    assert_equal(place, "server.store")


def test_the_gate_without_a_store_is_refused_as_doing_nothing() raises:
    var said = String()
    try:
        _ = store_from_flags(Optional[String](), True, MemoryFiles())
    except e:
        said = String(e)
        assert_equal(e.flag, "--allow-sqlite-store")
    assert_equal(said, "--allow-sqlite-store: requires --store")


def test_no_store_and_no_gate_is_no_setting() raises:
    var by_flag = store_from_flags(Optional[String](), False, MemoryFiles())
    assert_false(Bool(by_flag))


def test_a_store_key_that_is_absent_is_no_setting_with_or_without_the_gate() raises:
    var off = store_from_file(Optional[String](), False, MemoryFiles())
    var on = store_from_file(Optional[String](), True, MemoryFiles())
    assert_false(Bool(off))
    assert_false(Bool(on))


def test_a_store_file_that_could_not_be_read_is_refused_with_the_reason_whole() raises:
    var by_flag = String()
    try:
        _ = store_from_flags(
            Optional[String](String("/etc/js/none")), True, MemoryFiles()
        )
    except e:
        by_flag = String(e)
        assert_equal(e.flag, "--store")
    assert_equal(
        by_flag, "--store: /etc/js/none: No such file or directory (os error 2)"
    )
    var by_file = String()
    try:
        _ = store_from_file(
            Optional[String](String("/etc/js/none")), True, MemoryFiles()
        )
    except e:
        by_file = String(e)
        assert_equal(e.flag, "--config")
    assert_equal(
        by_file,
        "server.store: /etc/js/none: No such file or directory (os error 2)",
    )


def test_two_settings_are_equal_when_their_files_are() raises:
    assert_true(StoreSetting(String("/a")) == StoreSetting(String("/a")))
    assert_true(StoreSetting(String("/a")) != StoreSetting(String("/b")))


def test_two_postgres_settings_are_equal_when_their_connections_are() raises:
    def pg(url: String) raises -> StoreSetting:
        return StoreSetting(postgres=PostgresConfig.parse(url))

    var base = "postgres://js:pw@db.example.org/js"
    assert_true(pg(base) == pg(base))
    assert_true(pg(base) != pg("postgres://js:pw@db2.example.org/js"))
    assert_true(pg(base) != pg("postgres://js:pw@db.example.org:6432/js"))
    assert_true(pg(base) != pg("postgres://other:pw@db.example.org/js"))
    assert_true(pg(base) != pg("postgres://js:pw@db.example.org/other"))
    var other = PostgresConfig.parse(base).with_schema("other_schema")
    assert_true(pg(base) != StoreSetting(postgres=other^))
    assert_true(pg(base) != pg(base + "?application_name=other"))
    assert_true(pg(base) != StoreSetting(String("/a")))


def main() raises:
    test_a_sqlite_line_with_the_gate_names_its_absolute_file()
    test_a_sqlite_path_keeps_the_text_after_the_prefix_whole()
    test_a_file_of_another_shape_is_refused_without_its_content()
    test_a_file_of_bytes_that_are_not_utf8_is_refused_by_its_shape()
    test_the_shape_text_is_what_the_refusals_say_the_file_must_hold()
    test_sqlite_needs_the_gate()
    test_the_gate_is_asked_before_the_path_is_checked_to_be_absolute()
    test_a_postgres_line_is_taken_as_postgres_without_the_sqlite_gate()
    test_a_postgres_setting_is_not_sqlite_and_a_sqlite_one_is_not_postgres()
    test_a_postgres_url_that_does_not_parse_is_refused_without_its_url()
    test_a_postgres_url_refused_for_another_reason_says_that_reason_only()
    test_a_postgres_refusal_is_a_flag_refusal_or_a_file_refusal()
    test_the_gate_without_a_store_is_refused_as_doing_nothing()
    test_no_store_and_no_gate_is_no_setting()
    test_a_store_key_that_is_absent_is_no_setting_with_or_without_the_gate()
    test_a_store_file_that_could_not_be_read_is_refused_with_the_reason_whole()
    test_two_settings_are_equal_when_their_files_are()
    test_two_postgres_settings_are_equal_when_their_connections_are()
    print("test_store: PASS")
