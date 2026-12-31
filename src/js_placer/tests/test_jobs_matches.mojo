# =============================================================================
# test_jobs_matches.mojo: the walk over the queued jobs with the scheduler's platform matches held for the pass: it places as the walk that matches every open host again for each job, over generated hosts, leases, ceilings and jobs, and it matches each open host once per platform in a pass.
#
# Covers js_placer/engine_walk.mojo (`walk_jobs`, `walk_holding`); the port of crates/js-sched-placer/src/jobs_matches_tests.rs.
#
# Differences from Rust:
#
#   - `walk_jobs_matching_each_round` is `walk_holding(..., False)`.
#   - `Walked` is the pair of lists `walk_jobs` answers; `_same` compares two of them field by field.
#   - A job's platform is read from the generated host's `arch` and `os` capabilities as in Rust.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import ClientName, DeclaredPort, Isolation, JobId, JobRecord, Needs, NetworkPolicy, NewJob
from js_placer.engine import Engine
from js_placer.engine_jobs import Waiting
from js_placer.engine_walk import walk_holding, walk_jobs
from js_placer.engine_hosts import place_one
from js_placer.map import worker as worker_of
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_engine import engine_over
from js_placer.walker import Decided, job_request
from js_sched import Prediction
from js_sched.ordered import OrderedMap
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.matches import match_evaluations
from js_sched.scheduler.view import booked as sched_booked
from js_sched.scheduler.view import next_operation
from js_types import Candidate, Held, HostId, JobNetwork, LeaseId, Resources, Shape, TextMap
from js_types.sched import WorkerId
from js_types.sched import Resources as SchedResources
from js_wire import NetworkCeiling, PortRange

comptime GIB: UInt64 = UInt64(1) << 30


struct Gen(Movable):
    """A generator of test states: xorshift64, seeded."""

    var state: UInt64

    def __init__(out self, state: UInt64):
        """A generator at `state`."""
        self.state = state

    def below(mut self, n: UInt64) -> UInt64:
        """The next number below `n`."""
        self.state ^= self.state << 13
        self.state ^= self.state >> 7
        self.state ^= self.state << 17
        return self.state % n

    def one_in(mut self, n: UInt64) -> Bool:
        """True one time in `n`."""
        return self.below(n) == 0


def _arch(index: UInt64) -> String:
    return "x86_64" if index == 0 else "aarch64"


def _os(index: UInt64) -> String:
    return "linux" if index == 0 else "macos"


def _level(index: UInt64) -> JobNetwork:
    if index == 0:
        return JobNetwork.None_
    if index == 1:
        return JobNetwork.AllowList
    return JobNetwork.Open


def _policy(index: UInt64) -> NetworkPolicy:
    if index == 0:
        return NetworkPolicy.Nothing
    if index == 1:
        return NetworkPolicy.AllowList
    return NetworkPolicy.Open


def _port(index: UInt64) -> UInt16:
    if index == 0:
        return 8000
    if index == 1:
        return 8001
    return 9000


def _candidate(name: String, cores: UInt64, gib: UInt64, arch: String, os: String, seqs: List[UInt64]) raises -> Candidate:
    # A host named `name` of `cores` cores and `gib` GiB that reports `arch` and `os`, carrying the one-core allocations of the jobs `held-<seq>` for each of `seqs`.
    var caps = TextMap()
    _ = caps.insert("arch", arch)
    _ = caps.insert("os", os)
    var shape = Shape.new(Resources.new(cores * 1000, gib * GIB, 0, Optional[String]()), caps^)
    var leases = List[Held]()
    for seq in seqs:
        leases.append(Held(LeaseId(1, seq), Resources.new(1000, GIB, 0, Optional[String]()), False))
    return Candidate(host=host(name), shape=shape^, leases=leases^)


def _hosts(mut g: Gen) raises -> Tuple[List[Candidate], OrderedMap[HostId, OpenHost]]:
    # Up to six hosts of several sizes and platforms, busy with up to three allocations each, and the hosts open to jobs among them (most), each with a ceiling and host jobs or not.
    var seq = UInt64(0)
    var built = List[Candidate]()
    var open = OrderedMap[HostId, OpenHost]()
    var count = g.below(6) + 1
    for n in range(Int(count)):
        var name = "h" + String(n)
        var cores = 2 + g.below(15)
        var gib = 4 + g.below(61)
        var arch = _arch(g.below(2))
        var os = _os(g.below(2))
        var leases = g.below(4)
        var seqs = List[UInt64]()
        for s in range(Int(seq) + 1, Int(seq + leases) + 1):
            seqs.append(UInt64(s))
        seq += leases
        built.append(_candidate(name, cores, gib, arch, os, seqs))
        if not g.one_in(5):
            var ports = List[PortRange]()
            if not g.one_in(2):
                ports.append(PortRange.new(8000, 8010).value())
            var level = JobNetwork.Open if g.one_in(2) else _level(g.below(3))
            var offer = OpenHost()
            offer.ceiling = NetworkCeiling(level, ports^)
            offer.host_jobs = g.one_in(2)
            open.insert(host(name), offer^)
    return (built^, open^)


def _jobs(mut g: Gen, tables: Tables, prefix: String) raises -> List[JobRecord]:
    # Up to twelve queued jobs named `<prefix><n>` in `tables`: of several sizes, some naming an architecture or an operating system, some with host isolation, a network policy and a host port, and now and then one that needs the whole host (which the walk leaves out).
    var out = List[JobRecord]()
    var count = g.below(13)
    for n in range(Int(count)):
        var resources = Resources.new((1 + g.below(6)) * 1000, (1 + g.below(12)) * GIB, 0, Optional[String]())
        var needs = Needs.whole_host() if g.one_in(10) else Needs.shape(resources^)
        var spec = spec_of(needs^, 60 + g.below(3600))
        if g.one_in(3):
            spec.constraints.arch = Optional[String](_arch(g.below(2)))
        if g.one_in(3):
            spec.constraints.os = Optional[String](_os(g.below(2)))
        if g.one_in(8):
            spec.constraints.isolation = Isolation.Host
        spec.network = _policy(g.below(3))
        if g.one_in(3):
            var port = _port(g.below(3))
            spec.ports = List[DeclaredPort]()
            spec.ports.append(DeclaredPort(port, port))
        var new = NewJob(
            id=Optional[JobId](JobId.parse(prefix + String(n))),
            spec=spec^,
            priority=0,
            client=Optional[ClientName](),
        )
        out.append(tables.jobs.insert_queued(new).record.copy())
    return out^


def _same_walk(a: Tuple[List[Decided], List[Waiting]], b: Tuple[List[Decided], List[Waiting]]) -> Bool:
    if len(a[0]) != len(b[0]) or len(a[1]) != len(b[1]):
        return False
    for i in range(len(a[0])):
        var x = a[0][i].copy()
        var y = b[0][i].copy()
        if x.job != y.job or x.host != y.host or x.booked != y.booked or x.placement != y.placement:
            return False
    for i in range(len(a[1])):
        if a[1][i].job != b[1][i].job or a[1][i].capable != b[1][i].capable:
            return False
    return True


def _same_booked(a: Engine, b: Engine, hosts: List[Candidate]) -> Bool:
    for candidate in hosts:
        var worker = worker_of(candidate.host)
        var x = sched_booked(a.sched, worker)
        var y = sched_booked(b.sched, worker)
        if Bool(x) != Bool(y):
            return False
        if Bool(x) and x.value() != y.value():
            return False
    return True


struct Seen(Movable):
    """What the walks of the generated states decided, counted over them all."""

    var placed: Int
    var host_isolated: Int
    var with_port: Int
    var for_room: Int
    var nowhere: Int

    def __init__(out self):
        """Nothing counted."""
        self.placed = 0
        self.host_isolated = 0
        self.with_port = 0
        self.for_room = 0
        self.nowhere = 0

    def count(mut self, walked: Tuple[List[Decided], List[Waiting]], jobs: List[JobRecord]):
        """Counts what `walked` decided for the jobs of `jobs`."""
        for decided in walked[0]:
            for job in jobs:
                if job.id == decided.job:
                    self.placed += 1
                    if job.spec.constraints.isolation == Isolation.Host:
                        self.host_isolated += 1
                    if len(job.spec.ports) > 0:
                        self.with_port += 1
                    break
        for waiting in walked[1]:
            if waiting.capable:
                self.for_room += 1
            else:
                self.nowhere += 1


def test_the_held_walk_places_as_the_walk_matching_each_round_over_generated_states() raises:
    var seen = Seen()
    for seed in range(1, 97):
        var g = Gen(UInt64(seed) * 0x9E37_79B9_7F4A_7C15)
        var generated = _hosts(g)
        var built = generated[0].copy()
        var open = generated[1].copy()
        var tables = Tables()
        var first = _jobs(g, tables, "a")
        var later = _jobs(g, tables, "b")
        var held = engine_over(built)
        var fresh = engine_over(built)
        var one = walk_jobs(held, first, open, at(1_000))
        var again = walk_holding(fresh, first, open, at(1_000), False)
        assert_true(_same_walk(one, again))
        assert_true(_same_booked(held, fresh, built))
        var queued = List[JobRecord]()
        for job in first:
            var was_placed = False
            for decided in one[0]:
                if decided.job == job.id:
                    was_placed = True
            if not was_placed:
                queued.append(job.copy())
        for job in later:
            queued.append(job.copy())
        var two = walk_jobs(held, queued, open, at(2_000))
        var two_again = walk_holding(fresh, queued, open, at(2_000), False)
        assert_true(_same_walk(two, two_again))
        assert_true(_same_booked(held, fresh, built))
        var all = List[JobRecord]()
        for job in first:
            all.append(job.copy())
        for job in later:
            all.append(job.copy())
        seen.count(one, all)
        seen.count(two, all)
    assert_true(seen.placed > 0 and seen.host_isolated > 0 and seen.with_port > 0)
    assert_true(seen.for_room > 0 and seen.nowhere > 0)


def _four_hosts_ten_jobs() raises -> Tuple[List[Candidate], OrderedMap[HostId, OpenHost], List[JobRecord]]:
    # Four open Linux x86 hosts of sixteen cores, and ten one-core jobs, the even ones asking for `x86_64` (they are placed) and the odd ones for `aarch64` (no host has it: they wait).
    var built = List[Candidate]()
    var open = OrderedMap[HostId, OpenHost]()
    for name in ["a", "b", "c", "d"]:
        built.append(_candidate(name, 16, 64, "x86_64", "linux", List[UInt64]()))
        open.insert(host(name), OpenHost())
    var tables = Tables()
    var queued = List[JobRecord]()
    for n in range(10):
        var resources = Resources.new(1000, GIB, 0, Optional[String]())
        var spec = spec_of(Needs.shape(resources^), 600)
        spec.constraints.arch = Optional[String](_arch(UInt64(n % 2)))
        var new = NewJob(
            id=Optional[JobId](JobId.parse("j" + String(n))),
            spec=spec^,
            priority=0,
            client=Optional[ClientName](),
        )
        queued.append(tables.jobs.insert_queued(new).record.copy())
    return (built^, open^, queued^)


def test_a_pass_matches_each_open_host_once_per_platform() raises:
    var fixture = _four_hosts_ten_jobs()
    var built = fixture[0].copy()
    var open = fixture[1].copy()
    var queued = fixture[2].copy()
    var held = engine_over(built)
    var fresh = engine_over(built)
    var before_held = match_evaluations(held.sched)
    var before_fresh = match_evaluations(fresh.sched)
    var walked = walk_jobs(held, queued, open, at(1_000))
    assert_true(_same_walk(walked, walk_holding(fresh, queued, open, at(1_000), False)))
    assert_equal(len(walked[0]), 5)
    assert_equal(len(walked[1]), 5)
    assert_equal(match_evaluations(held.sched) - before_held, 4)
    assert_equal(match_evaluations(fresh.sched) - before_fresh, 20)
    var waiting = List[JobRecord]()
    for n in range(1, 10, 2):
        waiting.append(queued[n].copy())
    var next = match_evaluations(held.sched)
    var next_walk = walk_jobs(held, waiting, open, at(2_000))
    assert_equal(len(next_walk[0]), 0)
    assert_equal(len(next_walk[1]), 5)
    assert_equal(match_evaluations(held.sched) - next, 0)
    var resources = Resources.new(1000, GIB, 0, Optional[String]())
    var charge = Prediction(cpu_millis=1000, memory_bytes=GIB, cold=False, life_minutes=1)
    for ms in [UInt64(3_000), UInt64(4_000)]:
        var request = job_request(waiting[0], resources)
        var operation = next_operation(held.sched)
        var before = match_evaluations(held.sched)
        var placed = place_one(held, operation, request^, 600 * 1_000_000_000, charge, List[WorkerId](), at(ms))
        assert_false(Bool(placed))
        _ = forget_queued(held.sched, operation)
        assert_equal(match_evaluations(held.sched) - before, 4)


def main() raises:
    test_the_held_walk_places_as_the_walk_matching_each_round_over_generated_states()
    test_a_pass_matches_each_open_host_once_per_platform()
