"""`js_caps`: worker capabilities, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-caps` (crates/js-caps): parsers over the text a node's OS publishes about its CPU
(Linux `/proc/cpuinfo`, macOS `sysctl hw.optional`) and GPUs (Linux PCI functions in sysfs), the ISA levels that text
implies, and matching of an action's capability request against a node. Pure: it reads no clock, opens no socket,
reads no file and draws no random number.

- `CpuCaps` holds a node's architecture (`Arch`: `x86_64` or `arm64`, with `aarch64` read as `arm64`), every feature
  it reports (kernel names) and its highest ISA level: an x86-64 psABI level (`X86Level`) or an Armv8 version
  (`ArmVersion`). These types are `js_types`', re-exported here and never a second copy.
- `gpus_from_linux_pci` and `gpus_from_macos_sysctl` count a node's GPUs, the `gpu` capacity a request books whole
  and exclusively; `gpu_cores_from_macos_ioreg` and `metal_family_of_apple_chip` describe a Mac's.
- `Request` and `NodeCaps` match with typed comparisons: exact, at least for ordered levels, subset for feature sets,
  membership for sets a node reports (`xcode`, and `vm.image` on its digest), minimums for countable resources, and
  one iOS device that satisfies every device attribute (`ios.device=1`).
- `request_from_platform` reads an action's REAPI platform (`OSFamily`, `ISA` and kbf's own keys, the names in any
  case: `property_name`) as a request; `node_caps_from_report` reads a daemon's node report as the capabilities
  requests are matched against. In Rust these are `Request::from_platform` and `NodeCaps::from_report`; a Mojo module
  cannot add a method to a struct of another module, so each is a function.
- The accelerator vocabulary: `Accelerator`, `AcceleratorNeed`, their comparison and the alias table (`aliases()`,
  `families()`), defined in `js_types` and re-exported unchanged; `request_need` converts a request's accelerator into
  the booked GPUs and the `accelerator.*` keys a `Request` and a `NodeCaps` match on.
- `HostContract` is what a pool requires of the capabilities a host reports about how it runs jobs (`RUNTIME`,
  `GPU_TOOLKIT`, `EXEC`), and `HostOpenFiles` the open-file table a Mac host books its jobs against.

The `(key, value)` pairs of a request's properties and of a node report are `CapEntry` values in a `List`; the
ordered text maps and sets are `TextMap` (from `js_types`) and `TextSet`. The public API takes and returns owned
values only; no pointers.
"""

from js_types import (
    ACCEL_COUNT_KEY,
    ACCEL_FORM_FACTOR_KEY,
    ACCEL_INTERCONNECT_KEY,
    ACCEL_KEYS_LEN,
    ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY,
    ACCEL_VENDOR_KEY,
    APPLE_M,
    AccelError,
    Accelerator,
    AcceleratorMiss,
    AcceleratorNeed,
    Alias,
    Arch,
    ArmVersion,
    CapEntry,
    Family,
    FormFactor,
    Interconnect,
    IsaLevel,
    MAX_MEMORY_GIB,
    Model,
    NVIDIA_A10,
    NVIDIA_A100,
    NVIDIA_B200,
    NVIDIA_H100,
    NVIDIA_RTX_A6000,
    Resolved,
    TextMap,
    UnknownArch,
    UnknownIsaLevel,
    Variant,
    Vendor,
    X86Level,
    accel_keys,
    accelerator_of,
    aliases,
    families,
    vendor_of,
)

from .accel import (
    AcceleratorRequest,
    RequestNeed,
    RequestNeedError,
    check_stated,
    request_need,
)
from .cpu import CpuCaps
from .gpu import (
    GPU_KIND_NATIVE,
    PciFunction,
    gpu_cores_from_macos_ioreg,
    gpus_from_linux_pci,
    gpus_from_macos_sysctl,
    metal_family_of_apple_chip,
)
from .host import (
    BUNDLE,
    BUNDLE_ROOT,
    Breach,
    COMPRESSOR,
    DISK_GIB,
    EXEC,
    FLAG_SET,
    FULL_DISK_ACCESS,
    FUSE_DEVICE,
    FUSE_JOBS,
    FUSE_URING,
    GPU_PASSTHROUGH,
    GPU_TOOLKIT,
    HostContract,
    LAYERED_ROOTFS,
    LOCAL_MOUNTS,
    MEMORY_CAP_BYTES,
    MOUNT_PROVIDER_PREFIX,
    OS_VERSION,
    RUNTIME,
    RUN_FILES,
    SCRATCH_DEFAULT_GIB,
    SCRATCH_QUOTA,
    SCRATCH_QUOTA_PROJECT,
    SWAP_BYTES,
    UNIX_SOCKETS,
    VM_MOUNTS,
    XCODE,
    ZSWAP,
    detected_keys,
    is_mount_provider_key,
    mount_provider_key,
)
from .matching import (
    Amounts,
    Consumable,
    DeviceTable,
    MemberSets,
    NodeCaps,
    device_attributes,
    report_only_keys,
    reserved_keys,
)
from .open_files import (
    HostOpenFiles,
    OPEN_FILES_BUDGET,
    OPEN_FILES_DEFAULT,
    OPEN_FILES_PER_JOB,
)
from .parse_error import ParseError
from .platform import (
    FromPlatformError,
    daemon_oses,
    property_name,
    reapi_keys,
    request_from_platform,
)
from .report import ReportError, node_caps_from_report
from .request import Request, RequestError, Unmet
from .text_set import TextSet
