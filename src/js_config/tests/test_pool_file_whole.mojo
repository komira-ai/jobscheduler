# =============================================================================
# test_pool_file_whole.mojo: the pool file of `--agent-pool-config`
# (`js_config/pool_file.mojo`): the whole-node keys, `max_machines`, the order
# of the checks, the mixed pool, the share class, the warnings and the reading
# of a file.
#
# The ported cases of crates/js-lease-server/src/agent_pool_tests.rs:
# `a_whole_node_pool_takes_the_tables_defaults_and_every_key`,
# `deprecated_max_reserve_attempts_still_parses_and_does_nothing`,
# `deprecated_whole_node_keys_load_with_one_warning_each`,
# `old_pool_files_load_unchanged`,
# `a_retired_join_token_file_key_loads_unread_and_is_noted`,
# `a_surplus_is_a_warning_not_an_error`,
# `a_file_that_cannot_be_read_or_parsed_is_refused_with_its_path`,
# `whole_node_mistakes_are_refused_by_name`,
# `a_mixed_pool_is_validated_then_refused_as_not_served`,
# `a_share_class_is_read_beside_the_pools_class`,
# `a_share_class_may_not_name_a_shipped_class`,
# `a_pool_file_without_max_machines_loads_with_no_machine_cap`,
# `a_named_max_machines_is_still_held_to_its_range` and
# `a_whole_node_pool_file_without_max_machines_loads`.
# A file is read through an in-memory `SecretFiles` of this file, and once
# through the host's files in a directory of `mkdtemp()`.
# =============================================================================

from std.os import remove, rmdir
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_config.pool_file import (
    DRAIN_AFTER_DEPRECATED,
    MAX_RESERVE_ATTEMPTS_DEPRECATED,
    PoolFile,
    parse_pool_file,
    parse_pool_file_with,
    read_pool_file,
    surplus_warning,
)
from js_config.pool_settings import PoolSettings, WholeNode
from js_config.refusal import BadValue
from js_config.secret import HostFiles, SecretFiles

comptime MINIMAL = "name = \"mac\"\nclass = \"mac-host\"\nmax_machines = 4\n[shape]\ncpu_millis = 4000\nmemory_bytes = 8589934592\n"
comptime MIXED_UNSERVED = "a mixed pool (a class that books part of a host) is not served by this server yet"
comptime KNOWN_POOL = "`name`, `class`, `max_machines`, `shape`, `memory_schedulable_percent`, `capabilities`, `heartbeat_interval`, `grace`, `lost_retention`, `exec`, `max_whole_node`, `max_draining`, `max_whole_node_per_consumer`, `keep_for_ordinary`, `allow_last_capable`, `drain_after`, `drain_deadline`, `reserve_backoff`, `max_reserve_attempts`, `prepare_timeout`, `max_replace`, `regain_grace`, `share_class`, `join_token_file`"
comptime TOO_LONG = "capabilities hold more or longer entries than the wire allows"
comptime BAD_DURATION = " is not a positive duration such as 600, 600s, 250ms, 10m or 1h"
comptime PERCENT_RANGE = "memory_schedulable_percent must be from 1 to 100"
comptime FLAG = "--agent-pool-config"


# --- helpers ------------------------------------------------------------------


def _with(extra: String) -> String:
    """Top-level keys go before the first table, so splice them in front."""
    return extra + "\n" + String(MINIMAL)


def _whole(extra: String) -> String:
    return _with(extra).replace("mac-host", "whole-node")


def _uncapped(text: String) -> String:
    return text.replace("max_machines = 4\n", "")


def _repeat(unit: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += unit
    return out^


def _snip(
    line: Int, column: Int, source: String, marks: Int, message: String
) -> String:
    """The refusal of the toml crate's form, for a line of one digit."""
    var text = String(
        "TOML parse error at line ", line, ", column ", column, "\n  |\n"
    )
    text += String(line) + " | " + source + "\n  |"
    text += _repeat(" ", column) + _repeat("^", marks)
    return text + "\n" + message + "\n"


def _unknown(key: String, known: String) -> String:
    return "unknown field `" + key + "`, expected one of " + known


def _refusal(text: String) -> String:
    """The reason `parse_pool_file(text)` refuses with; `accepted` when it
    loads."""
    try:
        _ = parse_pool_file(text)
    except e:
        return e.reason.copy()
    return String("accepted")


def _refusal_mixed(text: String) -> String:
    """The same for a file whose class names read as one that books part of a
    host."""
    try:
        _ = parse_pool_file_with(text, True)
    except e:
        return e.reason.copy()
    return String("accepted")


def _load(text: String) raises -> PoolSettings:
    var file = parse_pool_file(text)
    return file.pool.copy()


def _file(text: String) raises -> PoolFile:
    return parse_pool_file(text)


def _opt_same(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if a:
        return a.value() == b.value()
    return True


def _same(a: PoolSettings, b: PoolSettings) -> Bool:
    """Whether two pools hold the same settings."""
    if a.name != b.name or a.class_ != b.class_ or a.shape != b.shape:
        return False
    if not _opt_same(a.max_machines, b.max_machines):
        return False
    if a.memory_percent != b.memory_percent:
        return False
    if a.heartbeat_interval_ms != b.heartbeat_interval_ms:
        return False
    if a.grace_ms != b.grace_ms or a.lost_retention_ms != b.lost_retention_ms:
        return False
    if Bool(a.whole_node) != Bool(b.whole_node):
        return False
    if a.whole_node and a.whole_node.value() != b.whole_node.value():
        return False
    if Bool(a.exec) != Bool(b.exec):
        return False
    if a.exec and a.exec.value() != b.exec.value():
        return False
    return Bool(a.share_class) == Bool(b.share_class)


def _has(opt: Optional[UInt64], want: UInt64) -> Bool:
    """Whether `opt` is set to `want`."""
    if not opt:
        return False
    return opt.value() == want


def _whole_of(text: String) raises -> WholeNode:
    var pool = _load(text)
    assert_true(Bool(pool.whole_node))
    return pool.whole_node.value().copy()


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """Files held in memory: a path to its text, or to the reason it cannot be
    read."""

    var paths: List[String]
    var texts: List[String]
    var failing: List[String]
    var reasons: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.texts = List[String]()
        self.failing = List[String]()
        self.reasons = List[String]()

    def put(mut self, path: String, text: String):
        self.paths.append(path.copy())
        self.texts.append(text.copy())

    def fail(mut self, path: String, reason: String):
        self.failing.append(path.copy())
        self.reasons.append(reason.copy())

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.failing)):
            if self.failing[i] == path:
                raise BadValue(self.reasons[i].copy())
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.texts[i].copy()
        raise BadValue(String("No such file or directory (os error 2)"))


def _read_error(path: String, files: MemoryFiles) -> String:
    try:
        _ = read_pool_file(path, files)
    except e:
        return String(e)
    return String("accepted")


# --- whole-node keys ---------------------------------------------------------------------


def test_a_whole_node_pool_takes_the_tables_defaults() raises:
    var w = _whole_of(_whole(""))
    assert_true(w == WholeNode.dedicated(Optional[UInt64](UInt64(4))))
    assert_true(_has(w.max_whole_node, 4))
    assert_equal(w.max_draining, UInt64(1))
    assert_equal(w.keep_for_ordinary, UInt64(0))
    assert_false(Bool(w.max_whole_node_per_consumer))
    assert_false(w.allow_last_capable)
    assert_equal(w.drain_after_ms, UInt64(0))
    assert_false(Bool(w.drain_deadline_ms))
    assert_equal(w.reserve_backoff_ms, UInt64(300000))
    assert_equal(w.max_reserve_attempts, UInt32(2))
    assert_equal(w.max_replace, UInt32(3))
    assert_equal(w.prepare_timeout_ms, UInt64(600000))
    assert_equal(w.regain_grace_ms, UInt64(15000))


def test_a_whole_node_pool_carries_every_key() raises:
    var all = _whole_of(
        _whole(
            "max_whole_node = 3\nmax_draining = 2\nmax_whole_node_per_consumer = 1\n"
            "keep_for_ordinary = 0\nallow_last_capable = true\ndrain_after = \"1m\"\n"
            "drain_deadline = \"2h\"\nreserve_backoff = \"30s\"\nmax_reserve_attempts = 5\n"
            "prepare_timeout = \"20m\"\nmax_replace = 7\nregain_grace = \"45\""
        )
    )
    var expected = WholeNode(
        max_whole_node=Optional[UInt64](3),
        max_draining=2,
        max_whole_node_per_consumer=Optional[UInt64](1),
        keep_for_ordinary=0,
        allow_last_capable=True,
        drain_after_ms=60000,
        drain_deadline_ms=Optional[UInt64](7200000),
        reserve_backoff_ms=30000,
        max_reserve_attempts=5,
        prepare_timeout_ms=1200000,
        max_replace=7,
        regain_grace_ms=45000,
    )
    assert_true(all == expected)


def test_drain_after_accepts_zero_in_each_spelling_and_no_other() raises:
    for zero in ["0", "0s", "0m", "0h"]:
        var w = _whole_of(_whole('drain_after = "' + String(zero) + '"'))
        assert_equal(w.drain_after_ms, UInt64(0))
    for bad in ["soon", "0ms", "0smh"]:
        assert_equal(
            _refusal(_whole('drain_after = "' + String(bad) + '"')),
            'drain_after: "' + String(bad) + '"' + BAD_DURATION,
        )
    assert_equal(_whole_of(_whole('drain_after = "1m"')).drain_after_ms, UInt64(60000))


def test_whole_node_durations_are_refused_naming_the_field() raises:
    for field in ["reserve_backoff", "prepare_timeout", "regain_grace", "drain_deadline"]:
        for bad in ["0", "0s", "soon"]:
            var name = String(field)
            assert_equal(
                _refusal(_whole(name + ' = "' + String(bad) + '"')),
                name + ': "' + String(bad) + '"' + BAD_DURATION,
            )


def test_a_whole_node_count_of_zero_is_refused_naming_the_key() raises:
    for key in ["max_whole_node", "max_draining", "max_whole_node_per_consumer", "max_reserve_attempts", "max_replace"]:
        var name = String(key)
        assert_equal(
            _refusal(_whole(name + " = 0")), name + " must be at least 1"
        )


def test_a_dedicated_pool_keeps_no_host_for_ordinary_work() raises:
    assert_equal(
        _refusal(_whole("keep_for_ordinary = 1")),
        "keep_for_ordinary is for mixed pools; a dedicated pool keeps none",
    )
    assert_equal(_whole_of(_whole("keep_for_ordinary = 0")).keep_for_ordinary, UInt64(0))


def test_a_dedicated_pool_may_not_allow_more_whole_hosts_than_machines() raises:
    assert_equal(
        _refusal(_whole("max_whole_node = 5")),
        "max_whole_node must not exceed max_machines",
    )
    assert_true(_has(_whole_of(_whole("max_whole_node = 4")).max_whole_node, 4))


def test_the_removed_max_draining_fraction_is_an_unknown_key() raises:
    assert_equal(
        _refusal(_whole("max_draining_fraction = 0.5")),
        _snip(1, 1, "max_draining_fraction = 0.5", 21, _unknown("max_draining_fraction", KNOWN_POOL)),
    )


def test_whole_node_keys_need_a_whole_node_class() raises:
    var reason = "whole-node keys need a whole-node class"
    assert_equal(_refusal(_with("max_draining = 2")), reason)
    assert_equal(_refusal(_with("max_whole_node = 2")), reason)
    assert_equal(_refusal(_with("allow_last_capable = false")), reason)
    assert_equal(_refusal(_with('regain_grace = "1m"')), reason)
    assert_equal(_refusal(_with('max_reserve_attempts = 1')), reason)
    var old = (
        'name = "gpus"\nclass = "gpu-host"\nmax_machines = 8\n'
        "[shape]\ncpu_millis = 8000\nmemory_bytes = 1024\ngpus = 1\ngpu_class = \"a\"\n"
    )
    var loaded = _load(old)
    assert_false(Bool(loaded.whole_node))
    assert_equal(_refusal("max_whole_node = 2\n" + old), reason)
    assert_equal(loaded.memory_percent.get(), UInt8(100))


def test_a_whole_node_pool_file_without_max_machines_loads() raises:
    var bare = _file(_uncapped(_whole("")))
    assert_true(bare.pool.whole_node.value() == WholeNode.dedicated(Optional[UInt64]()))
    assert_false(Bool(bare.pool.whole_node.value().max_whole_node))
    assert_equal(bare.pool.whole_surplus(), UInt64(0))
    assert_false(Bool(bare.surplus))
    assert_false(Bool(surplus_warning(bare.pool)))
    var two = _file(_uncapped(_whole("max_whole_node = 2")))
    assert_true(_has(two.pool.whole_node.value().max_whole_node, 2))
    assert_equal(two.pool.whole_surplus(), UInt64(0))
    var slow = _whole_of(_uncapped(_whole('prepare_timeout = "20m"')))
    assert_false(Bool(slow.max_whole_node))
    assert_equal(slow.prepare_timeout_ms, UInt64(1200000))
    var many = _whole_of(_uncapped(_whole("max_whole_node = 1000000")))
    assert_true(_has(many.max_whole_node, 1000000))
    assert_equal(
        _refusal(_uncapped(_whole("max_whole_node = 0"))),
        "max_whole_node must be at least 1",
    )
    assert_equal(
        _refusal(_uncapped(_whole("keep_for_ordinary = 1"))),
        "keep_for_ordinary is for mixed pools; a dedicated pool keeps none",
    )
    assert_equal(
        _refusal_mixed(_uncapped(_with("max_whole_node = 2"))), MIXED_UNSERVED
    )
    assert_equal(_refusal_mixed(_uncapped(_with(""))), MIXED_UNSERVED)


# --- max_machines ------------------------------------------------------------------------


def test_a_pool_file_without_max_machines_loads_with_no_machine_cap() raises:
    var loaded = _load(_uncapped(MINIMAL))
    assert_false(Bool(loaded.max_machines))
    assert_equal(loaded.whole_surplus(), UInt64(0))
    assert_equal(loaded.shape.resources().cpu_millis(), UInt64(4000))
    assert_false(_same(loaded, _load(MINIMAL)))
    var gpus = (
        'name = "gpus"\nclass = "gpu-host"\n[shape]\ncpu_millis = 8000\n'
        'memory_bytes = 1024\ngpus = 1\ngpu_class = "a"\n'
    )
    assert_false(Bool(_load(gpus).max_machines))


def test_a_named_max_machines_is_held_to_its_range() raises:
    var reason = "max_machines must be from 1 to 262144"
    for most in [1, 262144]:
        var pool = _load(String(MINIMAL).replace("max_machines = 4", "max_machines = " + String(most)))
        assert_equal(pool.max_machines.value(), UInt64(most))
    for most in [0, 262145, 999999]:
        assert_equal(
            _refusal(String(MINIMAL).replace("max_machines = 4", "max_machines = " + String(most))),
            reason,
        )


# --- the order of the checks ----------------------------------------------------------------


def test_the_checks_run_in_the_order_of_the_rust_loader() raises:
    var bad_name = String(MINIMAL).replace('"mac"', '"Mac"').replace('"mac-host"', '"No Good"')
    assert_true(_refusal(bad_name).startswith("name: "))
    var bad_class = String(MINIMAL).replace('"mac-host"', '"No Good"').replace("max_machines = 4", "max_machines = 0")
    assert_true(_refusal(bad_class).startswith("class: "))
    # The whole-node keys are read before the machine count is ranged.
    assert_equal(
        _refusal(_whole('drain_after = "soon"').replace("max_machines = 4", "max_machines = 0")),
        'drain_after: "soon"' + BAD_DURATION,
    )
    assert_equal(
        _refusal(_whole("").replace("max_machines = 4", "max_machines = 0")),
        "max_machines must be from 1 to 262144",
    )
    # The shape's caps come before the capabilities and the durations.
    var caps = String(MINIMAL).replace("4000", "99999999999") + "[capabilities]\n" + _repeat("x", 65) + ' = "v"\n'
    assert_equal(_refusal(caps), "shape.cpu_millis is above the wire's cap of 4294967296")
    assert_equal(
        _refusal(_with('grace = "soon"') + "[capabilities]\n" + _repeat("x", 65) + ' = "v"\n'),
        TOO_LONG,
    )
    # A bad duration comes before the percent and the disk check.
    var quota = '[capabilities]\nscratch-quota = "project"\n'
    assert_equal(
        _refusal(_with('grace = "soon"\nmemory_schedulable_percent = 0') + quota),
        'grace: "soon"' + BAD_DURATION,
    )
    assert_equal(_refusal(_with("memory_schedulable_percent = 0\ngrace = \"5s\"")), PERCENT_RANGE)
    assert_true(
        _refusal(_with('grace = "5s"') + quota).startswith("shape.disk_bytes: ")
    )
    # The timing comes before the retention, the retention before the whole-node settings.
    assert_equal(
        _refusal(_with('grace = "5s"\nlost_retention = "1s"')),
        "heartbeat_interval and grace: grace_ms contradicts another field",
    )
    assert_true(
        _refusal(_whole('lost_retention = "1s"\nmax_whole_node = 0')).startswith("lost_retention: ")
    )
    # The whole-node settings come before the exec mode, the exec mode before the share class.
    assert_equal(
        _refusal(_whole('max_whole_node = 0\nexec = "vm"')),
        "max_whole_node must be at least 1",
    )
    assert_true(
        _refusal(_with('exec = "vm"\nshare_class = "mac-host"')).startswith("exec: ")
    )


# --- mixed pools --------------------------------------------------------------------------------


def test_a_mixed_pool_is_validated_then_refused_as_not_served() raises:
    assert_equal(_refusal_mixed(_with("max_whole_node = 3")), MIXED_UNSERVED)
    assert_equal(_refusal_mixed(_with("")), MIXED_UNSERVED)
    assert_equal(
        _refusal_mixed(_with("max_whole_node = 4")),
        "max_whole_node plus keep_for_ordinary must not exceed max_machines",
    )
    assert_equal(
        _refusal_mixed(_with("max_whole_node = 0")),
        "max_whole_node must be at least 1",
    )
    assert_equal(_refusal_mixed(_with("keep_for_ordinary = 1")), MIXED_UNSERVED)
    assert_equal(
        MIXED_UNSERVED,
        "a mixed pool (a class that books part of a host) is not served by this server yet",
    )


def test_a_mixed_pool_is_refused_after_every_other_check() raises:
    assert_equal(
        _refusal_mixed(_with('grace = "5s"')),
        "heartbeat_interval and grace: grace_ms contradicts another field",
    )
    assert_equal(_refusal_mixed(_with("memory_schedulable_percent = 0")), PERCENT_RANGE)
    assert_equal(
        _refusal_mixed(_with('share_class = "mixed"')),
        "share_class: must name a class that books part of a host, other than the pool's class",
    )


# --- share class ---------------------------------------------------------------------------------


def test_a_share_class_is_read_beside_the_pools_class() raises:
    var pool = _load(_whole('share_class = "share"'))
    assert_equal(pool.share_class.value().id().as_str(), "share")
    assert_true(pool.share_class.value().admission().is_book())
    assert_false(Bool(_load(_whole("")).share_class))


def test_a_share_class_that_is_the_pools_class_is_refused() raises:
    assert_equal(
        _refusal(_with('share_class = "mac-host"')),
        "share_class: must name a class that books part of a host, other than the pool's class",
    )


def test_a_share_class_that_is_not_an_id_is_refused_naming_the_key() raises:
    assert_equal(
        _refusal(_whole('share_class = "Not An Id"')),
        'share_class: class id "Not An Id" must be 1 to 63 characters of [a-z0-9._-]',
    )


def test_a_share_class_may_not_name_a_shipped_class() raises:
    var cases = [
        ("mac-host", "whole-node"),
        ("mac-host", "gpu-host"),
        ("whole-node", "gpu-host"),
    ]
    for entry in cases:
        var text = _with('share_class = "' + entry[1] + '"').replace("mac-host", entry[0])
        assert_equal(
            _refusal(text),
            "share_class: \"" + entry[1] + "\" is a shipped class that books a whole host",
        )


# --- notes: deprecated keys, the retired key, the surplus ------------------------------------------


def test_deprecated_whole_node_keys_load_with_one_warning_each() raises:
    assert_equal(len(_file(_whole("")).deprecated), 0)
    var after = _file(_whole('drain_after = "1m"')).deprecated.copy()
    assert_equal(len(after), 1)
    assert_equal(after[0], DRAIN_AFTER_DEPRECATED)
    var attempts = _file(_whole("max_reserve_attempts = 5")).deprecated.copy()
    assert_equal(len(attempts), 1)
    assert_equal(attempts[0], MAX_RESERVE_ATTEMPTS_DEPRECATED)
    var both = _file(_whole('drain_after = "0"\nmax_reserve_attempts = 1')).deprecated.copy()
    assert_equal(len(both), 2)
    assert_equal(both[0], DRAIN_AFTER_DEPRECATED)
    assert_equal(both[1], MAX_RESERVE_ATTEMPTS_DEPRECATED)


def test_the_deprecated_warnings_say_what_to_drop() raises:
    assert_equal(
        DRAIN_AFTER_DEPRECATED,
        "drain_after is deprecated and does nothing: a whole-node request reserves a host at once (drop the key)",
    )
    assert_equal(
        MAX_RESERVE_ATTEMPTS_DEPRECATED,
        "max_reserve_attempts is deprecated and does nothing: a reservation is never given up (drop the key)",
    )


def test_a_deprecated_max_reserve_attempts_parses_and_zero_is_refused() raises:
    assert_equal(_whole_of(_whole("max_reserve_attempts = 5")).max_reserve_attempts, UInt32(5))
    assert_equal(_whole_of(_whole("")).max_reserve_attempts, UInt32(2))
    assert_equal(
        _refusal(_whole("max_reserve_attempts = 0")),
        "max_reserve_attempts must be at least 1",
    )


def test_a_retired_join_token_file_key_loads_unread_and_is_noted() raises:
    var plain = _file(MINIMAL)
    var kept = _file(_with('join_token_file = "/nowhere/at/all"'))
    assert_false(plain.names_join_token_file)
    assert_true(kept.names_join_token_file)
    assert_true(_same(kept.pool, plain.pool))


def test_a_surplus_is_a_warning_not_an_error() raises:
    var file = _file(_whole("max_whole_node = 1"))
    assert_equal(
        file.surplus.value(),
        "max_whole_node is below max_machines, so 3 host(s) of the pool will serve nothing",
    )
    assert_equal(
        surplus_warning(file.pool).value(),
        "max_whole_node is below max_machines, so 3 host(s) of the pool will serve nothing",
    )
    assert_false(Bool(_file(_whole("")).surplus))
    assert_false(Bool(surplus_warning(_load(_whole("")))))
    assert_false(Bool(_file(_uncapped(MINIMAL)).surplus))
    assert_false(Bool(_file(MINIMAL).surplus))


# --- reading the file -------------------------------------------------------------------------------


def test_a_file_is_read_and_parsed_through_its_files() raises:
    var files = MemoryFiles()
    var text = _whole('drain_after = "30s"\nmax_reserve_attempts = 3')
    files.put("/pools/whole.toml", text)
    var loaded = read_pool_file("/pools/whole.toml", files)
    assert_true(_same(loaded.pool, _load(text)))
    assert_equal(len(loaded.deprecated), 2)
    assert_equal(loaded.deprecated[0], DRAIN_AFTER_DEPRECATED)
    assert_equal(loaded.deprecated[1], MAX_RESERVE_ATTEMPTS_DEPRECATED)
    assert_false(Bool(loaded.surplus))


def test_a_surplus_loads_through_read_with_its_warning() raises:
    var files = MemoryFiles()
    files.put("/pools/surplus.toml", _whole("max_whole_node = 1"))
    var loaded = read_pool_file("/pools/surplus.toml", files)
    assert_equal(
        loaded.surplus.value(),
        "max_whole_node is below max_machines, so 3 host(s) of the pool will serve nothing",
    )


def test_a_file_that_cannot_be_read_is_refused_with_its_path() raises:
    var files = MemoryFiles()
    assert_equal(
        _read_error("/pools/missing.toml", files),
        "--agent-pool-config: /pools/missing.toml: No such file or directory (os error 2)",
    )
    files.fail("/pools/binary.toml", "stream did not contain valid UTF-8")
    assert_equal(
        _read_error("/pools/binary.toml", files),
        "--agent-pool-config: /pools/binary.toml: stream did not contain valid UTF-8",
    )
    files.fail("/pools/dir", "Is a directory (os error 21)")
    assert_equal(
        _read_error("/pools/dir", files),
        "--agent-pool-config: /pools/dir: Is a directory (os error 21)",
    )


def test_a_file_that_is_not_a_pool_file_is_refused_with_its_path() raises:
    var files = MemoryFiles()
    files.put("/pools/bad.toml", "speed = 1\n")
    assert_equal(
        _read_error("/pools/bad.toml", files),
        "--agent-pool-config: /pools/bad.toml: "
        + _snip(1, 1, "speed = 1", 5, _unknown("speed", KNOWN_POOL)),
    )
    files.put("/pools/mixed.toml", _with("max_draining = 2"))
    assert_equal(
        _read_error("/pools/mixed.toml", files),
        "--agent-pool-config: /pools/mixed.toml: whole-node keys need a whole-node class",
    )


def test_a_refused_read_names_the_flag() raises:
    var files = MemoryFiles()
    var flag = String()
    var placed = True
    var reason = String("accepted")
    try:
        _ = read_pool_file("/pools/none.toml", files)
    except e:
        flag = e.flag.copy()
        placed = Bool(e.place)
        reason = e.reason.copy()
    assert_equal(flag, FLAG)
    assert_false(placed)
    assert_equal(reason, "/pools/none.toml: No such file or directory (os error 2)")


def test_a_file_of_the_host_is_read_from_a_directory_and_a_missing_one_is_refused() raises:
    var dir = mkdtemp()
    var path = dir + "/pool.toml"
    with open(path, "w") as f:
        f.write(_whole('drain_after = "30s"'))
    var files = HostFiles()
    var loaded = read_pool_file(path, files)
    assert_equal(loaded.pool.name.as_str(), "mac")
    assert_equal(len(loaded.deprecated), 1)
    remove(path)
    var said = String()
    try:
        _ = read_pool_file(path, files)
    except e:
        said = String(e)
    rmdir(dir)
    assert_equal(said, "--agent-pool-config: " + path + ": No such file or directory (os error 2)")


def main() raises:
    test_a_whole_node_pool_takes_the_tables_defaults()
    test_a_whole_node_pool_carries_every_key()
    test_drain_after_accepts_zero_in_each_spelling_and_no_other()
    test_whole_node_durations_are_refused_naming_the_field()
    test_a_whole_node_count_of_zero_is_refused_naming_the_key()
    test_a_dedicated_pool_keeps_no_host_for_ordinary_work()
    test_a_dedicated_pool_may_not_allow_more_whole_hosts_than_machines()
    test_the_removed_max_draining_fraction_is_an_unknown_key()
    test_whole_node_keys_need_a_whole_node_class()
    test_a_whole_node_pool_file_without_max_machines_loads()
    test_a_pool_file_without_max_machines_loads_with_no_machine_cap()
    test_a_named_max_machines_is_held_to_its_range()
    test_the_checks_run_in_the_order_of_the_rust_loader()
    test_a_mixed_pool_is_validated_then_refused_as_not_served()
    test_a_mixed_pool_is_refused_after_every_other_check()
    test_a_share_class_is_read_beside_the_pools_class()
    test_a_share_class_that_is_the_pools_class_is_refused()
    test_a_share_class_that_is_not_an_id_is_refused_naming_the_key()
    test_a_share_class_may_not_name_a_shipped_class()
    test_deprecated_whole_node_keys_load_with_one_warning_each()
    test_the_deprecated_warnings_say_what_to_drop()
    test_a_deprecated_max_reserve_attempts_parses_and_zero_is_refused()
    test_a_retired_join_token_file_key_loads_unread_and_is_noted()
    test_a_surplus_is_a_warning_not_an_error()
    test_a_file_is_read_and_parsed_through_its_files()
    test_a_surplus_loads_through_read_with_its_warning()
    test_a_file_that_cannot_be_read_is_refused_with_its_path()
    test_a_file_that_is_not_a_pool_file_is_refused_with_its_path()
    test_a_refused_read_names_the_flag()
    test_a_file_of_the_host_is_read_from_a_directory_and_a_missing_one_is_refused()
    print("test_pool_file_whole: PASS")
