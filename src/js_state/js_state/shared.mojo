# =============================================================================
# shared.mojo: the generation row of a store that several frontends share, and
# the marker `share` leaves in it.
#
# The port of `js_state::shared` (crates/js-state/src/shared.rs).
#
# Differences from the Rust code: Rust's `SHARED_WRITERS` is a byte-string
# constant; a `List` cannot be a `comptime` value, so `SHARED_WRITERS_TEXT` is
# its text and `shared_writers()` its bytes. `share` is generic over the
# `Store` back end (there are no trait objects) and raises `StoreError`.
# =============================================================================

from .store import Store
from .types import Cond, StoreError, Txn

# The row that held a writer's generation in older builds: eight bytes,
# big-endian. A store that several frontends share holds `SHARED_WRITERS_TEXT`
# there instead (`share`).
comptime GENERATION = "meta/generation"

# What the generation row holds in a store that several frontends share
# (`share`), as text. It is not a generation, and not eight bytes, so a build
# that reads the row as a generation finds it corrupt and does not start on the
# store: a build that would fence the shared writers cannot be started beside
# them.
comptime SHARED_WRITERS_TEXT = "shared-writers"

# How often `share` reads the row and tries to write it before it gives up. A
# try fails only when another process wrote the row between the read and the
# write, and the other writers write the same value, so a second try ends it;
# the rest is room for an older build that takes generations while the first
# start runs.
comptime _SHARE_ATTEMPTS: Int = 8


def shared_writers() -> List[UInt8]:
    """The bytes the generation row holds in a shared store: the UTF-8 bytes
    of `SHARED_WRITERS_TEXT`."""
    var out = List[UInt8]()
    out.extend(Span(String(SHARED_WRITERS_TEXT).as_bytes()))
    return out^


def _is_generation(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are a generation as older builds wrote it: eight
    bytes."""
    return len(bytes) == 8


def share[S: Store](store: S) raises StoreError:
    """Makes the generation row of `store` hold the shared-writers marker,
    which is how a store is opened by frontends that do not take its
    generation: none of them is fenced by another, and a build that takes
    generations is refused by the row.

    A store whose row holds the marker is left as it is (nothing is written).
    A store with no row gets the marker with an absent-only write, and one
    whose row holds a generation gets it in place of the generation,
    conditional on the version read: so frontends that open the store together
    agree, and the row ends holding the marker. A row that changes between the
    read and the write is read again. A row that holds neither the marker nor
    a generation (eight bytes) is not replaced.

    Raises `StoreError`: the store failed, the row holds neither the marker nor
    a generation, or the row changed under every one of the tries."""
    var marker = shared_writers()
    for _ in range(_SHARE_ATTEMPTS):
        var cond = Cond.absent()
        var row = store.get(String(GENERATION))
        if row:
            if row.value().value == marker:
                return
            if not _is_generation(row.value().value):
                raise StoreError.failed(
                    "the generation row is neither a generation nor the"
                    " shared marker"
                )
            cond = Cond.version(row.value().version)
        var outcome = store.txn(
            Txn().put(String(GENERATION), marker.copy(), cond)
        )
        if outcome.is_ok():
            return
    raise StoreError.failed(
        "the generation row kept changing while it was set to the shared"
        " marker"
    )
