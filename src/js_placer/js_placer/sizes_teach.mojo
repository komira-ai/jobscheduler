# =============================================================================
# sizes_teach.mojo: the history a server teaches from the ended jobs its job
# store holds, read after it serves (`docs/design/sizing.md`, "Where the history
# lives"): the types of a teaching.
#
# A teaching is begun (`begin_teaching`, in `sizes_teach_on`) when the server
# starts: that reads the live allocations, takes them as those of the last pass,
# and from then on holds every run a pass frees (`Held`) instead of teaching it to
# the history. It also reads the runs of the newest freed allocations, at most
# `BRIDGE_PAGES` pages of them at a start (`newest_runs`), and teaches them, in
# the order the jobs ended (`end_order`), to an interim history that the passes
# size from until the teaching is taught. The ended jobs are read later, a page
# at a time (`read_page`), and each page is taught to the teaching's own copy of
# the history (`History`), which no pass sizes from; the page is then dropped. A
# teaching whose read failed or stopped before its last page teaches none of what
# it read and keeps the interim history the passes sized from as the history.
#
# The port of crates/js-sched-placer/src/sizes_teach.rs: `Held`, `Teaching`,
# `History`, `BRIDGE_PAGES`, `newest_runs` and `end_order`. `begin_teaching`,
# `teach`, `learn_ended`, `read_page`, `History::of` and `History::exchange` are
# free functions of `sizes_teach_on`, which holds the `JobSizes` they read.
#
# Differences from Rust:
# - `Held.runs` is a `List[FreedRun]` (the struct `FreedPage.runs` already holds)
#   in place of `Vec<(JobRecord, Booked)>`; `Held.named` is a sorted `List[JobId]`
#   kept with `set_insert`; `Held.pending` holds `PendingRun`s.
# - `Held` and `History` are `Movable` only: they hold `Summaries`, which has no
#   copy. Where Rust clones a `Summaries` (`History::of`, `begin_teaching`) the
#   helper `summaries_copy` builds a new one from the stored form of every
#   summary of the old one (`encode_summary`, `insert_encoded`). The copy holds
#   every summary as Rust's clone does, but not the order of their last runs
#   (the keys come back in key order, then the pinned ones), the limits of a
#   `Summaries.with_limits` (the copy has the default ones) or the counts of how
#   runs were treated (`cpu_counts`), which Rust's derived `Clone` keeps.
# - `Teaching` keeps how many ended jobs were taught and how many of them taught
#   a memory sample as two fields (`ended_jobs`, `ended_taught`) in place of
#   Rust's tuple `ended`; a field and a method of one name are an error in Mojo,
#   so its counters are `_pages`, `_bridged` and `_begun_at`, and `pages()`,
#   `bridged()` and `begun_at()` keep the Rust names.
# - `newest_runs` and the sort of a page by `end_order` answer `List[FreedRun]`
#   and a list of indices: `newest_runs` says its warning through the `PlaceLog`
#   it is given (Rust's tracing subscriber) and `sorted_by_end` answers the
#   indices of a list in the order it is taught in, so the runs are not copied.
# - `Held.hold` takes the job by value and `Held.learn` borrows it.
# =============================================================================

from js_jobs import Booked, IdSource, JobRecord, JobStore, MAX_PAGE
from js_jobs.store.freed import FreedRun
from js_sizing import (
    Bounds,
    Day,
    Key,
    Run,
    Summaries,
    encode_summary,
)
from js_state import ResumeToken, Store, StoreTime
from js_types import JobId
from js_types.sched import FarmTime

from .log import LogField, LogLevel, PlaceLog
from .sizes_base import PendingRun
from .sizes_kill import Kills, kills_of
from .sizes_profile import Profiles
from .sizes_retried import run_or_kill_of
from .sizes_target import keys_of_run

# The runs the store holds a page of before another's would be read, at most:
# the freed allocations newest free first, each page `MAX_PAGE` of them. A begin
# reads this many pages at most: 10, so 10,000 runs, in 10 scans of the freed
# entries and 40 batched reads of rows, whatever the history the store keeps.
comptime BRIDGE_PAGES: Int = 10


def summaries_copy(imm src: Summaries) -> Summaries:
    """A new `Summaries` holding every summary of `src`, each built from its
    stored form (the module header says what the copy does not keep)."""
    var out = Summaries()
    var keys = src.keys()
    for i in range(len(keys)):
        var summary = src.get(keys[i])
        if summary:
            try:
                out.insert_encoded(keys[i], encode_summary(summary.value()))
            except:
                pass
    return out^


@fieldwise_init
struct Held(Movable):
    """The freed jobs a teaching of the ended jobs holds until it is taught
    (`Teaching`)."""

    # Each job a pass freed, with what it booked, in the order the passes freed
    # them: taught after the ended jobs.
    var runs: List[FreedRun]
    # Every job `freed` named since the teaching began, its run held or not yet:
    # the passes teach them, so the teaching leaves them out of the ended jobs
    # it read.
    var named: List[JobId]
    # What the passes size from until the teaching is taught: the history as it
    # stood when the teaching began, taught the runs of the newest freed
    # allocations the begin read and each held run as a pass frees it. Dropped
    # once a teaching read through is taught, which teaches the ended jobs and
    # the held runs to the history; the history itself once a teaching whose
    # read did not end is taught.
    var interim: Summaries
    # The runs the interim history is taught once bounds are known, in the order
    # they came: those learned before any host was known.
    var pending: List[PendingRun]

    @staticmethod
    def empty() -> Self:
        """Nothing held (Rust's `Default`)."""
        return Self(
            runs=List[FreedRun](),
            named=List[JobId](),
            interim=Summaries(),
            pending=List[PendingRun](),
        )

    def hold(
        mut self, var job: JobRecord, booked: Booked, bounds: Optional[Bounds]
    ) -> List[Key]:
        """Holds the run of `job`, freed booked as `booked`, and teaches it to
        the interim history (`learn`); answers the keys it taught (or holds
        until bounds are known)."""
        var taught = self.learn(job, booked, bounds, Kills.Freed)
        self.runs.append(FreedRun(job^, booked))
        return taught^

    def learn(
        mut self,
        job: JobRecord,
        booked: Booked,
        bounds: Optional[Bounds],
        which: Kills,
    ) -> List[Key]:
        """Teaches the interim history the kills of `job` a reading of `which`
        teaches, then its run, booked as `booked`, to the keys `observe`
        teaches them to, in the same order: at once against `bounds`, or, while
        no bounds are known, once they are (`set_bounds`), as the history holds
        such a run. A job that teaches the history nothing teaches it nothing.
        Answers the keys it taught or holds."""
        var kills = kills_of(job, booked, which)
        var run_list = List[Run]()
        var day_list = List[Day]()
        for i in range(len(kills)):
            run_list.append(kills[i].run.copy())
            day_list.append(kills[i].day)
        var run = run_or_kill_of(job, booked)
        if run:
            run_list.append(run.value().run.copy())
            day_list.append(run.value().day)
        var taught = List[Key]()
        for i in range(len(run_list)):
            var keys = keys_of_run(job, run_list[i])
            for k in range(len(keys)):
                if bounds:
                    _ = self.interim.observe(
                        keys[k], run_list[i], day_list[i], bounds.value()
                    )
                else:
                    self.pending.append(
                        PendingRun(keys[k].copy(), run_list[i].copy(), day_list[i])
                    )
                taught.append(keys[k].copy())
        return taught^


@fieldwise_init
struct History(Movable):
    """What a teaching teaches the ended jobs to, apart from the history the
    passes size from: the parts of `JobSizes` that teaching a run changes. Each
    page is taught by exchanging it with those parts for the page
    (`exchange`), so the history the passes size from does not change until the
    teaching is taught."""

    var summaries: Summaries
    var profiles: Optional[Profiles]
    var pending: List[PendingRun]


struct Teaching(Movable):
    """A teaching of the ended jobs, begun (`begin_teaching`) and not yet taught
    (`teach`): the history taught the pages read so far, and where the next page
    of the read begins. While it is not taught every run a pass frees is held,
    so a teaching begun is always taught, read through or not."""

    # The history as the teaching began, taught every ended job of the pages
    # read so far.
    var history: History
    # How many ended jobs of the pages read were taught...
    var ended_jobs: Int
    # ...and how many of them taught a class a memory sample (`observe`), judged
    # against the bounds known when their page was taught (against a host of
    # unlimited memory before any host is known).
    var ended_taught: Int
    # Where the next page begins; `None` before the first page and after the
    # last.
    var resume: Optional[ResumeToken]
    # Whether the last page was read.
    var read: Bool
    # How many pages were read.
    var _pages: Int
    # How many runs of the newest freed allocations the begin read for the
    # interim history.
    var _bridged: Int
    # The placer's farm time when the teaching was begun.
    var _begun_at: FarmTime

    def __init__(
        out self, var history: History, begun_at: FarmTime, bridged: Int
    ):
        """A teaching begun at `begun_at` over `history`, which read `bridged`
        runs of the newest freed allocations: no page read yet."""
        self.history = history^
        self.ended_jobs = 0
        self.ended_taught = 0
        self.resume = Optional[ResumeToken]()
        self.read = False
        self._pages = 0
        self._bridged = bridged
        self._begun_at = begun_at

    def pages(self) -> Int:
        """How many pages of jobs were read."""
        return self._pages

    def bridged(self) -> Int:
        """How many runs of the newest freed allocations the begin read for the
        interim history (`begin_teaching`), those that teach it nothing (a job
        cancelled before it started) included."""
        return self._bridged

    def begun_at(self) -> FarmTime:
        """The placer's farm time when the teaching was begun."""
        return self._begun_at


def newest_runs[
    S: Store, I: IdSource
](jobs: JobStore[S, I], pages: Int, log: PlaceLog) -> List[FreedRun]:
    """The runs of the newest `pages` pages of freed allocations `jobs` holds,
    newest free first; fewer when the store holds fewer, and those read before a
    read that fails, which is logged."""
    var runs = List[FreedRun]()
    var resume = Optional[ResumeToken]()
    for _ in range(pages):
        var failed = False
        try:
            var page = jobs.freed_page(resume, MAX_PAGE)
            for i in range(len(page.runs)):
                runs.append(page.runs[i].copy())
            resume = page.resume.copy()
        except e:
            var fields = List[LogField]()
            fields.append(LogField("error", String(e)))
            log.say(
                LogLevel.Warn,
                "js_placer::sizes",
                "the newest runs were not read: the jobs sized before the history is taught are sized from fewer runs",
                fields,
            )
            failed = True
        if failed or not resume:
            break
    return runs^


def _ended_order(a: Optional[StoreTime], b: Optional[StoreTime]) -> Int:
    """-1, 0 or 1 as `a` is before, the same as or after `b`; none sorts before
    any time."""
    if not a:
        if not b:
            return 0
        return -1
    if not b:
        return 1
    if a.value().ns < b.value().ns:
        return -1
    if a.value().ns > b.value().ns:
        return 1
    return 0


def end_order(a: FreedRun, b: FreedRun) -> Int:
    """The order the runs are taught in, as -1, 0 or 1: the order the jobs
    ended, and of two that ended at once, that of their ids."""
    var by_end = _ended_order(a.job.ended_at, b.job.ended_at)
    if by_end != 0:
        return by_end
    if a.job.id < b.job.id:
        return -1
    if b.job.id < a.job.id:
        return 1
    return 0


def sorted_by_end(runs: List[FreedRun]) -> List[Int]:
    """The indices of `runs` in the order they are taught in (`end_order`), by a
    stable merge sort."""
    var n = len(runs)
    var order = List[Int]()
    for i in range(n):
        order.append(i)
    var buffer = order.copy()
    var width = 1
    while width < n:
        var start = 0
        while start < n:
            var mid = min(start + width, n)
            var stop = min(start + 2 * width, n)
            var i = start
            var j = mid
            var k = start
            while i < mid and j < stop:
                if end_order(runs[order[j]], runs[order[i]]) < 0:
                    buffer[k] = order[j]
                    j += 1
                else:
                    buffer[k] = order[i]
                    i += 1
                k += 1
            while i < mid:
                buffer[k] = order[i]
                i += 1
                k += 1
            while j < stop:
                buffer[k] = order[j]
                j += 1
                k += 1
            start += 2 * width
        swap(order, buffer)
        width *= 2
    return order^
