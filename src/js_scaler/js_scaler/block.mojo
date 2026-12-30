# =============================================================================
# block.mojo: the end of a machine's reserved block of time, as the provider's
# listing states it.
#
# The port of crates/js-scaler/src/block.rs. Its two methods of `Record`
# (`block_running`, `block_ended`) are in `record`, since a Mojo struct holds
# its methods itself.
# =============================================================================

from js_elastic import Held

from .millis import Millis


def end_of(held: Held) -> Optional[Millis]:
    """The end of the block `held` runs in, or None when the machine is not in a
    block or the provider did not state the end. Saturates, as `Millis` does."""
    if not held.ends_unix_seconds:
        return Optional[Millis]()
    var seconds = held.ends_unix_seconds.value()
    if seconds > UInt64.MAX // 1000:
        return Optional[Millis](Millis.new(UInt64.MAX))
    return Optional[Millis](Millis.new(seconds * 1000))
