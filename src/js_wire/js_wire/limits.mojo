# =============================================================================
# limits.mojo: the caps every untrusted field is held to.
#
# The port of crates/js-agent-wire/src/limits.rs. A message crosses a trust
# boundary: an agent is a semi-trusted machine, and a server may be older or
# newer than the agent it talks to. Each cap is a named constant so a caller
# (and the tests) can refer to it, and each is generous for real use: a value
# at the cap is accepted, one above it is refused. These caps are the only
# bound on what a decoded message can hold; a transport still bounds the body
# it reads before it decodes (`HEARTBEAT_BODY_BUDGET`, `REPLY_BODY_BUDGET`).
# The table of which field each cap bounds is the Rust module's header.
# =============================================================================

from js_types import MAX_OPEN_FILES as _TYPES_MAX_OPEN_FILES
from js_types import MIN_OPEN_FILES as _TYPES_MIN_OPEN_FILES
from js_types.env import MAX_ENV_NAME_LEN
from js_types.path import MAX_PATH_LEN as _TYPES_MAX_PATH_LEN

# Longest id, in bytes: run, lease, host, pool, instance and provider ids.
comptime MAX_ID_LEN: Int = 128
# Longest container image reference, in bytes: the whole
# `name[:tag][@digest]` string, not the 255-character limit docker puts on the
# name alone.
comptime MAX_IMAGE_LEN: Int = 512
# Most arguments after the image.
comptime MAX_ARGS: Int = 1024
# Longest single argument, in bytes.
comptime MAX_ARG_LEN: Int = 16 * 1024
# Most bytes all arguments of one job may hold together.
comptime MAX_ARGS_TOTAL_BYTES: Int = 256 * 1024
# Longest `program` of a run or a native job, in bytes: `js-types`' bound on a
# path.
comptime MAX_PROGRAM_LEN: Int = _TYPES_MAX_PATH_LEN
# Most environment entries on a run, a native job or a job start.
comptime MAX_ENV: Int = 256
# Longest environment variable name, in bytes.
comptime MAX_ENV_KEY_LEN: Int = MAX_ENV_NAME_LEN
# Longest environment variable value, in bytes.
comptime MAX_ENV_VALUE_LEN: Int = 16 * 1024
# Most bytes the names and values of one run's, native job's or job start's
# environment may hold together.
comptime MAX_ENV_TOTAL_BYTES: Int = 128 * 1024
# Most inputs on a run or a native job.
comptime MAX_INPUTS: Int = 256
# Most declared outputs on a run or a native job.
comptime MAX_OUTPUTS: Int = 256
# Most mounts on one job: a run start's `mounts`, and a job start's path
# `mounts`.
comptime MAX_MOUNTS: Int = 64
# Longest mount root name, in bytes.
comptime MAX_ROOT_NAME_LEN: Int = 64
# Longest path below a mount root, in bytes: `js-types`' bound on a path.
comptime MAX_REL_LEN: Int = _TYPES_MAX_PATH_LEN
# Most declared outputs of a VM job start (`JobStartSpec.vm_outputs`).
comptime MAX_VM_OUTPUTS: Int = 64
# Most layers of a job start's root (`JobStartSpec.layers`).
comptime MAX_LAYERS: Int = 16
# Longest name of a provider of a layer or a mount, in bytes (`mount-provider.`
# and the name stay under `MAX_CAPABILITY_KEY_LEN`).
comptime MAX_PROVIDER_NAME_LEN: Int = 32
# Longest ref of a provider source, in bytes: a name of what the provider
# reads, never the tree itself.
comptime MAX_PROVIDER_REF_LEN: Int = 1024
# Longest host path of a layer or a mount, and longest mount target, in bytes,
# a target's leading `/` included: `js-types`' bound on a path, which the
# server holds a job's paths to as well.
comptime MAX_PATH_LEN: Int = _TYPES_MAX_PATH_LEN
# Most files one job may be given (`JobSpec.files`).
comptime MAX_RUN_FILES: Int = 8
# Longest run file name, in bytes; the same grammar and cap as a mount root
# name.
comptime MAX_RUN_FILE_NAME_LEN: Int = MAX_ROOT_NAME_LEN
# Most bytes of contents in one run file.
comptime MAX_RUN_FILE_LEN: Int = 16 * 1024
# Most bytes of contents all the run files of one job may hold together.
comptime MAX_RUN_FILES_TOTAL_BYTES: Int = 64 * 1024
# Most labels on a hello or a job.
comptime MAX_LABELS: Int = 64
# Longest label key, in bytes.
comptime MAX_LABEL_KEY_LEN: Int = 128
# Longest label name (the part after any `prefix/`), in bytes; the same 63 as
# a label value.
comptime MAX_LABEL_NAME_LEN: Int = 63
# Longest single dot-separated DNS label of a label-key prefix, in bytes
# (RFC 1035).
comptime MAX_DNS_LABEL_LEN: Int = 63
# Longest label value, in bytes; this is the limit `js-types` puts on a label
# value.
comptime MAX_LABEL_VALUE_LEN: Int = 63
# Most capabilities a hello may report.
comptime MAX_CAPABILITIES: Int = 64
# Longest capability key, in bytes.
comptime MAX_CAPABILITY_KEY_LEN: Int = 64
# Longest capability value, in bytes, except the capability
# `BUNDLE_CAPABILITY`, whose value is `MAX_BUNDLE_CAPABILITY_VALUE_LEN` at
# most; see `capability_value_max`.
comptime MAX_CAPABILITY_VALUE_LEN: Int = 128
# The capability a host reports its held bundle digests under,
# comma-separated.
comptime BUNDLE_CAPABILITY: StaticString = "bundle"
# The most digests the capability `BUNDLE_CAPABILITY` holds.
comptime MAX_BUNDLE_CAPABILITY_DIGESTS: Int = 16
# Longest value of the capability `BUNDLE_CAPABILITY`, in bytes: that many
# digests of 71 bytes (`sha256:` and 64 hex digits) and the commas between
# them.
comptime MAX_BUNDLE_CAPABILITY_VALUE_LEN: Int = MAX_BUNDLE_CAPABILITY_DIGESTS * 72 - 1
# The capability a Mac reports the builds of its ready Xcodes under
# (`16C5032a`), each a build id (`is_xcode_build`), ascending and joined with
# `,`, which a build never holds; absent when it has none. A job start names
# one of them (`JobStartSpec.xcode`).
comptime XCODE_CAPABILITY: StaticString = "xcode"
# Most bundle digests in a `Caps` frame.
comptime MAX_CAPS_BUNDLES: Int = 256
# Most Xcode builds in a `Caps` frame.
comptime MAX_CAPS_XCODES: Int = 16
# Longest Xcode build id in a `Caps` frame, in bytes.
comptime MAX_XCODE_BUILD_LEN: Int = 32

# Most ports one job may declare (`JobSpec.ports`), most host ports a job
# start may name (`JobStartSpec.host_ports`), and most items of the capability
# `EGRESS_PORTS_CAPABILITY` (the host ports an agent allows).
comptime MAX_PORTS: Int = 16
# Longest value of the capability `EGRESS_PORTS_CAPABILITY`, in bytes: that
# many items of at most 11 bytes (`65535-65535`) and the commas between them.
comptime MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN: Int = MAX_PORTS * 12 - 1
# The capability an agent reports the host ports a job may declare under: the
# network module's `EGRESS_PORTS_CAPABILITY`, named here too so
# `capability_value_max` needs no import of it.
comptime _EGRESS_PORTS_KEY: StaticString = "egress-ports"


def capability_value_max(key: String) -> Int:
    """The longest value, in bytes, the capability `key` may have: a
    held-bundle list and a list of host ports are longer than the other
    capabilities, which are short facts."""
    if key == BUNDLE_CAPABILITY:
        return MAX_BUNDLE_CAPABILITY_VALUE_LEN
    if key == _EGRESS_PORTS_KEY:
        return MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN
    return MAX_CAPABILITY_VALUE_LEN


# Longest session secret, in bytes (see `Welcome.session`). A secret the
# registry issues is far shorter; the cap only bounds what a peer can send.
comptime MAX_SESSION_LEN: Int = 128
# Longest `agent_version` text, in bytes.
comptime MAX_VERSION_LEN: Int = 64
# Longest identity `document` of a hello, in bytes. An EC2 instance identity
# document is under 1 KiB and a Compute Engine identity token (`format=full`)
# under 2 KiB.
comptime MAX_IDENTITY_DOCUMENT_LEN: Int = 16 * 1024
# Longest identity `signature` of a hello, in bytes: an EC2 signature is about
# 180 bytes of base64.
comptime MAX_IDENTITY_SIGNATURE_LEN: Int = 4 * 1024
# Longest taint reason or check text, in bytes.
comptime MAX_TAINT_TEXT_LEN: Int = 256
# Longest result `detail` text, in bytes.
comptime MAX_DETAIL_LEN: Int = 1024
# Longest tail of one stream of a run's log in a result, in bytes. A result is
# resent in every heartbeat until acknowledged and the heartbeat body is held
# to `HEARTBEAT_BODY_BUDGET`, so the tail is kept small: two streams at this
# size are a quarter of the budget, before JSON escaping.
comptime MAX_LOG_STREAM_LEN: Int = 8 * 1024
# Longest `detail` of an exclusive refusal, in bytes; the scheduler never
# parses it.
comptime MAX_REFUSAL_DETAIL: Int = 256
# Longest refusal code, in bytes.
comptime MAX_CODE_LEN: Int = 64
# Most GPUs one host may report, and most device indices one job may name.
comptime MAX_GPUS: UInt64 = 256
# Longest GPU uuid or model text, in bytes.
comptime MAX_GPU_TEXT_LEN: Int = 128
# Most runs a hello or heartbeat may list as held.
comptime MAX_HELD: Int = 4096
# Most results in a heartbeat, and most acknowledgements in a reply.
comptime MAX_RESULTS: Int = 4096
# Most commands in one reply.
comptime MAX_COMMANDS: Int = 1024
# Most thousandths of a core a host or job may name (about 4 million cores).
# With `MAX_MEMORY_BYTES` it keeps the sum over 2^18 hosts below `UInt64.MAX`.
comptime MAX_CPU_MILLIS: UInt64 = UInt64(1) << 32
# Most bytes of memory a host or job may name (32 TiB); see `MAX_CPU_MILLIS`.
comptime MAX_MEMORY_BYTES: UInt64 = UInt64(1) << 45
# Most bytes of scratch disk a host or job may name: 2^46 - 1, one byte short
# of 64 TiB, so that the sum over 2^18 hosts or jobs (the bound
# `MAX_CPU_MILLIS` and `MAX_MEMORY_BYTES` keep) stays below `UInt64.MAX`.
comptime MAX_DISK_BYTES: UInt64 = (UInt64(1) << 46) - 1
# Most whole GiB of free scratch disk a heartbeat may say (the part of
# `MAX_DISK_BYTES` a GiB can count).
comptime MAX_DISK_GIB: UInt64 = MAX_DISK_BYTES >> 30
# Most processes a job may be limited to (the Linux default `pid_max`
# ceiling).
comptime MAX_PIDS: UInt64 = 4_194_304
# Fewest open files a job start may book (`booked.open_files`): launchd's
# default soft limit.
comptime MIN_OPEN_FILES: UInt64 = _TYPES_MIN_OPEN_FILES
# Most open files a job start may book (`booked.open_files`).
comptime MAX_OPEN_FILES: UInt64 = _TYPES_MAX_OPEN_FILES
# Longest wall-time limit of one job, in milliseconds (seven days).
comptime MAX_WALL_MS: UInt64 = 7 * 24 * 60 * 60 * 1000
# Largest lease-count cap a host may announce.
comptime MAX_LEASE_CAP: UInt64 = 4096
# Shortest heartbeat interval a welcome may set, in milliseconds; a smaller
# one would make the agent heartbeat in a busy loop.
comptime MIN_HEARTBEAT_INTERVAL_MS: UInt64 = 250
# Longest heartbeat interval a welcome may set, in milliseconds (one hour).
comptime MAX_HEARTBEAT_INTERVAL_MS: UInt64 = 60 * 60 * 1000
# Longest grace a welcome may set, in milliseconds (one day).
comptime MAX_GRACE_MS: UInt64 = 24 * 60 * 60 * 1000
# Shortest silence limit a welcome may set (`Welcome.silence_limit_ms`), in
# milliseconds (ten minutes): the server refuses a shorter
# `server.silence_limit` at load.
comptime MIN_SILENCE_LIMIT_MS: UInt64 = 10 * 60 * 1000
# Longest silence limit a welcome may set, in milliseconds (seven days, the
# longest wall limit of a job, `MAX_WALL_MS`).
comptime MAX_SILENCE_LIMIT_MS: UInt64 = MAX_WALL_MS

# Most lease ids in a load's `covered` list, and most records in its `clocks`
# list. A node of 88 threads has 88 leases at most; an agent with more sends
# the 96 oldest.
comptime MAX_LOAD_LEASES: Int = 96
# Most minute records in one load. A full node closes about 96 minutes a
# minute and beats 12 times a minute, so this is 12 times the need; a backlog
# drains over beats.
comptime MAX_LOAD_MINUTES: Int = 64
# The last minute index a load names. It means "this minute or later": the
# agent folds every later minute into it with the larger value of each field,
# and a receiver merges repeats of it the same way. It is one less than the 64
# points of a curve.
comptime TAIL_MINUTE: UInt16 = 63
# Longest lease id in a load, in bytes: `u64::MAX-u64::MAX`. A load's lease id
# is held to this and to the `term-seq` form, not to `MAX_ID_LEN`.
comptime MAX_LEASE_REF_LEN: Int = 41
# Most values in each of a load's per-second lists (`second_cpu_millis` and
# `second_cpu_pressure_some_permille`): three beats' worth at the 5 s default
# beat, so a beat or two lost in a row still leaves the seconds before them in
# the next one that arrives.
comptime MAX_LOAD_SECONDS: Int = 16
# The most a `NodeLoad` at every cap serialises to, in bytes. A host that
# reports a load must leave this much of the heartbeat body for it.
comptime MAX_LOAD_BYTES: Int = 28 * 1024
# The body a server reads for a heartbeat, in bytes; the server's own limit
# must equal it. The agent holds what it lists to this body itself.
comptime HEARTBEAT_BODY_BUDGET: Int = 65_536
# The body an agent reads for a heartbeat reply (or any other answer of the
# server), in bytes; the agent's client reads no more.
comptime REPLY_BODY_BUDGET: Int = 1024 * 1024

# Longest `LogSink.endpoint`, in bytes.
comptime MAX_LOG_ENDPOINT_LEN: Int = 512
# Longest `LogSink.region`, in bytes.
comptime MAX_LOG_REGION_LEN: Int = 64
# Longest `LogSink.bucket`, in bytes: the longest S3 bucket name.
comptime MAX_LOG_BUCKET_LEN: Int = 63
# Longest job id a `LogSink` is accepted for, in bytes: the service's job id.
# A start of a longer id (the wire allows `MAX_ID_LEN`) runs without live
# logs.
comptime MAX_LOG_JOB_ID_LEN: Int = 63
# Longest `LogSink.prefix`, in bytes: a configured prefix of 512 bytes, `/`, a
# job id of `MAX_LOG_JOB_ID_LEN` bytes and the trailing `/`.
comptime MAX_LOG_PREFIX_LEN: Int = 512 + 1 + MAX_LOG_JOB_ID_LEN + 1
# Longest access key id or secret access key of a `LogGrant`, in bytes.
comptime MAX_LOG_CREDENTIAL_FIELD: Int = 128
# Longest session token of a `LogGrant`, in bytes. With it a grant at every
# cap is 4,464 bytes of JSON, far inside `REPLY_BODY_BUDGET`.
comptime MAX_LOG_SESSION_TOKEN: Int = 4096
