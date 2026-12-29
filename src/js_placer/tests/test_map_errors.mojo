# =============================================================================
# test_map_errors.mojo: the texts of every `MapError` and its equality.
#
# Covers write_to and __eq__ of js_placer/map.mojo, and the refusal of a bad
# accelerator capability in `needs_of`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import ReportError
from js_placer.map import MapError, host_id, needs_of
from js_placer.map import host as map_host
from js_types import Resources, Shape, TextMap
from js_types.sched import WorkerId


def _eq(got: String, want: String) raises:
    assert_equal(got, want)


def _refused_needs(var caps: TextMap) raises -> MapError:
    var resources = Resources.new(1000, 1, 0, None)
    try:
        _ = needs_of(caps, resources)
    except e:
        return e.copy()
    raise Error("expected needs_of to refuse the capabilities")


# Asserts that a shape with no `arch` is refused with the text of kind Report: the prefix and the
# node report's own message. Catches a report refusal written without its cause.
def test_a_report_refusal_reads_its_cause() raises:
    var bare = Shape.new(Resources.new(1000, 1 << 30, 0, None), TextMap())
    try:
        _ = map_host(bare)
    except e:
        _eq(String(e), 'shape does not describe a node: the node report has no "arch" entry')
        return
    raise Error("expected host to refuse the shape")


# Asserts that an `accelerator.memory-gib` that is not a number is refused as kind Needs with the
# prefix and the accelerator's own message. Catches an accelerator refusal reported as a bad
# platform key or dropped.
def test_a_bad_accelerator_capability_is_a_needs_refusal() raises:
    var caps = TextMap()
    _ = caps.insert(String("accelerator.memory-gib"), String("lots"))
    var err = _refused_needs(caps^)
    assert_true(err.kind == 1)
    _eq(
        String(err),
        'request capabilities are not platform requirements: accelerator.memory-gib must be a whole number, not "lots"',
    )


# Asserts that a class clashing with the `gpu.kind` capability is written with both values quoted.
# Catches a clash text that names only one of the two or leaves them unquoted.
def test_a_gpu_class_clash_names_both_values() raises:
    var err = MapError.gpu_class(String("a100"), String("h100"))
    _eq(String(err), 'gpu class "a100" conflicts with capability gpu.kind="h100"')


# Asserts that a worker whose name is not a host id is written as the id error. Catches a host
# refusal written with a prefix or without the quoted name.
def test_a_host_refusal_reads_as_the_id_error() raises:
    try:
        _ = host_id(WorkerId.new(String("Upper")))
    except e:
        assert_true(e.kind == 3)
        _eq(String(e), 'host id "Upper" must be 1 to 63 characters of [a-z0-9._-]')
        return
    raise Error("expected host_id to refuse the worker")


# Asserts that two errors of one kind where only one holds its cause are not equal, and that
# errors of different kinds are not equal. Catches an equality that compares a cause with
# nothing as equal.
def test_errors_with_and_without_a_cause_differ() raises:
    var with_cause = MapError(
        UInt8(0), Optional[ReportError](ReportError.NoArch()), None, String(""), String(""), None
    )
    var without = MapError(UInt8(0), None, None, String(""), String(""), None)
    assert_false(with_cause == without)
    assert_false(without == with_cause)
    assert_true(with_cause != without)
    assert_true(with_cause == MapError.from_report(ReportError.NoArch()))
    assert_false(with_cause == MapError.gpu_class(String(""), String("")))


def main() raises:
    test_a_report_refusal_reads_its_cause()
    test_a_bad_accelerator_capability_is_a_needs_refusal()
    test_a_gpu_class_clash_names_both_values()
    test_a_host_refusal_reads_as_the_id_error()
    test_errors_with_and_without_a_cause_differ()
    print("test_map_errors: PASS")
