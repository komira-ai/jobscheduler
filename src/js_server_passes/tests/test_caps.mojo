# =============================================================================
# test_caps.mojo: what a host's hello says of its agent, read from the
# capabilities it reported, and the precedence of a host's state.
#
# The port of the twelve tests of crates/js-lease-server/src/admit.rs:
# a_host_state_is_lost_then_cordoned_then_busy,
# load_admission_is_reported_only_by_the_value_true,
# host_jobs_are_reported_only_by_the_value_true,
# the_dispatch_poll_is_reported_only_by_the_value_true,
# start_fence_is_reported_only_by_the_value_true,
# silence_bound_is_reported_only_by_the_value_true,
# layered_rootfs_is_reported_only_by_the_value_true,
# vm_mounts_is_reported_only_by_the_value_true,
# egress_target_is_reported_only_by_the_value_yes,
# mount_providers_are_reported_only_by_keys_of_the_value_true,
# xcodes_are_reported_as_the_builds_of_the_joined_value and
# vm_images_are_reported_only_by_a_host_with_vm_slots.
#
# Differences from the Rust tests: a list of the values that must not be
# reported is a loop over a `List[String]` and a missing capability is a map
# with no entry; a failure names the value it failed on.
#
# Catches: a host that reports nothing, or something else, taken for one that
# does what the capability says; a joined value read as one build; an image
# taken from a host that cannot run a VM, and one bad piece hiding the others.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import FLAG_SET, LAYERED_ROOTFS, VM_MOUNTS
from js_sched.admission_ever import HostState
from js_types import Os, TextMap, VmImage
from js_wire import (
    DISPATCH_CAPABILITY,
    EGRESS_TARGET_CAPABILITY,
    HELD_BEAT_CAPABILITY,
    HOST_JOBS_CAPABILITY,
    LOAD_ADMISSION_CAPABILITY,
    SILENCE_BOUND_CAPABILITY,
    START_FENCE_CAPABILITY,
)

from js_server_passes.caps import (
    reported_mount_providers,
    reported_os,
    reported_vm_images,
    reported_xcodes,
    reports_dispatch_poll,
    reports_egress_target,
    reports_held_beat,
    reports_host_jobs,
    reports_layered_rootfs,
    reports_load_admission,
    reports_silence_bound,
    reports_start_fence,
    reports_vm_mounts,
    state_of,
)


def _texts(*items: String) -> List[String]:
    """The texts `items`, in order."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _caps(key: String, value: String) -> TextMap:
    """Capabilities of the one entry `key` = `value`."""
    var caps = TextMap()
    _ = caps.insert(key, value)
    return caps^


def _reports(which: Int, caps: TextMap) -> Bool:
    """What the `which`-th flag reader answers for `caps`: 0 `reports_host_jobs`,
    1 `reports_held_beat`, 2 `reports_load_admission`, 3 `reports_start_fence`,
    4 `reports_silence_bound`, 5 `reports_dispatch_poll`, 6
    `reports_layered_rootfs`, 7 `reports_vm_mounts`."""
    if which == 0:
        return reports_host_jobs(caps)
    if which == 1:
        return reports_held_beat(caps)
    if which == 2:
        return reports_load_admission(caps)
    if which == 3:
        return reports_start_fence(caps)
    if which == 4:
        return reports_silence_bound(caps)
    if which == 5:
        return reports_dispatch_poll(caps)
    if which == 6:
        return reports_layered_rootfs(caps)
    return reports_vm_mounts(caps)


def _only_true(which: Int, key: String, others: List[String]) raises:
    """Asserts the reader `which` holds for the value `true` of `key` alone,
    and not for the absent capability or any of `others`."""
    assert_true(_reports(which, _caps(key, "true")))
    assert_false(_reports(which, TextMap()), "absent")
    for i in range(len(others)):
        assert_false(_reports(which, _caps(key, others[i])), others[i])


def _assert_texts(got: List[String], expected: List[String]) raises:
    assert_equal(len(got), len(expected))
    for i in range(len(expected)):
        assert_equal(got[i], expected[i])


def test_a_host_state_is_lost_then_cordoned_then_busy() raises:
    assert_equal(state_of(True, True, True), HostState.Lost)
    assert_equal(state_of(False, True, True), HostState.Cordoned)
    assert_equal(state_of(False, False, True), HostState.Busy)
    assert_equal(state_of(False, False, False), HostState.Serving)


def test_load_admission_is_reported_only_by_the_value_true() raises:
    _only_true(
        2,
        String(LOAD_ADMISSION_CAPABILITY),
        _texts("false", "True", "true "),
    )


def test_host_jobs_are_reported_only_by_the_value_true() raises:
    _only_true(
        0,
        String(HOST_JOBS_CAPABILITY),
        _texts("false", "True", "true "),
    )


def test_the_dispatch_poll_is_reported_only_by_the_value_true() raises:
    _only_true(
        5,
        String(DISPATCH_CAPABILITY),
        _texts("false", "TRUE", "true "),
    )
    var held = _caps(String(HELD_BEAT_CAPABILITY), "true")
    assert_false(reports_dispatch_poll(held))


def test_start_fence_is_reported_only_by_the_value_true() raises:
    _only_true(
        3,
        String(START_FENCE_CAPABILITY),
        _texts("false", "TRUE", "true "),
    )
    var held = _caps(String(HELD_BEAT_CAPABILITY), "true")
    assert_false(reports_start_fence(held))


def test_silence_bound_is_reported_only_by_the_value_true() raises:
    _only_true(
        4,
        String(SILENCE_BOUND_CAPABILITY),
        _texts("false", "TRUE", "true "),
    )
    var fence = _caps(String(START_FENCE_CAPABILITY), "true")
    assert_false(reports_silence_bound(fence))


def test_layered_rootfs_is_reported_only_by_the_value_true() raises:
    _only_true(
        6,
        String(LAYERED_ROOTFS),
        _texts("false", "TRUE", "1", "true "),
    )
    var host_jobs = _caps(String(HOST_JOBS_CAPABILITY), "true")
    assert_false(reports_layered_rootfs(host_jobs))


def test_vm_mounts_is_reported_only_by_the_value_true() raises:
    _only_true(
        7,
        String(VM_MOUNTS),
        _texts("false", "TRUE", "1", "true "),
    )
    var layered = _caps(String(LAYERED_ROOTFS), "true")
    assert_false(reports_vm_mounts(layered))
    var mounted = _caps(String(VM_MOUNTS), "true")
    assert_false(reports_layered_rootfs(mounted))


def test_egress_target_is_reported_only_by_the_value_yes() raises:
    var key = String(EGRESS_TARGET_CAPABILITY)
    assert_true(reports_egress_target(_caps(key, "yes")))
    assert_false(reports_egress_target(TextMap()), "absent")
    var others = _texts("true", "no", "Yes", "yes ")
    for i in range(len(others)):
        assert_false(reports_egress_target(_caps(key, others[i])), others[i])
    var layered = _caps(String(LAYERED_ROOTFS), "yes")
    assert_false(reports_egress_target(layered))


def test_mount_providers_are_reported_only_by_keys_of_the_value_true() raises:
    var caps = TextMap()
    _ = caps.insert("mount-provider.tierstore", "true")
    _ = caps.insert("mount-provider.cache", "true")
    _ = caps.insert("mount-provider.off", "false")
    _ = caps.insert("mount-provider.padded", "true ")
    _ = caps.insert("mount-provider.", "true")
    _ = caps.insert("mount-providers.other", "true")
    _ = caps.insert("layered-rootfs", "true")
    _assert_texts(
        reported_mount_providers(caps),
        _texts("mount-provider.cache", "mount-provider.tierstore"),
    )
    assert_equal(len(reported_mount_providers(TextMap())), 0)


def test_xcodes_are_reported_as_the_builds_of_the_joined_value() raises:
    _assert_texts(
        reported_xcodes(_caps("xcode", "16C5032a,16E140")),
        _texts("16C5032a", "16E140"),
    )
    _assert_texts(reported_xcodes(_caps("xcode", ",16E140,,")), _texts("16E140"))
    _assert_texts(reported_xcodes(_caps("xcode", "16E140")), _texts("16E140"))
    assert_equal(len(reported_xcodes(_caps("xcode", ""))), 0)
    assert_equal(len(reported_xcodes(TextMap())), 0)


def _images(slots: Optional[String], images: Optional[String]) -> List[String]:
    """The references `reported_vm_images` answers for a host that reports
    `slots` and `images`, as text."""
    var caps = TextMap()
    if slots:
        _ = caps.insert("vm.slots", slots.value())
    if images:
        _ = caps.insert("vm.image", images.value())
    var out = List[String]()
    var found = reported_vm_images(caps)
    for i in range(len(found)):
        out.append(found[i].as_str())
    return out^


def test_vm_images_are_reported_only_by_a_host_with_vm_slots() raises:
    var one = String("linux-base@sha256:") + String("c") * 64
    var two = String("other@sha256:") + String("d") * 64
    _assert_texts(
        _images(Optional[String]("2"), Optional[String](one)), _texts(one)
    )
    var listed = one + String(",nonsense,") + two
    _assert_texts(
        _images(Optional[String]("1"), Optional[String](listed)),
        _texts(one, two),
    )
    assert_equal(len(_images(Optional[String]("0"), Optional[String]("x"))), 0)
    assert_equal(len(_images(Optional[String](), Optional[String](listed))), 0)
    assert_equal(
        len(_images(Optional[String]("many"), Optional[String](listed))), 0
    )
    assert_equal(len(_images(Optional[String]("2"), Optional[String]())), 0)
    assert_equal(
        len(_images(Optional[String]("2"), Optional[String]("nonsense"))), 0
    )
    # A slot count as `u64::from_str` reads it: a leading `+` is a number, and
    # a sign alone, a minus, a space and a count past 64 bits are not.
    _assert_texts(
        _images(Optional[String]("+3"), Optional[String](one)), _texts(one)
    )
    var bad = _texts("+", "-1", " 2", "2 ", "", "18446744073709551616")
    for i in range(len(bad)):
        assert_equal(
            len(_images(Optional[String](bad[i]), Optional[String](one))), 0, bad[i]
        )
    _assert_texts(
        _images(Optional[String]("18446744073709551615"), Optional[String](one)),
        _texts(one),
    )


def test_the_operating_system_is_the_word_linux_or_macos_exactly() raises:
    assert_equal(reported_os(_caps("os", "linux")).value(), Os.Linux)
    assert_equal(reported_os(_caps("os", "macos")).value(), Os.Macos)
    assert_false(Bool(reported_os(TextMap())))
    var others = _texts("Linux", "windows", "linux ", "")
    for i in range(len(others)):
        assert_false(Bool(reported_os(_caps("os", others[i]))), others[i])


def test_the_held_beat_is_reported_only_by_the_value_true() raises:
    _only_true(
        1,
        String(HELD_BEAT_CAPABILITY),
        _texts("false", "TRUE", "true "),
    )
    assert_equal(String(FLAG_SET), "true")


def main() raises:
    test_a_host_state_is_lost_then_cordoned_then_busy()
    test_load_admission_is_reported_only_by_the_value_true()
    test_host_jobs_are_reported_only_by_the_value_true()
    test_the_dispatch_poll_is_reported_only_by_the_value_true()
    test_start_fence_is_reported_only_by_the_value_true()
    test_silence_bound_is_reported_only_by_the_value_true()
    test_layered_rootfs_is_reported_only_by_the_value_true()
    test_vm_mounts_is_reported_only_by_the_value_true()
    test_egress_target_is_reported_only_by_the_value_yes()
    test_mount_providers_are_reported_only_by_keys_of_the_value_true()
    test_xcodes_are_reported_as_the_builds_of_the_joined_value()
    test_vm_images_are_reported_only_by_a_host_with_vm_slots()
    test_the_operating_system_is_the_word_linux_or_macos_exactly()
    test_the_held_beat_is_reported_only_by_the_value_true()
    print("test_caps: PASS")
