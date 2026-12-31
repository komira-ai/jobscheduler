# =============================================================================
# test_sizes_named.mojo: the class a client names in the job's own field
# (`JobSpec.history_key`): it is the class as sent, ahead of the `size-class`
# label, in the class's name, its history key and the placement log, and a label
# of the same text is the same class.
#
# Ported from crates/js-sched-placer/src/sizes_named_tests.rs.
#
# The two tests that went through a placer's pass are written over `sizes_pass`
# and `log_sized` (the placement log line is said by `log_sized` through a
# `PlaceLog.capturing()` the history holds, as the Rust test captured `tracing`
# lines; the pass itself is not run for it).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobRecord, JobSpec
from js_sizing import Bounds, GIB
from js_types import HistoryKey, Labels, SIZE_CLASS_LABEL, TextMap
from js_placer import JobSizes, PlaceLog, class_name, key_of, log_sized, set_bounds
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_sizes import (
    MODULE_COLD,
    allocation,
    booked,
    bounds,
    finish_at,
    needs,
    of_class,
    queued,
    sizes_pass,
)


def _target(length: Int, pad: String) -> String:
    """A build target's full name as Buck2 writes it with the kind of its step, padded to
    `length` bytes with `pad`."""
    var name = String("komira//")
    for _ in range(40):
        name += "src/"
    name += "json:json mojo_compile build "
    var padded = name.copy()
    for _ in range(length - name.byte_length()):
        padded += pad
    return padded^


def _named(class_: String) raises -> JobSpec:
    """The spec of a job that books nothing and names `class_` in its field."""
    var spec = spec_of(needs(0, 0), 600)
    spec.history_key = Optional[HistoryKey](HistoryKey.parse(class_))
    return spec^


def _module_sizes() raises -> JobSizes:
    """Sizes with the cold size of these tests, over the one host of 32 cores and 16 GiB."""
    var sizes = JobSizes.with_cold(MODULE_COLD)
    set_bounds(sizes, Optional[Bounds](bounds()))
    return sizes^


# Asserts that a 200-byte class is the class's name byte for byte, that the field wins over
# a label naming another class, that a label alone still names the class, and that two
# classes that differ only in their last byte are two keys. Catches a class lowered, cut or
# hashed into its name, the label read ahead of the field, and a key that keeps only part
# of a long class (as the 63-byte label cut did).
def test_the_field_is_the_class_as_sent_ahead_of_the_label() raises:
    var long = _target(200, "a")
    assert_equal(long.byte_length(), 200)
    var job = queued("field", _named(long))
    assert_equal(class_name(job), long)
    var both_spec = of_class("label-class", needs(0, 0))
    both_spec.history_key = Optional[HistoryKey](HistoryKey.parse(long))
    var both = queued("both", both_spec)
    assert_equal(class_name(both), long)
    assert_true(key_of(both) == key_of(job))
    var label = queued("label", of_class("label-class", needs(0, 0)))
    assert_equal(class_name(label), "label-class")
    assert_true(key_of(label) != key_of(job))
    var other = queued("other", _named(_target(200, "b")))
    assert_true(key_of(other) != key_of(job))


# Asserts that a field and a label that hold the same text are one class: the runs a job
# that named it in its label taught size a job that names it in the field, so a client that
# moves a short class from the label to the field keeps its history. Catches the field
# hashed into a key of its own, which would send every such class back to the cold size.
def test_a_field_and_a_label_of_the_same_text_share_one_history() raises:
    var tables = Tables()
    var sizes = _module_sizes()
    _ = tables.submit_with("by-label", of_class("compile", needs(0, 0)))
    assert_equal(len(sizes_pass(tables, sizes, at(0))), 1)
    finish_at(tables, "by-label", GIB)
    _ = tables.submit_with("by-field", _named("compile"))
    assert_equal(len(sizes_pass(tables, sizes, at(0))), 1)
    var step = UInt64(256) * 1024 * 1024
    var want = UInt64(6) * GIB // 5 + UInt64(128) * 1024 * 1024
    var learned = (want + step - 1) // step * step
    assert_true(allocation(tables, "by-field") == booked(3000, learned))


# Asserts that the placement of a job whose 200-byte class the history sized logs that class
# byte for byte after `class=`: the exact line, slashes, colon and spaces and all. Catches a
# log that names a cut, hashed or quoted class, so that nobody can read which target a
# booking belongs to.
def test_the_placement_log_names_a_200_byte_class_byte_for_byte() raises:
    var log = PlaceLog.capturing()
    var sizes = JobSizes.with_cold(MODULE_COLD).with_log(log.copy())
    set_bounds(sizes, Optional[Bounds](bounds()))
    var spaced = _target(200, " ")
    var class_ = String(spaced[byte=0:199]) + "x"
    var job = queued("long", _named(class_))
    log_sized(sizes, job, host("a"), at(0))
    var logged = List[String]()
    var taken = log.taken()
    for line in taken:
        if "a job the history sized was placed" in line:
            logged.append(line.copy())
    var expected = (
        String(" INFO a job the history sized was placed job=long host=a class=")
        + class_
        + String(" sized_from=\"cold\"")
    )
    assert_equal(len(logged), 1)
    assert_equal(logged[0], expected)


# Asserts that a job's labels other than `size-class` do not name its class when the field
# is empty and the label absent: the class is then the image and command's. Catches the
# field's absence read as an empty class every such job would share.
def test_no_field_and_no_label_leaves_the_class_to_the_image_and_command() raises:
    var spec = spec_of(needs(0, 0), 600)
    var labels = TextMap()
    _ = labels.insert("team", "infra")
    spec.labels = Labels.from_caller(labels)
    var job = queued("plain", spec)
    assert_true(class_name(job).startswith("run-"), class_name(job))
    assert_false(Bool(job.spec.labels.get(SIZE_CLASS_LABEL)))


def main() raises:
    test_the_field_is_the_class_as_sent_ahead_of_the_label()
    test_a_field_and_a_label_of_the_same_text_share_one_history()
    test_the_placement_log_names_a_200_byte_class_byte_for_byte()
    test_no_field_and_no_label_leaves_the_class_to_the_image_and_command()
    print("test_sizes_named: PASS")
