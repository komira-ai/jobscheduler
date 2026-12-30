# =============================================================================
# test_validate.mojo: the checks of a submitted job (js_job_service.validate),
# called directly: what a valid job becomes, and the field each fault names,
# first fault first.
#
# The port of crates/js-lease-server/src/job_api/validate_tests.rs, the part
# before the rootfs cases (those are in test_validate_rootfs.mojo, the VM's in
# test_validate_vm.mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    Constraints,
    DeclaredPort,
    Isolation,
    JobFiles,
    JobId,
    JobSpec,
    Needs,
    NetworkPolicy,
)
from js_jobs._ordered import OrderedMap
from js_proto.job import Accelerator as AcceleratorMsg
from js_proto.job import Constraints as ConstraintsMsg
from js_proto.job import ExecMode as ExecModeMsg
from js_proto.job import Isolation as IsolationMsg
from js_proto.job import JobFile as JobFileMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import Needs as NeedsMsg
from js_proto.job import NetworkLevel as NetworkLevelMsg
from js_types import (
    AcceleratorNeed,
    ExecMode,
    ImageDigestRef,
    IsaLevel,
    JobIdFault,
    JobNetwork,
    Labels,
    Requirements,
    Resources,
    TextMap,
)

from js_job_service.validate import Fault, Valid, job
from js_job_service.validate_host import default_constraints, default_needs
from js_job_service.validate_rig import (
    CEILING_NS,
    caps_text,
    checked,
    constraints_spec,
    fault,
    forward,
    image,
    repeat,
    valid,
    wire,
)
from js_callback import AddressRule


def test_a_valid_job_becomes_the_recorded_job_and_what_admission_asks() raises:
    # Every field of a job that sets all of them is recorded as given (the ISA
    # level and the accelerator among the capabilities, under the keys a lease
    # request uses; one command; the files' contents as bytes), with the
    # priority beside the job, and admission is asked for the same resources,
    # constraints, network and host ports.
    var spec = wire("job-1")
    spec.env["MODE"] = String("fast")
    spec.needs = Optional[NeedsMsg](
        NeedsMsg(
            cpu_millis=4000,
            memory_bytes=UInt64(8) << 30,
            disk_bytes=Optional[UInt64](UInt64(2) << 30),
            gpus=2,
            gpu_class=String("nvidia-a100"),
            whole_host=False,
            open_files=None,
        )
    )
    var constraints = default_constraints()
    constraints.os = "linux"
    constraints.arch = "x86_64"
    constraints.exec = ExecModeMsg(ExecModeMsg.EXEC_MODE_CONTAINER)
    constraints.isa_level = "x86-64-v3"
    constraints.os_version = "26"
    constraints.accelerator = Optional[AcceleratorMsg](
        AcceleratorMsg(
            vendor=Optional[String]("nvidia"),
            model=Optional[String]("nvidia-a100"),
            count=Optional[UInt32](2),
            memory_per_device_gib=Optional[UInt32](40),
            interconnect=Optional[String]("nvlink>=8"),
            form_factor=Optional[String]("sxm"),
        )
    )
    spec.constraints = Optional[ConstraintsMsg](constraints^)
    spec.network = NetworkLevelMsg(NetworkLevelMsg.NETWORK_LEVEL_OPEN)
    spec.ports = [forward(8080, 80)]
    spec.files = [JobFileMsg(String("upload-url"), String("secret"))]
    spec.priority = 7
    spec.labels["team"] = String("build")
    var got = valid(spec)

    var resources = Resources.new(
        4000, UInt64(8) << 30, 2, Optional[String]("nvidia-a100")
    ).with_disk_bytes(UInt64(2) << 30)
    var capabilities = OrderedMap[String, String]()
    var cap_text = TextMap()
    var cap_keys: List[String] = [
        "isa_level",
        "os_version",
        "accelerator.vendor",
        "accelerator.model",
        "accelerator.count",
        "accelerator.memory-gib",
        "accelerator.interconnect",
        "accelerator.form-factor",
    ]
    var cap_values: List[String] = [
        "x86-64-v3",
        "26",
        "nvidia",
        "nvidia-a100",
        "2",
        "40",
        "nvlink>=8",
        "sxm",
    ]
    for i in range(len(cap_keys)):
        _ = capabilities.insert(cap_keys[i].copy(), cap_values[i].copy())
        _ = cap_text.insert(cap_keys[i].copy(), cap_values[i].copy())
    var labels_in = TextMap()
    _ = labels_in.insert(String("team"), String("build"))
    var env = OrderedMap[String, String]()
    _ = env.insert(String("MODE"), String("fast"))
    var contents = OrderedMap[String, List[UInt8]]()
    _ = contents.insert(String("upload-url"), List[UInt8](String("secret").as_bytes()))
    var recorded = JobSpec(
        image=Optional[ImageDigestRef](ImageDigestRef.parse(image())),
        command=["run"],
        args=["--fast"],
        env=env^,
        needs=Needs.shape(resources.copy()),
        constraints=Constraints(
            os=Optional[String]("linux"),
            arch=Optional[String]("x86_64"),
            exec=Optional[ExecMode](ExecMode.Container),
            capabilities=capabilities^,
            isolation=Isolation.Contained,
        ),
        wall_limit_secs=600,
        network=NetworkPolicy.Open,
        ports=[DeclaredPort(8080, 80)],
        files=JobFiles.of_contents(contents^),
        labels=Labels.from_caller(labels_in),
        layers=[],
        mounts=[],
        host_ports=[],
        history_key=None,
        retry=None,
        callback=None,
        vm=None,
    )
    var accelerator = AcceleratorNeed.requested(cap_text, resources)
    assert_true(Bool(accelerator))
    var wanted = Requirements(
        resources=resources^,
        disk_bytes=Optional[UInt64](UInt64(2) << 30),
        os=Optional[String]("linux"),
        arch=Optional[String]("x86_64"),
        isa_level=Optional[IsaLevel](IsaLevel.parse("x86-64-v3")),
        os_version=Optional[UInt32](26),
        exec=Optional[ExecMode](ExecMode.Container),
        accelerator=accelerator^,
        network=JobNetwork.Open,
        host_ports=[UInt16(8080)],
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )
    var expected = Valid(
        Optional[JobId](JobId.parse("job-1")), recorded^, 7, wanted^
    )
    assert_true(got.same_as(expected))


def test_what_a_job_leaves_out_is_recorded_as_its_default() raises:
    # No id (the store mints one), no command (the image's), no needs (none),
    # no constraints (any host), an unspecified network (none), `aarch64`
    # recorded as `arm64`.
    var spec = wire("")
    spec.command = ""
    spec.args = List[String]()
    spec.needs = None
    var constraints = default_constraints()
    constraints.arch = "aarch64"
    constraints.exec = ExecModeMsg(ExecModeMsg.EXEC_MODE_SANDBOX_EXEC)
    spec.constraints = Optional[ConstraintsMsg](constraints^)
    var got = valid(spec)
    assert_false(Bool(got.id))
    assert_equal(len(got.spec.command), 0)
    assert_true(got.spec.needs == Needs.shape(Resources.default()))
    assert_equal(got.spec.constraints.arch.value(), "arm64")
    assert_true(got.spec.constraints.exec.value() == ExecMode.SandboxExec)
    assert_equal(len(got.spec.constraints.capabilities), 0)
    assert_true(got.spec.network == NetworkPolicy.Nothing)
    assert_false(Bool(got.wanted.disk_bytes))
    assert_false(Bool(got.wanted.accelerator))
    var levels = [
        NetworkLevelMsg.NETWORK_LEVEL_NONE,
        NetworkLevelMsg.NETWORK_LEVEL_ALLOW_LIST,
    ]
    var policies = [NetworkPolicy.Nothing, NetworkPolicy.AllowList]
    var reaches = [JobNetwork.None_, JobNetwork.AllowList]
    for i in range(2):
        var one = wire("job-1")
        one.network = NetworkLevelMsg(levels[i])
        var checked_one = valid(one)
        assert_true(checked_one.spec.network == policies[i])
        assert_true(checked_one.wanted.network == reaches[i])


def test_a_whole_host_job_needs_nothing_else() raises:
    var spec = wire("job-1")
    var whole = default_needs()
    whole.whole_host = True
    spec.needs = Optional[NeedsMsg](whole^)
    var got = valid(spec)
    assert_true(got.spec.needs == Needs.whole_host())
    assert_true(got.wanted.resources == Resources.default())
    var another = wire("job-1")
    var more = default_needs()
    more.whole_host = True
    more.cpu_millis = 1
    another.needs = Optional[NeedsMsg](more^)
    assert_equal(fault(another), Fault.field("spec.needs"))


def _gpus(count: UInt32, class_: String) raises -> Fault:
    var spec = wire("job-1")
    var needs = default_needs()
    needs.gpus = count
    needs.gpu_class = class_.copy()
    spec.needs = Optional[NeedsMsg](needs^)
    return fault(spec)


def _model(name: String) -> ConstraintsMsg:
    var constraints = default_constraints()
    var accelerator = AcceleratorMsg(
        vendor=None,
        model=Optional[String](name.copy()),
        count=None,
        memory_per_device_gib=None,
        interconnect=None,
        form_factor=None,
    )
    constraints.accelerator = Optional[AcceleratorMsg](accelerator^)
    return constraints^


def test_a_gpu_count_needs_a_class() raises:
    # A count takes its class from `gpu_class`, else from the accelerator's
    # model; a count with neither is refused naming `spec.needs.gpuClass`, a
    # class without a count `spec.needs.gpus`; an accelerator model of another
    # family than the class is refused naming the accelerator.
    var spec = wire("job-1")
    var needs = default_needs()
    needs.gpus = 2
    spec.needs = Optional[NeedsMsg](needs^)
    spec.constraints = Optional[ConstraintsMsg](_model("nvidia-h100"))
    var from_model = valid(spec)
    var booked = Resources.new(0, 0, 2, Optional[String]("nvidia-h100"))
    assert_true(from_model.spec.needs == Needs.shape(booked^))
    assert_equal(_gpus(1, ""), Fault.field("spec.needs.gpuClass"))
    assert_equal(_gpus(0, "nvidia-a100"), Fault.field("spec.needs.gpus"))
    var contradicted = wire("job-1")
    var one = default_needs()
    one.gpus = 1
    one.gpu_class = "nvidia-a100"
    contradicted.needs = Optional[NeedsMsg](one^)
    contradicted.constraints = Optional[ConstraintsMsg](_model("nvidia-h100"))
    assert_equal(fault(contradicted), Fault.field("spec.constraints.accelerator"))
    # A model without a count asks for no GPU, and is no class.
    var model_only = wire("job-1")
    model_only.constraints = Optional[ConstraintsMsg](_model("nvidia-h100"))
    assert_false(Bool(valid(model_only).wanted.resources.gpu_class()))


def test_the_wall_limit_is_present_positive_and_at_most_the_ceiling() raises:
    var none = wire("job-1")
    none.wall_limit_seconds = None
    assert_equal(fault(none), Fault.wall_not_positive())
    var zero = wire("job-1")
    zero.wall_limit_seconds = Optional[UInt64](0)
    assert_equal(fault(zero), Fault.wall_not_positive())
    var ceiling = CEILING_NS // 1_000_000_000
    var above = wire("job-1")
    above.wall_limit_seconds = Optional[UInt64](ceiling + 1)
    assert_equal(fault(above), Fault.wall_above_ceiling())
    var at = wire("job-1")
    at.wall_limit_seconds = Optional[UInt64](ceiling)
    assert_equal(valid(at).spec.wall_limit_secs, ceiling)
    var higher: Optional[Fault] = None
    try:
        _ = job(
            Optional[JobSpecMsg](wire("job-1")),
            UInt64(599) * 1_000_000_000,
            AddressRule.default(),
        )
    except e:
        higher = Optional[Fault](e^)
    assert_equal(higher.value(), Fault.wall_above_ceiling())
    # A ceiling that is not a whole number of seconds counts its whole seconds.
    var partial: Optional[Fault] = None
    try:
        _ = job(
            Optional[JobSpecMsg](wire("job-1")),
            UInt64(599_999_999_999),
            AddressRule.default(),
        )
    except e:
        partial = Optional[Fault](e^)
    assert_equal(partial.value(), Fault.wall_above_ceiling())


def test_the_wall_limit_of_the_two_refusals_is_answered_with_its_code() raises:
    var not_positive = Fault.wall_not_positive().status()
    assert_equal(not_positive.message, "the job has no wall limit, or one of 0")
    assert_equal(not_positive.code, UInt8(3))
    assert_equal(
        Fault.wall_above_ceiling().status().message,
        "the job's wall limit is above the service's ceiling",
    )


def _os_version(text: String) -> ConstraintsMsg:
    var constraints = default_constraints()
    constraints.os_version = text.copy()
    return constraints^


def test_a_least_os_version_is_recorded_as_its_number_and_empty_asks_for_none() raises:
    var given: List[String] = ["1", "26", "9999"]
    var asked = [UInt32(1), UInt32(26), UInt32(9999)]
    for i in range(3):
        var got = valid(constraints_spec(_os_version(given[i].copy())))
        assert_equal(
            got.spec.constraints.capabilities.get("os_version").value(),
            given[i].copy(),
        )
        assert_equal(got.wanted.os_version.value(), asked[i])
    var none = valid(constraints_spec(default_constraints()))
    assert_false(Bool(none.spec.constraints.capabilities.get("os_version")))
    assert_false(Bool(none.wanted.os_version))


def _xcode(text: String) -> ConstraintsMsg:
    var constraints = default_constraints()
    constraints.xcode = text.copy()
    return constraints^


def test_an_xcode_build_is_recorded_as_its_text_and_empty_records_nothing() raises:
    var builds: List[String] = ["16C5032a", "16E140", "15F31d", "1.2_3-4", repeat("A", 32)]
    for build in builds:
        var got = valid(constraints_spec(_xcode(build)))
        assert_equal(
            got.spec.constraints.capabilities.get("xcode").value(), build
        )
    var none = valid(constraints_spec(default_constraints()))
    assert_false(Bool(none.spec.constraints.capabilities.get("xcode")))


def test_a_malformed_xcode_build_is_refused_naming_its_field() raises:
    var builds: List[String] = ["16C5032a,16E140", ".16C", repeat("A", 33), "16C 5032a", "-16C"]
    for build in builds:
        assert_equal(
            fault(constraints_spec(_xcode(build))),
            Fault.field("spec.constraints.xcode"),
        )


def test_the_isa_level_is_recorded_as_given() raises:
    var constraints = default_constraints()
    constraints.isa_level = "armv8.2-a"
    var got = valid(constraints_spec(constraints))
    assert_equal(
        got.spec.constraints.capabilities.get("isa_level").value(), "armv8.2-a"
    )
    assert_true(Bool(got.wanted.isa_level))


def _port_fault(host: UInt32, container: UInt32) raises -> Fault:
    var spec = wire("job-1")
    spec.ports = [forward(host, container)]
    return fault(spec)


def test_each_fault_names_its_field() raises:
    # One fault per case, and the first field in the message's order is the one
    # named when two are wrong.
    var absent: Optional[Fault] = None
    try:
        _ = job(None, CEILING_NS, AddressRule.default())
    except e:
        absent = Optional[Fault](e^)
    assert_equal(absent.value(), Fault.field("spec"))
    var ids: List[String] = [repeat("a", 101), "a b", "a/b", "é"]
    var why = [
        JobIdFault.TooLong(101),
        JobIdFault.Byte(1),
        JobIdFault.Byte(1),
        JobIdFault.Byte(0),
    ]
    for i in range(4):
        assert_equal(fault(wire(ids[i].copy())), Fault.job_id(why[i]))
    var longest = repeat("a", 100)
    assert_equal(valid(wire(longest)).id.value().as_str(), longest)

    var image = wire("job-1")
    image.image = "registry.example/app:latest"
    assert_equal(fault(image), Fault.field("spec.image"))
    var os = default_constraints()
    os.os = "windows"
    assert_equal(fault(constraints_spec(os)), Fault.field("spec.constraints.os"))
    var exec = default_constraints()
    exec.exec = ExecModeMsg(9)
    assert_equal(fault(constraints_spec(exec)), Fault.field("spec.constraints.exec"))
    var isolation = default_constraints()
    isolation.isolation = IsolationMsg(9)
    assert_equal(
        fault(constraints_spec(isolation)),
        Fault.field("spec.constraints.isolation"),
    )
    var isa = default_constraints()
    isa.isa_level = "x86-64-v9"
    assert_equal(
        fault(constraints_spec(isa)), Fault.field("spec.constraints.isaLevel")
    )
    var versions: List[String] = ["26.1", "0", "026", "12345", "+26"]
    for version in versions:
        assert_equal(
            fault(constraints_spec(_os_version(version))),
            Fault.field("spec.constraints.osVersion"),
        )
    var accelerator = default_constraints()
    accelerator.accelerator = Optional[AcceleratorMsg](
        AcceleratorMsg(
            vendor=Optional[String]("NVIDIA!"),
            model=None,
            count=None,
            memory_per_device_gib=None,
            interconnect=None,
            form_factor=None,
        )
    )
    assert_equal(
        fault(constraints_spec(accelerator)),
        Fault.field("spec.constraints.accelerator"),
    )
    var network = wire("job-1")
    network.network = NetworkLevelMsg(9)
    assert_equal(fault(network), Fault.field("spec.network"))
    assert_equal(_port_fault(0, 80), Fault.port(0, "hostPort"))
    assert_equal(_port_fault(65_536, 80), Fault.port(0, "hostPort"))
    assert_equal(_port_fault(8080, 0), Fault.port(0, "containerPort"))
    var twice = wire("job-1")
    twice.ports = [forward(8080, 80), forward(8080, 81)]
    assert_equal(fault(twice), Fault.port(1, "hostPort"))
    var files = wire("job-1")
    files.files = [JobFileMsg(String("../escape"), String())]
    assert_equal(fault(files), Fault.field("spec.files"))
    var labels = wire("job-1")
    labels.labels["jobscheduler.dev/run"] = String("x")
    assert_equal(fault(labels), Fault.field("spec.labels"))
    var both = wire("a b")
    both.image = "registry.example/app:latest"
    assert_equal(fault(both), Fault.job_id(JobIdFault.Byte(1)))


def test_admission_is_asked_for_the_host_ports_in_order() raises:
    var spec = wire("job-1")
    spec.ports = [forward(9000, 90), forward(8000, 80)]
    var got = valid(spec)
    assert_equal(len(got.wanted.host_ports), 2)
    assert_equal(got.wanted.host_ports[0], 8000)
    assert_equal(got.wanted.host_ports[1], 9000)
    assert_equal(got.spec.ports[0].host, 9000)
    assert_equal(got.spec.ports[1].host, 8000)


def test_isolation_is_recorded_as_given_and_unspecified_is_contained() raises:
    var given = [
        IsolationMsg.ISOLATION_UNSPECIFIED,
        IsolationMsg.ISOLATION_CONTAINED,
        IsolationMsg.ISOLATION_HOST,
    ]
    var recorded = [Isolation.Contained, Isolation.Contained, Isolation.Host]
    for i in range(3):
        var constraints = default_constraints()
        constraints.isolation = IsolationMsg(given[i])
        var got = valid(constraints_spec(constraints))
        assert_true(got.spec.constraints.isolation == recorded[i])


def test_a_job_is_checked_only_by_its_own_spec() raises:
    # `checked` is the job against the tests' ceiling and the rule that knows no
    # cluster address: the same job checked twice is the same answer.
    var first = checked(wire("job-1"))
    var second = checked(wire("job-1"))
    assert_true(first.same_as(second))
    var other = checked(wire("job-2"))
    assert_false(first.same_as(other))
    var anonymous = checked(wire(""))
    assert_false(first.same_as(anonymous))
    assert_false(anonymous.same_as(first))


def main() raises:
    test_a_valid_job_becomes_the_recorded_job_and_what_admission_asks()
    test_what_a_job_leaves_out_is_recorded_as_its_default()
    test_a_whole_host_job_needs_nothing_else()
    test_a_gpu_count_needs_a_class()
    test_the_wall_limit_is_present_positive_and_at_most_the_ceiling()
    test_the_wall_limit_of_the_two_refusals_is_answered_with_its_code()
    test_a_least_os_version_is_recorded_as_its_number_and_empty_asks_for_none()
    test_an_xcode_build_is_recorded_as_its_text_and_empty_records_nothing()
    test_a_malformed_xcode_build_is_refused_naming_its_field()
    test_the_isa_level_is_recorded_as_given()
    test_each_fault_names_its_field()
    test_admission_is_asked_for_the_host_ports_in_order()
    test_isolation_is_recorded_as_given_and_unspecified_is_contained()
    test_a_job_is_checked_only_by_its_own_spec()
    print("test_validate: PASS")
