# =============================================================================
# sizes_teach_on.mojo: the history a server teaches from the ended jobs its job
# store holds, read after it serves (`docs/design/sizing.md`, "Where the history
# lives"), as functions over `JobSizes`: `begin_teaching` when the server starts,
# `read_page` for each page of the ended jobs, `teach` when the read ends or
# stops, and `learn_ended` that does the three at once. The types and the
# module's account of how a teaching works are in `sizes_teach`.
#
# The port of crates/js-sched-placer/src/sizes_teach.rs: `History::of`,
# `History::exchange`, `Teaching::read_page`, `SchedPlacer::begin_teaching`,
# `SchedPlacer::teach` and `SchedPlacer::learn_ended`.
#
# Differences from Rust:
# - Each is a free function: `history_of(sizes)` and `exchange(history, sizes)`
#   for the two of `History`; `read_page(teaching, jobs, sizes)` takes the
#   `JobSizes` Rust's took the placer for, and none of them takes the engine's
#   lock. The three of `SchedPlacer` take the `JobSizes` and the placer's farm
#   time `now` as arguments, where Rust read `SchedPlacer::now()` (`teach` takes
#   it for how long the teaching took; `begin_teaching` stores it as
#   `begun_at`; `learn_ended` passes it to both).
# - `begin_teaching` and `read_page` raise the `JobStoreError` Rust's `Result`
#   held; `learn_ended` raises the first one of a read after it has taught what
#   the held runs hold, as Rust's `Err` came after the `teach`.
# - The history that `History::of` and `begin_teaching` clone is built by
#   `summaries_copy` (see `sizes_teach`); the profiles and the pending runs are
#   copied.
# - A page is walked in the order `sorted_by_end` gives, over the page's own
#   list, where Rust sorted it in place.
# =============================================================================

from js_jobs import IdSource, JobStore, JobStoreError, MAX_PAGE
from js_jobs.store.freed import FreedRun
from js_sched.ordered import set_contains, set_insert
from js_state import Store
from js_types import JobId
from js_types.sched import FarmTime

from .sizes import JobSizes
from .sizes_base import PendingRun
from .sizes_kill import Kills
from .sizes_observe_on import freed, observe, observe_logged
from .sizes_profile_on import log_checks_start
from .sizes_stored_on import all_changed
from .sizes_teach import (
    Held,
    History,
    Teaching,
    newest_runs,
    sorted_by_end,
    summaries_copy,
)


def history_of(sizes: JobSizes) -> History:
    """The parts of `sizes` that teaching a run changes, as they stand."""
    return History(
        summaries_copy(sizes.summaries),
        sizes.profiles.copy(),
        sizes.pending.copy(),
    )


def exchange(mut history: History, mut sizes: JobSizes):
    """Exchanges the parts of `history` with those of `sizes`."""
    swap(history.summaries, sizes.summaries)
    swap(history.profiles, sizes.profiles)
    swap(history.pending, sizes.pending)


def read_page[
    S: Store, I: IdSource
](
    mut teaching: Teaching, jobs: JobStore[S, I], mut sizes: JobSizes
) raises JobStoreError -> Bool:
    """Reads the next page of the freed allocations `jobs` holds, oldest free
    first (at most `MAX_PAGE`, `JobStore.freed_page_oldest_first`), and teaches
    each ended job of it that the passes of `sizes` do not follow, with what its
    allocation booked, in the order the jobs ended, to the teaching's history;
    the page is not kept. Answers whether a page remains; once none does, the
    teaching is read through and a further call reads nothing. Raises the first
    `JobStoreError` of the page's reads; nothing of the page is taught."""
    if teaching.read:
        return False
    var page = jobs.freed_page_oldest_first(teaching.resume, MAX_PAGE)
    var order = sorted_by_end(page.runs)
    # The jobs the passes follow: the live allocations of the last pass and
    # every job a pass named freed since the teaching began.
    var followed = List[JobId]()
    for i in range(len(sizes.live)):
        _ = set_insert(followed, sizes.live.key_at(i))
    if sizes.held:
        for i in range(len(sizes.held.value().named)):
            _ = set_insert(followed, sizes.held.value().named[i].copy())
    exchange(teaching.history, sizes)
    for n in range(len(order)):
        var at = order[n]
        if not set_contains(followed, page.runs[at].job.id):
            teaching.ended_jobs += 1
            if observe(sizes, page.runs[at].job, page.runs[at].booked):
                teaching.ended_taught += 1
    exchange(teaching.history, sizes)
    teaching._pages += 1
    teaching.resume = page.resume.copy()
    teaching.read = not Bool(teaching.resume)
    return not teaching.read


def begin_teaching[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    mut sizes: JobSizes,
    now: FarmTime,
    bridge_pages: Int,
) raises JobStoreError -> Teaching:
    """Begins a teaching of the ended jobs `jobs` holds: reads the live
    allocations, takes them as those of the last pass, and holds from now on
    every run a pass frees, until the teaching is taught (`teach`). It reads the
    runs of the newest `bridge_pages` pages of freed allocations at most
    (`BRIDGE_PAGES` at a server's start) and teaches them the interim history the
    passes size from, in the order the jobs ended, so a class with a recent run
    is sized from it at the first pass; what it reads is set by the live
    allocations and `bridge_pages`, not by the history the store keeps. A read of
    those runs that fails is logged, and the interim history is taught the runs
    read before it. `now` is the placer's farm time. Raises the `JobStoreError`
    of the read of the live allocations: nothing is begun, and the passes teach
    what they free."""
    # The newest runs before the live allocations: a job freed between the two
    # reads is then not live, so no pass names it freed and teaches the interim
    # history it twice.
    var newest = newest_runs(jobs, bridge_pages, sizes.log)
    var order = sorted_by_end(newest)
    var live = jobs.live_allocations()
    _ = freed(sizes, live)
    var held = Held(
        runs=List[FreedRun](),
        named=List[JobId](),
        interim=summaries_copy(sizes.summaries),
        pending=List[PendingRun](),
    )
    for n in range(len(order)):
        var at = order[n]
        var taught = held.learn(
            newest[at].job, newest[at].booked, sizes.bounds, Kills.Every
        )
        for k in range(len(taught)):
            sizes.stored.summary_changed(taught[k])
    sizes.held = Optional[Held](held^)
    return Teaching(history_of(sizes), now, len(newest))


def teach(mut sizes: JobSizes, var teaching: Teaching, now: FarmTime) -> Int:
    """Teaches the history `teaching`: when it was read through, its history,
    taught each ended job it read that the passes did not follow, page by page,
    becomes the history; then each run the passes held since it was begun is
    taught, in the order they freed them. When it was not, the interim history
    the passes sized from becomes the history, and the held runs teach the
    profiles and the fit alone. From then on each pass teaches what it frees.
    With profiles kept (`Curves.Shadow`) it logs, between the two, that the
    shadow checks start: the classes profiled, the ended jobs taught and the
    seconds from `teaching.begun_at()` to `now`. Answers how many of the ended
    jobs read taught a class a memory sample (`observe`); 0 for a teaching not
    read through, which teaches the held runs alone."""
    var held = Held.empty()
    if sizes.held:
        held = sizes.held.take()
    var ended = 0
    var taught = 0
    if teaching.read:
        exchange(teaching.history, sizes)
        all_changed(sizes)
        ended = teaching.ended_jobs
        taught = teaching.ended_taught
    var took = now.saturating_duration_since(teaching.begun_at())
    log_checks_start(sizes, ended, took)
    for i in range(len(held.runs)):
        _ = observe_logged(sizes, held.runs[i].job, held.runs[i].booked, True)
    if not teaching.read:
        # The read did not end: the history is the interim one the passes sized
        # from, which holds the newest runs the start read and every held run,
        # with the runs it holds until bounds are known.
        swap(sizes.summaries, held.interim)
        swap(sizes.pending, held.pending)
    return taught


def learn_ended[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], mut sizes: JobSizes, now: FarmTime
) raises JobStoreError -> Int:
    """Teaches the history every ended job `jobs` holds whose allocation is
    freed, oldest free first and each page in the order its jobs ended: a
    teaching begun, read through and taught (`begin_teaching`, `read_page`,
    `teach`), all at `now`. Answers how many runs taught a class a memory sample
    (`observe`): a job that ended with no measured usage is read and not counted.
    Raises the first `JobStoreError` of a read, after the teaching it began is
    taught: no ended job is taught."""
    var teaching = begin_teaching(jobs, sizes, now, 0)
    var failure = Optional[JobStoreError]()
    var more = True
    while more:
        try:
            more = read_page(teaching, jobs, sizes)
        except e:
            failure = Optional[JobStoreError](e^)
            more = False
    var taught = teach(sizes, teaching^, now)
    if failure:
        raise failure.take()
    return taught
