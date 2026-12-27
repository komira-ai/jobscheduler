"""The tree store: sealed, content-addressed trees extracted from layer blobs
(docs/design/mojo-jobscheduler.md, step J35).

The port of the Rust crate `js-treestore` (crates/js-treestore). It owns its
directory, its budget and its eviction. A layer blob comes from a `LayerSource`
into `tmp/` through a sink that hashes as it receives; size and digest are
checked before any byte is parsed; the layer is extracted by the injected
`Unpacker` into `stage/`, sealed through a `Sealer`, renamed to
`trees/<diff id hex>` and recorded beside it (`<hex>.sealed`).

Layout under the directory: `trees/`, `tmp/` (blobs being fetched), `stage/`
(extractions in flight), `trash/` (trees renamed for deletion) and
`pins/<hex>/<run>` (an empty file per run that uses a tree; durable, so a crash
cannot lose one).

Eviction: when a new tree would take the used bytes over the budget, or the
volume's free space under the low-water mark, the least recently used tree that
no run pins, that is not kept and that was not used within the minimum age is
deleted, until there is room or nothing is left to delete (`NO_SPACE`,
retriable).

Trees are named by their diff id alone. A tree that is present answers every
caller of that diff id, whatever blob digest or limits the caller gives: the
content is the same by the definition of the diff id (a tree extracted under lax
limits answers a caller with strict ones). The record names the blob the tree
came from and the extractor version.

One store holds a directory at a time (`lock`). Bytes in `tmp/` and `stage/` are
not counted in the budget or the free-space check. The record is not bound to
the tree's contents; a scrub that re-hashes trees is a later step.

The `mac` subpackage holds the macOS side of a `Sealer` (root-owned trees with
`uchg`) and the checks made before a store starts on a Mac: the volume and the
securelevel.

Crash safety is stage, rename, record: a tree counts as present only with a
current record. `TreeStore.open` clears `tmp/`, `stage/` and `trash/`, trashes a
tree with no valid record and drops pins of runs that are not live.

One caller: the store is a value the agent's one-worker bundle lane uses, so it
has no lock of its own around its table, no flight shared between callers and no
waiting. The public API takes and returns owned values only; no pointers.
"""

from .error import ErrorKind, Failure, Step, StoreError
from .record import Record
from .sealer import Owner, SealError, Sealed, Sealer
from .seams import CrashHook, NoCrash, SpaceReader, UnlimitedSpace
from .source import BlobRef, BlobSink, Digest, FetchError, LabelError, LayerSource, SinkError
from .store import TreeStore
from .unpacker import UnpackError, Unpacker
from .values import (
    EXTRACTOR_VERSION,
    Config,
    Ready,
    RunId,
    TreeHandle,
    TreeStats,
    TreeWanted,
)
