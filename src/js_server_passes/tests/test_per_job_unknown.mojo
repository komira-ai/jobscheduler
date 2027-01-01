# =============================================================================
# test_per_job_unknown.mojo: the per-job half of a heartbeat when the store does
# not know what a host runs: a server on an empty table, one behind another, an
# orphan past its bound or ended by an operator, and the guard holding a
# record's stop. Each beat is served on the job tables alone, the host's row
# given as a beat reads it.
#
# The port of the tests a_server_on_an_empty_table_stops_none_of_the_jobs_a_
# host_runs, a_cancelled_job_is_told_to_stop_within_one_beat_beside_an_orphan,
# of_two_servers_the_one_behind_stops_nothing_and_the_current_one_stops_the_
# cancel, an_orphan_past_the_bound_is_ended_one_at_a_time, the_guard_holds_a_
# cancel_and_lets_an_operators_end_through and a_cancelled_job_is_stopped_on_a_
# host_the_store_did_not_place_it_on of crates/js-lease-server/src/per_job_
# unknown_tests.rs.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# store's clock starts a thousand seconds on and is moved with `advance_ns`; the
# two servers are two rigs, each over its own store.
#
# Catches: the server that told every host of a farm to stop every job within
# one heartbeat, a guard that holds the stop of a job the store records a cancel
# of on a host whose work it knows, a server behind that stops a job placed
# after its copy was taken, a current one that does not stop a cancelled job, an
# orphan ended before the bound, two ended in one beat, an age that starts again
# at each beat, a guard that a record gets past, one that holds an operator's
# end, and a cancelled job kept running as an orphan by the host that runs it.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import IdSource, JobId, JobStore, Orphan
from js_jobs._ordered import OrderedMap, map_eq
from js_state import Store
from js_wire import HeldJob, HeldState, JobResult, Outcome, StopReason

from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.per_job import JobReply, RowState, serve
from js_server_passes.per_job_listing import unknown_of
from js_server_passes.start import NoLogs
from js_server_passes.testing import Tables, booked_share, placed, secs, spec, tables
from js_server_passes.testing_per_job import (
    beat_context,
    host_a,
    listed,
    result,
    running,
    stop_reasons,
)

comptime _HOUR: UInt64 = 3600 * 1_000_000_000


def _tables() raises -> Tables:
    """Empty job tables whose clock is a thousand seconds on."""
    var r = tables()
    r.clock.advance_ns(secs(1000))
    return r^


def _beat[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    listing: List[HeldJob],
    orphans: OrderedMap[String, Orphan],
    after: UInt64,
) raises -> JobReply:
    """One beat of `host-a` listing `listing`, its row holding `orphans`,
    orphans ended after `after`."""
    var context = beat_context(
        PassMetrics(), JobLimits.default().with_orphan_after(after), None
    )
    var row = RowState(None, Optional[OrderedMap[String, Orphan]](orphans.copy()))
    return serve(jobs, context, listing, List[String](), 8, row, NoLogs())


def _running_on_host[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: String) raises -> JobId:
    """Places `id` on `host-a` and has it run there."""
    var job = placed(jobs, id, "host-a", spec(None), booked_share())[0].id.copy()
    var listing = List[HeldJob]()
    listing.append(running(id))
    _ = _beat(jobs, listing, OrderedMap[String, Orphan](), _HOUR)
    return job^


def _assert_told(
    reply: JobReply, want: List[Tuple[String, StopReason]], what: String
) raises:
    var told = stop_reasons(reply.commands)
    assert_equal(len(told), len(want), what)
    for i in range(len(want)):
        assert_equal(told[i][0], want[i][0], what)
        assert_true(Bool(told[i][1]) and told[i][1].value() == want[i][1], what)


def _one(job: String, reason: StopReason) -> List[Tuple[String, StopReason]]:
    var out = List[Tuple[String, StopReason]]()
    out.append((job.copy(), reason))
    return out^


def _assert_unknown(reply: JobReply, want: List[String], what: String) raises:
    assert_equal(len(reply.unknown_jobs), len(want), what)
    for i in range(len(want)):
        assert_equal(reply.unknown_jobs[i], want[i], what)


def test_a_server_on_an_empty_table_stops_none_of_the_jobs_a_host_runs() raises:
    """A server that came up on an empty job table (a restore, a wrong
    database, a failed migration) stops none of the jobs a host runs: the reply
    names them all in `unknown_jobs`, the host's row keeps each as an orphan
    first listed now, and the listing is not clean, so the host takes no job;
    the beat after keeps their age."""
    var r = _tables()
    var listing = List[HeldJob]()
    listing.append(running("job-1"))
    listing.append(running("job-2"))
    listing.append(running("job-3"))
    var now = r.jobs.now()
    var reply = _beat(r.jobs, listing, OrderedMap[String, Orphan](), _HOUR)
    assert_equal(len(reply.commands), 0)
    var names = List[String]()
    names.append("job-1")
    names.append("job-2")
    names.append("job-3")
    _assert_unknown(reply, names, "unknown")
    assert_true(not reply.clean and reply.judged.guarded)
    assert_equal(len(reply.orphans), 3)
    var first = Orphan(first_seen=now, end_asked=False)
    for i in range(len(reply.orphans)):
        assert_true(reply.orphans.value_at(i) == first)
    r.clock.advance_ns(secs(30))
    var again = _beat(r.jobs, listing, reply.orphans, _HOUR)
    assert_equal(len(again.commands), 0)
    assert_true(map_eq(again.orphans, reply.orphans))
    for i in range(len(names)):
        assert_true(not r.jobs.get_job(JobId.parse(names[i])))


def test_a_cancelled_job_is_told_to_stop_within_one_beat_beside_an_orphan() raises:
    """A job its client cancelled is told to stop on the first beat after the
    cancel, with the reason `cancelled`, beside an orphan of the host (the store
    records the cancel, and the listing is mostly known)."""
    var r = _tables()
    var job = _running_on_host(r.jobs, "job-c")
    _ = _running_on_host(r.jobs, "job-k")
    _ = r.jobs.request_cancel(job)
    var listing = List[HeldJob]()
    listing.append(running("job-c"))
    listing.append(running("job-k"))
    listing.append(running("ghost"))
    var reply = _beat(r.jobs, listing, OrderedMap[String, Orphan](), _HOUR)
    _assert_told(reply, _one("job-c", StopReason.Cancelled), "cancel")
    var ghost = List[String]()
    ghost.append("ghost")
    _assert_unknown(reply, ghost, "ghost")


def test_of_two_servers_the_one_behind_stops_nothing_and_the_current_one_stops_the_cancel() raises:
    """Two servers over two copies of the store, one behind the other (a
    replica that lags, a backup taken before the last placements), tell one
    host that lists the same work: the server behind, which holds neither the
    cancel of `job-a` nor the placement of `job-b` on this host (it holds
    `job-b` on another host), stops nothing; the server that is current stops
    `job-a` for its cancel and nothing else."""
    var behind = _tables()
    var current = _tables()
    _ = _running_on_host(behind.jobs, "job-a")
    var cancelled = _running_on_host(current.jobs, "job-a")
    _ = placed(behind.jobs, "job-b", "host-b", spec(None), booked_share())
    _ = _running_on_host(current.jobs, "job-b")
    _ = current.jobs.request_cancel(cancelled)

    var listing = List[HeldJob]()
    listing.append(running("job-a"))
    listing.append(running("job-b"))
    var found = unknown_of(behind.jobs, host_a(), listing)
    assert_equal(len(found), 1)
    assert_equal(found.key_at(0), "job-b")
    assert_true(not found.value_at(0))
    var late = _beat(behind.jobs, listing, OrderedMap[String, Orphan](), _HOUR)
    assert_equal(len(late.commands), 0)
    var only = List[String]()
    only.append("job-b")
    _assert_unknown(late, only, "behind")
    var now = _beat(current.jobs, listing, late.orphans, _HOUR)
    _assert_told(now, _one("job-a", StopReason.Cancelled), "current")
    assert_true(len(now.unknown_jobs) == 0 and len(now.orphans) == 0)


def test_an_orphan_past_the_bound_is_ended_one_at_a_time() raises:
    """The bound end to end over the host's row: two orphans beside two known
    jobs are kept until they have been listed for the bound, then the one listed
    first is told to stop (`orphan_expired`) on every beat until it is no longer
    listed, and only then the other."""
    var r = _tables()
    _ = _running_on_host(r.jobs, "job-1")
    _ = _running_on_host(r.jobs, "job-2")
    var listing = List[HeldJob]()
    listing.append(running("job-1"))
    listing.append(running("job-2"))
    listing.append(running("orphan-a"))
    var first = _beat(r.jobs, listing, OrderedMap[String, Orphan](), _HOUR)
    r.clock.advance_ns(secs(60))
    listing.append(running("orphan-b"))
    var second = _beat(r.jobs, listing, first.orphans, _HOUR)
    assert_equal(len(second.commands), 0)
    r.clock.advance_ns(_HOUR - secs(61))
    var early = _beat(r.jobs, listing, second.orphans, _HOUR)
    assert_equal(len(early.commands), 0)
    r.clock.advance_ns(secs(1))
    var due = _beat(r.jobs, listing, early.orphans, _HOUR)
    _assert_told(due, _one("orphan-a", StopReason.OrphanExpired), "due")
    r.clock.advance_ns(_HOUR)
    var still = _beat(r.jobs, listing, due.orphans, _HOUR)
    _assert_told(still, _one("orphan-a", StopReason.OrphanExpired), "still")
    var kept = List[HeldJob]()
    for i in range(len(listing)):
        if listing[i].job_id != "orphan-a":
            kept.append(listing[i].copy())
    var next = _beat(r.jobs, kept, still.orphans, _HOUR)
    _assert_told(next, _one("orphan-b", StopReason.OrphanExpired), "next")


def _done(id: String) -> HeldJob:
    return listed(
        id,
        HeldState.ExitedUnacked,
        Optional[JobResult](result(id, "00", Outcome.Killed, None)),
    )


def test_the_guard_holds_a_cancel_and_lets_an_operators_end_through() raises:
    """On a host whose listing is mostly orphans, a job the store records a
    cancel of is not told to stop, while an orphan an operator ended is
    (`operator`); once the orphans have ended on the host (their results listed,
    answered stale), the cancel's stop goes out."""
    var r = _tables()
    var job = _running_on_host(r.jobs, "job-c")
    _ = r.jobs.request_cancel(job)
    var listing = List[HeldJob]()
    listing.append(running("job-c"))
    listing.append(running("orphan-a"))
    listing.append(running("orphan-b"))
    var first = _beat(r.jobs, listing, OrderedMap[String, Orphan](), _HOUR)
    assert_true(len(first.commands) == 0 and first.judged.guarded)
    var asked = first.orphans.copy()
    var found_b = asked.get("orphan-b")
    var marked = found_b.take()
    marked.end_asked = True
    _ = asked.insert(String("orphan-b"), marked^)
    var ended = _beat(r.jobs, listing, asked, _HOUR)
    _assert_told(ended, _one("orphan-b", StopReason.Operator), "operator")
    assert_true(ended.orphans.get("orphan-b").value().end_asked)

    var gone = List[HeldJob]()
    gone.append(running("job-c"))
    gone.append(_done("orphan-a"))
    gone.append(_done("orphan-b"))
    var after = _beat(r.jobs, gone, ended.orphans, _HOUR)
    _assert_told(after, _one("job-c", StopReason.Cancelled), "after")
    assert_true(len(after.orphans) == 0 and not after.judged.guarded)
    var both = List[String]()
    both.append("orphan-a")
    both.append("orphan-b")
    _assert_unknown(after, both, "after")


def test_a_cancelled_job_is_stopped_on_a_host_the_store_did_not_place_it_on() raises:
    """A job its client cancelled is told to stop on a host the store holds no
    allocation of it on (the store placed it on another host, or never placed
    it), with the reason `cancelled`, and is no orphan: a cancel is a record
    that holds whatever the host."""
    var r = _tables()
    _ = _running_on_host(r.jobs, "job-k")
    _ = _running_on_host(r.jobs, "job-l")
    var elsewhere = placed(r.jobs, "job-c", "host-b", spec(None), booked_share())[0].id.copy()
    _ = r.jobs.request_cancel(elsewhere)
    var listing = List[HeldJob]()
    listing.append(running("job-k"))
    listing.append(running("job-l"))
    listing.append(running("job-c"))
    var reply = _beat(r.jobs, listing, OrderedMap[String, Orphan](), _HOUR)
    _assert_told(reply, _one("job-c", StopReason.Cancelled), "cancel")
    assert_true(len(reply.unknown_jobs) == 0 and len(reply.orphans) == 0 and not reply.clean)


def main() raises:
    test_a_server_on_an_empty_table_stops_none_of_the_jobs_a_host_runs()
    test_a_cancelled_job_is_told_to_stop_within_one_beat_beside_an_orphan()
    test_of_two_servers_the_one_behind_stops_nothing_and_the_current_one_stops_the_cancel()
    test_an_orphan_past_the_bound_is_ended_one_at_a_time()
    test_the_guard_holds_a_cancel_and_lets_an_operators_end_through()
    test_a_cancelled_job_is_stopped_on_a_host_the_store_did_not_place_it_on()
    print("test_per_job_unknown: PASS")
