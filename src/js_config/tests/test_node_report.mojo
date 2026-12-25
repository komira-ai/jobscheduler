# =============================================================================
# test_node_report.mojo: `check_pool`, the refusal of a pool whose shape the
# placement engine cannot take as a node, and the node-report reader it leans
# on.
#
# The ported case of `the_check_takes_or_refuses_the_pools_it_should`
# (crates/js-lease-server/src/config/placement.rs), the `vm.image` inputs of
# `a_vm_image_without_a_digest_is_refused` (crates/js-caps/tests/vm.rs), the
# unknown architectures of `aarch64_is_normalised_in_a_hello`
# (crates/js-caps/tests/arch_spelling.rs), the bad disk of
# `a_report_with_a_bad_disk_is_refused` (crates/js-caps/tests/job_keys.rs), and
# the refusals of `NodeCaps::from_report` (crates/js-caps/src/report.rs) for an
# `ios.device`, a countable entry, a `vm.image` and an `arch`, with their order.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    ClassId,
    ProviderId,
    ResourceClass,
    Resources,
    Shape,
    TextMap,
)

from js_config.node_report import check_pool, node_report_refusal
from js_config.pool_settings import PoolSettings
from js_config.refusal import StartupError
from js_config.text import quoted

comptime DIGEST = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
comptime HEAD = "--agent-pool-config: the pool's shape cannot be taken as a node by the scheduler (shape does not describe a node: "
comptime TAIL = "); give the pool capabilities with an arch"


def _shape(flat: List[String]) raises -> Shape:
    var caps = TextMap()
    var i = 0
    while i + 1 < len(flat):
        _ = caps.insert(flat[i], flat[i + 1])
        i += 2
    return Shape.new(
        Resources.new(4000, UInt64(8) << 30, 0, Optional[String]()), caps^
    )


def _pool(flat: List[String]) raises -> PoolSettings:
    return PoolSettings.new(
        ProviderId.new("burst"),
        ResourceClass.gpu_host(),
        _shape(flat),
        Optional[UInt64](UInt64(2)),
    )


def _refusal(pool: PoolSettings, place: String) -> String:
    """The message `check_pool` refuses with, `accepted` when it takes the
    pool."""
    try:
        check_pool(pool, place)
    except e:
        return String(e)
    return String("accepted")


def _why(flat: List[String]) raises -> String:
    """The reason the node report of these capabilities is refused, `none`
    when it is not."""
    var why = node_report_refusal(_shape(flat))
    if why:
        return why.value()
    return String("none")


def _refused_text(flat: List[String]) raises -> String:
    return _refusal(_pool(flat), "--agent-pool-config")


def _kv(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def _kv3(a: String, b: String, c: String, d: String) -> List[String]:
    var out = _kv(a, b)
    out.append(c.copy())
    out.append(d.copy())
    return out^


def _arch(value: String) -> List[String]:
    return _kv("arch", value)


def _with_arch(key: String, value: String) -> List[String]:
    return _kv3("arch", "x86_64", key, value)


def test_a_shape_that_names_an_arch_is_taken() raises:
    assert_equal(_refused_text(_arch("x86_64")), "accepted")
    assert_equal(_refused_text(_arch("arm64")), "accepted")
    assert_equal(_refused_text(_arch("aarch64")), "accepted")
    assert_true(_why(_arch("x86_64")) == "none")


def test_a_shape_that_names_no_arch_is_refused_naming_arch() raises:
    assert_equal(
        _refused_text(List[String]()),
        String(HEAD) + 'the node report has no "arch" entry' + String(TAIL),
    )
    assert_equal(
        _refused_text(List[String]()),
        "--agent-pool-config: the pool's shape cannot be taken as a node by the scheduler "
        '(shape does not describe a node: the node report has no "arch" entry); '
        "give the pool capabilities with an arch",
    )
    assert_equal(_why(_kv("os", "linux")), 'the node report has no "arch" entry')


def test_a_pool_that_places_by_hello_is_not_refused_for_its_shape() raises:
    assert_equal(_refusal(_pool(List[String]()).placing_by_hello(), "--agent-pool-config"), "accepted")
    var bad = _kv("vm.slots", "lots")
    assert_equal(_refusal(_pool(bad).placing_by_hello(), "--agent-pool-config"), "accepted")


def _raised(pool: PoolSettings, place: String) -> StartupError:
    """The refusal `check_pool` raises; a placeholder when it takes the pool."""
    try:
        check_pool(pool, place)
    except e:
        return e.copy()
    return StartupError.new("x", "y")


def test_the_refusal_names_the_place_it_is_given() raises:
    assert_equal(
        _refusal(_pool(List[String]()), 'pool "burst"'),
        'pool "burst": the pool\'s shape cannot be taken as a node by the scheduler '
        '(shape does not describe a node: the node report has no "arch" entry); '
        "give the pool capabilities with an arch",
    )
    var raised = _raised(_pool(List[String]()), "server.pool")
    assert_equal(raised.flag, "--config")
    assert_equal(raised.where(), "server.pool")
    assert_true(Bool(raised.place))


def test_an_unknown_architecture_is_refused_by_its_text() raises:
    var bad = List[String]()
    bad.append("sparc")
    bad.append("")
    bad.append("ARM64")
    bad.append("amd64")
    bad.append("X86_64")
    for value in bad:
        assert_equal(
            _why(_arch(value)), "unknown architecture " + quoted(value)
        )
    assert_equal(
        _refused_text(_arch("sparc")),
        String(HEAD) + 'unknown architecture "sparc"' + String(TAIL),
    )


def test_capabilities_the_resources_decide_are_not_judged() raises:
    var flat = _kv3("arch", "x86_64", "cpus", "many")
    flat.append("mem_gib")
    flat.append("lots")
    flat.append("gpu")
    flat.append("some")
    flat.append("gpu.kind")
    flat.append("")
    flat.append("accelerator.model")
    flat.append("not-a-model")
    flat.append("accelerator.count")
    flat.append("x")
    assert_equal(_why(flat), "none")


def test_capabilities_nothing_reads_are_not_judged() raises:
    var flat = _kv3("arch", "x86_64", "os", "linux")
    flat.append("os_version")
    flat.append("not a version")
    flat.append("page_size")
    flat.append("huge")
    flat.append("cpu.features")
    flat.append("avx2")
    flat.append("xcode")
    flat.append("16C5032a,,16A1")
    flat.append("drivers")
    flat.append("container")
    flat.append("ios.device.class")
    flat.append("")
    assert_equal(_why(flat), "none")


def test_an_ios_device_entry_that_is_not_a_list_of_fields_with_an_id_is_refused() raises:
    var bad = List[String]()
    bad.append("class=iPhone")
    bad.append("id=")
    bad.append("id=a,id=b")
    bad.append("=x,id=a")
    bad.append("id=a=b")
    bad.append("")
    bad.append(",id=a")
    bad.append("id=a,class=")
    bad.append("class=iPhone,product_type=")
    for value in bad:
        assert_equal(
            _why(_with_arch("ios.device", value)),
            "node report entry ios.device=" + quoted(value)
            + " is not a comma-separated list of k=v fields with an id",
        )
    assert_equal(
        _refused_text(_with_arch("ios.device", "id=")),
        String(HEAD)
        + 'node report entry ios.device="id=" is not a comma-separated list of k=v fields with an id'
        + String(TAIL),
    )


def test_an_ios_device_entry_with_an_id_is_taken_and_a_comma_may_sit_inside_a_value() raises:
    var good = List[String]()
    good.append("id=dev-a")
    good.append("id=dev-a,class=iPhone,product_type=iPhone17,3")
    good.append("product_type=iPhone17,3,id=dev-a")
    good.append("id=a,class")
    good.append("class=iPhone,os_version=26.0,os_build=23A341,id=x")
    for value in good:
        assert_equal(_why(_with_arch("ios.device", value)), "none")


def test_a_vm_image_without_a_digest_is_refused() raises:
    var bad = List[String]()
    bad.append("macos-26")
    bad.append("macos-26:latest")
    bad.append("macos-26@")
    bad.append("macos-26@sha256:" + String("1") * 63)
    bad.append("macos-26@sha256:" + String("1") * 65)
    bad.append("macos-26@sha256:" + String("A") * 64)
    bad.append("macos-26@sha256:" + String("g") * 64)
    bad.append("macos-26@sha512:" + String("1") * 64)
    bad.append("@" + String(DIGEST))
    bad.append("macos 26@" + String(DIGEST))
    bad.append("macos\t26@" + String(DIGEST))
    bad.append("a@b@" + String(DIGEST))
    bad.append("a@b")
    bad.append(String(DIGEST))
    bad.append("")
    for value in bad:
        assert_equal(
            _why(_with_arch("vm.image", value)),
            "node report entry vm.image=" + quoted(value)
            + " names no digest; the form is <name>@sha256:<64 lowercase hex digits>",
        )
    assert_equal(
        _why(_with_arch("vm.image", "macos-26:latest")),
        'node report entry vm.image="macos-26:latest" names no digest; the form is '
        "<name>@sha256:<64 lowercase hex digits>",
    )


def test_a_vm_image_of_a_name_and_a_digest_is_taken() raises:
    assert_equal(_why(_with_arch("vm.image", "macos-26@" + String(DIGEST))), "none")
    assert_equal(_why(_with_arch("vm.image", "xcode-26.1_a@sha256:" + String("0123456789abcdef") * 4)), "none")


def test_a_vm_image_name_with_unicode_white_space_is_refused() raises:
    var nbsp = "a" + String(chr(0xA0)) + "b@" + String(DIGEST)
    assert_equal(
        _why(_with_arch("vm.image", nbsp)),
        "node report entry vm.image=" + quoted(nbsp)
        + " names no digest; the form is <name>@sha256:<64 lowercase hex digits>",
    )


def test_a_countable_or_report_only_entry_that_is_not_a_whole_number_is_refused() raises:
    var keys = List[String]()
    keys.append("vm.slots")
    keys.append("vm.max_cpus")
    keys.append("vm.max_mem_gib")
    keys.append("nvme_gib")
    keys.append("disk-gib")
    var bad = List[String]()
    bad.append("lots")
    bad.append("-1")
    bad.append("")
    bad.append("1.5")
    bad.append(" 4")
    bad.append("18446744073709551616")
    for key in keys:
        for value in bad:
            assert_equal(
                _why(_with_arch(key, value)),
                "node report entry " + key + "=" + quoted(value)
                + " is not a whole number",
            )


def test_a_bad_disk_is_refused_with_the_whole_message() raises:
    assert_equal(
        _refused_text(_with_arch("disk-gib", "lots")),
        String(HEAD) + 'node report entry disk-gib="lots" is not a whole number' + String(TAIL),
    )


def test_whole_numbers_up_to_the_largest_u64_are_taken() raises:
    var keys = List[String]()
    keys.append("vm.slots")
    keys.append("vm.max_cpus")
    keys.append("vm.max_mem_gib")
    keys.append("nvme_gib")
    keys.append("disk-gib")
    var good = List[String]()
    good.append("0")
    good.append("4")
    good.append("+4")
    good.append("007")
    good.append("18446744073709551615")
    for key in keys:
        for value in good:
            assert_equal(_why(_with_arch(key, value)), "none")


def test_the_first_bad_entry_in_key_order_is_the_one_reported() raises:
    var both = _with_arch("disk-gib", "x")
    both.append("ios.device")
    both.append("nope")
    assert_equal(
        _why(both),
        'node report entry disk-gib="x" is not a whole number',
    )
    var later = _with_arch("nvme_gib", "y")
    later.append("vm.slots")
    later.append("z")
    later.append("vm.image")
    later.append("bad")
    assert_equal(
        _why(later), 'node report entry nvme_gib="y" is not a whole number'
    )
    var images = _with_arch("vm.image", "bad")
    images.append("vm.slots")
    images.append("z")
    assert_equal(
        _why(images),
        'node report entry vm.image="bad" names no digest; the form is '
        "<name>@sha256:<64 lowercase hex digits>",
    )
    var device = _with_arch("ios.device", "id=")
    device.append("nvme_gib")
    device.append("z")
    assert_equal(
        _why(device),
        'node report entry ios.device="id=" is not a comma-separated list of k=v fields with an id',
    )


def test_a_bad_entry_is_reported_before_a_missing_or_unknown_arch() raises:
    assert_equal(
        _why(_kv("vm.slots", "lots")),
        'node report entry vm.slots="lots" is not a whole number',
    )
    var unknown = _kv3("arch", "sparc", "vm.slots", "lots")
    assert_equal(
        _why(unknown), 'node report entry vm.slots="lots" is not a whole number'
    )
    assert_equal(_why(_kv3("arch", "sparc", "os", "linux")), 'unknown architecture "sparc"')


def main() raises:
    test_a_shape_that_names_an_arch_is_taken()
    test_a_shape_that_names_no_arch_is_refused_naming_arch()
    test_a_pool_that_places_by_hello_is_not_refused_for_its_shape()
    test_the_refusal_names_the_place_it_is_given()
    test_an_unknown_architecture_is_refused_by_its_text()
    test_capabilities_the_resources_decide_are_not_judged()
    test_capabilities_nothing_reads_are_not_judged()
    test_an_ios_device_entry_that_is_not_a_list_of_fields_with_an_id_is_refused()
    test_an_ios_device_entry_with_an_id_is_taken_and_a_comma_may_sit_inside_a_value()
    test_a_vm_image_without_a_digest_is_refused()
    test_a_vm_image_of_a_name_and_a_digest_is_taken()
    test_a_vm_image_name_with_unicode_white_space_is_refused()
    test_a_countable_or_report_only_entry_that_is_not_a_whole_number_is_refused()
    test_a_bad_disk_is_refused_with_the_whole_message()
    test_whole_numbers_up_to_the_largest_u64_are_taken()
    test_the_first_bad_entry_in_key_order_is_the_one_reported()
    test_a_bad_entry_is_reported_before_a_missing_or_unknown_arch()
    print("test_node_report: PASS")
