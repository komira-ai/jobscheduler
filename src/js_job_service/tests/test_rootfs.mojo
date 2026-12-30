# =============================================================================
# test_rootfs.mojo: the checks of a job's layers, mounts and host ports
# (js_job_service.rootfs), called directly: the bound of each rule at both
# sides, the fault each refusal names, and the explicit form each default is
# stored in.
#
# The port of crates/js-lease-server/src/job_api/rootfs_tests.rs. The provider
# cases are in test_rootfs_provider.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import DeclaredPort
from js_jobs._wire_eq import host_port_eq, job_mount_eq, layer_eq
from js_proto.job import HostPort as HostPortMsg
from js_proto.job import Layer as LayerMsg
from js_proto.job import Mount as MountMsg
from js_proto.job import MountMode as MountModeMsg
from js_proto.job import MountPropagation as MountPropagationMsg
from js_proto.job import PortProtocol as PortProtocolMsg
from js_wire import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
)

from js_job_service.rootfs import host_ports, layers, mounts, needs_container
from js_job_service.validate_fault import Fault
from js_job_service.validate_rig import (
    host_layer,
    image_layer,
    mount_at,
    no_source_layer,
    port_msg,
    repeat,
)


def path_of(length: Int) -> String:
    """An absolute path of exactly `length` bytes."""
    return String("/", repeat("a", length - 1))


def layers_fault(given: List[LayerMsg]) raises -> Fault:
    try:
        _ = layers(given)
    except e:
        return e^
    raise Error("the layers are taken")


def mounts_fault(given: List[MountMsg]) raises -> Fault:
    try:
        _ = mounts(given)
    except e:
        return e^
    raise Error("the mounts are taken")


def ports_fault(given: List[HostPortMsg]) raises -> Fault:
    try:
        _ = host_ports(given, List[DeclaredPort]())
    except e:
        return e^
    raise Error("the host ports are taken")


def _mount_with(host_path: String) -> MountMsg:
    var mount = mount_at("/data")
    mount.host_path = Optional[String](host_path.copy())
    return mount^


def test_sixteen_layers_are_taken_and_seventeen_refused() raises:
    var pinned = String("team/app:v1@sha256:", repeat("b", 64))
    var sixteen = List[LayerMsg]()
    for at in range(16):
        if at % 2 == 0:
            sixteen.append(host_layer(String("/layer/", at)))
        else:
            sixteen.append(image_layer(pinned))
    var taken = layers(sixteen)
    assert_equal(len(taken), 16)
    assert_true(layer_eq(taken[0], Layer.from_host_path("/layer/0")))
    assert_true(layer_eq(taken[1], Layer.from_image(pinned)))
    sixteen.append(host_layer("/layer/16"))
    assert_equal(layers_fault(sixteen), Fault.field("spec.layers"))
    assert_equal(len(layers(List[LayerMsg]())), 0)


def test_a_layer_without_a_source_is_refused_at_its_index() raises:
    assert_equal(
        layers_fault([host_layer("/a"), no_source_layer()]),
        Fault.no_source("layers", 1),
    )
    assert_equal(
        layers_fault([no_source_layer(), host_layer("relative")]),
        Fault.no_source("layers", 0),
    )


def test_a_layer_whose_source_case_names_no_value_is_a_layer_without_a_source() raises:
    # The oneof says `host_path` but holds nothing: a source this server does
    # not know, as one a later release added.
    var odd = LayerMsg(1, None, None, None)
    assert_equal(layers_fault([odd^]), Fault.no_source("layers", 0))
    var later = LayerMsg(9, None, None, None)
    assert_equal(layers_fault([later^]), Fault.no_source("layers", 0))


def test_a_layer_host_path_is_absolute_and_in_normal_form() raises:
    var good: List[String] = ["/a", "/a/b", "/a:b,c", path_of(4096)]
    for path in good:
        var taken = layers([host_layer(path)])
        assert_equal(len(taken), 1)
        assert_true(layer_eq(taken[0], Layer.from_host_path(path)))
    var bad: List[String] = [
        "",
        "a",
        "a/b",
        "/",
        "/a/",
        "//a",
        "/a//b",
        "/a/./b",
        "/.",
        "/a/..",
        "/../a",
        String("/a", chr(0), "b"),
        path_of(4097),
    ]
    for path in bad:
        assert_equal(
            layers_fault([host_layer("/ok"), host_layer(path)]),
            Fault.entry("layers", 1, "hostPath"),
        )


def test_a_layer_image_must_be_pinned_by_digest() raises:
    var pinned = String("registry.example/app@sha256:", repeat("c", 64))
    var taken = layers([image_layer(pinned)])
    assert_true(layer_eq(taken[0], Layer.from_image(pinned)))
    var bad: List[String] = [
        "registry.example/app:latest",
        "",
        "registry.example/app@sha256:abc",
    ]
    for image in bad:
        assert_equal(
            layers_fault([image_layer(image)]), Fault.entry("layers", 0, "image")
        )


def test_sixty_four_mounts_are_taken_and_sixty_five_refused() raises:
    var sixty_four = List[MountMsg]()
    for at in range(64):
        sixty_four.append(mount_at(String("/m", at)))
    assert_equal(len(mounts(sixty_four)), 64)
    sixty_four.append(mount_at("/m64"))
    assert_equal(mounts_fault(sixty_four), Fault.field("spec.mounts"))
    assert_equal(len(mounts(List[MountMsg]())), 0)


def test_a_mount_needs_a_source_and_a_host_path_in_normal_form() raises:
    var none = mount_at("/data")
    none._oneof0_case = 0
    none.host_path = None
    assert_equal(
        mounts_fault([mount_at("/ok"), none^]), Fault.no_source("mounts", 1)
    )
    var good: List[String] = ["/a", "/a/b", path_of(4096)]
    for path in good:
        var taken = mounts([_mount_with(path)])
        assert_true(
            job_mount_eq(
                taken[0],
                JobMount(
                    source=MountSource.from_host_path(path),
                    target="/data",
                    mode=MountMode.ReadOnly,
                    sub_path=None,
                    no_exec=False,
                    propagation=Propagation.Private,
                ),
            )
        )
    var bad: List[String] = [
        "",
        "a",
        "/",
        "/a/",
        "//a",
        "/a/./b",
        "/a/../b",
        String("/a", chr(0), "b"),
        path_of(4097),
    ]
    for path in bad:
        assert_equal(
            mounts_fault([_mount_with(path)]),
            Fault.entry("mounts", 0, "hostPath"),
        )


def test_a_target_is_taken_at_4096_bytes_and_below_another_mount() raises:
    var good: List[String] = [
        "/a",
        "/data/deep/er",
        "/tmpfiles",
        "/running",
        "/var/tmpx",
        "/var",
        "/runx/js-files",
        path_of(4096),
    ]
    for target in good:
        assert_equal(mounts([mount_at(target)])[0].target, target)
    var both = mounts([mount_at("/data"), mount_at("/data/below")])
    assert_equal(both[0].target, "/data")
    assert_equal(both[1].target, "/data/below")


def test_a_bad_target_is_refused_naming_target() raises:
    var bad: List[String] = [
        path_of(4097),
        "/",
        "",
        "data",
        "/a/../b",
        "/..",
        "/a/./b",
        "/a//b",
        "/a/",
        "//a",
        "/é",
        "/a:b",
        "/a,b",
        "/a\\b",
        String("/a", chr(0), "b"),
    ]
    for target in bad:
        assert_equal(
            mounts_fault([mount_at("/ok"), mount_at(target)]),
            Fault.entry("mounts", 1, "target"),
        )


def test_a_target_in_a_runtime_place_is_refused() raises:
    # The nine places the runtime keeps, which `js_types.path` holds in a
    # private list (its length is `RUNTIME_PLACES_LEN`): each, in either case,
    # and any path below one, is refused naming `target`.
    var places: List[String] = [
        "/proc",
        "/dev",
        "/sys",
        "/run/js-files",
        "/scratch",
        "/root",
        "/tmp",
        "/var/tmp",
        "/run",
    ]
    for place in places:
        var targets: List[String] = [
            place,
            String(place, "/below"),
            String(place.upper()),
        ]
        for target in targets:
            assert_equal(
                mounts_fault([mount_at(target)]),
                Fault.entry("mounts", 0, "target"),
            )


def test_two_targets_equal_in_lower_case_are_refused_at_the_second() raises:
    assert_equal(
        mounts_fault([mount_at("/Data"), mount_at("/other"), mount_at("/dAtA")]),
        Fault.entry("mounts", 2, "target"),
    )
    assert_equal(
        mounts_fault([mount_at("/data"), mount_at("/data")]),
        Fault.entry("mounts", 1, "target"),
    )


def test_a_mode_is_stored_explicitly_and_an_unknown_one_refused() raises:
    var given = [
        MountModeMsg.MOUNT_MODE_UNSPECIFIED,
        MountModeMsg.MOUNT_MODE_READ_ONLY,
        MountModeMsg.MOUNT_MODE_READ_WRITE,
        MountModeMsg.MOUNT_MODE_COPY_ON_WRITE,
    ]
    var stored = [
        MountMode.ReadOnly,
        MountMode.ReadOnly,
        MountMode.ReadWrite,
        MountMode.CopyOnWrite,
    ]
    for i in range(4):
        var mount = mount_at("/data")
        mount.mode = MountModeMsg(given[i])
        assert_true(mounts([mount^])[0].mode == stored[i])
    var unknown = mount_at("/data")
    unknown.mode = MountModeMsg(9)
    assert_equal(mounts_fault([unknown^]), Fault.entry("mounts", 0, "mode"))


def _stored_sub(sub: String) raises -> Optional[String]:
    var mount = mount_at("/data")
    mount.sub_path = sub.copy()
    return mounts([mount^])[0].sub_path.copy()


def test_a_sub_path_is_relative_in_normal_form_and_empty_is_none() raises:
    assert_false(Bool(_stored_sub("")))
    var good: List[String] = ["a", "a/b", "a.b", repeat("a", 4096)]
    for sub in good:
        assert_equal(_stored_sub(sub).value(), sub)
    var bad: List[String] = [
        "/a",
        "/",
        "..",
        "a/..",
        "../a",
        ".",
        "a/./b",
        "a//b",
        "a/",
        String("a", chr(0), "b"),
        "a:b",
        repeat("a", 4097),
    ]
    for sub in bad:
        var mount = mount_at("/data")
        mount.sub_path = sub.copy()
        assert_equal(mounts_fault([mount^]), Fault.entry("mounts", 0, "subPath"))


def test_no_exec_is_kept_and_propagation_is_explicit() raises:
    for no_exec in [False, True]:
        var mount = mount_at("/data")
        mount.no_exec = no_exec
        assert_equal(mounts([mount^])[0].no_exec, no_exec)
    var given = [
        MountPropagationMsg.MOUNT_PROPAGATION_UNSPECIFIED,
        MountPropagationMsg.MOUNT_PROPAGATION_PRIVATE,
    ]
    for value in given:
        var mount = mount_at("/data")
        mount.propagation = MountPropagationMsg(value)
        assert_true(mounts([mount^])[0].propagation == Propagation.Private)
    var unknown = mount_at("/data")
    unknown.propagation = MountPropagationMsg(9)
    assert_equal(
        mounts_fault([unknown^]), Fault.entry("mounts", 0, "propagation")
    )


def test_a_mount_is_stored_whole_and_its_first_bad_field_is_named() raises:
    var full = _mount_with("/srv/data")
    full.target = "/mnt/data"
    full.mode = MountModeMsg(MountModeMsg.MOUNT_MODE_COPY_ON_WRITE)
    full.sub_path = "x/y"
    full.no_exec = True
    full.propagation = MountPropagationMsg(
        MountPropagationMsg.MOUNT_PROPAGATION_PRIVATE
    )
    var taken = mounts([full.copy()])
    assert_true(
        job_mount_eq(
            taken[0],
            JobMount(
                source=MountSource.from_host_path("/srv/data"),
                target="/mnt/data",
                mode=MountMode.CopyOnWrite,
                sub_path=Optional[String]("x/y"),
                no_exec=True,
                propagation=Propagation.Private,
            ),
        )
    )
    var all_bad = full.copy()
    all_bad.target = "bad"
    all_bad.mode = MountModeMsg(9)
    all_bad.sub_path = "/bad"
    all_bad.propagation = MountPropagationMsg(9)
    var no_target = all_bad.copy()
    assert_equal(mounts_fault([no_target^]), Fault.entry("mounts", 0, "target"))
    var no_mode = all_bad.copy()
    no_mode.target = "/ok"
    assert_equal(mounts_fault([no_mode^]), Fault.entry("mounts", 0, "mode"))
    var no_sub = all_bad.copy()
    no_sub.target = "/ok"
    no_sub.mode = MountModeMsg(1)
    assert_equal(mounts_fault([no_sub^]), Fault.entry("mounts", 0, "subPath"))
    var no_propagation = all_bad.copy()
    no_propagation.target = "/ok"
    no_propagation.mode = MountModeMsg(1)
    no_propagation.sub_path = ""
    assert_equal(
        mounts_fault([no_propagation^]), Fault.entry("mounts", 0, "propagation")
    )


def test_sixteen_host_ports_are_taken_and_seventeen_refused() raises:
    var sixteen = List[HostPortMsg]()
    for at in range(1, 17):
        sixteen.append(port_msg(UInt32(at), None))
    assert_equal(len(host_ports(sixteen, List[DeclaredPort]())), 16)
    sixteen.append(port_msg(17, None))
    assert_equal(ports_fault(sixteen), Fault.field("spec.hostPorts"))
    assert_equal(len(host_ports(List[HostPortMsg](), List[DeclaredPort]())), 0)


def test_ports_are_one_to_65535_at_both_sides() raises:
    var good: List[UInt32] = [1, 65_535]
    for port in good:
        var taken = host_ports(
            [port_msg(port, Optional[UInt32](port))], List[DeclaredPort]()
        )
        assert_true(
            host_port_eq(
                taken[0],
                HostPort(
                    host_port=UInt16(port),
                    container_port=Optional[UInt16](UInt16(port)),
                    protocol=PortProtocol.Tcp,
                ),
            )
        )
    var bad: List[UInt32] = [0, 65_536, UInt32.MAX]
    for port in bad:
        assert_equal(
            ports_fault([port_msg(port, None)]),
            Fault.entry("hostPorts", 0, "hostPort"),
        )
        assert_equal(
            ports_fault([port_msg(8080, Optional[UInt32](port))]),
            Fault.entry("hostPorts", 0, "containerPort"),
        )


def test_a_job_port_is_explicit_and_not_taken_twice() raises:
    var none = List[DeclaredPort]()
    var taken = host_ports(
        [port_msg(8080, None), port_msg(9090, Optional[UInt32](80))], none
    )
    assert_equal(taken[0].host_port, 8080)
    assert_equal(taken[0].container_port.value(), 8080)
    assert_equal(taken[1].host_port, 9090)
    assert_equal(taken[1].container_port.value(), 80)
    var second = Fault.entry("hostPorts", 1, "containerPort")
    assert_equal(
        ports_fault(
            [port_msg(1, Optional[UInt32](80)), port_msg(2, Optional[UInt32](80))]
        ),
        second,
    )
    assert_equal(
        ports_fault([port_msg(1, Optional[UInt32](80)), port_msg(80, None)]),
        second,
    )
    assert_equal(
        ports_fault([port_msg(80, None), port_msg(1, Optional[UInt32](80))]),
        second,
    )
    var same_host = host_ports(
        [port_msg(5, Optional[UInt32](80)), port_msg(5, Optional[UInt32](81))],
        none,
    )
    assert_equal(len(same_host), 2)


def test_a_job_port_may_not_be_a_declared_containers_port() raises:
    var forwards: List[DeclaredPort] = [DeclaredPort(8080, 80)]
    var explicit: Optional[Fault] = None
    try:
        _ = host_ports([port_msg(1, Optional[UInt32](80))], forwards)
    except e:
        explicit = Optional[Fault](e^)
    assert_equal(explicit.value(), Fault.entry("hostPorts", 0, "containerPort"))
    var absent: Optional[Fault] = None
    try:
        _ = host_ports(
            [port_msg(2, Optional[UInt32](81)), port_msg(80, None)], forwards
        )
    except e:
        absent = Optional[Fault](e^)
    assert_equal(absent.value(), Fault.entry("hostPorts", 1, "containerPort"))
    var taken = host_ports([port_msg(8080, Optional[UInt32](81))], forwards)
    assert_equal(taken[0].container_port.value(), 81)


def test_a_protocol_is_explicit_and_an_unknown_one_refused() raises:
    var given = [
        PortProtocolMsg.PORT_PROTOCOL_UNSPECIFIED,
        PortProtocolMsg.PORT_PROTOCOL_TCP,
    ]
    for value in given:
        var port = port_msg(80, None)
        port.protocol = PortProtocolMsg(value)
        var taken = host_ports([port^], List[DeclaredPort]())
        assert_true(taken[0].protocol == PortProtocol.Tcp)
    var unknown = port_msg(80, None)
    unknown.protocol = PortProtocolMsg(9)
    assert_equal(
        ports_fault([unknown^]), Fault.entry("hostPorts", 0, "protocol")
    )
    var unknown_port = port_msg(80, Optional[UInt32](0))
    unknown_port.protocol = PortProtocolMsg(9)
    assert_equal(
        ports_fault([unknown_port^]), Fault.entry("hostPorts", 0, "containerPort")
    )
    var unknown_host = port_msg(0, Optional[UInt32](0))
    unknown_host.protocol = PortProtocolMsg(9)
    assert_equal(
        ports_fault([unknown_host^]), Fault.entry("hostPorts", 0, "hostPort")
    )


def test_layers_and_a_remapped_port_need_a_container() raises:
    var layer: List[Layer] = [Layer.from_host_path("/l")]
    var none_layers = List[Layer]()
    var remapped: List[HostPort] = [
        HostPort(1, Optional[UInt16](2), PortProtocol.Tcp)
    ]
    var mixed: List[HostPort] = [
        HostPort(1, Optional[UInt16](2), PortProtocol.Tcp),
        HostPort(3, None, PortProtocol.Tcp),
    ]
    var same: List[HostPort] = [HostPort(1, Optional[UInt16](1), PortProtocol.Tcp)]
    var absent: List[HostPort] = [HostPort(1, None, PortProtocol.Tcp)]
    var no_ports = List[HostPort]()
    assert_true(needs_container(layer, no_ports))
    assert_true(needs_container(none_layers, remapped))
    assert_true(needs_container(layer, mixed))
    assert_false(needs_container(none_layers, same))
    assert_false(needs_container(none_layers, absent))
    assert_false(needs_container(none_layers, no_ports))


def main() raises:
    test_sixteen_layers_are_taken_and_seventeen_refused()
    test_a_layer_without_a_source_is_refused_at_its_index()
    test_a_layer_whose_source_case_names_no_value_is_a_layer_without_a_source()
    test_a_layer_host_path_is_absolute_and_in_normal_form()
    test_a_layer_image_must_be_pinned_by_digest()
    test_sixty_four_mounts_are_taken_and_sixty_five_refused()
    test_a_mount_needs_a_source_and_a_host_path_in_normal_form()
    test_a_target_is_taken_at_4096_bytes_and_below_another_mount()
    test_a_bad_target_is_refused_naming_target()
    test_a_target_in_a_runtime_place_is_refused()
    test_two_targets_equal_in_lower_case_are_refused_at_the_second()
    test_a_mode_is_stored_explicitly_and_an_unknown_one_refused()
    test_a_sub_path_is_relative_in_normal_form_and_empty_is_none()
    test_no_exec_is_kept_and_propagation_is_explicit()
    test_a_mount_is_stored_whole_and_its_first_bad_field_is_named()
    test_sixteen_host_ports_are_taken_and_seventeen_refused()
    test_ports_are_one_to_65535_at_both_sides()
    test_a_job_port_is_explicit_and_not_taken_twice()
    test_a_job_port_may_not_be_a_declared_containers_port()
    test_a_protocol_is_explicit_and_an_unknown_one_refused()
    test_layers_and_a_remapped_port_need_a_container()
    print("test_rootfs: PASS")
