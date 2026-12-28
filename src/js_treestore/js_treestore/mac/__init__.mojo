"""The macOS side of the tree store: the sealer that makes a tree immutable with
`uchg`, and the checks made before a store starts on a Mac (the volume and the
securelevel).

The port of crates/js-treestore/src/mac. The logic is plain Mojo over values
that are read from the system through a value the caller passes (`SealOps`,
`VolumeReader`, `LevelReader`), so it is tested on every platform; the system
calls themselves are komira's `macos_sys` (`MacOps`, `SysctlLevel`), which
answers ENOSYS off Darwin.
"""

from .read import ReadError
from .seal import IMMUTABLE, Cloner, FlagSealer, SealOps, UserFlags
from .securelevel import LevelReader, SecurelevelError, check_securelevel
from .sys import MacOps, StartError, SysctlLevel, start_checks
from .volume import (
    MNT_IGNORE_OWNERSHIP,
    MNT_NOEXEC,
    VolumeError,
    VolumeFacts,
    VolumeReader,
    check_volumes,
)
from .fakes import FakeOps
