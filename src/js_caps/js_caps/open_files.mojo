# =============================================================================
# open_files.mojo: the open-file table a host books its jobs against, as its
# agent reports it.
#
# The port of `js_caps::open_files` (crates/js-caps/src/open_files.rs).
#
# A Mac has one table of open files for the whole system (`kern.maxfiles`
# entries), and no per-user limit on it, so a host that runs native jobs books
# each job's open files against the share of the table its jobs get, as memory
# is booked: the agent reports three numbers in its hello, and the server books
# each job it places there a charge, never more than the budget together.
#
#   - `OPEN_FILES_BUDGET`: the open files the jobs of the host may hold
#     together (half of `kern.maxfiles`).
#   - `OPEN_FILES_PER_JOB`: the most one job may be charged, never above the
#     budget.
#   - `OPEN_FILES_DEFAULT`: what a job is charged when nothing else sizes it:
#     its slot's share of the budget.
#
# `HostOpenFiles.of` reads them, all three or none: a host that reports some
# and not the others, a value that is not a whole number, or values out of
# order (a default above the most a job may be charged, or that above the
# budget, or a zero) is read as one that books no open files, so the server
# never books against a guess.
#
# What the port does differently from Rust: the capabilities are a `TextMap`
# (the Rust `BTreeMap<String, String>`), and `HostOpenFiles.new` and `of`
# return an `Optional`.
# =============================================================================

from js_types import TextMap
from js_types.accel_vocab import parse_unsigned

# The capability key of the open files a host's jobs may hold together.
comptime OPEN_FILES_BUDGET: StaticString = "open-files-budget"
# The capability key of the most open files one job may be charged on a host.
comptime OPEN_FILES_PER_JOB: StaticString = "open-files-per-job"
# The capability key of the open files a job is charged when nothing else sizes
# it.
comptime OPEN_FILES_DEFAULT: StaticString = "open-files-default"


struct HostOpenFiles(Copyable, Movable, Equatable):
    """A host's open-file table as its jobs are booked against it."""

    var _budget: UInt64
    var _per_job: UInt64
    var _default: UInt64

    def __init__(out self, *, _budget: UInt64, _per_job: UInt64, _default: UInt64):
        self._budget = _budget
        self._per_job = _per_job
        self._default = _default

    @staticmethod
    def new(budget: UInt64, per_job: UInt64, default: UInt64) -> Optional[Self]:
        """The table with `budget` open files for the jobs together, at most
        `per_job` for one job, and `default` for a job nothing else sizes;
        None unless `0 < default <= per_job <= budget`."""
        var ordered = default > 0 and default <= per_job and per_job <= budget
        if not ordered:
            return None
        return Optional[Self](
            Self(_budget=budget, _per_job=per_job, _default=default)
        )

    @staticmethod
    def of(capabilities: TextMap) -> Optional[Self]:
        """The table `capabilities` report (`OPEN_FILES_BUDGET`,
        `OPEN_FILES_PER_JOB` and `OPEN_FILES_DEFAULT`); None when they do not
        report all three as whole numbers in order."""
        var budget = _number(capabilities, String(OPEN_FILES_BUDGET))
        if not budget:
            return None
        var per_job = _number(capabilities, String(OPEN_FILES_PER_JOB))
        if not per_job:
            return None
        var default = _number(capabilities, String(OPEN_FILES_DEFAULT))
        if not default:
            return None
        return Self.new(budget.value(), per_job.value(), default.value())

    def insert_into(self, mut capabilities: TextMap):
        """Writes the three keys into `capabilities`, as `HostOpenFiles.of`
        reads them."""
        _ = capabilities.insert(String(OPEN_FILES_BUDGET), String(self._budget))
        _ = capabilities.insert(String(OPEN_FILES_PER_JOB), String(self._per_job))
        _ = capabilities.insert(String(OPEN_FILES_DEFAULT), String(self._default))

    def budget(self) -> UInt64:
        """The open files the host's jobs may hold together."""
        return self._budget

    def per_job(self) -> UInt64:
        """The most open files one job may be charged."""
        return self._per_job

    def default(self) -> UInt64:
        """The open files a job is charged when nothing else sizes it."""
        return self._default

    def charge(self, asked: UInt64) -> UInt64:
        """What a job that asks for `asked` open files (its own ask, else its
        class's learned peak; zero for neither) is charged here: `asked`, or
        the default for zero."""
        if asked == 0:
            return self._default
        return asked

    def takes(self, charge: UInt64) -> Bool:
        """Whether one job charged `charge` can ever run here: at most
        `HostOpenFiles.per_job`."""
        return charge <= self._per_job

    def __eq__(self, other: Self) -> Bool:
        return (
            self._budget == other._budget
            and self._per_job == other._per_job
            and self._default == other._default
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _number(capabilities: TextMap, key: String) -> Optional[UInt64]:
    """The whole number `capabilities` holds under `key`, if it holds one."""
    var text = capabilities.get(key)
    if not text:
        return None
    return parse_unsigned(text.value(), UInt64.MAX)
