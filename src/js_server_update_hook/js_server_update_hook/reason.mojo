# =============================================================================
# reason.mojo: the reasons the server's hook gives in the last line of a step:
# a closed set, so a token cannot be misspelt or too long.
#
# Ports crates/js-lease-server/src/update_hook/report.rs. The line itself is
# hostkeeper_hook's `Report`, which this file fixes to the hook's `Reason`.
#
# Differences from the Rust code: `Reason` is a struct of one number with a
# constant for each reason (Mojo has no enum with a match), and `all()` lists
# them in the order the contract's table does.
# =============================================================================

from hostkeeper_hook import ReasonToken
from hostkeeper_hook import Report as _Report


@fieldwise_init
struct Reason(Equatable, ReasonToken, Writable):
    """The machine-readable reasons this hook gives."""

    var _value: Int

    comptime BAD_ARGS = Reason(0)
    """The command line was refused."""
    comptime BAD_PARAMS = Reason(1)
    """The `--params` file, or a file a flag names, was unreadable or wrong."""
    comptime LOCKED = Reason(2)
    """Another step holds the lock of the state directory."""
    comptime STATE_INVALID = Reason(3)
    """The state directory, the record, the declaration or the release link is
    not as the hook requires."""
    comptime STORE_UNREACHABLE = Reason(4)
    """The store could not be reached, or did not answer the probe of its
    writer lock or the read of its schema."""
    comptime SCHEMA_UNSUPPORTED = Reason(5)
    """The store holds no schema, or one older than this release runs on."""
    comptime STOP_FAILED = Reason(6)
    """The unit could not be stopped, or did not stop in time."""
    comptime LOCK_NOT_RELEASED = Reason(7)
    """The unit stopped and the store's writer lock is still held."""
    comptime LINK_FAILED = Reason(8)
    """The release link could not be moved."""
    comptime START_FAILED = Reason(9)
    """The unit could not be started, did not become active in time, or ran
    and died."""
    comptime NO_LOCK = Reason(10)
    """`verify` waited out its bound and no new process took the store's
    writer lock."""
    comptime NOT_SERVING = Reason(11)
    """`verify` waited out its bound: a new process holds the writer lock and
    `/healthz` does not answer 200."""
    comptime NO_PREVIOUS_RELEASE = Reason(12)
    """`rollback` of a first install that has moved the release link: there is
    no previous release to restore."""
    comptime ROLLBACK_NOT_SERVING = Reason(13)
    """`rollback` waited out its bound and the previous release did not take
    the writer lock."""
    comptime NOT_VERIFIED = Reason(14)
    """`cleanup` before a `verify` succeeded."""

    @staticmethod
    def all() -> List[Reason]:
        """Every reason, in the order of the contract's table."""
        var out = List[Reason]()
        for i in range(15):
            out.append(Reason(i))
        return out^

    def index(self) -> Int:
        """The place of this reason in `all()`."""
        return self._value

    def as_str(self) -> StaticString:
        """The token in the JSON."""
        if self._value == 0:
            return "bad_args"
        if self._value == 1:
            return "bad_params"
        if self._value == 2:
            return "locked"
        if self._value == 3:
            return "state_invalid"
        if self._value == 4:
            return "store_unreachable"
        if self._value == 5:
            return "schema_unsupported"
        if self._value == 6:
            return "stop_failed"
        if self._value == 7:
            return "lock_not_released"
        if self._value == 8:
            return "link_failed"
        if self._value == 9:
            return "start_failed"
        if self._value == 10:
            return "no_lock"
        if self._value == 11:
            return "not_serving"
        if self._value == 12:
            return "no_previous_release"
        if self._value == 13:
            return "rollback_not_serving"
        return "not_verified"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


comptime Report = _Report[Reason]
"""What a step tells the updater besides its exit code, with this hook's
`Reason`s."""
