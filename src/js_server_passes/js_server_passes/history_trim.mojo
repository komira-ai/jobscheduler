# =============================================================================
# history_trim.mojo: the job pass's prune of the usage history in the job
# store's database.
#
# The port of crates/js-lease-server/src/job_store/history_trim.rs:
# `HistoryTrim`, `pass` and `trim`, with `HISTORY_PAGES` and `HISTORY_PAGE`.
#
# Each free of a job's allocation writes a `usage/ended/` row and its
# `usage/ended-id/` entry in the commit that frees (`alloc_history`). This pass
# deletes them once the row ended more than `--history-retention-days` ago. It
# deletes at most `HISTORY_PAGES` pages of `HISTORY_PAGE` rows a pass, each
# page one store batch: a backlog is spread over the ticks that follow, and no
# transaction holds more than a page.
#
# Differences from the Rust code:
# - `HistoryTrim[S]` holds the store as an `ArcPointer[S]` where Rust holds an
#   `Arc<dyn Store>`, and the `LogSink` the `tracing` lines go to (the sink is
#   given at construction).
# - Rust's `pass` is `pass_once`, as `FeedTrim` names it (`pass` is a Mojo
#   keyword). Times are nanoseconds on `StoreTime`; the window is in
#   milliseconds as the history's rows are.
# =============================================================================

from std.memory import ArcPointer

from js_jobs._log import LogField, LogLevel, LogSink
from js_state import Store, StoreTime
from js_usage import EndedHistory, UsageError


comptime HISTORY_PAGES: Int = 8
"""The most pages of the history one pass deletes."""

comptime HISTORY_PAGE: Int = 256
"""The most rows (each with its index entry) of one page, one store batch."""

comptime _MILLIS_PER_DAY: UInt64 = 86_400_000


struct HistoryTrim[S: Store](Movable):
    """The usage history of the job store's database, kept for its window."""

    var _store: ArcPointer[Self.S]
    var _keep_ms: UInt64
    var _log: LogSink

    def __init__(
        out self, store: ArcPointer[Self.S], days: UInt64, log: LogSink
    ):
        """The usage history of `store`, each row kept for `days` days after
        its end, and the lines of `trim` said to `log`."""
        self._store = store.copy()
        if days > UInt64.MAX // _MILLIS_PER_DAY:
            self._keep_ms = UInt64.MAX
        else:
            self._keep_ms = days * _MILLIS_PER_DAY
        self._log = log.copy()

    def pass_once(self, now: StoreTime) raises UsageError -> UInt64:
        """Deletes the oldest rows that ended more than the window before
        `now`, the store's time, each with its index entry, a page at a time
        (`EndedHistory.prune_page`), until a page is not full or `HISTORY_PAGES`
        pages have run; how many rows it deleted. A row that ended exactly the
        window before `now` is kept.

        Raises `UsageError` of kind store when a page's scan or batch fails;
        the pages before it stay deleted."""
        var now_ms = now.ns // 1_000_000
        var history = EndedHistory[Self.S](self._store.copy())
        var deleted = UInt64(0)
        for _ in range(HISTORY_PAGES):
            var page = history.prune_page(now_ms, self._keep_ms, HISTORY_PAGE)
            deleted += page.deleted
            if not page.more:
                break
        return deleted

    def trim(self, now: StoreTime):
        """One `pass_once` at `now`, and a line saying how many rows it deleted
        when it deleted some, or a warning with the store's error when it
        failed: the next pass deletes what this one left."""
        try:
            var pruned = self.pass_once(now)
            if pruned != 0:
                var fields = List[LogField]()
                fields.append(LogField(String("pruned"), String(pruned)))
                self._log.say_fields(
                    LogLevel.Info,
                    "usage history past its retention deleted",
                    fields,
                )
        except e:
            var fields = List[LogField]()
            fields.append(LogField(String("error"), String(e)))
            self._log.say_fields(
                LogLevel.Warn,
                "deleting usage history past its retention failed",
                fields,
            )
