"""`js_agent_host`: what the host agent says of its host, in Mojo (docs/design/mojo-jobscheduler.md, step J16).

The port of the host facts, the host contract, the hello of a Linux host, the trusted and flags files and the command
line of the Rust crate `js-agent` (crates/js-agent/src). Programs are started by the caller through komira's
`CommandRunner`; files are read through the `FileReader` seam; neither is reached any other way. It holds:

- `js_agent_host.text`: the Rust string rules the ports need (`rust_lines`, `rust_trim`, `is_utf8`, `octal`,
  `debug_quoted`).
- `js_agent_host.seams`: the file seam (`FileReader`, `SystemFiles`, `FileFacts`, `ReadFailed`);
  `js_agent_host.fake`: `FakeFiles` and `FakeCommands`, a machine in memory for tests and examples.
- `js_agent_host.trusted_file`, `js_agent_host.flags_file`, `js_agent_host.host_id`: the files whose writer is
  checked, the flags file expanded in place, and the host id of a facts file.
- `js_agent_host.cgroup`, `js_agent_host.facts`: the limits of the process's cgroup, and the detected CPUs, memory,
  GPUs, swap and machine id (`detect`).
- `js_agent_host.contract`: the capabilities a host reports.
- `js_agent_host.cli` and `js_agent_host.flags`: the 102 flags of the Rust build for Linux, the refusal by name of a
  flag of a part this release does not serve, the removed and foreign flags, and the typed flags (`read_agent_flags`).
- `js_agent_host.host`: `offer`, the hello of a Linux host.

Functions whose names are common words (`warning`, `cpu_millis`, `memory_bytes` of `cgroup`; `number`, `host_id` of
`facts`; `report` of `contract`; `words`, `expand` of `flags_file`) are imported from their module.
"""

from .cgroup import allowed_cpus, cpus_in, limit_bytes, quota_millis
from .cli import (
    AgentFlag,
    EXIT_USAGE,
    MACOS_ONLY,
    PROGRAM,
    Part,
    REMOVED,
    RemovedFlag,
    agent_flags,
    foreign_flag,
    not_served_flag,
    removed_flag,
)
from .contract import (
    ContractError,
    ToolkitHook,
    report_fuse,
    report_fuse_device,
    report_host_jobs,
    report_layered,
    report_mount_providers,
    report_native_jobs,
    report_per_job,
    report_run_files,
)
from .facts import (
    Detected,
    Gpus,
    Platform,
    ProbeFailed,
    accelerator,
    accepted,
    apple,
    class_of,
    detect,
    free_bytes,
    machine_id,
    meminfo_total,
    nvidia,
    parse_compressor_config,
    parse_meminfo_swap_total_bytes,
)
from .fake import FakeCommands, FakeFiles
from .flags import (
    ABOUT,
    AgentFlags,
    AgentRefusal,
    BadValue,
    KeyValue,
    agent_command,
    ignored_flags,
    key_value,
    read_agent_flags,
)
from .flags_file import FlagsFileError, FlagsFileErrorKind, expand_with
from .host import (
    OfferRefused,
    PreparedHello,
    capabilities,
    capped,
    class_,
    offer,
    offered_disk_bytes,
)
from .host_id import FactsError, FactsErrorKind, host_id_of
from .seams import FileFacts, FileReader, ReadFailed, SystemFiles
from .text import debug_quoted, is_utf8, octal, rust_lines, rust_trim
from .trusted_file import (
    Rule,
    TrustedFileError,
    TrustedRefusal,
    directory_of,
    read_trusted,
)
