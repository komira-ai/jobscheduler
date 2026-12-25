# =============================================================================
# test_start.mojo: `StartSpec.new` checks a request against the start contract
# and the classes a pool serves, each refusal is its own `RefusalCode`, and the
# codes are distinct constants with the words the wire answers.
#
# The ported tests of crates/js-types/src/start.rs (`valid_request_builds_a_
# spec`, `a_bad_disk_or_exec_names_no_host`, `each_rule_has_its_code`,
# `rules_run_in_the_documented_order`, `codes_are_distinct_constants`, `the_
# request_id_is_optional_and_changes_nothing_else`), then tests of what they
# leave unrun: the start-contract list, the debug name of each code and the
# order of the codes.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types import (
    ClassId,
    HostId,
    LeaseId,
    RefusalCode,
    Request,
    RequestId,
    ResourceClass,
    Resources,
    StartSpec,
    TextMap,
)

comptime MINUTE_NS = UInt64(60_000_000_000)


def _resources(gpus: UInt64) raises -> Resources:
    """Resources of one CPU millicore and one byte, with `gpus` GPUs (of the
    class `a100` when there is one)."""
    if gpus > 0:
        return Resources.new(1, 1, gpus, Optional[String](String("a100")))
    return Resources.new(1, 1, 0, Optional[String]())


def _request_of(
    class_name: String,
    resources: Resources,
    caps: TextMap,
    max_wall_ns: UInt64,
    labels: TextMap,
) raises -> Request:
    """A request of that class, resources, capabilities, wall time and labels,
    carrying the validation run `val-1` and no probe host."""
    return Request(
        ClassId.new(class_name),
        resources.copy(),
        caps.copy(),
        max_wall_ns,
        labels.copy(),
        Optional[String](String("val-1")),
        Optional[HostId](),
    )


def _request() raises -> Request:
    return _request_of(
        "gpu-host", _resources(1), TextMap(), MINUTE_NS, TextMap()
    )


def _make(var request: Request) raises RefusalCode -> StartSpec:
    return StartSpec.new(
        LeaseId.new(1, 1), request^, [ResourceClass.gpu_host()]
    )


def _refusal(var request: Request) -> Optional[RefusalCode]:
    """The code `request` is refused with; none when it builds a spec."""
    try:
        _ = _make(request^)
    except e:
        return Optional[RefusalCode](e.copy())
    return Optional[RefusalCode]()


def _refusal_known(
    var request: Request, known: List[ResourceClass]
) -> Optional[RefusalCode]:
    """The code `request` is refused with by a pool that serves `known`."""
    try:
        _ = StartSpec.new(LeaseId.new(1, 1), request^, known)
    except e:
        return Optional[RefusalCode](e.copy())
    return Optional[RefusalCode]()


def _refused_with(var request: Request, code: RefusalCode) raises:
    var got = _refusal(request^)
    assert_true(Bool(got), "the request is refused")
    assert_true(got.value() == code, "refused with " + String(got.value()))


def _label_key() -> String:
    return "jobscheduler.dev/validation-run"


def test_valid_request_builds_a_spec() raises:
    """A valid request builds a spec carrying the lease, the resolved class and
    the labels with the validation run stamped."""
    var spec = _make(_request())
    assert_true(spec.lease() == LeaseId.new(1, 1))
    assert_equal(String(spec.class_().id().as_str()), "gpu-host")
    assert_equal(spec.request().max_wall_ns, MINUTE_NS)
    var run = spec.labels().get(_label_key())
    assert_true(Bool(run))
    assert_equal(run.value(), "val-1")


def test_a_bad_disk_or_exec_names_no_host() raises:
    """A `disk-gib` or `exec` that is not a requirement is refused as one no
    host could serve, and good values build a spec."""
    var keys: List[String] = [String("disk-gib"), String("exec")]
    var values: List[String] = [String("lots"), String("vm")]
    for i in range(2):
        var caps = TextMap()
        _ = caps.insert(keys[i], values[i])
        _refused_with(
            _request_of("gpu-host", _resources(1), caps, MINUTE_NS, TextMap()),
            RefusalCode.NoFit,
        )
    var good = TextMap()
    _ = good.insert("disk-gib", "10")
    _ = good.insert("exec", "container")
    var spec = _make(
        _request_of("gpu-host", _resources(1), good, MINUTE_NS, TextMap())
    )
    assert_equal(String(spec.class_().id().as_str()), "gpu-host")


def test_each_rule_has_its_code() raises:
    """Each start-contract rule maps to its own code."""
    _refused_with(
        _request_of("gpu-host", _resources(1), TextMap(), 0, TextMap()),
        RefusalCode.WallTimeNotPositive,
    )
    var reserved = TextMap()
    _ = reserved.insert("jobscheduler.dev/run", "x")
    _refused_with(
        _request_of("gpu-host", _resources(1), TextMap(), MINUTE_NS, reserved),
        RefusalCode.ReservedLabel,
    )
    var bad = TextMap()
    _ = bad.insert("k", "BAD")
    _refused_with(
        _request_of("gpu-host", _resources(1), TextMap(), MINUTE_NS, bad),
        RefusalCode.InvalidLabel,
    )
    _refused_with(
        _request_of("other", _resources(1), TextMap(), MINUTE_NS, TextMap()),
        RefusalCode.UnknownClass,
    )
    _refused_with(
        _request_of("gpu-host", _resources(0), TextMap(), MINUTE_NS, TextMap()),
        RefusalCode.BelowClassMinimum,
    )


def test_rules_run_in_the_documented_order() raises:
    """The wall-time rule is checked before the class rule, so a request that
    breaks both reports the wall time."""
    _refused_with(
        _request_of("other", _resources(1), TextMap(), 0, TextMap()),
        RefusalCode.WallTimeNotPositive,
    )


def _all_codes() -> List[RefusalCode]:
    return [
        RefusalCode.WallTimeNotPositive,
        RefusalCode.ReservedLabel,
        RefusalCode.InvalidLabel,
        RefusalCode.UnknownClass,
        RefusalCode.BelowClassMinimum,
        RefusalCode.UnsupportedClass,
        RefusalCode.NoFit,
        RefusalCode.NoCapacity,
        RefusalCode.LeaseEnded,
        RefusalCode.NoCapableHost,
        RefusalCode.ExclusiveNotReady,
        RefusalCode.ProbeUnsupported,
        RefusalCode.ProbeHostUnknown,
        RefusalCode.ProbeHostNotServing,
        RefusalCode.ProbeHostNotCordoned,
        RefusalCode.ProbeHostDraining,
        RefusalCode.ProbeHostMismatch,
        RefusalCode.ProbeHostTooSmall,
    ]


def test_codes_are_distinct_constants() raises:
    """Every code has a distinct constant string, and the probe codes are the
    ones the wire answers."""
    var codes = _all_codes()
    var names = List[String]()
    for i in range(len(codes)):
        names.append(String(codes[i].as_str()))
    for i in range(len(names)):
        for j in range(i + 1, len(names)):
            assert_true(names[i] != names[j], names[i] + " is listed twice")
    assert_equal(len(names), 18)
    assert_equal(String(RefusalCode.NoFit.as_str()), "no-fit")
    assert_equal(String(RefusalCode.LeaseEnded.as_str()), "lease-ended")
    assert_equal(
        String(RefusalCode.NoCapableHost.as_str()), "no-capable-host"
    )
    assert_equal(
        String(RefusalCode.ExclusiveNotReady.as_str()), "exclusive-not-ready"
    )
    var probes: List[String] = [
        "probe-unsupported",
        "probe-host-unknown",
        "probe-host-not-serving",
        "probe-host-not-cordoned",
        "probe-host-draining",
        "probe-host-mismatch",
        "probe-host-too-small",
    ]
    for i in range(len(probes)):
        assert_equal(names[11 + i], String(probes[i]))
    assert_equal(len(probes), len(names) - 11)


def test_the_request_id_is_optional_and_changes_nothing_else() raises:
    """A spec has no request id until one is given, the id given is read back,
    and giving one changes nothing else of the spec."""
    var plain = _make(_request())
    assert_false(Bool(plain.request_id()))
    var id = RequestId.new("r-1")
    var named = plain.copy().with_request_id(id.copy())
    var read = named.request_id()
    assert_true(Bool(read))
    assert_true(read.value() == id)
    assert_true(named.lease() == plain.lease())
    assert_true(named.request() == plain.request())
    assert_true(named.labels() == plain.labels())


def test_the_start_contract_lists_the_four_rules_in_order() raises:
    """`START_CONTRACT` holds the codes of the four rules `StartSpec.new`
    refuses with a code of its own: wall time, reserved label, malformed
    label and unknown class."""
    var codes = RefusalCode.START_CONTRACT()
    assert_equal(len(codes), 4)
    assert_true(codes[0] == RefusalCode.WallTimeNotPositive)
    assert_true(codes[1] == RefusalCode.ReservedLabel)
    assert_true(codes[2] == RefusalCode.InvalidLabel)
    assert_true(codes[3] == RefusalCode.UnknownClass)


def test_a_code_is_written_as_its_variant_name() raises:
    """A code written as text is its variant's name, each of the 18 its own."""
    var names: List[String] = [
        "WallTimeNotPositive",
        "ReservedLabel",
        "InvalidLabel",
        "UnknownClass",
        "BelowClassMinimum",
        "UnsupportedClass",
        "NoFit",
        "NoCapacity",
        "LeaseEnded",
        "NoCapableHost",
        "ExclusiveNotReady",
        "ProbeUnsupported",
        "ProbeHostUnknown",
        "ProbeHostNotServing",
        "ProbeHostNotCordoned",
        "ProbeHostDraining",
        "ProbeHostMismatch",
        "ProbeHostTooSmall",
    ]
    var codes = _all_codes()
    for i in range(len(codes)):
        assert_equal(String(codes[i]), String(names[i]))


def test_codes_order_and_compare_by_declaration() raises:
    """Codes compare equal only to themselves and order as declared."""
    var codes = _all_codes()
    for i in range(len(codes)):
        for j in range(len(codes)):
            assert_equal(codes[i] == codes[j], i == j)
            assert_equal(codes[i] < codes[j], i < j)
    assert_true(RefusalCode.NoFit <= RefusalCode.NoFit)
    assert_true(RefusalCode.NoCapacity > RefusalCode.NoFit)
    assert_true(RefusalCode.NoFit >= RefusalCode.NoFit)


def test_a_request_below_a_class_minimum_names_the_minimum_not_the_class() raises:
    """A request of a class the pool serves whose resources are under the
    class's minimum is refused as below the minimum, not as an unknown class."""
    var got = _refusal(
        _request_of("gpu-host", _resources(0), TextMap(), MINUTE_NS, TextMap())
    )
    assert_true(got.value() != RefusalCode.UnknownClass)
    assert_true(got.value() == RefusalCode.BelowClassMinimum)


def test_a_pool_that_serves_no_class_refuses_every_request_as_unknown() raises:
    """With no class known, a valid request is refused as of an unknown class."""
    var got = _refusal_known(_request(), List[ResourceClass]())
    assert_true(Bool(got), "a request with no class to meet built a spec")
    assert_true(got.value() == RefusalCode.UnknownClass)


def test_a_spec_equals_its_copy_until_a_part_differs() raises:
    """A spec equals its copy, and differs from one of another lease, another
    request or another request id."""
    var spec = _make(_request())
    assert_true(spec == spec.copy())
    var other_lease = StartSpec.new(
        LeaseId.new(1, 2), _request(), [ResourceClass.gpu_host()]
    )
    assert_false(spec == other_lease)
    var labelled = TextMap()
    _ = labelled.insert("k", "v")
    var other_request = _make(
        _request_of("gpu-host", _resources(1), TextMap(), MINUTE_NS, labelled)
    )
    assert_false(spec == other_request)
    var named = spec.copy().with_request_id(RequestId.new("r-1"))
    assert_false(spec == named)
    assert_true(named == named.copy())


def main() raises:
    test_valid_request_builds_a_spec()
    test_a_bad_disk_or_exec_names_no_host()
    test_each_rule_has_its_code()
    test_rules_run_in_the_documented_order()
    test_codes_are_distinct_constants()
    test_the_request_id_is_optional_and_changes_nothing_else()
    test_the_start_contract_lists_the_four_rules_in_order()
    test_a_code_is_written_as_its_variant_name()
    test_codes_order_and_compare_by_declaration()
    test_a_request_below_a_class_minimum_names_the_minimum_not_the_class()
    test_a_pool_that_serves_no_class_refuses_every_request_as_unknown()
    test_a_spec_equals_its_copy_until_a_part_differs()
    print("test_start: PASS")
