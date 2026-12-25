"""The agent wire, in Mojo: the port of the Rust crate `js-agent-wire`.

The messages a host agent and the server exchange over HTTP/1.1 with JSON (the
hello, the heartbeat, the dispatch poll and their replies), what each carries
and how each is checked. The package root re-exports what the Rust crate's
root re-exports; `limits`, `refusal`, `protocol`, `per_job`, `sizing` and
`dispatch` are modules of their own there too.
"""

from .caps import Caps, LOG_UPLOAD_CAPABILITY, ONE_JOB_CAPABILITY, ReadModel, bundle_capability, is_xcode_build
from .class_ import EGRESS_TARGET_CAPABILITY, EgressClass, PrincipalClass
from .command import Command, JobSpec
from .defaults import (
    DEFAULT_GRACE_MS,
    DEFAULT_HEARTBEAT_INTERVAL_MS,
    DEFAULT_HELLO_BURST,
    DEFAULT_HELLO_INTERVAL_MS,
    RETRY_AFTER_CAP_MS,
    grace_covers_heartbeats,
)
from .dispatch import DISPATCH_CAPABILITY, DISPATCH_PATH, DispatchAck, DispatchKind, DispatchPoll, DispatchReply, Dispatched
from .env import check_env
from .error import Rule, ValidationError
from .files import RunFile, validate_files
from .heartbeat import Heartbeat, swap_claim
from .held import HeldRun
from .hello import Hello, HelloReply, InstanceIdentity, Refused, Welcome
from .identity import SignedIdentity
from .kind import StartKind
from .load import LeaseClock, LeaseMinute, LoadDrops, NodeLoad, lease_parts
from .log_sink import LogGrant, LogGrantState, LogReport, LogSink
from .native import (
    BUNDLE_ENTRYPOINT_MAX,
    BUNDLE_PROGRAM_PREFIX,
    InputRef,
    NetworkLevel,
    OutputKind,
    OutputSpec,
    Placement,
    TreeUnavailable,
)
from .network import EGRESS_CAPABILITY, EGRESS_PORTS_CAPABILITY, NetworkCeiling, PortRange
from .per_job import HeldJob, JobResult, JobResultAck, JobUsage
from .platform import ImagePlatform, check_platform
from .protocol import PROTOCOL_MAJOR, PROTOCOL_NAME, ProtocolRange
from .reply import HeartbeatReply, RefusedCommand, ReplyCheck
from .rootfs import HostPort, JobMount, Layer, MountMode, MountSource, PortProtocol, Propagation, is_provider_name
from .run import NativeSpec, RunSpec
from .run_result import ExclusiveRefusal, RefusalReason, ResultAck, RunResult, Taint
from .series import (
    CPU_SERIES_MAX_POINTS,
    CPU_SERIES_POINTS_PER_CORE,
    MEMORY_SERIES_BYTES_PER_POINT,
    MEMORY_SERIES_MAX_POINTS,
    CpuPeak,
    CpuSeries,
    CpuThrottle,
    MemorySeries,
)
from .shape import GpuDevice, WireAccelerator, WireShape
from .sizing import BookedFrom, StartSizing
from .start import (
    HELD_BEAT_CAPABILITY,
    HOST_JOBS_CAPABILITY,
    LOAD_ADMISSION_CAPABILITY,
    PER_JOB_CAPABILITY,
    SILENCE_BOUND_CAPABILITY,
    START_FENCE_CAPABILITY,
    BookedResources,
    JobStartSpec,
)
from .vocab import Ack, HeldState, Isolation, Limits, LogTail, Mount, Outcome, Phase, StopReason
