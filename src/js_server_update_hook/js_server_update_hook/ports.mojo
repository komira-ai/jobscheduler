# =============================================================================
# ports.mojo: what the hook's steps touch, as ports: the unit manager, the
# release link, the store, the server's `/healthz`, time and the kill points.
#
# Ports crates/js-lease-server/src/update_hook/ports.rs. The unit manager
# (`Units`), the release link (`Link`), time (`Clock`) are hostkeeper_hook's,
# shared with every hook; the store (`StoreView`) and `/healthz` (`Health`) are
# the server's own.
#
# Differences from the Rust code:
# - Rust's `Ports` is a struct of references to one trait object each. A trait
#   method of komira's ports takes `mut self`, so the ports are one type
#   parameter of the steps: `HookPorts`, which is all of the traits at once, and
#   a fake (`testing.FakePorts`) or the machine (`machine.MachinePorts`) is one
#   struct that keeps its own state, so one log sees every call in order.
# - The kill points are `HookPorts.killed`, which counts a point and says
#   whether the process is to be killed there: a step that is told so ends at
#   once (`Done.killed`), as a killed process would, and nothing after the
#   point runs. The machine's answer is always no. Komira's `Gate.point` cannot
#   end a step, which is why this is not a `Gate`.
# - `Writer` is `WriterState` (the name is taken by Mojo's `Writer`).
# =============================================================================

from hostkeeper_hook import Clock, Link, Units


struct StoreUnreachable(Copyable, Equatable, Movable, Writable):
    """The store could not be reached, or did not answer: no more is said, so
    that nothing of the connection (its address, its role, a password) can
    reach the hook's output."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the store could not be reached")


struct WriterState(Copyable, Equatable, Movable, Writable):
    """Whether the store's writer lock is held, and by whom, as a probe found
    it."""

    var is_held: Bool
    """A holder has the lock."""
    var holder: String
    """Who: an opaque identifier, equal for the same session and different
    for another. Empty when no holder was found."""

    def __init__(out self, is_held: Bool, var holder: String):
        self.is_held = is_held
        self.holder = holder^

    @staticmethod
    def free() -> WriterState:
        """No holder was found: no server runs on the store."""
        return WriterState(False, String())

    @staticmethod
    def held(var holder: String) -> WriterState:
        """`holder` has the lock."""
        return WriterState(True, holder^)

    def __eq__(self, other: Self) -> Bool:
        return self.is_held == other.is_held and self.holder == other.holder

    def write_to(self, mut writer: Some[Writer]):
        if self.is_held:
            writer.write("held by ", self.holder)
        else:
            writer.write("free")


struct Schema(Copyable, Equatable, Movable, Writable):
    """What the store's schema says of this release."""

    comptime RUNS: UInt8 = 0
    """A version this release runs on: at least its oldest. A version past its
    newest is one too: only the server's own start check can tell whether what
    lies above is an addition this release runs on, and `verify` sees a server
    that refused to start."""
    comptime MISSING: UInt8 = 1
    """The store holds no schema."""
    comptime TOO_OLD: UInt8 = 2
    """A version older than the oldest this release runs on."""
    comptime UNCHECKED: UInt8 = 3
    """The backend has no reader of the version that leaves the store alone
    (SQLite, whose version is read only by opening the file, which takes the
    writer lock)."""

    var kind: UInt8
    """Which of the above."""
    var found: UInt32
    """`RUNS`: the version; `TOO_OLD`: the store's."""
    var min: UInt32
    """`TOO_OLD`: the oldest this release runs on."""

    def __init__(out self, kind: UInt8, found: UInt32, min: UInt32):
        self.kind = kind
        self.found = found
        self.min = min

    @staticmethod
    def runs(version: UInt32) -> Schema:
        """The store's `version` is one this release runs on."""
        return Schema(Self.RUNS, version, 0)

    @staticmethod
    def missing() -> Schema:
        """The store holds no schema."""
        return Schema(Self.MISSING, 0, 0)

    @staticmethod
    def too_old(found: UInt32, min: UInt32) -> Schema:
        """The store's version `found` is older than `min`."""
        return Schema(Self.TOO_OLD, found, min)

    @staticmethod
    def unchecked() -> Schema:
        """The backend cannot be read without its lock."""
        return Schema(Self.UNCHECKED, 0, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.found == other.found
            and self.min == other.min
        )

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.RUNS:
            writer.write("runs on ", self.found)
        elif self.kind == Self.MISSING:
            writer.write("missing")
        elif self.kind == Self.TOO_OLD:
            writer.write("version ", self.found, ", older than ", self.min)
        else:
            writer.write("unchecked")


trait StoreView(Deinitable, Movable):
    """The store the server keeps its state in: read only, and never through
    its writer lock."""

    def writer(mut self) raises StoreUnreachable -> WriterState:
        """Whether the store's writer lock is held, and by whom, found
        without taking it.

        Raises `StoreUnreachable`."""
        ...

    def schema(mut self) raises StoreUnreachable -> Schema:
        """The store's schema version, held to the range this release runs
        on.

        Raises `StoreUnreachable`."""
        ...


struct HealthError(Copyable, Equatable, Movable, Writable):
    """No answer from `/healthz`: the reason, which names the address and
    nothing else."""

    var message: String
    """The words."""

    def __init__(out self, var message: String):
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait Health(Deinitable, Movable):
    """The server's `GET /healthz`."""

    def status(mut self) raises HealthError -> Int:
        """The status `GET /healthz` answered with.

        Raises `HealthError` when there was no answer."""
        ...


trait KillPoints(Deinitable, Movable):
    """The kill points: a test ends a step at any of them."""

    def killed(mut self) -> Bool:
        """Counts a kill point; true when the process is to be killed here. The
        machine's answer is always false."""
        ...


trait HookPorts(Clock, Health, KillPoints, Link, StoreView, Units):
    """Everything a step may touch: the unit manager, the release link, the
    store, `/healthz`, time and the kill points."""

    pass
