# =============================================================================
# make.mojo: making a lease: the checks a start is given, the sidecar, the
# directories, the cgroup and the bundle.
#
# The port of `head` (`crates/js-agent/src/crun/create.rs`), `entry_for`
# (`crun/adopt.rs`), `container_spec` (`crun/spec.rs`), `make_recorded` and
# `make_resources` (`crun/make.rs`) for a contained run with no network, no
# GPU, no run files and no job file system.
#
# Differences from the Rust:
# - A start the Rust would refuse for a feature that is not configured is
#   refused with the words the Rust has for a runtime without the feature: a
#   host job (`without --allow-host-jobs`), a GPU (`cannot use a GPU`). The
#   network level is always `none` (the label is written all the same).
# - The image comes from the store as it is: an image whose unpacked root or
#   config is not there is refused, where the Rust asks its image source to
#   fetch it (the image step), and no image pin is made.
# - The job's own environment, the fuse devices, the run files and the host
#   ports are not in the spec this step reads (`RunSpec` has no such field),
#   so the environment is the image's with `TMPDIR=/tmp`.
# - The project check of a directory the lifecycle made (`project_of`) is the
#   disk quota's, a later step.
# - Creating with `hold_cpu(0)` writes nothing, so it is not called: the lease
#   has no `cpu.max`.
# =============================================================================

from js_agent_core.runtime import (
    LABEL_DISK_BYTES,
    LABEL_LEASE,
    LABEL_WALL_MS,
    RunSpec,
    RuntimeError,
)
from js_contain import (
    ACTION_ID,
    Chown,
    ContainerLimits,
    ContainerSpec,
    DeviceNode,
    EnvVar,
    HostMount,
    Isolation as Contain,
    LeaseCgroup,
    SharedMount,
    debug_quoted,
)
from js_types import TextMap
from js_wire import Isolation

from .bundle import write_loopback_bundle
from .lease_dirs import (
    LeaseDirs,
    Owner,
    make_dir,
    take_dir,
    take_empty_dir,
    tmp_dir_beside,
    tmp_places,
)
from .image import (
    ImageConfig,
    PinnedImage,
    config_dir,
    has_image,
    image_root,
    kept_config,
    pinned,
)
from .labels import LABEL_AGENT, LABEL_CREATED_MS, LABEL_NETWORK
from .ledger import Ledger
from .ledger_types import Booked, Entry
from .names import container_name
from .run import Run
from .settings import CrunSettings

comptime EXEC_ROOT: StaticString = "/work"
"""Where the input root appears inside the container."""
comptime SCRATCH_TARGET: StaticString = "/scratch"
"""Where the container sees the run's scratch directory."""
comptime DEFAULT_PIDS: UInt64 = 32768
"""The process bound of a container whose start gives none."""
comptime NETWORK_NONE: StaticString = "none"
"""The network level of every run of this step."""


struct Unmade(Copyable, Movable, Writable):
    """A lease that was not made: why, and whether its sidecar was written
    (and so is to be removed with whatever of the lease was made)."""

    var message: String
    """The text of the refusal or of the step that failed."""
    var recorded: Bool
    """Whether the sidecar of the lease was written."""

    def __init__(out self, var message: String, recorded: Bool):
        self.message = message^
        self.recorded = recorded

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct Head(Copyable, Movable):
    """What the checks of a start give."""

    var name: String
    """The container's and the lease's name."""
    var labels: TextMap
    """The container's labels."""
    var image: PinnedImage
    """The image, pinned."""
    var entry: Entry
    """The sidecar to write."""

    def __init__(
        out self,
        var name: String,
        var labels: TextMap,
        var image: PinnedImage,
        var entry: Entry,
    ):
        self.name = name^
        self.labels = labels^
        self.image = image^
        self.entry = entry^


def _step(what: String, why: String) -> String:
    """`<what>: <why>`: a step that failed."""
    return what + ": " + why


def parse_u64(text: String) -> Optional[UInt64]:
    """The number `text` writes in decimal digits (a leading `+` allowed), as
    Rust's `u64::from_str` reads it; none for anything else or one that
    does not fit."""
    var bytes = text.as_bytes()
    var i = 0
    if len(bytes) > 0 and bytes[0] == 43:
        i = 1
    if i >= len(bytes):
        return None
    var value = UInt64(0)
    while i < len(bytes):
        var digit = Int(bytes[i]) - 48
        if digit < 0 or digit > 9:
            return None
        if value > (UInt64.MAX - UInt64(digit)) // 10:
            return None
        value = value * 10 + UInt64(digit)
        i += 1
    return Optional[UInt64](value)


def refuse_unsupported(spec: RunSpec) raises RuntimeError:
    """Refuses a start this runtime has no feature for, before anything is
    made: a host job, then a GPU.

    Raises:
        `RuntimeError` with the words of a runtime started without the
        feature.
    """
    if spec.isolation == Isolation.Host:
        raise RuntimeError("a host job is refused: this agent was started without --allow-host-jobs")
    if len(spec.gpu_indices) > 0:
        raise RuntimeError("containers on this runtime cannot use a GPU")


def name_of(host_id: String, spec: RunSpec) raises RuntimeError -> String:
    """The name of the lease of `spec`.

    Raises:
        `RuntimeError` (`run id <id> cannot name a container`).
    """
    try:
        return container_name(host_id, spec.run_id)
    except:
        raise RuntimeError("run id " + debug_quoted(spec.run_id) + " cannot name a container")


def entry_for(
    settings: CrunSettings,
    spec: RunSpec,
    name: String,
    labels: TextMap,
    digest: String,
    cgroup: LeaseCgroup,
    lease: LeaseDirs,
) -> Entry:
    """The sidecar of the lease `name` of `spec`, in the state `starting`: the
    labels, what the run booked (as the labels say it), the lease's
    directory and cgroup and the file the supervisor records its end in."""
    var entry = Entry.new(settings.host_id, spec.run_id, name, labels)
    entry.allocation = labels.get(String(LABEL_LEASE))
    var disk = Optional[UInt64]()
    var given = labels.get(String(LABEL_DISK_BYTES))
    if given:
        disk = parse_u64(given.value())
    entry.booked = Optional[Booked](
        Booked(spec.cpu_millis, spec.memory_bytes, disk, spec.gpu_indices.copy(), spec.slot)
    )
    var wall = labels.get(String(LABEL_WALL_MS))
    if wall:
        entry.wall_ms = parse_u64(wall.value())
    entry.lease_dir = Optional[String](lease.dir.copy())
    entry.cgroup = Optional[String](cgroup.dir())
    entry.scratch = Optional[String](spec.scratch.copy())
    entry.exit_record = Optional[String](lease.dir + "/exit.json")
    entry.image_digest = Optional[String](digest.copy())
    return entry^


def head(
    settings: CrunSettings, spec: RunSpec, name: String, now_ms: UInt64
) raises RuntimeError -> Head:
    """The image, labels and sidecar of the start of `spec` as the lease
    `name`.

    Raises:
        `RuntimeError`: the image is not pinned by a digest
        (`image <image> is not pinned by a sha256 digest`), or the cgroup of
        the lease cannot be named.
    """
    var image: PinnedImage
    try:
        image = pinned(spec.image)
    except e:
        raise RuntimeError(e.message.copy())
    var labels = spec.labels.copy()
    _ = labels.insert(String(LABEL_AGENT), settings.host_id.copy())
    _ = labels.insert(String(LABEL_CREATED_MS), String(now_ms))
    _ = labels.insert(String(LABEL_NETWORK), String(NETWORK_NONE))
    var layout = settings.layout()
    var cgroup: LeaseCgroup
    try:
        cgroup = layout.cgroup_for(name)
    except e:
        raise RuntimeError(String(e))
    var lease = layout.lease_dirs(name)
    var entry = entry_for(settings, spec, name, labels, image.digest, cgroup, lease)
    return Head(name.copy(), labels^, image^, entry^)


def container_spec(
    settings: CrunSettings,
    spec: RunSpec,
    name: String,
    image: PinnedImage,
    lease: LeaseDirs,
    tmp: String,
    cgroup: LeaseCgroup,
    config: ImageConfig,
    argv: List[String],
) -> ContainerSpec:
    """The container of `spec`: the image's command and environment (with
    `TMPDIR=/tmp`), the run's scratch directory, the job's temporary
    directory and the run's mounts bound at their places, the lease's
    directories for the root, and the process bound the run gave (or
    `DEFAULT_PIDS`); no other limit is raised and no memory limit is set."""
    var mounts = List[HostMount]()
    mounts.append(HostMount(String(SCRATCH_TARGET), spec.scratch.copy(), False, True, False))
    var places = tmp_places()
    for i in range(len(places)):
        mounts.append(HostMount(places[i].target.copy(), tmp + "/" + places[i].name, False, False, True))
    for i in range(len(spec.mounts)):
        mounts.append(HostMount(spec.mounts[i].target.copy(), spec.mounts[i].host.copy(), spec.mounts[i].ro, True, False))
    var env = List[EnvVar]()
    for i in range(len(config.env)):
        if config.env[i].name != "TMPDIR":
            env.append(config.env[i].copy())
    env.append(EnvVar(String("TMPDIR"), String("/tmp")))
    var pids = DEFAULT_PIDS
    if spec.pids:
        pids = spec.pids.value()
    return ContainerSpec(
        name=name.copy(),
        image=image.reference.copy(),
        image_digest=image.digest.copy(),
        dir=lease.dir.copy(),
        mounted_root=None,
        cgroup_parent=cgroup.name(),
        isolation=Contain.CONTAINED,
        exec_root=String(EXEC_ROOT),
        input_root=lease.root.copy(),
        upper=lease.upper.copy(),
        overlay_work=lease.work.copy(),
        working_directory=String(),
        env=env^,
        argv=argv.copy(),
        limits=ContainerLimits(pids=pids),
        shared=List[SharedMount](),
        mounts=mounts^,
        devices=List[DeviceNode](),
        fuse=False,
        fuse_device=False,
        listen_ports=List[UInt16](),
    )


def _own[Ch: Chown](mut chown: Ch, path: String, uid: UInt32, gid: UInt32) -> Optional[String]:
    """Gives `path` to the user; the text of the failure, or none."""
    try:
        chown.chown(path, uid, gid)
    except e:
        return Optional[String](String(e))
    return None


def _make_one(settings: CrunSettings, path: String, scratch: String, take: Bool) -> Optional[String]:
    """Makes the directory `path`, or takes it when `take` (the directory the
    lifecycle made, checked against the run's `scratch`)."""
    try:
        if take:
            take_dir(path, scratch)
        else:
            make_dir(path)
    except e:
        return Optional[String](String(e))
    return None


def _make_tmp(settings: CrunSettings, tmp: String) -> Optional[String]:
    """Makes or takes the job's temporary directory; the directory only. The
    hand-over is the caller's."""
    try:
        if settings.layout().leases_beside():
            take_empty_dir(tmp)
        else:
            make_dir(tmp)
    except e:
        return Optional[String](String(e))
    return None


def _make_place(path: String) -> Optional[String]:
    try:
        make_dir(path)
    except e:
        return Optional[String](String(e))
    return None


def _tmp_dirs[
    Ch: Chown
](settings: CrunSettings, tmp: String, mut chown: Ch) -> Optional[String]:
    """The job's temporary directory and its two places, each given to its
    owner; the text of the first failure, or none."""
    var failed = _make_tmp(settings, tmp)
    if failed:
        return failed
    failed = _own(chown, tmp, settings.ids.uid, settings.ids.gid)
    if failed:
        return failed
    var places = tmp_places()
    for i in range(len(places)):
        var place = tmp + "/" + places[i].name
        failed = _make_place(place)
        if failed:
            return failed
        failed = _own(chown, place, settings.ids.sub_uid + ACTION_ID, settings.ids.sub_gid + ACTION_ID)
        if failed:
            return failed
    return None


def make_resources[
    Ch: Chown
](
    settings: CrunSettings,
    spec: RunSpec,
    container: ContainerSpec,
    lease: LeaseDirs,
    tmp: String,
    cgroup: LeaseCgroup,
    rootfs: String,
    mut chown: Ch,
) raises Unmade:
    """Makes what the container of `spec` needs: the lease's directories,
    each given to its owner, the job's temporary directory, the run's scratch
    directory handed to the job, the lease's cgroup given to the job user, and
    the bundle. The first failure ends it; what was made stays for the
    caller's removal of the lease.

    Raises:
        `Unmade` (the sidecar is written) naming the step.
    """
    var in_container_uid = settings.ids.sub_uid + ACTION_ID
    var in_container_gid = settings.ids.sub_gid + ACTION_ID
    var dirs = lease.to_make()
    var beside = settings.layout().leases_beside()
    for i in range(len(dirs)):
        var take = beside and dirs[i].path == lease.dir
        var failed = _make_one(settings, dirs[i].path, spec.scratch, take)
        if not failed:
            if dirs[i].owner == Owner.JOB:
                failed = _own(chown, dirs[i].path, settings.ids.uid, settings.ids.gid)
            else:
                failed = _own(chown, dirs[i].path, in_container_uid, in_container_gid)
        if failed:
            raise Unmade(_step("make a lease directory", failed.value()), True)
    var tmp_failed = _tmp_dirs(settings, tmp, chown)
    if tmp_failed:
        raise Unmade(_step("make the job's temporary directory", tmp_failed.value()), True)
    var scratch_failed = _own(chown, spec.scratch, in_container_uid, in_container_gid)
    if scratch_failed:
        raise Unmade(_step("give the run's scratch directory to the job", scratch_failed.value()), True)
    try:
        cgroup.create(spec.cpu_millis)
    except e:
        raise Unmade(_step("make the lease's cgroup", String(e)), True)
    try:
        cgroup.hand_over(settings.ids.uid, settings.ids.gid, chown)
    except e:
        raise Unmade(_step("give the lease's cgroup to the job user", String(e)), True)
    try:
        write_loopback_bundle(
            container,
            rootfs,
            settings.ids,
            settings.arch,
            settings.init_path,
            settings.init_dest,
            settings.nproc_hard,
            settings.nofile_hard,
        )
    except e:
        raise Unmade(_step("write the bundle", String(e)), True)


def make_run[
    Ch: Chown
](
    settings: CrunSettings,
    ledger: Ledger,
    spec: RunSpec,
    prepared: Head,
    mut chown: Ch,
) raises Unmade -> Run:
    """Makes the lease of `spec`: writes its sidecar (`starting`), finds its
    image in the store, and makes the directories, cgroup and bundle. A
    sidecar that cannot be written (another runtime's of that name is there)
    leaves nothing to remove: `Unmade.recorded` is false.

    Raises:
        `Unmade`: the step that failed, as the Rust's `Step` says it.
    """
    try:
        ledger.record(prepared.entry)
    except e:
        raise Unmade(_step("record the lease's labels", e.message.copy()), False)
    if not has_image(settings.scratch, prepared.image.digest):
        raise Unmade(prepared.image.reference + ": the image is not in the store", True)
    var config: ImageConfig
    try:
        config = kept_config(config_dir(settings.scratch), prepared.image.digest)
    except e:
        raise Unmade(e.message.copy(), True)
    var argv: List[String]
    try:
        argv = config.argv(spec.args)
    except e:
        raise Unmade(e.message.copy(), True)
    var layout = settings.layout()
    var cgroup: LeaseCgroup
    try:
        cgroup = layout.cgroup_for(prepared.name)
    except e:
        raise Unmade(String(e), True)
    var lease = layout.lease_dirs(prepared.name)
    var tmp = tmp_dir_beside(lease.dir, prepared.name)
    var container = container_spec(
        settings, spec, prepared.name, prepared.image, lease, tmp, cgroup, config, argv
    )
    var rootfs = image_root(settings.scratch, prepared.image.digest)
    make_resources(settings, spec, container, lease, tmp, cgroup, rootfs, chown)
    return Run(container^, prepared.labels.copy(), lease^, cgroup^, prepared.entry.copy())
