# =============================================================================
# engine_open_files.mojo: the engine's use of the open files its classes' runs
# held.
#
# The port of the `impl Engine` of crates/js-sched-placer/src/open_files_learned.rs
# (`sized_job`, `learn_open_files`).
#
# Differences from Rust:
#
#   - Free functions that take the engine first; they are here and not in
#     `open_files_learned` because that module is below `engine`.
#   - `sized_job` takes the bounds of the hosts the pass offers, which
#     `open_bounds` reads once from the offers, in place of the hosts: a walk
#     sizes every job against the same hosts.
# =============================================================================

from js_jobs import JobRecord
from js_sched.ordered import OrderedMap
from js_sizing import Day
from js_types import HostId

from .engine import Engine
from .open_files_learned import bounds_of
from .room import OpenHost
from .sizes_on import sized


def open_bounds(open: OrderedMap[HostId, OpenHost]) -> Optional[Tuple[UInt64, UInt64]]:
    """The bounds of a learned charge on the hosts `open`: the largest default of
    their open-file tables, and the most one job may be charged on any of them;
    nothing when no host books open files (`open_files_learned.bounds_of`)."""
    var offers = List[OpenHost]()
    for i in range(len(open)):
        offers.append(open.value_at(i))
    return bounds_of(offers)


def sized_job(
    engine: Engine, job: JobRecord, day: Day, bounds: Optional[Tuple[UInt64, UInt64]]
) -> JobRecord:
    """`job` as the walk of a pass whose hosts give `bounds` (`open_bounds`) books
    it on `day`: sized from its class's history (`sizes.sized`), then asking for
    its class's learned open files."""
    return engine.open_files.sized(sized(engine.sizes, job, day), bounds)


def learn_open_files(mut engine: Engine, job: JobRecord):
    """Keeps the open-file peak of `job`, a run freed while the engine serves
    (`LearnedOpenFiles.learn`)."""
    engine.open_files.learn(job)
