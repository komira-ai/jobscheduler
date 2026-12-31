# =============================================================================
# test_resources.mojo: `Dim`, `Dims` and `Resources`, the resource vector a
# job asks for and a host offers.
#
# The ported cases of every test of crates/js-types/src/resources.rs
# (`dimension_names_round_trip_and_unknown_is_refused` through
# `checked_add_sums_and_refuses_conflicts`), with the message of each
# `TypeError`, the open-file bounds, `with_memory_percent`, and the ordered set
# `Dims` (which Rust holds as a `BTreeSet<Dim>`).
#
# `from_named` takes a `List[Tuple[String, UInt64]]` where Rust takes any
# iterator of pairs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    MAX_OPEN_FILES,
    MIN_OPEN_FILES,
    Dim,
    Dims,
    MemoryPercent,
    Resources,
    TypeError,
)

comptime U64_MAX = UInt64(18446744073709551615)


def _res(
    cpu: UInt64, mem: UInt64, gpus: UInt64, cls: Optional[String] = None
) raises -> Resources:
    return Resources.new(cpu, mem, gpus, cls)


def _gpu(
    cpu: UInt64, mem: UInt64, gpus: UInt64, cls: String
) raises -> Resources:
    return Resources.new(cpu, mem, gpus, Optional[String](cls.copy()))


def _new_error(
    cpu: UInt64, mem: UInt64, gpus: UInt64, cls: Optional[String]
) -> TypeError:
    """The error `Resources.new` raises; `UnknownDimension` of `accepted`
    when it takes the counts."""
    try:
        _ = Resources.new(cpu, mem, gpus, cls)
    except e:
        return e.copy()
    return TypeError.UnknownDimension(String("accepted"))


def _named_error(
    name: String, count: UInt64, cls: Optional[String]
) -> TypeError:
    """The error `Resources.from_named` of the one pair raises."""
    try:
        _ = Resources.from_named(_pair(name, count), cls)
    except e:
        return e.copy()
    return TypeError.UnknownDimension(String("accepted"))


def _dim_error(name: String) -> TypeError:
    try:
        _ = Dim.from_name(name)
    except e:
        return e.copy()
    return TypeError.GpuClassMismatch()


def _pair(name: String, count: UInt64) -> List[Tuple[String, UInt64]]:
    var out = List[Tuple[String, UInt64]]()
    out.append(Tuple[String, UInt64](name, count))
    return out^


def _all_dims() -> List[Dim]:
    var out = List[Dim]()
    out.append(Dim.CpuMillis)
    out.append(Dim.MemoryBytes)
    out.append(Dim.Gpus)
    out.append(Dim.DiskBytes)
    return out^


def test_dimension_names_round_trip_and_unknown_is_refused() raises:
    for dim in _all_dims():
        assert_true(Dim.from_name(dim.name()) == dim)
        assert_equal(String(dim), dim.name())
    var err = _dim_error("vms")
    assert_true(err == TypeError.UnknownDimension(String("vms")))
    assert_true(String(err).find('"vms"').or_else(-1) >= 0)


def test_gpu_class_must_match_gpu_count() raises:
    _ = _gpu(1, 1, 1, "a100")
    _ = _res(1, 1, 0)
    assert_true(_new_error(1, 1, 1, None) == TypeError.GpuClassMismatch())
    assert_true(
        _new_error(1, 1, 0, Optional[String]("a100"))
        == TypeError.GpuClassMismatch()
    )


def test_a_cap_takes_the_smaller_count_on_each_dimension() raises:
    var pool = _gpu(8000, 250, 4, "a100").with_disk_bytes(100)
    var host = _gpu(6000, 240, 2, "h100").with_disk_bytes(150)
    var capped = pool.capped_by(host)
    assert_true(capped == _gpu(6000, 240, 2, "a100").with_disk_bytes(100))
    var no_gpus = pool.capped_by(_res(9000, 300, 0).with_disk_bytes(50))
    assert_true(no_gpus == _res(8000, 250, 0).with_disk_bytes(50))
    var larger = _gpu(16_000, 500, 8, "a100").with_disk_bytes(200)
    assert_true(pool.capped_by(larger) == pool)


def test_without_gpus_keeps_every_other_dimension() raises:
    var host = _gpu(6000, 240, 2, "h100").with_disk_bytes(150)
    assert_true(host.without_gpus() == _res(6000, 240, 0).with_disk_bytes(150))


def test_from_named_reads_names() raises:
    var counts = List[Tuple[String, UInt64]]()
    counts.append(Tuple[String, UInt64](String("cpu_millis"), UInt64(4000)))
    counts.append(Tuple[String, UInt64](String("memory_bytes"), UInt64(8)))
    counts.append(Tuple[String, UInt64](String("gpus"), UInt64(2)))
    var r = Resources.from_named(counts, Optional[String]("a100"))
    assert_equal(r.cpu_millis(), UInt64(4000))
    assert_equal(r.memory_bytes(), UInt64(8))
    assert_equal(r.gpus(), UInt64(2))
    assert_equal(r.gpu_class().value(), "a100")
    var cpu_only = Resources.from_named(_pair("cpu_millis", 5), None)
    assert_equal(cpu_only.memory_bytes(), UInt64(0))
    assert_equal(cpu_only.gpus(), UInt64(0))
    assert_true(
        _named_error("vms", 1, None) == TypeError.UnknownDimension(String("vms"))
    )
    assert_true(_named_error("gpus", 1, None) == TypeError.GpuClassMismatch())


def test_cpu_millis_is_set_by_its_builder_alone() raises:
    var built = _gpu(1, 2, 1, "a100").with_disk_bytes(9).with_cpu_millis(11_000)
    assert_equal(built.cpu_millis(), UInt64(11_000))
    assert_equal(built.memory_bytes(), UInt64(2))
    assert_equal(built.gpus(), UInt64(1))
    assert_equal(built.gpu_class().value(), "a100")
    assert_equal(built.disk_bytes(), UInt64(9))


def test_memory_bytes_is_set_by_its_builder_alone() raises:
    var built = _gpu(1, 2, 1, "a100").with_disk_bytes(9).with_memory_bytes(
        UInt64(1) << 30
    )
    assert_equal(built.memory_bytes(), UInt64(1) << 30)
    assert_equal(built.cpu_millis(), UInt64(1))
    assert_equal(built.gpus(), UInt64(1))
    assert_equal(built.gpu_class().value(), "a100")
    assert_equal(built.disk_bytes(), UInt64(9))


def test_disk_bytes_is_built_by_builder_and_from_named() raises:
    assert_equal(_res(1, 2, 0).disk_bytes(), UInt64(0))
    var built = _gpu(1, 2, 1, "a100").with_disk_bytes(9)
    assert_equal(built.cpu_millis(), UInt64(1))
    assert_equal(built.memory_bytes(), UInt64(2))
    assert_equal(built.gpus(), UInt64(1))
    assert_equal(built.disk_bytes(), UInt64(9))
    var named = Resources.from_named(_pair("disk_bytes", 7), None)
    assert_equal(named.cpu_millis(), UInt64(0))
    assert_equal(named.disk_bytes(), UInt64(7))


def test_fits_in_checks_each_dimension_and_class() raises:
    var host = _gpu(8000, 100, 4, "a100")
    assert_true(_gpu(8000, 100, 4, "a100").fits_in(host))
    assert_true(_res(0, 0, 0).fits_in(host))
    assert_false(_gpu(8001, 100, 4, "a100").fits_in(host))
    assert_false(_gpu(8000, 101, 4, "a100").fits_in(host))
    assert_false(_gpu(8000, 100, 5, "a100").fits_in(host))
    assert_false(_gpu(8000, 100, 1, "h100").fits_in(host))
    assert_false(_gpu(0, 0, 1, "a100").fits_in(_res(1, 1, 0)))


def test_fits_in_checks_disk() raises:
    var host = _res(8, 8, 0).with_disk_bytes(100)
    assert_true(_res(8, 8, 0).with_disk_bytes(100).fits_in(host))
    assert_false(_res(8, 8, 0).with_disk_bytes(101).fits_in(host))
    assert_true(_res(8, 8, 0).fits_in(_res(8, 8, 0)))
    assert_false(_res(0, 0, 0).with_disk_bytes(1).fits_in(_res(8, 8, 0)))


def test_checked_add_sums_disk_and_refuses_overflow() raises:
    var a = _res(1, 1, 0).with_disk_bytes(5)
    var b = _res(1, 1, 0).with_disk_bytes(6)
    assert_equal(a.checked_add(b).value().disk_bytes(), UInt64(11))
    var most = _res(0, 0, 0).with_disk_bytes(U64_MAX)
    assert_false(Bool(most.checked_add(_res(0, 0, 0).with_disk_bytes(1))))


def test_open_files_are_an_ask_that_no_shape_is_compared_on() raises:
    var asked = _res(1_000, UInt64(1) << 30, 0).with_open_files(16_384)
    assert_equal(asked.open_files(), UInt64(16_384))
    assert_equal(_res(1_000, UInt64(1) << 30, 0).open_files(), UInt64(0))
    var kept = (
        asked.copy().with_cpu_millis(2_000).with_memory_bytes(1).with_disk_bytes(3)
    )
    assert_equal(kept.open_files(), UInt64(16_384))
    assert_equal(asked.without_gpus().open_files(), UInt64(16_384))
    var host = _res(8_000, UInt64(8) << 30, 0)
    assert_true(asked.fits_in(host))
    assert_equal(asked.capped_by(host).open_files(), UInt64(0))
    var wider = _res(0, 0, 0).with_open_files(U64_MAX)
    assert_equal(asked.capped_by(wider).open_files(), UInt64(16_384))
    var more = _res(0, 0, 0).with_open_files(4)
    assert_equal(asked.checked_add(more).value().open_files(), UInt64(16_388))
    assert_false(Bool(wider.checked_add(more)))


def test_checked_add_sums_and_refuses_conflicts() raises:
    var a = _gpu(1, 2, 1, "a100")
    var b = _gpu(10, 20, 2, "a100")
    var sum = a.checked_add(b).value().copy()
    assert_equal(sum.cpu_millis(), UInt64(11))
    assert_equal(sum.memory_bytes(), UInt64(22))
    assert_equal(sum.gpus(), UInt64(3))
    var plain = _res(5, 5, 0)
    assert_equal(a.checked_add(plain).value().gpu_class().value(), "a100")
    assert_equal(plain.checked_add(a).value().gpu_class().value(), "a100")
    assert_false(Bool(plain.checked_add(plain).value().gpu_class()))
    assert_false(Bool(a.checked_add(_gpu(1, 1, 1, "h100"))))
    assert_false(Bool(_res(U64_MAX, 0, 0).checked_add(_res(1, 0, 0))))
    assert_false(Bool(_res(0, U64_MAX, 0).checked_add(_res(0, 1, 0))))
    var g = _gpu(0, 0, U64_MAX, "a100")
    assert_false(Bool(g.checked_add(_gpu(0, 0, 1, "a100"))))


def test_the_errors_write_their_messages() raises:
    assert_equal(
        String(TypeError.UnknownDimension(String("vms"))),
        'unknown resource dimension "vms"',
    )
    assert_equal(
        String(TypeError.GpuClassMismatch()),
        "a GPU class must be named exactly when gpus is above zero",
    )
    assert_true(TypeError.UnknownDimension(String("a")).is_unknown_dimension())
    assert_false(TypeError.UnknownDimension(String("a")).is_gpu_class_mismatch())
    assert_true(TypeError.GpuClassMismatch().is_gpu_class_mismatch())
    assert_false(TypeError.GpuClassMismatch().is_unknown_dimension())
    assert_false(
        TypeError.UnknownDimension(String("a"))
        == TypeError.UnknownDimension(String("b"))
    )
    assert_false(
        TypeError.UnknownDimension(String("a")) == TypeError.GpuClassMismatch()
    )


def test_the_dimensions_write_their_configuration_names() raises:
    assert_equal(String(Dim.CpuMillis), "cpu_millis")
    assert_equal(String(Dim.MemoryBytes), "memory_bytes")
    assert_equal(String(Dim.Gpus), "gpus")
    assert_equal(String(Dim.DiskBytes), "disk_bytes")
    assert_equal(Dim.from_name("gpus").name(), "gpus")
    assert_true(_dim_error("CPU_MILLIS") == TypeError.UnknownDimension(String("CPU_MILLIS")))
    assert_true(_dim_error("") == TypeError.UnknownDimension(String("")))


def test_the_dimensions_are_ordered_as_declared() raises:
    assert_true(Dim.CpuMillis < Dim.MemoryBytes)
    assert_true(Dim.MemoryBytes < Dim.Gpus)
    assert_true(Dim.Gpus < Dim.DiskBytes)
    assert_false(Dim.DiskBytes < Dim.CpuMillis)
    assert_false(Dim.Gpus == Dim.DiskBytes)


def test_dims_is_an_ordered_set() raises:
    var dims = Dims()
    assert_true(dims.is_empty())
    assert_equal(len(dims), 0)
    assert_true(dims.insert(Dim.DiskBytes))
    assert_true(dims.insert(Dim.CpuMillis))
    assert_false(dims.insert(Dim.DiskBytes))
    assert_false(dims.is_empty())
    assert_equal(len(dims), 2)
    assert_true(dims.contains(Dim.CpuMillis))
    assert_false(dims.contains(Dim.Gpus))
    var listed = dims.to_list()
    assert_equal(len(listed), 2)
    assert_true(listed[0] == Dim.CpuMillis)
    assert_true(listed[1] == Dim.DiskBytes)


def test_dims_grows_past_any_first_size_and_copies() raises:
    var dims = Dims()
    for d in _all_dims():
        assert_true(dims.insert(d))
    assert_equal(len(dims), 4)
    var copy = dims.copy()
    assert_true(copy == dims)
    assert_true(copy.insert(Dim.Gpus) == False)
    var listed = copy.to_list()
    assert_true(listed[0] == Dim.CpuMillis)
    assert_true(listed[1] == Dim.MemoryBytes)
    assert_true(listed[2] == Dim.Gpus)
    assert_true(listed[3] == Dim.DiskBytes)


def test_dims_equal_by_members_not_by_insertion_order() raises:
    var a = Dims()
    _ = a.insert(Dim.Gpus)
    _ = a.insert(Dim.CpuMillis)
    var b = Dims()
    _ = b.insert(Dim.CpuMillis)
    _ = b.insert(Dim.Gpus)
    assert_true(a == b)
    _ = b.insert(Dim.DiskBytes)
    assert_false(a == b)
    assert_false(a == Dims())
    assert_true(Dims() == Dims())
    var c = Dims()
    _ = c.insert(Dim.CpuMillis)
    _ = c.insert(Dim.DiskBytes)
    assert_false(a == c)


def test_a_vector_made_by_default_is_all_zero() raises:
    var r = Resources.default()
    assert_equal(r.cpu_millis(), UInt64(0))
    assert_equal(r.memory_bytes(), UInt64(0))
    assert_equal(r.gpus(), UInt64(0))
    assert_equal(r.disk_bytes(), UInt64(0))
    assert_equal(r.open_files(), UInt64(0))
    assert_false(Bool(r.gpu_class()))
    assert_true(r == _res(0, 0, 0))


def test_a_vector_equals_one_of_the_same_counts() raises:
    assert_true(_res(1, 2, 0) == _res(1, 2, 0))
    assert_false(_res(1, 2, 0) == _res(2, 2, 0))
    assert_false(_res(1, 2, 0) == _res(1, 3, 0))
    assert_false(_res(1, 2, 0) == _res(1, 2, 0).with_disk_bytes(1))
    assert_false(_res(1, 2, 0) == _res(1, 2, 0).with_open_files(1))
    assert_false(_gpu(1, 2, 1, "a") == _gpu(1, 2, 1, "b"))
    assert_false(_gpu(1, 2, 1, "a") == _gpu(1, 2, 2, "a"))


def test_the_memory_is_cut_to_a_percent_and_nothing_else() raises:
    var base = _gpu(1, 1000, 1, "a100").with_disk_bytes(9).with_open_files(300)
    var cut = base.with_memory_percent(MemoryPercent.new(90))
    assert_equal(cut.memory_bytes(), UInt64(900))
    assert_equal(cut.cpu_millis(), UInt64(1))
    assert_equal(cut.gpus(), UInt64(1))
    assert_equal(cut.gpu_class().value(), "a100")
    assert_equal(cut.disk_bytes(), UInt64(9))
    assert_equal(cut.open_files(), UInt64(300))
    assert_equal(base.memory_bytes(), UInt64(1000))
    assert_equal(
        _res(1, 99, 0).with_memory_percent(MemoryPercent.new(33)).memory_bytes(),
        UInt64(32),
    )
    assert_equal(
        base.with_memory_percent(MemoryPercent.FULL).memory_bytes(), UInt64(1000)
    )


def test_the_open_file_bounds_are_256_and_two_to_the_thirty() raises:
    assert_equal(MIN_OPEN_FILES, UInt64(256))
    assert_equal(MAX_OPEN_FILES, UInt64(1) << 30)


def test_a_cap_keeps_the_class_while_gpus_remain_and_caps_open_files() raises:
    var pool = _gpu(8, 8, 4, "a100").with_open_files(100)
    var capped = pool.capped_by(_gpu(8, 8, 1, "h100").with_open_files(40))
    assert_equal(capped.gpus(), UInt64(1))
    assert_equal(capped.gpu_class().value(), "a100")
    assert_equal(capped.open_files(), UInt64(40))
    var none_left = pool.capped_by(_res(8, 8, 0))
    assert_false(Bool(none_left.gpu_class()))
    var plain = _res(8, 8, 0).capped_by(_gpu(8, 8, 2, "h100"))
    assert_false(Bool(plain.gpu_class()))
    assert_equal(plain.gpus(), UInt64(0))


def test_a_vector_with_a_class_does_not_fit_a_host_with_none() raises:
    assert_false(_gpu(0, 0, 1, "a100").fits_in(_gpu(1, 1, 1, "h100")))
    assert_true(_gpu(0, 0, 1, "a100").fits_in(_gpu(1, 1, 3, "a100")))
    assert_true(_res(0, 0, 0).fits_in(_gpu(0, 0, 1, "a100")))


def test_each_count_refuses_its_own_overflow_and_the_rest_sum() raises:
    var a = _res(1, 2, 0).with_disk_bytes(3).with_open_files(4)
    var sum = a.checked_add(a)
    assert_equal(sum.value().cpu_millis(), UInt64(2))
    assert_equal(sum.value().memory_bytes(), UInt64(4))
    assert_equal(sum.value().disk_bytes(), UInt64(6))
    assert_equal(sum.value().open_files(), UInt64(8))
    assert_false(Bool(_res(0, 0, 0).with_open_files(U64_MAX).checked_add(
        _res(0, 0, 0).with_open_files(1)
    )))
    assert_false(Bool(_gpu(0, 0, 1, "a").checked_add(_gpu(0, 0, 1, "b"))))
    assert_false(Bool(_gpu(0, 0, 1, "b").checked_add(_gpu(0, 0, 1, "a"))))


def main() raises:
    test_dimension_names_round_trip_and_unknown_is_refused()
    test_gpu_class_must_match_gpu_count()
    test_a_cap_takes_the_smaller_count_on_each_dimension()
    test_without_gpus_keeps_every_other_dimension()
    test_from_named_reads_names()
    test_cpu_millis_is_set_by_its_builder_alone()
    test_memory_bytes_is_set_by_its_builder_alone()
    test_disk_bytes_is_built_by_builder_and_from_named()
    test_fits_in_checks_each_dimension_and_class()
    test_fits_in_checks_disk()
    test_checked_add_sums_disk_and_refuses_overflow()
    test_open_files_are_an_ask_that_no_shape_is_compared_on()
    test_checked_add_sums_and_refuses_conflicts()
    test_the_errors_write_their_messages()
    test_the_dimensions_write_their_configuration_names()
    test_the_dimensions_are_ordered_as_declared()
    test_dims_is_an_ordered_set()
    test_dims_grows_past_any_first_size_and_copies()
    test_dims_equal_by_members_not_by_insertion_order()
    test_a_vector_made_by_default_is_all_zero()
    test_a_vector_equals_one_of_the_same_counts()
    test_the_memory_is_cut_to_a_percent_and_nothing_else()
    test_the_open_file_bounds_are_256_and_two_to_the_thirty()
    test_a_cap_keeps_the_class_while_gpus_remain_and_caps_open_files()
    test_a_vector_with_a_class_does_not_fit_a_host_with_none()
    test_each_count_refuses_its_own_overflow_and_the_rest_sum()
    print("test_resources: PASS")
