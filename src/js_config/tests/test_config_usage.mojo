# =============================================================================
# test_config_usage.mojo: the usage keys of the configuration file.
#
# The port of crates/js-lease-server/tests/server/config_usage.rs: the tests
# a_file_without_usage_keys_has_the_flags_defaults,
# the_usage_keys_set_usage_as_the_flags_do and
# the_usage_keys_are_refused_with_the_flags_rules.
#
# Differences from the Rust tests: the files are in memory (`MemoryFiles`,
# which answers the reads of the secret files and of the configuration
# file), so the state file is the fixed text `/var/js/state` and the default
# usage file is `/var/js/usage.db` beside it, where Rust names both in a
# scratch directory. The loaded configuration is read as `config.usage` (the
# `UsageSetup`: `db`, `profile_store_bytes`, `history_retention_days`), where
# Rust reads `usage_db()`, `profile_store_bytes()` and
# `history_retention_days()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.config import ServerConfig
from js_config.config_file import load_config_file
from js_config.refusal import BadValue
from js_config.secret import SecretFiles

comptime PATH = "/etc/js/js.toml"
comptime CLIENT_TOKEN = "/etc/js/client-token"
comptime TOKEN = "abcdefghijklmnopqrstuvwxyz012345"
comptime MAX = "18446744073709551615"


struct _Files(SecretFiles, Copyable, Movable):
    """The two files of a start: the configuration file and the client's
    token file."""

    var config: String

    def __init__(out self, config: String):
        self.config = config.copy()

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        if path != CLIENT_TOKEN:
            raise BadValue(path + ": No such file or directory (os error 2)")
        var out = List[UInt8]()
        for b in (String(TOKEN) + "\n").as_bytes():
            out.append(b)
        return out^

    def read_plain(self, path: String) raises BadValue -> String:
        if path != PATH:
            raise BadValue("No such file or directory (os error 2)")
        return self.config.copy()


def _text(lines: String) -> String:
    """A whole file: the `[server]` table with `lines` after its keys, and one
    joined pool."""
    return (
        String(
            '[server]\nstate_file = "/var/js/state"\nboot ='
            ' "initialise"\nclient_token_file ='
            ' "/etc/js/client-token"\nagent_listen ='
            ' "127.0.0.2:7301"\n'
        )
        + lines
        + '\n[[pool]]\nkind = "joined"\nname = "hosts"\nclass ='
        ' "whole-node"\nexec = "none"\nmax_machines = 6\nshape = {'
        " cpu_millis = 8000, memory_bytes = 17179869184 }\ncapabilities = {"
        ' arch = "x86_64" }\n'
    )


def _loaded(lines: String) raises -> ServerConfig:
    var files = _Files(_text(lines))
    return load_config_file(PATH, files)


def _refusal(lines: String) -> String:
    """The message the file with `lines` is refused with; `accepted` when it
    loads."""
    try:
        var files = _Files(_text(lines))
        _ = load_config_file(PATH, files)
    except e:
        return String(e)
    return String("accepted")


def test_a_file_without_usage_keys_has_the_flags_defaults() raises:
    var config = _loaded("")
    assert_equal(config.usage.db.value(), "/var/js/usage.db")
    assert_equal(config.usage.profile_store_bytes, UInt64(268_435_456))
    assert_equal(config.usage.history_retention_days, UInt64(90))


def test_the_usage_keys_set_usage_as_the_flags_do() raises:
    var given = _loaded(
        'usage_db = "/var/lib/js/u.db"\nprofile_store_bytes ='
        " 1\nhistory_retention_days = 1"
    )
    assert_equal(given.usage.db.value(), "/var/lib/js/u.db")
    assert_equal(given.usage.profile_store_bytes, UInt64(1))
    assert_equal(given.usage.history_retention_days, UInt64(1))

    var off = _loaded("usage_off = true")
    assert_false(Bool(off.usage.db))

    var not_off = _loaded("usage_off = false")
    assert_equal(not_off.usage.db.value(), "/var/js/usage.db")


def test_the_usage_keys_are_refused_with_the_flags_rules() raises:
    assert_equal(
        _refusal("profile_store_bytes = 0"),
        "server.profile_store_bytes: must be from 1 to " + MAX,
    )
    assert_equal(
        _refusal("profile_store_bytes = -1"),
        "server.profile_store_bytes: must not be negative",
    )
    assert_equal(
        _refusal('profile_store_bytes = "lots"'),
        "server.profile_store_bytes: must be an integer",
    )
    assert_equal(
        _refusal("history_retention_days = 0"),
        "server.history_retention_days: must be from 1 to " + MAX,
    )
    assert_equal(
        _refusal('history_retention_days = "90d"'),
        "server.history_retention_days: must be an integer",
    )
    assert_equal(
        _refusal('usage_off = "yes"'),
        "server.usage_off: must be true or false",
    )
    assert_equal(
        _refusal("usage_db = 5"), "server.usage_db: must be a string"
    )
    assert_equal(
        _refusal('usage_db = "u.db"\nusage_off = true'),
        "server.usage_db: not allowed with server.usage_off",
    )


def main() raises:
    test_a_file_without_usage_keys_has_the_flags_defaults()
    test_the_usage_keys_set_usage_as_the_flags_do()
    test_the_usage_keys_are_refused_with_the_flags_rules()
    print("test_config_usage: PASS")
