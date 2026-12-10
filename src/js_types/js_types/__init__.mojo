"""`js_types`: the plain data of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-types`, written step by step in the order of that page's section 6.2.
Pure: it reads no clock and opens no socket.

Modules:
  - version.mojo : `Version`, what a build's `--version --json` prints, and
                   `Version.parse`, the one parser of it, on komira's `json`;
                   `Version.check` (the build of a commit, a release
                   profile); `VersionFault`, its refusals; `Supported`,
                   `TooNew` and `understood`, the version numbers an
                   installer understands. The port of `js_types::sched::version`.

The public API takes and returns owned values only (`String`, `List`, `Optional`, the integers, the structs); no
pointers.
"""

from .version import (
    VERSION_CAP,
    VERSION_COMMIT,
    VERSION_FAILED,
    VERSION_MAX_DEPTH,
    VERSION_OVERSIZE,
    VERSION_PROFILE,
    VERSION_UNREADABLE,
    Supported,
    TooNew,
    Version,
    VersionFault,
    understood,
)
