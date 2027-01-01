# =============================================================================
# test_jobs_rank.mojo: the machine provider of each open host in a pass over the job tables: a queued job goes to a free host of the first provider in order, and a job that needs the whole host to a quiet host of the first provider.
#
# Covers js_placer/placer_passes.mojo and js_placer/room.mojo (`OpenHost.rank`); the port of crates/js-sched-placer/src/jobs_rank_tests.rs.
#
# Differences from Rust:
#
#   - The placer is the one of a `Rig` moved to 1 s; `pass` builds the open hosts by hand with the ranks given.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_placer.pass_sinks import JobHosts
from js_placer.placer_passes import place_jobs_with
from js_placer.room import OpenHost
from js_placer.testing import host
from js_placer.testing_engine import hosts, settings, share, whole
from js_placer.testing_jobs import Recorder, Rig, same_ids
from js_sched.provider_rank import ProviderRank
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId, ProviderId
from js_whole import WholeNodeConfig


def _pass(mut rig: Rig, a_at: UInt32, b_at: UInt32, job: JobId) raises -> Optional[HostId]:
    # A pass with the pool's settings after both hosts said hello, `a` of the provider `cloud` listed at `a_at` and `b` of `static` listed at `b_at`: the host the job is on after it.
    rig.beat()
    var open = OrderedMap[HostId, OpenHost]()
    var offer_a = OpenHost()
    offer_a.rank = Optional[ProviderRank](ProviderRank(ProviderId.new("cloud"), a_at))
    open.insert(host("a"), offer_a^)
    var offer_b = OpenHost()
    offer_b.rank = Optional[ProviderRank](ProviderRank(ProviderId.new("static"), b_at))
    open.insert(host("b"), offer_b^)
    var both = List[String]()
    both.append("a")
    both.append("b")
    var on = JobHosts(open^, hosts(both), List[HostId](), Optional[WholeNodeConfig](settings()))
    var recorder = Recorder()
    var placed = place_jobs_with(rig.placer, rig.tables.jobs, on, recorder.copy(), recorder.copy())
    var one = List[JobId]()
    one.append(job.copy())
    assert_true(same_ids(placed, one))
    return rig.tables.jobs.get_job(job).value().host.copy()


def test_a_queued_job_goes_to_the_open_host_of_the_first_provider() raises:
    for trial in [(UInt32(1), UInt32(0), "b"), (UInt32(0), UInt32(1), "a")]:
        var rig = Rig.quiet()
        rig.at(1_000)
        var job = share(rig.tables, "j")
        var on = _pass(rig, trial[0], trial[1], job.id)
        assert_true(on.value() == host(trial[2]))


def test_a_whole_host_job_takes_the_quiet_host_of_the_first_provider() raises:
    for trial in [(UInt32(1), UInt32(0), "b"), (UInt32(0), UInt32(1), "a")]:
        var rig = Rig.quiet()
        rig.at(1_000)
        var job = whole(rig.tables, "j")
        var on = _pass(rig, trial[0], trial[1], job.id)
        assert_true(on.value() == host(trial[2]))


def main() raises:
    test_a_queued_job_goes_to_the_open_host_of_the_first_provider()
    test_a_whole_host_job_takes_the_quiet_host_of_the_first_provider()
