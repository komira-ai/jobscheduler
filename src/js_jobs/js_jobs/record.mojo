# =============================================================================
# record.mojo: the job's spec and what hangs off it: what a job needs of its
# host, the constraints on the host, the host ports it declares, its VM, the
# taint a host job leaves, what an allocation books, and what a host can book.
#
# The port of crates/js-jobs/src/record.rs, the half that holds no row:
# `Needs`, `Constraints`, `HostTaint`, `DeclaredPort`, `VmJob`, `JobSpec` (and
# its `uses_layered_rootfs`, `uses_vm_mounts`, `same_job_as`, `digested`),
# `Booked`, `HostBooking` and `Capacity`. The rows (`JobRecord`,
# `AllocationRecord`, `MarkRecord`, `DispatchMessage`) are in record_rows.mojo,
# the files in files.mojo, and the small enums (`JobState`, `StartFailure`,
# `Isolation`, `ScaleMark`, `NetworkPolicy`, `AllocationStep`, `EndReason`,
# `SizedFrom`, `Exclusion`, `may_move`) in states.mojo, where the rest of the
# package imports them from.
#
# Differences from the Rust code:
# - `Needs` and `Booked` are tagged structs (a `_tag` and the payload of every
#   variant); build one with `Needs.shape`, `Needs.whole_host`, `Booked.shape`
#   or `Booked.whole_host`. `Needs.resources()` answers the default `Resources`
#   for a whole host.
# - `BTreeMap<String, String>` is an `OrderedMap[String, String]`.
# - `Layer`, `JobMount` and `HostPort` of js_wire have no `__eq__`; the specs
#   compare them with the helpers of `_wire_eq`.
# - `Default` is a static `default()` where the type has one (`Constraints`,
#   `HostBooking`, `Capacity`).
# - Rust's `JobSpec::same_job_as` destructures the spec so that a field added
#   later cannot be left out of the comparison; Mojo cannot, so the test
#   `a_spec_is_the_same_job_only_when_every_field_is_equal` changes each field
#   in turn.
# - `JobSpec.digested`, `HostBooking.plus` and `JobSpec.same_job_as` are
#   crate-private in Rust; they are public here, for the store.
# - A function in Rust that borrows `&self` and answers `Option<&T>` answers a
#   copy.
# - `Exclusion` is imported from states.mojo and not defined here; import it
#   from `js_jobs.states`.
# =============================================================================

from js_types import (
    ExecMode,
    HistoryKey,
    ImageDigestRef,
    JobId,
    Labels,
    Resources,
    RetryPolicy,
    VmImage,
)
from js_wire import HostPort, JobMount, Layer

from ._eq import _list_eq, _opt_eq
from ._ordered import OrderedMap, map_eq
from ._wire_eq import host_ports_eq, job_mounts_eq, layers_eq
from .callback import JobCallback
from .files import JobFiles
from .states import Isolation, NetworkPolicy


struct Needs(Copyable, Equatable, Movable):
    """What a job needs of the host it runs on: a share of one (CPU, memory,
    accelerators and disk), or the whole host (design section 5.4)."""

    # `_tag` of `Needs.shape`.
    comptime SHAPE: UInt8 = 0
    # `_tag` of `Needs.whole_host`.
    comptime WHOLE_HOST: UInt8 = 1

    # Which variant: `SHAPE` or `WHOLE_HOST`.
    var _tag: UInt8
    # SHAPE: CPU, memory, accelerators and disk, as a share of a host. The
    # default (all zero) for `WHOLE_HOST`.
    var _resources: Resources

    def __init__(out self, *, _tag: UInt8, var _resources: Resources):
        """The needs of kind `_tag` (use `shape` or `whole_host`)."""
        self._tag = _tag
        self._resources = _resources^

    @staticmethod
    def shape(var resources: Resources) -> Needs:
        """A share of a host: CPU, memory, accelerators and disk."""
        return Needs(_tag=Self.SHAPE, _resources=resources^)

    @staticmethod
    def whole_host() -> Needs:
        """The whole host."""
        return Needs(_tag=Self.WHOLE_HOST, _resources=Resources.default())

    def resources(self) -> Resources:
        """The resources of a `shape`; the default (all zero) for the whole host."""
        return self._resources.copy()

    def is_shape(self) -> Bool:
        """Whether this asks for a share of a host."""
        return self._tag == Self.SHAPE

    def is_whole_host(self) -> Bool:
        """Whether this asks for the whole host."""
        return self._tag == Self.WHOLE_HOST

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._resources == other._resources


@fieldwise_init
struct Constraints(Copyable, Equatable, Movable):
    """The host a job may run on, beyond its resources: the vocabulary of
    design section 3.8."""

    # The operating system (`linux`, `macos`). Nothing: any.
    var os: Optional[String]
    # The CPU architecture (`x86_64`, `aarch64`). Nothing: any.
    var arch: Optional[String]
    # How the host runs jobs. Nothing: either.
    var exec: Optional[ExecMode]
    # Further capabilities the host must report, by key and value.
    var capabilities: OrderedMap[String, String]
    # How the job is confined on its host.
    var isolation: Isolation

    @staticmethod
    def default() -> Constraints:
        """No constraint at all, in a container: Rust's `Default`."""
        return Constraints(
            os=Optional[String](),
            arch=Optional[String](),
            exec=Optional[ExecMode](),
            capabilities=OrderedMap[String, String](),
            isolation=Isolation.Contained,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            _opt_eq(self.os, other.os)
            and _opt_eq(self.arch, other.arch)
            and _opt_eq(self.exec, other.exec)
            and map_eq(self.capabilities, other.capabilities)
            and self.isolation == other.isolation
        )


@fieldwise_init
struct HostTaint(Copyable, Equatable, Movable):
    """The taint a host-isolation job's placement puts on its host
    (`taint/<host>`): the job that placed there. Only the store's `drop_taints`
    deletes it."""

    # The job whose placement tainted the host.
    var job: JobId

    def __eq__(self, other: Self) -> Bool:
        return self.job == other.job


@fieldwise_init
struct DeclaredPort(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A host port forwarded to a port of the job's container (design section
    5.8). Ordered by the host port, then the container port."""

    # The port on the host.
    var host: UInt16
    # The port in the container.
    var container: UInt16

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.container == other.container

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.host != other.host:
            return self.host < other.host
        return self.container < other.container

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


@fieldwise_init
struct VmJob(Copyable, Equatable, Movable):
    """What a VM job (`runtime = vm`) asks of its VM beyond the job's own
    fields: the guest image it boots, and the guest paths to copy out of the VM
    after it stops (sent in the start's `vm_outputs`; the agent copies each
    into the job's read-write mount). Its CPUs are its `cpu_millis` rounded up
    to whole CPUs, and its memory is its `memory_bytes`, the whole booking; its
    command and arguments are the job's."""

    # The guest image, by the digest of its manifest; a host is chosen only
    # when it reports an image of that digest.
    var image: VmImage
    # The guest paths to copy out after the VM stops: absolute, distinct, at
    # most 64.
    var outputs: List[String]

    def __eq__(self, other: Self) -> Bool:
        return self.image == other.image and self.outputs == other.outputs


def _same_callback(mine: Optional[JobCallback], theirs: Optional[JobCallback]) -> Bool:
    """Whether two jobs ask for the same callback: both none, or both the same
    one (`JobCallback` compares keys by digest)."""
    if mine is not None and theirs is not None:
        return mine.value().same_as(theirs.value())
    return mine is None and theirs is None


@fieldwise_init
struct JobSpec(Copyable, Equatable, Movable):
    """A job as it was submitted: everything the idempotency check compares
    (design section 5.3, step 2). The priority is not here, because a resubmit
    may change it and still be the same job. `==` is strict (files compared as
    `JobFiles` compares them); `same_job_as` is the idempotency check."""

    # The image, pinned by digest. Nothing only for a job whose root is its
    # `layers` alone.
    var image: Optional[ImageDigestRef]
    # The command.
    var command: List[String]
    # The command's arguments.
    var args: List[String]
    # The environment, by name.
    var env: OrderedMap[String, String]
    # The resources, or the whole host.
    var needs: Needs
    # What the host must be.
    var constraints: Constraints
    # The longest the job may run once running, in seconds.
    var wall_limit_secs: UInt64
    # What the job may reach.
    var network: NetworkPolicy
    # The host ports the job declares.
    var ports: List[DeclaredPort]
    # Files handed to the job, by path (for example the upload URL its client
    # minted): their contents while the job is live, their digests once it has
    # ended.
    var files: JobFiles
    # The job's labels.
    var labels: Labels
    # The read-only layers of the job's root, base first, above `image`
    # (`docs/design/job-rootfs.md`, section 2).
    var layers: List[Layer]
    # The trees at paths of the job's file system, each with its mode and every
    # option in its explicit form.
    var mounts: List[JobMount]
    # The ports of the host's loopback the job reaches, each with its job port
    # given and its protocol. Not `ports`, which go the other way, and not
    # booked on the host.
    var host_ports: List[HostPort]
    # The key of the job's usage history as its client sent it
    # (`spec.history_key`); nothing when it sent none.
    var history_key: Optional[HistoryKey]
    # How many attempts the job may have and the wait between two; nothing:
    # one attempt.
    var retry: Optional[RetryPolicy]
    # The completion callback, if the job asks for one: its key as submitted on
    # a new job, and its digest in every job read back.
    var callback: Optional[JobCallback]
    # The job's VM, when it runs in a fresh VM of its own (`runtime = vm`);
    # nothing when it runs in the host's own runtime.
    var vm: Optional[VmJob]

    def uses_layered_rootfs(self) -> Bool:
        """Whether the job names layers, mounts or host ports, so that only a
        host that reports `layered-rootfs` may be sent it. The mounts of a VM
        job do not count: its guest makes them, and it asks for `vm-mounts`
        instead (`uses_vm_mounts`)."""
        var mounts_ok = len(self.mounts) == 0 or Bool(self.vm)
        return not (len(self.layers) == 0 and mounts_ok and len(self.host_ports) == 0)

    def uses_vm_mounts(self) -> Bool:
        """Whether the job runs in a VM and names mounts, so that only a host
        that reports `vm-mounts` may be sent it (`docs/design/vm-leases-linux.md`,
        section 9)."""
        return Bool(self.vm) and len(self.mounts) != 0

    def same_job_as(self, submitted: JobSpec) -> Bool:
        """Whether `self`, a stored job, and `submitted` are the same job
        (design section 5.3, step 2): every field equal, the files compared as
        `JobFiles.same_as` compares them, so a resubmit of an ended job, whose
        files are digests, matches by the digest of each submitted file. The
        layers, mounts and host ports are compared in order, every option
        included; the job service records each default in its explicit form,
        so a resubmit that spells a default either way compares equal. Every
        field is named, so that a field added later is not left out."""
        return (
            _opt_eq(self.image, submitted.image)
            and self.command == submitted.command
            and self.args == submitted.args
            and map_eq(self.env, submitted.env)
            and self.needs == submitted.needs
            and self.constraints == submitted.constraints
            and self.wall_limit_secs == submitted.wall_limit_secs
            and self.network == submitted.network
            and _list_eq(self.ports, submitted.ports)
            and self.files.same_as(submitted.files)
            and self.labels == submitted.labels
            and layers_eq(self.layers, submitted.layers)
            and job_mounts_eq(self.mounts, submitted.mounts)
            and host_ports_eq(self.host_ports, submitted.host_ports)
            and _opt_eq(self.history_key, submitted.history_key)
            and _opt_eq(self.retry, submitted.retry)
            and _same_callback(self.callback, submitted.callback)
            and _opt_eq(self.vm, submitted.vm)
        )

    def digested(self) -> JobSpec:
        """This spec with its files' contents replaced by their digests: what an
        ended job keeps."""
        var out = self.copy()
        out.files = self.files.digested()
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            _opt_eq(self.image, other.image)
            and self.command == other.command
            and self.args == other.args
            and map_eq(self.env, other.env)
            and self.needs == other.needs
            and self.constraints == other.constraints
            and self.wall_limit_secs == other.wall_limit_secs
            and self.network == other.network
            and _list_eq(self.ports, other.ports)
            and self.files == other.files
            and self.labels == other.labels
            and layers_eq(self.layers, other.layers)
            and job_mounts_eq(self.mounts, other.mounts)
            and host_ports_eq(self.host_ports, other.host_ports)
            and _opt_eq(self.history_key, other.history_key)
            and _opt_eq(self.retry, other.retry)
            and _opt_eq(self.callback, other.callback)
            and _opt_eq(self.vm, other.vm)
        )


struct Booked(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What an allocation books on its host: a share of it, or the whole host."""

    # `_tag` of `Booked.shape`.
    comptime SHAPE: UInt8 = 0
    # `_tag` of `Booked.whole_host`.
    comptime WHOLE_HOST: UInt8 = 1

    # Which variant: `SHAPE` or `WHOLE_HOST`.
    var _tag: UInt8
    # SHAPE: thousandths of a CPU core. Zero for `WHOLE_HOST`, as every count.
    var cpu_millis: UInt64
    # SHAPE: bytes of memory.
    var memory_bytes: UInt64
    # SHAPE: bytes of scratch disk.
    var disk_bytes: UInt64
    # SHAPE: whole accelerator devices.
    var accelerators: UInt64
    # SHAPE: open files of the host's open-file table: the job's charge, which
    # its processes may hold together. Zero on a host that reports no table
    # (it books none).
    var open_files: UInt64

    def __init__(
        out self,
        *,
        _tag: UInt8,
        cpu_millis: UInt64,
        memory_bytes: UInt64,
        disk_bytes: UInt64,
        accelerators: UInt64,
        open_files: UInt64,
    ):
        """The booking of kind `_tag` (use `shape` or `whole_host`)."""
        self._tag = _tag
        self.cpu_millis = cpu_millis
        self.memory_bytes = memory_bytes
        self.disk_bytes = disk_bytes
        self.accelerators = accelerators
        self.open_files = open_files

    @staticmethod
    def shape(
        cpu_millis: UInt64,
        memory_bytes: UInt64,
        disk_bytes: UInt64,
        accelerators: UInt64,
        open_files: UInt64,
    ) -> Booked:
        """A share of the host."""
        return Booked(
            _tag=Self.SHAPE,
            cpu_millis=cpu_millis,
            memory_bytes=memory_bytes,
            disk_bytes=disk_bytes,
            accelerators=accelerators,
            open_files=open_files,
        )

    @staticmethod
    def whole_host() -> Booked:
        """The whole host."""
        return Booked(
            _tag=Self.WHOLE_HOST,
            cpu_millis=0,
            memory_bytes=0,
            disk_bytes=0,
            accelerators=0,
            open_files=0,
        )

    def is_shape(self) -> Bool:
        """Whether this books a share of the host."""
        return self._tag == Self.SHAPE

    def is_whole_host(self) -> Bool:
        """Whether this books the whole host."""
        return self._tag == Self.WHOLE_HOST

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.disk_bytes == other.disk_bytes
            and self.accelerators == other.accelerators
            and self.open_files == other.open_files
        )


def _checked_add(a: UInt64, b: UInt64) -> Optional[UInt64]:
    """`a + b`, or nothing when the sum does not fit in 64 bits."""
    if b > UInt64.MAX - a:
        return Optional[UInt64]()
    return Optional[UInt64](a + b)


def _within(held: UInt64, asked: UInt64, most: UInt64) -> Bool:
    """Whether `held + asked` fits in 64 bits and is at most `most`."""
    var total = _checked_add(held, asked)
    return Bool(total) and total.value() <= most


@fieldwise_init
struct HostBooking(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a host's live allocations (booked and releasing) book, summed."""

    # Thousandths of a CPU core.
    var cpu_millis: UInt64
    # Bytes of memory.
    var memory_bytes: UInt64
    # Bytes of scratch disk.
    var disk_bytes: UInt64
    # Whole accelerator devices.
    var accelerators: UInt64
    # Open files of the host's open-file table.
    var open_files: UInt64
    # Whether a live allocation books the whole host.
    var whole_host: Bool
    # How many live allocations there are.
    var allocations: UInt64

    @staticmethod
    def default() -> HostBooking:
        """Nothing booked: Rust's `Default`."""
        return HostBooking(
            cpu_millis=0,
            memory_bytes=0,
            disk_bytes=0,
            accelerators=0,
            open_files=0,
            whole_host=False,
            allocations=0,
        )

    def plus(self, booked: Booked) -> Optional[HostBooking]:
        """This sum with `booked` added, or nothing when a count overflows. For
        the store."""
        var allocations = _checked_add(self.allocations, 1)
        if not allocations:
            return Optional[HostBooking]()
        var out = self
        out.allocations = allocations.value()
        if booked.is_whole_host():
            out.whole_host = True
            return Optional[HostBooking](out)
        var cpu = _checked_add(self.cpu_millis, booked.cpu_millis)
        var memory = _checked_add(self.memory_bytes, booked.memory_bytes)
        var disk = _checked_add(self.disk_bytes, booked.disk_bytes)
        var accelerators = _checked_add(self.accelerators, booked.accelerators)
        var files = _checked_add(self.open_files, booked.open_files)
        if not cpu or not memory or not disk or not accelerators or not files:
            return Optional[HostBooking]()
        out.cpu_millis = cpu.value()
        out.memory_bytes = memory.value()
        out.disk_bytes = disk.value()
        out.accelerators = accelerators.value()
        out.open_files = files.value()
        return Optional[HostBooking](out)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.disk_bytes == other.disk_bytes
            and self.accelerators == other.accelerators
            and self.open_files == other.open_files
            and self.whole_host == other.whole_host
            and self.allocations == other.allocations
        )


@fieldwise_init
struct Capacity(Copyable, Equatable, Movable):
    """What a host can book: the most its live allocations may sum to. A
    placement made on the host through the store's `place_claimed` is refused
    when the allocations the store holds, as the placement's own transaction
    reads them, leave no room for it."""

    # Thousandths of a CPU core.
    var cpu_millis: UInt64
    # Bytes of memory.
    var memory_bytes: UInt64
    # Bytes of scratch disk.
    var disk_bytes: UInt64
    # Whole accelerator devices.
    var accelerators: UInt64
    # The open files the host's jobs may hold together (its open-file budget),
    # when it reports an open-file table; nothing for a host that does not,
    # which books no open files and is never full of them.
    var open_files: Optional[UInt64]

    @staticmethod
    def default() -> Capacity:
        """No capacity at all: Rust's `Default`."""
        return Capacity(
            cpu_millis=0,
            memory_bytes=0,
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](),
        )

    def has_room(self, booking: HostBooking, add: Booked) -> Bool:
        """Whether a host of this capacity, with `booking` live on it, has room
        for `add`: a whole host books only a host with nothing live on it, and
        a share only a host no allocation books whole, on every axis (open
        files only on a host with an open-file budget)."""
        if add.is_whole_host():
            return booking.allocations == 0
        var files_fit = True
        if self.open_files:
            files_fit = _within(
                booking.open_files, add.open_files, self.open_files.value()
            )
        return (
            not booking.whole_host
            and _within(booking.cpu_millis, add.cpu_millis, self.cpu_millis)
            and _within(booking.memory_bytes, add.memory_bytes, self.memory_bytes)
            and _within(booking.disk_bytes, add.disk_bytes, self.disk_bytes)
            and _within(booking.accelerators, add.accelerators, self.accelerators)
            and files_fit
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.disk_bytes == other.disk_bytes
            and self.accelerators == other.accelerators
            and _opt_eq(self.open_files, other.open_files)
        )
