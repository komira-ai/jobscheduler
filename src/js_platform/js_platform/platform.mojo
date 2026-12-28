# =============================================================================
# platform.mojo: `ContainerPlatform`, what runs a job's OCI image.
#
# The port of the three required calls of the `ContainerPlatform` trait of
# `crates/js-platform/src/lib.rs`. The five calls of a job's life (`submit`,
# `observe`, `cancel`, `logs`, `result`), the types they take and answer
# (`SubmitSpec`, `JobHandle`, `SubmitAck`, `JobState`, `CancelAck`,
# `LogStream`, `JobResult`) and the `PlatformError::NotBuilt` they answer are
# not ported: they are meaningful only for hostless platform kinds, and no
# kind implements them (design section 1.2).
# =============================================================================

from js_types import Requirements

from .caps import PlatformCaps
from .platform_id import PlatformId


trait ContainerPlatform:
    """A container platform: what runs a job's OCI image (design section 3.5).

    The three calls answer from the platform's own code and records, making no
    call."""

    def id(self) -> PlatformId:
        """The platform's name."""
        ...

    def capabilities(self) -> PlatformCaps:
        """What the platform could ever run."""
        ...

    def can_ever_serve(self, r: Requirements) -> Bool:
        """Whether the platform could ever serve a job that needs `r`, now or
        after any wait: admission refuses a job no platform of its pool could
        ever serve."""
        ...
