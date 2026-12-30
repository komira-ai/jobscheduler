# =============================================================================
# test_rootfs_provider.mojo: the provider sources of a job's layers and mounts
# (js_job_service.rootfs), called directly: the bound of the name and of the ref
# at both sides, the fault each refusal names, the form a source is stored in
# and the provider names a job requires.
#
# The port of crates/js-lease-server/src/job_api/rootfs_provider_tests.rs.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import DeclaredPort
from js_jobs._wire_eq import job_mount_eq, layer_eq, mount_source_eq
from js_proto.job import Layer as LayerMsg
from js_proto.job import Mount as MountMsg
from js_proto.job import MountMode as MountModeMsg
from js_wire import JobMount, Layer, MountMode, MountSource, Propagation

from js_job_service.rootfs import layers, mounts, providers
from js_job_service.validate_fault import Fault
from js_job_service.validate_rig import (
    host_layer,
    image_layer,
    mount_at,
    no_source_layer,
    provider_layer,
    provider_mount,
    repeat,
)


def _layer_fault(given: List[LayerMsg]) raises -> Fault:
    try:
        _ = layers(given)
    except e:
        return e^
    raise Error("the layers are taken")


def _mount_fault(given: List[MountMsg]) raises -> Fault:
    try:
        _ = mounts(given)
    except e:
        return e^
    raise Error("the mounts are taken")


def test_a_ref_of_1024_bytes_is_accepted_and_one_byte_more_refused() raises:
    # Counting bytes and not characters: 512 two-byte characters are taken, 513
    # refused; a ref of one byte is taken.
    var refs: List[String] = [
        repeat("k", 1024),
        repeat("k", 1025),
        repeat("é", 512),
        repeat("é", 513),
        "k",
    ]
    var taken: List[Bool] = [True, False, True, False, True]
    for i in range(len(refs)):
        var reference = refs[i].copy()
        if taken[i]:
            var layer = layers([provider_layer("tierstore", reference)])
            assert_true(
                layer_eq(layer[0], Layer.from_provider("tierstore", reference))
            )
            var mount = mounts([provider_mount("tierstore", reference, "/in")])
            assert_true(
                mount_source_eq(
                    mount[0].source,
                    MountSource.from_provider("tierstore", reference),
                )
            )
        else:
            assert_equal(
                _layer_fault([provider_layer("tierstore", reference)]),
                Fault.entry("layers", 0, "provider.ref"),
            )
            assert_equal(
                _mount_fault([provider_mount("tierstore", reference, "/in")]),
                Fault.entry("mounts", 0, "provider.ref"),
            )


def test_a_ref_with_a_control_character_is_refused_naming_the_field() raises:
    # An empty ref, and a ref with a control character (a newline, a NUL, a
    # DEL, a C1 control, a tab) or a format character (a right-to-left
    # override, the line separator), is refused naming `provider.ref` of its
    # entry in a layer list and in a mount list; a ref with spaces, slashes and
    # characters beyond ASCII is taken and stored untouched.
    var bad: List[String] = [
        "",
        "a\nb",
        String("a", chr(0), "b"),
        String(chr(0x7F)),
        String("a", chr(0x85), "b"),
        "tab\there",
        String("a", chr(0x202E), "b"),
        String("a", chr(0x2028), "b"),
    ]
    for reference in bad:
        assert_equal(
            _layer_fault([host_layer("/a"), provider_layer("tierstore", reference)]),
            Fault.entry("layers", 1, "provider.ref"),
        )
        assert_equal(
            _mount_fault([provider_mount("tierstore", reference, "/in")]),
            Fault.entry("mounts", 0, "provider.ref"),
        )
    var good: List[String] = [
        "dir/a file.json",
        "ключ/ключ",
        "  padded  ",
        "a=b&c=d",
    ]
    for reference in good:
        var taken = layers([provider_layer("tierstore", reference)])
        assert_true(
            layer_eq(taken[0], Layer.from_provider("tierstore", reference))
        )


def test_a_provider_name_is_one_to_32_bytes_of_lowercase_letters_digits_and_dashes() raises:
    var good: List[String] = ["a", "tierstore", "tier-store-2", repeat("a", 32)]
    for name in good:
        var taken = layers([provider_layer(name, "key")])
        assert_true(layer_eq(taken[0], Layer.from_provider(name, "key")))
        assert_equal(len(mounts([provider_mount(name, "key", "/in")])), 1)
    var bad: List[String] = [
        "",
        "Tier",
        "1tier",
        "-tier",
        "tier_store",
        "tier.store",
        "tier store",
        "tíer",
        repeat("a", 33),
    ]
    for name in bad:
        assert_equal(
            _layer_fault([provider_layer(name, "key")]),
            Fault.entry("layers", 0, "provider.provider"),
        )
        assert_equal(
            _mount_fault([provider_mount(name, "key", "/in")]),
            Fault.entry("mounts", 0, "provider.provider"),
        )
    # The name is judged before the ref.
    assert_equal(
        _layer_fault([provider_layer("Tier", "")]),
        Fault.entry("layers", 0, "provider.provider"),
    )


def test_a_provider_layer_is_stored_in_its_place_among_the_layers() raises:
    var pinned = String("registry.example/app@sha256:", repeat("c", 64))
    var taken = layers(
        [
            host_layer("/a"),
            provider_layer("tierstore", "one"),
            image_layer(pinned),
            provider_layer("tierstore", "two"),
        ]
    )
    assert_equal(len(taken), 4)
    assert_true(layer_eq(taken[0], Layer.from_host_path("/a")))
    assert_true(layer_eq(taken[1], Layer.from_provider("tierstore", "one")))
    assert_true(layer_eq(taken[2], Layer.from_image(pinned)))
    assert_true(layer_eq(taken[3], Layer.from_provider("tierstore", "two")))
    assert_equal(
        _layer_fault([provider_layer("tierstore", "one"), no_source_layer()]),
        Fault.no_source("layers", 1),
    )


def test_a_provider_mount_is_stored_whole() raises:
    var first = provider_mount("tierstore", "the/key", "/data")
    first.mode = MountModeMsg(MountModeMsg.MOUNT_MODE_READ_WRITE)
    first.sub_path = "sub/dir"
    first.no_exec = True
    var taken = mounts([first^, provider_mount("cache", "other", "/cache")])
    assert_true(
        job_mount_eq(
            taken[0],
            JobMount(
                source=MountSource.from_provider("tierstore", "the/key"),
                target="/data",
                mode=MountMode.ReadWrite,
                sub_path=Optional[String]("sub/dir"),
                no_exec=True,
                propagation=Propagation.Private,
            ),
        )
    )
    assert_true(
        job_mount_eq(
            taken[1],
            JobMount(
                source=MountSource.from_provider("cache", "other"),
                target="/cache",
                mode=MountMode.ReadOnly,
                sub_path=None,
                no_exec=False,
                propagation=Propagation.Private,
            ),
        )
    )


def test_a_provider_mount_is_held_to_the_rules_of_every_mount() raises:
    # The source is checked before the target, as a host path is, and the
    # target's rules still hold for it.
    assert_equal(
        _mount_fault([provider_mount("Tier", "key", "relative")]),
        Fault.entry("mounts", 0, "provider.provider"),
    )
    assert_equal(
        _mount_fault([provider_mount("tierstore", "key", "relative")]),
        Fault.entry("mounts", 0, "target"),
    )
    assert_equal(
        _mount_fault(
            [
                provider_mount("tierstore", "one", "/Data"),
                provider_mount("tierstore", "two", "/data"),
            ]
        ),
        Fault.entry("mounts", 1, "target"),
    )
    var none = provider_mount("tierstore", "key", "/in")
    none._oneof0_case = 0
    none.provider = None
    assert_equal(_mount_fault([none^]), Fault.no_source("mounts", 0))


def test_the_providers_a_job_requires_are_listed_sorted_and_once() raises:
    var wire_layers = layers(
        [
            provider_layer("tierstore", "one"),
            host_layer("/a"),
            provider_layer("cache", "two"),
            provider_layer("tierstore", "three"),
        ]
    )
    var wire_mounts = mounts(
        [
            provider_mount("zeta", "x", "/z"),
            mount_at("/host"),
            provider_mount("cache", "y", "/c"),
        ]
    )
    var names = providers(wire_layers, wire_mounts)
    assert_equal(len(names), 3)
    assert_equal(names[0], "cache")
    assert_equal(names[1], "tierstore")
    assert_equal(names[2], "zeta")
    var host_layers_only: List[Layer] = [wire_layers[1].copy()]
    var host_mounts_only: List[JobMount] = [wire_mounts[1].copy()]
    assert_equal(len(providers(host_layers_only, host_mounts_only)), 0)
    assert_equal(len(providers(List[Layer](), List[JobMount]())), 0)


def main() raises:
    test_a_ref_of_1024_bytes_is_accepted_and_one_byte_more_refused()
    test_a_ref_with_a_control_character_is_refused_naming_the_field()
    test_a_provider_name_is_one_to_32_bytes_of_lowercase_letters_digits_and_dashes()
    test_a_provider_layer_is_stored_in_its_place_among_the_layers()
    test_a_provider_mount_is_stored_whole()
    test_a_provider_mount_is_held_to_the_rules_of_every_mount()
    test_the_providers_a_job_requires_are_listed_sorted_and_once()
    print("test_rootfs_provider: PASS")
