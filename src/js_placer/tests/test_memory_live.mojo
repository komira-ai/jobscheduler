# =============================================================================
# test_memory_live.mojo: what a running job's report of the memory it holds now
# does to the memory sum under `--placement-curves on`: a live job is its class's
# curve from its own age, and a fresh report of its own holds its term at no less
# than the report until its curve ends (its predicted end), without lowering a
# curve that is above it and without being added to a curve that rises later; the
# host's reading is netted of what its jobs hold now (their reports where they have
# one), so a report below a job's curve leaves the host term with the rest of the
# reading and the sum above the reading. Every walk is a whole walk over open hosts
# at a farm time the test sets.
#
# The port of crates/js-sched-placer/src/memory_live_tests.rs. One class, `grows`,
# is taught 24 runs of 300 s, a point every 4 s: each holds 2 GiB for its first
# 128 s and 7.5 GiB from there to its end, and two of them (the oldest) also hold
# 39 GiB from their 8th second to their 24th. So its flat booking is 47 GiB, a new
# job is tested by 2 GiB at its first second and 7.5 GiB from 128 s to 300 s, and a
# job 200 s old is 7.5 GiB for its next 100 s, and nothing after. The host `a`
# books 226 GiB and its reading, heard 1 s before each walk, shows its seven
# running jobs holding 210 GiB.
#
# Differences from Rust:
#
#   - `Farm` is a struct whose `walk` answers a `_Walked`; a tuple argument is
#     separate arguments, in order.
#   - A beat's reports are an `OrderedMap[String, UInt64]` of `js_sched.ordered`.
#   - What the placer's engine holds of the reports is read as
#     `job@host=bytes` lines.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine, Settings
from js_placer.engine_memory import jobs_memory_heard, queued_memory
from js_placer.memory_charge import HostCharge
from js_placer.placer import SchedPlacer
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run_at, queued_of, run_booking
from js_placer.testing_memory import (
    MemoryRefusal,
    assert_list,
    assert_refusal,
    charged,
    hear,
    memory_of,
    memory_refusal,
    memory_refusal_at,
    naming,
    names_of,
    no_jobs,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sched.ordered import OrderedMap
from js_sizing import GIB, MIB

comptime NOW_MS: UInt64 = 5_000_000
"""The farm time of the walks, in milliseconds."""
comptime BIG: UInt64 = 1_024 * GIB
"""The memory the scheduler's hosts have: enough for every flat booking of the tests."""
comptime ROOM: UInt64 = 226 * GIB
"""The memory the room holds host `a` to: its schedulable memory."""
comptime FLAT: UInt64 = 47 * GIB
"""What a job of `grows` books flat."""
comptime MEAN: UInt64 = 7_680 * MIB
"""What `grows` charges a job 200 s old: the 7.5 GiB every run holds from there to its end."""
comptime LOW: UInt64 = 2 * GIB
"""What the curve of `grows` tests a new job by at its first second."""
comptime USED: UInt64 = 210 * GIB
"""What the host's reading shows in use."""
comptime LIVE = 7
"""How many jobs of `grows` run on `a`."""
comptime REST_MS: UInt64 = 100_000
"""How long a job of `grows` 200 s old is charged: to the end of its runs."""


def _grown(large: Bool) -> List[UInt32]:
    # The series of a run of `grows`, a point every 4 s over 300 s: 2 GiB to 128 s and 7.5 GiB after, with 39 GiB from its 8th second to its 24th when `large`.
    var points = List[UInt32]()
    for _ in range(32):
        points.append(2_048)
    for _ in range(43):
        points.append(7_680)
    if large:
        for i in range(2, 6):
            points[i] = 39_936
    return points^


def _job_id(n: Int) -> String:
    return "run-" + String(n)


struct _Walked(Movable):
    var placed: List[String]
    var refused: Optional[MemoryRefusal]
    var booked: List[UInt64]

    def __init__(out self, var placed: List[String], var refused: Optional[MemoryRefusal], var booked: List[UInt64]):
        self.placed = placed^
        self.refused = refused^
        self.booked = booked^


struct _Farm(Movable):
    # Host `a`, running `LIVE` jobs of `grows` `age_ms` old that book `FLAT`, heard 1 s before the walk to hold `USED`, with the engine and the class's model job.
    var engine: Engine
    var tables: Tables
    var booked: List[Tuple[String, Booked]]
    var model: JobRecord

    def __init__(out self, age_ms: Optional[UInt64]) raises:
        var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
        for n in range(24):
            var id = "grows-" + ("0" if n < 10 else "") + String(n)
            var job = memory_run_at(w.tables, id, "grows", 4, _grown(n < 2))
            assert_true(observe(w.engine.sizes, job, run_booking()), id)
        self.model = queued_of(w.tables, "model", "grows")
        self.booked = List[Tuple[String, Booked]]()
        for n in range(1, LIVE + 1):
            var on = running(w.engine, "a", _job_id(n), Optional[JobRecord](self.model.copy()), FLAT, age_ms)
            self.booked.append(Tuple[String, Booked](String("a"), on))
        hear(w.engine, "a", 1, USED, NOW_MS - 1_000)
        self.tables = Tables()
        self.engine = w^.split(self.tables)

    def report(mut self, on: String, numbers: List[Int], bytes: UInt64, at_ms: UInt64) raises:
        # The jobs `numbers` report holding `bytes` each, in a beat of `on` heard at `at_ms`.
        var memory = OrderedMap[String, UInt64]()
        for n in numbers:
            memory.insert(_job_id(n), bytes)
        jobs_memory_heard(self.engine, host(on), memory, at(at_ms))

    def walk_booking(mut self) raises -> _Walked:
        # Walks the queued job `eighth` of `grows` over `a` at `NOW_MS`: where it was placed, the `memory-curve` refusal of `a` the walk booked, and the memory each placement books.
        var queued = List[JobRecord]()
        queued.append(queued_of(self.tables, "eighth", "grows"))
        var open = open_of(offer_a(Optional[UInt64](ROOM)))
        var decided = walk(self.engine, queued, open, self.booked, NOW_MS)
        var refused = memory_refusal(self.engine, "a")
        var booked = List[UInt64]()
        for one in decided:
            booked.append(memory_of(one.booked))
        return _Walked(placed_on(decided), refused^, booked^)

    def charge_now(mut self) raises -> HostCharge:
        # `a`'s charge as a walk at `NOW_MS` that places nothing finds it.
        var open = open_of(offer_a(Optional[UInt64](ROOM)))
        var decided = walk(self.engine, no_jobs(), open, self.booked, NOW_MS)
        assert_equal(len(decided), 0)
        return charged(self.engine, "a")

    def charged_terms(mut self) raises -> List[UInt64]:
        # What each of `a`'s live jobs is charged now (its term at offset 0), in job order, as `charge_now` finds them.
        var held = self.charge_now()
        var out = List[UInt64]()
        for n in range(1, LIVE + 1):
            var term = held.job_at(JobId.parse(_job_id(n)), 0)
            if term:
                out.append(term.value())
        return out^

    def term(mut self, n: Int, offsets_ms: List[UInt64]) raises -> List[UInt64]:
        # What the job `n` is charged `offsets_ms` ahead, as `charge_now` finds it.
        var held = self.charge_now()
        var job = JobId.parse(_job_id(n))
        var out = List[UInt64]()
        for ms in offsets_ms:
            out.append(held.job_at(job, ms).value())
        return out^


def _all() -> List[Int]:
    var out = List[Int]()
    for n in range(1, LIVE + 1):
        out.append(n)
    return out^


def _repeat(value: UInt64, count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _joined(a: List[UInt64], b: List[UInt64]) -> List[UInt64]:
    var out = a.copy()
    for v in b:
        out.append(v)
    return out^


def _list(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v)
    return out^


def _assert_eighth_placed(walked: _Walked) raises:
    assert_equal(len(walked.placed), 1)
    assert_equal(walked.placed[0], "eighth@a")
    assert_true(not Bool(walked.refused))


def _eighth_refused(counted: UInt64) -> Optional[MemoryRefusal]:
    return Optional[MemoryRefusal](MemoryRefusal("eighth", counted, LOW, ROOM, 0, 0))


# Asserts the rig: with no job reporting what it holds, the seven live jobs 200 s old are charged
# 7.5 GiB each (what their class's runs hold from there to their end) for 100 s and nothing
# after; the reading's 210 GiB is netted of those terms (157.5 GiB beyond them, the host term), so
# the sum is 210 GiB at offset 0 and 52.5 GiB at 62 s, where the host term has faded; a new job of
# the class is tested by 2 GiB at its first second, the same until 128 s, 7.5 GiB from there to
# 300 s and nothing after; and an eighth is placed on `a` booking its 47 GiB flat. Catches a rig
# whose numbers are not the ones the other tests here reason from, and a curve that carries a
# margin or the largest of the ages a point covers.
def test_with_no_report_the_eighth_is_placed_beside_seven_charged_their_curve() raises:
    var farm = _Farm(Optional[UInt64](200_000))
    var held = farm.charge_now()
    assert_equal(held.total_at(0), USED)
    assert_equal(held.correction_at(0), Int64(USED - 7 * MEAN))
    assert_equal(held.total_at(62_000), 7 * MEAN)
    assert_equal(held.total_at(REST_MS - 1), 7 * MEAN)
    assert_equal(held.total_at(REST_MS), UInt64(0))
    assert_list(farm.charged_terms(), _repeat(MEAN, LIVE))
    var fresh = queued_memory(farm.engine, farm.model, FLAT, at(NOW_MS))
    assert_equal(fresh.value_at(0), LOW)
    assert_equal(fresh.value_at(127_999), LOW)
    assert_equal(fresh.value_at(128_000), MEAN)
    assert_equal(fresh.value_at(299_999), MEAN)
    assert_equal(fresh.value_at(300_000), UInt64(0))
    var walked = farm.walk_booking()
    _assert_eighth_placed(walked)
    assert_list(walked.booked, _list(FLAT))


# Asserts a report above the curve is held to the end of the curve: seven live jobs of `grows`
# 200 s old each report 30 GiB, far past the 7.5 GiB their class's runs held. Each term is 30 GiB
# at every offset before 100 s (0, 20 s, 62 s and 99.999 s) and nothing from 100 s, where the
# curve ends; the reading's 210 GiB leaves nothing for the host term, so the sum is 210 GiB at
# offset 0 and still 210 GiB at 62 s, with the reports' 157.5 GiB above the curves the correction
# there; and the eighth, 2 GiB beside the 210 GiB, is placed. Catches a report that fades away
# over 62 s, one that is held past the curve's end, and a reading netted of less than the jobs
# report.
def test_a_report_above_the_curve_is_held_to_the_end_of_the_curve() raises:
    var farm = _Farm(Optional[UInt64](200_000))
    farm.report("a", _all(), 30 * GIB, NOW_MS - 1_000)
    var offsets = _list(0, 20_000, 62_000, REST_MS - 1, REST_MS)
    var terms = _list(30 * GIB, 30 * GIB, 30 * GIB, 30 * GIB, 0)
    assert_list(farm.term(1, offsets), terms)
    var held = farm.charge_now()
    assert_equal(held.total_at(0), USED)
    assert_equal(held.correction_at(0), Int64(USED - 7 * MEAN))
    assert_equal(held.total_at(62_000), USED)
    assert_equal(held.correction_at(62_000), Int64(USED - 7 * MEAN))
    assert_equal(held.total_at(REST_MS), UInt64(0))
    _assert_eighth_placed(farm.walk_booking())


def _walked_with(used: UInt64) raises -> Tuple[UInt64, _Walked]:
    # A farm whose host is read again 0.5 s before the walk showing `used`: the sum's total at offset 0 and the walk.
    var farm = _Farm(Optional[UInt64](200_000))
    hear(farm.engine, "a", 2, used, NOW_MS - 500)
    var held = farm.charge_now()
    var walked = farm.walk_booking()
    return (held.total_at(0), walked^)


# Asserts the placement a host's reading without its reclaimable slab gives, the reading the
# agent sends since it stopped counting that slab as held: the seven jobs hold 202 GiB beside
# 23 GiB of reclaimable slab. Read with the slab, 225 GiB, the host's sum is 225 GiB at offset 0
# and the eighth, whose 2 GiB at its first second does not fit beside it, is refused as
# `memory-curve`, with 225 GiB counted, 2 GiB its own and the limit 226; read without it,
# 202 GiB, the sum is 202 GiB and the eighth, which fits in the 24 GiB between them, is placed
# there. Catches a host term that keeps a reading's old figure once a lower one is heard, so room
# the kernel takes back from the slab is never given out.
def test_a_reading_without_reclaimable_slab_places_the_job_that_fits_in_it() raises:
    var with_slab = _walked_with(225 * GIB)
    assert_equal(with_slab[0], 225 * GIB)
    assert_equal(len(with_slab[1].placed), 0)
    assert_refusal(with_slab[1].refused, _eighth_refused(225 * GIB))
    var without = _walked_with(202 * GIB)
    assert_equal(without[0], 202 * GIB)
    _assert_eighth_placed(without[1])


# Asserts a report below the curve leaves the job's term at the curve and the host term takes the
# rest: seven jobs that report 5 GiB each are charged their 7.5 GiB at every offset before 100 s
# and nothing from 100 s, and the host's reading of 210 GiB is netted of the 35 GiB they report,
# 175 GiB beyond them (the correction at offset 0), so the sum is 52.5 GiB of curves and the 175
# GiB at offset 0, 227.5 GiB, and the seven curves alone at 62 s, once the host term has faded; the
# eighth, 2 GiB beside 227.5 GiB, is refused as `memory-curve` at offset 0 with 227.5 GiB counted,
# 2 GiB its own and the limit 226. Catches a report that lowers a term below its curve, and a
# reading netted of the curves rather than of what the jobs report, which would count the 17.5 GiB
# the reports are below the curves as the jobs' and leave the sum at the reading.
def test_a_report_below_the_curve_leaves_the_job_s_term_and_the_host_term_takes_the_rest() raises:
    var farm = _Farm(Optional[UInt64](200_000))
    farm.report("a", _all(), 5 * GIB, NOW_MS - 1_000)
    var offsets = _list(0, 20_000, 62_000, REST_MS - 1, REST_MS)
    var terms = _list(MEAN, MEAN, MEAN, MEAN, 0)
    assert_list(farm.term(1, offsets), terms)
    var held = farm.charge_now()
    var beside = 7 * MEAN + 175 * GIB
    assert_equal(held.total_at(0), beside)
    assert_equal(held.correction_at(0), Int64(175 * GIB))
    assert_equal(held.total_at(62_000), 7 * MEAN)
    var walked = farm.walk_booking()
    assert_equal(len(walked.placed), 0)
    assert_refusal(walked.refused, _eighth_refused(beside))


# Asserts a job that named its memory is held at its report as any job: a job that named 3 GiB,
# 200 s old beside the seven, reports 5 GiB, so its term is 5 GiB at every offset, for its life
# (its flat booking is no curve that ends, and the report is the larger); the reading's 210 GiB is
# netted of its 5 GiB and 7.5 GiB each for the seven (no report): 152.5 GiB beyond them, so the sum
# is 210 GiB at offset 0 with a correction of 154.5 GiB (the host term and the 2 GiB the report is
# above its booking), and 5 GiB for good once the host term has faded and the seven have ended.
# Catches a report that does not reach a job with no class, which would leave the 2 GiB in the host
# term, a report that fades back to the booking, and a named memory that ends with a curve.
def test_a_named_job_s_report_holds_its_booking_up_for_life_and_is_netted_from_the_reading() raises:
    var farm = _Farm(Optional[UInt64](200_000))
    var named = running(farm.engine, "a", "run-8", Optional[JobRecord](), 3 * GIB, Optional[UInt64](200_000))
    farm.booked.append(Tuple[String, Booked](String("a"), named))
    var only = List[Int]()
    only.append(8)
    farm.report("a", only, 5 * GIB, NOW_MS - 1_000)
    var offsets = _list(0, 20_000, 62_000, UInt64(1) << 40)
    assert_list(farm.term(8, offsets), _repeat(5 * GIB, 4))
    var held = farm.charge_now()
    assert_equal(held.total_at(0), USED)
    assert_equal(held.correction_at(0), Int64(USED - 7 * MEAN - 3 * GIB))
    assert_equal(held.total_at(REST_MS), 5 * GIB)
    assert_equal(held.total_at(UInt64(1) << 40), 5 * GIB)


# Asserts what a `memory-curve` refusal says filled the sum when the jobs' reports and their
# curves set it: of the seven jobs of `grows` 200 s old, five report 5 GiB, `run-6` reports
# 30 GiB and `run-7` nothing, and the reading is 225 GiB. The reading less what the jobs it saw
# hold now (5 x 5, 30 and `run-7`'s 7.5 GiB: 62.5 GiB) is a host term of 162.5 GiB, and the jobs'
# terms are 5 x 7.5, 30 and 7.5 GiB (75 GiB), so the eighth is refused at offset 0 with 237.5 GiB
# counted, 2 GiB its own, 226 GiB the limit and the readings' correction in the sum there 185 GiB
# (the host term, and `run-6`'s 22.5 GiB above its curve; the five's reports are below theirs and
# lift nothing). Catches a refusal that does not name the offset or the correction a report set,
# and one that counts a report below a curve as lowering it.
def test_a_memory_curve_refusal_names_the_offset_and_the_correction_the_reports_set() raises:
    var farm = _Farm(Optional[UInt64](200_000))
    hear(farm.engine, "a", 2, 225 * GIB, NOW_MS - 500)
    var memory = OrderedMap[String, UInt64]()
    for n in range(1, 6):
        memory.insert(_job_id(n), 5 * GIB)
    memory.insert(_job_id(6), 30 * GIB)
    jobs_memory_heard(farm.engine, host("a"), memory, at(NOW_MS - 1_000))
    var queued = List[JobRecord]()
    queued.append(queued_of(farm.tables, "eighth", "grows"))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queued, open, farm.booked, NOW_MS)
    assert_equal(len(decided), 0)
    var refused = memory_refusal_at(farm.engine, "a")
    var expected = MemoryRefusal("eighth", 237 * GIB + GIB // 2, LOW, ROOM, 0, Int128(185 * GIB))
    assert_refusal(refused, Optional[MemoryRefusal](expected^))


def _fresh_case(on: String, heard_ms: UInt64, bytes: UInt64, per_job: UInt64, placed: Bool, total: UInt64) raises:
    # Seven jobs report `bytes` each in a beat of `on` heard at `heard_ms`: whether the eighth is placed, what each job is charged now and the sum's total at offset 0.
    var farm = _Farm(Optional[UInt64](200_000))
    farm.report(on, _all(), bytes, heard_ms)
    var walked = farm.walk_booking()
    var label = on + " " + String(heard_ms) + " " + String(bytes)
    if placed:
        _assert_eighth_placed(walked)
    else:
        assert_equal(len(walked.placed), 0, label)
    assert_list(farm.charged_terms(), _repeat(per_job, LIVE), label)
    assert_equal(farm.charge_now().total_at(0), total, label)


# Asserts a report counts only while it is at most 15 s old at the walk and came from the host the
# job runs on: seven jobs reporting 30 GiB each in a beat 15 s old are charged 30 GiB each, while
# the same reports 16 s old, and reports a beat of host `b` made for the jobs of `a`, leave them
# 7.5 GiB each; the sum is the reading's 210 GiB at offset 0 in each case. Seven jobs reporting
# 5 GiB each in a fresh beat are charged 7.5 GiB each still, but the host term keeps the 175 GiB the
# reports leave of the reading, so the sum is 227.5 GiB and the eighth is refused, while the
# same reports 16 s old leave the sum at 210 GiB and the eighth placed. Catches a job counted at a
# figure it may no longer hold, and a report of a job that moved counted where it no longer runs.
def test_only_a_fresh_report_from_the_jobs_host_counts() raises:
    _fresh_case("a", NOW_MS - 15_000, 30 * GIB, 30 * GIB, True, USED)
    _fresh_case("a", NOW_MS - 16_000, 30 * GIB, MEAN, True, USED)
    _fresh_case("b", NOW_MS - 1_000, 30 * GIB, MEAN, True, USED)
    _fresh_case("a", NOW_MS - 15_000, 5 * GIB, MEAN, False, 7 * MEAN + 175 * GIB)
    _fresh_case("a", NOW_MS - 16_000, 5 * GIB, MEAN, True, USED)
    _fresh_case("b", NOW_MS - 1_000, 5 * GIB, MEAN, True, USED)


# Asserts each beat of a host replaces what the earlier ones reported of its jobs: after the seven
# report 5 GiB (each still 7.5 GiB, the sum 227.5 GiB with the host term's 175 GiB), a beat of `a`
# that names none of them leaves them at their curves' 7.5 GiB and the sum at the reading's 210
# GiB, while a beat of another host leaves `a`'s reports as they were. A job id that does not parse
# is left out of a beat and the rest of it is kept: job 1's 30 GiB is its term, beside the other
# six's 7.5 GiB, and the reading's 210 GiB is netted of 30 GiB and 45 GiB, 135 GiB beyond them, so
# the sum is 210 GiB. Catches a report kept for a job its host no longer reports, and one host's
# beat wiping another's reports.
def test_each_beat_of_a_host_replaces_its_reports() raises:
    var farm = _Farm(Optional[UInt64](200_000))
    farm.report("a", _all(), 5 * GIB, NOW_MS - 2_000)
    farm.report("b", List[Int](), 0, NOW_MS - 1_500)
    var bad = OrderedMap[String, UInt64]()
    bad.insert("not a job id", GIB)
    jobs_memory_heard(farm.engine, host("b"), bad, at(NOW_MS - 1_200))
    assert_list(farm.charged_terms(), _repeat(MEAN, LIVE))
    assert_equal(farm.charge_now().total_at(0), 7 * MEAN + 175 * GIB)
    farm.report("a", List[Int](), 0, NOW_MS - 1_000)
    assert_list(farm.charged_terms(), _repeat(MEAN, LIVE))
    assert_equal(farm.charge_now().total_at(0), USED)
    var mixed = OrderedMap[String, UInt64]()
    mixed.insert("not a job id", GIB)
    mixed.insert(_job_id(1), 30 * GIB)
    jobs_memory_heard(farm.engine, host("a"), mixed, at(NOW_MS - 1_000))
    assert_list(farm.charged_terms(), _joined(_list(30 * GIB), _repeat(MEAN, 6)))
    assert_equal(farm.charge_now().total_at(0), USED)


# Asserts a report is kept only while its job is live: once the job's allocation leaves the
# engine's books, the next walk forgets its report, and a job placed under the same id later is
# charged its curve (7.5 GiB, not the 30 GiB it reported, at 62 s as now) until it reports.
# Catches reports kept for every job that ever ran, and a report that fades before the curve ends.
def test_a_report_leaves_with_its_job() raises:
    var farm = _Farm(Optional[UInt64](200_000))
    var one = List[Int]()
    one.append(1)
    farm.report("a", one, 30 * GIB, NOW_MS - 1_000)
    assert_list(farm.charged_terms(), _joined(_list(30 * GIB), _repeat(MEAN, 6)))
    assert_list(farm.term(1, _list(62_000)), _list(30 * GIB))
    var job = JobId.parse(_job_id(1))
    var held = farm.engine.book.live.remove(job).value().copy()
    _ = farm.charge_now()
    assert_true(not farm.engine.remaining.held_now.contains(job))
    farm.engine.book.live.insert(job^, held^)
    assert_list(farm.charged_terms(), _repeat(MEAN, LIVE))
    assert_list(farm.term(1, _list(62_000)), _list(MEAN))


def _placer_in(curves: Curves) -> SchedPlacer[ManualClock]:
    var settings = Settings()
    settings.curves = curves
    var clock = ManualClock()
    clock.advance_ns(NOW_MS * 1_000_000)
    return SchedPlacer[ManualClock](settings^, clock^)


def _told(placer: SchedPlacer[ManualClock]) -> List[String]:
    # What the placer's engine holds of the jobs' reports, as `job@host=bytes`, in job order.
    var `guard` = placer.engine()
    var out = List[String]()
    ref held = `guard`.cell[].engine.remaining.held_now
    for i in range(len(held)):
        var one = held.value_at(i)
        out.append(String(held.key_at(i).as_str()) + "@" + String(one.host.as_str()) + "=" + String(one.bytes))
    `guard`.release()
    return out^


# Asserts the placer hands the engine what the registry tells it of a beat's jobs, whether its
# engine is free or a pass holds it (then once the pass lets go), counts neither as a change a
# pass waits for, and that an engine that charges no curve (`--placement-curves off`) keeps
# nothing of it. Catches a report lost while a pass held the engine, every report waking a pass
# over the whole queue, and reports kept where nothing reads them.
def test_the_placer_hands_the_engine_its_jobs_reports() raises:
    var memory = OrderedMap[String, UInt64]()
    memory.insert(_job_id(1), 30 * GIB)
    var on = _placer_in(Curves.On)
    var before = on.engine_changes()
    on.jobs_memory(host("a"), memory)
    var first = _told(on)
    assert_equal(len(first), 1)
    assert_equal(first[0], "run-1@a=" + String(30 * GIB))
    var pass_ = on.engine()
    var other = OrderedMap[String, UInt64]()
    other.insert(_job_id(2), GIB)
    on.jobs_memory(host("b"), other)
    pass_.release()
    var both = _told(on)
    assert_equal(len(both), 2)
    assert_equal(both[0], "run-1@a=" + String(30 * GIB))
    assert_equal(both[1], "run-2@b=" + String(GIB))
    assert_equal(on.engine_changes(), before)
    var off = _placer_in(Curves.Off)
    off.jobs_memory(host("a"), memory)
    assert_equal(len(_told(off)), 0)


def main() raises:
    test_with_no_report_the_eighth_is_placed_beside_seven_charged_their_curve()
    test_a_report_above_the_curve_is_held_to_the_end_of_the_curve()
    test_a_reading_without_reclaimable_slab_places_the_job_that_fits_in_it()
    test_a_report_below_the_curve_leaves_the_job_s_term_and_the_host_term_takes_the_rest()
    test_a_named_job_s_report_holds_its_booking_up_for_life_and_is_netted_from_the_reading()
    test_a_memory_curve_refusal_names_the_offset_and_the_correction_the_reports_set()
    test_only_a_fresh_report_from_the_jobs_host_counts()
    test_each_beat_of_a_host_replaces_its_reports()
    test_a_report_leaves_with_its_job()
    test_the_placer_hands_the_engine_its_jobs_reports()
    print("test_memory_live: PASS")
