# =============================================================================
# test_jobs_shell.mojo: the scaler's demand and busy hosts read from the job
# tables through the shell, over a fake world: a queued job launches one machine
# and is held to it, a host with a live job allocation is never idled, a
# whole-host job launches one machine of the pool's shape, a registry lease alone
# is not busy, and a tick that cannot read the tables does nothing.
#
# The port of crates/js-lease-server/tests/scaler/jobs.rs (eight tests) over the
# recording fake of `js_scaler_shell.testing`. Time is a `ManualClock`; nothing
# sleeps. (`test_jobs.mojo` is the unit tests of `jobs.mojo`; this file is the
# shell's use of them.)
#
# Catches: a queued job the scaler does not see (nothing launched) and a job
# counted again at every tick (a machine each), a machine on its way counted for a
# job it was not launched for (which leaves that job without a machine until the
# first one boots), a host that runs only job allocations read as idle (taken down
# under the running job), a whole-host job read as a job of no size (the smallest
# machine launched), a whole-host allocation not counted as work, a booked lease
# read as work (a machine nothing runs on kept), an allocation not read as work, a
# machine launched for a job that already has a host, a failed read of the tables
# taken as no demand and no host in use (which drains hosts under running jobs),
# a new host idled before the engine places the job it was launched for, and a
# reservation that outlives the job.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_jobs import Booked, Needs
from js_scaler import Phase, Records
from js_scaler_shell.testing import (
    StdRig,
    acquired,
    allocation,
    allocation_of,
    count_prefix,
    has,
    job,
    job_with,
    joined,
    live,
    mins,
    offer,
    record,
    records_of,
    rig,
    secs,
    spec_of,
    view,
)
from js_types import Accelerator, LeaseId, Model, Resources, accelerator_of


def _drained(r: StdRig, host: String) -> Bool:
    """Whether the shell asked the registry to drain `host`."""
    return has(r.log(), "Drain:" + host)


def test_queued_job_drives_one_acquire() raises:
    """(ported) With no host and one queued job, one tick issues exactly one
    acquire (no registry lease exists to stand for the job), and the next ticks,
    with the launch still on its way, issue no other."""
    var r = rig(Records(), live())
    r.world[].queued = [job("j1")]
    r.tick()
    assert_equal(len(acquired(r)), 1)
    for _ in range(3):
        r.advance(secs(5))
        r.tick()
    assert_equal(len(acquired(r)), 1)
    var state = r.scaler.state()
    assert_equal(len(state.records.instances), 1)
    assert_true(state.records.instances[0].phase == Phase.Booting)


def test_a_machine_on_its_way_is_held_for_the_job_it_was_launched_for() raises:
    """(ported) While the machine launched for one queued job is on its way, a
    second queued job that the same machine would fit gets a machine of its own at
    the next tick: the first machine is held for the first job."""
    var r = rig(Records(), live())
    r.world[].queued = [job("j1")]
    r.tick()
    r.world[].queued = [job("j1"), job("j2")]
    r.advance(secs(5))
    r.tick()
    assert_equal(len(acquired(r)), 2)
    r.advance(secs(5))
    r.tick()
    assert_equal(len(acquired(r)), 2)


def test_running_allocation_host_never_idled() raises:
    """(ported) A registered host with one live job allocation and no registry
    lease is never drained or released, with the clock moved far past the pool's
    idle time, and the same host with no allocation is drained once it has been
    quiet for that time."""
    var r = rig(records_of(record("js-busy", Phase.Registered)), live())
    r.world[].hosts = [view("js-busy")]
    r.world[].live = [allocation("j-running", "js-busy")]
    for _ in range(12):
        r.tick()
        r.advance(mins(60))
    assert_false(_drained(r, "js-busy"), joined(r.log()))
    assert_equal(count_prefix(r.log(), "release:"), 0)

    r.world[].live.clear()
    r.tick()
    r.advance(mins(10))
    r.tick()
    assert_true(_drained(r, "js-busy"), joined(r.log()))


def _sized(id: String, cpu_millis: UInt64, gib: UInt64, gpus: UInt32, price: UInt64) raises -> Offer:
    """An offer like `offer` named `id`, with `cpu_millis`, `gib` GiB, `gpus` a10s
    and `price`."""
    var made = offer()
    made.id = id.copy()
    made.cpu_millis = cpu_millis
    made.memory_bytes = gib << 30
    made.accelerator = Optional[Accelerator](
        accelerator_of(Model.parse("nvidia-a10"), gpus, Optional[UInt64]())
    )
    made.price_cents_per_hour = Optional[UInt64](price)
    return made^


def _three() raises -> List[Offer]:
    var out = List[Offer]()
    out.append(_sized("small", 2000, 8, 1, 20))
    out.append(_sized("x", 8000, 64, 1, 60))
    out.append(_sized("big", 32000, 256, 4, 200))
    return out^


def _offer_ids(r: StdRig) -> List[String]:
    var out = List[String]()
    for each in r.world[].machines:
        out.append(each.offer.copy())
    return out^


def test_whole_host_job_launch_sized_to_shape() raises:
    """(ported) A queued whole-host job, in a pool whose floor is eight cores, 32
    GiB and one a10, launches exactly one machine of the offer that brings that
    shape (`x`), not the cheaper smaller one a share job takes, nor the larger one,
    nor a second machine at the next ticks; and once the job is allocated the whole
    host on that machine's host, the host reads busy and is not drained."""
    var share = rig(Records(), live())
    share.world[].offers = _three()
    share.world[].queued = [job("j-share")]
    share.tick()
    var launched = _offer_ids(share)
    assert_equal(len(launched), 1)
    assert_equal(launched[0], "small")

    var r = rig(Records(), live())
    r.world[].offers = _three()
    r.world[].whole_host.resources = Resources.new(
        8000, 32 * (UInt64(1) << 30), 1, Optional[String]("nvidia-a10")
    )
    r.world[].queued = [job_with("j-whole", spec_of(Needs.whole_host()))]
    for _ in range(3):
        r.tick()
        r.advance(secs(5))
    launched = _offer_ids(r)
    assert_equal(len(launched), 1, joined(r.log()))
    assert_equal(launched[0], "x")
    var name = acquired(r)[0]

    r.world[].hosts = [view(name)]
    r.tick()
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)
    r.world[].queued.clear()
    r.world[].live = [allocation_of("j-whole", name, Booked.whole_host())]
    for _ in range(6):
        r.advance(mins(60))
        r.tick()
    assert_false(_drained(r, name), joined(r.log()))
    assert_equal(len(acquired(r)), 1)


def test_a_lease_alone_no_longer_counts_as_busy() raises:
    """(ported) A lease the registry books on a registered host does not make it
    busy: with no job allocation on it the host is drained as idle, however long
    the ticks go on; with a live job allocation on it, the lease still booked, it
    is never drained."""
    var idle = rig(records_of(record("js-leased", Phase.Registered)), live())
    var leased = view("js-leased")
    leased.lease = Optional[LeaseId](LeaseId.new(1, 1))
    idle.world[].hosts = [leased.copy()]
    for _ in range(6):
        idle.tick()
        if _drained(idle, "js-leased"):
            break
        idle.advance(mins(60))
    assert_true(_drained(idle, "js-leased"), joined(idle.log()))

    var working = rig(records_of(record("js-leased", Phase.Registered)), live())
    working.world[].hosts = [leased^]
    working.world[].live = [allocation("j1", "js-leased")]
    for _ in range(3):
        working.tick()
        working.advance(mins(30))
    assert_false(_drained(working, "js-leased"), joined(working.log()))


def test_a_job_placed_between_the_reads_waits_for_nothing() raises:
    """(ported) A job read queued and also found among the live allocations (it was
    placed between the two reads) is no demand: nothing is launched, and its host
    is busy."""
    var r = rig(records_of(record("js-placed", Phase.Registered)), live())
    r.world[].hosts = [view("js-placed")]
    r.world[].queued = [job("j1")]
    r.world[].live = [allocation("j1", "js-placed")]
    for _ in range(3):
        r.tick()
        r.advance(mins(30))
    assert_equal(len(acquired(r)), 0)
    assert_false(_drained(r, "js-placed"), joined(r.log()))


def test_a_tick_that_cannot_read_the_job_tables_does_nothing() raises:
    """(ported) A tick whose read of the job tables fails makes no call and writes
    nothing, with a job waiting and an idle host past its idle time, and leaves the
    heartbeat where it was; and the next tick, with the tables readable again,
    launches for the job."""
    var r = rig(records_of(record("js-idle", Phase.Registered)), live())
    var busy = view("js-idle")
    busy.claim = None
    r.world[].hosts = [busy^]
    r.world[].queued = [job("j1")]
    r.world[].jobs_fail = True
    for _ in range(3):
        r.tick()
        r.advance(mins(30))
    assert_equal(len(r.log()), 0)
    assert_false(Bool(r.scaler.last_tick()))

    r.world[].jobs_fail = False
    r.tick()
    assert_equal(len(acquired(r)), 1)
    assert_true(Bool(r.scaler.last_tick()))


def test_the_host_launched_for_a_job_waits_for_it_and_is_let_go_after() raises:
    """(ported) The life of a reservation through a machine's boot: the host of the
    machine launched for a queued job, once registered, is not drained while the
    job waits for the engine, however long, and a second queued job gets a machine
    of its own instead of that host; once the job is placed there the host is busy;
    and once the job is done and gone the host is drained at the pool's idle
    time."""
    var r = rig(Records(), live())
    r.world[].queued = [job("j1")]
    r.tick()
    var name = acquired(r)[0]
    r.world[].hosts = [view(name)]
    r.advance(secs(5))
    r.tick()
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)
    for _ in range(4):
        r.advance(mins(30))
        r.tick()
    assert_false(_drained(r, name), joined(r.log()))
    assert_equal(len(acquired(r)), 1)

    r.world[].queued = [job("j1"), job("j2")]
    r.advance(secs(5))
    r.tick()
    assert_equal(len(acquired(r)), 2)

    r.world[].queued = [job("j2")]
    r.world[].live = [allocation("j1", name)]
    r.advance(mins(30))
    r.tick()
    assert_false(_drained(r, name), joined(r.log()))

    r.world[].live.clear()
    r.tick()
    r.advance(mins(10))
    r.tick()
    assert_true(_drained(r, name), joined(r.log()))


def main() raises:
    test_queued_job_drives_one_acquire()
    print("test_queued_job_drives_one_acquire: PASS")
    test_a_machine_on_its_way_is_held_for_the_job_it_was_launched_for()
    print("test_a_machine_on_its_way_is_held_for_the_job_it_was_launched_for: PASS")
    test_running_allocation_host_never_idled()
    print("test_running_allocation_host_never_idled: PASS")
    test_whole_host_job_launch_sized_to_shape()
    print("test_whole_host_job_launch_sized_to_shape: PASS")
    test_a_lease_alone_no_longer_counts_as_busy()
    print("test_a_lease_alone_no_longer_counts_as_busy: PASS")
    test_a_job_placed_between_the_reads_waits_for_nothing()
    print("test_a_job_placed_between_the_reads_waits_for_nothing: PASS")
    test_a_tick_that_cannot_read_the_job_tables_does_nothing()
    print("test_a_tick_that_cannot_read_the_job_tables_does_nothing: PASS")
    test_the_host_launched_for_a_job_waits_for_it_and_is_let_go_after()
    print("test_the_host_launched_for_a_job_waits_for_it_and_is_let_go_after: PASS")
