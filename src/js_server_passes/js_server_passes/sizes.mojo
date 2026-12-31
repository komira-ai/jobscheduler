# =============================================================================
# sizes.mojo: what the server teaches the history the jobs that book nothing
# are sized from (`docs/design/sizing.md` section 7.7): every ended job its job
# store still holds, in the order they were freed, so that a restart forgets no
# size the store's retention keeps. Each pass teaches the jobs it sees freed.
#
# The port of crates/js-lease-server/src/job_sizes.rs: `Taught`, `Sizes`,
# `begin`, `Sizes::teach`, `Sizes::stop` and `Taught::classes`.
#
# A start that finds the sizes the last server kept in the store loads them
# instead (`begin`, `load_sizes`) and teaches nothing: its first pass sizes
# every job as that server did. Otherwise it begins the teaching (`begin`,
# `begin_teaching`), which reads the live allocations and the runs of the
# newest freed allocations, at most `BRIDGE_PAGES` pages of them, so what it
# reads is set by the jobs running and that bound, not by the history the store
# keeps. The ended jobs are read after that, a page at a time, oldest free
# first (`Sizes.teach`), and each page is taught as it is read and then
# dropped. A stop of the server (`Sizes.stop`) ends the read at the next page.
# The line that says the history is taught names the ended jobs taught, the
# pages read, the newest runs the start read (`bridged`) and the seconds since
# the start (`took_secs`). How the teaching ended (`Taught`) is what the
# readiness gate is told.
#
# Differences from the Rust code:
# - `SchedPlacer` is the `JobSizes` of js_placer, and its clock is the farm
#   time the caller gives: `begin` and `Sizes.teach` take the `JobSizes` and
#   `now` (a `FarmTime`) where Rust holds the placer behind an `Arc` and reads
#   `placer.now()`. `Sizes` holds the teaching alone.
# - `Sizes.teach` takes `mut self`, as Rust's takes the teaching out of its
#   mutex; `stop` takes `self`: the stop flag is an atomic cell the copies of
#   the handle `Sizes.stopper` gives share, so a server stopping can set it
#   while the pass lane reads.
# - `spawn`, which runs `teach` on a blocking thread and tells the readiness
#   gate, is not ported: the thread is the pass lane's (js_server) and the gate
#   is the server's. The caller calls `teach` and tells the gate the `Taught`.
# - Lines go to the `PlaceLog` of the `JobSizes` (js_placer.log), with the
#   target `js_lease_server::job_sizes`, in the order of the fields Rust gives.
# - Public here: Mojo has no crate privacy.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI32
from js_jobs import IdSource, JobStore, JobStoreError
from js_placer import BRIDGE_PAGES, JobSizes, Teaching, begin_teaching, load_sizes
from js_placer import teach as teach_sizes
from js_placer.log import LogField, LogLevel
from js_placer.sizes_teach_on import read_page
from js_state import Store
from js_types.sched import FarmTime

# The target of the lines of this module, as the Rust module path names it.
comptime _TARGET: String = "js_lease_server::job_sizes"

comptime _SECOND_NS: UInt64 = 1_000_000_000


@fieldwise_init
struct Taught(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a teaching of the ended jobs ended (`Sizes.teach`)."""

    var _v: UInt8
    var _classes: Int

    # No teaching was begun and none failed: the server keeps no job tables, it
    # loaded the sizes the last server kept in the store, or the teaching was
    # taught already.
    comptime Nothing = Taught(_v=0, _classes=0)
    # The start's read of the live allocations failed, so no teaching was
    # begun.
    comptime AllocationsUnread = Taught(_v=1, _classes=0)
    # A read of the ended jobs failed: the sizes learn from the jobs that end
    # from now on.
    comptime EndedUnread = Taught(_v=2, _classes=0)
    # The server stopped before the ended jobs were read.
    comptime Stopped = Taught(_v=3, _classes=0)

    @staticmethod
    def read(classes: Int) -> Self:
        """Every ended job was read and taught; `classes` of them taught a
        class a memory sample."""
        return Self(_v=4, _classes=classes)

    def classes(self) -> Int:
        """The ended jobs that taught a class a memory sample: 0 unless they
        were all read."""
        if self._v == 4:
            return self._classes
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v and self._classes == other._classes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name, and the count of `read`."""
        if self._v == 0:
            writer.write("Nothing")
        elif self._v == 1:
            writer.write("AllocationsUnread")
        elif self._v == 2:
            writer.write("EndedUnread")
        elif self._v == 3:
            writer.write("Stopped")
        else:
            writer.write("Read { classes: ", self._classes, " }")


struct _StopCell(Movable):
    """Whether the server is stopping, set from any thread."""

    var stopping: AtomicI32

    def __init__(out self):
        self.stopping = AtomicI32(Int32(0))


@fieldwise_init
struct Stopper(Copyable, Movable):
    """A handle on the stop flag of a `Sizes`: a copy sets the same flag."""

    var _cell: ArcPointer[_StopCell]

    def stop(self):
        """Ends the read of `Sizes.teach` at its next page."""
        self._cell[].stopping.store(Int32(1))


struct Sizes(Movable):
    """The teaching of the ended jobs a start began and the server has not yet
    taught, and whether the server is stopping."""

    # The teaching begun; none before a start began one, when its start could
    # not, and once it is taught.
    var _begun: Optional[Teaching]
    # Whether the server is stopping, which ends the read at its next page.
    var _stop: ArcPointer[_StopCell]
    # Whether the start's read of the live allocations failed, so that none was
    # begun.
    var _unread: Bool

    def __init__(out self):
        """No teaching begun and none failed: the server keeps no job tables
        (Rust's `Default`)."""
        self._begun = Optional[Teaching]()
        self._stop = ArcPointer[_StopCell](_StopCell())
        self._unread = False

    def stopper(self) -> Stopper:
        """A handle that stops this teaching from another thread."""
        return Stopper(self._stop.copy())

    def stop(self):
        """Ends the read of `Sizes.teach` at its next page: what a stop of the
        server does."""
        self._stop[].stopping.store(Int32(1))

    def teach[
        S: Store, I: IdSource
    ](mut self, jobs: JobStore[S, I], mut sizes: JobSizes, now: FarmTime) -> Taught:
        """Reads every ended job of the teaching begun, a page at a time,
        teaching each page as it is read (`read_page`), and then teaches
        `sizes` that history and the runs the passes held meanwhile
        (`js_placer.teach`) at `now`; answers how it ended, with how many
        taught a class a memory sample when every page was read (a job that
        ended with no usage is not counted). A read that fails, or a stop, is
        logged and teaches the held runs alone, as a start whose read failed
        did; the passes teach what they free from then on. With no teaching
        begun, or once it is taught, it does nothing and answers
        `Taught.Nothing`, or `Taught.AllocationsUnread` when the start's read
        failed."""
        if not self._begun:
            if self._unread:
                return Taught.AllocationsUnread
            return Taught.Nothing
        var teaching = self._begun.take()
        var failure = Optional[JobStoreError]()
        var stopped = False
        var more = True
        while more:
            if self._stop[].stopping.load() != 0:
                stopped = True
                break
            try:
                more = read_page(teaching, jobs, sizes)
            except e:
                failure = Optional[JobStoreError](e^)
                break
        var pages = teaching.pages()
        var bridged = teaching.bridged()
        var begun_at = teaching.begun_at()
        var taught = teach_sizes(sizes, teaching^, now)
        var took_secs = now.saturating_duration_since(begun_at) // _SECOND_NS
        if failure:
            var fields = List[LogField]()
            fields.append(LogField("error", String(failure.value())))
            fields.append(LogField("pages", String(pages)))
            sizes.log.say(
                LogLevel.Warn,
                _TARGET,
                "the ended jobs were not read: the job sizes learn from the jobs that end from now on",
                fields,
            )
            return Taught.EndedUnread
        if stopped:
            var fields = List[LogField]()
            fields.append(LogField("pages", String(pages)))
            sizes.log.say(
                LogLevel.Info,
                _TARGET,
                "the server stopped before the ended jobs were read: their runs were not taught",
                fields,
            )
            return Taught.Stopped
        var fields = List[LogField]()
        fields.append(LogField("taught", String(taught)))
        fields.append(LogField("pages", String(pages)))
        fields.append(LogField("bridged", String(bridged)))
        fields.append(LogField("took_secs", String(took_secs)))
        sizes.log.say(
            LogLevel.Info,
            _TARGET,
            "the job sizes were taught the runs of the ended jobs",
            fields,
        )
        return Taught.read(taught)


def begin[
    S: Store, I: IdSource
](jobs: JobStore[S, I], mut sizes: JobSizes, now: FarmTime) -> Sizes:
    """Loads the job sizes the last server kept in the store (`load_sizes`), so
    the first pass sizes every job as that server did, and begins no teaching;
    with none to load (or a load that fails, which is logged), begins the
    teaching of the ended jobs of `jobs` to `sizes` (`begin_teaching`, at
    `now`): reads the live allocations, and the runs of the newest
    `BRIDGE_PAGES` pages of freed allocations at most, which the jobs placed
    before the ended jobs are taught are sized from. A read of the live
    allocations that fails is logged, and the server starts with no history:
    every class books its cold size until its jobs run again, which is what a
    server with an empty store does, so the start is not refused for it."""
    var loaded = Optional[JobStoreError]()
    try:
        var found = load_sizes(jobs, sizes)
        if found:
            var fields = List[LogField]()
            fields.append(LogField("summaries", String(found.value().summaries)))
            fields.append(LogField("classes", String(found.value().classes)))
            fields.append(LogField("unread", String(found.value().unread)))
            fields.append(LogField("live", String(found.value().live)))
            fields.append(LogField("writes", String(found.value().writes).lower()))
            sizes.log.say(
                LogLevel.Info,
                _TARGET,
                "the job sizes were loaded from the store: the first pass sizes every job as the last server did",
                fields,
            )
            return Sizes()
    except e:
        loaded = Optional[JobStoreError](e^)
    if loaded:
        var fields = List[LogField]()
        fields.append(LogField("error", String(loaded.value())))
        sizes.log.say(
            LogLevel.Warn,
            _TARGET,
            "the job sizes kept in the store were not read: they are taught from the ended jobs",
            fields,
        )
    var begun = Sizes()
    try:
        begun._begun = Optional[Teaching](
            begin_teaching(jobs, sizes, now, BRIDGE_PAGES)
        )
    except e:
        var fields = List[LogField]()
        fields.append(LogField("error", String(e)))
        sizes.log.say(
            LogLevel.Warn,
            _TARGET,
            "the live allocations were not read: every job class starts at its cold size",
            fields,
        )
        begun._unread = True
    return begun^
