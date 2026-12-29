# =============================================================================
# prune.mojo: retention of the node series.
#
# The port of crates/js-usage/src/prune.rs: `NODE_RETENTION_MINUTES`,
# `PruneStats` and the pass over the rows. Rust's `NodeSeries::prune` is a method
# in this file; `NodeSeries.prune` (js_usage.store) is here the one line that
# calls `prune_rows`, which holds the pass, because a Mojo type cannot be given a
# method in another file.
# =============================================================================

from std.memory import ArcPointer

from js_state import Cond, ResumeToken, ScanRange, Store, Txn, Version

from ._io import commit_batch, scan_range
from .error import UsageError
from .hours import MINUTES_PER_HOUR
from .node_keys import NODE_PREFIX, hour_of_key

# How long a node minute is kept: 14 days of wall minutes.
comptime NODE_RETENTION_MINUTES: UInt64 = 14 * 24 * 60

# Rows per page of the prune scan.
comptime _PAGE: Int = 256


@fieldwise_init
struct PruneStats(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What one `NodeSeries.prune` did."""

    # Node rows looked at.
    var scanned: UInt64
    # Rows deleted: hours' packs and instance rows.
    var deleted: UInt64
    # Rows left because they were rewritten between the scan and the delete.
    var rewritten: UInt64
    # Keys under the prefix that are neither an hour's pack nor an instance row;
    # left alone.
    var unrecognized: UInt64

    @staticmethod
    def default() -> Self:
        """The stats of a pass that did nothing."""
        return Self(scanned=0, deleted=0, rewritten=0, unrecognized=0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.scanned == other.scanned
            and self.deleted == other.deleted
            and self.rewritten == other.rewritten
            and self.unrecognized == other.unrecognized
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `PruneStats { scanned: .., deleted: .., rewritten: ..,
        unrecognized: .. }`."""
        writer.write(
            "PruneStats { scanned: ",
            self.scanned,
            ", deleted: ",
            self.deleted,
            ", rewritten: ",
            self.rewritten,
            ", unrecognized: ",
            self.unrecognized,
            " }",
        )


def prune_rows[
    S: Store
](
    store: ArcPointer[S], now_wall_minute: UInt64
) raises UsageError -> PruneStats:
    """Deletes every row of an hour (its pack and its instance rows) whose last
    minute is before `now_wall_minute` less `NODE_RETENTION_MINUTES`: the hour
    that holds the cutoff stays until it is entirely older. Run it from the
    server's tick, about once a day; it does not rely on key expiry. Raises
    `UsageError` of kind store when a scan or a delete fails; rows already
    deleted stay so."""
    var cutoff = UInt64(0)
    if now_wall_minute > NODE_RETENTION_MINUTES:
        cutoff = now_wall_minute - NODE_RETENTION_MINUTES
    var stats = PruneStats.default()
    var doomed_keys = List[String]()
    var doomed_versions = List[Version]()
    var token = Optional[ResumeToken]()
    while True:
        var scan = ScanRange.new(NODE_PREFIX, _PAGE)
        if token:
            scan = scan.resume(token.value())
        var page = scan_range(store, scan)
        for i in range(len(page.rows)):
            stats.scanned += 1
            var hour = hour_of_key(page.rows[i].key)
            if not hour:
                stats.unrecognized += 1
            else:
                var last_minute = hour.value() * MINUTES_PER_HOUR + (
                    MINUTES_PER_HOUR - 1
                )
                if last_minute < cutoff:
                    doomed_keys.append(page.rows[i].key.copy())
                    doomed_versions.append(page.rows[i].row.version)
        if page.resume:
            token = page.resume.copy()
        else:
            break
    if len(doomed_keys) == 0:
        return stats
    # One transaction per row: each is judged on its own version, and the batch
    # is one sync.
    var txns = List[Txn]()
    for i in range(len(doomed_keys)):
        txns.append(
            Txn().delete(doomed_keys[i].copy(), Cond.version(doomed_versions[i]))
        )
    var results = commit_batch(store, txns^)
    for i in range(len(results)):
        if results[i].is_ok():
            stats.deleted += 1
        else:
            stats.rewritten += 1
    return stats
