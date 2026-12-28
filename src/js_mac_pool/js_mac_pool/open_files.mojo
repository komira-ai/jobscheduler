# =============================================================================
# open_files.mojo: the open-file budget of a Mac's native jobs: the `RLIMIT_NOFILE` each process of a job starts with,
# and the share all of a job's processes hold together, from the host's own limits.
#
# The port of crates/js-mac-pool/src/open_files.rs; its module documentation is the Rust crate's: a Mac has one table of
# open files for the whole system, `kern.maxfiles` entries, so the jobs together get half of it and the host keeps the
# other half; the jobs' half is shared out evenly over the account pool's slots, and each process of a job is held to its
# slot's share (`budget`). A share is never above `kern.maxfilesperproc` nor the agent's own hard limit, and a share
# below `MIN_PER_PROCESS` is refused: the host has more slots than its table can serve.
#
# What differs from the Rust crate:
#   - `NonZeroU32` is a struct of this package, made by `NonZeroU32.new` (which raises `ZeroSlots` for 0).
#   - `BudgetError` is one struct holding the fields of Rust's single variant `BelowFloor`.
#   - `OpenFiles` writes the report line through `Writable`, as Rust's `Display` does.
# =============================================================================

from ._text import lines_of, parse_unsigned, trim, debug_str

comptime MIN_PER_PROCESS: UInt64 = 256
"""The fewest open files a process of a job may be given: launchd's default soft limit."""


struct ZeroSlots(Copyable, Equatable, Movable, Writable):
    """A slot count of zero was given."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the slot count is zero")


struct NonZeroU32(Copyable, Equatable, Movable, Writable):
    """A 32-bit count that is not zero: the number of slots of the account pool."""

    var _v: UInt32

    def __init__(out self, *, _checked: UInt32):
        self._v = _checked

    @staticmethod
    def new(value: UInt32) raises ZeroSlots -> Self:
        """The count `value`; raises `ZeroSlots` for 0."""
        if value == 0:
            raise ZeroSlots()
        return Self(_checked=value)

    def get(self) -> UInt32:
        """The count."""
        return self._v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._v)


struct ParseError(Copyable, Equatable, Movable, Writable):
    """Text that is not `kern.maxfiles` and `kern.maxfilesperproc`: it holds the text as given."""

    var text: String
    """The text that was refused."""

    def __init__(out self, text: String):
        self.text = text

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "not kern.maxfiles and kern.maxfilesperproc, two numbers on two lines: ", debug_str(self.text)
        )


struct HostFiles(Copyable, Equatable, Movable):
    """The host's limits on open files, as `sysctl` reads them."""

    var max_files: UInt64
    """`kern.maxfiles`: the entries of the system's open-file table."""
    var max_files_per_proc: UInt64
    """`kern.maxfilesperproc`: the most open files any one process may hold."""

    def __init__(out self, max_files: UInt64, max_files_per_proc: UInt64):
        self.max_files = max_files
        self.max_files_per_proc = max_files_per_proc

    @staticmethod
    def parse(text: String) raises ParseError -> Self:
        """The two limits from what `sysctl -n kern.maxfiles kern.maxfilesperproc` prints: two unsigned decimal numbers,
        one a line, in that order (spaces around each are ignored)."""
        var lines = lines_of(text)
        if len(lines) != 2:
            raise ParseError(text)
        var first = parse_unsigned(trim(lines[0]), ~UInt64(0))
        var second = parse_unsigned(trim(lines[1]), ~UInt64(0))
        if not first or not second:
            raise ParseError(text)
        return Self(first.value(), second.value())

    def __eq__(self, other: Self) -> Bool:
        return self.max_files == other.max_files and self.max_files_per_proc == other.max_files_per_proc

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Bound(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """What holds a process's open-file limit where it is."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Share = Bound(_v=0)
    """The slot's share of half of `kern.maxfiles`."""
    comptime PerProcess = Bound(_v=1)
    """`kern.maxfilesperproc`."""
    comptime Agent = Bound(_v=2)
    """The agent's own hard limit."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("the slots' share of half of kern.maxfiles")
        elif self._v == 1:
            writer.write("kern.maxfilesperproc")
        else:
            writer.write("the agent's own hard limit")


struct OpenFiles(Copyable, Equatable, Movable, Writable):
    """The open-file budget of one host: what each process of a job holds, what a job holds in all, and what the host
    keeps."""

    var _per_process: UInt64
    var _per_job: UInt64
    var _most_per_job: UInt64
    var _bound: Bound
    var _slots: NonZeroU32
    var _max_files: UInt64

    def __init__(
        out self,
        *,
        _per_process: UInt64,
        _per_job: UInt64,
        _most_per_job: UInt64,
        _bound: Bound,
        _slots: NonZeroU32,
        _max_files: UInt64,
    ):
        self._per_process = _per_process
        self._per_job = _per_job
        self._most_per_job = _most_per_job
        self._bound = _bound.copy()
        self._slots = _slots.copy()
        self._max_files = _max_files

    def per_process(self) -> UInt64:
        """The `RLIMIT_NOFILE`, soft and hard, of each process of a job: its slot's share, held down by
        `kern.maxfilesperproc` and the agent's hard limit."""
        return self._per_process

    def per_job(self) -> UInt64:
        """A job's share of the table: its slot's share of half of `kern.maxfiles`, which the agent holds the sum over
        the job's processes to."""
        return self._per_job

    def jobs_budget(self) -> UInt64:
        """The jobs' half of the table, which the server books each job's open files out of."""
        return self._max_files // 2

    def most_per_job(self) -> UInt64:
        """The most a job's charge may be: what `setrlimit` accepts, never above the jobs' half, the agent's hard limit
        or `kern.maxfilesperproc`."""
        return self._most_per_job

    def bound(self) -> Bound:
        """What holds `per_process` where it is."""
        return self._bound.copy()

    def slots(self) -> NonZeroU32:
        """The slots the share was divided over."""
        return self._slots.copy()

    def jobs_total(self) -> UInt64:
        """What one process of every slot holds together."""
        return self._per_process * UInt64(self._slots.get())

    def host_keeps(self) -> UInt64:
        """What the table keeps for the host."""
        return self._max_files - self.jobs_total()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._per_process == other._per_process
            and self._per_job == other._per_job
            and self._most_per_job == other._most_per_job
            and self._bound == other._bound
            and self._slots == other._slots
            and self._max_files == other._max_files
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            self._per_process,
            " open files for each process of a job (RLIMIT_NOFILE, soft and hard), held by ",
            self._bound,
            ": ",
            self._slots,
            " slots x ",
            self._per_process,
            " = ",
            self.jobs_total(),
            " of kern.maxfiles ",
            self._max_files,
            "; the host keeps ",
            self.host_keeps(),
        )


struct BudgetError(Copyable, Equatable, Movable, Writable):
    """The share of a process is below `MIN_PER_PROCESS`: the host has more slots than its table can serve."""

    var per_process: UInt64
    """The share that was left."""
    var bound: Bound
    """What held it there."""
    var slots: NonZeroU32
    """The slots."""
    var max_files: UInt64
    """`kern.maxfiles`."""

    def __init__(out self, per_process: UInt64, bound: Bound, slots: NonZeroU32, max_files: UInt64):
        self.per_process = per_process
        self.bound = bound.copy()
        self.slots = slots.copy()
        self.max_files = max_files

    def __eq__(self, other: Self) -> Bool:
        return (
            self.per_process == other.per_process
            and self.bound == other.bound
            and self.slots == other.slots
            and self.max_files == other.max_files
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.slots, " slots leave each process of a job ", self.per_process, " open files (")
        if self.bound == Bound.Share:
            writer.write(self.bound, " ", self.max_files)
        else:
            writer.write(self.bound)
        writer.write("), below the ", MIN_PER_PROCESS, " launchd gives a program: give fewer slots")


def budget(host: HostFiles, agent_hard: Optional[UInt64], slots: NonZeroU32) raises BudgetError -> OpenFiles:
    """The budget of a host with `slots` slots: half of `kern.maxfiles` shared out over the slots, held down by
    `kern.maxfilesperproc` and by `agent_hard`, the agent's own hard limit, when it is known. Raises `BudgetError` when a
    process would get fewer than `MIN_PER_PROCESS`."""
    var half = host.max_files // 2
    var share = half // UInt64(slots.get())
    var most_per_job = half
    if agent_hard and agent_hard.value() < half:
        most_per_job = agent_hard.value()
    if host.max_files_per_proc < most_per_job:
        most_per_job = host.max_files_per_proc
    var per_process = share
    var bound = Bound.Share
    if host.max_files_per_proc < per_process:
        per_process = host.max_files_per_proc
        bound = Bound.PerProcess
    if agent_hard and agent_hard.value() < per_process:
        per_process = agent_hard.value()
        bound = Bound.Agent
    if per_process < MIN_PER_PROCESS:
        raise BudgetError(per_process, bound, slots, host.max_files)
    return OpenFiles(
        _per_process=per_process,
        _per_job=share,
        _most_per_job=most_per_job,
        _bound=bound,
        _slots=slots,
        _max_files=host.max_files,
    )
