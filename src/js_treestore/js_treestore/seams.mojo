# =============================================================================
# seams.mojo: the two readings the store takes from its caller besides its
# clock, and the production values of both.
#
# In Rust these are the `free_space` and `crash` closures of `Config`. Here
# they are one-method traits the store is generic over, because a Mojo store
# owns its seams as values (there is no `Arc<dyn Fn>`):
#   - `SpaceReader.free_bytes` is the free bytes of the volume the directory is
#     on (Rust's default reads `u64::MAX`: `UnlimitedSpace`);
#   - `CrashHook.stop` is asked after each step of making a tree; `True` stops
#     the operation there as a dying process would, leaving what the step
#     left, torn on purpose. For tests only: `NoCrash`, which never stops, is
#     what production passes.
# =============================================================================

from .error import Step


trait SpaceReader(Deinitable, Movable):
    """The free bytes of the volume the store's directory is on."""

    def free_bytes(mut self) -> UInt64:
        """The free bytes now."""
        ...


trait CrashHook(Deinitable, Movable):
    """Asked after each step of making a tree."""

    def stop(mut self, step: Step) -> Bool:
        """Whether the operation stops after `step`."""
        ...


struct UnlimitedSpace(SpaceReader):
    """A volume that always has room: `UInt64.MAX` bytes free."""

    def __init__(out self):
        pass

    def free_bytes(mut self) -> UInt64:
        return UInt64.MAX


struct NoCrash(CrashHook):
    """A hook that never stops anything."""

    def __init__(out self):
        pass

    def stop(mut self, step: Step) -> Bool:
        return False
