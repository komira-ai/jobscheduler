# =============================================================================
# testing_seen.mojo: what the tests of the passes after a heartbeat, of the job tables a pass keeps and of the walk a pass resumes share: a sink that records what a pass tells, the hosts a pass is offered, and a placer over two hosts with job tables on the in-memory store.
#
# The port of `Failures`, `Offered`, `Rig` and `reading` of crates/js-sched-placer/src/jobs_seen_tests.rs, of `Told` of jobs_seen_class_tests.rs and jobs_seen_submit_tests.rs and of `Examined` of jobs_resume_tests.rs.
#
# Differences from Rust:
#
#   - The four sinks are one, `Sink`, a shared handle (a copy tells the same record) that records everything a pass can tell it: the writes that failed, the counts of queued jobs examined, where each pass took the tables from, the classes of the jobs placed and how many were placed with no class. It is both the `PassMetrics` and the `JobStarts` of a pass and hands no start on.
#   - A `Rig` method that runs a pass takes `mut self`: the pass takes the job store as `mut`.
#   - The placer's clock is a `ManualClock` kept in the rig, at zero.
#   - `Rig.other_store` is Rust's `JobStore::new(Arc::clone(&rig.tables.store), RandomIds)`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import ClientName, JobClass, JobStore, JobStoreError, Needs, NewJob, RandomIds
from js_jobs.store.jobs import Inserted
from js_types import JobId
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources
from js_types.cordon import Asker
from js_whole import WholeNodeConfig
from js_types.sched.usage import NodeLoad

from .engine import Settings
from .oldest import OldestQueued
from .pass_sinks import JobHosts, JobStarts, PassMetrics, TablesFrom
from .placer import SchedPlacer
from .placer_passes import place_jobs_if_changed, place_jobs_with
from .room import OpenHost
from .seen import Tables as KeptTables
from .placer_seen import tables_of
from .testing import Tables, host, spec_of
from .testing_engine import candidate, submit_needs
from .testing_store import Read, TestStore


struct _Told(Movable):
    var failed: Int
    var examined: List[Int]
    var from_: List[TablesFrom]
    var classes: List[JobClass]
    var plain: Int

    def __init__(out self):
        self.failed = 0
        self.examined = List[Int]()
        self.from_ = List[TablesFrom]()
        self.classes = List[JobClass]()
        self.plain = 0


struct Sink(PassMetrics, JobStarts, Copyable, Movable):
    """What a pass told: the writes that failed, the counts of queued jobs it examined, where it took the job tables from, the classes of the jobs it placed and how many it placed with no class. A copy tells the same record. It hands no start on."""

    var _cell: ArcPointer[_Told]

    def __init__(out self):
        """A sink that was told nothing."""
        self._cell = ArcPointer[_Told](_Told())

    def job_placed(self, waited_ns: UInt64):
        """Counts a placement told with no class."""
        self._cell[].plain += 1

    def job_placed_as(self, waited_ns: UInt64, class_: JobClass):
        """Keeps the class of a placement."""
        self._cell[].classes.append(class_)

    def store_write_failed(self):
        """Counts a write that did not commit."""
        self._cell[].failed += 1

    def jobs_examined(self, count: Int):
        """Keeps how many queued jobs a pass examined."""
        self._cell[].examined.append(count)

    def job_tables(self, source: TablesFrom):
        """Keeps where a pass took the job tables from."""
        self._cell[].from_.append(source)

    def placed(self, job: JobId, host: HostId):
        """Hands no start on."""
        pass

    def tainted(self, host: HostId, job: JobId):
        """Keeps no taint."""
        pass

    def failed(self) -> Int:
        """How many writes of the passes failed."""
        return self._cell[].failed

    def examined(self) -> List[Int]:
        """The counts of queued jobs the passes told they examined, in order."""
        return self._cell[].examined.copy()

    def take_tables_from(self) -> List[TablesFrom]:
        """Where the passes took the tables from since the last call, taken."""
        var out = self._cell[].from_.copy()
        self._cell[].from_ = List[TablesFrom]()
        return out^

    def take_examined(self) -> List[Int]:
        """What the passes told they examined since the last call, taken."""
        var out = self._cell[].examined.copy()
        self._cell[].examined = List[Int]()
        return out^

    def classes(self) -> List[JobClass]:
        """The classes of the placements told with one, in order."""
        return self._cell[].classes.copy()

    def plain(self) -> Int:
        """How many placements were told with no class."""
        return self._cell[].plain


struct Offered(Copyable, Movable):
    """The hosts a pass is offered, the hosts that said hello, the hosts a taint closes and the pool's whole-node settings."""

    var open: OrderedMap[HostId, OpenHost]
    """The hosts open to jobs."""
    var hello: List[HostId]
    """The hosts that said hello: a sorted set."""
    var tainted: List[HostId]
    """The hosts a taint closes: a sorted set."""
    var whole: Optional[WholeNodeConfig]
    """The pool's whole-node settings."""

    def __init__(out self):
        """No host, no settings."""
        self.open = OrderedMap[HostId, OpenHost]()
        self.hello = List[HostId]()
        self.tainted = List[HostId]()
        self.whole = Optional[WholeNodeConfig]()

    @staticmethod
    def both() raises -> Self:
        """The hosts `a` and `b`, open and having said hello, with no whole-node settings."""
        var out = Self()
        for name in ["a", "b"]:
            out.open.insert(host(name), OpenHost())
            out.hello.append(host(name))
        return out^

    def hosts(self) -> JobHosts:
        """What a pass is given."""
        return JobHosts(self.open.copy(), self.hello.copy(), self.tainted.copy(), self.whole.copy())


def reading(seq: UInt64) -> NodeLoad:
    """A load reading of a host, the `seq`-th of its agent."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 1_000_000
    return load^


def ids_of(names: List[String]) raises -> List[JobId]:
    """The job ids named by `names`."""
    var out = List[JobId]()
    for name in names:
        out.append(JobId.parse(name))
    return out^


def same_ids(a: List[JobId], b: List[JobId]) -> Bool:
    """Whether two lists hold the same ids in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct Rig(Movable):
    """A placer whose registry told it of the hosts `a` and `b` (8 cores each), and job tables."""

    var clock: ManualClock
    """The placer's clock, at zero."""
    var placer: SchedPlacer[ManualClock]
    """The placer."""
    var tables: Tables
    """The job tables on the in-memory store."""
    var sink: Sink
    """What the passes told."""

    def __init__(out self) raises:
        """The placer, told of two hosts, and empty job tables."""
        self.clock = ManualClock()
        self.placer = SchedPlacer[ManualClock](Settings(), self.clock.copy())
        for name in ["a", "b"]:
            self.placer.host_up(host(name), candidate(name, List[UInt64]()).shape)
        self.tables = Tables()
        self.sink = Sink()

    def beat(mut self, offered: Offered) raises JobStoreError -> Optional[List[JobId]]:
        """A pass after a heartbeat over `offered`: the jobs it placed, or none when it was skipped."""
        return place_jobs_if_changed(self.placer, self.tables.jobs, offered.hosts(), self.sink.copy(), self.sink.copy())

    def ran(mut self, offered: Offered, placed: List[String]) raises:
        """`beat`, which ran and placed `placed`."""
        var ran = self.beat(offered)
        assert_true(Bool(ran), "the pass did not run")
        assert_true(same_ids(ran.value(), ids_of(placed)), "the pass placed other jobs than " + String(len(placed)))

    def skipped(mut self, offered: Offered) raises:
        """`beat`, which was skipped and read nothing of the store."""
        _ = self.tables.store[].take_reads()
        assert_true(not Bool(self.beat(offered)), "the pass ran")
        assert_equal(len(self.tables.store[].take_reads()), 0, "a skipped pass read the store")

    def tick(mut self, offered: Offered) raises -> List[JobId]:
        """A pass of the tick (which always runs) over `offered`: the jobs it placed."""
        return place_jobs_with(self.placer, self.tables.jobs, offered.hosts(), self.sink.copy(), self.sink.copy())

    def cordon(self, name: String) raises:
        """Cordons `name`, a host no pass is offered: a change of the cordons, which the next pass reads again."""
        _ = self.tables.jobs.cordon_host(host(name), UInt64(600) * 1_000_000_000, Asker.Unnamed())

    def queue_whole_cores(self, id: String) raises:
        """Records the queued job `id` asking for every core of a host."""
        var cores = Resources.new(8000, UInt64(1) << 30, 0, Optional[String]())
        _ = submit_needs(self.tables, id, Needs.shape(cores^), 600)

    def submit_on(self, jobs: JobStore[TestStore, RandomIds], name: String, millis: UInt64, priority: Int32) raises -> Inserted:
        """Records the queued job `name` at `priority`, asking for `millis` thousandths of a core, on `jobs`: what the store answered."""
        var cores = Resources.new(millis, UInt64(1) << 30, 0, Optional[String]())
        var new = NewJob(
            id=Optional[JobId](JobId.parse(name)),
            spec=spec_of(Needs.shape(cores^), 600),
            priority=priority,
            client=Optional[ClientName](),
        )
        return jobs.insert_queued(new)

    def submit(self, name: String, millis: UInt64, priority: Int32) raises -> Inserted:
        """`submit_on` this server's job store."""
        return self.submit_on(self.tables.jobs, name, millis, priority)

    def other_store(self) raises -> JobStore[TestStore, RandomIds]:
        """The job store of another server over the same store."""
        return JobStore[TestStore, RandomIds].new(self.tables.store, RandomIds())

    def kept(mut self) raises JobStoreError -> KeptTables:
        """The job tables of a read now, as the placer keeps them (no pass runs)."""
        return tables_of(self.placer, self.tables.jobs, self.sink.copy())[0].copy()

    def taken(mut self) raises JobStoreError -> Tuple[KeptTables, UInt64]:
        """The job tables taken now, with the count of the changes of what they hold."""
        return tables_of(self.placer, self.tables.jobs, self.sink.copy())

    def table_reads(self) -> List[Read]:
        """The scans of the four job tables since the last call: the queued jobs, the live allocations, the marks and the cordons."""
        var out = List[Read]()
        for read in self.tables.store[].take_reads():
            if read.is_scan() and (
                read.key == "idx/job/queued/"
                or read.key == "idx/alloc/host/"
                or read.key == "mark/"
                or read.key == "cordon/"
            ):
                out.append(read.copy())
        return out^
