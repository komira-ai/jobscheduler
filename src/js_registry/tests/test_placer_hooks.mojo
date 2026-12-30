# =============================================================================
# test_placer_hooks.mojo: what a placer is told of the registry's hosts: a host
# that says hello (`Placer.host_up`), an accepted heartbeat with the reading it
# brought (`Placer.heard`) and what its running jobs hold (`Placer.jobs_memory`),
# a host that is forgotten or given back (`Placer.host_gone`), and what it is
# asked (`Placer.holds_work_on`).
#
# The port of crates/js-registry/tests/placer_hooks.rs: every test. Difference:
# one recording placer (`TestPlacer`) stands for the Rust `Told`, `Jobs` and
# `Holding` placers; its `said()` lines read `up <host> <cores>`, `heard <host>
# <seq>` (`-` for no reading) and `gone <host>`, and `jobs_told()` lists the
# memory of each jobs report. The "ignores gone hosts" test keeps its Rust
# behaviour assertion (a host given back is still removed) with this placer.
#
# Catches: a hook not called where the registry changes its hosts, called with
# the pool's cores instead of the claim's, or handed a reading that is not new;
# a whole-memory pool that still tells the placer the cut; a forgotten host not
# told gone, or told gone twice, or a given-back host told gone before its
# removal; the memory of a job that is not running handed over as held now, a
# running job with no figure handed as 0, and a late beat handing older readings
# over newer ones.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import DEFAULT_LOST_RETENTION_MS
from js_registry.testing import Fixture, config, cred, fixture, fixture_of, host
from js_types import MemoryPercent
from js_wire import DEFAULT_GRACE_MS, HeldJob, HeldState
from js_wire import NodeLoad as Wire
from js_wire.limits import MAX_MEMORY_BYTES

comptime GIB: UInt64 = UInt64(1) << 30


def reading(seq: UInt64, bad: Bool) -> Wire:
    """A load reading numbered `seq`; `bad` makes its working set one byte past
    the most the vet takes, so the vet drops it."""
    var working_set = MAX_MEMORY_BYTES + 1 if bad else GIB
    return Wire(seq, seq * 5_000_000, seq * 1_000_000, working_set)


def lines(*texts: String) -> List[String]:
    var out = List[String]()
    for text in texts:
        out.append(text)
    return out^


def assert_said(fx: Fixture, expected: List[String]) raises:
    var got = fx.placer.said()
    assert_equal(len(got), len(expected), String(len(got)) + " lines told")
    for i in range(len(got)):
        assert_equal(got[i], expected[i])


def beat(fx: Fixture, epoch: UInt64, load: Optional[Wire]) raises:
    var heartbeat = fx.heartbeat("a", epoch)
    heartbeat.load = load.copy()
    _ = fx.registry.heartbeat(heartbeat, cred("t"))


# (ported)
def test_the_placer_is_told_of_hellos_and_beats() raises:
    var fx = fixture(4)
    var epoch = fx.join("a", "t")
    assert_said(fx, lines("up a 8000"))
    beat(fx, epoch, Optional[Wire]())
    beat(fx, epoch, Optional[Wire](reading(1, False)))
    beat(fx, epoch, Optional[Wire](reading(1, False)))
    beat(fx, epoch, Optional[Wire](reading(2, True)))
    beat(fx, epoch, Optional[Wire](reading(3, False)))
    assert_said(fx, lines("heard a -", "heard a 1", "heard a -", "heard a -", "heard a 3"))
    var stale = fx.heartbeat("a", epoch)
    stale.session = "not-the-session"
    _ = fx.refused_beat(stale, cred("t"))
    assert_said(fx, List[String]())


# (ported)
def test_a_pool_that_books_whole_memory_tells_the_placer_the_whole_and_reports_the_percent() raises:
    var percent = MemoryPercent.new(90)
    var pool = config(4).with_memory_percent(percent).booking_whole_memory()
    var fx = fixture_of(pool^)
    _ = fx.join("a", "t")
    var told = fx.placer.up_shapes()
    assert_equal(len(told), 1)
    assert_equal(told[0].resources().memory_bytes(), UInt64(16) << 30)
    var shown = fx.registry.hosts()
    assert_equal(shown[0].shape.resources().memory_bytes(), UInt64(15_461_882_265))
    assert_true(shown[0].memory.percent() == percent)
    assert_equal(shown[0].memory.bookable_bytes(), UInt64(15_461_882_265))


def count_of(said: List[String], line: String) -> Int:
    var n = 0
    for text in said:
        if text == line:
            n += 1
    return n


# (ported)
def test_a_host_the_registry_forgets_is_told_gone() raises:
    var fx = fixture(4)
    _ = fx.join("a", "t")
    var epoch = fx.join("b", "t")
    _ = fx.placer.said()
    var silent = DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS + 1
    for _ in range(4):
        fx.advance_ms(silent // 4 + 1)
        fx.beat("b", epoch)
    _ = fx.registry.hosts()
    var said = fx.placer.said()
    assert_equal(count_of(said, "gone a"), 1)
    assert_equal(count_of(said, "gone b"), 0)
    var b = host("b")
    fx.registry.drain(b)
    fx.registry.release_host(b)
    assert_equal(count_of(fx.placer.said(), "gone b"), 0)
    fx.registry.remove(b)
    assert_equal(count_of(fx.placer.said(), "gone b"), 1)


# (ported)
def test_a_placer_that_ignores_gone_hosts_leaves_their_removal_as_it_was() raises:
    var fx = fixture(4)
    _ = fx.join("a", "t")
    var a = host("a")
    fx.registry.drain(a)
    fx.registry.release_host(a)
    fx.registry.remove(a)
    assert_equal(len(fx.registry.hosts()), 0)


def listed(job_id: String, state: HeldState, memory_bytes: Optional[UInt64]) -> HeldJob:
    """The job `job_id` listed in `state` with `memory_bytes`."""
    return HeldJob(job_id, state, None, memory_bytes)


def jobs_beat(fx: Fixture, epoch: UInt64, seq: Optional[UInt64], var listing: List[HeldJob]) raises:
    var heartbeat = fx.heartbeat("a", epoch)
    heartbeat.seq = seq
    heartbeat.jobs = listing^
    _ = fx.registry.heartbeat(heartbeat, cred("t"))


# (ported)
def test_the_placer_is_told_the_memory_of_the_running_jobs_of_each_beat_that_is_not_late() raises:
    var fx = fixture(4)
    var epoch = fx.join("a", "t")
    var first = List[HeldJob]()
    first.append(listed("job-1", HeldState.Running, Optional[UInt64](30 * GIB)))
    first.append(listed("job-2", HeldState.Running, Optional[UInt64]()))
    first.append(listed("job-3", HeldState.Starting, Optional[UInt64](GIB)))
    first.append(listed("job-4", HeldState.ExitedUnacked, Optional[UInt64](2 * GIB)))
    jobs_beat(fx, epoch, Optional[UInt64](), first^)
    jobs_beat(fx, epoch, Optional[UInt64](), List[HeldJob]())
    var newest = List[HeldJob]()
    newest.append(listed("job-1", HeldState.Running, Optional[UInt64](31 * GIB)))
    jobs_beat(fx, epoch, Optional[UInt64](5), newest^)
    var late = List[HeldJob]()
    late.append(listed("job-1", HeldState.Running, Optional[UInt64](29 * GIB)))
    jobs_beat(fx, epoch, Optional[UInt64](4), late^)
    var told = fx.placer.jobs_told()
    assert_equal(len(told), 3)
    assert_equal(len(told[0]), 1)
    assert_equal(told[0].get("job-1").value(), 30 * GIB)
    assert_equal(len(told[1]), 0)
    assert_equal(len(told[2]), 1)
    assert_equal(told[2].get("job-1").value(), 31 * GIB)


def test_the_placer_is_asked_what_it_holds_on_a_host() raises:
    """Mojo-only: `holds_work_on` of the recording placer follows `hold` and
    `release`; the registry keeps a silent host the placer holds work on."""
    var fx = fixture(4)
    _ = fx.join("a", "t")
    var a = host("a")
    assert_false(fx.placer.holds_work_on(a))
    fx.placer.hold(a)
    assert_true(fx.placer.holds_work_on(a))
    fx.placer.release(a)
    assert_false(fx.placer.holds_work_on(a))


def main() raises:
    test_the_placer_is_told_of_hellos_and_beats()
    test_a_pool_that_books_whole_memory_tells_the_placer_the_whole_and_reports_the_percent()
    test_a_host_the_registry_forgets_is_told_gone()
    test_a_placer_that_ignores_gone_hosts_leaves_their_removal_as_it_was()
    test_the_placer_is_told_the_memory_of_the_running_jobs_of_each_beat_that_is_not_late()
    test_the_placer_is_asked_what_it_holds_on_a_host()
    print("test_placer_hooks: PASS")
