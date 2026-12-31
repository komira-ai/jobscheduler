# =============================================================================
# sizes_profile_demand_on.mojo: what the history does with the readings of the
# hosts: it keeps the window since each host's reading before, which the runs
# that ran in it are learned by.
#
# The port of `crates/js-sched-placer/src/sizes_profile_demand.rs`: the
# `impl JobSizes` block (`host_read`, `host_forgotten`).
#
# Differences from Rust:
# - The methods are free functions that take the history as their first
#   argument.
# =============================================================================

from js_types import HostId
from js_types.sched import FarmTime
from js_types.sched.usage import NodeLoad

from js_placer.sizes import JobSizes


def host_read(mut sizes: JobSizes, host: HostId, load: NodeLoad, cores: UInt64, now: FarmTime):
    """`host`, of `cores` millicores, read `load` at `now`: the window since its
    reading before is kept, which the runs that ran in it are learned by
    (`Squeezes.heard`)."""
    sizes.squeezes.heard(host, load, cores, now)


def host_forgotten(mut sizes: JobSizes, host: HostId):
    """`host` is forgotten, and the windows its readings showed with it."""
    sizes.squeezes.forget(host)
