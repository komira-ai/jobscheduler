# =============================================================================
# test_shape.mojo: `Shape`, what one host offers, and `Shape.satisfies`, the
# test of a host against what a request wants and requires.
#
# The ported cases of the `#[cfg(test)]` module of crates/js-types/src/shape.rs:
# `satisfies_needs_resources_and_capabilities`,
# `disk_is_a_minimum_and_exec_is_equal`, `arch_is_equal_in_the_one_spelling`,
# `os_version_is_at_least_by_major`,
# `isa_level_is_at_least_within_the_family`,
# `a_floor_that_lists_levels_is_met_as_before`,
# `a_memory_percent_cuts_only_the_memory`,
# `accelerator_keys_resolve_the_hosts_class_through_the_table` and
# `a_hosts_accelerator_is_reported_or_derived_from_its_class`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Capabilities, MemoryPercent, Resources, Shape

comptime GIB = UInt64(1) << 30
comptime TIB = UInt64(1) << 40


def _caps(flat: List[String]) -> Capabilities:
    """The capabilities of a flat list of key, value, key, value, ..."""
    var out = Capabilities()
    var i = 0
    while i + 1 < len(flat):
        _ = out.insert(flat[i], flat[i + 1])
        i += 2
    return out^


def _no_caps() -> Capabilities:
    return Capabilities()


def _cpu(cpu_millis: UInt64, memory_bytes: UInt64) raises -> Resources:
    """Resources without a GPU."""
    return Resources.new(cpu_millis, memory_bytes, 0, Optional[String]())


def _gpus(
    cpu_millis: UInt64, memory_bytes: UInt64, gpus: UInt64, gpu_class: String
) raises -> Resources:
    """Resources with `gpus` GPUs of `gpu_class`."""
    return Resources.new(
        cpu_millis, memory_bytes, gpus, Optional[String](gpu_class)
    )


def _holds[T: Copyable & Equatable](opt: Optional[T], want: T) -> Bool:
    """Whether `opt` holds a value equal to `want`."""
    if not opt:
        return False
    return opt.value() == want


def _host(flat: List[String]) raises -> Shape:
    """A host of 8000 millis and 100 bytes with these capabilities."""
    return Shape.new(_cpu(8000, 100), _caps(flat))


def _os_host(version: String) raises -> Shape:
    return Shape.new(_cpu(8000, 100), _caps(["os_version", version]))


def _os_want(version: String) -> Capabilities:
    return _caps(["os_version", version])


def _isa_host(level: String) raises -> Shape:
    return Shape.new(_cpu(8000, 100), _caps(["isa_level", level]))


def _gpu_host(
    gpus: UInt64, gpu_class: String, reported: List[String]
) raises -> Shape:
    """A host of `gpus` GPUs of `gpu_class` with ample CPU, memory and disk."""
    var resources = _gpus(64_000, TIB, gpus, gpu_class).with_disk_bytes(TIB)
    return Shape.new(resources^, _caps(reported))


def test_satisfies_needs_resources_and_capabilities() raises:
    var shape = Shape.new(
        _gpus(8000, 100, 1, "a100"), _caps(["isa", "x86-64-v3", "driver", "550"])
    )
    var small = _cpu(1000, 1)
    assert_true(shape.satisfies(small, _no_caps()))
    assert_true(shape.satisfies(small, _caps(["isa", "x86-64-v3"])))
    assert_false(shape.satisfies(small, _caps(["isa", "arm64"])))
    assert_false(shape.satisfies(small, _caps(["rdma", "yes"])))
    var big = _cpu(9000, 1)
    assert_false(shape.satisfies(big, _no_caps()))
    assert_equal(shape.resources().gpus(), UInt64(1))
    assert_equal(len(shape.capabilities()), 2)


def test_disk_is_a_minimum_and_exec_is_equal() raises:
    var host = _host(["disk-gib", "100", "exec", "container"])
    var none = _cpu(0, 0)
    assert_true(host.satisfies(none, _caps(["disk-gib", "99"])))
    assert_true(host.satisfies(none, _caps(["disk-gib", "100"])))
    assert_false(host.satisfies(none, _caps(["disk-gib", "101"])))
    assert_true(host.satisfies(none, _caps(["exec", "container"])))
    assert_false(host.satisfies(none, _caps(["exec", "sandbox-exec"])))
    assert_false(_host(List[String]()).satisfies(none, _caps(["disk-gib", "1"])))
    assert_false(
        _host(["disk-gib", "lots"]).satisfies(none, _caps(["disk-gib", "1"]))
    )
    assert_false(host.satisfies(none, _caps(["disk-gib", "lots"])))


def test_arch_is_equal_in_the_one_spelling() raises:
    var none = _cpu(0, 0)
    assert_true(_host(["arch", "aarch64"]).satisfies(none, _caps(["arch", "arm64"])))
    assert_true(_host(["arch", "arm64"]).satisfies(none, _caps(["arch", "aarch64"])))
    assert_true(_host(["arch", "arm64"]).satisfies(none, _caps(["arch", "arm64"])))
    assert_false(_host(["arch", "aarch64"]).satisfies(none, _caps(["arch", "x86_64"])))
    assert_false(_host(["arch", "x86_64"]).satisfies(none, _caps(["arch", "arm64"])))
    assert_true(_host(["arch", "sparc"]).satisfies(none, _caps(["arch", "sparc"])))
    var bare = Shape.new(_cpu(8000, 100), _no_caps())
    assert_false(bare.satisfies(none, _caps(["arch", "arm64"])))


def test_os_version_is_at_least_by_major() raises:
    var none = _cpu(0, 0)

    assert_true(_os_host("26").satisfies(none, _os_want("26")))
    assert_true(_os_host("26.1").satisfies(none, _os_want("26")))
    assert_true(_os_host("26").satisfies(none, _os_want("15")))
    assert_false(_os_host("15.7.2").satisfies(none, _os_want("26")))
    assert_false(_os_host("beta").satisfies(none, _os_want("15")))
    assert_false(_os_host("26").satisfies(none, _os_want("new")))
    var bare = Shape.new(_cpu(8000, 100), _no_caps())
    assert_false(bare.satisfies(none, _os_want("15")))


def test_isa_level_is_at_least_within_the_family() raises:
    var none = _cpu(0, 0)

    var v3 = _caps(["isa_level", "x86-64-v3"])
    assert_true(_isa_host("x86-64-v3").satisfies(none, v3))
    assert_true(_isa_host("x86-64-v4").satisfies(none, v3))
    assert_true(_isa_host("x86-64-v1,x86-64-v2,x86-64-v3").satisfies(none, v3))
    assert_false(_isa_host("x86-64-v2").satisfies(none, v3))
    assert_false(_isa_host("armv8.4-a").satisfies(none, v3))
    assert_false(_isa_host("fast").satisfies(none, v3))
    var a82 = _caps(["isa_level", "armv8.2-a"])
    assert_true(_isa_host("armv8.4-a").satisfies(none, a82))
    assert_false(_isa_host("armv8.0-a").satisfies(none, a82))
    assert_false(_isa_host("x86-64-v4").satisfies(none, a82))
    var bare = Shape.new(_cpu(8000, 100), _no_caps())
    assert_false(bare.satisfies(none, v3))
    assert_false(_isa_host("x86-64-v4").satisfies(none, _caps(["isa_level", "fast"])))


def test_a_floor_that_lists_levels_is_met_as_before() raises:
    var none = _cpu(0, 0)

    var floor = _caps(["isa_level", "x86-64-v1,x86-64-v2"])
    assert_true(_isa_host("x86-64-v1,x86-64-v2").satisfies(none, floor))
    assert_true(_isa_host("x86-64-v3").satisfies(none, floor))
    assert_false(_isa_host("x86-64-v1").satisfies(none, floor))
    assert_false(_isa_host("armv8.4-a").satisfies(none, floor))
    var fast = _caps(["isa_level", "fast"])
    assert_true(_isa_host("fast").satisfies(none, fast))
    assert_false(_isa_host("slow").satisfies(none, fast))
    var mixed = String("x86-64-v3,armv8.4-a")
    assert_true(_isa_host(mixed).satisfies(none, _caps(["isa_level", mixed])))


def test_a_memory_percent_cuts_only_the_memory() raises:
    var shape = Shape.new(_gpus(8000, 1001, 1, "a100"), _caps(["isa", "x86-64-v3"]))
    var cut = shape.with_memory_percent(MemoryPercent.new(50))
    assert_equal(cut.resources().memory_bytes(), UInt64(500))
    assert_equal(cut.resources().cpu_millis(), UInt64(8000))
    assert_equal(cut.resources().gpus(), UInt64(1))
    assert_true(_holds(cut.resources().gpu_class(), String("a100")))
    assert_true(cut.capabilities() == shape.capabilities())
    assert_true(shape.with_memory_percent(MemoryPercent.FULL) == shape)


def test_accelerator_keys_resolve_the_hosts_class_through_the_table() raises:
    var a100_80 = _gpu_host(8, "nvidia-a100-sxm4-80gb", List[String]())
    var a100_40 = _gpu_host(8, "nvidia-a100-sxm4-40gb", List[String]())
    var gb300 = _gpu_host(8, "nvidia-gb300", List[String]())
    var family = _gpus(1000, 1, 4, "nvidia-a100")
    var family_need = _caps(
        ["accelerator.model", "nvidia-a100", "accelerator.count", "4"]
    )
    assert_true(a100_80.satisfies(family, family_need))
    assert_true(a100_40.satisfies(family, family_need))
    assert_false(gb300.satisfies(family, family_need))
    var full = _gpus(1000, 1, 4, "nvidia-a100-sxm4-80gb")
    var full_need = _caps(
        ["accelerator.model", "nvidia-a100-sxm4-80gb", "accelerator.count", "4"]
    )
    assert_true(a100_80.satisfies(full, full_need))
    assert_false(a100_40.satisfies(full, full_need))
    var unknown = _gpus(1000, 1, 4, "nvidia-gb300")
    var unknown_need = _caps(
        ["accelerator.model", "nvidia-gb300", "accelerator.count", "4"]
    )
    assert_true(gb300.satisfies(unknown, unknown_need))
    assert_false(a100_80.satisfies(unknown, unknown_need))
    var nine = _gpus(1000, 1, 9, "nvidia-a100")
    var nine_need = _caps(
        ["accelerator.model", "nvidia-a100", "accelerator.count", "9"]
    )
    assert_false(a100_80.satisfies(nine, nine_need))
    var eight = _gpus(1000, 1, 8, "nvidia-a100")
    var eight_need = _caps(
        ["accelerator.model", "nvidia-a100", "accelerator.count", "8"]
    )
    # Exactly the host's count.
    assert_true(a100_80.satisfies(eight, eight_need))
    # Without keys the booked class is the need: a family fits every variant.
    assert_true(a100_80.satisfies(family, _no_caps()))
    assert_true(a100_80.satisfies(full, _no_caps()))
    # A booked full spelling fits only its variant.
    assert_false(a100_40.satisfies(full, _no_caps()))
    var odd = _gpus(1000, 1, 1, "A100_X")
    assert_true(_gpu_host(8, "A100_X", List[String]()).satisfies(odd, _no_caps()))
    # A class that is not a model name is compared exactly.
    assert_false(_gpu_host(8, "A100_Y", List[String]()).satisfies(odd, _no_caps()))
    assert_false(a100_80.satisfies(family, _caps(["accelerator.model", "A100"])))
    var cpu = _cpu(1000, 1)
    assert_true(a100_80.satisfies(cpu, _caps(["accelerator.vendor", "nvidia"])))
    assert_false(a100_80.satisfies(cpu, _caps(["accelerator.vendor", "amd"])))
    var too_big = _gpus(64_001, 1, 4, "nvidia-a100")
    # CPU is still compared.
    assert_false(a100_80.satisfies(too_big, family_need))


def test_a_hosts_accelerator_is_reported_or_derived_from_its_class() raises:
    var derived_found = _gpu_host(
        8, "nvidia-h100-80gb-hbm3", List[String]()
    ).accelerator()
    assert_true(derived_found is not None)
    var derived = derived_found.value().copy()
    assert_equal(String(derived.model.as_str()), "nvidia-h100")
    assert_equal(String(derived.vendor.as_str()), "nvidia")
    assert_equal(derived.count, UInt32(8))
    assert_true(_holds(derived.memory_per_device, UInt64(80) * GIB))
    var reported_found = _gpu_host(
        8,
        "nvidia-h100-80gb-hbm3",
        [
            "accelerator.model",
            "nvidia-gb300",
            "accelerator.count",
            "4",
            "accelerator.memory-gib",
            "279",
        ],
    ).accelerator()
    assert_true(reported_found is not None)
    var reported = reported_found.value().copy()
    assert_equal(String(reported.model.as_str()), "nvidia-gb300")
    assert_equal(reported.count, UInt32(4))
    assert_true(_holds(reported.memory_per_device, UInt64(279) * GIB))
    var plain = Shape.new(_cpu(1, 1), _no_caps())
    assert_true(plain.accelerator() is None)
    assert_true(_gpu_host(1, "A100_X", List[String]()).accelerator() is None)
    var bad = _gpu_host(1, "nvidia-a100", ["accelerator.count", "many"])
    assert_true(bad.accelerator() is None)
    assert_false(
        bad.satisfies(
            _gpus(1, 1, 1, "nvidia-a100"), _caps(["accelerator.count", "x"])
        )
    )


def main() raises:
    test_satisfies_needs_resources_and_capabilities()
    test_disk_is_a_minimum_and_exec_is_equal()
    test_arch_is_equal_in_the_one_spelling()
    test_os_version_is_at_least_by_major()
    test_isa_level_is_at_least_within_the_family()
    test_a_floor_that_lists_levels_is_met_as_before()
    test_a_memory_percent_cuts_only_the_memory()
    test_accelerator_keys_resolve_the_hosts_class_through_the_table()
    test_a_hosts_accelerator_is_reported_or_derived_from_its_class()
    print("test_shape: PASS")
