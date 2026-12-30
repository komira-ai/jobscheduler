# =============================================================================
# _io.mojo: the calls of the state store this package makes, with the
# `StoreError` turned into a `UsageError` as Rust's `?` and
# `#[from] StoreError` do. Internal to the package (its name starts with an
# underscore); the root re-exports nothing of it.
#
# Not a port of a Rust file: Rust converts at each `?`. Every function takes
# the store as the `ArcPointer` the series holds.
# =============================================================================

from std.memory import ArcPointer

from js_state import (
    Cond,
    Outcome,
    ScanPage,
    ScanRange,
    Store,
    Txn,
    Versioned,
)

from .error import UsageError


def get_row[
    S: Store
](store: ArcPointer[S], key: String) raises UsageError -> Optional[Versioned]:
    """The row under `key` (`Store.get`)."""
    try:
        return store[].get(key)
    except e:
        raise UsageError.store(e)


def scan_range[
    S: Store
](store: ArcPointer[S], scan: ScanRange) raises UsageError -> ScanPage:
    """One page of a range scan (`Store.scan_range`)."""
    try:
        return store[].scan_range(scan)
    except e:
        raise UsageError.store(e)


def commit[
    S: Store
](store: ArcPointer[S], var txn: Txn) raises UsageError -> Outcome:
    """Applies one transaction (`Store.txn`); a conflict is in the outcome."""
    try:
        return store[].txn(txn^)
    except e:
        raise UsageError.store(e)


def commit_batch[
    S: Store
](store: ArcPointer[S], var batch: List[Txn]) raises UsageError -> List[Outcome]:
    """Applies a batch of transactions (`Store.apply_batch`), one outcome for
    each."""
    try:
        return store[].apply_batch(batch^)
    except e:
        raise UsageError.store(e)
