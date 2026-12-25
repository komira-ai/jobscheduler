# =============================================================================
# test_joined.mojo: the `joined` kind of `[[pool]]` (js_config.joined).
#
# The ported tests of crates/js-lease-server/src/file/joined.rs:
# `a_joined_pool_parses_with_defaults_and_with_every_field`,
# `a_retired_join_token_file_is_noted_and_never_read`,
# `validate_builds_the_whole_registry_pool_of_a_joined_pool`,
# `the_prepare_timeout_reaches_the_whole_node_settings`,
# `a_prepare_timeout_is_refused_off_a_whole_node_class_or_below_a_millisecond`,
# `the_memory_percent_is_read_and_reaches_the_registry_pool`,
# `a_pool_built_by_hand_is_validated`,
# `the_keys_of_a_launching_pool_are_refused_by_name`,
# `a_bad_field_is_refused_naming_it` and
# `a_joined_pools_share_class_reaches_the_registry`, and of
# crates/js-lease-server/tests/server/config_joined.rs (the refusals of a
# pool named `burst`), with each refusal asserted by its whole text, the ends
# of each range and one past them, and the order in which the checks run.
# Where Rust asserts only the start of a message, the whole text is asserted
# here.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from toml import TomlValue, parse_toml

from js_types import ExecMode, MemoryPercent, ResourceClass, TextMap

from js_config.joined import (
    JoinedPool,
    JoinedRead,
    LAUNCHES_NOTHING,
    PREPARES_NOTHING,
    read_joined,
)
from js_config.pool_settings import PoolSettings, WholeNode

comptime MINIMAL = 'name = "nodes"\nclass = "whole-node"\nshape = { cpu_millis = 4000, memory_bytes = 8589934592 }\n'
comptime KNOWN = "kind, name, class, shape, capabilities, exec, max_machines, memory_schedulable_percent, heartbeat_interval, grace, lost_retention, join_token_file, share_class, prepare_timeout"
comptime BASE = 'name = "nodes"\nclass = "c"\nmax_machines = 3\n'
comptime SMALL = "shape = { cpu_millis = 1, memory_bytes = 1 }\n"
comptime DURATION_MUST = "must be a positive duration such as 600s, 10m or 1h"
comptime GRACE_WITH = 'pool "nodes": grace: with heartbeat_interval: '


# ---- helpers ----------------------------------------------------------------


def _with(extra: String) -> String:
    """MINIMAL with `extra` before it, and a machine count unless `extra`
    gives one."""
    var count = String("max_machines = 3\n")
    if "max_machines" in extra:
        count = String("")
    return extra + "\n" + String(MINIMAL) + count


def _table(text: String) raises -> TomlValue:
    return parse_toml(text.as_bytes())


def _joined(text: String) raises -> JoinedPool:
    """The pool `from_table` reads from `text`."""
    var table = _table(text)
    try:
        return JoinedPool.from_table(table^)
    except e:
        raise Error("unexpected refusal: " + String(e))


def _read(text: String) raises -> JoinedRead:
    var table = _table(text)
    try:
        return read_joined(table^)
    except e:
        raise Error("unexpected refusal: " + String(e))


def _pool(text: String) raises -> PoolSettings:
    return _read(text).pool.copy()


def _refused(text: String) raises -> String:
    """The refusal of `read_joined` for `text`; `accepted` when it takes it."""
    var table = _table(text)
    try:
        _ = read_joined(table^)
    except e:
        return String(e)
    return String("accepted")


def _refused_by_hand(pool: JoinedPool) -> String:
    """The refusal of `validate` for a pool built by hand."""
    try:
        _ = pool.validate()
    except e:
        return String(e)
    return String("accepted")


def _holds[T: Copyable & Equatable](opt: Optional[T], want: T) -> Bool:
    if not opt:
        return False
    return opt.value() == want


def _swapped_class(text: String, class_: String) -> String:
    """`text` with its class `whole-node` replaced by `class_`."""
    return text.replace("whole-node", class_)


def _plain(class_: String, shape: String) -> String:
    """A pool named `nodes` of class `class_`, three machines, with `shape`
    as its shape line."""
    return 'name = "nodes"\nclass = "' + class_ + '"\nmax_machines = 3\n' + shape


# ---- parsing ----------------------------------------------------------------


def test_a_joined_pool_parses_with_defaults() raises:
    var small = _joined(_with('kind = "joined"'))
    assert_equal(small.name, "nodes")
    assert_equal(small.class_, "whole-node")
    assert_equal(small.max_machines, UInt64(3))
    assert_equal(small.cpu_millis, UInt64(4000))
    assert_equal(small.memory_bytes, UInt64(8589934592))
    assert_equal(small.gpus, UInt64(0))
    assert_false(Bool(small.gpu_class))
    assert_false(Bool(small.exec))
    assert_equal(len(small.capabilities), 0)
    assert_true(small.memory_percent == MemoryPercent.POOL_DEFAULT)
    assert_equal(small.heartbeat_interval_ms, UInt64(5000))
    assert_equal(small.grace_ms, UInt64(15000))
    assert_equal(small.lost_retention_ms, UInt64(86400000))
    assert_false(Bool(small.join_token_file))
    assert_false(Bool(small.share_class))
    assert_false(Bool(small.prepare_timeout_ms))


def test_a_joined_pool_parses_with_every_field() raises:
    var text = (
        'name = "gpus"\nclass = "gpu-host"\nexec = "container"\n'
        + "max_machines = 6\n"
        + 'heartbeat_interval = "10s"\ngrace = "1m"\nlost_retention = "2h"\n'
        + 'join_token_file = "/etc/js/token"\n'
        + 'capabilities = { os = "linux", arch = "x86_64" }\n'
        + 'shape = { cpu_millis = 8000, memory_bytes = 1024, gpus = 2, gpu_class = "nvidia-a100" }\n'
    )
    var full = _joined(text)
    assert_equal(full.name, "gpus")
    assert_equal(full.class_, "gpu-host")
    assert_equal(full.max_machines, UInt64(6))
    assert_equal(len(full.capabilities), 2)
    assert_true(_holds(full.capabilities.get("os"), String("linux")))
    assert_true(_holds(full.capabilities.get("arch"), String("x86_64")))
    assert_true(_holds(full.exec, ExecMode.Container))
    assert_equal(full.cpu_millis, UInt64(8000))
    assert_equal(full.memory_bytes, UInt64(1024))
    assert_equal(full.gpus, UInt64(2))
    assert_true(_holds(full.gpu_class, String("nvidia-a100")))
    assert_equal(full.heartbeat_interval_ms, UInt64(10000))
    assert_equal(full.grace_ms, UInt64(60000))
    assert_equal(full.lost_retention_ms, UInt64(7200000))
    assert_true(_holds(full.join_token_file, String("/etc/js/token")))
    assert_false(Bool(full.share_class))
    assert_false(Bool(full.prepare_timeout_ms))


def test_the_capabilities_change_the_registry_pool() raises:
    var full = _joined(
        _plain(
            "gpu-host",
            'capabilities = { os = "linux", arch = "x86_64" }\n'
            + 'shape = { cpu_millis = 8000, memory_bytes = 1024, gpus = 2, gpu_class = "nvidia-a100" }\n',
        )
    )
    var bare = full.copy()
    bare.capabilities = TextMap()
    var with_caps = full.validate()
    var without = bare.validate()
    assert_equal(len(with_caps.shape.capabilities()), 2)
    assert_equal(len(without.shape.capabilities()), 0)
    assert_false(with_caps.shape == without.shape)
    var booked = with_caps.shape.resources()
    assert_equal(booked.gpus(), UInt64(2))
    assert_true(_holds(booked.gpu_class(), String("nvidia-a100")))


def test_exec_none_is_no_host_contract_and_each_mode_is_read() raises:
    assert_false(Bool(_joined(_with('exec = "none"')).exec))
    assert_true(
        _holds(_joined(_with('exec = "container"')).exec, ExecMode.Container)
    )
    assert_true(
        _holds(
            _joined(_with('exec = "sandbox-exec"')).exec, ExecMode.SandboxExec
        )
    )
    assert_true(
        _holds(_pool(_with('exec = "container"')).exec, ExecMode.Container)
    )
    assert_false(Bool(_pool(_with("")).exec))


def test_a_retired_join_token_file_is_noted_and_never_read() raises:
    var named = _read(
        _with('kind = "joined"\njoin_token_file = "/nowhere/at/all"')
    )
    assert_equal(named.name, "nodes")
    assert_equal(len(named.ignored), 1)
    assert_equal(
        named.ignored[0],
        'pool "nodes": join_token_file is ignored: agents are admitted by host'
        " certificate only (drop it)",
    )
    var plain = _read(_with('kind = "joined"'))
    assert_equal(len(plain.ignored), 0)
    assert_equal(len(_read(_with("")).ignored), 0)


def test_a_join_token_file_that_is_not_text_is_refused() raises:
    assert_equal(
        _refused(_with("join_token_file = 3")),
        'pool "nodes": join_token_file: must be a string',
    )


# ---- the registry's pool ----------------------------------------------------


def test_validate_builds_the_whole_registry_pool_of_a_joined_pool() raises:
    var built = _pool(_with(""))
    assert_equal(String(built.name), "nodes")
    assert_true(built.class_ == ResourceClass.whole_node())
    assert_true(_holds(built.max_machines, UInt64(3)))
    assert_true(built.memory_percent == MemoryPercent.POOL_DEFAULT)
    var booked = built.shape.resources()
    assert_equal(booked.cpu_millis(), UInt64(4000))
    assert_equal(booked.memory_bytes(), UInt64(8589934592))
    assert_equal(booked.gpus(), UInt64(0))
    assert_equal(len(built.shape.capabilities()), 0)
    assert_equal(built.heartbeat_interval_ms, UInt64(5000))
    assert_equal(built.grace_ms, UInt64(15000))
    assert_equal(built.lost_retention_ms, UInt64(86400000))
    assert_false(Bool(built.exec))
    assert_false(Bool(built.share_class))
    var expected = WholeNode.dedicated(Optional[UInt64](UInt64(3)))
    expected.regain_grace_ms = 15000
    assert_true(Bool(built.whole_node))
    assert_true(built.whole_node.value() == expected)
    var whole = built.whole_node.value().copy()
    assert_true(_holds(whole.max_whole_node, UInt64(3)))
    assert_equal(whole.keep_for_ordinary, UInt64(0))
    assert_equal(whole.prepare_timeout_ms, UInt64(600000))
    assert_equal(whole.regain_grace_ms, UInt64(15000))


def test_the_timing_of_the_table_reaches_the_registry_pool() raises:
    var timed = _pool(
        _with(
            'heartbeat_interval = "10s"\ngrace = "1m"\nlost_retention = "2h"'
        )
    )
    assert_equal(timed.heartbeat_interval_ms, UInt64(10000))
    assert_equal(timed.grace_ms, UInt64(60000))
    assert_equal(timed.lost_retention_ms, UInt64(7200000))
    var expected = WholeNode.dedicated(Optional[UInt64](UInt64(3)))
    expected.regain_grace_ms = 15000
    assert_true(timed.whole_node.value() == expected)


def test_the_prepare_timeout_reaches_the_whole_node_settings() raises:
    var table = _joined(_with('prepare_timeout = "20m"'))
    assert_true(_holds(table.prepare_timeout_ms, UInt64(1200000)))
    var built = table.validate()
    var expected = WholeNode.dedicated(Optional[UInt64](UInt64(3)))
    expected.regain_grace_ms = 15000
    expected.prepare_timeout_ms = 1200000
    assert_true(built.whole_node.value() == expected)
    assert_equal(built.heartbeat_interval_ms, UInt64(5000))
    assert_equal(built.grace_ms, UInt64(15000))
    assert_equal(built.lost_retention_ms, UInt64(86400000))
    var least = _pool(_with('prepare_timeout = "1ms"'))
    assert_equal(
        least.whole_node.value().prepare_timeout_ms, UInt64(1)
    )


def test_the_dedicated_settings_follow_the_machine_count() raises:
    var built = _pool(_with("max_machines = 262144"))
    assert_true(_holds(built.whole_node.value().max_whole_node, UInt64(262144)))
    assert_true(_holds(built.max_machines, UInt64(262144)))


def test_a_class_other_than_whole_node_gets_no_whole_node_settings() raises:
    for class_ in ["gpu-host", "box"]:
        var built = _pool(_swapped_class(_with(""), String(class_)))
        assert_false(Bool(built.whole_node))
        assert_true(_holds(built.max_machines, UInt64(3)))


def test_a_prepare_timeout_is_refused_off_a_whole_node_class() raises:
    for class_ in ["gpu-host", "box"]:
        assert_equal(
            _refused(_swapped_class(_with('prepare_timeout = "20m"'), String(class_))),
            'pool "nodes": prepare_timeout: ' + String(PREPARES_NOTHING),
        )


def test_a_zero_or_wordy_prepare_timeout_is_refused() raises:
    for value in ['"0"', '"soon"', "3", '"-5s"']:
        var said = _refused(_with("prepare_timeout = " + String(value)))
        if value == "3":
            assert_equal(
                said, 'pool "nodes": prepare_timeout: must be a string'
            )
        else:
            assert_equal(
                said, 'pool "nodes": prepare_timeout: ' + String(DURATION_MUST)
            )


def test_a_prepare_timeout_under_a_millisecond_is_refused() raises:
    var pool = _joined(_with(""))
    pool.prepare_timeout_ms = Optional[UInt64](0)
    assert_equal(
        _refused_by_hand(pool),
        'pool "nodes": prepare_timeout: prepare_timeout must be at least 1',
    )


# ---- memory percent ---------------------------------------------------------


def test_the_memory_percent_is_read_and_reaches_the_registry_pool() raises:
    var whole = _joined(_with(""))
    assert_true(whole.memory_percent == MemoryPercent.POOL_DEFAULT)
    assert_true(whole.validate().memory_percent == MemoryPercent.POOL_DEFAULT)
    var cut = _joined(_with("memory_schedulable_percent = 80"))
    var eighty = MemoryPercent.new(80)
    assert_true(cut.memory_percent == eighty)
    assert_true(cut.validate().memory_percent == eighty)
    var ends = _joined(_with("memory_schedulable_percent = 1"))
    assert_true(ends.memory_percent == MemoryPercent.new(1))
    var top = _joined(_with("memory_schedulable_percent = 100"))
    assert_true(top.memory_percent == MemoryPercent.FULL)


def test_a_memory_percent_outside_one_to_a_hundred_is_refused() raises:
    for value in ["0", "101", "1000"]:
        assert_equal(
            _refused(_with("memory_schedulable_percent = " + String(value))),
            'pool "nodes": memory_schedulable_percent: must be from 1 to 100',
        )
    assert_equal(
        _refused(_with("memory_schedulable_percent = -1")),
        'pool "nodes": memory_schedulable_percent: must not be negative',
    )
    assert_equal(
        _refused(_with('memory_schedulable_percent = "80"')),
        'pool "nodes": memory_schedulable_percent: must be an integer',
    )


# ---- a pool built by hand ---------------------------------------------------


def test_a_pool_built_by_hand_is_validated() raises:
    var pool = _joined(_with(""))
    assert_equal(_refused_by_hand(pool), "accepted")
    pool.max_machines = 0
    assert_equal(
        _refused_by_hand(pool),
        'pool "nodes": max_machines: must be from 1 to 262144',
    )
    pool.max_machines = 1
    var long = String("")
    for _ in range(65):
        long += "k"
    _ = pool.capabilities.insert(long.copy(), String("v"))
    assert_equal(
        _refused_by_hand(pool),
        'pool "nodes": capabilities: capabilities hold more or longer entries'
        " than the wire allows",
    )


def test_a_hand_built_name_or_class_that_is_no_id_is_refused() raises:
    var pool = _joined(_with(""))
    pool.name = String("Nodes")
    assert_equal(
        _refused_by_hand(pool),
        'pool "Nodes": name: must be 1 to 63 characters of [a-z0-9._-]',
    )
    var other = _joined(_with(""))
    other.class_ = String("")
    assert_equal(
        _refused_by_hand(other),
        'pool "nodes": class: must be 1 to 63 characters of [a-z0-9._-]',
    )


# ---- the keys of a pool that launches --------------------------------------


def test_each_key_of_a_launching_pool_is_refused_by_name() raises:
    var launching = List[String]()
    launching.append('launch = "plan"')
    launching.append('provider = { kind = "static" }')
    launching.append('network = { kind = "default" }')
    launching.append("max_instances = 4")
    launching.append('max_spend_per_hour = "1.00"')
    launching.append('max_spend_per_day = "2.00"')
    launching.append('idle = "10m"')
    launching.append('max_age = "6h"')
    launching.append('min_host_lifetime = "15m"')
    launching.append('boot_timeout = "5m"')
    launching.append('boot_fail_cooldown_max = "1h"')
    launching.append("boot_fail_trip_after = 3")
    launching.append('boot_fail_reset_after = "5m"')
    var keys = List[String]()
    keys.append("launch")
    keys.append("provider")
    keys.append("network")
    keys.append("max_instances")
    keys.append("max_spend_per_hour")
    keys.append("max_spend_per_day")
    keys.append("idle")
    keys.append("max_age")
    keys.append("min_host_lifetime")
    keys.append("boot_timeout")
    keys.append("boot_fail_cooldown_max")
    keys.append("boot_fail_trip_after")
    keys.append("boot_fail_reset_after")
    assert_equal(len(launching), 13)
    var at = 0
    while at < len(launching):
        assert_equal(
            _refused(_with(launching[at])),
            'pool "nodes": ' + keys[at] + ": " + String(LAUNCHES_NOTHING),
        )
        at += 1


def test_the_first_launching_key_in_the_list_is_the_one_named() raises:
    assert_equal(
        _refused(_with('provider = { kind = "static" }\nlaunch = "plan"')),
        'pool "nodes": launch: ' + String(LAUNCHES_NOTHING),
    )
    assert_equal(
        _refused(_with('boot_fail_reset_after = "5m"\nidle = "10m"')),
        'pool "nodes": idle: ' + String(LAUNCHES_NOTHING),
    )


def test_a_launching_key_is_refused_before_an_unknown_key() raises:
    assert_equal(
        _refused(_with("bogus = 1\nmax_instances = 4")),
        'pool "nodes": max_instances: ' + String(LAUNCHES_NOTHING),
    )


def test_a_kind_other_than_joined_is_refused_on_kind() raises:
    assert_equal(
        _refused(_with('kind = "lambdalabs"')),
        'pool "nodes": kind: must be "joined"; a pool that launches names its'
        " kind under provider",
    )
    assert_equal(
        _refused(_with('kind = "Joined"')),
        'pool "nodes": kind: must be "joined"; a pool that launches names its'
        " kind under provider",
    )
    assert_equal(
        _refused(_with("kind = 3")), 'pool "nodes": kind: must be a string'
    )
    assert_equal(_refused(_with('kind = "joined"')), "accepted")


def test_the_kind_is_checked_before_the_launching_keys() raises:
    assert_equal(
        _refused(_with('kind = "static"\nmax_instances = 4')),
        'pool "nodes": kind: must be "joined"; a pool that launches names its'
        " kind under provider",
    )


# ---- share class ------------------------------------------------------------


def test_a_joined_pool_s_share_class_reaches_the_registry() raises:
    var pool = _joined(_with('share_class = "share"'))
    assert_true(_holds(pool.share_class, String("share")))
    var built = pool.validate()
    assert_true(Bool(built.share_class))
    assert_equal(built.share_class.value().id().as_str(), "share")


def test_a_share_class_with_the_pool_s_own_name_is_refused() raises:
    assert_equal(
        _refused(_swapped_class(_with('share_class = "box"'), "box")),
        'pool "nodes": share_class: must name a class that books part of a'
        " host, other than the pool's class",
    )


def test_a_share_class_that_is_no_id_is_refused() raises:
    assert_equal(
        _refused(_with('share_class = "Not An Id"')),
        'pool "nodes": share_class: class id "Not An Id" must be 1 to 63'
        " characters of [a-z0-9._-]",
    )


def test_a_share_class_that_books_a_whole_host_is_refused() raises:
    assert_equal(
        _refused(_with('share_class = "gpu-host"')),
        'pool "nodes": share_class: "gpu-host" is a shipped class that books'
        " a whole host",
    )
    assert_equal(
        _refused(_with('share_class = "whole-node"')),
        'pool "nodes": share_class: "whole-node" is a shipped class that'
        " books a whole host",
    )
    assert_equal(
        _refused(_with("share_class = 3")),
        'pool "nodes": share_class: must be a string',
    )


# ---- the refusals of the pool `burst` (config_joined.rs) -------------------


def test_a_joined_pool_of_a_file_refuses_a_missing_shape_and_count() raises:
    var head = 'kind = "joined"\nname = "burst"\nclass = "whole-node"\n'
    var shape = "shape = { cpu_millis = 8000, memory_bytes = 17179869184 }\n"
    assert_equal(
        _refused(head + shape + "max_machines = 6\n"), "accepted"
    )
    assert_equal(
        _refused(head + "max_machines = 6\n"),
        'pool "burst": shape: required',
    )
    assert_equal(
        _refused(head + shape), 'pool "burst": max_machines: required'
    )


def test_a_joined_pool_of_a_file_refuses_a_capability_that_is_not_text() raises:
    var head = 'kind = "joined"\nname = "burst"\nclass = "whole-node"\nmax_machines = 6\n'
    var shape = "shape = { cpu_millis = 8000, memory_bytes = 17179869184 }\n"
    assert_equal(
        _refused(head + shape + "capabilities = { os = 1 }\n"),
        'pool "burst": capabilities.os: must be a string',
    )
    assert_equal(
        _refused(head + shape + 'capabilities = "linux"\n'),
        'pool "burst": capabilities: must be a table',
    )


def test_a_joined_pool_of_a_file_refuses_each_launching_key_naming_the_pool() raises:
    var head = 'kind = "joined"\nname = "burst"\nclass = "whole-node"\nmax_machines = 6\n'
    var shape = "shape = { cpu_millis = 8000, memory_bytes = 17179869184 }\n"
    assert_equal(
        _refused(head + shape + 'launch = "plan"\n'),
        'pool "burst": launch: ' + String(LAUNCHES_NOTHING),
    )
    assert_equal(
        _refused(head + shape + 'max_spend_per_day = "2.00"\n'),
        'pool "burst": max_spend_per_day: ' + String(LAUNCHES_NOTHING),
    )




def main() raises:
    test_a_joined_pool_parses_with_defaults()
    test_a_joined_pool_parses_with_every_field()
    test_the_capabilities_change_the_registry_pool()
    test_exec_none_is_no_host_contract_and_each_mode_is_read()
    test_a_retired_join_token_file_is_noted_and_never_read()
    test_a_join_token_file_that_is_not_text_is_refused()
    test_validate_builds_the_whole_registry_pool_of_a_joined_pool()
    test_the_timing_of_the_table_reaches_the_registry_pool()
    test_the_prepare_timeout_reaches_the_whole_node_settings()
    test_the_dedicated_settings_follow_the_machine_count()
    test_a_class_other_than_whole_node_gets_no_whole_node_settings()
    test_a_prepare_timeout_is_refused_off_a_whole_node_class()
    test_a_zero_or_wordy_prepare_timeout_is_refused()
    test_a_prepare_timeout_under_a_millisecond_is_refused()
    test_the_memory_percent_is_read_and_reaches_the_registry_pool()
    test_a_memory_percent_outside_one_to_a_hundred_is_refused()
    test_a_pool_built_by_hand_is_validated()
    test_a_hand_built_name_or_class_that_is_no_id_is_refused()
    test_each_key_of_a_launching_pool_is_refused_by_name()
    test_the_first_launching_key_in_the_list_is_the_one_named()
    test_a_launching_key_is_refused_before_an_unknown_key()
    test_a_kind_other_than_joined_is_refused_on_kind()
    test_the_kind_is_checked_before_the_launching_keys()
    test_a_joined_pool_s_share_class_reaches_the_registry()
    test_a_share_class_with_the_pool_s_own_name_is_refused()
    test_a_share_class_that_is_no_id_is_refused()
    test_a_share_class_that_books_a_whole_host_is_refused()
    test_a_joined_pool_of_a_file_refuses_a_missing_shape_and_count()
    test_a_joined_pool_of_a_file_refuses_a_capability_that_is_not_text()
    test_a_joined_pool_of_a_file_refuses_each_launching_key_naming_the_pool()
    print("test_joined: PASS")
