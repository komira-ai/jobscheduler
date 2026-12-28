# =============================================================================
# test_class.mojo: `Admission`, `ResourceClass` and `ClassError`, how a kind
# of lease is admitted and what a request of it must hold.
#
# The ported cases of `gpu_host_needs_a_gpu`, `whole_node_takes_any_gpu_count`
# and `only_whole_modes_book_a_whole_host` (crates/js-types/src/class.rs),
# with the message of the error, the boundary of the GPU minimum, a class
# built by `new`, and the comparison of two admissions.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    Admission,
    ClassError,
    ClassId,
    Dim,
    Dims,
    Resources,
    ResourceClass,
)


def _wanted(gpus: UInt64) raises -> Resources:
    if gpus == 0:
        return Resources.new(1, 1, 0, None)
    return Resources.new(1, 1, gpus, Optional[String]("a100"))


def _check_error(cls: ResourceClass, wanted: Resources) raises -> ClassError:
    """The error `cls.check(wanted)` raises; `TooFewGpus` of an empty id
    when the request is accepted."""
    try:
        cls.check(wanted)
    except e:
        return e.copy()
    return ClassError.TooFewGpus(ClassId.new("accepted"), 0, 0)


def test_gpu_host_needs_a_gpu() raises:
    var cls = ResourceClass.gpu_host()
    assert_equal(cls.id().as_str(), "gpu-host")
    assert_true(cls.admission() == Admission.BookAll())
    assert_equal(cls.min_gpus(), UInt64(1))
    cls.check(_wanted(1))
    var err = _check_error(cls, _wanted(0))
    assert_equal(
        String(err), "class gpu-host needs at least 1 gpus, request has 0"
    )


def test_whole_node_takes_any_gpu_count() raises:
    var cls = ResourceClass.whole_node()
    assert_equal(cls.id().as_str(), "whole-node")
    assert_true(cls.admission() == Admission.Whole())
    assert_equal(cls.min_gpus(), UInt64(0))
    cls.check(_wanted(0))


def test_only_whole_modes_book_a_whole_host() raises:
    assert_true(Admission.BookAll().books_whole_host())
    assert_true(Admission.Whole().books_whole_host())
    assert_false(Admission.Book(Dims()).books_whole_host())


def test_a_book_admission_with_dimensions_does_not_book_a_whole_host() raises:
    var dims = Dims()
    _ = dims.insert(Dim.CpuMillis)
    _ = dims.insert(Dim.MemoryBytes)
    assert_false(Admission.Book(dims^).books_whole_host())


def test_each_admission_is_only_itself() raises:
    var dims = Dims()
    _ = dims.insert(Dim.Gpus)
    assert_true(Admission.Book(Dims()).is_book())
    assert_false(Admission.Book(Dims()).is_book_all())
    assert_false(Admission.Book(Dims()).is_whole())
    assert_true(Admission.BookAll().is_book_all())
    assert_false(Admission.BookAll().is_book())
    assert_false(Admission.BookAll().is_whole())
    assert_true(Admission.Whole().is_whole())
    assert_false(Admission.Whole().is_book())
    assert_false(Admission.Whole().is_book_all())
    assert_true(Admission.Book(Dims()) == Admission.Book(Dims()))
    assert_true(Admission.Book(dims.copy()) == Admission.Book(dims.copy()))
    assert_false(Admission.Book(dims.copy()) == Admission.Book(Dims()))
    assert_false(Admission.Book(Dims()) == Admission.BookAll())
    assert_false(Admission.BookAll() == Admission.Whole())
    assert_false(Admission.Whole() == Admission.Book(Dims()))
    assert_true(Admission.BookAll() == Admission.BookAll())
    assert_true(Admission.Whole() == Admission.Whole())


def test_a_class_is_what_it_was_built_with() raises:
    var dims = Dims()
    _ = dims.insert(Dim.CpuMillis)
    var cls = ResourceClass.new(
        ClassId.new("small"), Admission.Book(dims.copy()), 2
    )
    assert_equal(cls.id().as_str(), "small")
    assert_true(cls.admission() == Admission.Book(dims.copy()))
    assert_equal(cls.min_gpus(), UInt64(2))
    assert_true(
        cls == ResourceClass.new(ClassId.new("small"), Admission.Book(dims.copy()), 2)
    )
    assert_false(
        cls == ResourceClass.new(ClassId.new("large"), Admission.Book(dims.copy()), 2)
    )
    assert_false(
        cls == ResourceClass.new(ClassId.new("small"), Admission.BookAll(), 2)
    )
    assert_false(
        cls == ResourceClass.new(ClassId.new("small"), Admission.Book(dims.copy()), 3)
    )


def test_the_minimum_is_met_at_it_and_missed_one_below() raises:
    var cls = ResourceClass.new(ClassId.new("pair"), Admission.BookAll(), 2)
    cls.check(_wanted(2))
    cls.check(_wanted(3))
    var err = _check_error(cls, _wanted(1))
    assert_true(err.is_too_few_gpus())
    assert_equal(
        String(err), "class pair needs at least 2 gpus, request has 1"
    )
    assert_true(
        err == ClassError.TooFewGpus(ClassId.new("pair"), 2, 1)
    )
    assert_false(
        err == ClassError.TooFewGpus(ClassId.new("pair"), 2, 0)
    )
    assert_false(
        err == ClassError.TooFewGpus(ClassId.new("pair"), 3, 1)
    )
    assert_false(
        err == ClassError.TooFewGpus(ClassId.new("other"), 2, 1)
    )


def test_a_class_with_no_minimum_accepts_every_request() raises:
    var cls = ResourceClass.new(ClassId.new("any"), Admission.Whole(), 0)
    cls.check(_wanted(0))
    cls.check(_wanted(8))


def main() raises:
    test_gpu_host_needs_a_gpu()
    test_whole_node_takes_any_gpu_count()
    test_only_whole_modes_book_a_whole_host()
    test_a_book_admission_with_dimensions_does_not_book_a_whole_host()
    test_each_admission_is_only_itself()
    test_a_class_is_what_it_was_built_with()
    test_the_minimum_is_met_at_it_and_missed_one_below()
    test_a_class_with_no_minimum_accepts_every_request()
    print("test_class: PASS")
