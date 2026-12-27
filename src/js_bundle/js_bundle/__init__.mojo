"""`js_bundle`: the bundle format of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-bundle` (crates/js-bundle). This is the slice that step J35 needs: `DiffId`,
`DottedVersion`, `ReadGrantKind`, `XcodeComponent`, `LayerEncoding` with the media types, `Limits`, the path rules
(`check_path`, `check_target`, `NameDefect`) and `tree_path`. Step J33 ports the rest into this package. Pure: no clock,
no socket, no hashed collection. The public API takes and returns owned values only; no pointers. A refusal that Rust
returns in an `Err` is a typed error, raised.
"""

from .config import ReadGrantKind, XcodeComponent
from .materialise import tree_path
from .media import ARTIFACT_TYPE, CONFIG, LAYER_TAR, LAYER_TAR_ZSTD, LayerEncoding, MANIFEST
from .names import DiffId, FieldParseError
from .tree import (
    DEFAULT_MODEL_BYTES,
    MAX_COMPONENT_BYTES,
    MAX_DEPTH,
    MAX_PATH_BYTES,
    MAX_TARGET_BYTES,
    NameDefect,
    check_path,
    check_target,
)
from .unpack import END_BLOCKS, Limits
from .version import DottedVersion
