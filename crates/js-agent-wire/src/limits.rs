//! The caps every untrusted field is held to.
//!
//! A message crosses a trust boundary: an agent is a semi-trusted machine, and a server
//! may be older or newer than the agent it talks to. Each cap is a named constant so a
//! caller (and the tests) can refer to it, and each is generous for real use: a value
//! at the cap is accepted, one above it is refused. No transport exists in this crate,
//! so these caps are the only bound on what a decoded message can hold; a transport
//! still bounds the body it reads before it decodes.
//!
//! | field | cap |
//! |---|---|
//! | ids (`run_id`, `lease_id`, `job_id`, `allocation_id`, `host_id`, `pool`, `instance_id`, `agent_process`, taint `run_id`) | [`MAX_ID_LEN`] bytes of `[A-Za-z0-9._-]`, leading alphanumeric |
//! | `session` | [`MAX_SESSION_LEN`] bytes of `[A-Za-z0-9._-]`, leading alphanumeric |
//! | `image` | at most [`MAX_IMAGE_LEN`] bytes in all (not docker's 255-character name limit) of the `name[:tag][@digest]` reference grammar (see `JobSpec::image`), no transport prefix |
//! | `bundle` | the same grammar and cap as `image` (see `JobSpec::bundle`); absent when the job has none |
//! | `args` | [`MAX_ARGS`] entries of [`MAX_ARG_LEN`] bytes, [`MAX_ARGS_TOTAL_BYTES`] in all, no NUL |
//! | `run` and native `program` | [`MAX_PROGRAM_LEN`] bytes, an absolute path |
//! | `run` and native `args` | as `args` |
//! | `run` and native `env`, and a job start's `env` (one check, [`crate::check_env`]) | [`MAX_ENV`] entries; key [`MAX_ENV_KEY_LEN`] bytes; value [`MAX_ENV_VALUE_LEN`]; [`MAX_ENV_TOTAL_BYTES`] in all |
//! | `run` and native `inputs`, `outputs` | [`MAX_INPUTS`], [`MAX_OUTPUTS`] entries; paths as a mount's `rel`, [`MAX_REL_LEN`] bytes |
//! | mounts | [`MAX_MOUNTS`] entries; root name [`MAX_ROOT_NAME_LEN`] bytes; `rel` [`MAX_REL_LEN`] bytes |
//! | run files | [`MAX_RUN_FILES`] entries; name [`MAX_RUN_FILE_NAME_LEN`] bytes of `[A-Za-z0-9._-]`, leading alphanumeric, none twice; contents [`MAX_RUN_FILE_LEN`] bytes each and [`MAX_RUN_FILES_TOTAL_BYTES`] in all, no NUL |
//! | labels | [`MAX_LABELS`] entries; key [`MAX_LABEL_KEY_LEN`] bytes in all, its name at most [`MAX_LABEL_NAME_LEN`] and each dot-separated label of its prefix at most [`MAX_DNS_LABEL_LEN`]; value [`MAX_LABEL_VALUE_LEN`] bytes |
//! | capabilities | [`MAX_CAPABILITIES`] entries; key [`MAX_CAPABILITY_KEY_LEN`]; value [`MAX_CAPABILITY_VALUE_LEN`], or [`MAX_BUNDLE_CAPABILITY_VALUE_LEN`] for `bundle` and [`MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN`] for `egress-ports` |
//! | a job start's `layers` | [`MAX_LAYERS`] entries; a host path [`MAX_PATH_LEN`] bytes, absolute, in normal form; an image as `image`; a provider's name [`MAX_PROVIDER_NAME_LEN`] bytes of `[a-z0-9-]`, leading letter, and its ref [`MAX_PROVIDER_REF_LEN`] bytes, no control or format character |
//! | a job start's `mounts` | [`MAX_MOUNTS`] entries; a host-path `source` as a layer's host path, a provider `source` as a layer's provider; a `sub_path` as a target after its `/`, or empty; `target` [`MAX_PATH_LEN`] bytes with its leading `/`, ASCII, outside the runtime's places, no two equal in any case |
//! | a job start's `vm_outputs` | [`MAX_VM_OUTPUTS`] entries; each as a layer's host path (absolute, in normal form, [`MAX_PATH_LEN`] bytes, no control character), none twice; only on a start of kind `vm` |
//! | a job start's `host_ports` | [`MAX_PORTS`] entries; `host_port` and a given `container_port` from 1 to 65535; no two of one protocol at one job port, none at a declared port's `container` |
//! | declared ports (`JobSpec::ports`) | [`MAX_PORTS`] entries, each port from 1 to 65535; the capability `egress-ports` [`MAX_PORTS`] items |
//! | caps frame | [`MAX_CAPS_BUNDLES`] digests, [`MAX_CAPS_XCODES`] Xcode builds of [`MAX_XCODE_BUILD_LEN`] bytes |
//! | free text (`agent_version`, taint, `detail`, `input_failure`) | [`MAX_VERSION_LEN`], [`MAX_TAINT_TEXT_LEN`], [`MAX_DETAIL_LEN`] bytes, no control or format character |
//! | exclusive refusal `detail` | [`MAX_REFUSAL_DETAIL`] bytes, no control or format character |
//! | signed identity of a hello (`identity`) | `document` 1 to [`MAX_IDENTITY_DOCUMENT_LEN`] bytes, `signature` at most [`MAX_IDENTITY_SIGNATURE_LEN`] bytes, any text |
//! | GPUs | [`MAX_GPUS`] devices or indices; uuid and model [`MAX_GPU_TEXT_LEN`] bytes |
//! | lists in a heartbeat or reply | [`MAX_HELD`] held runs, jobs, retired job ids or retired acks, [`MAX_RESULTS`] results, run acks or job acks, [`MAX_COMMANDS`] commands |
//! | node load in a heartbeat | [`MAX_LOAD_LEASES`] ids in each of `covered` and `clocks`, [`MAX_LOAD_MINUTES`] minute records, minute index 0 to [`TAIL_MINUTE`], lease ids [`MAX_LEASE_REF_LEN`] bytes, [`MAX_LOAD_SECONDS`] values in each of `second_cpu_millis` and `second_cpu_pressure_some_permille` (a pressure value at most 1000) |
//! | shape and limits | [`MAX_CPU_MILLIS`], [`MAX_MEMORY_BYTES`], [`MAX_DISK_BYTES`], [`MAX_DISK_GIB`], [`MAX_PIDS`], [`MIN_OPEN_FILES`] to [`MAX_OPEN_FILES`] open files, [`MAX_WALL_MS`], [`MAX_LEASE_CAP`] |
//! | session timing | [`MIN_HEARTBEAT_INTERVAL_MS`], [`MAX_HEARTBEAT_INTERVAL_MS`], [`MAX_GRACE_MS`] |
//! | log sink of a job start | `endpoint` [`MAX_LOG_ENDPOINT_LEN`] bytes; `region` [`MAX_LOG_REGION_LEN`] and `bucket` [`MAX_LOG_BUCKET_LEN`] bytes of `[A-Za-z0-9._-]`, leading alphanumeric; `prefix` [`MAX_LOG_PREFIX_LEN`] bytes, for a job id of at most [`MAX_LOG_JOB_ID_LEN`] bytes |
//! | log grant of a reply | `access_key_id`, `secret_access_key` [`MAX_LOG_CREDENTIAL_FIELD`] bytes; `session_token` [`MAX_LOG_SESSION_TOKEN`] bytes; printable ASCII, no space |
//! | bodies | a heartbeat [`HEARTBEAT_BODY_BUDGET`] bytes, a heartbeat reply [`REPLY_BODY_BUDGET`] bytes |

/// Longest id, in bytes: run, lease, host, pool, instance and provider ids.
pub const MAX_ID_LEN: usize = 128;
/// Longest container image reference, in bytes: the whole `name[:tag][@digest]` string,
/// not the 255-character limit docker puts on the name alone.
pub const MAX_IMAGE_LEN: usize = 512;
/// Most arguments after the image.
pub const MAX_ARGS: usize = 1024;
/// Longest single argument, in bytes.
pub const MAX_ARG_LEN: usize = 16 * 1024;
/// Most bytes all arguments of one job may hold together.
pub const MAX_ARGS_TOTAL_BYTES: usize = 256 * 1024;
/// Longest `program` of a run or a native job, in bytes: `js-types`' bound on a path.
pub const MAX_PROGRAM_LEN: usize = js_types::path::MAX_PATH_LEN;
/// Most environment entries on a run, a native job or a job start.
pub const MAX_ENV: usize = 256;
/// Longest environment variable name, in bytes.
pub const MAX_ENV_KEY_LEN: usize = js_types::env::MAX_ENV_NAME_LEN;
/// Longest environment variable value, in bytes.
pub const MAX_ENV_VALUE_LEN: usize = 16 * 1024;
/// Most bytes the names and values of one run's, native job's or job start's environment
/// may hold together.
pub const MAX_ENV_TOTAL_BYTES: usize = 128 * 1024;
/// Most inputs on a run or a native job.
pub const MAX_INPUTS: usize = 256;
/// Most declared outputs on a run or a native job.
pub const MAX_OUTPUTS: usize = 256;
/// Most mounts on one job: a run start's `mounts`, and a job start's path `mounts`.
pub const MAX_MOUNTS: usize = 64;
/// Longest mount root name, in bytes.
pub const MAX_ROOT_NAME_LEN: usize = 64;
/// Longest path below a mount root, in bytes: `js-types`' bound on a path.
pub const MAX_REL_LEN: usize = js_types::path::MAX_PATH_LEN;
/// Most declared outputs of a VM job start ([`crate::JobStartSpec::vm_outputs`]).
pub const MAX_VM_OUTPUTS: usize = 64;
/// Most layers of a job start's root ([`crate::JobStartSpec::layers`]).
pub const MAX_LAYERS: usize = 16;
/// Longest name of a provider of a layer or a mount, in bytes (`mount-provider.` and the
/// name stay under [`MAX_CAPABILITY_KEY_LEN`]).
pub const MAX_PROVIDER_NAME_LEN: usize = 32;
/// Longest ref of a provider source, in bytes: a name of what the provider reads, never
/// the tree itself.
pub const MAX_PROVIDER_REF_LEN: usize = 1024;
/// Longest host path of a layer or a mount, and longest mount target, in bytes, a
/// target's leading `/` included: `js-types`' bound on a path, which the server holds a
/// job's paths to as well.
pub const MAX_PATH_LEN: usize = js_types::path::MAX_PATH_LEN;
/// Most files one job may be given (`JobSpec::files`).
pub const MAX_RUN_FILES: usize = 8;
/// Longest run file name, in bytes; the same grammar and cap as a mount root name.
pub const MAX_RUN_FILE_NAME_LEN: usize = MAX_ROOT_NAME_LEN;
/// Most bytes of contents in one run file.
pub const MAX_RUN_FILE_LEN: usize = 16 * 1024;
/// Most bytes of contents all the run files of one job may hold together.
pub const MAX_RUN_FILES_TOTAL_BYTES: usize = 64 * 1024;
/// Most labels on a hello or a job.
pub const MAX_LABELS: usize = 64;
/// Longest label key, in bytes.
pub const MAX_LABEL_KEY_LEN: usize = 128;
/// Longest label name (the part after any `prefix/`), in bytes; the same 63 as a label value.
pub const MAX_LABEL_NAME_LEN: usize = 63;
/// Longest single dot-separated DNS label of a label-key prefix, in bytes (RFC 1035).
pub const MAX_DNS_LABEL_LEN: usize = 63;
/// Longest label value, in bytes; this is the limit `js-types` puts on a label value.
pub const MAX_LABEL_VALUE_LEN: usize = 63;
/// Most capabilities a hello may report.
pub const MAX_CAPABILITIES: usize = 64;
/// Longest capability key, in bytes.
pub const MAX_CAPABILITY_KEY_LEN: usize = 64;
/// Longest capability value, in bytes, except the capability [`BUNDLE_CAPABILITY`], whose
/// value is [`MAX_BUNDLE_CAPABILITY_VALUE_LEN`] at most; see [`capability_value_max`].
pub const MAX_CAPABILITY_VALUE_LEN: usize = 128;
/// The capability a host reports its held bundle digests under, comma-separated.
pub const BUNDLE_CAPABILITY: &str = "bundle";
/// The most digests the capability [`BUNDLE_CAPABILITY`] holds.
pub const MAX_BUNDLE_CAPABILITY_DIGESTS: usize = 16;
/// Longest value of the capability [`BUNDLE_CAPABILITY`], in bytes: that many digests of 71
/// bytes (`sha256:` and 64 hex digits) and the commas between them.
pub const MAX_BUNDLE_CAPABILITY_VALUE_LEN: usize = MAX_BUNDLE_CAPABILITY_DIGESTS * 72 - 1;
/// The capability a Mac reports the builds of its ready Xcodes under (`16C5032a`), each
/// a build id ([`crate::is_xcode_build`]), ascending and joined with `,`, which a build never
/// holds; absent when it has none. A job start names one of them
/// ([`crate::JobStartSpec::xcode`]).
pub const XCODE_CAPABILITY: &str = "xcode";
/// Most bundle digests in a [`crate::Caps`] frame.
pub const MAX_CAPS_BUNDLES: usize = 256;
/// Most Xcode builds in a [`crate::Caps`] frame.
pub const MAX_CAPS_XCODES: usize = 16;
/// Longest Xcode build id in a [`crate::Caps`] frame, in bytes.
pub const MAX_XCODE_BUILD_LEN: usize = 32;

/// Most ports one job may declare (`JobSpec::ports`), most host ports a job start may name
/// ([`crate::JobStartSpec::host_ports`]), and most items of the capability
/// [`crate::EGRESS_PORTS_CAPABILITY`] (the host ports an agent allows).
pub const MAX_PORTS: usize = 16;
/// Longest value of the capability [`crate::EGRESS_PORTS_CAPABILITY`], in bytes: that many
/// items of at most 11 bytes (`65535-65535`) and the commas between them.
pub const MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN: usize = MAX_PORTS * 12 - 1;

/// The longest value, in bytes, the capability `key` may have: a held-bundle list and a list
/// of host ports are longer than the other capabilities, which are short facts.
#[must_use]
pub fn capability_value_max(key: &str) -> usize {
    match key {
        BUNDLE_CAPABILITY => MAX_BUNDLE_CAPABILITY_VALUE_LEN,
        crate::network::EGRESS_PORTS_CAPABILITY => MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN,
        _ => MAX_CAPABILITY_VALUE_LEN,
    }
}
/// Longest session secret, in bytes (see [`crate::Welcome::session`]). A secret the
/// registry issues is far shorter; the cap only bounds what a peer can send.
pub const MAX_SESSION_LEN: usize = 128;
/// Longest `agent_version` text, in bytes.
pub const MAX_VERSION_LEN: usize = 64;
/// Longest identity `document` of a hello, in bytes. An EC2 instance identity document is
/// under 1 KiB and a Compute Engine identity token (`format=full`) under 2 KiB.
pub const MAX_IDENTITY_DOCUMENT_LEN: usize = 16 * 1024;
/// Longest identity `signature` of a hello, in bytes: an EC2 signature is about 180 bytes
/// of base64.
pub const MAX_IDENTITY_SIGNATURE_LEN: usize = 4 * 1024;
/// Longest taint reason or check text, in bytes.
pub const MAX_TAINT_TEXT_LEN: usize = 256;
/// Longest result `detail` text, in bytes.
pub const MAX_DETAIL_LEN: usize = 1024;
/// Longest tail of one stream of a run's log in a result, in bytes. A result is resent in
/// every heartbeat until acknowledged and the heartbeat body is held to
/// [`HEARTBEAT_BODY_BUDGET`], so the tail is kept small: two streams at this size are a
/// quarter of the budget, before JSON escaping.
pub const MAX_LOG_STREAM_LEN: usize = 8 * 1024;
/// Longest `detail` of an exclusive refusal, in bytes; the scheduler never parses it.
pub const MAX_REFUSAL_DETAIL: usize = 256;
/// Longest refusal code, in bytes.
pub const MAX_CODE_LEN: usize = 64;
/// Most GPUs one host may report, and most device indices one job may name.
pub const MAX_GPUS: u64 = 256;
/// Longest GPU uuid or model text, in bytes.
pub const MAX_GPU_TEXT_LEN: usize = 128;
/// Most runs a hello or heartbeat may list as held.
pub const MAX_HELD: usize = 4096;
/// Most results in a heartbeat, and most acknowledgements in a reply.
pub const MAX_RESULTS: usize = 4096;
/// Most commands in one reply.
pub const MAX_COMMANDS: usize = 1024;
/// Most thousandths of a core a host or job may name (about 4 million cores). With
/// [`MAX_MEMORY_BYTES`] it keeps the sum over 2^18 hosts below `u64::MAX`.
pub const MAX_CPU_MILLIS: u64 = 1 << 32;
/// Most bytes of memory a host or job may name (32 TiB); see [`MAX_CPU_MILLIS`].
pub const MAX_MEMORY_BYTES: u64 = 1 << 45;
/// Most bytes of scratch disk a host or job may name: 2^46 - 1, one byte short of 64 TiB.
/// The bound is one short of 2^46 so that the sum over 2^18 hosts or jobs (the bound
/// [`MAX_CPU_MILLIS`] and [`MAX_MEMORY_BYTES`] keep) stays below `u64::MAX`: 2^18 values
/// of 2^46 would sum to exactly 2^64.
pub const MAX_DISK_BYTES: u64 = (1 << 46) - 1;
/// Most whole GiB of free scratch disk a heartbeat may say (the part of [`MAX_DISK_BYTES`]
/// a GiB can count).
pub const MAX_DISK_GIB: u64 = MAX_DISK_BYTES >> 30;

const _: () = assert!(
    MAX_DISK_BYTES.checked_mul(1 << 18).is_some(),
    "the sum of disk over 2^18 jobs must fit u64"
);

/// Most processes a job may be limited to (the Linux default `pid_max` ceiling).
pub const MAX_PIDS: u64 = 4_194_304;
/// Fewest open files a job start may book (`booked.open_files`): launchd's default soft limit.
pub const MIN_OPEN_FILES: u64 = js_types::MIN_OPEN_FILES;
/// Most open files a job start may book (`booked.open_files`).
pub const MAX_OPEN_FILES: u64 = js_types::MAX_OPEN_FILES;
/// Longest wall-time limit of one job, in milliseconds (seven days).
pub const MAX_WALL_MS: u64 = 7 * 24 * 60 * 60 * 1000;
/// Largest lease-count cap a host may announce.
pub const MAX_LEASE_CAP: u64 = 4096;
/// Shortest heartbeat interval a welcome may set, in milliseconds; a smaller one would
/// make the agent heartbeat in a busy loop.
pub const MIN_HEARTBEAT_INTERVAL_MS: u64 = 250;
/// Longest heartbeat interval a welcome may set, in milliseconds (one hour).
pub const MAX_HEARTBEAT_INTERVAL_MS: u64 = 60 * 60 * 1000;
/// Longest grace a welcome may set, in milliseconds (one day).
pub const MAX_GRACE_MS: u64 = 24 * 60 * 60 * 1000;
/// Shortest silence limit a welcome may set ([`crate::Welcome::silence_limit_ms`]), in
/// milliseconds (ten minutes): the server refuses a shorter `server.silence_limit` at load.
pub const MIN_SILENCE_LIMIT_MS: u64 = 10 * 60 * 1000;
/// Longest silence limit a welcome may set, in milliseconds (seven days, the longest wall
/// limit of a job, [`MAX_WALL_MS`]).
pub const MAX_SILENCE_LIMIT_MS: u64 = MAX_WALL_MS;

/// Most lease ids in a load's `covered` list, and most records in its `clocks` list. A
/// node of 88 threads has 88 leases at most; an agent with more sends the 96 oldest.
pub const MAX_LOAD_LEASES: usize = 96;
/// Most minute records in one load. A full node closes about 96 minutes a minute and
/// beats 12 times a minute, so this is 12 times the need; a backlog drains over beats.
pub const MAX_LOAD_MINUTES: usize = 64;
/// The last minute index a load names. It means "this minute or later": the agent folds
/// every later minute into it with the larger value of each field, and a receiver merges
/// repeats of it the same way. It is one less than the 64 points of a curve.
pub const TAIL_MINUTE: u16 = 63;
/// Longest lease id in a load, in bytes: `u64::MAX-u64::MAX`. A load's lease id is held to
/// this and to the `term-seq` form, not to [`MAX_ID_LEN`].
pub const MAX_LEASE_REF_LEN: usize = 41;
/// Most values in each of a load's per-second lists (`second_cpu_millis` and
/// `second_cpu_pressure_some_permille`): three beats' worth at the 5 s default beat, so a
/// beat or two lost in a row still leaves the seconds before them in the next one that
/// arrives.
pub const MAX_LOAD_SECONDS: usize = 16;
/// The most a [`crate::NodeLoad`] at every cap serialises to, in bytes (a test builds one
/// and holds it to this). A host that reports a load must leave this much of the heartbeat
/// body for it.
pub const MAX_LOAD_BYTES: usize = 28 * 1024;
/// The body a server reads for a heartbeat, in bytes; the server's own limit must equal
/// it. A load at every cap here is about 25 KB, and beside 96 held runs and 8 results at
/// the longest ids a beat stays under three quarters of it; a test fixes those totals.
/// The wire's own caps are no guarantee for every valid beat: `MAX_HELD` and `MAX_RESULTS`
/// allow far more, and a beat over the server's limit is refused there. The agent holds
/// what it lists to this body itself: it takes a start only while its entries leave room
/// for a result, and sends the results, oldest first, and the retired job ids only as far
/// as they fit.
pub const HEARTBEAT_BODY_BUDGET: usize = 65_536;
/// The body an agent reads for a heartbeat reply (or any other answer of the server), in
/// bytes; the agent's client (`js-client`) reads no more. A [`crate::LogGrant`] at every cap
/// is 4,464 bytes of it, and a test holds a busy reply with one to a quarter of it.
pub const REPLY_BODY_BUDGET: usize = 1024 * 1024;

/// Longest [`crate::LogSink::endpoint`], in bytes.
pub const MAX_LOG_ENDPOINT_LEN: usize = 512;
/// Longest [`crate::LogSink::region`], in bytes.
pub const MAX_LOG_REGION_LEN: usize = 64;
/// Longest [`crate::LogSink::bucket`], in bytes: the longest S3 bucket name.
pub const MAX_LOG_BUCKET_LEN: usize = 63;
/// Longest job id a [`crate::LogSink`] is accepted for, in bytes: the service's job id. A start
/// of a longer id (the wire allows [`MAX_ID_LEN`]) runs without live logs.
pub const MAX_LOG_JOB_ID_LEN: usize = 63;
/// Longest [`crate::LogSink::prefix`], in bytes: a configured prefix of 512 bytes, `/`, a job
/// id of [`MAX_LOG_JOB_ID_LEN`] bytes and the trailing `/`.
pub const MAX_LOG_PREFIX_LEN: usize = 512 + 1 + MAX_LOG_JOB_ID_LEN + 1;
/// Longest access key id or secret access key of a [`crate::LogGrant`], in bytes.
pub const MAX_LOG_CREDENTIAL_FIELD: usize = 128;
/// Longest session token of a [`crate::LogGrant`], in bytes. With it a grant at every cap is
/// 4,464 bytes of JSON, far inside [`REPLY_BODY_BUDGET`].
pub const MAX_LOG_SESSION_TOKEN: usize = 4096;
