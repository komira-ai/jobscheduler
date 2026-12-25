# =============================================================================
# test_request.mojo: `Request` and `Request.validate`, the rules every request
# meets whatever its class and provider.
#
# The ported cases of the `#[cfg(test)]` module of
# crates/js-types/src/request.rs, with the text of every `RequestError`, the
# order in which the rules are applied, the smallest and the largest wall
# time, and the labels each rule refuses.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    Capabilities,
    ClassId,
    HostId,
    LabelError,
    Request,
    RequestError,
    RequirementsError,
    Resources,
)

comptime VALIDATION_KEY = "jobscheduler.dev/validation-run"
comptime U64_MAX = UInt64(18446744073709551615)


def _request() raises -> Request:
    return Request(
        class_=ClassId.new("gpu-host"),
        resources=Resources.new(1, 1, 1, Optional[String]("a100")),
        capabilities=Capabilities(),
        max_wall_ns=UInt64(60_000_000_000),
        labels=Capabilities(),
        validation_run=Optional[String](),
        probe_host=Optional[HostId](),
    )


def _refusal(r: Request) -> Optional[RequestError]:
    """The refusal `r.validate()` raises; None when it accepts the request."""
    try:
        _ = r.validate()
    except e:
        return Optional[RequestError](e.copy())
    return Optional[RequestError]()


def _expect(r: Request, want: RequestError) raises:
    var got = _refusal(r)
    assert_true(got is not None, "the request was accepted")
    assert_equal(got.value(), want)


def _holds[T: Copyable & Equatable](opt: Optional[T], want: T) -> Bool:
    if not opt:
        return False
    return opt.value() == want


def test_valid_request_keeps_caller_labels() raises:
    var r = _request()
    _ = r.labels.insert("team", "infra")
    var labels = r.validate()
    assert_true(_holds(labels.get("team"), String("infra")))
    assert_equal(len(labels.keys()), 1)


def test_validation_run_becomes_a_label() raises:
    var r = _request()
    r.validation_run = Optional[String]("val-7")
    var labels = r.validate()
    assert_true(_holds(labels.get(VALIDATION_KEY), String("val-7")))


def test_zero_wall_time_is_refused() raises:
    var r = _request()
    r.max_wall_ns = 0
    _expect(r, RequestError.WallTimeNotPositive())


def test_bad_disk_or_mode_is_refused() raises:
    var r = _request()
    _ = r.capabilities.insert("disk-gib", "100")
    _ = r.capabilities.insert("exec", "sandbox-exec")
    _ = r.validate()
    _ = r.capabilities.insert("disk-gib", "lots")
    _expect(
        r,
        RequestError.Requirements(RequirementsError.BadDisk("lots")),
    )
    _ = r.capabilities.insert("disk-gib", "1")
    _ = r.capabilities.insert("exec", "vm")
    _expect(
        r,
        RequestError.Requirements(RequirementsError.BadExec("vm")),
    )


def test_a_bad_isa_level_is_refused() raises:
    var r = _request()
    _ = r.capabilities.insert("isa_level", "armv8.2-a")
    _ = r.validate()
    _ = r.capabilities.insert("isa_level", "x86-64-v9")
    _expect(
        r,
        RequestError.Requirements(RequirementsError.BadIsaLevel("x86-64-v9")),
    )


def test_bad_labels_are_refused() raises:
    var r = _request()
    _ = r.labels.insert("jobscheduler.dev/tenant", "x")
    _expect(r, RequestError.Label(LabelError.Reserved("jobscheduler.dev/tenant")))
    var s = _request()
    s.validation_run = Optional[String]("BAD")
    _expect(s, RequestError.Label(LabelError.BadValue(VALIDATION_KEY)))


def test_every_request_error_says_what_is_wrong() raises:
    assert_equal(
        String(RequestError.WallTimeNotPositive()),
        "the maximum wall time must be positive",
    )
    # The two wrapped errors write the message of the error they hold.
    var label = LabelError.EmptyKey()
    assert_equal(String(RequestError.Label(label.copy())), String(label))
    assert_equal(String(RequestError.Label(label.copy())), "label keys must not be empty")
    var requirements = RequirementsError.BadExec("vm")
    assert_equal(
        String(RequestError.Requirements(requirements.copy())),
        String(requirements),
    )
    assert_equal(
        String(RequestError.Requirements(requirements.copy())),
        'exec must be container or sandbox-exec, not "vm"',
    )


def test_each_request_error_is_its_own_variant() raises:
    var wall = RequestError.WallTimeNotPositive()
    var label = RequestError.Label(LabelError.EmptyKey())
    var requirements = RequestError.Requirements(RequirementsError.BadDisk("x"))
    assert_true(wall.is_wall_time_not_positive())
    assert_false(wall.is_label())
    assert_false(wall.is_requirements())
    assert_true(label.is_label())
    assert_false(label.is_wall_time_not_positive())
    assert_true(requirements.is_requirements())
    assert_false(requirements.is_label())
    assert_true(wall == RequestError.WallTimeNotPositive())
    assert_true(wall != label)
    assert_true(label != requirements)
    assert_true(requirements != wall)
    assert_true(label == RequestError.Label(LabelError.EmptyKey()))
    assert_true(
        requirements
        != RequestError.Requirements(RequirementsError.BadDisk("y"))
    )


def test_one_nanosecond_is_a_positive_wall_time() raises:
    var r = _request()
    r.max_wall_ns = 1
    _ = r.validate()
    r.max_wall_ns = U64_MAX
    _ = r.validate()


def test_the_wall_time_is_checked_before_the_requirements_and_labels() raises:
    var r = _request()
    r.max_wall_ns = 0
    _ = r.capabilities.insert("disk-gib", "lots")
    _ = r.labels.insert("jobscheduler.dev/tenant", "x")
    _expect(r, RequestError.WallTimeNotPositive())


def test_the_requirements_are_checked_before_the_labels() raises:
    var r = _request()
    _ = r.capabilities.insert("os_version", "new")
    _ = r.labels.insert("jobscheduler.dev/tenant", "x")
    _expect(
        r, RequestError.Requirements(RequirementsError.BadOsVersion("new"))
    )


def test_the_accelerator_keys_are_part_of_the_requirements() raises:
    var r = _request()
    _ = r.capabilities.insert("accelerator.count", "4")
    _expect(
        r,
        RequestError.Requirements(RequirementsError.CountNotBooked(UInt32(4), UInt64(1))),
    )


def test_a_label_is_refused_for_its_key_or_its_value() raises:
    var empty = _request()
    _ = empty.labels.insert("", "x")
    _expect(empty, RequestError.Label(LabelError.EmptyKey()))
    var bad_value = _request()
    _ = bad_value.labels.insert("team", "Infra")
    _expect(bad_value, RequestError.Label(LabelError.BadValue("team")))
    var no_value = _request()
    _ = no_value.labels.insert("team", "")
    _expect(no_value, RequestError.Label(LabelError.BadValue("team")))
    var long = _request()
    _ = long.labels.insert("team", String("a") * 64)
    _expect(long, RequestError.Label(LabelError.BadValue("team")))
    var edge = _request()
    _ = edge.labels.insert("team", String("a") * 63)
    _ = edge.validate()
    var alphabet = _request()
    _ = alphabet.labels.insert("team", "a.b_c-d9")
    _ = alphabet.validate()


def test_a_malformed_validation_run_is_refused_under_its_reserved_key() raises:
    var r = _request()
    r.validation_run = Optional[String]("")
    _expect(r, RequestError.Label(LabelError.BadValue(VALIDATION_KEY)))
    r.validation_run = Optional[String](String("a") * 64)
    _expect(r, RequestError.Label(LabelError.BadValue(VALIDATION_KEY)))
    r.validation_run = Optional[String](String("a") * 63)
    _ = r.validate()


def test_the_validation_run_label_joins_the_callers_labels() raises:
    var r = _request()
    _ = r.labels.insert("team", "infra")
    r.validation_run = Optional[String]("val-7")
    var labels = r.validate()
    assert_equal(len(labels.keys()), 2)
    assert_true(_holds(labels.get("team"), String("infra")))
    assert_true(_holds(labels.get(VALIDATION_KEY), String("val-7")))
    assert_true(labels.get("other") is None)


def test_a_probe_host_does_not_change_the_rules() raises:
    var r = _request()
    r.probe_host = Optional[HostId](HostId.new("host-1"))
    var labels = r.validate()
    assert_equal(len(labels.keys()), 0)
    r.max_wall_ns = 0
    _expect(r, RequestError.WallTimeNotPositive())


def test_a_request_is_equal_to_its_copy_until_a_field_changes() raises:
    var r = _request()
    var c = r.copy()
    assert_true(r == c)
    c.max_wall_ns = 61_000_000_000
    assert_true(r != c)
    var d = r.copy()
    d.validation_run = Optional[String]("v")
    assert_true(r != d)
    var e = r.copy()
    _ = e.labels.insert("a", "b")
    assert_true(r != e)


def main() raises:
    test_valid_request_keeps_caller_labels()
    test_validation_run_becomes_a_label()
    test_zero_wall_time_is_refused()
    test_bad_disk_or_mode_is_refused()
    test_a_bad_isa_level_is_refused()
    test_bad_labels_are_refused()
    test_every_request_error_says_what_is_wrong()
    test_each_request_error_is_its_own_variant()
    test_one_nanosecond_is_a_positive_wall_time()
    test_the_wall_time_is_checked_before_the_requirements_and_labels()
    test_the_requirements_are_checked_before_the_labels()
    test_the_accelerator_keys_are_part_of_the_requirements()
    test_a_label_is_refused_for_its_key_or_its_value()
    test_a_malformed_validation_run_is_refused_under_its_reserved_key()
    test_the_validation_run_label_joins_the_callers_labels()
    test_a_probe_host_does_not_change_the_rules()
    test_a_request_is_equal_to_its_copy_until_a_field_changes()
    print("test_request: PASS")
