"""`js_platform`: container platforms, in Mojo (docs/design/mojo-jobscheduler.md, sections 1.2 and 2.2).

The port of the Rust crate `js-platform` (crates/js-platform): the name of a platform (`PlatformId`), what a platform
could ever run (`PlatformCaps`, with `admits` and `union`) and the three required calls of `ContainerPlatform`
(`id`, `capabilities`, `can_ever_serve`). The five calls of a hostless platform's job (submit, observe, cancel, logs,
result) and the error they answer are not ported: no platform implements them. Pure: it reads no clock, opens no
socket and draws no random number.

The public API takes and returns owned values only; no pointers.
"""

from .caps import PlatformCaps
from .members import MemberSet
from .platform import ContainerPlatform
from .platform_id import PlatformId
