"""`js_bundle`: the bundle format of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-bundle` (crates/js-bundle): the names and vocabularies of a bundle (`TreeName`, `DiffId`,
`DottedVersion`, `NetworkLevel`, `EnvOp`, `ReadGrantKind`, `XcodeComponent`, `XcodeNeed`), the placeholder strings
(`Template`), the config document (`BundleConfig`: `parse`, `validate`, `to_canonical_json`), resolving a config for a run
(`materialise`, `Inputs`, `Materialised`, `tree_path`), the path rules and the model of a layer's tree (`check_path`,
`check_target`, `Tree`, its symlink walker), the zstd side of a layer (`compress`, `decode_layer`, `read_frame_head`), the
packer (`pack_tar`, `pack_layer`) and the extractor (`unpack_tar`, `unpack_layer`, `unpack_layer_file`, `Limits`). Nothing
reads a clock, opens a socket or holds a hashed collection. The public API takes and returns owned values only; no
pointers. A refusal that Rust returns in an `Err` is a typed error, raised.
"""

from .config import (
    BundleConfig,
    Built,
    Entrypoint,
    EnvOp,
    EnvRule,
    Layer,
    NetworkLevel,
    ReadGrantKind,
    Seatbelt,
    XcodeComponent,
    XcodeNeed,
)
from .env import check_env_name
from .error import ConfigError, Defect, EnvNameError, ExpandError, MaterialiseError, TemplateError
from .limits import (
    MAX_CONFIG_BYTES,
    MAX_ENTRIES,
    MAX_ENV_BYTES,
    MAX_ENV_RULES,
    MAX_JSON_ERROR_BYTES,
    MAX_LAYERS,
    MAX_TOTAL_BYTES,
    MAX_VALUE_BYTES,
    MAX_VALUES_PER_RULE,
)
from .materialise import Inputs, Materialised, SYSTEM_PATH, materialise, tree_path
from .media import ARTIFACT_TYPE, CONFIG, LAYER_TAR, LAYER_TAR_ZSTD, LayerEncoding, MANIFEST
from .names import DiffId, FieldParseError, TreeName
from .pack import Packed, PackedTar, PackError, pack_layer, pack_tar
from .pairs import EnvPair, NamedPath
from .stream import FrameHead, MAX_WINDOW_BYTES, StreamError, compress, decode_layer, read_frame_head
from .template import Segment, Template
from .tree import (
    DEFAULT_MODEL_BYTES,
    EntryDefect,
    LinkDefect,
    MAX_COMPONENT_BYTES,
    MAX_DEPTH,
    MAX_HOPS,
    MAX_PATH_BYTES,
    MAX_TARGET_BYTES,
    MODEL_ENTRY_OVERHEAD,
    NameDefect,
    Node,
    Tree,
    TreeRefusal,
    WALK_BASE_STEPS,
    WALK_STEPS_PER_LINK,
    check_path,
    check_target,
    show,
)
from .unpack import END_BLOCKS, Limits, UnpackError, Unpacked, unpack_layer, unpack_layer_file, unpack_tar
from .version import DottedVersion
