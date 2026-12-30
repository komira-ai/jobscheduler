# =============================================================================
# sizes_kill_on.mojo: teaching a `JobSizes` the attempts of a job its host's
# memory ended.
#
# The port of the `impl JobSizes` of crates/js-sched-placer/src/sizes_kill.rs
# (`teach_kills`).
#
# Differences from Rust:
#
#   - `teach_kills` is a free function taking the `JobSizes`.
#   - `set_bounds` is called with a copy of the bounds: the function that
#     replays the runs held until bounds are known (`sizes_mean_on`) is the one
#     Rust calls as `self.set_bounds(self.bounds)`.
# =============================================================================

from js_jobs import Booked, JobRecord

from .sizes import JobSizes
from .sizes_base import PendingRun
from .sizes_kill import Kills, kills_of
from .sizes_mean_on import set_bounds
from .sizes_profile_on import profile_kill
from .sizes_target import keys_of_run


def teach_kills(mut sizes: JobSizes, job: JobRecord, booked: Booked, which: Kills, log: Bool):
    """Teaches the kills of `job`'s attempts that `which` reads, booked as
    `booked`: each is scored in its class's profile (`profile_kill`, which logs
    the check when `log` is set) and held until bounds are known, for the keys
    any other run of the job is taught to."""
    var kills = kills_of(job, booked, which)
    for i in range(len(kills)):
        profile_kill(sizes, job, kills[i], log)
        var keys = keys_of_run(job, kills[i].run)
        for k in range(len(keys)):
            sizes.pending.append(PendingRun(keys[k].copy(), kills[i].run.copy(), kills[i].day))
    var bounds = sizes.bounds.copy()
    set_bounds(sizes, bounds^)
