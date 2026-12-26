# =============================================================================
# test_joined_fields.mojo: the refusals of the fields of a joined `[[pool]]`
# (js_config.joined): the shape, the machine count, `exec`, the timing, the
# capabilities, and the order in which the checks run.
#
# The ported cases of `a_bad_field_is_refused_naming_it`
# (crates/js-lease-server/src/file/joined.rs), each asserted by its whole text,
# with the ends of each range and one past them. The other tests of the joined
# pool are in test_joined.mojo.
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


# ---- bad fields -------------------------------------------------------------


def test_an_unknown_key_is_refused_naming_the_known_ones() raises:
    assert_equal(
        _refused(_with("bogus = 1")),
        'pool "nodes": bogus: unknown field; known: ' + String(KNOWN),
    )


def test_the_first_unknown_key_in_sorted_order_is_the_one_named() raises:
    assert_equal(
        _refused(_with("zebra = 1\napple = 2")),
        'pool "nodes": apple: unknown field; known: ' + String(KNOWN),
    )


def test_an_unknown_key_of_a_pool_without_a_valid_name_has_the_bare_head() raises:
    assert_equal(
        _refused('name = "Nodes"\nbogus = 1\n'),
        "pool: bogus: unknown field; known: " + String(KNOWN),
    )
    assert_equal(
        _refused("name = 3\nbogus = 1\n"),
        "pool: bogus: unknown field; known: " + String(KNOWN),
    )
    assert_equal(
        _refused("bogus = 1\n"),
        "pool: bogus: unknown field; known: " + String(KNOWN),
    )


def test_a_missing_or_mistyped_name_or_class_is_refused() raises:
    assert_equal(
        _refused('class = "c"\n' + SMALL + "max_machines = 3\n"),
        "pool: name: required",
    )
    assert_equal(
        _refused("name = 3\nclass = \"c\"\n" + SMALL),
        "pool: name: must be a string",
    )
    assert_equal(
        _refused('name = "nodes"\n' + SMALL + "max_machines = 3\n"),
        'pool "nodes": class: required',
    )
    assert_equal(
        _refused('name = "nodes"\nclass = 3\n' + SMALL),
        'pool "nodes": class: must be a string',
    )


def test_a_name_or_class_that_is_no_id_is_refused() raises:
    assert_equal(
        _refused(
            'name = "Nodes"\nclass = "c"\nmax_machines = 3\n' + SMALL
        ),
        'pool "Nodes": name: must be 1 to 63 characters of [a-z0-9._-]',
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "X"\nmax_machines = 3\n' + SMALL
        ),
        'pool "nodes": class: must be 1 to 63 characters of [a-z0-9._-]',
    )


def test_an_id_of_63_bytes_is_taken_and_one_of_64_is_refused() raises:
    var long = String("")
    for _ in range(63):
        long += "a"
    var text = 'class = "c"\nmax_machines = 3\n' + SMALL
    var built = _pool('name = "' + long + '"\n' + text)
    assert_equal(String(built.name), long)
    var one_past = long + "a"
    assert_equal(
        _refused('name = "' + one_past + '"\n' + text),
        'pool "'
        + one_past
        + '": name: must be 1 to 63 characters of [a-z0-9._-]',
    )
    assert_equal(
        _refused('name = "nodes"\nclass = "' + one_past + '"\n' + SMALL + "max_machines = 3\n"),
        'pool "nodes": class: must be 1 to 63 characters of [a-z0-9._-]',
    )


def test_a_name_the_wire_does_not_take_is_refused_at_the_timing() raises:
    for name in ["-x", ".x", "_x"]:
        assert_equal(
            _refused('name = "' + String(name) + '"\n' + 'class = "c"\nmax_machines = 3\n' + SMALL),
            'pool "'
            + String(name)
            + '": grace: with heartbeat_interval: pool holds a character that'
            " is not allowed",
        )


def test_a_name_with_dots_dashes_and_digits_is_taken() raises:
    var built = _pool(
        'name = "a.b-c_9"\nclass = "c"\nmax_machines = 3\n' + SMALL
    )
    assert_equal(String(built.name), "a.b-c_9")


def test_a_missing_shape_is_refused() raises:
    assert_equal(
        _refused(String(BASE)), 'pool "nodes": shape: required'
    )
    assert_equal(
        _refused(String(BASE) + "shape = 3\n"),
        'pool "nodes": shape: must be a table',
    )


def test_a_shape_without_a_size_is_refused() raises:
    assert_equal(
        _refused(String(BASE) + "shape = { memory_bytes = 1 }\n"),
        'pool "nodes": shape.cpu_millis: required',
    )
    assert_equal(
        _refused(String(BASE) + "shape = { cpu_millis = 1 }\n"),
        'pool "nodes": shape.memory_bytes: required',
    )
    assert_equal(
        _refused(String(BASE) + "shape = { }\n"),
        'pool "nodes": shape.cpu_millis: required',
    )


def test_a_shape_value_of_the_wrong_type_is_refused() raises:
    assert_equal(
        _refused(String(BASE) + 'shape = { cpu_millis = "1", memory_bytes = 1 }\n'),
        'pool "nodes": shape.cpu_millis: must be an integer',
    )
    assert_equal(
        _refused(String(BASE) + "shape = { cpu_millis = -1, memory_bytes = 1 }\n"),
        'pool "nodes": shape.cpu_millis: must not be negative',
    )
    assert_equal(
        _refused(String(BASE) + "shape = { cpu_millis = 1, memory_bytes = -1 }\n"),
        'pool "nodes": shape.memory_bytes: must not be negative',
    )
    assert_equal(
        _refused(String(BASE) + "shape = { cpu_millis = 1, memory_bytes = 1, gpus = true }\n"),
        'pool "nodes": shape.gpus: must be an integer',
    )
    assert_equal(
        _refused(String(BASE) + "shape = { cpu_millis = 1, memory_bytes = 1, gpu_class = 3 }\n"),
        'pool "nodes": shape.gpu_class: must be a string',
    )


def test_an_unknown_key_of_the_shape_is_refused() raises:
    assert_equal(
        _refused(
            String(BASE) + "shape = { cpu_millis = 1, memory_bytes = 1, cores = 1 }\n"
        ),
        'pool "nodes": shape.cores: unknown field; known: cpu_millis,'
        " memory_bytes, gpus, gpu_class",
    )


def test_the_shape_is_checked_before_the_count_of_machines() raises:
    assert_equal(
        _refused('name = "nodes"\nclass = "c"\n'),
        'pool "nodes": shape: required',
    )
    assert_equal(
        _refused('name = "nodes"\nclass = "c"\n' + SMALL),
        'pool "nodes": max_machines: required',
    )


def test_the_shape_caps_are_taken_at_the_cap_and_refused_one_past() raises:
    var cpu = "4294967296"
    var memory = "35184372088832"
    var built = _pool(
        String(BASE)
        + "shape = { cpu_millis = "
        + cpu
        + ", memory_bytes = "
        + memory
        + ", gpus = 256, gpu_class = \"g\" }\n"
    )
    var booked = built.shape.resources()
    assert_equal(booked.cpu_millis(), UInt64(4294967296))
    assert_equal(booked.memory_bytes(), UInt64(35184372088832))
    assert_equal(booked.gpus(), UInt64(256))
    assert_equal(
        _refused(
            String(BASE) + "shape = { cpu_millis = 4294967297, memory_bytes = 1 }\n"
        ),
        'pool "nodes": shape.cpu_millis: is above the wire\'s cap of 4294967296',
    )
    assert_equal(
        _refused(
            String(BASE) + "shape = { cpu_millis = 1, memory_bytes = 35184372088833 }\n"
        ),
        'pool "nodes": shape.memory_bytes: is above the wire\'s cap of'
        " 35184372088832",
    )
    assert_equal(
        _refused(
            String(BASE)
            + 'shape = { cpu_millis = 1, memory_bytes = 1, gpus = 257, gpu_class = "g" }\n'
        ),
        'pool "nodes": shape.gpus: is above the wire\'s cap of 256',
    )


def test_the_shape_caps_are_checked_in_order() raises:
    assert_equal(
        _refused(
            String(BASE)
            + "shape = { cpu_millis = 4294967297, memory_bytes = 35184372088833 }\n"
        ),
        'pool "nodes": shape.cpu_millis: is above the wire\'s cap of 4294967296',
    )


def test_gpus_and_a_gpu_class_go_together() raises:
    var message = (
        'pool "nodes": shape: a GPU class must be named exactly when gpus is'
        " above zero"
    )
    assert_equal(
        _refused(String(BASE) + "shape = { cpu_millis = 1, memory_bytes = 1, gpus = 1 }\n"),
        message,
    )
    assert_equal(
        _refused(
            String(BASE)
            + 'shape = { cpu_millis = 1, memory_bytes = 1, gpu_class = "g" }\n'
        ),
        message,
    )
    var built = _pool(
        String(BASE)
        + 'shape = { cpu_millis = 1, memory_bytes = 1, gpus = 1, gpu_class = "g" }\n'
    )
    assert_equal(built.shape.resources().gpus(), UInt64(1))


def test_the_machine_count_is_taken_at_its_ends_and_refused_past_them() raises:
    assert_true(_holds(_pool(_with("max_machines = 1")).max_machines, UInt64(1)))
    assert_true(
        _holds(_pool(_with("max_machines = 262144")).max_machines, UInt64(262144))
    )
    for value in ["0", "262145", "9223372036854775807"]:
        assert_equal(
            _refused(_with("max_machines = " + String(value))),
            'pool "nodes": max_machines: must be from 1 to 262144',
        )
    assert_equal(
        _refused(_with("max_machines = -1")),
        'pool "nodes": max_machines: must not be negative',
    )
    assert_equal(
        _refused(_with('max_machines = "3"')),
        'pool "nodes": max_machines: must be an integer',
    )


def test_a_missing_machine_count_is_refused() raises:
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "c"\nshape = { cpu_millis = 1, memory_bytes = 1 }\n'
        ),
        'pool "nodes": max_machines: required',
    )


def test_an_exec_that_names_no_mode_is_refused() raises:
    for value in ["vm", "Container", "", "sandbox_exec"]:
        assert_equal(
            _refused(_with('exec = "' + String(value) + '"')),
            'pool "nodes": exec: must be container, sandbox-exec or none',
        )
    assert_equal(
        _refused(_with("exec = 3")), 'pool "nodes": exec: must be a string'
    )


def test_a_bad_duration_is_refused_naming_its_key() raises:
    for key in ["heartbeat_interval", "grace", "lost_retention"]:
        for value in ["soon", "0", "10x", "-5s", " 5s", ""]:
            assert_equal(
                _refused(_with(String(key) + ' = "' + String(value) + '"')),
                'pool "nodes": ' + String(key) + ": " + String(DURATION_MUST),
            )
        assert_equal(
            _refused(_with(String(key) + " = 5")),
            'pool "nodes": ' + String(key) + ": must be a string",
        )


def test_durations_are_read_in_every_unit() raises:
    var built = _pool(
        _with('heartbeat_interval = "500ms"\ngrace = "3"\nlost_retention = "1m"')
    )
    assert_equal(built.heartbeat_interval_ms, UInt64(500))
    assert_equal(built.grace_ms, UInt64(3000))
    assert_equal(built.lost_retention_ms, UInt64(60000))


def test_a_grace_that_does_not_exceed_two_heartbeats_is_refused() raises:
    assert_equal(
        _refused(_with('grace = "15s"\nheartbeat_interval = "10s"')),
        GRACE_WITH + "grace_ms contradicts another field",
    )
    assert_equal(
        _refused(_with('grace = "20s"\nheartbeat_interval = "10s"')),
        GRACE_WITH + "grace_ms contradicts another field",
    )
    var built = _pool(_with('grace = "20001ms"\nheartbeat_interval = "10s"'))
    assert_equal(built.grace_ms, UInt64(20001))


def test_the_heartbeat_interval_is_taken_at_its_ends_and_refused_past_them() raises:
    assert_equal(
        _pool(_with('heartbeat_interval = "250ms"')).heartbeat_interval_ms,
        UInt64(250),
    )
    assert_equal(
        _pool(
            _with('heartbeat_interval = "3600s"\ngrace = "7201s"')
        ).heartbeat_interval_ms,
        UInt64(3600000),
    )
    assert_equal(
        _refused(_with('heartbeat_interval = "249ms"')),
        GRACE_WITH + "heartbeat_interval_ms is outside its range",
    )
    assert_equal(
        _refused(_with('heartbeat_interval = "3600001ms"\ngrace = "3h"')),
        GRACE_WITH + "heartbeat_interval_ms is outside its range",
    )


def test_the_grace_is_taken_at_its_ends_and_refused_past_them() raises:
    assert_equal(
        _pool(_with('grace = "86400s"')).grace_ms, UInt64(86400000)
    )
    assert_equal(
        _pool(_with('grace = "10001ms"\nheartbeat_interval = "5s"')).grace_ms,
        UInt64(10001),
    )
    assert_equal(
        _refused(_with('grace = "86400001ms"')),
        GRACE_WITH + "grace_ms is outside its range",
    )


def test_the_lost_retention_is_taken_at_its_ends_and_refused_past_them() raises:
    var message = (
        'pool "nodes": lost_retention: the lost-host retention must be between'
        " one minute and thirty days"
    )
    assert_equal(
        _pool(_with('lost_retention = "60s"')).lost_retention_ms,
        UInt64(60000),
    )
    assert_equal(
        _pool(_with('lost_retention = "2592000s"')).lost_retention_ms,
        UInt64(2592000000),
    )
    assert_equal(_refused(_with('lost_retention = "1s"')), message)
    assert_equal(_refused(_with('lost_retention = "59999ms"')), message)
    assert_equal(_refused(_with('lost_retention = "2592000001ms"')), message)


def test_the_timing_is_checked_before_the_lost_retention() raises:
    assert_equal(
        _refused(_with('grace = "86400001ms"\nlost_retention = "1s"')),
        GRACE_WITH + "grace_ms is outside its range",
    )


def test_capabilities_must_be_a_table_of_text() raises:
    assert_equal(
        _refused(_with("capabilities = { os = 1 }")),
        'pool "nodes": capabilities.os: must be a string',
    )
    assert_equal(
        _refused(_with('capabilities = "linux"')),
        'pool "nodes": capabilities: must be a table',
    )
    assert_equal(
        _refused(_with('capabilities = { os = "linux", arch = true }')),
        'pool "nodes": capabilities.arch: must be a string',
    )
    assert_equal(
        _refused(_with("capabilities = { zz = 1, aa = 2 }")),
        'pool "nodes": capabilities.aa: must be a string',
    )


def test_an_empty_capabilities_table_is_no_capabilities() raises:
    var built = _joined(_with("capabilities = { }"))
    assert_equal(len(built.capabilities), 0)


def test_the_capabilities_are_kept_in_key_order() raises:
    var built = _joined(_with('capabilities = { os = "linux", arch = "x86_64" }'))
    var keys = built.capabilities.keys()
    assert_equal(len(keys), 2)
    assert_equal(keys[0], "arch")
    assert_equal(keys[1], "os")


def test_capabilities_of_the_wire_s_size_are_taken_and_longer_ones_refused() raises:
    var message = (
        'pool "nodes": capabilities: capabilities hold more or longer entries'
        " than the wire allows"
    )
    var key64 = String("")
    for _ in range(64):
        key64 += "k"
    var built = _pool(_with("capabilities = { " + key64 + ' = "v" }'))
    assert_equal(len(built.shape.capabilities()), 1)
    assert_equal(
        _refused(_with("capabilities = { " + key64 + 'k = "v" }')), message
    )
    var value128 = String("")
    for _ in range(128):
        value128 += "v"
    assert_equal(
        _refused(_with('capabilities = { os = "' + value128 + '" }')),
        "accepted",
    )
    assert_equal(
        _refused(_with('capabilities = { os = "' + value128 + 'v" }')),
        message,
    )


def test_sixty_four_capabilities_are_taken_and_sixty_five_refused() raises:
    var message = (
        'pool "nodes": capabilities: capabilities hold more or longer entries'
        " than the wire allows"
    )
    var pool = _joined(_with(""))
    for n in range(64):
        _ = pool.capabilities.insert("k" + String(n), String("v"))
    assert_equal(_refused_by_hand(pool), "accepted")
    _ = pool.capabilities.insert(String("extra"), String("v"))
    assert_equal(_refused_by_hand(pool), message)


# ---- the order of the checks -----------------------------------------------


def test_the_checks_of_the_table_run_in_the_order_of_the_reader() raises:
    # shape before the machine count; the count before the percent, the
    # percent before exec, exec before the timing.
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "c"\nexec = "vm"\nmemory_schedulable_percent = 0\n'
            + SMALL
        ),
        'pool "nodes": max_machines: required',
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "c"\nmax_machines = 3\nexec = "vm"\nmemory_schedulable_percent = 0\n'
            + SMALL
        ),
        'pool "nodes": memory_schedulable_percent: must be from 1 to 100',
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "c"\nmax_machines = 3\nexec = "vm"\ngrace = "soon"\n'
            + SMALL
        ),
        'pool "nodes": exec: must be container, sandbox-exec or none',
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "c"\nmax_machines = 3\ngrace = "soon"\nheartbeat_interval = "soon"\n'
            + SMALL
        ),
        'pool "nodes": heartbeat_interval: ' + String(DURATION_MUST),
    )


def test_the_checks_of_validate_run_in_the_order_of_the_registry() raises:
    # the name before the class; the class before the machine count; the
    # count before the caps; the caps before the shape's GPU class.
    assert_equal(
        _refused(
            'name = "Nodes"\nclass = "X"\nmax_machines = 0\n' + SMALL
        ),
        'pool "Nodes": name: must be 1 to 63 characters of [a-z0-9._-]',
    )
    assert_equal(
        _refused('name = "nodes"\nclass = "X"\nmax_machines = 0\n' + SMALL),
        'pool "nodes": class: must be 1 to 63 characters of [a-z0-9._-]',
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "c"\nmax_machines = 0\nshape = { cpu_millis = 4294967297, memory_bytes = 1 }\n'
        ),
        'pool "nodes": max_machines: must be from 1 to 262144',
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "c"\nmax_machines = 3\nshape = { cpu_millis = 4294967297, memory_bytes = 1, gpus = 1 }\n'
        ),
        'pool "nodes": shape.cpu_millis: is above the wire\'s cap of 4294967296',
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "whole-node"\nmax_machines = 3\nshare_class = "box"\nprepare_timeout = "5m"\ngrace = "1s"\n'
            + SMALL
        ),
        GRACE_WITH + "grace_ms contradicts another field",
    )
    assert_equal(
        _refused(
            'name = "nodes"\nclass = "box"\nmax_machines = 3\nshare_class = "box"\nprepare_timeout = "5m"\n'
            + SMALL
        ),
        'pool "nodes": share_class: must name a class that books part of a'
        " host, other than the pool's class",
    )




def main() raises:
    test_an_unknown_key_is_refused_naming_the_known_ones()
    test_the_first_unknown_key_in_sorted_order_is_the_one_named()
    test_an_unknown_key_of_a_pool_without_a_valid_name_has_the_bare_head()
    test_a_missing_or_mistyped_name_or_class_is_refused()
    test_a_name_or_class_that_is_no_id_is_refused()
    test_an_id_of_63_bytes_is_taken_and_one_of_64_is_refused()
    test_a_name_the_wire_does_not_take_is_refused_at_the_timing()
    test_a_name_with_dots_dashes_and_digits_is_taken()
    test_a_missing_shape_is_refused()
    test_a_shape_without_a_size_is_refused()
    test_a_shape_value_of_the_wrong_type_is_refused()
    test_an_unknown_key_of_the_shape_is_refused()
    test_the_shape_is_checked_before_the_count_of_machines()
    test_the_shape_caps_are_taken_at_the_cap_and_refused_one_past()
    test_the_shape_caps_are_checked_in_order()
    test_gpus_and_a_gpu_class_go_together()
    test_the_machine_count_is_taken_at_its_ends_and_refused_past_them()
    test_a_missing_machine_count_is_refused()
    test_an_exec_that_names_no_mode_is_refused()
    test_a_bad_duration_is_refused_naming_its_key()
    test_durations_are_read_in_every_unit()
    test_a_grace_that_does_not_exceed_two_heartbeats_is_refused()
    test_the_heartbeat_interval_is_taken_at_its_ends_and_refused_past_them()
    test_the_grace_is_taken_at_its_ends_and_refused_past_them()
    test_the_lost_retention_is_taken_at_its_ends_and_refused_past_them()
    test_the_timing_is_checked_before_the_lost_retention()
    test_capabilities_must_be_a_table_of_text()
    test_an_empty_capabilities_table_is_no_capabilities()
    test_the_capabilities_are_kept_in_key_order()
    test_capabilities_of_the_wire_s_size_are_taken_and_longer_ones_refused()
    test_sixty_four_capabilities_are_taken_and_sixty_five_refused()
    test_the_checks_of_the_table_run_in_the_order_of_the_reader()
    test_the_checks_of_validate_run_in_the_order_of_the_registry()
    print("test_joined_fields: PASS")
