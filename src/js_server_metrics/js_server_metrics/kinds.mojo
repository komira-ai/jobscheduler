# =============================================================================
# kinds.mojo: the closed sets the events of the metrics name: how an attempt
# that retries ended, what changed of a host's start streak, a phase of a
# submit, an agent route, a kind of placement pass, where a pass took the job
# tables from, the class of a placed job and how a job that met a memory kill
# came out.
#
# The port of `RetryOutcome`, `StreakChange` (streak.rs), `SubmitPhase`,
# `AgentRoute`, `TablesFrom` (the placer's engine), `PlacementPass`,
# `PassJobs` (requests.rs) and the labels of `ends.rs` of
# crates/js-lease-server/src/metrics.rs and its directory.
#
# Differences from the Rust code:
# - Each enum is a struct of one byte with a `comptime` member per variant, as
#   the neighbouring packages write one. `slot()` is the index the recorder
#   keeps its counter at, which is also the order the text writes them in.
# - `PlacedClass` holds the three classes that have a family of their own and
#   `PlacedClass.Other` for `Default` and `Target`, which Rust counts in no
#   class family: the package sits below `js_jobs`, so the caller names the
#   class.
# - `MemoryEnd` is the outcome half of `ends::memory_labels`, which the caller
#   works out from the job's record (the package sits below `js_jobs`).
# =============================================================================


@fieldwise_init
struct RetryOutcome(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """How an attempt that retries ended: the label of
    `js_job_retries_total`."""

    var _v: UInt8

    # The attempt failed to start for a cause of its host.
    comptime StartFailed = RetryOutcome(_v=0)
    # The attempt's host was lost.
    comptime HostLost = RetryOutcome(_v=1)
    # The kernel killed the attempt at its own memory limit, and the service
    # ran the job again with more memory, outside its retry policy.
    comptime Memory = RetryOutcome(_v=2)
    # The kernel ended the attempt for its host's memory, which retries outside
    # the job's retry policy.
    comptime HostMemory = RetryOutcome(_v=3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def slot(self) -> Int:
        """The place of the outcome in the order the text writes them."""
        return Int(self._v)

    def label(self) -> String:
        """The outcome as the metric spells it: `start-failed`, `host-lost`,
        `memory` or `host-memory`."""
        if self._v == 0:
            return String("start-failed")
        if self._v == 1:
            return String("host-lost")
        if self._v == 2:
            return String("memory")
        return String("host-memory")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the outcome, as Rust's `Debug` does."""
        if self._v == 0:
            writer.write("StartFailed")
        elif self._v == 1:
            writer.write("HostLost")
        elif self._v == 2:
            writer.write("Memory")
        else:
            writer.write("HostMemory")


@fieldwise_init
struct StreakChange(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What changed of a host's start streak: the label `change` of
    `js_host_start_streak_total`."""

    var _v: UInt8

    # The host is held back from placement.
    comptime HeldBack = StreakChange(_v=0)
    # The probe job sent to the held-back host was refused.
    comptime ProbeRefused = StreakChange(_v=1)
    # The held-back host started a job, and takes placements again.
    comptime Recovered = StreakChange(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def label(self) -> String:
        """The change as the metric spells it: `held-back`, `probe-refused`
        or `recovered`."""
        if self._v == 0:
            return String("held-back")
        if self._v == 1:
            return String("probe-refused")
        return String("recovered")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the change, as Rust's `Debug` does."""
        if self._v == 0:
            writer.write("HeldBack")
        elif self._v == 1:
            writer.write("ProbeRefused")
        else:
            writer.write("Recovered")


@fieldwise_init
struct SubmitPhase(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A phase of a `SubmitJob` call: the label of `js_submit_phase_seconds`.
    A call is timed in each phase it reaches, whatever the phase's answer, and
    in no other."""

    var _v: UInt8

    # The checks of the submitted job, with no I/O.
    comptime Validation = SubmitPhase(_v=0)
    # The read of the job's id in the job tables, for a job with an id.
    comptime Get = SubmitPhase(_v=1)
    # The question whether anything could ever serve the job, for a job not
    # yet held.
    comptime Admission = SubmitPhase(_v=2)
    # Of the insert of the job as queued, the time spent getting connections of
    # the store's pool.
    comptime InsertCheckout = SubmitPhase(_v=3)
    # Of the insert of the job as queued, the rest.
    comptime InsertTransaction = SubmitPhase(_v=4)
    # The placer told of the job the commit recorded.
    comptime NoteInserted = SubmitPhase(_v=5)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def slot(self) -> Int:
        """The place of the phase in the order the text writes them."""
        return Int(self._v)


@fieldwise_init
struct AgentRoute(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """An agent route whose body is read whole and held to the cap: the label
    of `js_agent_bodies_too_large_total`."""

    var _v: UInt8

    # `POST /v1/agent/hello`.
    comptime Hello = AgentRoute(_v=0)
    # `POST /v1/agent/heartbeat`.
    comptime Heartbeat = AgentRoute(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def slot(self) -> Int:
        """The place of the route in the order the text writes them."""
        return Int(self._v)


@fieldwise_init
struct PlacementPass(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The kind of a placement pass: the label `pass` of the families of the
    placement passes."""

    var _v: UInt8

    # The tick's pass, run whatever changed.
    comptime Always = PlacementPass(_v=0)
    # A submit's or a heartbeat's pass, skipped when nothing it depends on
    # changed.
    comptime IfChanged = PlacementPass(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def slot(self) -> Int:
        """The place of the kind in the order the text writes them."""
        return Int(self._v)


@fieldwise_init
struct TablesFrom(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Where a pass over the queued jobs took the job tables from: the label
    `from` of `js_job_tables_total`."""

    var _v: UInt8

    # Read from the store.
    comptime Store = TablesFrom(_v=0)
    # Kept from the last read, with no write since.
    comptime Kept = TablesFrom(_v=1)
    # Kept with the jobs this server's submits recorded since added to them.
    comptime Submitted = TablesFrom(_v=2)
    # Brought up to date from the store's feed with the rows that changed.
    comptime Changed = TablesFrom(_v=3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def slot(self) -> Int:
        """The place of the source in the order the text writes them."""
        return Int(self._v)


@fieldwise_init
struct PlacedClass(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The priority class of a placed job, as the queue-wait families split
    it: the three that have a family of their own, and the others, which are
    counted in none."""

    var _v: UInt8

    # A release job.
    comptime Release = PlacedClass(_v=0)
    # A pull request's check.
    comptime PrCheck = PlacedClass(_v=1)
    # A merge queue's job.
    comptime MergeQueue = PlacedClass(_v=2)
    # `Default` and `Target`: in no class family.
    comptime Other = PlacedClass(_v=3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def slot(self) -> Int:
        """The place of the class; 3 for one with no family."""
        return Int(self._v)


@fieldwise_init
struct MemoryEnd(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How a job that met a kernel kill of one kind for memory came out: the
    label `outcome` of `js_job_memory_ends_total`, or that it met none of the
    kind."""

    var _v: UInt8

    # The job met no kill of this kind.
    comptime Never = MemoryEnd(_v=0)
    # The kill ended the job.
    comptime Final = MemoryEnd(_v=1)
    # A killed attempt was run again and the job then ended any other way.
    comptime RetriedFailed = MemoryEnd(_v=2)
    # A killed attempt was run again and the job then succeeded.
    comptime RetriedSucceeded = MemoryEnd(_v=3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def slot(self) -> Int:
        """The place of the outcome in the order the text writes them (`final`,
        `retried-failed`, `retried-succeeded`); -1 for `Never`."""
        return Int(self._v) - 1
