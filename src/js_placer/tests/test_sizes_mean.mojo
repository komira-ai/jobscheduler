# =============================================================================
# test_sizes_mean.mojo: the flat figure of the mean memory charge: the mean of a
# class's last 32 peaks, else of its fallback class's, else of its client's, else
# the cold memory, with no margin; and the one bound it keeps, the most memory a
# host has.
#
# Ported from crates/js-sched-placer/src/sizes_mean_tests.rs.
#
# The Rust file adds `JobSizes::mean_memory_of(keys, day)` to the type for its tests:
# the figure of `mean_memory_under` under the bounds the history holds, nothing while
# no host's bounds are known. It is `mean_memory_of` below. A Rust `Duration` is a
# `UInt64` of nanoseconds (`SEC` is one second).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobRecord, JobSpec
from js_sched.ordered import OrderedMap
from js_sizing import Bounds, Day, GIB
from js_placer import ColdMemoryOn, ColdSize, JobSizes, observe, set_bounds
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_mean_on import mean_memory_under
from js_placer.testing import Tables
from js_placer.testing_curves import spec_falling_back
from js_placer.testing_sizes import booked, exited, needs, of_class, ran

comptime SEC: UInt64 = 1_000_000_000


def mean_memory_of(sizes: JobSizes, keys: MeanKeys, day: Day) -> Optional[UInt64]:
    """The flat figure on `day` of a job whose figure `keys` read, under the bounds the history
    holds (`mean_memory_under`); nothing while no host's bounds are known."""
    if not sizes.bounds:
        return Optional[UInt64]()
    return Optional[UInt64](mean_memory_under(sizes, keys, day, sizes.bounds.value()))


def _day() -> Day:
    """The day of every run and figure of these tests: the store's clock starts at 0."""
    return Day(0)


def _bounds(host_memory: UInt64) -> Bounds:
    """Bounds of hosts of `host_memory`: the server's cold memory, 1 GiB, is held at it."""
    return Bounds(4 * GIB, host_memory, 32_000)


def _sizes() -> JobSizes:
    """A history whose cold memory is 1 GiB, and 2 GiB for a job that names `macos`, under
    hosts of 64 GiB."""
    var cold = ColdSize(2_000, GIB)
    var entries = OrderedMap[String, UInt64]()
    entries.insert("macos", 2 * GIB)
    var sizes = JobSizes.with_cold(cold).with_cold_memory_on(ColdMemoryOn.new(entries^))
    set_bounds(sizes, Optional[Bounds](_bounds(64 * GIB)))
    return sizes^


def _teach(
    mut sizes: JobSizes, mut tables: Tables, id: String, var spec: JobSpec, peak: UInt64
) raises:
    """Teaches `sizes` a run of `spec` recorded as `id` that peaked at `peak`, booked well
    above it."""
    var wide = booked(2_000, 32 * GIB)
    var end = exited(0, peak, 10 * SEC)
    var job = ran(tables, id, Optional[String](), spec^, wide, end^)
    assert_true(observe(sizes, job, wide), id)


def _figure(
    sizes: JobSizes, mut tables: Tables, id: String, var spec: JobSpec
) raises -> Optional[UInt64]:
    """The flat figure of the queued job `id` of `spec` in `sizes`."""
    var job = tables.submit_with(id, spec^)
    var keys = mean_keys_of(job)
    return mean_memory_of(sizes, keys, _day())


def _is(found: Optional[UInt64], want: UInt64) -> Bool:
    """Whether `found` is `Some(want)`."""
    return Bool(found) and found.value() == want


# Asserts a class with samples of its own is charged their plain mean, with no margin: peaks of
# 1, 2 and 6 GiB give 3 GiB. Once the largest host has 2 GiB, the figure books the whole host,
# 2 GiB. Catches today's flat booking (the 95th percentile with the margin, 7.5 GiB) and a
# figure above every host.
def test_a_class_is_charged_the_mean_of_its_peaks_held_at_the_whole_host() raises:
    var sizes = _sizes()
    var tables = Tables()
    var peaks = List[UInt64]()
    peaks.append(GIB)
    peaks.append(2 * GIB)
    peaks.append(6 * GIB)
    for n in range(len(peaks)):
        _teach(sizes, tables, "own-" + String(n), of_class("own", needs(0, 0)), peaks[n])
    assert_true(
        _is(_figure(sizes, tables, "own-next", of_class("own", needs(0, 0))), 3 * GIB)
    )
    set_bounds(sizes, Optional[Bounds](_bounds(2 * GIB)))
    assert_true(
        _is(_figure(sizes, tables, "own-next-2", of_class("own", needs(0, 0))), 2 * GIB)
    )


# Asserts a class with no sample of its own takes its fallback class's mean, else its client's:
# runs of the class `other` falling back to `kind` peaked at 2 and 6 GiB, and a run of `third`
# at 10 GiB, all of one client. A job of `target`, which falls back to `kind`, is charged the
# kind's mean, 4 GiB; a job of `lonely`, which names no fallback, its client's, 6 GiB. Once the
# largest host has 4 GiB, neither mean is below it, and `target` is charged the cold memory,
# 1 GiB. Catches a stand-in charged its median with the margin, a stand-in's figure at or above
# every host taken, and the client's history read before the fallback's.
def test_a_class_with_no_sample_takes_its_fallback_s_mean_then_its_client_s() raises:
    var sizes = _sizes()
    var tables = Tables()
    var peaks = List[UInt64]()
    peaks.append(2 * GIB)
    peaks.append(6 * GIB)
    for n in range(len(peaks)):
        _teach(
            sizes,
            tables,
            "other-" + String(n),
            spec_falling_back("other", "kind"),
            peaks[n],
        )
    _teach(sizes, tables, "third-0", of_class("third", needs(0, 0)), 10 * GIB)
    assert_true(
        _is(
            _figure(sizes, tables, "target-next", spec_falling_back("target", "kind")),
            4 * GIB,
        )
    )
    assert_true(
        _is(_figure(sizes, tables, "lonely-next", of_class("lonely", needs(0, 0))), 6 * GIB)
    )
    set_bounds(sizes, Optional[Bounds](_bounds(4 * GIB)))
    assert_true(
        _is(
            _figure(
                sizes, tables, "target-next-2", spec_falling_back("target", "kind")
            ),
            GIB,
        )
    )


# Asserts a key never seen, with no fallback or client history, takes the cold memory: the
# server's 1 GiB, or the 2 GiB set for `macos` for a job that names it. Catches a figure other
# than the cold memory, and the operating system's cold memory left out.
def test_a_key_never_seen_takes_the_cold_memory_of_its_os_or_the_server_s() raises:
    var sizes = _sizes()
    var tables = Tables()
    assert_true(
        _is(_figure(sizes, tables, "fresh-next", of_class("fresh", needs(0, 0))), GIB)
    )
    var on_mac = of_class("fresh", needs(0, 0))
    on_mac.constraints.os = Optional[String]("macos")
    assert_true(_is(_figure(sizes, tables, "mac-next", on_mac^), 2 * GIB))


# Asserts there is no figure while no host's bounds are known: the caller charges the job's flat
# booking. Catches a figure read against bounds that do not exist.
def test_no_figure_while_no_host_is_known() raises:
    var tables = Tables()
    var sizes = JobSizes.new()
    assert_false(
        Bool(_figure(sizes, tables, "fresh-next", of_class("fresh", needs(0, 0))))
    )


def main() raises:
    test_a_class_is_charged_the_mean_of_its_peaks_held_at_the_whole_host()
    test_a_class_with_no_sample_takes_its_fallback_s_mean_then_its_client_s()
    test_a_key_never_seen_takes_the_cold_memory_of_its_os_or_the_server_s()
    test_no_figure_while_no_host_is_known()
    print("test_sizes_mean: PASS")
