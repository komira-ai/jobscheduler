# =============================================================================
# test_live_marks.mojo: the scaler's scale-down marks as rows of the job store.
#
# The port of the job-store half of crates/js-lease-server/src/scaler/
# live_marks_tests.rs, over `keep_mark` and `forget_removed` (and `row_of`, the
# row each registry call leaves) on a `JobStore` over the in-memory state store
# wrapped in `Interfere`. A second writer is a `Hook` that runs just before the
# next commit.
#
# Not ported (they need the registry, the agent service and a second server,
# steps J27 and J29): `a_scaler_drain_through_one_server_keeps_every_servers_pass_off_the_host`,
# `a_failed_row_write_is_mirrored_back_at_the_next_tick` (its row half is
# `test_a_mark_whose_write_fails_is_warned_and_left`),
# `without_a_job_store_the_registry_alone_holds_the_mark`. Also not ported:
# `a_write_that_loses_twice_is_given_up` and the second half of
# `a_removed_hosts_row_that_moves_is_read_again` (a row that moves under both
# tries): `Interfere` holds one hook, which the first commit uses, so a second
# loss cannot be made before the second try.
#
# Catches: a call whose mark never reaches the store, a repeated drain that
# writes again, a remove that leaves its row behind (to refuse the name's next
# host, and to count against the pool's cap), a delete that gives up a row it
# could still delete, a draining write over a releasing row (which would reopen a
# host whose machine is being given back), a write that gives up at the first
# lost race (which would leave the host marked on every server after the scaler
# undrained it), a failed read taken for an absent row (which would write the
# mark over a row this server could not read), and a failed write that is not
# said.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import JobStore, JobStoreError, NodeHello, RandomIds, ScaleMark
from js_jobs._ordered import OrderedMap
from js_jobs.codec.host_fields import encode_hostmark
from js_jobs.keys import hostmark as hostmark_key
from js_jobs_suite.hooks import Hook
from js_jobs_suite.interfere import Interfere
from js_scaler.millis import SECOND_NS
from js_scaler_shell.effects import Call
from js_scaler_shell.journal import Journal
from js_scaler_shell.live_marks import forget_removed, keep_mark, row_of
from js_state import Fake, Flaw
from js_types import HostId
from js_wire import Phase

comptime Store = Interfere[Fake]
comptime Jobs = JobStore[Interfere[Fake], RandomIds]


struct _Rig(Movable):
    """The job store, the store under it with its interference, and the journal
    the marks are said in."""

    var store: ArcPointer[Interfere[Fake]]
    var jobs: Jobs
    var journal: Journal

    def __init__(out self) raises:
        var store = ArcPointer[Interfere[Fake]](
            Interfere[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
        )
        self.jobs = Jobs.new(store, RandomIds())
        self.store = store^
        self.journal = Journal.recording()

    def call(self, call: Call, host: String) raises:
        """What a registry call that the registry accepted leaves in the store."""
        var row = row_of(call)
        if row:
            keep_mark(self.jobs, HostId.new(host), row.value(), self.journal)

    def row(self, host: String) raises -> Optional[ScaleMark]:
        var read = self.jobs.read_host_mark(HostId.new(host))
        if read:
            return Optional[ScaleMark](read.value().mark)
        return Optional[ScaleMark]()


def _h1() raises -> HostId:
    return HostId.new("h1")


def _hello() -> NodeHello:
    """A hello into the pool `burst`, as the node rows hold it."""
    return NodeHello(
        session=None,
        pool=String("burst"),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


def _is(got: Optional[ScaleMark], want: Optional[ScaleMark]) -> Bool:
    if got and want:
        return got.value() == want.value()
    return (not got) and (not want)


def _draining() -> Optional[ScaleMark]:
    return Optional[ScaleMark](ScaleMark.Draining)


def _releasing() -> Optional[ScaleMark]:
    return Optional[ScaleMark](ScaleMark.Releasing)


def _nothing() -> Optional[ScaleMark]:
    return Optional[ScaleMark]()


def test_row_of_each_call() raises:
    """(ported) A drain or a retire leaves a draining row, a release or a mark of
    ending a releasing one, an undrain takes the row off, and a cordon is no mark
    at all."""
    assert_true(_is(row_of(Call.Drain).value(), _draining()))
    assert_true(_is(row_of(Call.Retire).value(), _draining()))
    assert_true(_is(row_of(Call.ReleaseHost).value(), _releasing()))
    assert_true(_is(row_of(Call.MarkEnding).value(), _releasing()))
    var undrain = row_of(Call.Undrain)
    assert_true(Bool(undrain))
    assert_false(Bool(undrain.value()))
    assert_false(Bool(row_of(Call.Cordon)))


def test_each_scale_down_call_writes_or_deletes_the_hosts_row() raises:
    """(ported) A retire writes draining; a repeated drain finds the row it wrote
    and writes nothing more (the row keeps its version); a cordon writes no mark
    row; a release writes releasing; a drain after it leaves it releasing; a
    mark of ending for a host the registry does not hold still writes releasing;
    and an undrain deletes the row."""
    var rig = _Rig()
    rig.call(Call.Retire, "h1")
    assert_true(_is(rig.row("h1"), _draining()))
    var first = rig.jobs.read_host_mark(_h1()).value().version
    rig.call(Call.Drain, "h1")
    assert_true(_is(rig.row("h1"), _draining()))
    assert_true(rig.jobs.read_host_mark(_h1()).value().version == first)
    rig.call(Call.Cordon, "h1")
    assert_true(_is(rig.row("h1"), _draining()))
    rig.call(Call.ReleaseHost, "h1")
    assert_true(_is(rig.row("h1"), _releasing()))
    rig.call(Call.Drain, "h1")
    assert_true(_is(rig.row("h1"), _releasing()))
    rig.call(Call.MarkEnding, "ghost")
    assert_true(_is(rig.row("ghost"), _releasing()))
    assert_false(rig.journal.contains("cannot write"))

    var other = _Rig()
    other.call(Call.Drain, "h1")
    assert_true(_is(other.row("h1"), _draining()))
    other.call(Call.Undrain, "h1")
    assert_true(_is(other.row("h1"), _nothing()))
    other.call(Call.Undrain, "h1")
    assert_true(_is(other.row("h1"), _nothing()))


def test_a_removed_host_leaves_no_row_to_fill_its_pool() raises:
    """(ported) Removing a released host deletes its `node/` row as well as its
    mark: the row is gone, and a new host is admitted into a pool whose cap the
    removed host's row had filled."""
    var rig = _Rig()
    _ = rig.jobs.hello_node(_h1(), _hello())
    var next = HostId.new("h2")
    var refused = False
    try:
        _ = rig.jobs.hello_node_in_pool(next, _hello(), 1, 10 * SECOND_NS)
    except e:
        refused = e.is_pool_full()
    assert_true(refused)
    rig.call(Call.ReleaseHost, "h1")
    forget_removed(rig.jobs, _h1(), rig.journal)
    assert_false(Bool(rig.jobs.read_node(_h1())))
    assert_true(_is(rig.row("h1"), _nothing()))
    _ = rig.jobs.hello_node_in_pool(next, _hello(), 1, 10 * SECOND_NS)
    assert_false(rig.journal.contains("cannot delete"))


def test_a_removed_hosts_row_that_moves_is_read_again() raises:
    """(ported) A removed host's `node/` row that a beat moves between the read
    and the delete is read again and deleted, the mark row goes with it; a row
    that cannot be read is left, and the mark row goes either way, and the
    failure is said."""
    var rig = _Rig()
    var epoch = rig.jobs.hello_node(_h1(), _hello()).record.epoch
    rig.call(Call.ReleaseHost, "h1")
    rig.store[].before_next(Hook.beat_node(_h1(), epoch, None))
    forget_removed(rig.jobs, _h1(), rig.journal)
    assert_false(Bool(rig.jobs.read_node(_h1())))
    assert_true(_is(rig.row("h1"), _nothing()))
    assert_false(rig.journal.contains("changed under two"))

    _ = rig.jobs.hello_node(HostId.new("h3"), _hello())
    rig.call(Call.MarkEnding, "h1")
    rig.store[].fail_read_after(0)
    forget_removed(rig.jobs, _h1(), rig.journal)
    assert_true(
        rig.journal.contains(
            "cannot delete the removed host's row; while it stays, the host's"
            " jobs are not settled"
        )
    )
    # The mark row goes whether or not the node row could be read.
    assert_true(_is(rig.row("h1"), _nothing()))


def test_a_drain_does_not_lower_a_releasing_row() raises:
    """(ported) A drain never lowers a releasing row another server wrote: the
    row stays releasing, with its version."""
    var rig = _Rig()
    var written = rig.jobs.mark_host(_h1(), ScaleMark.Releasing, None)
    assert_true(written)
    var version = rig.jobs.read_host_mark(_h1()).value().version
    rig.call(Call.Drain, "h1")
    assert_true(_is(rig.row("h1"), _releasing()))
    assert_true(rig.jobs.read_host_mark(_h1()).value().version == version)


def test_a_mark_written_in_between_makes_the_write_read_again() raises:
    """(ported) A mark row written between the read and the write makes the write
    read again and succeed: an undrain finds the row rewritten by another server
    and still deletes it. A drain whose row another server wrote first (absent
    when read) reads again, finds it already draining and writes nothing more."""
    var rig = _Rig()
    rig.call(Call.Drain, "h1")
    rig.store[].before_next(Hook.rewrite_now(hostmark_key(_h1())))
    rig.call(Call.Undrain, "h1")
    assert_true(_is(rig.row("h1"), _nothing()))
    assert_false(rig.journal.contains("changed under two"))

    rig.store[].before_next(
        Hook.put(hostmark_key(_h1()), encode_hostmark(ScaleMark.Draining))
    )
    rig.call(Call.Drain, "h1")
    assert_true(_is(rig.row("h1"), _draining()))
    assert_false(rig.journal.contains("cannot write"))


def test_a_mark_whose_row_cannot_be_read_writes_nothing() raises:
    """(ported) A mark whose row cannot be read is left to the next tick's
    mirror: no row is written, and the failure is said."""
    var rig = _Rig()
    rig.store[].fail_read_after(0)
    rig.call(Call.Drain, "h1")
    assert_true(_is(rig.row("h1"), _nothing()))
    assert_true(
        rig.journal.contains(
            "cannot write the host's mark row; the next tick puts the registry"
            " back to the rows"
        )
    )


def test_a_mark_whose_write_fails_is_warned_and_left() raises:
    """(new) A mark whose row write fails is said and left: no row is written,
    the warning names the host, and the same call made again writes the row."""
    var rig = _Rig()
    rig.store[].fail_next()
    rig.call(Call.Drain, "h1")
    assert_true(_is(rig.row("h1"), _nothing()))
    var lines = rig.journal.lines()
    var said = 0
    for line in lines:
        if "cannot write the host's mark row" in line:
            said += 1
            assert_true(line.startswith("WARN "), line)
            assert_true("host=h1" in line, line)
    assert_equal(said, 1)
    rig.call(Call.Drain, "h1")
    assert_true(_is(rig.row("h1"), _draining()))


def main() raises:
    test_row_of_each_call()
    print("test_row_of_each_call: PASS")
    test_each_scale_down_call_writes_or_deletes_the_hosts_row()
    print("test_each_scale_down_call_writes_or_deletes_the_hosts_row: PASS")
    test_a_removed_host_leaves_no_row_to_fill_its_pool()
    print("test_a_removed_host_leaves_no_row_to_fill_its_pool: PASS")
    test_a_removed_hosts_row_that_moves_is_read_again()
    print("test_a_removed_hosts_row_that_moves_is_read_again: PASS")
    test_a_drain_does_not_lower_a_releasing_row()
    print("test_a_drain_does_not_lower_a_releasing_row: PASS")
    test_a_mark_written_in_between_makes_the_write_read_again()
    print("test_a_mark_written_in_between_makes_the_write_read_again: PASS")
    test_a_mark_whose_row_cannot_be_read_writes_nothing()
    print("test_a_mark_whose_row_cannot_be_read_writes_nothing: PASS")
    test_a_mark_whose_write_fails_is_warned_and_left()
    print("test_a_mark_whose_write_fails_is_warned_and_left: PASS")
