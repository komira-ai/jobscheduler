"""`js_mac_pool`: the Seatbelt policy and profile of the macOS native pool, in Mojo (docs/design/mojo-jobscheduler.md,
step J35).

The port of the Rust crate `js-mac-pool` (crates/js-mac-pool): the paths and ports a profile may name (`AbsPath`,
`Ports`, `Net`), the policy (`SlotLayout`, `Caps`, `Policy`, `Narrowing`), the profile text and its parameters
(`Profile`, `SandboxInit`), the allow-list read model (the base set of each macOS version, the grants, the start-up
self-test and its `Assurance`), the scan of setuid files, the program of a run (`ToolPath`, `check_path_dirs`), the Xcode
catalog (`Catalog`, `XcodeFlag`) and the open-file budget (`budget`). The Rust crate's `seatbelt` and `xcode` modules are
this package's root: Mojo has no crate-private visibility, so every item is public.

Pure: no clock, no sleep, no socket, no hashed collection, no pointer in a public signature. It reads the file system (an
Xcode app, a setuid scan, a program and the `PATH` directories) through komira's `libc`; the Darwin calls that run a
profile are the callers'. A refusal that Rust returns in an `Err` is a typed error, raised.
"""

from .allow import AllowGrants, Assurance, BaseSet, MacosMajor, NoBaseSet, allow_reads
from .apply import InitError, SandboxInit
from .bounds import MAX_LISTED
from .grant import Match, MatchRule, PinnedTree, ReadGrant, is_directory_wide, kind_rules, xcode_support
from .net import MAX_PORTS, Net, Ports, PortsError
from .open_files import (
    Bound,
    BudgetError,
    HostFiles,
    MIN_PER_PROCESS,
    NonZeroU32,
    OpenFiles,
    ParseError,
    ZeroSlots,
    budget,
)
from .param import Param
from .path import AbsPath, MAX_PATH_BYTES, PathError
from .policy import Caps, MountGrant, Narrowing, Policy, ReadModel, SlotLayout
from .policy_error import PolicyError
from .profile import BuildError, LINK_OPS, Profile, SANDBOX_EXEC, floor
from .scan import PrivilegedScan, scan_privileged
from .selftest import (
    Canaries,
    Class,
    Failure,
    Failures,
    Fixture,
    KEYCHAIN_CANARY,
    Outcome,
    Role,
    SETUID_CANARY,
    STUB_OUTPUT,
    STUB_SOURCE,
    SelfTest,
    SelfTestError,
    Step,
    Why,
)
from .tool import BUNDLE_PREFIX, Entrypoint, ToolError, ToolPath, check_path_dirs
from .trees import MountTrees, TreesError
from .xcode import (
    Ask,
    Catalog,
    CatalogError,
    FlagError,
    HostXcode,
    MAX_BUILD_BYTES,
    Question,
    REASON_BYTES,
    Reply,
    State,
    XCRUN,
    Xcode,
    XcodeFlag,
)
