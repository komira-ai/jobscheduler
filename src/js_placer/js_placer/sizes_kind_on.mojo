# =============================================================================
# sizes_kind_on.mojo: whether a `JobSizes` teaches the kind's curve, and which
# mode it was set to.
#
# The port of the `impl JobSizes` of crates/js-sched-placer/src/sizes_kind.rs
# (`kind_curves`, `teaches_kinds`); `with_kind_curves` is a builder of
# `JobSizes`.
#
# Differences from Rust:
#
#   - `kind_curves` is `kind_curves_of`, a free function taking the `JobSizes`.
# =============================================================================

from .sizes import JobSizes
from .sizes_kind import KindCurves


def kind_curves_of(sizes: JobSizes) -> KindCurves:
    """Whether a class with no curve falls back to its kind's."""
    return sizes.kind_curves


def teaches_kinds(sizes: JobSizes) -> Bool:
    """Whether every run is taught to its kind's profiles as well as to its
    class's: the kind mode is not `KindCurves.Off`."""
    return sizes.kind_curves != KindCurves.Off
