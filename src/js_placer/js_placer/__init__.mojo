# =============================================================================
# __init__.mojo: the placer of jobscheduler: the port of the part of the Rust
# crate `js-sched-placer` that reads no scheduler (see README.md), and the names
# its tests import from the package.
#
# The port of crates/js-sched-placer/src/lib.rs (its re-exports).
#
# Differences from Rust:
#
#   - The methods of `JobSizes` and `SchedPlacer` are free functions, exported
#     by name: `sized`, `observe`, `learn_freed`, `begin_teaching`, `teach`,
#     `learn_ended`, `load_sizes` and the others below.
#   - `bounds_of` is the sizes' (`sizes_base`); the open files' is
#     `open_files_bounds_of`.
#   - `ProviderRank` is `room.mojo`'s: `js_sched` has no such type.
#   - Every other name is the module's own: a test that needs one imports it
#     from `js_placer.<module>`.
# =============================================================================

from .sizes_base import (
    DEFAULT_COLD_CPU_MILLIS,
    DEFAULT_COLD_MEMORY_BYTES,
    ColdCpuOn,
    ColdMemoryOn,
    ColdSize,
    SIZE_CLASS_LABEL,
    SIZE_FALLBACK_LABEL,
    bounds_of,
    class_name,
    client_key_of,
    day_of,
    fallback_key_of,
    key_of,
    micros,
    millis,
)
from .sizes_kind import KindCurves
from .sizes_class import Curves
from .sizes_profile_bound import ProfileBudget
from .sizes_budget_on import (
    name_all_in_use,
    name_in_use,
    profile_memory,
    release_profiles,
    retain_in_use,
    set_profile_budget,
)
from .sizes_stored import LoadedSizes
from .sizes_teach import BRIDGE_PAGES, Teaching
from .sizes import JobSizes
from .sizes_on import curve_checks, log_sized, run_fit, set_bounds, sized, sized_from
from .sizes_observe_on import freed, learn_freed, observe, placed
from .sizes_stored_on import load_sizes, take_write, unwritten, write_sizes, written
from .sizes_teach_on import begin_teaching, learn_ended, teach
from .telemetry import (
    CheckCounts,
    CurveChecks,
    HostLoad,
    ProfileMemory,
    RatioHistogram,
    RunFit,
    Telemetry,
    fit_bounds_permille,
)
from .curves import (
    ClassChecks,
    CurveHosts,
    CurveSettings,
    CurveView,
    Errors,
    HostErrors,
    HostMemoryShadow,
    MemoryClassChecks,
    MemoryCurveHosts,
    MemoryShadowView,
    RecordDefinition,
    RecordResource,
    SumView,
    TermSource,
)
from .curve_table import HostTable
from .map import (
    DRIVER,
    GPU_KIND,
    MapError,
    VM_DRIVER,
    VM_SLOTS,
    WHOLE_DRIVER,
    booking,
    family_of,
    from_resources,
    host_id,
    lease_text,
    needs_of,
    vm_slots,
    worker,
)
from .room import OpenHost, Pictured, ProviderRank, Room, booked_on, on_host
from .jobs_retry import Placeable, placeable
from .whole_jobs import farm_of, store_of
from .open_files_learned import LearnedOpenFiles, RUNS_KEPT
from .open_files_learned import bounds_of as open_files_bounds_of
from .memory_room import FOR_LIFE_MS
from .log import LogLevel, PlaceLog
