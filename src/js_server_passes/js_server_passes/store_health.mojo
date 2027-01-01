# =============================================================================
# store_health.mojo: how a tick's job pass went, as far as the store is
# concerned.
#
# The port of `FailureKind` and `Pass` of crates/js-lease-server/src/
# store_health.rs: the closed set of reasons a store call fails, never the
# error's text (which may name the store's host), and the pass's answer to the
# tick, either how long it ran or the kind of the store's failure. The rest of
# that file (the window, the alerts, the tick's whole store path) is not part of
# the job pass.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds.
# - `Pass` is a struct that holds either `ran_ns` or a `failure`, not an enum.
# =============================================================================

from js_jobs import JobStoreError


@fieldwise_init
struct FailureKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a tick's store work failed: a closed set."""

    var _v: UInt8

    # The connection to the store was gone.
    comptime Disconnected = FailureKind(_v=0)
    # The store could not complete the call.
    comptime Failed = FailureKind(_v=1)
    # A read of the store's change feed began past its trim.
    comptime StaleCursor = FailureKind(_v=2)
    # The store was too busy to take the call.
    comptime Unavailable = FailureKind(_v=3)

    @staticmethod
    def of(error: JobStoreError) -> Optional[FailureKind]:
        """The kind of `error` when the store failed; none when the store
        answered and the operation was refused for another reason."""
        if not error.is_store():
            return None
        ref failure = error.store_error
        if failure.is_disconnected():
            return Optional[FailureKind](FailureKind.Disconnected)
        if failure.is_failed():
            return Optional[FailureKind](FailureKind.Failed)
        if failure.is_stale_cursor():
            return Optional[FailureKind](FailureKind.StaleCursor)
        if failure.is_unavailable():
            return Optional[FailureKind](FailureKind.Unavailable)
        return None

    def name(self) -> String:
        """The kind as the status routes spell it."""
        if self._v == 0:
            return "disconnected"
        if self._v == 1:
            return "failed"
        if self._v == 2:
            return "stale_cursor"
        return "unavailable"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the kind as Rust's `Debug` spells it."""
        if self._v == 0:
            writer.write("Disconnected")
        elif self._v == 1:
            writer.write("Failed")
        elif self._v == 2:
            writer.write("StaleCursor")
        else:
            writer.write("Unavailable")


@fieldwise_init
struct Pass(Copyable, Movable, Equatable, Writable):
    """How the job pass of a tick went: it ran to its end in `ran_ns` on the
    server's clock, or the store failed it with `failure`."""

    # How long it ran, in nanoseconds; zero when it failed.
    var ran_ns: UInt64
    # The kind of the store's failure; none when it ran.
    var failure: Optional[FailureKind]

    @staticmethod
    def ran(ran_ns: UInt64) -> Pass:
        """A pass that ran to its end in `ran_ns`."""
        return Pass(ran_ns, None)

    @staticmethod
    def failed(kind: FailureKind) -> Pass:
        """A pass the store failed with `kind`."""
        return Pass(0, Optional[FailureKind](kind))

    def did_run(self) -> Bool:
        """Whether the pass ran to its end."""
        return not self.failure

    def __eq__(self, other: Self) -> Bool:
        if self.failure and other.failure:
            return self.failure.value() == other.failure.value()
        if self.failure or other.failure:
            return False
        return self.ran_ns == other.ran_ns

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Ran(ns)` or `Failed(kind)`."""
        if self.failure:
            writer.write("Failed(", self.failure.value(), ")")
        else:
            writer.write("Ran(", self.ran_ns, ")")
