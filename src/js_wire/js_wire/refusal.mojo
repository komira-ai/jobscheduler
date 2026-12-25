# =============================================================================
# refusal.mojo: the codes a refusal carries on the wire.
#
# The port of crates/js-agent-wire/src/refusal.rs. They are plain constants
# with no central table: a code is text a deployed agent or server already
# matches on, so renaming one breaks a peer that was not upgraded with it. A
# later change adds a code; it never changes or removes one. The comments are
# the Rust crate's, which says when each is sent.
# =============================================================================

# A hello whose body is malformed: a bad id, list, label or shape.
comptime INVALID_HELLO: StaticString = "invalid-hello"
# A hello (or run) whose labels use a key under the reserved `jobscheduler.dev/`
# prefix.
comptime RESERVED_LABEL: StaticString = "reserved-label"
# A job whose wall-time limit is zero.
comptime WALL_TIME_NOT_POSITIVE: StaticString = "wall-time-not-positive"
# A job spec with a malformed id, argument list, limit or label.
comptime INVALID_JOB: StaticString = "invalid-job"
# A job whose image name is empty, too long or outside the image alphabet; or a job
# start's image layer (`layers.image`) of that kind, or a job start with a `run` and no
# image (field `run`).
comptime INVALID_IMAGE: StaticString = "invalid-image"
# A job whose image is not pinned by digest: it has no `@sha256:<64 lower case hex>`
# part (a tag alone, another algorithm, a digest of the wrong length). The refusal's
# `field` is `image`. Agents run with the pull policy `missing`, so a tag could change
# under a fleet; a name with a tag as well as a digest is accepted.
comptime IMAGE_DIGEST_REQUIRED: StaticString = "image-digest-required"
# A job whose bundle is malformed or contradicts the rest of the spec: a name outside
# the image alphabet, a digest that breaks the grammar (upper case hex, fewer than 32
# digits), a bundle without a native body (a bundle needs `native`), or a bundle beside a native body (not yet supported). The refusal's `field` is `bundle`.
comptime INVALID_BUNDLE: StaticString = "invalid-bundle"
# A job whose bundle is not pinned by digest: it has no `@sha256:<64 lower case hex>`
# part (a tag alone, another algorithm, a digest of the wrong length). The refusal's
# `field` is `bundle`. A bundle is a toolchain a host unpacks once and keeps, so a tag
# that moves would change the tools under a fleet; a name with a tag as well as a
# digest is accepted and the tag is not read.
comptime BUNDLE_DIGEST_REQUIRED: StaticString = "bundle-digest-required"
# A native job whose `program` is empty, relative, climbs with `..`, or holds a
# character a path may not; or a job start with no image whose `command` is empty or
# does not start with such a program.
comptime INVALID_PROGRAM: StaticString = "invalid-program"
# A native job, or a job start, whose environment has a bad name or value, too many
# entries, or a name the agent reserves (`DYLD_`, `LD_`, `SANDBOX_`, `JS_AGENT_`).
comptime INVALID_ENV: StaticString = "invalid-env"
# As the detail of a `failed_to_start` result: a job start with a non-empty `env` on an
# agent whose runtime does not carry a job start's environment; nothing runs. Before the
# container runtimes set a job's environment every agent answered it so, and the macOS
# native runtime did until it carried the environment too. No agent of this release or
# later sends it. Kept, as every code is: a deployed peer may still match on it.
comptime ENV_UNSUPPORTED: StaticString = "env-unsupported"
# A start with a `native` body sent to an agent that cannot run native jobs. An agent
# that predates the field reads such a start as `invalid-image` instead.
comptime NATIVE_UNSUPPORTED: StaticString = "native-unsupported"
# A VM start (`crate::StartKind::Vm`) sent to an agent that runs no VMs: it was started
# without the VM backend (`--vm-driver`). The agent answers it `failed_to_start` and
# creates nothing.
comptime VM_UNAVAILABLE: StaticString = "vm-unavailable"
# A VM start (`crate::StartKind::Vm`) on a Linux agent whose store does not hold the guest
# image the start names (its `image`, compared by digest): the image was never there, was
# replaced, or its manifest was lost or damaged since the agent reported it. The agent
# answers it `failed_to_start` and clones nothing. A Mac agent checks no image.
comptime IMAGE_UNAVAILABLE: StaticString = "image-unavailable"
# A start whose `os` or `arch` is not the platform its image's config says it is built
# for, or whose image names a platform outside the set a start can name (`linux`,
# `darwin`; `amd64`, `arm64`). The refusal's `field` is `os` or `arch`, or `image.os` or
# `image.architecture` for the image's own. Retrying cannot change it.
comptime PLATFORM_MISMATCH: StaticString = "platform-mismatch"
# As the detail of a `failed_to_start` result: a start named by its image on a Mac agent
# that cannot run it. A Mac agent with a bundle store runs an image start that carries a
# `run`, by the bundle the image resolves to; it refuses one without a `run` (a bundle has
# no command of its own) and any image start when it has no bundle store. Nothing is
# created. A server sends such a Mac host the legacy form.
comptime IMAGE_UNSUPPORTED_HERE: StaticString = "image-unsupported-here"
# As the detail of a `failed_to_start` result: a start with a `run` on an agent that runs
# containers, which runs an image's own command and has no consumer of `run` yet. Nothing
# is created; the field is refused rather than dropped, so the job never runs another
# command than it asked for.
comptime RUN_UNSUPPORTED: StaticString = "run-unsupported"
# As the detail of a `failed_to_start` result: a start on a Mac agent whose image is on no
# `--image-allow` entry, so the agent will not fetch it. Nothing is created and no
# registry is asked. A Linux agent has no such code.
comptime IMAGE_NOT_ALLOWED: StaticString = "image-not-allowed"
# A job with a mount that is absolute, climbs with `..`, is empty or names no root; or a
# job start with a mount (`mounts`) whose source is not an absolute path in normal
# form, whose target breaks the target rules (`js_types::path::target`) or repeats
# another, whose `sub_path` is not a relative path in normal form, or with more than `crate::limits::MAX_MOUNTS` of them. An agent also answers
# it, as the detail of a `failed_to_start` result, for a target below a read-only mount
# that does not exist in that mount.
comptime INVALID_MOUNT: StaticString = "invalid-mount"
# A job with a run file that is badly named, named twice, too large, holds a NUL, or
# with more files than allowed.
comptime INVALID_FILE: StaticString = "invalid-file"
# A hello for a host id that is already live.
comptime HOST_LIVE: StaticString = "host-live"
# A hello for a host id the scheduler holds as tainted; and, as the detail of a
# `failed_to_start` result, a `Start` that a tainted agent refused. The second is terminal
# for that `Start`: the run did not start on that host and the host will not start it
# later, so the server must not send the same run to that host again.
#
# The server must treat a `Start` refused with it as the host's taint: the agent's marker
# may be unwritable, and then its heartbeat carries no taint although the host refuses
# every start. It is the host's fault and not the run's, so it must not be counted against
# the run's retries.
comptime HOST_TAINTED: StaticString = "host-tainted"
# A heartbeat for a session epoch the server no longer holds.
comptime STALE_EPOCH: StaticString = "stale-epoch"
# A heartbeat from a host the server does not know.
comptime UNKNOWN_HOST: StaticString = "unknown-host"
# A run on a host whose lease is not held by the caller.
comptime NOT_HELD: StaticString = "not-held"
# A run on a host that has stopped heartbeating.
comptime HOST_LOST: StaticString = "host-lost"
# A run that does not fit the capacity still free on the lease.
comptime NO_CAPACITY: StaticString = "no-capacity"
# A run on a host that did not register itself.
comptime HOST_NOT_REGISTERED: StaticString = "host-not-registered"
# A run whose limits exceed the booked shape.
comptime LIMITS_EXCEED_SHAPE: StaticString = "limits-exceed-shape"
# A host job where host jobs are not allowed.
comptime HOST_JOBS_NOT_ALLOWED: StaticString = "host-jobs-not-allowed"
# A start with `fuse` on an agent that was not given the FUSE device by its operator.
comptime FUSE_JOBS_NOT_ALLOWED: StaticString = "fuse-jobs-not-allowed"
# A start with `fuse_device` on an agent that was not given the FUSE device alone by its
# operator (`--allow-fuse-device`).
comptime FUSE_DEVICE_NOT_ALLOWED: StaticString = "fuse-device-not-allowed"
# A hello whose protocol range shares no major with the server's (see
# `crate::protocol`).
comptime UNSUPPORTED_PROTOCOL: StaticString = "unsupported-protocol"
# A heartbeat whose body is malformed: a bad id, list or result.
comptime INVALID_HEARTBEAT: StaticString = "invalid-heartbeat"
# A welcome whose body is malformed: a zero interval, a grace that does not cover the
# interval, a pool or protocol the agent cannot accept.
comptime INVALID_WELCOME: StaticString = "invalid-welcome"
# A dispatch poll whose body is malformed: a bad host id, session or acknowledgement
# (`crate::DispatchPoll::validate`).
comptime INVALID_DISPATCH: StaticString = "invalid-dispatch"
# A reply whose commands or acknowledgements are malformed.
comptime INVALID_REPLY: StaticString = "invalid-reply"
# A hello naming a pool this server does not serve.
comptime UNKNOWN_POOL: StaticString = "unknown-pool"
# A hello whose shape the pool does not accept: its `reason` says why.
comptime SHAPE_NOT_ACCEPTED: StaticString = "shape-not-accepted"
# The `reason` of a `shape-not-accepted` refusal when the host's capabilities or labels do
# not meet the pool's, or its GPUs are of another class. Never sent for the CPU, memory,
# disk or GPUs a host reports: a host is booked at what it reports. A server that refused a
# smaller host for this reason before keeps the same text for the refusals it still makes.
comptime SHAPE_BELOW_FLOOR: StaticString = "below-floor"
# The `reason` of a `shape-not-accepted` refusal when the pool names `scratch-quota` and
# the host's scratch quota default is absent, does not count, or exceeds the disk the host
# reports, at which it is booked.
comptime SHAPE_QUOTA_DEFAULT: StaticString = "quota-default-unfit"
# The `reason` of a `shape-not-accepted` refusal when the host enforces a scratch quota
# and is booked no disk (the pool books none, or the host reports none), in a pool that
# does not name `scratch-quota`.
comptime SHAPE_QUOTA_WITHOUT_DISK: StaticString = "quota-without-pool-disk"
# A hello from a new host id while the pool already holds as many hosts as it allows.
comptime POOL_FULL: StaticString = "pool-full"
# A hello for a host id that was first admitted with another credential.
comptime HOST_BOUND: StaticString = "host-bound"
# A heartbeat that does not carry the session secret issued at the host's last hello:
# absent, or not the one issued. Nothing about the host changes.
comptime SESSION_MISMATCH: StaticString = "session-mismatch"
# A hello from a host that lacks what the pool requires of every host: no `runtime`
# capability, or no `gpu-toolkit` on a host booked GPUs. The refusal's `field` names the
# capability. Only the operator can change it, so the agent does not ask again.
comptime HOST_CONTRACT: StaticString = "host-contract"
# A hello from a host that reports another execution mode than the pool's `exec`: its
# `exec` or its `runtime` names a different mode. The refusal's `field` names the
# capability. Only the operator can change it, so the agent does not ask again.
comptime EXECUTION_MISMATCH: StaticString = "execution-mismatch"
# A hello the server cannot answer because it could not make a session secret.
comptime SESSION_UNAVAILABLE: StaticString = "session-unavailable"
# A hello for a host id the operator lists in a static pool: an id belongs to one
# source of hosts only, so a registering host cannot take it.
comptime HOST_LISTED: StaticString = "host-listed"
# A hello the server refuses because its credential has said hello too often; the agent
# tries again later.
comptime RATE_LIMITED: StaticString = "rate-limited"
# A request body over the transport's cap, refused before it is read in full.
comptime BODY_TOO_LARGE: StaticString = "body-too-large"
# A job start's `log_sink` that fails `crate::JobStartSpec::log_sink_checked`: an
# endpoint, region, bucket or prefix out of its form, or a prefix that is not the job's
# own. The refusal's `field` names the part. It never refuses the start: the server sends
# no sink instead, and an agent starts the job without live logs.
comptime INVALID_LOG_SINK: StaticString = "invalid-log-sink"
# A reply's `log_grant` with an empty, over-long or malformed field, or an expiry of zero
# (`crate::ReplyCheck::log_grant`). The refusal's `field` names it. The agent ignores
# the credential and acts on the rest of the reply.
comptime INVALID_LOG_CREDENTIAL: StaticString = "invalid-log-credential"

# Retired, as `crate::InputRef::Tree` is: no agent sends it. It named a tree input the
# host could not attach for a reason that was not the tree's own, as the detail of a
# `failed_to_start` result or as a result's `input_failure`.
comptime TREE_UNAVAILABLE: StaticString = "tree-unavailable"
# Retired, as `crate::InputRef::Tree` is: no agent sends it. As the detail of a
# `failed_to_start` result, it named a tree input refused for the tree itself.
comptime TREE_INVALID: StaticString = "tree-invalid"
# Retired, as `crate::InputRef::Tree` is: no agent sends it. As a result's
# `input_failure`, it named a failed read of a tree input while the job ran.
comptime TREE_READ_FAILED: StaticString = "tree-read-failed"
# Retired, as `crate::InputRef::Tree` is: no agent sends it. As a result's
# `input_failure`, it named a job past its wall limit that reading its tree inputs had
# stalled.
comptime TREE_STALLED: StaticString = "tree-stalled"
# Retired, as `crate::InputRef::Tree` is: no agent sends it. As the detail of a
# `failed_to_start` result, it named a writable tree input at a `dest` other than the exec
# root.
comptime TREE_PLACEMENT_UNSUPPORTED: StaticString = "tree-placement-unsupported"
# Retired, as `crate::InputRef::Tree` is: no agent sends it. As the detail of a
# `failed_to_start` result, it named a tree input on an agent that attaches none.
comptime TREE_UNSUPPORTED_HERE: StaticString = "tree-unsupported-here"
# As the detail of a `failed_to_start` result: a `run` with an output, on an agent that
# collects no outputs of a `run`.
comptime OUTPUTS_UNSUPPORTED_HERE: StaticString = "outputs-unsupported-here"
# As the detail of a `failed_to_start` result: a start whose read-only paths (its files
# directory and its inputs) are more than the agent's sandbox profile can list.
comptime TOO_MANY_INPUTS_HERE: StaticString = "too-many-inputs-here"
# As the detail of a `failed_to_start` result: a start whose working directory is at or
# below an input's `dest`, on an agent that places that input as a link out of the run
# directory.
comptime CWD_IN_TREE: StaticString = "cwd-in-tree"

# As the detail of a `failed_to_start` result: a start whose layers, mounts or host
# ports name what the host's operator did not allow: a host path under no `--mount-root`
# or `--mount-root-ro` once its links are followed, a read-write mount under a read-only
# root, a mount's `sub_path` that leads out of its source by a link, or a host port not in
# `--host-port`. Nothing was created. A mistake of the host's
# configuration, not of the job or the host's state; an image layer outside every
# `--image-allow` entry is `IMAGE_NOT_ALLOWED` instead.
#
# The macOS native runtime also gives it at admission for a provider's tree mounted other
# than read-only, and, once the provider answered, for a mount that breaks the rules of its
# trees root (`--native-trees-root`): a directory that is the root, that resolves out of it,
# that is not a tree the provider answered for the start's own run, or that is mounted
# read-write or without `no_exec`, and a mount that holds the root. In that second case the
# provider has prepared the tree (the agent releases it once the start's directories are
# gone; nothing else was created), and the cause need not be the
# host's configuration: a provider that answers its trees at a path the agent does not take
# as one of the run's has every start that mounts one refused on every Mac.
comptime INPUT_NOT_ALLOWED: StaticString = "input-not-allowed"
# As the detail of a `failed_to_start` result: a host path of a layer or a mount, or a
# mount's `sub_path`, that is missing, is not a directory, cannot be read, or whose lookup
# passed its bound; or a
# mount's source the job's user cannot reach. The host's state: another host or a later
# try may succeed.
#
# The detail is the code, `: ` and the reason, changed as for `PROVIDER_REFUSED`. For a
# start whose node-local provider did not mount a source within the agent's wait, the reason
# is `PROVIDER_WAIT`, then `: ` and the provider's last reason
# (`input-unavailable: provider-wait: connection refused`); for a host path that could not be
# looked up or reached, or a provider record that could not be written, it is the agent's
# own text (`input-unavailable: <path>: No such file or directory (os error 2)`), which never
# starts with `PROVIDER_WAIT`. A reader of the code takes the part before the first `:`, as
# for every code that carries a reason. An agent from before the reason was carried gives the
# code alone.
comptime INPUT_UNAVAILABLE: StaticString = "input-unavailable"
# The word after `INPUT_UNAVAILABLE` in the detail of a start whose node-local provider
# did not mount a source before the agent's wait on it ended: the provider was not
# reachable, did not answer, or answered that it could not yet, until the wait was over.
# The fault is the provider's on that host and not the job's: the lease server sends the
# job back to the queue, kept off that host for a while, rather than ending it, a bounded
# number of times. An agent before it gave the code alone for this case too.
comptime PROVIDER_WAIT: StaticString = "provider-wait"
# As the detail of a `failed_to_start` result: the node-local provider of a layer or a
# mount refused the request as wrong in itself (it answered `INVALID_ARGUMENT` to `Prepare`
# or `Mount`: a ref it cannot read), so the tree will never be made from it. The client's
# to fix: another host's provider reads the same ref. No other answer of a provider gives
# it (an agent before `PROVIDER_FAILED` also gave it for `FAILED_PRECONDITION`).
#
# The detail is the code, then `: ` and the reason the provider gave, so a client that
# knows the provider can act on what it said; a reader of the code takes the part before the
# first `:`. The agent puts the reason on one line (each run of white space, control and
# format characters is one space), replaces each path on the host in it with `<path>`, and
# cuts it to at most 256 bytes, at a space, ending in `…` (U+2026). A provider that gave no
# reason gives the code alone, as every agent did before the reason was carried.
# `PROVIDER_FAILED` carries its reason the same way.
comptime PROVIDER_REFUSED: StaticString = "provider-refused"
# As the detail of a `failed_to_start` result: the node-local provider of a layer or a
# mount cannot serve the source in its present state (it answered `FAILED_PRECONDITION` to
# `Prepare` or `Mount`: a source it does not hold as prepared, after a restart of it for
# one, a source prepared with another ref, a tree it will not make here; a source's `Mount`
# so answered is asked from the start once before the start fails). The host's state,
# not the job's: another host's provider may serve the same request. The detail is the code,
# then `: ` and the provider's reason
# (`provider-failed: tree list not supported: missing_sidecar`), changed as for
# `PROVIDER_REFUSED`; the code alone when the provider gave no reason.
comptime PROVIDER_FAILED: StaticString = "provider-failed"
# As the detail of a `failed_to_start` result: a start with `layers` on an agent whose
# runtime has no root to replace (the macOS native runtime). Nothing was created.
comptime ROOTFS_UNSUPPORTED_HERE: StaticString = "rootfs-unsupported-here"
# As the detail of a `failed_to_start` result: on the macOS native runtime, a mount
# whose target is outside `/work`, or a read-only or read-write one at `/work` itself.
# Nothing was created.
comptime MOUNT_TARGET_UNSUPPORTED_HERE: StaticString = "mount-target-unsupported-here"
# As the detail of a `failed_to_start` result: on the macOS native runtime, a host port
# whose `container_port` differs from its `host_port`: a native job has no loopback of its
# own to offer another port on. Nothing was created; placement never sends one there.
comptime HOST_PORT_REMAP_UNSUPPORTED_HERE: StaticString = "host-port-remap-unsupported-here"
# As a result's `input_failure` (`crate::JobResult::input_failure`): a job that did not
# succeed, after which a host path of its layers or mounts no longer answered. The
# failure is the host's; the outcome and exit status are kept.
comptime INPUT_UNREADABLE: StaticString = "input-unreadable"
# As a result's `input_failure` (`crate::JobResult::input_failure`): a host port of the
# job that the agent could not offer again after it restarted, so it stopped the job.
comptime HOST_PORT_LOST: StaticString = "host-port-lost"
# As the detail of a `killed` result: the agent stopped the job because it had not heard
# from the server for its silence bound (`--silence-stop`). The job did not end for its own
# sake: its host lost the server, so the end is the host's (the server ends it as lost).
comptime SILENCE_STOP: StaticString = "silence-stop"
# As the detail of a `killed` result: the agent stopped the job for its own end and not
# because the server asked: a drain past its wait, or a wind-down after the server refused
# the agent for good. The end is the host's (the server ends it as lost).
comptime HOST_STOP: StaticString = "host-stop"
# As the detail of a `killed` result: the agent stopped the job because its processes held
# more open files together than its share of the host's open-file table (a macOS native
# job: the table is the whole host's, and its processes' per-process limit does not bound
# their sum). The end is the job's own, not the host's.
comptime OPEN_FILES_OVER: StaticString = "open-files-over"
# As the detail of a `failed_to_start` result: a start the agent refused because its host
# is held (its hold file is there: the host is being drained for an update, or its update
# halted). Nothing was created. It is the host's state and not the run's, and, unlike
# `HOST_TAINTED`, not a taint: the host is put back when the step that drains it is
# undone. The lease server sends a job refused so back to its queue, keeps it off the host
# for as long as a held host's cordon lasts and counts no failure; it fails the job only
# when held hosts refused it several times in a row, naming them. A held agent also cordons
# its host, so placement sends it nothing once the cordon is in force; the code answers what
# was placed before (between the host's hello and its cordon).
comptime HOST_HELD: StaticString = "host-held"

# A whole-node lease request that failed after the host could not be prepared within the
# allowed number of replacements; its detail names the last reason code and detail the
# agent reported. Used by the scheduler, not by the agent.
comptime EXCLUSIVE_NOT_READY: StaticString = "exclusive-not-ready"
# A whole-node lease request for which no host is capable of it.
comptime NO_CAPABLE_HOST: StaticString = "no-capable-host"
# A whole-node lease request that matches no pool.
comptime NO_MATCHING_POOL: StaticString = "no-matching-pool"
# A run for a whole-node lease whose agent has not reported `exclusive_ready` for it:
# the lease holds the host, but the host is still being prepared. Used by the server,
# not by the agent.
comptime NOT_READY: StaticString = "not-ready"
# As the detail of a `failed_to_start` result: the agent's scratch disk quota is not
# working (it failed several calls in a row and no longer passes its own check, or too many
# slots were given up on), so the `Start` was refused and nothing was created. It tells the
# consumer that this host's quota is unavailable: the host's fault and not the run's, and,
# unlike `HOST_TAINTED`, not a taint (the host is clean; a repaired quota, or a restart
# of the agent after it gave up on too many slots, ends it). The run may be sent to
# another host. Whether a retry is charged to the run is the consumer's choice; nothing in
# the scheduler counts retries.
comptime QUOTA_UNAVAILABLE: StaticString = "quota-unavailable"

# As the detail of a `failed_to_start` result: a start whose `network` is above the agent's
# ceiling (`--egress`, reported in the hello as the capability `egress`). Nothing was
# created, and the job is never run with less than it asked for. The text that stays on the
# host names the level asked for and the ceiling (`network allow-list asked, agent ceiling
# is none`). The host's ceiling is at fault, not the run: the run may be sent to a host
# whose ceiling covers it. A container-engine run (Docker or Podman) has the ceiling
# `none`. A Mac agent answers it, too, for a native body whose `network` is above its
# `--native-network` (the text then names that value: `the agent allows at most off`).
comptime NETWORK_ABOVE_CEILING: StaticString = "network-above-ceiling"
# As the detail of a `failed_to_start` result: a start that declares a host port the agent
# does not list (`--egress-forward-port`, reported in the hello as the capability
# `egress-ports`). Nothing was created. The text that stays on the host names the port and
# the ports the agent lists. The host's ceiling is at fault, not the run.
comptime PORT_ABOVE_CEILING: StaticString = "port-above-ceiling"
# As the detail of a `failed_to_start` result: a start within the agent's ceiling that
# declares ports, on an agent that forwards none (its hello reports no `egress-ports`), or
# for a job whose network is `none` (a forward needs a job with an address). Nothing was
# created. It is checked after `NETWORK_ABOVE_CEILING`; on an agent that forwards some
# ports, after `PORT_ABOVE_CEILING`. A Mac agent, which forwards no port, answers it for
# a native body that declares any, after `NETWORK_ABOVE_CEILING`.
comptime PORTS_NOT_SUPPORTED: StaticString = "ports-not-supported"

# A capabilities frame whose digests, root or Xcode builds are malformed.
comptime INVALID_CAPS: StaticString = "invalid-caps"
# A start that names a bundle, sent to an agent that holds no bundle store (it reports no
# `bundle` capability). The placement should not have sent it there; the agent refuses
# rather than run the program with the host's tools.
comptime BUNDLE_UNSUPPORTED: StaticString = "bundle-unsupported"
# A start whose bundle the agent has begun to fetch and does not hold yet; ask again. The job
# service sends such a job back to the queue, keeps it off the host for a short bar and places
# it again, on another host or on this one once the bar lapses; it is not the job's failure.
comptime BUNDLE_PENDING: StaticString = "bundle-pending"
# A start whose bundle the agent does not hold, on an agent that fetches nothing
# (`--bundle-pull never`): the bundle was not prefetched before the job was placed.
comptime BUNDLE_NOT_HELD: StaticString = "bundle-not-held"
# A start whose bundle would have to be fetched while the store has no room: over its
# budget with nothing to evict, or the volume under its low-water mark. Retriable.
comptime BUNDLE_NO_SPACE: StaticString = "bundle-no-space"
# A start whose bundle needs a newer macOS than the host runs.
comptime BUNDLE_OS_TOO_OLD: StaticString = "bundle-os-too-old"
# A start whose bundle needs an Xcode the host does not have.
comptime BUNDLE_XCODE_MISMATCH: StaticString = "bundle-xcode-mismatch"
# A job start that names an Xcode build (`crate::JobStartSpec::xcode`) the host does not
# hold: none of its Xcodes has that build, or its runtime runs no Xcode. Nothing is created
# for it. A server sends the field only to a host whose `xcode` capability lists the build,
# so the refusal means the host's Xcodes changed under its hello.
comptime XCODE_NOT_HELD: StaticString = "xcode-not-held"
# A native start (a native job, or a start by image with a `run`) on a Mac agent that does
# not hold Full Disk Access itself (the agent reports the state as the
# capability `full-disk-access`: `not-granted`, or `undetermined` when it could not be
# found out). It is the first refusal of a native start: nothing was created, no user was
# made and no bundle was pinned. The host is at fault, not the request: the Mac's operator
# installs the privacy profile through device management and restarts the agent, and the
# start can run on another host meanwhile.
comptime NO_FULL_DISK_ACCESS: StaticString = "no-full-disk-access"
# A start whose bundle digest is not on the host's allow list (`--bundle-trust list`).
comptime BUNDLE_NOT_ALLOWED: StaticString = "bundle-not-allowed"
# A start whose bundle digest is on the host's deny list.
comptime BUNDLE_DENIED: StaticString = "bundle-denied"
# A start whose bundle name is outside every registry and namespace the host may fetch
# from (`--bundle-registry-allow`).
comptime BUNDLE_REGISTRY_NOT_ALLOWED: StaticString = "bundle-registry-not-allowed"
# A start whose bundle could not be fetched or did not verify (a digest or size
# mismatch).
comptime BUNDLE_FETCH_FAILED: StaticString = "bundle-fetch-failed"
# A start whose pin names an index whose darwin/arm64 entry is itself an index (one level
# only).
comptime BUNDLE_INDEX: StaticString = "bundle-index"


@fieldwise_init
struct RefusalClass(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whose fault a refused start is, which decides what a client does with
    it."""

    var _v: UInt8

    # The node was not ready or the rollout order was wrong: the work can run
    # elsewhere or later, and the refusal is never cached as the action's
    # result.
    comptime Farm = RefusalClass(_v=0)
    # The client sent something wrong: a precondition failure that asking
    # again cannot change.
    comptime Request = RefusalClass(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Farm` or `Request`, as the Rust variant's name."""
        if self._v == 0:
            writer.write("Farm")
        else:
            writer.write("Request")


def _farm_codes() -> List[StaticString]:
    """The refusals of a bundle start that are the farm's fault."""
    return [
        NO_FULL_DISK_ACCESS,
        BUNDLE_UNSUPPORTED,
        BUNDLE_PENDING,
        BUNDLE_NOT_HELD,
        BUNDLE_NO_SPACE,
        BUNDLE_OS_TOO_OLD,
        BUNDLE_XCODE_MISMATCH,
        BUNDLE_NOT_ALLOWED,
        BUNDLE_DENIED,
        BUNDLE_REGISTRY_NOT_ALLOWED,
        BUNDLE_FETCH_FAILED,
        IMAGE_NOT_ALLOWED,
    ]


def _request_codes() -> List[StaticString]:
    """The refusals of a bundle start that are the request's fault."""
    return [
        BUNDLE_DIGEST_REQUIRED,
        INVALID_BUNDLE,
        BUNDLE_INDEX,
        INVALID_ENV,
    ]


def bundle_class(code: String) -> Optional[RefusalClass]:
    """The class of a refusal a bundle start can meet, or none for any other
    code. A bundle start that an agent admits but cannot run ends as
    `native-unsupported`, which has no class: it is the agent's lack of a
    runtime, and a consumer must neither cache it as the action's result nor
    treat it as the request's fault."""
    for c in _farm_codes():
        if code == c:
            return RefusalClass.Farm
    for c in _request_codes():
        if code == c:
            return RefusalClass.Request
    return None
