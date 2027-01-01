# =============================================================================
# test_refusal_book.mojo: the refusals a walk books, what a pass says of them
# and what it tells the metrics.
#
# Covers js_placer/refusal_book.mojo, the data of crates/js-sched-placer/src/refusals.rs.
#
# The port of the tests a_cpu_curve_refusal_is_spelled_in_millicores,
# a_cpu_curve_refusal_says_its_offset_and_correction_after_its_figures,
# a_pass_says_its_refusals_in_one_info_line_with_the_counts,
# dropped_refusals_are_announced_with_their_number and
# a_host_refused_for_want_of_swap_is_said_and_counted_as_memory_no_swap of
# crates/js-sched-placer/src/refusals_tests.rs: they need no engine, the book being
# the one the engine holds. The others of that file are in test_refusals.mojo and the tests of
# refusals_memory_tests.rs in test_refusals_memory.mojo.
#
# Differences from the Rust tests: a debug line carries its target
# (`js_placer::refusals: `) where the Rust subscriber is built without targets; the
# lines are read back from the `PlaceLog`, one per entry, without the newline.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_placer.log import PlaceLog
from js_placer.pass_sinks import PassMetrics
from js_placer.refusal_book import (
    Book,
    DownTally,
    DueKey,
    HostCounts,
    Latest,
    NoSwapTally,
    ReasonCount,
    Refused,
    Summary,
    Tally,
    TERMS_EVERY_MS,
    figures,
    joined,
    no_swap_detail,
    summary,
)
from js_placer.testing import at, host
from js_sched import CurveTerms, Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_sched.refusal import HostRefusal, Refusals
from js_types import HostId, JobId
from js_types.sched import WorkerId


@fieldwise_init
struct _Said(Copyable, Movable, Equatable):
    var host: HostId
    var reason: String

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.reason == other.reason


struct _Cell(Movable):
    var told: List[_Said]

    def __init__(out self):
        self.told = List[_Said]()


# What a pass told the metrics of the refusals.
struct _Told(PassMetrics, Copyable, Movable):
    var cell: ArcPointer[_Cell]

    def __init__(out self):
        self.cell = ArcPointer[_Cell](_Cell())

    def job_placed(self, waited_ns: UInt64):
        pass

    def store_write_failed(self):
        pass

    def refused(self, host: HostId, reason: String):
        self.cell[].told.append(_Said(host.copy(), reason))


def _refusal(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Refusal:
    return Refusal.of(kind, counted, new, limit)


def _with_terms(refusal: Refusal, offset_ms: UInt64, correction: Int128) -> Refusal:
    var out = refusal
    out.terms = Optional[CurveTerms](CurveTerms(offset_ms, correction))
    return out


# Behaviour: a refusal of the kind a caller reports for a worker whose CPU it judges (`cpu-curve`) is
# spelled in millicores as a CPU refusal is, with no reading note: the figures read
# `counted 9000m + new 2000m > limit 10000m` and nothing else.
def test_a_cpu_curve_refusal_is_spelled_in_millicores() raises:
    var refusal = _refusal(RefusalKind.CpuCurve, 9_000, 2_000, 10_000)
    assert_equal(figures(refusal), "counted 9000m + new 2000m > limit 10000m")


# Behaviour: a `cpu-curve` refusal that names the offset at which the sum was largest and the
# readings' correction in the sum there says them after its figures, the offset to the millisecond:
# `s=6.250s correction=+1500m`; a correction below 0 says its sign (`-400m`), one of 0 says `+0m`. A
# refusal of another kind that carried the terms says its own figures alone: `(measured 9500m)` for a
# measured `cpu` refusal. Catches terms printed before or among the figures, a missing unit, a sign
# dropped from a negative correction, a millisecond part dropped from the offset, and terms said on
# a kind they do not belong to.
def test_a_cpu_curve_refusal_says_its_offset_and_correction_after_its_figures() raises:
    var curve = _with_terms(_refusal(RefusalKind.CpuCurve, 9_000, 2_000, 10_000), 6_250, 1_500)
    assert_equal(figures(curve), "counted 9000m + new 2000m > limit 10000m s=6.250s correction=+1500m")
    var negative = _with_terms(curve, 6_250, -400)
    assert_equal(figures(negative), "counted 9000m + new 2000m > limit 10000m s=6.250s correction=-400m")
    var zero = _with_terms(curve, 6_250, 0)
    assert_equal(figures(zero), "counted 9000m + new 2000m > limit 10000m s=6.250s correction=+0m")
    var cpu = curve
    cpu.kind = RefusalKind.Cpu
    cpu.measured_cpu_millis = Optional[UInt64](9_500)
    assert_equal(figures(cpu), "counted 9000m + new 2000m > limit 10000m (measured 9500m)")
    var memory = _with_terms(
        _refusal(RefusalKind.MemoryCurve, UInt64(9) << 30, UInt64(2) << 30, UInt64(10) << 30), 6_250, -(Int128(3) << 30)
    )
    assert_equal(
        figures(memory),
        "counted 9216MiB + new 2048MiB > limit 10240MiB s=6.250s correction=-3072MiB",
    )


# Behaviour: the figures of each kind carry its unit and scale: MiB for the memory kinds, `cold` for the
# cold cap, ` files` for the open files; a CPU refusal with no reading says it was charged by its
# bookings; an offset under a second keeps its zero padding and a correction under one unit of its
# scale says `+0`. Catches a unit mixed up between kinds and an offset of 5 ms read as 0.5 s.
def test_the_figures_of_each_kind_carry_its_unit() raises:
    var predicted = _refusal(RefusalKind.PredictedMemory, UInt64(12) << 30, UInt64(8) << 30, UInt64(15) << 30)
    assert_equal(figures(predicted), "counted 12288MiB + new 8192MiB > limit 15360MiB")
    var booked = _refusal(RefusalKind.BookedMemory, 1 << 20, 1 << 20, 3 << 20)
    assert_equal(figures(booked), "counted 1MiB + new 1MiB > limit 3MiB")
    assert_equal(figures(_refusal(RefusalKind.ColdCap, 4, 1, 4)), "counted 4cold + new 1cold > limit 4cold")
    assert_equal(
        figures(_refusal(RefusalKind.BookedOpenFiles, 900, 200, 1_000)),
        "counted 900 files + new 200 files > limit 1000 files",
    )
    assert_equal(
        figures(_refusal(RefusalKind.Cpu, 8_000, 2_000, 8_800)),
        "counted 8000m + new 2000m > limit 8800m (no fresh load reading: charged by bookings)",
    )
    var brief = _with_terms(_refusal(RefusalKind.MemoryCurve, 1 << 20, 1 << 20, 1 << 20), 5, -1)
    assert_equal(figures(brief), "counted 1MiB + new 1MiB > limit 1MiB s=0.005s correction=+0MiB")
    var wide = _with_terms(_refusal(RefusalKind.CpuCurve, 1, 1, 1), 40_250, -6_000)
    assert_equal(figures(wide), "counted 1m + new 1m > limit 1m s=40.250s correction=-6000m")


# A tally of `count` refusals of `kind` whose latest was for job `j9` with the figures 8000 + 2000 > 8800.
def _latest(kind: RefusalKind, count: UInt64) raises -> Tally:
    return Tally(count, JobId.parse("j9"), _refusal(kind, 8_000, 2_000, 8_800))


# Behaviour: a pass says its refusals in one info line: the number of hosts that refused, the count of each
# reason over them by the reason's name, and each host's count of each reason in its debug line's order;
# nothing per host. Catches a pass that writes a line per host at info, which grows the log with the
# fleet on every pass.
def test_a_pass_says_its_refusals_in_one_info_line_with_the_counts() raises:
    var log = PlaceLog.capturing()
    var refused = Refused()
    var a = OrderedMap[RefusalKind, Tally]()
    a.insert(RefusalKind.BookedMemory, _latest(RefusalKind.BookedMemory, 1))
    a.insert(RefusalKind.Cpu, _latest(RefusalKind.Cpu, 2))
    var b = OrderedMap[RefusalKind, Tally]()
    b.insert(RefusalKind.Cpu, _latest(RefusalKind.Cpu, 1))
    refused.hosts.insert(host("a"), a^)
    refused.hosts.insert(host("b"), b^)
    var named = List[String]()
    named.append("tierstore")
    refused.down.insert(host("b"), DownTally(1, JobId.parse("j9"), named.copy()))
    refused.down.insert(host("c"), DownTally(3, JobId.parse("j9"), named.copy()))
    var told = _Told()
    refused.announce(log, told)
    var lines = log.taken()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        " INFO queued jobs were refused in this pass hosts=3 reasons=booked-memory x1, cpu x3, provider-down x4"
        " refusals=a: cpu x2, booked-memory x1; b: cpu x1, provider-down x1; c: provider-down x3",
    )
    assert_equal(len(told.cell[].told), 8)


# Behaviour: refusals the scheduler's buffer could not keep are said once in a warning that gives their
# number, and a pass that saw none says nothing.
def test_dropped_refusals_are_announced_with_their_number() raises:
    var log = PlaceLog.capturing()
    var told = _Told()
    Refused().announce(log, told)
    assert_equal(len(log.taken()), 0)
    var dropped = Refused()
    dropped.dropped = 7
    assert_false(dropped.is_empty())
    dropped.announce(log, told)
    var lines = log.taken()
    assert_equal(len(lines), 1)
    assert_true(lines[0].startswith(" WARN "))
    assert_true("dropped=7" in lines[0])
    assert_equal(len(told.cell[].told), 0)


# Behaviour: a host refused two queued jobs because its agent reported no swap behind its jobs' memory
# charge (`book_no_swap`, called as the walk does) is a refusal in the book (`is_empty` is false) with
# its count, latest job and the swap facts it stated, and the pass says it as it says a provider down:
# one debug line per refusal (`reason="memory-no-swap"` and the detail), one debug line for the host
# (`memory-no-swap x2 (latest job j2: ...)`), one info line for the pass (`refusals=a: memory-no-swap
# x2`), and tells the metrics the refusal by host and reason once for each of the two. Catches a host
# kept off every job for want of swap with nothing in the book or the logs that says so, and a count or a
# latest job that is not the book's.
def test_a_host_refused_for_want_of_swap_is_said_and_counted_as_memory_no_swap() raises:
    var log = PlaceLog.capturing_debug_targets()
    var book = Book()
    var facts = "swap-bytes=0 zswap=none compressor=none"
    book.book_no_swap(log, JobId.parse("j1"), host("a"), facts)
    book.book_no_swap(log, JobId.parse("j2"), host("a"), facts)
    var refused = book.take(at(0))
    assert_false(refused.is_empty())
    var latest = NoSwapTally(2, JobId.parse("j2"), facts)
    assert_true(refused.no_swap_of(host("a")).value() == latest)
    assert_false(Bool(refused.no_swap_of(host("b"))))
    assert_true(book.take(at(0)).is_empty())
    var told = _Told()
    refused.announce(log, told)
    var lines = log.taken()
    var detail = (
        "not schedulable for memory: its agent reported no swap to take what its jobs hold beyond their charge"
        " (swap-bytes=0 zswap=none compressor=none)"
    )
    assert_equal(detail, no_swap_detail(facts))
    var target = "js_placer::refusals: "
    var each = "a host refused a queued job job="
    assert_equal(len(lines), 4)
    assert_equal(lines[0], "DEBUG " + target + each + 'j1 host=a reason="memory-no-swap" detail=' + detail)
    assert_equal(lines[1], "DEBUG " + target + each + 'j2 host=a reason="memory-no-swap" detail=' + detail)
    assert_equal(
        lines[2],
        "DEBUG " + target + "a host refused queued jobs in this pass host=a refusals=memory-no-swap x2 (latest job j2: "
        + detail + ")",
    )
    assert_equal(
        lines[3],
        " INFO " + target + "queued jobs were refused in this pass hosts=1 reasons=memory-no-swap x2"
        " refusals=a: memory-no-swap x2",
    )
    assert_equal(len(told.cell[].told), 2)
    assert_true(told.cell[].told[0] == _Said(host("a"), "memory-no-swap"))
    assert_true(told.cell[].told[1] == _Said(host("a"), "memory-no-swap"))


# Behaviour: a host refused for a mount provider down there that a job names is booked as
# `provider-down`: one debug line for the refusal naming the providers down, one for the host with its
# count and the latest job's providers, an info line for the pass, and the metrics told once for each
# refusal; a second refusal counts and keeps the latest job and providers. Catches a count that
# restarts and a latest job that is the first.
def test_a_host_with_a_provider_down_is_said_and_counted_as_provider_down() raises:
    var log = PlaceLog.capturing_debug_targets()
    var book = Book()
    var first = List[String]()
    first.append("tierstore")
    book.book_provider_down(log, JobId.parse("j1"), host("a"), first^)
    var second = List[String]()
    second.append("cache")
    second.append("tierstore")
    book.book_provider_down(log, JobId.parse("j2"), host("a"), second^)
    var refused = book.take(at(0))
    assert_false(refused.is_empty())
    var down = refused.down.get(host("a")).value().copy()
    assert_equal(down.count, UInt64(2))
    assert_equal(down.job, JobId.parse("j2"))
    assert_equal(joined(down.named), "cache, tierstore")
    var told = _Told()
    refused.announce(log, told)
    var lines = log.taken()
    var target = "js_placer::refusals: "
    assert_equal(len(lines), 4)
    assert_equal(
        lines[0],
        "DEBUG " + target + 'a host refused a queued job job=j1 host=a reason="provider-down" detail=tierstore down on the host',
    )
    assert_equal(
        lines[2],
        "DEBUG " + target + "a host refused queued jobs in this pass host=a refusals=provider-down x2 (latest job j2:"
        " cache, tierstore down on the host)",
    )
    assert_equal(
        lines[3],
        " INFO " + target + "queued jobs were refused in this pass hosts=1 reasons=provider-down x2"
        " refusals=a: provider-down x2",
    )
    assert_equal(len(told.cell[].told), 2)
    assert_true(told.cell[].told[0] == _Said(host("a"), "provider-down"))


# Behaviour: the refusals the scheduler took are booked per worker and kind with their count, the job
# and the figures of the latest; the kinds booked are answered in order; the dropped ones are added;
# a pass that takes the book empties it; and a worker whose name is no host is left out of what the
# pass takes. Catches a latest that is the first, a count that restarts, a book that is not emptied and a
# dropped count lost.
def test_the_refusals_taken_are_booked_per_host_and_kind() raises:
    var log = PlaceLog.capturing_debug_targets()
    var book = Book()
    var taken = Refusals()
    taken.dropped = 3
    taken.kept.append(HostRefusal(WorkerId.new("a"), _refusal(RefusalKind.Cpu, 8_000, 2_000, 8_800)))
    taken.kept.append(HostRefusal(WorkerId.new("a"), _refusal(RefusalKind.PredictedMemory, 1, 2, 3)))
    taken.kept.append(HostRefusal(WorkerId.new(""), _refusal(RefusalKind.Cpu, 1, 1, 1)))
    var kinds = book.book_refusals(log, JobId.parse("j1"), taken)
    assert_equal(len(kinds), 3)
    assert_true(kinds[0].worker == WorkerId.new("a") and kinds[0].kind == RefusalKind.Cpu)
    assert_true(kinds[1].kind == RefusalKind.PredictedMemory)
    var again = Refusals()
    again.dropped = 4
    again.kept.append(HostRefusal(WorkerId.new("a"), _refusal(RefusalKind.Cpu, 9_000, 2_000, 8_800)))
    _ = book.book_refusals(log, JobId.parse("j2"), again)
    var refused = book.take(at(0))
    assert_equal(refused.count(host("a"), RefusalKind.Cpu), UInt64(2))
    assert_equal(refused.count(host("a"), RefusalKind.PredictedMemory), UInt64(1))
    assert_equal(refused.count(host("a"), RefusalKind.BookedMemory), UInt64(0))
    assert_equal(refused.count(host("b"), RefusalKind.Cpu), UInt64(0))
    var latest = refused.latest(host("a"), RefusalKind.Cpu).value().copy()
    assert_equal(latest.job, JobId.parse("j2"))
    assert_equal(latest.refusal.counted, UInt64(9_000))
    assert_false(Bool(refused.latest(host("a"), RefusalKind.ColdCap)))
    assert_false(Bool(refused.latest(host("b"), RefusalKind.Cpu)))
    assert_equal(refused.dropped, UInt64(7))
    assert_equal(len(refused.hosts), 1)
    assert_true(book.take(at(0)).is_empty())
    var lines = log.taken()
    assert_equal(len(lines), 4)
    assert_equal(
        lines[0],
        "DEBUG js_placer::refusals: a host refused a queued job job=j1 host=a reason=\"cpu\" detail=counted 8000m +"
        " new 2000m > limit 8800m (no fresh load reading: charged by bookings)",
    )


# Behaviour: a host refused as `memory-curve` or `cpu-curve` has its figures due at once, again only a
# minute of farm time after they were said, and at its first refusal again once it was forgotten; each
# host and each of the two kinds keep their own minute. Catches figures said at every pass, said never
# again, and one host's minute spent by another.
def test_a_hosts_terms_are_due_again_only_a_minute_later() raises:
    var log = PlaceLog.capturing_debug_targets()
    var book = Book()
    var memory = _with_terms(_refusal(RefusalKind.MemoryCurve, 30 << 20, 4 << 20, 32 << 20), 12_500, -(2 << 20))
    var cpu = _with_terms(_refusal(RefusalKind.CpuCurve, 84_000, 12_000, 88_000), 40_250, -6_000)
    book.book_refusal(log, JobId.parse("j1"), WorkerId.new("a"), memory)
    var first = book.take(at(1_000))
    assert_equal(len(first.due), 1)
    assert_true(first.due[0] == DueKey(host("a"), RefusalKind.MemoryCurve))
    book.book_refusal(log, JobId.parse("j2"), WorkerId.new("a"), memory)
    assert_equal(len(book.take(at(1_000 + TERMS_EVERY_MS - 1)).due), 0)
    book.book_refusal(log, JobId.parse("j3"), WorkerId.new("a"), memory)
    var third = book.take(at(1_000 + TERMS_EVERY_MS))
    assert_equal(len(third.due), 1)
    book.book_refusal(log, JobId.parse("j4"), WorkerId.new("a"), cpu)
    var each = book.take(at(1_000 + TERMS_EVERY_MS + 1))
    assert_equal(len(each.due), 1)
    assert_true(each.due[0] == DueKey(host("a"), RefusalKind.CpuCurve))
    book.book_refusal(log, JobId.parse("j5"), WorkerId.new("b"), memory)
    var other = book.take(at(1_000 + TERMS_EVERY_MS + 2))
    assert_equal(len(other.due), 1)
    assert_true(other.due[0] == DueKey(host("b"), RefusalKind.MemoryCurve))
    book.book_refusal(log, JobId.parse("j6"), WorkerId.new("a"), memory)
    assert_equal(len(book.take(at(1_000 + TERMS_EVERY_MS + 3)).due), 0)
    book.forget_terms_said(WorkerId.new("a"))
    book.book_refusal(log, JobId.parse("j7"), WorkerId.new("a"), memory)
    assert_equal(len(book.take(at(1_000 + TERMS_EVERY_MS + 4)).due), 1)
    book.book_refusal(log, JobId.parse("j8"), WorkerId.new("a"), _refusal(RefusalKind.Cpu, 1, 1, 1))
    assert_equal(len(book.take(at(1_000 + 10 * TERMS_EVERY_MS)).due), 0)


# Behaviour: the pass says at info, for a host whose figures are due, how many jobs it refused as that
# kind and the latest one's figures, in full, one line per host and kind, and nothing for a host
# that is not due or whose due kind it did not refuse. Catches figures left at debug, which the server does
# not log, and a line for a kind the host was not refused.
def test_the_pass_says_the_figures_of_a_host_due_at_info() raises:
    var log = PlaceLog.capturing_targets()
    var book = Book()
    var memory = _with_terms(_refusal(RefusalKind.MemoryCurve, 30720 << 20, 4096 << 20, 32768 << 20), 12_500, -(2048 << 20))
    var cpu = _with_terms(_refusal(RefusalKind.CpuCurve, 84_000, 12_000, 88_000), 40_250, -6_000)
    book.book_refusal(log, JobId.parse("j1"), WorkerId.new("a"), memory)
    book.book_refusal(log, JobId.parse("j2"), WorkerId.new("a"), memory)
    book.book_refusal(log, JobId.parse("j3"), WorkerId.new("b"), cpu)
    var refused = book.take(at(0))
    var told = _Told()
    refused.announce(log, told)
    var lines = log.taken()
    var target = "js_placer::refusals: "
    assert_equal(len(lines), 3)
    assert_equal(
        lines[0],
        " INFO " + target + "a host refused queued jobs as memory-curve; what filled its memory sum host=a refused=2"
        " job=j2 detail=counted 30720MiB + new 4096MiB > limit 32768MiB s=12.500s correction=-2048MiB",
    )
    assert_equal(
        lines[1],
        " INFO " + target + "a host refused queued jobs as cpu-curve; what filled its CPU sum host=b refused=1 job=j3"
        " detail=counted 84000m + new 12000m > limit 88000m s=40.250s correction=-6000m",
    )
    assert_true(lines[2].startswith(" INFO " + target + "queued jobs were refused in this pass hosts=2"))
    var quiet = Refused()
    var kinds = OrderedMap[RefusalKind, Tally]()
    kinds.insert(RefusalKind.MemoryCurve, Tally(1, JobId.parse("j1"), memory))
    quiet.hosts.insert(host("a"), kinds^)
    quiet.announce_terms(log)
    assert_equal(len(log.taken()), 0)
    quiet.due.append(DueKey(host("a"), RefusalKind.CpuCurve))
    quiet.announce_terms(log)
    assert_equal(len(log.taken()), 0)


# Behaviour: the summary of a pass is nothing for no host; otherwise the number of hosts, each reason's
# total in name order and each host's counts in the order given. Catches a total that is not summed
# over hosts and reasons that are not in name order.
def test_the_summary_of_a_pass_counts_hosts_and_reasons() raises:
    assert_false(Bool(summary(List[HostCounts]())))
    var counts = List[HostCounts]()
    var a = List[ReasonCount]()
    a.append(ReasonCount("cpu", 2))
    a.append(ReasonCount("booked-memory", 1))
    counts.append(HostCounts(host("a"), a^))
    var b = List[ReasonCount]()
    b.append(ReasonCount("cpu", 1))
    counts.append(HostCounts(host("b"), b^))
    var said = summary(counts).value().copy()
    assert_equal(said.hosts, 2)
    assert_equal(said.reasons, "booked-memory x1, cpu x3")
    assert_equal(said.refusals, "a: cpu x2, booked-memory x1; b: cpu x1")
    assert_true(said == Summary(2, "booked-memory x1, cpu x3", "a: cpu x2, booked-memory x1; b: cpu x1"))


# Behaviour: two takes are equal only when every part agrees. Catches a comparison that ignores a part.
def test_two_takes_are_equal_only_when_every_part_agrees() raises:
    var a = Refused()
    var b = Refused()
    assert_true(a == b)
    a.dropped = 1
    assert_true(a != b)
    b.dropped = 1
    assert_true(a == b)
    var named = List[String]()
    named.append("x")
    a.down.insert(host("a"), DownTally(1, JobId.parse("j"), named.copy()))
    assert_true(a != b)
    b.down.insert(host("a"), DownTally(1, JobId.parse("j"), named.copy()))
    assert_true(a == b)
    a.no_swap.insert(host("a"), NoSwapTally(1, JobId.parse("j"), "f"))
    assert_true(a != b)
    b.no_swap.insert(host("a"), NoSwapTally(1, JobId.parse("j"), "g"))
    assert_true(a != b)
    var kinds = OrderedMap[RefusalKind, Tally]()
    kinds.insert(RefusalKind.Cpu, _latest(RefusalKind.Cpu, 1))
    a.hosts.insert(host("a"), kinds.copy())
    assert_true(a != b)
    b.hosts.insert(host("a"), kinds^)
    b.no_swap.insert(host("a"), NoSwapTally(1, JobId.parse("j"), "f"))
    assert_true(a == b)
    a.due.append(DueKey(host("a"), RefusalKind.CpuCurve))
    assert_true(a != b)


def main() raises:
    test_a_cpu_curve_refusal_is_spelled_in_millicores()
    test_a_cpu_curve_refusal_says_its_offset_and_correction_after_its_figures()
    test_the_figures_of_each_kind_carry_its_unit()
    test_a_pass_says_its_refusals_in_one_info_line_with_the_counts()
    test_dropped_refusals_are_announced_with_their_number()
    test_a_host_refused_for_want_of_swap_is_said_and_counted_as_memory_no_swap()
    test_a_host_with_a_provider_down_is_said_and_counted_as_provider_down()
    test_the_refusals_taken_are_booked_per_host_and_kind()
    test_a_hosts_terms_are_due_again_only_a_minute_later()
    test_the_pass_says_the_figures_of_a_host_due_at_info()
    test_the_summary_of_a_pass_counts_hosts_and_reasons()
    test_two_takes_are_equal_only_when_every_part_agrees()
    print("test_refusal_book: PASS")
