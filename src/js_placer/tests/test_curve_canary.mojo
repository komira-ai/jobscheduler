# =============================================================================
# test_curve_canary.mojo: where a job of a curve class goes when the curve hosts
# are a canary (`server.curve_hosts` names some hosts, not all): to a curve host
# its curve fits, before any other host, and to the other hosts only when none of
# those takes it. Hosts of 88 cores (96 800 m under the default slack), with the
# classes `early` and `late` of the curve room's tests: 22 cores from their 20th
# and 60th second, a quarter core otherwise, 1000 m flat.
#
# The port of crates/js-sched-placer/src/curve_canary_tests.rs: the tests
# a_job_whose_curve_fits_the_curve_host_is_placed_there_though_a_plain_host_is_less_full,
# a_job_whose_curve_fits_no_curve_host_goes_to_a_plain_host_at_once and
# a_job_the_curve_host_refuses_for_memory_goes_to_a_plain_host_in_the_same_walk.
#
# Differences from the Rust tests: the placements of a walk are compared as the
# text `job@host`, the waiting jobs as `job:capable`; the cases of a loop are
# labelled in the assertion text.
#
# Catches a plain host that takes a curve job its curve host fits, a preference
# given to a job with no curve, one outside `on`, a preference that leaves a job
# waiting while a plain host has room, a second try that places the job where
# nothing has room, and a refusal counted for each try.
# =============================================================================

from js_jobs import JobId
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_hosts import heard
from js_placer.engine_predict import take_refused
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    GIB,
    NOW_MS,
    Said,
    assert_said,
    assert_texts,
    engine_in,
    jobs_of,
    job_of,
    live,
    mode,
    names_of,
    naming,
    no_class,
    of,
    aged,
    refusal,
    teach_bursts,
    unstarted,
    walk,
)
from js_placer.testing_curves import queued_of
from js_sched.refusal import RefusalKind
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal

comptime MIB: UInt64 = 1 << 20


def _canary() raises -> CurveSettings:
    # The settings that book by curve on `a` alone.
    return naming(names_of("a"))


def _two_hosts(curves: Curves, mut tables: Tables) raises -> Engine:
    # An engine in mode `curves` over `a` (the curve host) holding 60 000 m of jobs with no class and `b` holding 50 000 m,
    # both past the pack limit's half; `early` and `late` taught.
    var engine = engine_in(mode(curves), _canary(), names_of("a", "b"))
    teach_bursts(engine, tables)
    live(engine, "a", "a-0", 20_000, no_class(), unstarted())
    live(engine, "a", "a-1", 20_000, no_class(), unstarted())
    live(engine, "a", "a-2", 20_000, no_class(), unstarted())
    live(engine, "b", "b-0", 20_000, no_class(), unstarted())
    live(engine, "b", "b-1", 20_000, no_class(), unstarted())
    live(engine, "b", "b-2", 10_000, no_class(), unstarted())
    return engine^


def _curves_name(curves: Curves) -> String:
    if curves == Curves.On:
        return "on"
    if curves == Curves.Shadow:
        return "shadow"
    return "off"


# Asserts that the canary host takes the jobs it is named to pack: with `a` (the curve host) holding 60 000 m and `b` 50 000 m,
# a job of `late` whose curve fits `a` (82 000 m at its fullest slot, under the 96 800 m limit) is placed on `a`, though `b`,
# which books it its flat 1000 m (51 000 m), is the less full and is where the pack limit sends it otherwise; a job that names
# its 1000 m, which books no curve, still goes to the less full `b`, as does the job of `late` in shadow and off.
def test_a_job_whose_curve_fits_the_curve_host_is_placed_there_though_a_plain_host_is_less_full() raises:
    var cases = List[Tuple[Curves, String]]()
    cases.append((Curves.On, String("a")))
    cases.append((Curves.Shadow, String("b")))
    cases.append((Curves.Off, String("b")))
    for entry in cases:
        var curves = entry[0]
        var late_on = entry[1]
        var label = _curves_name(curves)
        var tables = Tables()
        var engine = _two_hosts(curves, tables)
        var late = queued_of(tables, "new-late", "late")
        var walked = walk(engine, jobs_of(late), names_of("a", "b"), NOW_MS)
        assert_texts(walked.placed_text(), names_of("new-late@" + late_on), label)
        assert_texts(walked.waiting_text(), List[String](), label)

        var tables2 = Tables()
        var engine2 = _two_hosts(curves, tables2)
        var flat = job_of(tables2, "new-flat", 1_000, MIB)
        var walked2 = walk(engine2, jobs_of(flat), names_of("a", "b"), NOW_MS)
        assert_texts(walked2.placed_text(), names_of("new-flat@b"), label)


# Asserts that a job whose curve fits no curve host is placed on a plain host in the same walk: with `a` holding a job of `early`
# a second old beside its 60 000 m, a second job of `early` would burst with it (82 000 m counted at the first slot over, 22 000 m
# new), so `a` refuses it as `cpu-curve` and `b` takes it at its flat 1000 m, with no wait.
def test_a_job_whose_curve_fits_no_curve_host_goes_to_a_plain_host_at_once() raises:
    var tables = Tables()
    var engine = _two_hosts(Curves.On, tables)
    var model = queued_of(tables, "model", "early")
    live(engine, "a", "a-early", 1_000, of(model), aged(1_000))
    var early = queued_of(tables, "new-early", "early")
    var walked = walk(engine, jobs_of(early), names_of("a", "b"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("new-early@b"))
    assert_texts(walked.waiting_text(), List[String]())
    assert_said(
        refusal(engine, "a", RefusalKind.CpuCurve),
        Optional[Said](Said("new-early", 82_000, 22_000, 88_000, 0, 0)),
    )


def _holding(seq: UInt64, working_set: UInt64) -> NodeLoad:
    # A reading numbered `seq` of a host whose working set is `working_set` bytes and whose CPU was idle since its agent started.
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.memory_working_set_bytes = working_set
    return load^


# Asserts that a curve host the job's curve fits but the scheduler refuses for something else does not keep it off a plain host:
# `a`'s readings show its 256 GiB of memory in use, so the scheduler refuses the job of `late` there as `predicted-memory`
# though its curve fits, and the same walk places it on `b`, the job not waiting; with `a`'s memory free again (a reading of
# 1 GiB) the job goes to `a`; and with `b` full as well (a further 46 000 m of jobs, so its flat 1000 m is over the limit) the
# job waits. `a`'s refusal for memory is counted once, though the walk asked it twice.
def test_a_job_the_curve_host_refuses_for_memory_goes_to_a_plain_host_in_the_same_walk() raises:
    var working_sets = List[UInt64]()
    working_sets.append(256 * GIB)
    working_sets.append(GIB)
    working_sets.append(256 * GIB)
    var b_fulls = List[Bool]()
    b_fulls.append(False)
    b_fulls.append(False)
    b_fulls.append(True)
    var goes_tos = names_of("b", "a", "")
    for n in range(3):
        var working_set = working_sets[n]
        var b_full = b_fulls[n]
        var goes_to = goes_tos[n]
        var tables = Tables()
        var engine = _two_hosts(Curves.On, tables)
        if b_full:
            live(engine, "b", "b-3", 46_000, no_class(), unstarted())
        for seq in range(1, 3):
            var at_ms = NOW_MS - 5_000 * UInt64(3 - seq)
            heard(engine, host("a"), Optional[NodeLoad](_holding(UInt64(seq), working_set)), at(at_ms))
        var late = queued_of(tables, "new-late", "late")
        var walked = walk(engine, jobs_of(late), names_of("a", "b"), NOW_MS)
        var label = String(working_set) + " " + String(b_full)
        if goes_to == "":
            assert_texts(walked.placed_text(), List[String](), label)
            assert_texts(walked.waiting_text(), names_of("new-late:true"), label)
        else:
            assert_texts(walked.placed_text(), names_of("new-late@" + goes_to), label)
            assert_texts(walked.waiting_text(), List[String](), label)
        var refused = take_refused(engine)
        var by_memory = refused.count(host("a"), RefusalKind.PredictedMemory)
        assert_equal(by_memory, UInt64(0) if goes_to == "a" else UInt64(1), label)
        assert_equal(refused.count(host("a"), RefusalKind.CpuCurve), UInt64(0), label)


def main() raises:
    test_a_job_whose_curve_fits_the_curve_host_is_placed_there_though_a_plain_host_is_less_full()
    test_a_job_whose_curve_fits_no_curve_host_goes_to_a_plain_host_at_once()
    test_a_job_the_curve_host_refuses_for_memory_goes_to_a_plain_host_in_the_same_walk()
    print("test_curve_canary: PASS")
