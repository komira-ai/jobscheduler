# =============================================================================
# test_pool_file.mojo: the pool file of `--agent-pool-config`
# (`js_config/pool_file.mojo`): the defaults, the file as TOML, the shape, the
# capabilities, the memory percent and the durations.
#
# The ported cases of crates/js-lease-server/src/agent_pool_tests.rs:
# `a_pool_file_parses_with_defaults_and_with_every_setting`,
# `exec_sets_the_host_contract_and_its_absence_leaves_none`,
# `quota_pool_zero_disk_refused_at_load`,
# `disk_bytes_is_optional_carried_and_bounded`,
# `the_memory_percent_cuts_what_is_booked_and_not_the_shape`,
# `class_names_load_the_shipped_classes`, `mistakes_are_refused_by_name`,
# `the_bundle_capability_has_its_own_value_cap`,
# `a_duration_that_overflows_milliseconds_is_refused` and
# `heartbeat_interval_takes_milliseconds_down_to_the_wire_minimum`.
# Each message is asserted whole, with the toml crate's line, column and mark
# where the text of the file fixes them. The whole-node keys, the mixed pool,
# the share class, the warnings and the reading of a file are in
# test_pool_file_whole.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import ExecMode, Resources, Shape, TextMap

from js_config.pool_file import parse_pool_file
from js_config.pool_settings import PoolSettings, WholeNode

comptime MINIMAL = "name = \"mac\"\nclass = \"mac-host\"\nmax_machines = 4\n[shape]\ncpu_millis = 4000\nmemory_bytes = 8589934592\n"
comptime KNOWN_POOL = "`name`, `class`, `max_machines`, `shape`, `memory_schedulable_percent`, `capabilities`, `heartbeat_interval`, `grace`, `lost_retention`, `exec`, `max_whole_node`, `max_draining`, `max_whole_node_per_consumer`, `keep_for_ordinary`, `allow_last_capable`, `drain_after`, `drain_deadline`, `reserve_backoff`, `max_reserve_attempts`, `prepare_timeout`, `max_replace`, `regain_grace`, `share_class`, `join_token_file`"
comptime KNOWN_SHAPE = "`cpu_millis`, `memory_bytes`, `gpus`, `gpu_class`, `disk_bytes`"
comptime TOO_LONG = "capabilities hold more or longer entries than the wire allows"
comptime BAD_DURATION = " is not a positive duration such as 600, 600s, 250ms, 10m or 1h"
comptime PERCENT_RANGE = "memory_schedulable_percent must be from 1 to 100"


# --- helpers ------------------------------------------------------------------


def _with(extra: String) -> String:
    """Top-level keys go before the first table, so splice them in front."""
    return extra + "\n" + String(MINIMAL)


def _whole(extra: String) -> String:
    return _with(extra).replace("mac-host", "whole-node")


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


def _load(text: String) raises -> PoolSettings:
    var file = parse_pool_file(text)
    return file.pool.copy()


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


def _whole_of(text: String) raises -> WholeNode:
    var pool = _load(text)
    assert_true(Bool(pool.whole_node))
    return pool.whole_node.value().copy()


def _caps(key: String, value_len: Int) -> String:
    return String(MINIMAL) + "[capabilities]\n" + key + " = \"" + _repeat("v", value_len) + "\"\n"


# --- defaults and every setting ---------------------------------------------------


def test_the_smallest_pool_file_loads_with_the_wire_defaults() raises:
    var pool = _load(MINIMAL)
    assert_equal(pool.name.as_str(), "mac")
    assert_equal(pool.class_.id().as_str(), "mac-host")
    assert_true(pool.class_.admission().is_book_all())
    assert_equal(pool.class_.min_gpus(), UInt64(0))
    assert_equal(pool.max_machines.value(), UInt64(4))
    assert_equal(pool.shape.resources().cpu_millis(), UInt64(4000))
    assert_equal(pool.shape.resources().memory_bytes(), UInt64(8589934592))
    assert_equal(pool.shape.resources().gpus(), UInt64(0))
    assert_equal(pool.shape.resources().disk_bytes(), UInt64(0))
    assert_equal(len(pool.shape.capabilities()), 0)
    assert_equal(pool.heartbeat_interval_ms, UInt64(5000))
    assert_equal(pool.grace_ms, UInt64(15000))
    assert_equal(pool.lost_retention_ms, UInt64(86400000))
    assert_equal(pool.memory_percent.get(), UInt8(100))
    assert_false(Bool(pool.whole_node))
    assert_false(Bool(pool.exec))
    assert_false(Bool(pool.share_class))


def test_a_full_pool_file_carries_each_setting() raises:
    var pool = _load(
        "name = \"gpus\"\nclass = \"gpu-host\"\nmax_machines = 8\n"
        'heartbeat_interval = "10s"\ngrace = "1m"\nlost_retention = "2h"\n'
        "[shape]\ncpu_millis = 8000\nmemory_bytes = 1024\ngpus = 2\n"
        'gpu_class = "nvidia-a100"\n[capabilities]\nisa = "x86-64-v3"\n'
    )
    assert_equal(pool.name.as_str(), "gpus")
    assert_equal(pool.class_.id().as_str(), "gpu-host")
    assert_equal(pool.class_.min_gpus(), UInt64(1))
    assert_equal(pool.max_machines.value(), UInt64(8))
    assert_equal(pool.heartbeat_interval_ms, UInt64(10000))
    assert_equal(pool.grace_ms, UInt64(60000))
    assert_equal(pool.lost_retention_ms, UInt64(7200000))
    assert_equal(pool.shape.resources().gpus(), UInt64(2))
    assert_equal(pool.shape.resources().gpu_class().value(), "nvidia-a100")
    assert_equal(pool.shape.capabilities().get("isa").value(), "x86-64-v3")
    assert_false(_same(pool, _load(MINIMAL)))


def test_exec_sets_the_host_contract_and_its_absence_leaves_none() raises:
    assert_false(Bool(_load(MINIMAL).exec))
    var container = _load(_with('exec = "container"'))
    assert_true(container.exec.value() == ExecMode.Container)
    var mac = _load(_with('exec = "sandbox-exec"'))
    assert_true(mac.exec.value() == ExecMode.SandboxExec)


def test_an_unknown_exec_mode_is_refused_with_the_known_ones() raises:
    var known = "; known: container, sandbox-exec"
    assert_equal(
        _refusal(_with('exec = "vm"')),
        'exec: unknown execution mode "vm"' + known,
    )
    assert_equal(
        _refusal(_with('exec = ""')), 'exec: unknown execution mode ""' + known
    )
    assert_equal(
        _refusal(_with('exec = "Container"')),
        'exec: unknown execution mode "Container"' + known,
    )


def test_class_names_load_the_shipped_classes() raises:
    var whole = _load(String(MINIMAL).replace("mac-host", "whole-node"))
    assert_true(whole.class_.admission().is_whole())
    assert_equal(whole.class_.min_gpus(), UInt64(0))
    assert_true(whole.whole_node.value() == WholeNode.dedicated(Optional[UInt64](UInt64(4))))
    var gpu = _load(String(MINIMAL).replace("mac-host", "gpu-host"))
    assert_true(gpu.class_.admission().is_book_all())
    assert_equal(gpu.class_.min_gpus(), UInt64(1))
    assert_false(Bool(gpu.whole_node))
    var other = _load(MINIMAL)
    assert_true(other.class_.admission().is_book_all())
    assert_equal(other.class_.min_gpus(), UInt64(0))
    assert_false(Bool(other.whole_node))


# --- name and class ---------------------------------------------------------------


def test_a_name_that_is_not_an_id_is_refused() raises:
    var tail = " must be 1 to 63 characters of [a-z0-9._-]"
    assert_equal(
        _refusal(String(MINIMAL).replace('"mac"', '"Mac Pool"')),
        'name: provider id "Mac Pool"' + tail,
    )
    assert_equal(
        _refusal(String(MINIMAL).replace('"mac"', '""')),
        'name: provider id ""' + tail,
    )
    var long = _repeat("a", 64)
    assert_equal(
        _refusal(String(MINIMAL).replace('"mac"', '"' + long + '"')),
        'name: provider id "' + long + '"' + tail,
    )
    _ = _load(String(MINIMAL).replace('"mac"', '"' + _repeat("a", 63) + '"'))


def test_a_class_that_is_not_an_id_is_refused() raises:
    assert_equal(
        _refusal(String(MINIMAL).replace('"mac-host"', '"No Good"')),
        'class: class id "No Good" must be 1 to 63 characters of [a-z0-9._-]',
    )
    var long = _repeat("c", 64)
    assert_equal(
        _refusal(String(MINIMAL).replace("mac-host", long)),
        'class: class id "' + long + '" must be 1 to 63 characters of [a-z0-9._-]',
    )
    _ = _load(String(MINIMAL).replace("mac-host", _repeat("c", 63)))


# --- the file as TOML ----------------------------------------------------------------


def test_an_unknown_key_is_refused_at_its_line() raises:
    assert_equal(
        _refusal(_with("speed = 1")),
        _snip(1, 1, "speed = 1", 5, _unknown("speed", KNOWN_POOL)),
    )


def test_an_unknown_key_of_the_shape_is_refused_at_its_line() raises:
    var cores = String(MINIMAL) + "cores = 3\n"
    assert_equal(
        _refusal(cores),
        _snip(7, 1, "cores = 3", 5, _unknown("cores", KNOWN_SHAPE)),
    )
    var late = String(MINIMAL) + "memory_schedulable_percent = 90\n"
    assert_equal(
        _refusal(late),
        _snip(
            7,
            1,
            "memory_schedulable_percent = 90",
            26,
            _unknown("memory_schedulable_percent", KNOWN_SHAPE),
        ),
    )


def test_a_refusal_at_line_ten_has_a_gutter_of_two_digits() raises:
    var text = String(MINIMAL) + "gpus = 0\ndisk_bytes = 0\n\nbogus = 1\n"
    var expected = "TOML parse error at line 10, column 1\n   |\n10 | bogus = 1\n   | ^^^^^\n"
    expected += _unknown("bogus", KNOWN_SHAPE) + "\n"
    assert_equal(_refusal(text), expected)


def test_the_first_mistake_in_the_file_wins() raises:
    var rest = 'class = "mac-host"\nmax_machines = 4\n[shape]\ncpu_millis = 4000\nmemory_bytes = 8589934592\n'
    var two = 'speed = 1\nname = 5\n' + rest
    assert_equal(
        _refusal(two),
        _snip(1, 1, "speed = 1", 5, _unknown("speed", KNOWN_POOL)),
    )
    var other = 'name = 5\nspeed = 1\n' + rest
    assert_equal(
        _refusal(other),
        _snip(1, 8, "name = 5", 1, "invalid type: integer `5`, expected a string"),
    )


def test_a_missing_required_key_is_named() raises:
    var shape = "[shape]\ncpu_millis = 1\nmemory_bytes = 1\n"
    assert_equal(
        _refusal('name = "a"\nclass = "b"\n'),
        "missing field `shape`\n",
    )
    assert_equal(
        _refusal('class = "b"\n' + shape), "missing field `name`\n"
    )
    assert_equal(
        _refusal('name = "a"\n' + shape), "missing field `class`\n"
    )
    assert_equal(_refusal(""), "missing field `name`\n")


def test_a_missing_key_of_the_shape_is_shown_at_the_shape_table() raises:
    var head = 'name = "a"\nclass = "b"\n'
    assert_equal(
        _refusal(head + "[shape]\nmemory_bytes = 1\n"),
        _snip(3, 1, "[shape]", 7, "missing field `cpu_millis`"),
    )
    assert_equal(
        _refusal(head + "[shape] # the shape\ncpu_millis = 1\n"),
        _snip(3, 1, "[shape] # the shape", 7, "missing field `memory_bytes`"),
    )
    assert_equal(
        _refusal(head + "[ shape ]\ncpu_millis = 1\n"),
        _snip(3, 1, "[ shape ]", 9, "missing field `memory_bytes`"),
    )
    assert_equal(
        _refusal(head + "shape = { memory_bytes = 1 }\n"),
        _snip(
            3,
            9,
            "shape = { memory_bytes = 1 }",
            20,
            "missing field `cpu_millis`",
        ),
    )
    assert_equal(
        _refusal(head + "shape.cpu_millis = 1\n"),
        _snip(3, 1, "shape.cpu_millis = 1", 5, "missing field `memory_bytes`"),
    )


def test_a_syntax_error_is_shown_at_its_line_and_column() raises:
    assert_equal(
        _refusal("port = 1\nhost = \"a\"\nport = 2\n"),
        _snip(3, 1, "port = 2", 1, '"port" is defined twice'),
    )
    var open = _refusal("name = [")
    assert_true(open.startswith("TOML parse error at line 1, column "))
    assert_true(open.endswith("\n"))


def test_a_value_of_the_wrong_type_is_refused_at_its_value() raises:
    assert_equal(
        _refusal(String(MINIMAL).replace('"mac"', "5")),
        _snip(1, 8, "name = 5", 1, "invalid type: integer `5`, expected a string"),
    )
    assert_equal(
        _refusal(String(MINIMAL).replace("max_machines = 4", 'max_machines = "x"')),
        _snip(3, 16, 'max_machines = "x"', 3, 'invalid type: string "x", expected usize'),
    )
    assert_equal(
        _refusal(String(MINIMAL).replace("max_machines = 4", "max_machines = -1")),
        _snip(3, 16, "max_machines = -1", 2, "invalid value: integer `-1`, expected usize"),
    )
    assert_equal(
        _refusal(_whole('allow_last_capable = "yes"')),
        _snip(
            1,
            22,
            'allow_last_capable = "yes"',
            5,
            'invalid type: string "yes", expected a boolean',
        ),
    )
    assert_equal(
        _refusal(_with("join_token_file = 1")),
        _snip(1, 19, "join_token_file = 1", 1, "invalid type: integer `1`, expected path string"),
    )
    assert_equal(
        _refusal(String(MINIMAL) + "gpus = true\n"),
        _snip(7, 8, "gpus = true", 4, "invalid type: boolean `true`, expected u64"),
    )


def test_a_table_where_a_value_belongs_and_a_value_where_a_table_belongs() raises:
    var no_shape = 'name = "mac"\nclass = "mac-host"\nmax_machines = 4\nshape = 1\n'
    assert_equal(
        _refusal(no_shape),
        _snip(4, 9, "shape = 1", 1, "invalid type: integer `1`, expected struct RawShape"),
    )
    assert_equal(
        _refusal(_with("capabilities = 1")),
        _snip(1, 16, "capabilities = 1", 1, "invalid type: integer `1`, expected a map"),
    )
    assert_equal(
        _refusal(String(MINIMAL) + "[capabilities]\nk = 1\n"),
        _snip(8, 5, "k = 1", 1, "invalid type: integer `1`, expected a string"),
    )


def test_a_whole_number_key_takes_no_sign_no_fraction_and_no_word() raises:
    var key = "memory_schedulable_percent = "
    assert_equal(
        _refusal(_with(key + "-1")),
        _snip(1, 30, key + "-1", 2, "invalid value: integer `-1`, expected u64"),
    )
    assert_equal(
        _refusal(_with(key + '"ninety"')),
        _snip(1, 30, key + '"ninety"', 8, 'invalid type: string "ninety", expected u64'),
    )
    assert_equal(
        _refusal(_with(key + "90.5")),
        _snip(1, 30, key + "90.5", 4, "invalid type: floating point `90.5`, expected u64"),
    )
    assert_equal(
        _refusal(_with(key + "90.0")),
        _snip(1, 30, key + "90.0", 4, "invalid type: floating point `90`, expected u64"),
    )


def test_a_count_of_the_u32_keys_is_held_to_32_bits() raises:
    var key = "max_reserve_attempts = "
    assert_equal(
        _refusal(_whole(key + "4294967296")),
        _snip(1, 24, key + "4294967296", 10, "invalid value: integer `4294967296`, expected u32"),
    )
    var top = _whole_of(_whole(key + "4294967295"))
    assert_equal(top.max_reserve_attempts, UInt32(4294967295))
    assert_equal(
        _refusal(_whole("max_replace = 4294967296")),
        _snip(1, 15, "max_replace = 4294967296", 10, "invalid value: integer `4294967296`, expected u32"),
    )


# --- memory percent -------------------------------------------------------------------


def test_the_memory_percent_cuts_what_is_booked_and_not_the_shape() raises:
    var whole = _load(MINIMAL)
    assert_equal(whole.memory_percent.get(), UInt8(100))
    assert_equal(whole.memory_percent.of(whole.shape.resources().memory_bytes()), UInt64(8589934592))
    var cut = _load(_with("memory_schedulable_percent = 80"))
    assert_equal(cut.shape.resources().memory_bytes(), UInt64(8589934592))
    assert_equal(cut.memory_percent.get(), UInt8(80))
    assert_equal(cut.memory_percent.of(cut.shape.resources().memory_bytes()), UInt64(6871947673))


def test_a_memory_percent_outside_one_to_a_hundred_is_refused() raises:
    for bad in ["0", "101", "1000"]:
        assert_equal(_refusal(_with("memory_schedulable_percent = " + String(bad))), PERCENT_RANGE)
    for good in [1, 99, 100]:
        var pool = _load(_with("memory_schedulable_percent = " + String(good)))
        assert_equal(pool.memory_percent.get(), UInt8(good))


# --- shape ----------------------------------------------------------------------------


def test_a_shape_above_the_wires_caps_is_refused_and_one_at_them_loads() raises:
    assert_equal(
        _refusal(String(MINIMAL).replace("4000", "99999999999")),
        "shape.cpu_millis is above the wire's cap of 4294967296",
    )
    assert_equal(
        _refusal(String(MINIMAL).replace("4000", "4294967297")),
        "shape.cpu_millis is above the wire's cap of 4294967296",
    )
    _ = _load(String(MINIMAL).replace("4000", "4294967296"))
    assert_equal(
        _refusal(String(MINIMAL).replace("8589934592", "99999999999999999")),
        "shape.memory_bytes is above the wire's cap of 35184372088832",
    )
    assert_equal(
        _refusal(String(MINIMAL).replace("8589934592", "35184372088833")),
        "shape.memory_bytes is above the wire's cap of 35184372088832",
    )
    _ = _load(String(MINIMAL).replace("8589934592", "35184372088832"))
    assert_equal(
        _refusal(String(MINIMAL) + 'gpus = 999\ngpu_class = "a"\n'),
        "shape.gpus is above the wire's cap of 256",
    )
    assert_equal(
        _refusal(String(MINIMAL) + 'gpus = 257\ngpu_class = "a"\n'),
        "shape.gpus is above the wire's cap of 256",
    )
    _ = _load(String(MINIMAL) + 'gpus = 256\ngpu_class = "a"\n')


def test_disk_bytes_is_optional_carried_and_bounded() raises:
    var none = _load(MINIMAL)
    assert_true(_same(none, _load(String(MINIMAL) + "disk_bytes = 0\n")))
    var sized = _load(String(MINIMAL) + "disk_bytes = 4096\n")
    assert_equal(sized.shape.resources().disk_bytes(), UInt64(4096))
    assert_false(_same(sized, none))
    var top = _load(String(MINIMAL) + "disk_bytes = 70368744177663\n")
    assert_equal(top.shape.resources().disk_bytes(), UInt64(70368744177663))
    assert_equal(
        _refusal(String(MINIMAL) + "disk_bytes = 70368744177664\n"),
        "shape.disk_bytes is above the wire's cap of 70368744177663",
    )


def test_a_gpu_class_is_named_exactly_when_there_are_gpus() raises:
    var reason = "shape: a GPU class must be named exactly when gpus is above zero"
    assert_equal(_refusal(String(MINIMAL) + "gpus = 1\n"), reason)
    assert_equal(_refusal(String(MINIMAL) + 'gpu_class = "a"\n'), reason)
    _ = _load(String(MINIMAL) + 'gpus = 1\ngpu_class = "a"\n')


def test_a_quota_pool_with_no_disk_is_refused_at_load() raises:
    var quota = '[capabilities]\nscratch-quota = "project"\n'
    var reason = "shape.disk_bytes: a pool that names scratch-quota must set a disk_bytes above zero"
    assert_equal(_refusal(String(MINIMAL) + quota), reason)
    assert_equal(_refusal(String(MINIMAL) + "disk_bytes = 0\n" + quota), reason)
    var loaded = _load(String(MINIMAL) + "disk_bytes = 1073741824\n" + quota)
    var caps = TextMap()
    _ = caps.insert("scratch-quota", "project")
    var resources = Resources.new(4000, 8589934592, 0, Optional[String]())
    var shape = Shape.new(resources^.with_disk_bytes(1 << 30), caps^)
    assert_true(loaded.shape == shape)
    assert_equal(loaded.memory_percent.get(), UInt8(100))


# --- capabilities ---------------------------------------------------------------------


def test_capabilities_the_wire_could_not_carry_are_refused() raises:
    var long = _repeat("x", 65)
    assert_equal(_refusal(String(MINIMAL) + "[capabilities]\n" + long + ' = "v"\n'), TOO_LONG)
    var many = String()
    for n in range(65):
        many += "k" + String(n) + ' = "v"\n'
    assert_equal(_refusal(String(MINIMAL) + "[capabilities]\n" + many), TOO_LONG)
    assert_equal(_refusal(_caps("k", 129)), TOO_LONG)


def test_capabilities_at_the_wires_limits_load() raises:
    var key = _repeat("x", 64)
    var pool = _load(String(MINIMAL) + "[capabilities]\n" + key + ' = "v"\n')
    assert_equal(len(pool.shape.capabilities()), 1)
    var many = String()
    for n in range(64):
        many += "k" + String(n) + ' = "v"\n'
    assert_equal(len(_load(String(MINIMAL) + "[capabilities]\n" + many).shape.capabilities()), 64)
    _ = _load(_caps("k", 128))


def test_the_bundle_and_egress_ports_capabilities_have_their_own_value_caps() raises:
    _ = _load(_caps("bundle", 1151))
    assert_equal(_refusal(_caps("bundle", 1152)), TOO_LONG)
    _ = _load(_caps("egress-ports", 191))
    assert_equal(_refusal(_caps("egress-ports", 192)), TOO_LONG)
    assert_equal(_refusal(_caps("other", 129)), TOO_LONG)


# --- durations ---------------------------------------------------------------------------


def test_a_duration_that_is_not_one_is_refused_naming_the_field() raises:
    assert_equal(_refusal(_with('grace = "soon"')), 'grace: "soon"' + BAD_DURATION)
    assert_equal(
        _refusal(_with('heartbeat_interval = "0s"')),
        'heartbeat_interval: "0s"' + BAD_DURATION,
    )
    assert_equal(
        _refusal(_with('lost_retention = "later"')),
        'lost_retention: "later"' + BAD_DURATION,
    )
    var overflow = "18446744073709551615s"
    assert_equal(_refusal(_with('grace = "' + overflow + '"')), 'grace: "' + overflow + '"' + BAD_DURATION)


def test_the_heartbeat_interval_comes_before_the_grace() raises:
    assert_equal(
        _refusal(_with('heartbeat_interval = "x"\ngrace = "y"')),
        'heartbeat_interval: "x"' + BAD_DURATION,
    )


def test_the_heartbeat_interval_takes_milliseconds_down_to_the_wire_minimum() raises:
    var cases = [("250ms", 250), ("1500ms", 1500), ("10s", 10000), ("10", 10000)]
    for entry in cases:
        var pool = _load(
            _with('heartbeat_interval = "' + entry[0] + '"\ngrace = "1m"')
        )
        assert_equal(pool.heartbeat_interval_ms, UInt64(entry[1]))
        assert_equal(pool.grace_ms, UInt64(60000))
    assert_equal(
        _refusal(_with('heartbeat_interval = "249ms"\ngrace = "1m"')),
        "heartbeat_interval and grace: heartbeat_interval_ms is outside its range",
    )


def test_the_heartbeat_interval_has_a_top_of_an_hour() raises:
    var top = _load(_with('heartbeat_interval = "3600s"\ngrace = "7200001ms"'))
    assert_equal(top.heartbeat_interval_ms, UInt64(3600000))
    assert_equal(
        _refusal(_with('heartbeat_interval = "3600001ms"\ngrace = "86400s"')),
        "heartbeat_interval and grace: heartbeat_interval_ms is outside its range",
    )


def test_the_grace_must_be_more_than_two_intervals_and_at_most_a_day() raises:
    assert_equal(
        _refusal(_with('grace = "5s"')),
        "heartbeat_interval and grace: grace_ms contradicts another field",
    )
    assert_equal(
        _refusal(_with('heartbeat_interval = "10s"\ngrace = "20s"')),
        "heartbeat_interval and grace: grace_ms contradicts another field",
    )
    assert_equal(
        _load(_with('heartbeat_interval = "10s"\ngrace = "20001ms"')).grace_ms,
        UInt64(20001),
    )
    assert_equal(_load(_with('grace = "86400s"')).grace_ms, UInt64(86400000))
    assert_equal(
        _refusal(_with('grace = "86400001ms"')),
        "heartbeat_interval and grace: grace_ms is outside its range",
    )


def test_the_lost_retention_is_held_between_a_minute_and_thirty_days() raises:
    var reason = "lost_retention: the lost-host retention must be between one minute and thirty days"
    assert_equal(_refusal(_with('lost_retention = "1s"')), reason)
    assert_equal(_refusal(_with('lost_retention = "59s"')), reason)
    assert_equal(_load(_with('lost_retention = "60s"')).lost_retention_ms, UInt64(60000))
    assert_equal(
        _load(_with('lost_retention = "720h"')).lost_retention_ms,
        UInt64(2592000000),
    )
    assert_equal(_refusal(_with('lost_retention = "2592001s"')), reason)


def test_a_crlf_file_shows_the_line_without_its_carriage_return() raises:
    var text = String(MINIMAL).replace("\n", "\r\n").replace('"mac"', "5")
    assert_equal(
        _refusal(text),
        _snip(1, 8, "name = 5", 1, "invalid type: integer `5`, expected a string"),
    )


def test_a_string_value_is_marked_whole_with_its_escapes_and_its_quotes() raises:
    var key = "max_machines = "
    var escaped = '"a\\"b"'
    assert_equal(
        _refusal(String(MINIMAL).replace(key + "4", key + escaped)),
        _snip(3, 16, key + escaped, 6, 'invalid type: string "a\\"b", expected usize'),
    )
    var slash = '"a\\\\"'
    assert_equal(
        _refusal(String(MINIMAL).replace(key + "4", key + slash)),
        _snip(3, 16, key + slash, 5, 'invalid type: string "a\\\\", expected usize'),
    )
    var literal = "'x y'"
    assert_equal(
        _refusal(String(MINIMAL).replace(key + "4", key + literal)),
        _snip(3, 16, key + literal, 5, 'invalid type: string "x y", expected usize'),
    )


def test_an_indented_key_and_a_table_header_with_a_blank_are_found() raises:
    var indented = "  max_machines = \"x\""
    assert_equal(
        _refusal(String(MINIMAL).replace("max_machines = 4", indented)),
        _snip(3, 18, indented, 3, 'invalid type: string "x", expected usize'),
    )
    var padded = String(MINIMAL).replace("[shape]", "[shape ]").replace(
        "cpu_millis = 4000", 'cpu_millis = "x"'
    )
    assert_equal(
        _refusal(padded),
        _snip(5, 14, 'cpu_millis = "x"', 3, 'invalid type: string "x", expected u64'),
    )


def test_a_line_of_text_that_only_looks_like_the_key_is_passed_over() raises:
    var text = 'name = """\nmax_machines\n"""\nclass = "mac-host"\nmax_machines = "x"\n[shape]\ncpu_millis = 4000\nmemory_bytes = 8589934592\n'
    assert_equal(
        _refusal(text),
        _snip(5, 16, 'max_machines = "x"', 3, 'invalid type: string "x", expected usize'),
    )


def test_a_dotted_key_and_an_inline_table_are_found_as_text() raises:
    var head = 'name = "mac"\nclass = "mac-host"\nmax_machines = 4\n'
    var dotted = 'shape.cpu_millis = "x"'
    assert_equal(
        _refusal(head + dotted + "\nshape.memory_bytes = 8589934592\n"),
        _snip(4, 7, dotted, 10, 'invalid type: string "x", expected u64'),
    )
    var inline = "shape = { cpu_millis = 1, memory_bytes = 2, bogus = 3 }"
    assert_equal(
        _refusal(head + inline + "\n"),
        _snip(4, 45, inline, 5, _unknown("bogus", KNOWN_SHAPE)),
    )


def test_a_key_the_text_does_not_spell_is_refused_without_a_place() raises:
    var text = String(MINIMAL).replace("name =", '"n\\u0061me" =').replace(
        '"mac"', "5"
    )
    assert_equal(
        _refusal(text),
        "invalid type: integer `5`, expected a string\n",
    )


def test_an_array_a_table_and_a_date_are_named_as_serde_names_them() raises:
    var key = "max_machines = "
    assert_equal(
        _refusal(String(MINIMAL).replace(key + "4", key + "[1]")),
        _snip(3, 16, key + "[1]", 3, "invalid type: sequence, expected usize"),
    )
    assert_equal(
        _refusal(String(MINIMAL).replace(key + "4", key + "{a=1}")),
        _snip(3, 16, key + "{a=1}", 5, "invalid type: map, expected usize"),
    )
    assert_equal(
        _refusal(String(MINIMAL).replace(key + "4", key + "1979-05-27")),
        _snip(3, 16, key + "1979-05-27", 10, "invalid type: datetime, expected usize"),
    )


def main() raises:
    test_the_smallest_pool_file_loads_with_the_wire_defaults()
    test_a_full_pool_file_carries_each_setting()
    test_exec_sets_the_host_contract_and_its_absence_leaves_none()
    test_an_unknown_exec_mode_is_refused_with_the_known_ones()
    test_class_names_load_the_shipped_classes()
    test_a_name_that_is_not_an_id_is_refused()
    test_a_class_that_is_not_an_id_is_refused()
    test_an_unknown_key_is_refused_at_its_line()
    test_an_unknown_key_of_the_shape_is_refused_at_its_line()
    test_a_refusal_at_line_ten_has_a_gutter_of_two_digits()
    test_the_first_mistake_in_the_file_wins()
    test_a_missing_required_key_is_named()
    test_a_missing_key_of_the_shape_is_shown_at_the_shape_table()
    test_a_syntax_error_is_shown_at_its_line_and_column()
    test_a_value_of_the_wrong_type_is_refused_at_its_value()
    test_a_table_where_a_value_belongs_and_a_value_where_a_table_belongs()
    test_a_whole_number_key_takes_no_sign_no_fraction_and_no_word()
    test_a_count_of_the_u32_keys_is_held_to_32_bits()
    test_the_memory_percent_cuts_what_is_booked_and_not_the_shape()
    test_a_memory_percent_outside_one_to_a_hundred_is_refused()
    test_a_shape_above_the_wires_caps_is_refused_and_one_at_them_loads()
    test_disk_bytes_is_optional_carried_and_bounded()
    test_a_gpu_class_is_named_exactly_when_there_are_gpus()
    test_a_quota_pool_with_no_disk_is_refused_at_load()
    test_capabilities_the_wire_could_not_carry_are_refused()
    test_capabilities_at_the_wires_limits_load()
    test_the_bundle_and_egress_ports_capabilities_have_their_own_value_caps()
    test_a_duration_that_is_not_one_is_refused_naming_the_field()
    test_the_heartbeat_interval_comes_before_the_grace()
    test_the_heartbeat_interval_takes_milliseconds_down_to_the_wire_minimum()
    test_the_heartbeat_interval_has_a_top_of_an_hour()
    test_the_grace_must_be_more_than_two_intervals_and_at_most_a_day()
    test_the_lost_retention_is_held_between_a_minute_and_thirty_days()
    print("test_pool_file: PASS")
    test_a_crlf_file_shows_the_line_without_its_carriage_return()
    test_a_string_value_is_marked_whole_with_its_escapes_and_its_quotes()
    test_an_indented_key_and_a_table_header_with_a_blank_are_found()
    test_a_line_of_text_that_only_looks_like_the_key_is_passed_over()
    test_a_dotted_key_and_an_inline_table_are_found_as_text()
    test_a_key_the_text_does_not_spell_is_refused_without_a_place()
    test_an_array_a_table_and_a_date_are_named_as_serde_names_them()
