# =============================================================================
# test_jobs_bars.mojo: the bars of a queued job that books a share of a host: the walk keeps the job off a host barred until after the walk's time or for life, places it there once the bar has ended, and leaves a back-off, which only a failed whole-host prepare sets, to the whole-host path.
#
# Covers js_placer/engine_walk.mojo; the port of crates/js-sched-placer/src/jobs_bars_tests.rs.
#
# Differences from Rust:
#
#   - `_placed_with` answers a `Tuple[Bool, HostId, Bool]`: whether the job was placed, the host, and whether some open host could run it when it waited.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Exclusion, JobRecord
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host, store
from js_placer.testing_engine import engine, share
from js_sched.ordered import OrderedMap
from js_types import HostId


def _placed_with(exclusion: Exclusion, open: List[String], now_ms: UInt64) raises -> Tuple[Bool, HostId, Bool]:
    # Where a walk at `now_ms` over the open hosts `open` places a share job that `exclusion` keeps off `a`: whether it was placed, the host, and, when it waited, whether some open host could run it.
    var tables = Tables()
    var job = share(tables, "barred")
    _ = job.prepare_bars.insert(host("a"), exclusion)
    var spec = List[Tuple[String, List[UInt64]]]()
    spec.append(("a", List[UInt64]()))
    spec.append(("b", List[UInt64]()))
    var e = engine(spec)
    var offered = OrderedMap[HostId, OpenHost]()
    for name in open:
        offered.insert(host(name), OpenHost())
    var queued = List[JobRecord]()
    queued.append(job^)
    var walked = walk_jobs(e, queued, offered, at(now_ms))
    assert_equal(len(walked[0]) + len(walked[1]), 1, "one job walked, one answer")
    if len(walked[0]) == 1:
        return (True, walked[0][0].host.copy(), False)
    return (False, host("a"), walked[1][0].capable)


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


# Catches a bar the walk does not read, so a job a held host refused goes straight back to it, and a bar read as closing every host. A job barred from `a` until 5 s is placed on `b` at 1 s; with `a` the only open host it waits as a job no open host can run, and it is not placed there.
def test_a_job_barred_from_a_host_is_placed_on_another() raises:
    var until = Exclusion.until(store(5_000))
    var both = _placed_with(until, _names("a", "b"), 1_000)
    assert_true(both[0] and both[1] == host("b"))
    var only_a = _placed_with(until, _names("a"), 1_000)
    assert_true(not only_a[0] and not only_a[2])
    var for_life = _placed_with(Exclusion.for_life(), _names("a"), 1_000_000)
    assert_true(not for_life[0] and not for_life[2])


# Catches a bar that outlives its end, which would keep a job off a host that is back in service, and a back-off that holds a job of a share off its host. A bar ending at 5 s no longer holds at 5 s (the end is not part of it); a back-off holds at no time.
def test_a_job_is_placed_on_a_host_once_its_bar_has_ended_and_a_back_off_never_bars_it() raises:
    var until = Exclusion.until(store(5_000))
    var before = _placed_with(until, _names("a"), 4_999)
    assert_true(not before[0] and not before[2])
    var at_end = _placed_with(until, _names("a"), 5_000)
    assert_true(at_end[0] and at_end[1] == host("a"))
    var backoff = _placed_with(Exclusion.backoff(store(5_000)), _names("a"), 1_000)
    assert_true(backoff[0] and backoff[1] == host("a"))


def main() raises:
    test_a_job_barred_from_a_host_is_placed_on_another()
    test_a_job_is_placed_on_a_host_once_its_bar_has_ended_and_a_back_off_never_bars_it()
