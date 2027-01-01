"""`js_contain`: the container layer of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, sections 2.2 and 2.3,
step J17).

The port of parts of the Rust crate `js-contain` (crates/js-contain) and of the lease driver of `js-agent`'s `crun`: the
OCI `config.json` writer for contained and host jobs with its hardening (`spec`, `container`, `devices`, `hardening`,
and the pinned seccomp profile of `seccomp_profile`, checked against its SHA-256), the lease cgroup over komira's
`cgroup` (`cgroup`), the CPU ceiling (`cpu_ceiling`), the `crun` driver over komira's `oci_runtime` and a process seam
(`crun`), the container init's install from caller-supplied bytes (`init`), the start of a lease's supervisor
(`supervise`) and the readers of the words crun and init report (`words`). Images, networking, logs, usage, GPUs, the
job file system and memory policies are later steps; no memory limit is ever written on a lease.

The names a caller uses are re-exported here; the helpers whose names are common words (`spec.bind`, `spec.mounts`,
`spec.filesystem`, `spec.rlimits`, `spec.unified`, `spec.namespaces`, `spec.normalized`,
`devices.given`, `devices.nodes`, `devices.rules`) are imported from their module.

The public API takes and returns owned values only; no pointers.
"""

from .cgroup import (
    Chown,
    LeaseCgroup,
    LeaseEvents,
    OomKind,
    OomOutcome,
    REMOVE_PAUSE_MS,
    REMOVE_TRIES,
    RemoveFailure,
    RemoveOnce,
    RemoveOnceError,
    SystemChown,
    SystemRemover,
    classify,
    count_of,
    cpu_weight,
    give_root_files,
    hand_over_no_follow,
    helpers_cgroup_name,
    job_owned_files,
    make_helper_cgroup,
    owned_path,
    parse_lease_events,
    remove_pass,
    retry_busy,
    root_owned_files,
)
from .container import (
    ACTION_ID,
    ACTION_SIZE,
    CONTAINER_OWNER,
    ContainerLimits,
    ContainerSpec,
    DAEMON_OWNER,
    DaemonIds,
    DeviceNode,
    Dirs,
    Ended,
    EnvVar,
    HostMount,
    Isolation,
    NOFILE_HIGH,
    NPROC_HIGH,
    SharedMount,
    U64_MAX,
    limits_for,
    own_hard_limit,
)
from .cpu_ceiling import (
    CPU_PERIOD,
    CPU_QUOTA_FLOOR,
    ceiling_millis,
    cpu_max,
    cpu_quota_us,
)
from .crun import (
    CALL_LIMIT_MS,
    CAPTURE_CAP,
    CrunCommand,
    CrunDriver,
    CrunError,
    CrunErrorKind,
    CrunProcess,
    CrunRun,
    JobDrop,
    JobIds,
    NAP_MS,
    STATE_REMOVAL_WAIT_MS,
    STATUS_FILE,
    SystemCrunProcess,
    child_launch_of,
    child_spec_of,
    code_of,
    exit_status_text,
    wait_gone,
    wait_recorded,
    wait_until_path,
)
from .devices import (
    DENY_ALL,
    DEVICE_ACCESS,
    DEVICE_MODE,
    fuse_node,
)
from .hardening import (
    seccomp,
    FUSE_CAPABILITY,
    PROFILE_SHA256,
    SeccompError,
    SeccompErrorKind,
    applies,
    capabilities,
    capability,
    from_profile,
    fuse_seccomp,
    fuse_syscalls,
    held_capabilities,
    masked_paths,
    profile_arch,
    readonly_paths,
)
from .init import (
    BytesFill,
    CopyFill,
    DAEMON_NAME,
    DEFAULT_DEST,
    Fill,
    INIT_NAME,
    INSTALL_DIR,
    InstallError,
    InstallErrorKind,
    NO_INIT_TEXT,
    create_report,
    install_daemon,
    install_init,
    publish,
    report_path,
)
from .seccomp_profile import (
    pinned_profile,
)
from .spec import (
    environment,
    HOSTNAME,
    HOST_INIT_OPTION,
    LISTEN_WAIT_SECS,
    OCI_VERSION,
    OVERLAY_OPTIONS,
    Placement,
    RUN_TMPFS,
    SpecError,
    SpecErrorKind,
    WRITABLE_DESTINATION,
    WRITABLE_DIR,
    WRITABLE_NAME,
    action_config,
    config_text,
    host_bind,
    host_capabilities,
    host_config,
    host_environment,
    init_argv,
    write_config,
)
from .supervise import (
    SuperviseError,
    SuperviseErrorKind,
    SupervisorStart,
    start_supervised,
    supervisor_arguments,
)
from .words import (
    crun_words,
    debug_quoted,
    init_words,
    lossy_text,
    read_text_or_empty,
    text_lines,
    valid_utf8,
)
