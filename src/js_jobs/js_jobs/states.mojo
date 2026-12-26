# =============================================================================
# states.mojo: the small enums of the job tables, below every record that holds
# one: `StartFailure`, `JobState`, `may_move`, `AllocationStep`, `EndReason`,
# `SizedFrom`, `Isolation`, `ScaleMark`, `NetworkPolicy`, `DispatchKind`,
# `Exclusion`, `LostCause`, `ResultReason` and `AttemptOutcome`.
#
# The port of the enums of crates/js-jobs/src/record.rs, result.rs and
# attempt.rs, and of the codes the row codec writes for them (codec.rs and the
# codec/*_fields.rs files). Each value keeps the code the codec writes in `_v`,
# so `code()` is the byte of the row and `from_code` is its reader: a byte that
# names no value answers nothing, and the codec turns that into
# `DecodeError.newer()`, or reads it as unspecified or as the default where
# the Rust codec does. Each value writes the name of its variant, which is
# Rust's `Debug` text (the texts of `JobStoreError` use it).
#
# Differences from the Rust code:
# - An enum is a struct with a byte and `comptime` members. `JobState` and
#   `Exclusion`, which carry a payload in Rust, are a tag with the payload
#   beside it, made by `JobState.failed_to_start`, `Exclusion.backoff`,
#   `Exclusion.until` and `Exclusion.for_life`.
# - `NetworkPolicy::None` is `NetworkPolicy.Nothing` (`None` is a Mojo
#   keyword); it still writes `None`.
# - The results, attempts and records that hold these live in later modules
#   (Rust's cycle of record, result and attempt is broken here by putting the
#   enums first); `DispatchKind` is the js-jobs type and a module that also
#   imports `js_wire.DispatchKind` imports one of them under another name.
# - Only `DispatchKind` is ordered, as in Rust (`Start` before `Stop`).
# =============================================================================

from js_state import StoreTime



struct StartFailure(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Why a job did not get to run (design section 3.2). The code of a value is its place in the declaration, 0 to 4; it is also the offset of the job state codes 8 to 12 of `JobState`."""

    var _v: UInt8

    # No capacity came within the pool's maximum queue wait.
    comptime NoCapacity = StartFailure(_v=0)
    # The start did not complete within the start timeout.
    comptime StartTimeout = StartFailure(_v=1)
    # A whole-host prepare failed as often as the pool allows.
    comptime ExclusiveNotReady = StartFailure(_v=2)
    # The agent refused the job (a tainted host, a failed image fetch, a host path it does not allow), or the server did, for a start that breaks a rule of the wire.
    comptime AgentRefused = StartFailure(_v=3)
    # An input the job named could not be read on its host: the host's state, not the job's.
    comptime InputUnavailable = StartFailure(_v=4)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.NoCapacity)
        if code == 1:
            return Optional[Self](Self.StartTimeout)
        if code == 2:
            return Optional[Self](Self.ExclusiveNotReady)
        if code == 3:
            return Optional[Self](Self.AgentRefused)
        if code == 4:
            return Optional[Self](Self.InputUnavailable)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("NoCapacity")
        if self._v == 1:
            return String("StartTimeout")
        if self._v == 2:
            return String("ExclusiveNotReady")
        if self._v == 3:
            return String("AgentRefused")
        return String("InputUnavailable")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct AllocationStep(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Where an allocation is (design section 6.2). The code of a value is its place in the declaration, 0 to 2."""

    var _v: UInt8

    # The host holds, or is about to hold, the job.
    comptime Booked = AllocationStep(_v=0)
    # The job ended or a cancel was sent, and the host has not confirmed the container gone.
    comptime Releasing = AllocationStep(_v=1)
    # The container is gone (or was never made). The row is kept as history and books nothing.
    comptime Freed = AllocationStep(_v=2)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.Booked)
        if code == 1:
            return Optional[Self](Self.Releasing)
        if code == 2:
            return Optional[Self](Self.Freed)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("Booked")
        if self._v == 1:
            return String("Releasing")
        return String("Freed")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct EndReason(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Why an allocation was freed. The code of a value is its place in the declaration, 0 to 7."""

    var _v: UInt8

    # The job's process exited.
    comptime Exited = EndReason(_v=0)
    # The job was stopped at its wall limit.
    comptime WallLimit = EndReason(_v=1)
    # The job was stopped for memory.
    comptime Memory = EndReason(_v=2)
    # The job was cancelled.
    comptime Cancelled = EndReason(_v=3)
    # The provider said the host is absent.
    comptime HostAbsent = EndReason(_v=4)
    # A whole-host prepare failed before any container was made.
    comptime FailedPrepare = EndReason(_v=5)
    # The start did not complete within the start timeout.
    comptime StartTimeout = EndReason(_v=6)
    # The agent refused the start.
    comptime Refused = EndReason(_v=7)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.Exited)
        if code == 1:
            return Optional[Self](Self.WallLimit)
        if code == 2:
            return Optional[Self](Self.Memory)
        if code == 3:
            return Optional[Self](Self.Cancelled)
        if code == 4:
            return Optional[Self](Self.HostAbsent)
        if code == 5:
            return Optional[Self](Self.FailedPrepare)
        if code == 6:
            return Optional[Self](Self.StartTimeout)
        if code == 7:
            return Optional[Self](Self.Refused)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("Exited")
        if self._v == 1:
            return String("WallLimit")
        if self._v == 2:
            return String("Memory")
        if self._v == 3:
            return String("Cancelled")
        if self._v == 4:
            return String("HostAbsent")
        if self._v == 5:
            return String("FailedPrepare")
        if self._v == 6:
            return String("StartTimeout")
        return String("Refused")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct SizedFrom(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Which history sized a job that books nothing of its own. The code of a value is the byte the row codec writes, 1 to 4."""

    var _v: UInt8

    # Its own class's runs: the class has a fresh run of its own.
    comptime Class = SizedFrom(_v=1)
    # Its fallback class's runs, else its client's, in place of the cold size.
    comptime Fallback = SizedFrom(_v=2)
    # The cold size: neither its class, nor its fallback class, nor its client has a run.
    comptime Cold = SizedFrom(_v=3)
    # The whole of the most bookable memory a host has: its class's runs reach it.
    comptime OverCap = SizedFrom(_v=4)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 1:
            return Optional[Self](Self.Class)
        if code == 2:
            return Optional[Self](Self.Fallback)
        if code == 3:
            return Optional[Self](Self.Cold)
        if code == 4:
            return Optional[Self](Self.OverCap)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 1:
            return String("Class")
        if self._v == 2:
            return String("Fallback")
        if self._v == 3:
            return String("Cold")
        return String("OverCap")

    def as_str(self) -> String:
        """The name a placement's log gives it: `class`, `fallback`, `cold` or `over-cap`."""
        if self._v == 1:
            return String("class")
        if self._v == 2:
            return String("fallback")
        if self._v == 3:
            return String("cold")
        return String("over-cap")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct Isolation(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """How a job is confined on its host (design section 3.8). The code of a value is the byte the row codec writes: 0 for `Contained`, 1 for `Host`."""

    var _v: UInt8

    # In a container (or the native runtime's sandbox): the default.
    comptime Contained = Isolation(_v=0)
    # On the machine itself: the host is tainted when the job's placement commits.
    comptime Host = Isolation(_v=1)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.Contained)
        if code == 1:
            return Optional[Self](Self.Host)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("Contained")
        return String("Host")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct ScaleMark(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """The scale-down mark of a host (`hostmark/<host>`). The code of a value is the byte the row codec writes: 1 or 2."""

    var _v: UInt8

    # The host is drained: it keeps what it runs and takes nothing new.
    comptime Draining = ScaleMark(_v=1)
    # The host is being released to its provider.
    comptime Releasing = ScaleMark(_v=2)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 1:
            return Optional[Self](Self.Draining)
        if code == 2:
            return Optional[Self](Self.Releasing)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 1:
            return String("Draining")
        return String("Releasing")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct NetworkPolicy(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """What a job may reach on the network (design section 5.8). The code of a value is its place in the declaration, 0 to 2. Rust's `NetworkPolicy::None` is `NetworkPolicy.Nothing` here (`None` is a Mojo keyword); it writes `None`."""

    var _v: UInt8

    # No route out: loopback only.
    comptime Nothing = NetworkPolicy(_v=0)
    # The endpoints and resolvers the agent is configured with, and nothing else.
    comptime AllowList = NetworkPolicy(_v=1)
    # Any address except what the agent always denies.
    comptime Open = NetworkPolicy(_v=2)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.Nothing)
        if code == 1:
            return Optional[Self](Self.AllowList)
        if code == 2:
            return Optional[Self](Self.Open)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("None")
        if self._v == 1:
            return String("AllowList")
        return String("Open")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct DispatchKind(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """What a dispatch message tells a host's agent to do with one allocation. This is the js-jobs type, not the wire's `js_wire.DispatchKind`: import one of them under another name. The code of a value is the byte the row codec writes: 1 for `Start`, 2 for `Stop`. Ordered as declared."""

    var _v: UInt8

    # Start the job of the allocation.
    comptime Start = DispatchKind(_v=1)
    # Stop the job of the allocation.
    comptime Stop = DispatchKind(_v=2)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 1:
            return Optional[Self](Self.Start)
        if code == 2:
            return Optional[Self](Self.Stop)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 1:
            return String("Start")
        return String("Stop")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct LostCause(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Why a job ended lost, when the server recorded a cause. The code of a value is the byte the row codec writes: 0 for `HostSilent`."""

    var _v: UInt8

    # Its host was silent for longer than the server's `silence_limit`: the job was not seen to end.
    comptime HostSilent = LostCause(_v=0)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.HostSilent)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        return String("HostSilent")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct ResultReason(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Why a job that has a result ended (design section 3.2). The code of a value is its place in the declaration, 0 to 5."""

    var _v: UInt8

    # Its process exited by itself.
    comptime Exit = ResultReason(_v=0)
    # It was stopped at its wall limit.
    comptime WallLimit = ResultReason(_v=1)
    # It was stopped for memory.
    comptime Memory = ResultReason(_v=2)
    # The client cancelled it.
    comptime Cancelled = ResultReason(_v=3)
    # A host path or host port it named failed while it ran, and it did not succeed.
    comptime InputFailed = ResultReason(_v=4)
    # The kernel ended it for its host's memory.
    comptime HostMemory = ResultReason(_v=5)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.Exit)
        if code == 1:
            return Optional[Self](Self.WallLimit)
        if code == 2:
            return Optional[Self](Self.Memory)
        if code == 3:
            return Optional[Self](Self.Cancelled)
        if code == 4:
            return Optional[Self](Self.InputFailed)
        if code == 5:
            return Optional[Self](Self.HostMemory)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("Exit")
        if self._v == 1:
            return String("WallLimit")
        if self._v == 2:
            return String("Memory")
        if self._v == 3:
            return String("Cancelled")
        if self._v == 4:
            return String("InputFailed")
        return String("HostMemory")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct AttemptOutcome(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """How one attempt ended, as the job API's `AttemptOutcome` tells it. The code of a value is its place in the declaration, 0 to 4."""

    var _v: UInt8

    # The job exited with code 0.
    comptime Succeeded = AttemptOutcome(_v=0)
    # The job ran and failed: the reason says how.
    comptime Failed = AttemptOutcome(_v=1)
    # The attempt's host was lost.
    comptime HostLost = AttemptOutcome(_v=2)
    # The attempt did not get to run: the start failure says why.
    comptime StartFailed = AttemptOutcome(_v=3)
    # The client cancelled the job.
    comptime Cancelled = AttemptOutcome(_v=4)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v` (not checked: use `from_code` for a byte read from a row)."""
        self._v = _v

    def code(self) -> UInt8:
        """The code of this value."""
        return self._v

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The value whose code is `code`, or nothing when no value has it."""
        if code == 0:
            return Optional[Self](Self.Succeeded)
        if code == 1:
            return Optional[Self](Self.Failed)
        if code == 2:
            return Optional[Self](Self.HostLost)
        if code == 3:
            return Optional[Self](Self.StartFailed)
        if code == 4:
            return Optional[Self](Self.Cancelled)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("Succeeded")
        if self._v == 1:
            return String("Failed")
        if self._v == 2:
            return String("HostLost")
        if self._v == 3:
            return String("StartFailed")
        return String("Cancelled")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct JobState(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Where a job is (design section 3.2). `FailedToStart` carries its
    `StartFailure`; make it with `JobState.failed_to_start`. The code of a state
    is the byte the row codec writes: 0 to 7 for the states without a payload
    in declaration order, 8 to 12 for `FailedToStart` of each `StartFailure`."""

    var _tag: UInt8
    var _failure: StartFailure

    # Recorded and waiting for placement; it books nothing.
    comptime Queued = JobState(_tag=0, _failure=StartFailure.NoCapacity)
    # A host was chosen and the allocation made.
    comptime Placed = JobState(_tag=1, _failure=StartFailure.NoCapacity)
    # The agent has the start and is making the container.
    comptime Starting = JobState(_tag=2, _failure=StartFailure.NoCapacity)
    # The container runs.
    comptime Running = JobState(_tag=3, _failure=StartFailure.NoCapacity)
    # It exited 0.
    comptime Succeeded = JobState(_tag=4, _failure=StartFailure.NoCapacity)
    # It exited nonzero, or was stopped at its wall limit or for memory.
    comptime Failed = JobState(_tag=5, _failure=StartFailure.NoCapacity)
    # The client cancelled it.
    comptime Cancelled = JobState(_tag=6, _failure=StartFailure.NoCapacity)
    # Its host was read absent, did not list it after a hello, or was silent
    # past the server's `silence_limit`: no result exists.
    comptime Lost = JobState(_tag=7, _failure=StartFailure.NoCapacity)

    def __init__(out self, *, _tag: UInt8, _failure: StartFailure):
        """The state with tag `_tag` (8 is `FailedToStart` of `_failure`; the failure of the other tags is not read)."""
        self._tag = _tag
        self._failure = _failure

    @staticmethod
    def failed_to_start(failure: StartFailure) -> Self:
        """It did not get to run, for `failure`."""
        return Self(_tag=8, _failure=failure)

    def is_failed_to_start(self) -> Bool:
        """Whether this is `FailedToStart` of some failure."""
        return self._tag == 8

    def failure(self) -> Optional[StartFailure]:
        """The failure of a `FailedToStart`; nothing for any other state."""
        if self._tag == 8:
            return Optional[StartFailure](self._failure)
        return Optional[StartFailure]()

    def is_ended(self) -> Bool:
        """Whether the job has ended: no state follows this one."""
        return self._tag >= 4

    def code(self) -> UInt8:
        """The byte the row codec writes for this state, 0 to 12."""
        if self._tag == 8:
            return 8 + self._failure.code()
        return self._tag

    @staticmethod
    def from_code(code: UInt8) -> Optional[Self]:
        """The state whose code is `code`, or nothing when no state has it."""
        if code < 8:
            return Optional[Self](Self(_tag=code, _failure=StartFailure.NoCapacity))
        var failure = StartFailure.from_code(code - 8)
        if failure:
            return Optional[Self](Self.failed_to_start(failure.value()))
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag != 8 or self._failure == other._failure

    def name(self) -> String:
        """Rust's `Debug` text: the variant's name, and `FailedToStart(<failure>)` for that variant."""
        if self._tag == 0:
            return String("Queued")
        if self._tag == 1:
            return String("Placed")
        if self._tag == 2:
            return String("Starting")
        if self._tag == 3:
            return String("Running")
        if self._tag == 4:
            return String("Succeeded")
        if self._tag == 5:
            return String("Failed")
        if self._tag == 6:
            return String("Cancelled")
        if self._tag == 7:
            return String("Lost")
        return "FailedToStart(" + self._failure.name() + ")"

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `Debug` text of the state."""
        writer.write(self.name())


def may_move(src: JobState, dst: JobState) -> Bool:
    """Whether a job may move from `src` to `dst`: `JobStore.transition` makes
    the moves to a state that has not ended, `JobStore.end_job` the moves to an
    end. Placement (queued to placed), the requeue after a failed whole-host
    prepare (placed to queued) and the requeue after a start a held host refused
    (placed or starting to queued) have operations of their own and are not
    moves here."""
    if dst == JobState.Cancelled or dst == JobState.Lost:
        return not src.is_ended()
    if src == JobState.Placed and dst == JobState.Starting:
        return True
    if src == JobState.Starting and dst == JobState.Running:
        return True
    if src == JobState.Running and (
        dst == JobState.Succeeded or dst == JobState.Failed
    ):
        return True
    if dst.is_failed_to_start():
        var failure = dst._failure
        if src == JobState.Queued:
            return failure == StartFailure.NoCapacity
        if src == JobState.Placed:
            return (
                failure == StartFailure.StartTimeout
                or failure == StartFailure.AgentRefused
                or failure == StartFailure.InputUnavailable
                or failure == StartFailure.ExclusiveNotReady
            )
        if src == JobState.Starting:
            return (
                failure == StartFailure.StartTimeout
                or failure == StartFailure.AgentRefused
                or failure == StartFailure.InputUnavailable
            )
    return False


struct Exclusion(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """What keeps a whole-host job off a host, and until when: the kinds of
    js-sched's `Bar`, with its ends on the store's clock. Make one with
    `Exclusion.backoff`, `Exclusion.until` or `Exclusion.for_life`. The code of
    a kind is the byte the row codec writes: 0, 1 or 2."""

    var _v: UInt8
    var _at: StoreTime

    def __init__(out self, *, _v: UInt8, _at: StoreTime):
        """The exclusion of kind `_v` ending at `_at` (not read by `ForLife`)."""
        self._v = _v
        self._at = _at

    @staticmethod
    def backoff(ends: StoreTime) -> Self:
        """A back-off until the instant given (exclusive): the job marks no
        host under it, and takes it when quiet only if no other host could run
        it."""
        return Self(_v=0, _at=ends)

    @staticmethod
    def until(ends: StoreTime) -> Self:
        """A hard exclusion until the instant given (exclusive)."""
        return Self(_v=1, _at=ends)

    @staticmethod
    def for_life() -> Self:
        """A hard exclusion that never ends."""
        return Self(_v=2, _at=StoreTime.ZERO)

    def is_backoff(self) -> Bool:
        """Whether this is a `Backoff`."""
        return self._v == 0

    def is_until(self) -> Bool:
        """Whether this is an `Until`."""
        return self._v == 1

    def is_for_life(self) -> Bool:
        """Whether this is `ForLife`."""
        return self._v == 2

    def code(self) -> UInt8:
        """The kind byte the row codec writes."""
        return self._v

    def ends(self) -> Optional[StoreTime]:
        """The instant a `Backoff` or an `Until` ends; nothing for `ForLife`."""
        if self._v == 2:
            return Optional[StoreTime]()
        return Optional[StoreTime](self._at)

    def __eq__(self, other: Self) -> Bool:
        if self._v != other._v:
            return False
        return self._v == 2 or self._at == other._at

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `Debug` text: `Backoff(StoreTime(<n>ns))`, `Until(...)` or `ForLife`."""
        if self._v == 0:
            writer.write("Backoff(", self._at, ")")
        elif self._v == 1:
            writer.write("Until(", self._at, ")")
        else:
            writer.write("ForLife")
