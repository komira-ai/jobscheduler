# =============================================================================
# test_validate_rootfs.mojo: what the checks of a submitted job make of its
# layers, mounts and host ports, and of the FUSE device, the open files and the
# whole host (js_job_service.validate).
#
# The port of the second half of crates/js-lease-server/src/job_api/
# validate_tests.rs (from `an_empty_image_needs_layers`), and of
# validate_fuse_tests.rs, validate_open_files_tests.rs and
# validate_whole_tests.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Isolation, Needs
from js_jobs._wire_eq import host_port_eq, job_mount_eq, layer_eq, mount_source_eq
from js_proto.job import Constraints as ConstraintsMsg
from js_proto.job import ExecMode as ExecModeMsg
from js_proto.job import Isolation as IsolationMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import MountMode as MountModeMsg
from js_proto.job import MountPropagation as MountPropagationMsg
from js_proto.job import Needs as NeedsMsg
from js_types import ExecMode, MAX_OPEN_FILES, MIN_OPEN_FILES, Resources
from js_wire import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
)

from js_job_service.validate import Fault
from js_job_service.validate_host import default_constraints, default_needs
from js_job_service.validate_rig import (
    caps_text,
    constraints_spec,
    fault,
    host_layer,
    host_layers,
    image,
    image_layer,
    mount_at,
    one_host_port,
    one_mount,
    port_msg,
    provider_layer,
    provider_mount,
    valid,
    wire,
)

comptime LAYERED = "layered-rootfs=true"


def _isolated(host: Bool) -> ConstraintsMsg:
    var constraints = default_constraints()
    if host:
        constraints.isolation = IsolationMsg(IsolationMsg.ISOLATION_HOST)
    return constraints^


def _whole() -> NeedsMsg:
    var whole = default_needs()
    whole.whole_host = True
    return whole^


def _rootfs_change(which: Int, mut spec: JobSpecMsg):
    """The change number `which` makes: layers, mounts or a host port at its
    own number."""
    if which == 0:
        spec.layers = host_layers(1)
    elif which == 1:
        spec.mounts = one_mount()
    else:
        spec.host_ports = one_host_port(80, None)


def test_an_empty_image_needs_layers() raises:
    # An empty image is refused naming `spec.image` when the job has no layers
    # (mounts and host ports alone do not stand in), and accepted, recorded as
    # no image, when it has some.
    var plain = wire("job-1")
    plain.image = ""
    assert_equal(fault(plain), Fault.field("spec.image"))
    var mounted = wire("job-1")
    mounted.image = ""
    mounted.mounts = one_mount()
    assert_equal(fault(mounted), Fault.field("spec.image"))
    var ported = wire("job-1")
    ported.image = ""
    ported.host_ports = one_host_port(80, None)
    assert_equal(fault(ported), Fault.field("spec.image"))
    var layered = wire("job-1")
    layered.image = ""
    layered.command = "/bin/run"
    layered.layers = host_layers(1)
    var got = valid(layered)
    assert_false(Bool(got.spec.image))
    assert_equal(len(got.spec.layers), 1)


def test_an_imageless_job_needs_an_absolute_command() raises:
    var commands: List[String] = ["run", "", "./run", "/bin/../run", "/bin/"]
    for command in commands:
        var spec = wire("job-1")
        spec.image = ""
        spec.layers = host_layers(1)
        spec.command = command.copy()
        assert_equal(fault(spec), Fault.field("spec.command"))
    var accepted = wire("job-1")
    accepted.image = ""
    accepted.layers = host_layers(1)
    accepted.command = "/bin/run"
    var got = valid(accepted)
    assert_equal(len(got.spec.command), 1)
    assert_equal(got.spec.command[0], "/bin/run")
    var with_image = wire("job-1")
    with_image.layers = host_layers(1)
    with_image.command = "run"
    assert_equal(valid(with_image).spec.command[0], "run")


def test_host_isolation_is_refused_with_any_rootfs_field() raises:
    for which in range(3):
        var spec = wire("job-1")
        _rootfs_change(which, spec)
        spec.constraints = Optional[ConstraintsMsg](_isolated(True))
        assert_equal(fault(spec), Fault.field("spec.constraints.isolation"))
    var plain = valid(constraints_spec(_isolated(True)))
    assert_true(plain.spec.constraints.isolation == Isolation.Host)


def _sandbox() -> ConstraintsMsg:
    var constraints = default_constraints()
    constraints.exec = ExecModeMsg(ExecModeMsg.EXEC_MODE_SANDBOX_EXEC)
    return constraints^


def test_sandbox_exec_is_refused_for_layers_and_a_remapped_port() raises:
    var layers = wire("job-1")
    layers.layers = host_layers(1)
    layers.constraints = Optional[ConstraintsMsg](_sandbox())
    assert_equal(fault(layers), Fault.field("spec.constraints.exec"))
    var remapped = wire("job-1")
    remapped.host_ports = one_host_port(80, Optional[UInt32](8080))
    remapped.constraints = Optional[ConstraintsMsg](_sandbox())
    assert_equal(fault(remapped), Fault.field("spec.constraints.exec"))
    var second = wire("job-1")
    second.host_ports = [port_msg(80, None), port_msg(81, Optional[UInt32](82))]
    second.constraints = Optional[ConstraintsMsg](_sandbox())
    assert_equal(fault(second), Fault.field("spec.constraints.exec"))
    # Accepted: a host port at its own number (given or absent), mounts alone.
    var own = wire("job-1")
    own.host_ports = one_host_port(80, Optional[UInt32](80))
    var absent = wire("job-1")
    absent.host_ports = one_host_port(80, None)
    var mounts = wire("job-1")
    mounts.mounts = one_mount()
    var accepted = [own^, absent^, mounts^]
    for i in range(len(accepted)):
        var spec = accepted[i].copy()
        spec.constraints = Optional[ConstraintsMsg](_sandbox())
        var got = valid(spec)
        assert_true(got.spec.constraints.exec.value() == ExecMode.SandboxExec)
        assert_true(got.wanted.exec.value() == ExecMode.SandboxExec)


def test_exec_is_container_when_the_job_needs_one() raises:
    var layers = wire("job-1")
    layers.layers = host_layers(2)
    var remapped = wire("job-1")
    remapped.host_ports = one_host_port(80, Optional[UInt32](8080))
    var mounted = wire("job-1")
    mounted.mounts = one_mount()
    var explicit = default_constraints()
    explicit.exec = ExecModeMsg(ExecModeMsg.EXEC_MODE_CONTAINER)
    mounted.constraints = Optional[ConstraintsMsg](explicit^)
    var container = [layers^, remapped^, mounted^]
    for spec in container:
        var got = valid(spec)
        assert_true(got.spec.constraints.exec.value() == ExecMode.Container)
        assert_true(got.wanted.exec.value() == ExecMode.Container)
    var unset_mounts = wire("job-1")
    unset_mounts.mounts = one_mount()
    var unset_port = wire("job-1")
    unset_port.host_ports = one_host_port(80, None)
    var unset_same = wire("job-1")
    unset_same.host_ports = one_host_port(80, Optional[UInt32](80))
    var unset = [unset_mounts^, unset_port^, unset_same^]
    for spec in unset:
        var got = valid(spec)
        assert_false(Bool(got.spec.constraints.exec))
        assert_false(Bool(got.wanted.exec))


def test_each_rootfs_field_alone_asks_for_the_layered_rootfs_capability() raises:
    for which in range(3):
        var spec = wire("job-1")
        _rootfs_change(which, spec)
        var got = valid(spec)
        assert_equal(caps_text(got), LAYERED)
        assert_true(got.wanted.layered_rootfs)
    var none = valid(wire("job-1"))
    assert_equal(caps_text(none), "")
    assert_false(none.wanted.layered_rootfs)


def test_a_job_with_layers_mounts_and_host_ports_becomes_the_explicit_record() raises:
    var spec = wire("job-1")
    spec.image = ""
    spec.command = "/bin/run"
    spec.layers = [host_layer("/base"), image_layer(image())]
    var out = mount_at("/mnt/out")
    out.host_path = Optional[String]("/out")
    out.mode = MountModeMsg(MountModeMsg.MOUNT_MODE_READ_WRITE)
    out.sub_path = "results"
    out.no_exec = True
    out.propagation = MountPropagationMsg(
        MountPropagationMsg.MOUNT_PROPAGATION_PRIVATE
    )
    var data = mount_at("/in")
    data.host_path = Optional[String]("/data")
    spec.mounts = [data^, out^]
    spec.host_ports = one_host_port(5432, None)
    var got = valid(spec)
    assert_false(Bool(got.spec.image))
    assert_equal(len(got.spec.layers), 2)
    assert_true(layer_eq(got.spec.layers[0], Layer.from_host_path("/base")))
    assert_true(layer_eq(got.spec.layers[1], Layer.from_image(image())))
    assert_equal(len(got.spec.mounts), 2)
    assert_true(
        job_mount_eq(
            got.spec.mounts[0],
            JobMount(
                source=MountSource.from_host_path("/data"),
                target="/in",
                mode=MountMode.ReadOnly,
                sub_path=None,
                no_exec=False,
                propagation=Propagation.Private,
            ),
        )
    )
    assert_true(
        job_mount_eq(
            got.spec.mounts[1],
            JobMount(
                source=MountSource.from_host_path("/out"),
                target="/mnt/out",
                mode=MountMode.ReadWrite,
                sub_path=Optional[String]("results"),
                no_exec=True,
                propagation=Propagation.Private,
            ),
        )
    )
    assert_equal(len(got.spec.host_ports), 1)
    assert_true(
        host_port_eq(
            got.spec.host_ports[0],
            HostPort(
                host_port=5432,
                container_port=Optional[UInt16](5432),
                protocol=PortProtocol.Tcp,
            ),
        )
    )
    assert_true(got.spec.constraints.exec.value() == ExecMode.Container)
    assert_equal(caps_text(got), LAYERED)
    assert_true(got.wanted.layered_rootfs)


def test_a_job_naming_providers_records_a_capability_for_each_distinct_one() raises:
    var spec = wire("job-1")
    spec.layers = [
        provider_layer("tierstore", "trees/a"),
        provider_layer("tierstore", "trees/b"),
    ]
    spec.mounts = [
        provider_mount("cache", "inputs", "/cache"),
        provider_mount("tierstore", "trees/c", "/more"),
    ]
    var got = valid(spec)
    assert_equal(
        caps_text(got),
        "layered-rootfs=true;mount-provider.cache=true;mount-provider.tierstore=true",
    )
    assert_equal(len(got.wanted.mount_providers), 2)
    assert_equal(got.wanted.mount_providers[0], "cache")
    assert_equal(got.wanted.mount_providers[1], "tierstore")
    assert_true(got.wanted.layered_rootfs)
    assert_true(
        layer_eq(got.spec.layers[0], Layer.from_provider("tierstore", "trees/a"))
    )
    assert_true(
        layer_eq(got.spec.layers[1], Layer.from_provider("tierstore", "trees/b"))
    )
    assert_true(
        mount_source_eq(
            got.spec.mounts[0].source,
            MountSource.from_provider("cache", "inputs"),
        )
    )
    assert_true(got.spec.constraints.exec.value() == ExecMode.Container)
    var hosted = wire("job-1")
    hosted.mounts = one_mount()
    var hosted_got = valid(hosted)
    assert_equal(caps_text(hosted_got), LAYERED)
    assert_equal(len(hosted_got.wanted.mount_providers), 0)
    assert_equal(len(valid(wire("job-1")).wanted.mount_providers), 0)


def test_a_provider_source_is_held_to_the_rules_of_any_rootfs_field() raises:
    var alone = wire("job-1")
    alone.mounts = [provider_mount("tierstore", "k", "/in")]
    var got = valid(alone)
    assert_equal(got.wanted.mount_providers[0], "tierstore")
    assert_false(Bool(got.spec.constraints.exec))
    for which in range(2):
        var spec = wire("job-1")
        if which == 0:
            spec.layers = [provider_layer("tierstore", "k")]
        else:
            spec.mounts = [provider_mount("tierstore", "k", "/in")]
        var wholly = spec.copy()
        wholly.needs = Optional[NeedsMsg](_whole())
        var whole = valid(wholly)
        assert_true(whole.spec.needs == Needs.whole_host())
        assert_equal(whole.wanted.mount_providers[0], "tierstore")
        var hosted = spec.copy()
        hosted.constraints = Optional[ConstraintsMsg](_isolated(True))
        assert_equal(fault(hosted), Fault.field("spec.constraints.isolation"))


# ---- validate_whole_tests.rs ----


def test_a_whole_host_job_takes_layers_and_mounts_and_no_host_port() raises:
    var layered = wire("job-1")
    layered.layers = host_layers(1)
    layered.needs = Optional[NeedsMsg](_whole())
    var got = valid(layered)
    assert_true(got.spec.needs == Needs.whole_host())
    assert_true(got.spec.constraints.exec.value() == ExecMode.Container)
    assert_equal(caps_text(got), LAYERED)
    assert_true(got.wanted.layered_rootfs)
    var mounted = wire("job-1")
    mounted.mounts = one_mount()
    mounted.needs = Optional[NeedsMsg](_whole())
    var mounted_got = valid(mounted)
    assert_true(mounted_got.spec.needs == Needs.whole_host())
    assert_false(Bool(mounted_got.spec.constraints.exec))
    assert_equal(caps_text(mounted_got), LAYERED)
    var ported = wire("job-1")
    ported.host_ports = one_host_port(80, None)
    ported.needs = Optional[NeedsMsg](_whole())
    assert_equal(fault(ported), Fault.field("spec.needs"))
    var plain = wire("job-1")
    plain.needs = Optional[NeedsMsg](_whole())
    var plain_got = valid(plain)
    assert_true(plain_got.spec.needs == Needs.whole_host())
    assert_equal(caps_text(plain_got), "")


def test_a_mac_whole_host_job_with_a_provider_tree_and_a_results_mount_stays_native() raises:
    var spec = wire("job-1")
    var results = mount_at("/work/out")
    results.mode = MountModeMsg(MountModeMsg.MOUNT_MODE_READ_WRITE)
    spec.mounts = [provider_mount("tierstore", "k", "/work/tree"), results^]
    spec.needs = Optional[NeedsMsg](_whole())
    var constraints = default_constraints()
    constraints.os = "macos"
    spec.constraints = Optional[ConstraintsMsg](constraints^)
    var got = valid(spec)
    assert_true(got.spec.needs == Needs.whole_host())
    assert_false(Bool(got.spec.constraints.exec))
    assert_equal(got.wanted.mount_providers[0], "tierstore")
    assert_equal(
        caps_text(got),
        "layered-rootfs=true;mount-provider.tierstore=true",
    )


# ---- validate_fuse_tests.rs ----


def _fuse(os: String, exec: Int, host: Bool, asked: Bool) -> ConstraintsMsg:
    var constraints = default_constraints()
    constraints.os = os.copy()
    constraints.exec = ExecModeMsg(exec)
    if host:
        constraints.isolation = IsolationMsg(IsolationMsg.ISOLATION_HOST)
    constraints.fuse_device = asked
    return constraints^


def test_fuse_device_is_recorded_as_its_capability_and_false_records_nothing() raises:
    var unspecified = ExecModeMsg.EXEC_MODE_UNSPECIFIED
    var got = valid(constraints_spec(_fuse("linux", unspecified, False, True)))
    assert_equal(caps_text(got), "fuse-device=true")
    assert_true(got.spec.constraints.isolation == Isolation.Contained)
    assert_false(Bool(got.spec.constraints.exec))
    assert_false(Bool(got.wanted.exec))
    var plain = valid(constraints_spec(_fuse("linux", unspecified, False, False)))
    assert_equal(caps_text(plain), "")
    var given_container = valid(
        constraints_spec(
            _fuse("macos", ExecModeMsg.EXEC_MODE_CONTAINER, False, True)
        )
    )
    assert_equal(caps_text(given_container), "fuse-device=true")


def test_fuse_device_is_refused_on_the_host_and_for_a_native_job() raises:
    var unspecified = ExecModeMsg.EXEC_MODE_UNSPECIFIED
    # On the host, by sandbox-exec, and by a macOS job that names no mode.
    var asked: List[ConstraintsMsg] = [
        _fuse("", unspecified, True, True),
        _fuse("", ExecModeMsg.EXEC_MODE_SANDBOX_EXEC, False, True),
        _fuse("macos", unspecified, False, True),
    ]
    var without: List[ConstraintsMsg] = [
        _fuse("", unspecified, True, False),
        _fuse("", ExecModeMsg.EXEC_MODE_SANDBOX_EXEC, False, False),
        _fuse("macos", unspecified, False, False),
    ]
    for i in range(3):
        assert_equal(
            fault(constraints_spec(asked[i])),
            Fault.field("spec.constraints.fuseDevice"),
        )
        assert_false(
            caps_text(valid(constraints_spec(without[i]))).find("fuse-device").or_else(-1) >= 0
        )


# ---- validate_open_files_tests.rs ----


def _asking(open_files: Optional[UInt64]) -> JobSpecMsg:
    var needs = default_needs()
    needs.open_files = open_files.copy()
    var spec = wire("job-1")
    spec.needs = Optional[NeedsMsg](needs^)
    return spec^


def test_an_ask_for_open_files_is_recorded_as_given() raises:
    var counts: List[UInt64] = [MIN_OPEN_FILES, 16_384, MAX_OPEN_FILES]
    for files in counts:
        var kept = valid(_asking(Optional[UInt64](files)))
        var asked = Resources.new(0, 0, 0, None).with_open_files(files)
        assert_true(kept.spec.needs == Needs.shape(asked^))
    var none = valid(_asking(None))
    assert_true(none.spec.needs == Needs.shape(Resources.default()))


def test_an_ask_outside_its_range_or_beside_a_whole_host_is_refused() raises:
    var counts: List[UInt64] = [
        0,
        1,
        MIN_OPEN_FILES - 1,
        MAX_OPEN_FILES + 1,
        UInt64.MAX,
    ]
    for files in counts:
        assert_equal(
            fault(_asking(Optional[UInt64](files))),
            Fault.field("spec.needs.openFiles"),
        )
    var spec = wire("job-1")
    var whole = _whole()
    whole.open_files = Optional[UInt64](16_384)
    spec.needs = Optional[NeedsMsg](whole^)
    assert_equal(fault(spec), Fault.field("spec.needs"))


def main() raises:
    test_an_empty_image_needs_layers()
    test_an_imageless_job_needs_an_absolute_command()
    test_host_isolation_is_refused_with_any_rootfs_field()
    test_sandbox_exec_is_refused_for_layers_and_a_remapped_port()
    test_exec_is_container_when_the_job_needs_one()
    test_each_rootfs_field_alone_asks_for_the_layered_rootfs_capability()
    test_a_job_with_layers_mounts_and_host_ports_becomes_the_explicit_record()
    test_a_job_naming_providers_records_a_capability_for_each_distinct_one()
    test_a_provider_source_is_held_to_the_rules_of_any_rootfs_field()
    test_a_whole_host_job_takes_layers_and_mounts_and_no_host_port()
    test_a_mac_whole_host_job_with_a_provider_tree_and_a_results_mount_stays_native()
    test_fuse_device_is_recorded_as_its_capability_and_false_records_nothing()
    test_fuse_device_is_refused_on_the_host_and_for_a_native_job()
    test_an_ask_for_open_files_is_recorded_as_given()
    test_an_ask_outside_its_range_or_beside_a_whole_host_is_refused()
    print("test_validate_rootfs: PASS")
