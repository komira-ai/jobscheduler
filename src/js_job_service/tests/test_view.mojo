# =============================================================================
# test_view.mojo: what the job service shows of a record's spec
# (js_job_service.view_spec, through js_job_service.view.job).
#
# The port of the spec cases of crates/js-lease-server/src/job_api/
# read_view_tests.rs (`get_job_shows_every_field_of_the_record`,
# `get_job_shows_mounts_and_host_ports_in_explicit_form`,
# `a_job_with_no_image_shows_an_empty_image`,
# `the_layered_rootfs_capability_is_not_shown`,
# `a_provider_source_is_shown_as_recorded_and_its_capability_is_not`),
# read_native_tests.rs, read_vm_tests.rs and `the_spec_echoes_the_retry_policy_
# in_seconds` of read_attempts_tests.rs. Differences from the Rust tests: a
# record is built by hand and shown with `view.job` (no store, no transport),
# so each case reads the message the record is shown as.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    CallbackKey,
    Constraints,
    DeclaredPort,
    Isolation,
    JobCallback,
    JobSpec,
    Needs,
    NetworkPolicy,
    VmJob,
)
from js_jobs._ordered import OrderedMap
from js_jobs.codec.fixtures import bare_job, full_spec
from js_jobs.files import JobFiles
from js_proto import job as pb
from js_types import (
    ExecMode,
    HistoryKey,
    JobId,
    Labels,
    Resources,
    RetryPolicy,
    SigningKey,
    VmImage,
)
from js_wire import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
)

from js_job_service.view import job
from js_job_service.view_spec import (
    ISA_LEVEL_KEY,
    parse_u32,
    saturate_u32,
)

def _image() -> String:
    """The image of the specs `full_spec` builds."""
    return "team/app:1@sha256:" + "a" * 64


def _caps(*pairs: String) -> OrderedMap[String, String]:
    """The capabilities `pairs`, the first of each two the key."""
    var out = OrderedMap[String, String]()
    var i = 0
    while i + 1 < len(pairs):
        _ = out.insert(pairs[i].copy(), pairs[i + 1].copy())
        i += 2
    return out^


def _plain() raises -> JobSpec:
    """A spec of the image, the command `run --fast` and the environment
    `MODE=test`, a share of 1000 millicores and 1 GiB, no constraint, no
    network, and nothing else."""
    var spec = full_spec()
    spec.command = List[String]()
    spec.command.append("run")
    spec.args = List[String]()
    spec.args.append("--fast")
    spec.env = _caps("MODE", "test")
    spec.needs = Needs.shape(Resources.new(1000, 1 << 30, 0, Optional[String]()))
    spec.constraints = Constraints.default()
    spec.network = NetworkPolicy.Nothing
    spec.ports.clear()
    spec.files = JobFiles()
    spec.labels = Labels()
    spec.layers.clear()
    spec.mounts.clear()
    spec.host_ports.clear()
    spec.history_key = None
    spec.retry = None
    spec.callback = None
    return spec^


def _shown(var spec: JobSpec, priority: Int32 = 0) raises -> pb.JobSpec:
    """The spec of the job `a-1` holding `spec`, as the job service shows it."""
    var record = bare_job()
    record.id = JobId.parse("a-1")
    record.spec = spec^
    record.priority = priority
    return job(record).spec.value().copy()


def _resources(
    gpus: UInt64, gpu_class: Optional[String], disk: UInt64
) raises -> Resources:
    return Resources.new(2000, 1 << 30, gpus, gpu_class).with_disk_bytes(disk)


def test_a_job_shows_every_field_of_its_spec() raises:
    """A spec with every field set is shown whole: the command's first item as
    the program and the rest before the arguments, a GPU share with its class
    and disk, constraints with the ISA level, the operating-system version,
    Xcode and the fuse device in their fields and a capability with no field
    left out, host isolation, the allow-list network, a port, a file named
    with empty contents, the labels, the layers, a mount and a host port in
    their explicit forms, the history key, and the priority.
    Catches a field dropped or mapped to the wrong value, and a file's
    contents shown."""
    var spec = _plain()
    spec.command = List[String]()
    spec.command.append("sh")
    spec.command.append("-c")
    spec.needs = Needs.shape(
        _resources(2, Optional[String]("nvidia-a100"), 8 << 30).with_open_files(4096)
    )
    spec.constraints = Constraints(
        os=Optional[String]("linux"),
        arch=Optional[String]("x86_64"),
        exec=Optional[ExecMode](ExecMode.Container),
        capabilities=_caps(
            "fuse-device", "true",
            "isa_level", "v3",
            "kvm", "yes",
            "os_version", "26",
            "xcode", "16C5032a",
        ),
        isolation=Isolation.Host,
    )
    spec.network = NetworkPolicy.AllowList
    spec.ports.append(DeclaredPort(host=8080, container=80))
    var contents = OrderedMap[String, List[UInt8]]()
    var secret = List[UInt8]()
    secret.extend(Span(String("secret").as_bytes()))
    _ = contents.insert("upload-url", secret^)
    spec.files = JobFiles.of_contents(contents^)
    spec.labels = full_spec().labels.copy()
    spec.layers.append(Layer.from_image("team/base:v2@sha256:" + "b" * 64))
    spec.layers.append(Layer.from_host_path("/opt/layers/tools"))
    spec.mounts.append(
        JobMount(
            source=MountSource.from_host_path("/data/in"),
            target="/in",
            mode=MountMode.ReadOnly,
            sub_path=Optional[String]("a/b"),
            no_exec=True,
            propagation=Propagation.Private,
        )
    )
    spec.host_ports.append(
        HostPort(
            host_port=5432,
            container_port=Optional[UInt16](15432),
            protocol=PortProtocol.Tcp,
        )
    )
    spec.history_key = Optional[HistoryKey](HistoryKey.parse("root//crates/js-sched:js-sched rust_compile build"))
    var shown = _shown(spec^, 5)
    assert_equal(shown.job_id, "a-1")
    assert_equal(shown.image, _image())
    assert_equal(shown.command, "sh")
    assert_equal(len(shown.args), 2)
    assert_equal(shown.args[0], "-c")
    assert_equal(shown.args[1], "--fast")
    assert_equal(len(shown.env), 1)
    assert_equal(shown.env["MODE"], "test")
    var needs = shown.needs.value().copy()
    assert_equal(needs.cpu_millis, 2000)
    assert_equal(needs.memory_bytes, UInt64(1) << 30)
    assert_equal(needs.disk_bytes.value(), UInt64(8) << 30)
    assert_equal(needs.gpus, 2)
    assert_equal(needs.gpu_class, "nvidia-a100")
    assert_false(needs.whole_host)
    assert_equal(needs.open_files.value(), 4096)
    var constraints = shown.constraints.value().copy()
    assert_equal(constraints.os, "linux")
    assert_equal(constraints.arch, "x86_64")
    assert_equal(constraints.exec.number(), pb.ExecMode.EXEC_MODE_CONTAINER)
    assert_equal(constraints.isa_level, "v3")
    assert_equal(constraints.os_version, "26")
    assert_equal(constraints.xcode, "16C5032a")
    assert_true(constraints.fuse_device)
    assert_false(Bool(constraints.accelerator))
    assert_equal(constraints.isolation.number(), pb.Isolation.ISOLATION_HOST)
    assert_equal(shown.wall_limit_seconds.value(), 600)
    assert_equal(shown.network.number(), pb.NetworkLevel.NETWORK_LEVEL_ALLOW_LIST)
    assert_equal(len(shown.ports), 1)
    assert_equal(shown.ports[0].host_port, 8080)
    assert_equal(shown.ports[0].container_port, 80)
    assert_equal(len(shown.files), 1)
    assert_equal(shown.files[0].name, "upload-url")
    assert_equal(shown.files[0].contents, "")
    assert_equal(shown.priority, 5)
    assert_equal(len(shown.labels), 2)
    var label_keys = full_spec().labels.keys()
    for i in range(len(label_keys)):
        assert_equal(
            shown.labels[label_keys[i]], full_spec().labels.get(label_keys[i]).value()
        )
    assert_equal(len(shown.layers), 2)
    assert_equal(shown.layers[0].image.value(), "team/base:v2@sha256:" + "b" * 64)
    assert_false(Bool(shown.layers[0].host_path))
    assert_equal(shown.layers[1].host_path.value(), "/opt/layers/tools")
    assert_equal(len(shown.mounts), 1)
    var mount = shown.mounts[0].copy()
    assert_equal(mount.host_path.value(), "/data/in")
    assert_equal(mount.target, "/in")
    assert_equal(mount.mode.number(), pb.MountMode.MOUNT_MODE_READ_ONLY)
    assert_equal(mount.sub_path, "a/b")
    assert_true(mount.no_exec)
    assert_equal(
        mount.propagation.number(), pb.MountPropagation.MOUNT_PROPAGATION_PRIVATE
    )
    assert_equal(len(shown.host_ports), 1)
    assert_equal(shown.host_ports[0].host_port, 5432)
    assert_equal(shown.host_ports[0].container_port.value(), 15432)
    assert_equal(shown.host_ports[0].protocol.number(), pb.PortProtocol.PORT_PROTOCOL_TCP)
    assert_false(Bool(shown.native))
    assert_equal(shown.history_key, "root//crates/js-sched:js-sched rust_compile build")
    assert_false(Bool(shown.retry))
    assert_false(Bool(shown.callback))
    assert_equal(shown.runtime.number(), pb.Runtime.RUNTIME_UNSPECIFIED)
    assert_false(Bool(shown.vm))


def test_a_whole_host_job_shows_whole_host_and_no_other_need() raises:
    """A whole-host job with no command, the sandbox-exec mode and the open
    network shows `whole_host` and a need of nothing else, an empty program,
    no arguments, and the other two values.
    Catches the booked share of a whole host shown, and a command invented."""
    var spec = _plain()
    spec.command = List[String]()
    spec.args = List[String]()
    spec.needs = Needs.whole_host()
    spec.constraints = Constraints(
        os=None,
        arch=None,
        exec=Optional[ExecMode](ExecMode.SandboxExec),
        capabilities=OrderedMap[String, String](),
        isolation=Isolation.Contained,
    )
    spec.network = NetworkPolicy.Open
    var shown = _shown(spec^)
    assert_equal(shown.command, "")
    assert_equal(len(shown.args), 0)
    var needs = shown.needs.value().copy()
    assert_true(needs.whole_host)
    assert_equal(needs.cpu_millis, 0)
    assert_equal(needs.memory_bytes, 0)
    assert_equal(needs.gpus, 0)
    assert_equal(needs.gpu_class, "")
    assert_false(Bool(needs.disk_bytes))
    assert_false(Bool(needs.open_files))
    assert_equal(
        shown.constraints.value().exec.number(), pb.ExecMode.EXEC_MODE_SANDBOX_EXEC
    )
    assert_equal(shown.network.number(), pb.NetworkLevel.NETWORK_LEVEL_OPEN)


def test_a_plain_job_shows_absent_and_unspecified_values() raises:
    """A job with no disk, no GPU class, no open-files ask, no exec mode, no
    network and no isolation shows each as absent or unspecified, and its
    constraints as the message's default: a contained job reads back as
    unspecified.
    Catches a default shown as a value (a disk of 0 as present)."""
    var shown = _shown(_plain())
    var needs = shown.needs.value().copy()
    assert_false(Bool(needs.disk_bytes))
    assert_false(Bool(needs.open_files))
    assert_equal(needs.gpus, 0)
    assert_equal(needs.gpu_class, "")
    assert_equal(shown.command, "run")
    assert_equal(len(shown.args), 1)
    assert_equal(shown.network.number(), pb.NetworkLevel.NETWORK_LEVEL_NONE)
    var constraints = shown.constraints.value().copy()
    assert_equal(constraints.os, "")
    assert_equal(constraints.arch, "")
    assert_equal(constraints.exec.number(), pb.ExecMode.EXEC_MODE_UNSPECIFIED)
    assert_equal(constraints.isa_level, "")
    assert_equal(constraints.os_version, "")
    assert_equal(constraints.xcode, "")
    assert_false(constraints.fuse_device)
    assert_false(Bool(constraints.accelerator))
    assert_equal(constraints.isolation.number(), pb.Isolation.ISOLATION_UNSPECIFIED)
    assert_equal(len(shown.labels), 0)
    assert_equal(len(shown.files), 0)
    assert_equal(shown.history_key, "")


def test_the_gpu_count_is_cut_at_the_largest_value_that_fits() raises:
    """A share of more GPUs than 32 bits hold shows the largest 32-bit count.
    Catches a count that wraps."""
    var spec = _plain()
    spec.needs = Needs.shape(
        Resources.new(1000, 1 << 30, UInt64(UInt32.MAX) + 1, Optional[String]("a"))
    )
    assert_equal(_shown(spec^).needs.value().gpus, UInt32.MAX)


def test_the_accelerator_capabilities_are_shown_as_an_accelerator() raises:
    """The six `accelerator.*` capabilities are shown as the accelerator, the
    numbers read as `u32` text is (a leading `+` allowed); a number that is no
    `u32` shows absent; and a spec that states none shows no accelerator, also
    when it holds other capabilities.
    Catches a capability read into the wrong field, a bad number shown as 0,
    and an empty accelerator shown for a job that asked for none."""
    var spec = _plain()
    spec.constraints.capabilities = _caps(
        "accelerator.count", "+4",
        "accelerator.form-factor", "sxm",
        "accelerator.interconnect", "nvlink",
        "accelerator.memory-gib", "80",
        "accelerator.model", "h100",
        "accelerator.vendor", "nvidia",
    )
    var accelerator = _shown(spec.copy()).constraints.value().accelerator.value().copy()
    assert_equal(accelerator.vendor.value(), "nvidia")
    assert_equal(accelerator.model.value(), "h100")
    assert_equal(accelerator.count.value(), 4)
    assert_equal(accelerator.memory_per_device_gib.value(), 80)
    assert_equal(accelerator.interconnect.value(), "nvlink")
    assert_equal(accelerator.form_factor.value(), "sxm")

    spec.constraints.capabilities = _caps(
        "accelerator.count", "four", "accelerator.memory-gib", "4294967296"
    )
    accelerator = _shown(spec.copy()).constraints.value().accelerator.value().copy()
    assert_false(Bool(accelerator.vendor))
    assert_false(Bool(accelerator.count))
    assert_false(Bool(accelerator.memory_per_device_gib))

    spec.constraints.capabilities = _caps("accelerator.vendor", "amd")
    accelerator = _shown(spec.copy()).constraints.value().accelerator.value().copy()
    assert_equal(accelerator.vendor.value(), "amd")
    assert_false(Bool(accelerator.model))

    spec.constraints.capabilities = _caps("kvm", "yes")
    assert_false(Bool(_shown(spec^).constraints.value().accelerator))


def test_a_u32_is_read_as_rust_reads_it() raises:
    """Digits read as a number, a leading `+` allowed, up to the largest 32-bit
    value; empty text, a bare sign, a minus, a space, a letter and a value past
    32 bits read as none.
    Catches a negative or a wide number accepted."""
    assert_equal(parse_u32("0").value(), 0)
    assert_equal(parse_u32("+7").value(), 7)
    assert_equal(parse_u32("4294967295").value(), UInt32.MAX)
    assert_false(Bool(parse_u32("")))
    assert_false(Bool(parse_u32("+")))
    assert_false(Bool(parse_u32("-1")))
    assert_false(Bool(parse_u32(" 1")))
    assert_false(Bool(parse_u32("1a")))
    assert_false(Bool(parse_u32("4294967296")))
    assert_equal(saturate_u32(UInt64(UInt32.MAX) + 1), UInt32.MAX)
    assert_equal(saturate_u32(5), 5)


def test_the_native_options_its_capabilities_record_are_shown() raises:
    """A job recorded with `unix-sockets`, with `local-mounts` and with both
    shows the options of those capabilities and no others, and a job that
    holds neither (another capability, or none) shows no `native` at all.
    Catches a capability read into the wrong option, one dropped, and an empty
    options message shown for a job that asked for nothing."""
    var spec = _plain()
    spec.constraints.capabilities = _caps("unix-sockets", "true")
    var native = _shown(spec.copy()).native.value().copy()
    assert_true(native.unix_sockets)
    assert_false(native.local_mounts)
    spec.constraints.capabilities = _caps("local-mounts", "true")
    native = _shown(spec.copy()).native.value().copy()
    assert_false(native.unix_sockets)
    assert_true(native.local_mounts)
    spec.constraints.capabilities = _caps("local-mounts", "true", "unix-sockets", "true")
    native = _shown(spec.copy()).native.value().copy()
    assert_true(native.unix_sockets)
    assert_true(native.local_mounts)
    spec.constraints.capabilities = _caps("xcode", "16C5032a")
    assert_false(Bool(_shown(spec.copy()).native))
    spec.constraints.capabilities = OrderedMap[String, String]()
    assert_false(Bool(_shown(spec^).native))


def test_the_isa_level_key_is_the_one_a_submit_records() raises:
    """The ISA level is read from the capability `isa_level`.
    Catches a key other than the one `validate` writes."""
    assert_equal(String(ISA_LEVEL_KEY), "isa_level")
    var spec = _plain()
    spec.constraints.capabilities = _caps("isa_level", "x86-64-v4")
    assert_equal(_shown(spec^).constraints.value().isa_level, "x86-64-v4")


def test_mounts_and_host_ports_are_shown_in_explicit_form() raises:
    """Every mount mode is its own value, an absent `sub_path` is empty and a
    present one as it is, `no_exec` as kept, the propagation private; a host
    port's job port is always present (the host port when the record holds
    none) and its protocol TCP; the layers keep their order and kinds.
    Catches a mode mapped to another, a `sub_path` or `no_exec` dropped, a job
    port left absent and a layer list reordered."""
    var spec = _plain()
    var modes = List[MountMode]()
    modes.append(MountMode.ReadOnly)
    modes.append(MountMode.ReadWrite)
    modes.append(MountMode.CopyOnWrite)
    var targets = List[String]()
    targets.append("/ro")
    targets.append("/rw")
    targets.append("/cow")
    for i in range(3):
        var sub_path = Optional[String]()
        if i == 1:
            sub_path = Optional[String]("sub")
        spec.mounts.append(
            JobMount(
                source=MountSource.from_host_path("/data"),
                target=targets[i].copy(),
                mode=modes[i],
                sub_path=sub_path^,
                no_exec=(i == 2),
                propagation=Propagation.Private,
            )
        )
    spec.host_ports.append(
        HostPort(
            host_port=8080,
            container_port=Optional[UInt16](),
            protocol=PortProtocol.Tcp,
        )
    )
    spec.host_ports.append(
        HostPort(
            host_port=9090,
            container_port=Optional[UInt16](80),
            protocol=PortProtocol.Tcp,
        )
    )
    spec.layers.append(Layer.from_host_path("/l/one"))
    spec.layers.append(Layer.from_host_path("/l/two"))
    var shown = _shown(spec^)
    var wanted = List[Int]()
    wanted.append(pb.MountMode.MOUNT_MODE_READ_ONLY)
    wanted.append(pb.MountMode.MOUNT_MODE_READ_WRITE)
    wanted.append(pb.MountMode.MOUNT_MODE_COPY_ON_WRITE)
    assert_equal(len(shown.mounts), 3)
    for i in range(3):
        var mount = shown.mounts[i].copy()
        assert_equal(mount.target, targets[i])
        assert_equal(mount.mode.number(), wanted[i])
        assert_equal(mount.host_path.value(), "/data")
        assert_equal(mount.no_exec, i == 2)
        assert_equal(
            mount.propagation.number(),
            pb.MountPropagation.MOUNT_PROPAGATION_PRIVATE,
        )
    assert_equal(shown.mounts[0].sub_path, "")
    assert_equal(shown.mounts[1].sub_path, "sub")
    assert_equal(shown.mounts[2].sub_path, "")
    assert_equal(len(shown.host_ports), 2)
    assert_equal(shown.host_ports[0].host_port, 8080)
    assert_equal(shown.host_ports[0].container_port.value(), 8080)
    assert_equal(shown.host_ports[1].host_port, 9090)
    assert_equal(shown.host_ports[1].container_port.value(), 80)
    assert_equal(len(shown.layers), 2)
    assert_equal(shown.layers[0].host_path.value(), "/l/one")
    assert_equal(shown.layers[1].host_path.value(), "/l/two")


def test_a_job_with_no_image_shows_an_empty_image() raises:
    """A record with no image (a root of layers alone) shows an empty image,
    and one with an image shows it as name and digest.
    Catches an absent image that is an error or a made-up reference."""
    var bare = _plain()
    bare.image = None
    bare.layers.append(Layer.from_host_path("/l/root"))
    assert_equal(_shown(bare^).image, "")
    assert_equal(_shown(_plain()).image, _image())


def test_the_layered_rootfs_capability_is_not_shown() raises:
    """The `layered-rootfs` capability a job with layers records is shown in no
    field: its constraints read back as the defaults.
    Catches a requirement the server adds for itself that leaks into the
    constraints a client reads."""
    var spec = _plain()
    spec.constraints.capabilities = _caps("layered-rootfs", "true")
    spec.layers.append(Layer.from_host_path("/l/root"))
    var constraints = _shown(spec^).constraints.value().copy()
    assert_equal(constraints.os, "")
    assert_equal(constraints.isa_level, "")
    assert_equal(constraints.os_version, "")
    assert_equal(constraints.xcode, "")
    assert_false(constraints.fuse_device)
    assert_false(Bool(constraints.accelerator))
    assert_equal(constraints.exec.number(), pb.ExecMode.EXEC_MODE_UNSPECIFIED)
    assert_equal(constraints.isolation.number(), pb.Isolation.ISOLATION_UNSPECIFIED)


def test_a_provider_source_is_shown_as_recorded_and_its_capability_is_not() raises:
    """A record whose layer and mount come from providers is shown with each
    source's provider and ref as recorded, the mount's other fields explicit,
    and the `layered-rootfs` and `mount-provider.<name>` capabilities shown in
    no field.
    Catches a provider source dropped or shown as another kind of source, and
    a requirement the server adds for itself that leaks into the
    constraints."""
    var spec = _plain()
    spec.constraints.capabilities = _caps(
        "layered-rootfs", "true", "mount-provider.tierstore", "true"
    )
    spec.layers.append(Layer.from_provider("tierstore", "trees/0123"))
    spec.mounts.append(
        JobMount(
            source=MountSource.from_provider("tierstore", "trees/4567"),
            target="/in",
            mode=MountMode.ReadWrite,
            sub_path=Optional[String]("sub"),
            no_exec=True,
            propagation=Propagation.Private,
        )
    )
    var shown = _shown(spec^)
    assert_equal(len(shown.layers), 1)
    assert_false(Bool(shown.layers[0].host_path))
    assert_false(Bool(shown.layers[0].image))
    assert_equal(shown.layers[0].provider.value().provider, "tierstore")
    assert_equal(shown.layers[0].provider.value().ref_, "trees/0123")
    assert_equal(len(shown.mounts), 1)
    var mount = shown.mounts[0].copy()
    assert_false(Bool(mount.host_path))
    assert_equal(mount.provider.value().provider, "tierstore")
    assert_equal(mount.provider.value().ref_, "trees/4567")
    assert_equal(mount.target, "/in")
    assert_equal(mount.mode.number(), pb.MountMode.MOUNT_MODE_READ_WRITE)
    assert_equal(mount.sub_path, "sub")
    assert_true(mount.no_exec)
    var constraints = shown.constraints.value().copy()
    assert_equal(constraints.os_version, "")
    assert_equal(constraints.xcode, "")
    assert_false(Bool(constraints.accelerator))


def test_the_runtime_and_vm_of_a_vm_job_are_shown() raises:
    """A VM job shows `runtime` `vm` and its `vm` (the image's reference, the
    guest paths in order); a job that is no VM shows `runtime` unspecified and
    no `vm`; and the `vm-mounts` capability of a VM job with a mount is shown
    in no field.
    Catches a VM job shown as a container, a plain job shown with a VM, and a
    requirement the server adds for itself that leaks."""
    var image = "guest@sha256:" + "c" * 64
    var spec = _plain()
    spec.image = None
    var outputs = List[String]()
    outputs.append("/out/b")
    outputs.append("/out/a")
    spec.vm = Optional[VmJob](VmJob(image=VmImage.parse(image), outputs=outputs^))
    var shown = _shown(spec.copy())
    assert_equal(shown.runtime.number(), pb.Runtime.RUNTIME_VM)
    assert_equal(shown.vm.value().image, image)
    assert_equal(len(shown.vm.value().outputs), 2)
    assert_equal(shown.vm.value().outputs[0], "/out/b")
    assert_equal(shown.vm.value().outputs[1], "/out/a")
    assert_equal(shown.image, "")

    spec.constraints.capabilities = _caps("vm-mounts", "true")
    spec.mounts.append(
        JobMount(
            source=MountSource.from_host_path("/srv/put"),
            target="/work/out",
            mode=MountMode.ReadWrite,
            sub_path=None,
            no_exec=False,
            propagation=Propagation.Private,
        )
    )
    shown = _shown(spec^)
    assert_equal(shown.mounts[0].host_path.value(), "/srv/put")
    assert_equal(shown.mounts[0].mode.number(), pb.MountMode.MOUNT_MODE_READ_WRITE)
    assert_equal(shown.constraints.value().os_version, "")

    var plain = _shown(_plain())
    assert_equal(plain.runtime.number(), pb.Runtime.RUNTIME_UNSPECIFIED)
    assert_false(Bool(plain.vm))


def test_the_spec_echoes_the_retry_policy_in_seconds() raises:
    """A spec echoes its retry policy as the record keeps it: the attempts and
    the waits in whole seconds, an absent wait shown absent (not 0), a policy
    of 0 attempts with no waits as it is, a job without a policy with none, a
    wait of less than a second shown as 0, and a wait that does not fit 32 bits
    shown as the largest value.
    Catches a wait shown as 0 for absent, a policy dropped from the view, and
    a wide wait that wraps."""
    var spec = _plain()
    spec.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=4,
            initial_backoff_ns=Optional[UInt64](5_000_000_000),
            max_backoff_ns=Optional[UInt64](600_000_000_000),
        )
    )
    var retry = _shown(spec.copy()).retry.value().copy()
    assert_equal(retry.max_attempts, 4)
    assert_equal(retry.initial_backoff_seconds.value(), 5)
    assert_equal(retry.max_backoff_seconds.value(), 600)

    spec.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=2,
            initial_backoff_ns=Optional[UInt64](3_600_000_000_000),
            max_backoff_ns=None,
        )
    )
    retry = _shown(spec.copy()).retry.value().copy()
    assert_equal(retry.initial_backoff_seconds.value(), 3600)
    assert_false(Bool(retry.max_backoff_seconds))

    spec.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=3,
            initial_backoff_ns=None,
            max_backoff_ns=Optional[UInt64](90_000_000_000),
        )
    )
    retry = _shown(spec.copy()).retry.value().copy()
    assert_false(Bool(retry.initial_backoff_seconds))
    assert_equal(retry.max_backoff_seconds.value(), 90)

    spec.retry = Optional[RetryPolicy](
        RetryPolicy(max_attempts=0, initial_backoff_ns=None, max_backoff_ns=None)
    )
    retry = _shown(spec.copy()).retry.value().copy()
    assert_equal(retry.max_attempts, 0)
    assert_false(Bool(retry.initial_backoff_seconds))
    assert_false(Bool(retry.max_backoff_seconds))

    spec.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=2,
            initial_backoff_ns=Optional[UInt64](999_999_999),
            max_backoff_ns=Optional[UInt64]((UInt64(UInt32.MAX) + 1) * 1_000_000_000),
        )
    )
    retry = _shown(spec.copy()).retry.value().copy()
    assert_equal(retry.initial_backoff_seconds.value(), 0)
    assert_equal(retry.max_backoff_seconds.value(), UInt32.MAX)

    spec.retry = None
    assert_false(Bool(_shown(spec^).retry))


def test_a_callback_shows_its_url_and_deadline_and_an_empty_key() raises:
    """A callback, whichever form its key is held in (the key as submitted,
    its digest as stored), shows its URL and its deadline as given and an
    empty signing key; a callback with no deadline shows none.
    Catches a signing key, or its digest, shown to a reader."""
    var key = SigningKey.new(List[UInt8](length=32, fill=UInt8(7)))
    var spec = _plain()
    spec.callback = Optional[JobCallback](
        JobCallback(
            url="https://hooks.example/x?token=t",
            key=CallbackKey.Key(key^),
            deadline_seconds=Optional[UInt32](60),
        )
    )
    var callback = _shown(spec.copy()).callback.value().copy()
    assert_equal(callback.url, "https://hooks.example/x?token=t")
    assert_equal(len(callback.signing_key), 0)
    assert_equal(callback.deadline_seconds.value(), 60)

    var stored = spec.callback.value().digested()
    stored.deadline_seconds = None
    spec.callback = Optional[JobCallback](stored^)
    callback = _shown(spec^).callback.value().copy()
    assert_equal(callback.url, "https://hooks.example/x?token=t")
    assert_equal(len(callback.signing_key), 0)
    assert_false(Bool(callback.deadline_seconds))


def main() raises:
    test_a_job_shows_every_field_of_its_spec()
    test_a_whole_host_job_shows_whole_host_and_no_other_need()
    test_a_plain_job_shows_absent_and_unspecified_values()
    test_the_gpu_count_is_cut_at_the_largest_value_that_fits()
    test_the_accelerator_capabilities_are_shown_as_an_accelerator()
    test_a_u32_is_read_as_rust_reads_it()
    test_the_native_options_its_capabilities_record_are_shown()
    test_the_isa_level_key_is_the_one_a_submit_records()
    test_mounts_and_host_ports_are_shown_in_explicit_form()
    test_a_job_with_no_image_shows_an_empty_image()
    test_the_layered_rootfs_capability_is_not_shown()
    test_a_provider_source_is_shown_as_recorded_and_its_capability_is_not()
    test_the_runtime_and_vm_of_a_vm_job_are_shown()
    test_the_spec_echoes_the_retry_policy_in_seconds()
    test_a_callback_shows_its_url_and_deadline_and_an_empty_key()
    print("test_view.mojo: PASS")
