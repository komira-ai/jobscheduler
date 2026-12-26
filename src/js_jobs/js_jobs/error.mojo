# =============================================================================
# error.mojo: why a job store operation did not happen. Every error means
# nothing was written.
#
# The port of crates/js-jobs/src/error.rs (`JobStoreError`, its Display texts,
# and `JobStoreError::row`).
#
# Differences from the Rust code:
# - The enum is a tagged struct: a kind byte (the `JobStoreError` constants)
#   and the union of the payload fields of every variant, each holding a
#   placeholder (an empty id, 0, the first state) when the kind does not use
#   it. Build one with the static method named after the variant in snake_case
#   (`JobStoreError.not_found(id)`) and ask with `is_<name>`. Two errors are
#   equal when their kinds and every payload field are equal.
# - Rust's `From<StoreError>` and `From<MintError>` are `JobStoreError.store`
#   and `JobStoreError.mint`, called where Rust's `?` converts. `Store` and
#   `Mint` are transparent: they write the text of the error they hold.
# - The two payload fields Rust names `from` and `to` are `from_state` and
#   `to_state` (`from` is a keyword); `Store` and `Mint` hold `store_error` and
#   `mint_error`. A `Corrupt` holds its `DecodeError` as a plain field, not as
#   a cause (as in Rust, where it is not `#[source]`).
# - There is no `Debug` text of the whole error; `kind_name()` gives its
#   variant's name.
# =============================================================================

from js_state import StoreError
from js_types import HostId

from js_jobs.codec.error import DecodeError
from js_jobs.ids import JobId, MintError
from js_jobs.states import AllocationStep, JobState


struct JobStoreError(Copyable, Equatable, Movable, Writable):
    """Why a `JobStore` operation did not happen. Whatever the kind, the
    operation wrote nothing. It is raised as a typed error and writes the Rust
    message of its variant."""

    # The state store failed; the commit, if one was attempted, did not happen.
    comptime STORE: UInt8 = 0
    # No job has this id.
    comptime NOT_FOUND: UInt8 = 1
    # The job has no allocation.
    comptime NO_ALLOCATION: UInt8 = 2
    # A job with this id exists and differs from the one submitted (other than in priority).
    comptime JOB_ID_CONFLICT: UInt8 = 3
    # Every id minted for a job without one was taken.
    comptime ID_SPACE_EXHAUSTED: UInt8 = 4
    # The id source failed.
    comptime MINT: UInt8 = 5
    # A new job's callback holds its key's digest, not the key, so its `callback/` row cannot be armed.
    comptime CALLBACK_KEY_MISSING: UInt8 = 6
    # The host's node row moved past the version the beat wrote.
    comptime NODE_MOVED: UInt8 = 7
    # The job or its allocation changed between the operation's read and its commit.
    comptime STALE: UInt8 = 8
    # The host's live allocations leave no room for the job's booking.
    comptime HOST_FULL: UInt8 = 9
    # The host holds a live allocation that the placement was not decided on.
    comptime HOST_MOVED: UInt8 = 10
    # The host is cordoned, so no job is placed on it.
    comptime HOST_CORDONED: UInt8 = 11
    # The host is tainted, so no job is placed on it.
    comptime HOST_TAINTED: UInt8 = 12
    # The host is marked to scale down, so no job is placed on it.
    comptime HOST_MARKED: UInt8 = 13
    # A live allocation on the host holds a host port the job declares.
    comptime PORT_TAKEN: UInt8 = 14
    # The pool already holds as many hosts as it may.
    comptime POOL_FULL: UInt8 = 15
    # The host's row was heard within the grace and names another agent process.
    comptime HOST_LIVE: UInt8 = 16
    # The host's cordon row changed between the read and the commit.
    comptime CORDON_CONFLICT: UInt8 = 17
    # The job is not in the state the caller expects.
    comptime UNEXPECTED_STATE: UInt8 = 18
    # The move is not one a job may make.
    comptime ILLEGAL_TRANSITION: UInt8 = 19
    # The job's allocation still books its host.
    comptime ALLOCATION_HELD: UInt8 = 20
    # The job's allocation already began to release, or was freed.
    comptime ALLOCATION_NOT_BOOKED: UInt8 = 21
    # The job does not need the whole host, so it holds no mark.
    comptime NOT_WHOLE_HOST: UInt8 = 22
    # The job neither ended nor was asked to cancel.
    comptime NOT_RELEASABLE: UInt8 = 23
    # A row holds a value a later build wrote, which this build cannot read.
    comptime UNKNOWN_ROW: UInt8 = 24
    # A row cannot be read.
    comptime CORRUPT: UInt8 = 25
    # A value is too large for its row.
    comptime TOO_LARGE: UInt8 = 26
    # The host's live allocations sum past what a count can hold.
    comptime BOOKING_OVERFLOW: UInt8 = 27

    # Which variant this is.
    var _tag: UInt8
    # The store's failure. (read only by the variants that name it).
    var store_error: StoreError
    # The job. (read only by the variants that name it).
    var id: JobId
    # How many ids were minted. (read only by the variants that name it).
    var tries: Int
    # The source's failure. (read only by the variants that name it).
    var mint_error: MintError
    # The host. (read only by the variants that name it).
    var host: HostId
    # The first of the job's host ports that a live allocation on the host holds. (read only by the variants that name it).
    var port: UInt16
    # The pool. (read only by the variants that name it).
    var pool: String
    # The state the caller expects. (read only by the variants that name it).
    var expected: JobState
    # The state the job is in. (read only by the variants that name it).
    var found: JobState
    # The job's state. (read only by the variants that name it).
    var from_state: JobState
    # The state asked for. (read only by the variants that name it).
    var to_state: JobState
    # Where the allocation is. (read only by the variants that name it).
    var step: AllocationStep
    # The row. (read only by the variants that name it).
    var key: String
    # What is wrong with it. (read only by the variants that name it).
    var why: DecodeError
    # The field. (read only by the variants that name it).
    var tag: UInt16

    def __init__(out self, *, _tag: UInt8):
        """The error of kind `_tag` with every payload field a placeholder."""
        self._tag = _tag
        self.store_error = StoreError.failed("")
        self.id = JobId(_checked="")
        self.tries = 0
        self.mint_error = MintError(code=0)
        self.host = HostId(_checked="")
        self.port = 0
        self.pool = String()
        self.expected = JobState.Queued
        self.found = JobState.Queued
        self.from_state = JobState.Queued
        self.to_state = JobState.Queued
        self.step = AllocationStep.Booked
        self.key = String()
        self.why = DecodeError.empty()
        self.tag = 0

    @staticmethod
    def store(store_error: StoreError) -> JobStoreError:
        """The state store failed; the commit, if one was attempted, did not happen."""
        var error = JobStoreError(_tag=JobStoreError.STORE)
        error.store_error = store_error.copy()
        return error^

    @staticmethod
    def not_found(id: JobId) -> JobStoreError:
        """No job has this id."""
        var error = JobStoreError(_tag=JobStoreError.NOT_FOUND)
        error.id = id.copy()
        return error^

    @staticmethod
    def no_allocation(id: JobId) -> JobStoreError:
        """The job has no allocation."""
        var error = JobStoreError(_tag=JobStoreError.NO_ALLOCATION)
        error.id = id.copy()
        return error^

    @staticmethod
    def job_id_conflict(id: JobId) -> JobStoreError:
        """A job with this id exists and differs from the one submitted (other than in priority)."""
        var error = JobStoreError(_tag=JobStoreError.JOB_ID_CONFLICT)
        error.id = id.copy()
        return error^

    @staticmethod
    def id_space_exhausted(tries: Int) -> JobStoreError:
        """Every id minted for a job without one was taken."""
        var error = JobStoreError(_tag=JobStoreError.ID_SPACE_EXHAUSTED)
        error.tries = tries
        return error^

    @staticmethod
    def mint(mint_error: MintError) -> JobStoreError:
        """The id source failed."""
        var error = JobStoreError(_tag=JobStoreError.MINT)
        error.mint_error = mint_error.copy()
        return error^

    @staticmethod
    def callback_key_missing(id: JobId) -> JobStoreError:
        """A new job's callback holds its key's digest, not the key, so its `callback/` row cannot be armed."""
        var error = JobStoreError(_tag=JobStoreError.CALLBACK_KEY_MISSING)
        error.id = id.copy()
        return error^

    @staticmethod
    def node_moved(host: HostId) -> JobStoreError:
        """The host's node row moved past the version the beat wrote."""
        var error = JobStoreError(_tag=JobStoreError.NODE_MOVED)
        error.host = host.copy()
        return error^

    @staticmethod
    def stale(id: JobId) -> JobStoreError:
        """The job or its allocation changed between the operation's read and its commit."""
        var error = JobStoreError(_tag=JobStoreError.STALE)
        error.id = id.copy()
        return error^

    @staticmethod
    def host_full(id: JobId, host: HostId) -> JobStoreError:
        """The host's live allocations leave no room for the job's booking."""
        var error = JobStoreError(_tag=JobStoreError.HOST_FULL)
        error.id = id.copy()
        error.host = host.copy()
        return error^

    @staticmethod
    def host_moved(id: JobId, host: HostId) -> JobStoreError:
        """The host holds a live allocation that the placement was not decided on."""
        var error = JobStoreError(_tag=JobStoreError.HOST_MOVED)
        error.id = id.copy()
        error.host = host.copy()
        return error^

    @staticmethod
    def host_cordoned(id: JobId, host: HostId) -> JobStoreError:
        """The host is cordoned, so no job is placed on it."""
        var error = JobStoreError(_tag=JobStoreError.HOST_CORDONED)
        error.id = id.copy()
        error.host = host.copy()
        return error^

    @staticmethod
    def host_tainted(id: JobId, host: HostId) -> JobStoreError:
        """The host is tainted, so no job is placed on it."""
        var error = JobStoreError(_tag=JobStoreError.HOST_TAINTED)
        error.id = id.copy()
        error.host = host.copy()
        return error^

    @staticmethod
    def host_marked(id: JobId, host: HostId) -> JobStoreError:
        """The host is marked to scale down, so no job is placed on it."""
        var error = JobStoreError(_tag=JobStoreError.HOST_MARKED)
        error.id = id.copy()
        error.host = host.copy()
        return error^

    @staticmethod
    def port_taken(id: JobId, host: HostId, port: UInt16) -> JobStoreError:
        """A live allocation on the host holds a host port the job declares."""
        var error = JobStoreError(_tag=JobStoreError.PORT_TAKEN)
        error.id = id.copy()
        error.host = host.copy()
        error.port = port
        return error^

    @staticmethod
    def pool_full(host: HostId, pool: String) -> JobStoreError:
        """The pool already holds as many hosts as it may."""
        var error = JobStoreError(_tag=JobStoreError.POOL_FULL)
        error.host = host.copy()
        error.pool = pool.copy()
        return error^

    @staticmethod
    def host_live(host: HostId) -> JobStoreError:
        """The host's row was heard within the grace and names another agent process."""
        var error = JobStoreError(_tag=JobStoreError.HOST_LIVE)
        error.host = host.copy()
        return error^

    @staticmethod
    def cordon_conflict(host: HostId) -> JobStoreError:
        """The host's cordon row changed between the read and the commit."""
        var error = JobStoreError(_tag=JobStoreError.CORDON_CONFLICT)
        error.host = host.copy()
        return error^

    @staticmethod
    def unexpected_state(id: JobId, expected: JobState, found: JobState) -> JobStoreError:
        """The job is not in the state the caller expects."""
        var error = JobStoreError(_tag=JobStoreError.UNEXPECTED_STATE)
        error.id = id.copy()
        error.expected = expected.copy()
        error.found = found.copy()
        return error^

    @staticmethod
    def illegal_transition(id: JobId, from_state: JobState, to_state: JobState) -> JobStoreError:
        """The move is not one a job may make."""
        var error = JobStoreError(_tag=JobStoreError.ILLEGAL_TRANSITION)
        error.id = id.copy()
        error.from_state = from_state.copy()
        error.to_state = to_state.copy()
        return error^

    @staticmethod
    def allocation_held(id: JobId, step: AllocationStep) -> JobStoreError:
        """The job's allocation still books its host."""
        var error = JobStoreError(_tag=JobStoreError.ALLOCATION_HELD)
        error.id = id.copy()
        error.step = step.copy()
        return error^

    @staticmethod
    def allocation_not_booked(id: JobId, step: AllocationStep) -> JobStoreError:
        """The job's allocation already began to release, or was freed."""
        var error = JobStoreError(_tag=JobStoreError.ALLOCATION_NOT_BOOKED)
        error.id = id.copy()
        error.step = step.copy()
        return error^

    @staticmethod
    def not_whole_host(id: JobId) -> JobStoreError:
        """The job does not need the whole host, so it holds no mark."""
        var error = JobStoreError(_tag=JobStoreError.NOT_WHOLE_HOST)
        error.id = id.copy()
        return error^

    @staticmethod
    def not_releasable(id: JobId) -> JobStoreError:
        """The job neither ended nor was asked to cancel."""
        var error = JobStoreError(_tag=JobStoreError.NOT_RELEASABLE)
        error.id = id.copy()
        return error^

    @staticmethod
    def unknown_row(key: String) -> JobStoreError:
        """A row holds a value a later build wrote, which this build cannot read."""
        var error = JobStoreError(_tag=JobStoreError.UNKNOWN_ROW)
        error.key = key.copy()
        return error^

    @staticmethod
    def corrupt(key: String, why: DecodeError) -> JobStoreError:
        """A row cannot be read."""
        var error = JobStoreError(_tag=JobStoreError.CORRUPT)
        error.key = key.copy()
        error.why = why.copy()
        return error^

    @staticmethod
    def too_large(tag: UInt16) -> JobStoreError:
        """A value is too large for its row."""
        var error = JobStoreError(_tag=JobStoreError.TOO_LARGE)
        error.tag = tag
        return error^

    @staticmethod
    def booking_overflow(host: HostId) -> JobStoreError:
        """The host's live allocations sum past what a count can hold."""
        var error = JobStoreError(_tag=JobStoreError.BOOKING_OVERFLOW)
        error.host = host.copy()
        return error^

    @staticmethod
    def row(key: String, why: DecodeError) -> JobStoreError:
        """The error for the row `key` that does not decode: `unknown_row` when
        a later build wrote it, `corrupt` otherwise."""
        if why.is_newer():
            return JobStoreError.unknown_row(key)
        return JobStoreError.corrupt(key, why)

    def kind(self) -> UInt8:
        """Which variant this is: one of the `JobStoreError` kind constants."""
        return self._tag

    def is_store(self) -> Bool:
        """Whether this is `Store`."""
        return self._tag == JobStoreError.STORE

    def is_not_found(self) -> Bool:
        """Whether this is `NotFound`."""
        return self._tag == JobStoreError.NOT_FOUND

    def is_no_allocation(self) -> Bool:
        """Whether this is `NoAllocation`."""
        return self._tag == JobStoreError.NO_ALLOCATION

    def is_job_id_conflict(self) -> Bool:
        """Whether this is `JobIdConflict`."""
        return self._tag == JobStoreError.JOB_ID_CONFLICT

    def is_id_space_exhausted(self) -> Bool:
        """Whether this is `IdSpaceExhausted`."""
        return self._tag == JobStoreError.ID_SPACE_EXHAUSTED

    def is_mint(self) -> Bool:
        """Whether this is `Mint`."""
        return self._tag == JobStoreError.MINT

    def is_callback_key_missing(self) -> Bool:
        """Whether this is `CallbackKeyMissing`."""
        return self._tag == JobStoreError.CALLBACK_KEY_MISSING

    def is_node_moved(self) -> Bool:
        """Whether this is `NodeMoved`."""
        return self._tag == JobStoreError.NODE_MOVED

    def is_stale(self) -> Bool:
        """Whether this is `Stale`."""
        return self._tag == JobStoreError.STALE

    def is_host_full(self) -> Bool:
        """Whether this is `HostFull`."""
        return self._tag == JobStoreError.HOST_FULL

    def is_host_moved(self) -> Bool:
        """Whether this is `HostMoved`."""
        return self._tag == JobStoreError.HOST_MOVED

    def is_host_cordoned(self) -> Bool:
        """Whether this is `HostCordoned`."""
        return self._tag == JobStoreError.HOST_CORDONED

    def is_host_tainted(self) -> Bool:
        """Whether this is `HostTainted`."""
        return self._tag == JobStoreError.HOST_TAINTED

    def is_host_marked(self) -> Bool:
        """Whether this is `HostMarked`."""
        return self._tag == JobStoreError.HOST_MARKED

    def is_port_taken(self) -> Bool:
        """Whether this is `PortTaken`."""
        return self._tag == JobStoreError.PORT_TAKEN

    def is_pool_full(self) -> Bool:
        """Whether this is `PoolFull`."""
        return self._tag == JobStoreError.POOL_FULL

    def is_host_live(self) -> Bool:
        """Whether this is `HostLive`."""
        return self._tag == JobStoreError.HOST_LIVE

    def is_cordon_conflict(self) -> Bool:
        """Whether this is `CordonConflict`."""
        return self._tag == JobStoreError.CORDON_CONFLICT

    def is_unexpected_state(self) -> Bool:
        """Whether this is `UnexpectedState`."""
        return self._tag == JobStoreError.UNEXPECTED_STATE

    def is_illegal_transition(self) -> Bool:
        """Whether this is `IllegalTransition`."""
        return self._tag == JobStoreError.ILLEGAL_TRANSITION

    def is_allocation_held(self) -> Bool:
        """Whether this is `AllocationHeld`."""
        return self._tag == JobStoreError.ALLOCATION_HELD

    def is_allocation_not_booked(self) -> Bool:
        """Whether this is `AllocationNotBooked`."""
        return self._tag == JobStoreError.ALLOCATION_NOT_BOOKED

    def is_not_whole_host(self) -> Bool:
        """Whether this is `NotWholeHost`."""
        return self._tag == JobStoreError.NOT_WHOLE_HOST

    def is_not_releasable(self) -> Bool:
        """Whether this is `NotReleasable`."""
        return self._tag == JobStoreError.NOT_RELEASABLE

    def is_unknown_row(self) -> Bool:
        """Whether this is `UnknownRow`."""
        return self._tag == JobStoreError.UNKNOWN_ROW

    def is_corrupt(self) -> Bool:
        """Whether this is `Corrupt`."""
        return self._tag == JobStoreError.CORRUPT

    def is_too_large(self) -> Bool:
        """Whether this is `TooLarge`."""
        return self._tag == JobStoreError.TOO_LARGE

    def is_booking_overflow(self) -> Bool:
        """Whether this is `BookingOverflow`."""
        return self._tag == JobStoreError.BOOKING_OVERFLOW

    def kind_name(self) -> String:
        """The name of the variant, as Rust spells it."""
        if self._tag == JobStoreError.STORE:
            return String("Store")
        if self._tag == JobStoreError.NOT_FOUND:
            return String("NotFound")
        if self._tag == JobStoreError.NO_ALLOCATION:
            return String("NoAllocation")
        if self._tag == JobStoreError.JOB_ID_CONFLICT:
            return String("JobIdConflict")
        if self._tag == JobStoreError.ID_SPACE_EXHAUSTED:
            return String("IdSpaceExhausted")
        if self._tag == JobStoreError.MINT:
            return String("Mint")
        if self._tag == JobStoreError.CALLBACK_KEY_MISSING:
            return String("CallbackKeyMissing")
        if self._tag == JobStoreError.NODE_MOVED:
            return String("NodeMoved")
        if self._tag == JobStoreError.STALE:
            return String("Stale")
        if self._tag == JobStoreError.HOST_FULL:
            return String("HostFull")
        if self._tag == JobStoreError.HOST_MOVED:
            return String("HostMoved")
        if self._tag == JobStoreError.HOST_CORDONED:
            return String("HostCordoned")
        if self._tag == JobStoreError.HOST_TAINTED:
            return String("HostTainted")
        if self._tag == JobStoreError.HOST_MARKED:
            return String("HostMarked")
        if self._tag == JobStoreError.PORT_TAKEN:
            return String("PortTaken")
        if self._tag == JobStoreError.POOL_FULL:
            return String("PoolFull")
        if self._tag == JobStoreError.HOST_LIVE:
            return String("HostLive")
        if self._tag == JobStoreError.CORDON_CONFLICT:
            return String("CordonConflict")
        if self._tag == JobStoreError.UNEXPECTED_STATE:
            return String("UnexpectedState")
        if self._tag == JobStoreError.ILLEGAL_TRANSITION:
            return String("IllegalTransition")
        if self._tag == JobStoreError.ALLOCATION_HELD:
            return String("AllocationHeld")
        if self._tag == JobStoreError.ALLOCATION_NOT_BOOKED:
            return String("AllocationNotBooked")
        if self._tag == JobStoreError.NOT_WHOLE_HOST:
            return String("NotWholeHost")
        if self._tag == JobStoreError.NOT_RELEASABLE:
            return String("NotReleasable")
        if self._tag == JobStoreError.UNKNOWN_ROW:
            return String("UnknownRow")
        if self._tag == JobStoreError.CORRUPT:
            return String("Corrupt")
        if self._tag == JobStoreError.TOO_LARGE:
            return String("TooLarge")
        return String("BookingOverflow")

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.store_error == other.store_error
            and self.id == other.id
            and self.tries == other.tries
            and self.mint_error == other.mint_error
            and self.host == other.host
            and self.port == other.port
            and self.pool == other.pool
            and self.expected == other.expected
            and self.found == other.found
            and self.from_state == other.from_state
            and self.to_state == other.to_state
            and self.step == other.step
            and self.key == other.key
            and self.why == other.why
            and self.tag == other.tag
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the variant."""
        if self._tag == JobStoreError.STORE:
            writer.write(self.store_error)
            return
        if self._tag == JobStoreError.NOT_FOUND:
            writer.write("no job ", self.id)
            return
        if self._tag == JobStoreError.NO_ALLOCATION:
            writer.write("job ", self.id, " has no allocation")
            return
        if self._tag == JobStoreError.JOB_ID_CONFLICT:
            writer.write("job ", self.id, " exists and is a different job")
            return
        if self._tag == JobStoreError.ID_SPACE_EXHAUSTED:
            writer.write(self.tries, " minted job ids in a row were taken")
            return
        if self._tag == JobStoreError.MINT:
            writer.write(self.mint_error)
            return
        if self._tag == JobStoreError.CALLBACK_KEY_MISSING:
            writer.write("job ", self.id, " names its callback's key by its digest, so no delivery can be armed")
            return
        if self._tag == JobStoreError.NODE_MOVED:
            writer.write("the node row of host ", self.host, " moved past the version the beat wrote")
            return
        if self._tag == JobStoreError.STALE:
            writer.write("job ", self.id, " changed while the operation ran")
            return
        if self._tag == JobStoreError.HOST_FULL:
            writer.write("host ", self.host, " has no room for job ", self.id)
            return
        if self._tag == JobStoreError.HOST_MOVED:
            writer.write("host ", self.host, " holds an allocation the placement of job ", self.id, " was not decided on")
            return
        if self._tag == JobStoreError.HOST_CORDONED:
            writer.write("host ", self.host, " is cordoned, so job ", self.id, " is not placed on it")
            return
        if self._tag == JobStoreError.HOST_TAINTED:
            writer.write("host ", self.host, " is tainted, so job ", self.id, " is not placed on it")
            return
        if self._tag == JobStoreError.HOST_MARKED:
            writer.write("host ", self.host, " is marked to scale down, so job ", self.id, " is not placed on it")
            return
        if self._tag == JobStoreError.PORT_TAKEN:
            writer.write("host port ", self.port, " of host ", self.host, " is held, so job ", self.id, " is not placed on it")
            return
        if self._tag == JobStoreError.POOL_FULL:
            writer.write("pool ", self.pool, " is full, so host ", self.host, " is not admitted")
            return
        if self._tag == JobStoreError.HOST_LIVE:
            writer.write("host ", self.host, " is live, so another agent process is not admitted on it")
            return
        if self._tag == JobStoreError.CORDON_CONFLICT:
            writer.write("the cordon of host ", self.host, " changed while the operation ran")
            return
        if self._tag == JobStoreError.UNEXPECTED_STATE:
            writer.write("job ", self.id, " is ", self.found, ", not ", self.expected)
            return
        if self._tag == JobStoreError.ILLEGAL_TRANSITION:
            writer.write("job ", self.id, " may not move from ", self.from_state, " to ", self.to_state)
            return
        if self._tag == JobStoreError.ALLOCATION_HELD:
            writer.write("job ", self.id, " still has an allocation that is ", self.step)
            return
        if self._tag == JobStoreError.ALLOCATION_NOT_BOOKED:
            writer.write("job ", self.id, " has an allocation that is ", self.step, ", not booked")
            return
        if self._tag == JobStoreError.NOT_WHOLE_HOST:
            writer.write("job ", self.id, " does not need the whole host")
            return
        if self._tag == JobStoreError.NOT_RELEASABLE:
            writer.write("job ", self.id, " has not ended and no cancel was asked for")
            return
        if self._tag == JobStoreError.UNKNOWN_ROW:
            writer.write("the row ", self.key, " was written by a later build")
            return
        if self._tag == JobStoreError.CORRUPT:
            writer.write("the row ", self.key, " cannot be read: ", self.why)
            return
        if self._tag == JobStoreError.TOO_LARGE:
            writer.write("field ", self.tag, " of a row is over 4 GiB")
            return
        writer.write("the bookings on host ", self.host, " overflow")
