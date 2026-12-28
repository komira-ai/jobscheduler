# =============================================================================
# test_shape_edges.mojo: the edges of `os_major` and of `Shape.satisfies`
# that the ported tests of crates/js-types/src/shape.rs do not reach: what
# text reads as a major version, each count the accelerator path compares, a
# host whose GPU count does not fit 32 bits, and a requirement that is not
# a number on either side of a minimum.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Capabilities, MemoryPercent, Resources, Shape, os_major

comptime TIB = UInt64(1) << 40
comptime GIB = UInt64(1) << 30


def _caps(flat: List[String]) -> Capabilities:
    """The capabilities of a flat list of key, value, key, value, ..."""
    var out = Capabilities()
    var i = 0
    while i + 1 < len(flat):
        _ = out.insert(flat[i], flat[i + 1])
        i += 2
    return out^


def _gpus(
    cpu_millis: UInt64,
    memory_bytes: UInt64,
    gpus: UInt64,
    gpu_class: String,
    disk_bytes: UInt64,
) raises -> Resources:
    return Resources.new(
        cpu_millis, memory_bytes, gpus, Optional[String](gpu_class)
    ).with_disk_bytes(disk_bytes)


def _holds[T: Copyable & Equatable](opt: Optional[T], want: T) -> Bool:
    if not opt:
        return False
    return opt.value() == want


def test_the_major_is_the_whole_number_before_the_first_dot() raises:
    assert_true(_holds(os_major("26"), UInt32(26)))
    assert_true(_holds(os_major("26.1"), UInt32(26)))
    assert_true(_holds(os_major("15.7.2"), UInt32(15)))
    assert_true(_holds(os_major("0"), UInt32(0)))
    assert_true(_holds(os_major("4294967295"), UInt32(4294967295)))


def test_text_that_is_not_a_whole_number_before_the_dot_has_no_major() raises:
    assert_true(os_major("") is None)
    assert_true(os_major("x") is None)
    assert_true(os_major("beta.1") is None)
    assert_true(os_major(".1") is None)
    assert_true(os_major("-1") is None)
    assert_true(os_major("+") is None)
    assert_true(os_major("26 ") is None)
    # One past the largest major is not a u32.
    assert_true(os_major("4294967296") is None)
    assert_true(os_major("4294967296.0") is None)


def test_the_major_is_compared_not_the_minor() raises:
    var none = Resources.new(0, 0, 0, Optional[String]())
    var host = Shape.new(
        Resources.new(1, 1, 0, Optional[String]()), _caps(["os_version", "26.1.2"])
    )
    assert_true(host.satisfies(none, _caps(["os_version", "26.9"])))
    assert_true(host.satisfies(none, _caps(["os_version", "26"])))
    assert_false(host.satisfies(none, _caps(["os_version", "27.0"])))


def test_a_minimum_that_is_not_a_number_on_either_side_is_not_met() raises:
    var none = Resources.new(0, 0, 0, Optional[String]())
    var lots = Shape.new(
        Resources.new(1, 1, 0, Optional[String]()), _caps(["disk-gib", "lots"])
    )
    # Equal texts that are not numbers are not a met minimum.
    assert_false(lots.satisfies(none, _caps(["disk-gib", "lots"])))
    var zero = Shape.new(
        Resources.new(1, 1, 0, Optional[String]()), _caps(["disk-gib", "0"])
    )
    assert_true(zero.satisfies(none, _caps(["disk-gib", "0"])))
    assert_false(zero.satisfies(none, _caps(["disk-gib", "1"])))
    var bare = Shape.new(Resources.new(1, 1, 0, Optional[String]()), Capabilities())
    assert_false(bare.satisfies(none, _caps(["disk-gib", "0"])))


def test_plain_capabilities_are_equal_by_text_and_case() raises:
    var none = Resources.new(0, 0, 0, Optional[String]())
    var host = Shape.new(
        Resources.new(1, 1, 0, Optional[String]()), _caps(["exec", "container"])
    )
    assert_true(host.satisfies(none, _caps(["exec", "container"])))
    assert_false(host.satisfies(none, _caps(["exec", "Container"])))
    assert_false(host.satisfies(none, _caps(["exec", ""])))
    assert_false(host.satisfies(none, _caps(["exec", "container", "os", "linux"])))


def test_the_accelerator_path_compares_memory_and_disk_as_well_as_cpu() raises:
    var host = Shape.new(
        _gpus(8000, 100, 4, "nvidia-a100", 50), Capabilities()
    )
    var need = _caps(["accelerator.model", "nvidia-a100", "accelerator.count", "2"])
    assert_true(host.satisfies(_gpus(8000, 100, 2, "nvidia-a100", 50), need))
    assert_false(host.satisfies(_gpus(8001, 100, 2, "nvidia-a100", 50), need))
    assert_false(host.satisfies(_gpus(8000, 101, 2, "nvidia-a100", 50), need))
    assert_false(host.satisfies(_gpus(8000, 100, 2, "nvidia-a100", 51), need))
    # The booked count is held to the host's count on this path as well.
    var five = _caps(["accelerator.model", "nvidia-a100", "accelerator.count", "5"])
    assert_false(host.satisfies(_gpus(8000, 100, 5, "nvidia-a100", 50), five))


def test_a_memory_the_need_fixes_is_held_to_the_hosts_devices() raises:
    var host = Shape.new(
        _gpus(8000, TIB, 8, "nvidia-a100-sxm4-80gb", 0), Capabilities()
    )
    var wanted = _gpus(1000, 1, 1, "nvidia-a100", 0)
    assert_true(
        host.satisfies(wanted, _caps(["accelerator.memory-gib", "80"]))
    )
    assert_false(
        host.satisfies(wanted, _caps(["accelerator.memory-gib", "81"]))
    )


def test_a_gpu_count_past_32_bits_reads_as_the_largest_count() raises:
    var host = Shape.new(
        _gpus(1, 1, UInt64(5_000_000_000), "nvidia-a100", 0), Capabilities()
    )
    var found = host.accelerator()
    assert_true(found is not None)
    assert_equal(found.value().count, UInt32(4294967295))
    var exact = Shape.new(
        _gpus(1, 1, UInt64(4294967295), "nvidia-a100", 0), Capabilities()
    ).accelerator()
    assert_equal(exact.value().count, UInt32(4294967295))


def test_a_class_that_is_not_a_model_name_gives_no_accelerator() raises:
    var host = Shape.new(_gpus(1, 1, 2, "NVIDIA A100", 0), Capabilities())
    assert_true(host.accelerator() is None)
    var cpu = Shape.new(
        Resources.new(1, 1, 0, Optional[String]()), Capabilities()
    )
    assert_true(cpu.accelerator() is None)


def test_a_memory_percent_rounds_down_and_leaves_the_rest_alone() raises:
    var shape = Shape.new(
        _gpus(8000, 1001, 1, "a100", 7), _caps(["isa", "x86-64-v3"])
    )
    var cut = shape.with_memory_percent(MemoryPercent.new(1))
    assert_equal(cut.resources().memory_bytes(), UInt64(10))
    assert_equal(cut.resources().disk_bytes(), UInt64(7))
    var third = shape.with_memory_percent(MemoryPercent.new(33))
    assert_equal(third.resources().memory_bytes(), UInt64(330))
    # The shape cut from is unchanged.
    assert_equal(shape.resources().memory_bytes(), UInt64(1001))


def test_a_plus_sign_is_read_as_rust_reads_it() raises:
    assert_true(_holds(os_major("+26"), UInt32(26)))
    assert_true(_holds(os_major("+26.1"), UInt32(26)))
    assert_true(os_major("+.1") is None)
    assert_true(os_major("++1") is None)


def test_a_shape_is_equal_to_its_copy_until_a_part_changes() raises:
    var a = Shape.new(
        Resources.new(1, 1, 0, Optional[String]()), _caps(["exec", "container"])
    )
    assert_true(a == a.copy())
    assert_false(a != a.copy())
    var b = Shape.new(
        Resources.new(2, 1, 0, Optional[String]()), _caps(["exec", "container"])
    )
    assert_true(a != b)
    var c = Shape.new(Resources.new(1, 1, 0, Optional[String]()), Capabilities())
    assert_true(a != c)


def test_a_disk_count_with_a_plus_is_a_number() raises:
    var none = Resources.new(0, 0, 0, Optional[String]())
    var host = Shape.new(
        Resources.new(1, 1, 0, Optional[String]()), _caps(["disk-gib", "+5"])
    )
    assert_true(host.satisfies(none, _caps(["disk-gib", "5"])))
    assert_false(host.satisfies(none, _caps(["disk-gib", "6"])))
    assert_false(host.satisfies(none, _caps(["disk-gib", "18446744073709551616"])))


def main() raises:
    test_the_major_is_the_whole_number_before_the_first_dot()
    test_text_that_is_not_a_whole_number_before_the_dot_has_no_major()
    test_the_major_is_compared_not_the_minor()
    test_a_minimum_that_is_not_a_number_on_either_side_is_not_met()
    test_plain_capabilities_are_equal_by_text_and_case()
    test_the_accelerator_path_compares_memory_and_disk_as_well_as_cpu()
    test_a_memory_the_need_fixes_is_held_to_the_hosts_devices()
    test_a_gpu_count_past_32_bits_reads_as_the_largest_count()
    test_a_class_that_is_not_a_model_name_gives_no_accelerator()
    test_a_memory_percent_rounds_down_and_leaves_the_rest_alone()
    test_a_plus_sign_is_read_as_rust_reads_it()
    test_a_shape_is_equal_to_its_copy_until_a_part_changes()
    test_a_disk_count_with_a_plus_is_a_number()
    print("test_shape_edges: PASS")
