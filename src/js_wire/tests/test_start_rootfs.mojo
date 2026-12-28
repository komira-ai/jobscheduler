# =============================================================================
# test_start_rootfs.mojo: a job start's file system beyond its image (`layers`,
# `mounts`, `host_ports`) as `JobStartSpec` reads, writes and checks them, and
# the shared wire fixture of a start.
#
# The port of the start-level parts of crates/js-agent-wire/tests/rootfs.rs,
# and of the start in the shared fixture server/dispatch_reply.json
# (tests/golden.rs).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import JobNetwork, PortMap
from js_wire.error import Rule, ValidationError
from js_wire.limits import MAX_LAYERS, MAX_MOUNTS, MAX_PATH_LEN, MAX_PORTS
from js_wire.refusal import (
    IMAGE_DIGEST_REQUIRED,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_MOUNT,
    INVALID_PROGRAM,
)
from js_wire.rootfs import HostPort, JobMount, Layer, MountMode, MountSource, PortProtocol, Propagation
from js_wire.run import RunSpec
from js_wire.start import BookedResources, JobStartSpec
from js_wire.vocab import Isolation

comptime HEX = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _pinned(name: String) -> String:
    return name + "@sha256:" + HEX


def _words(a: String, b: String = String()) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    if b.byte_length() > 0:
        out.append(b.copy())
    return out^


def _port(host_port: UInt16, container_port: Optional[UInt16] = None) -> HostPort:
    return HostPort(host_port, container_port, PortProtocol.Tcp)


def _ports(numbers: List[UInt16]) -> List[HostPort]:
    var out = List[HostPort]()
    for n in numbers:
        out.append(_port(n))
    return out^


def _mount(source: String, target: String, mode: MountMode) -> JobMount:
    return JobMount(MountSource.from_host_path(source), target.copy(), mode, None, False, Propagation.Private)


def _start() -> JobStartSpec:
    """An image, two layers, three mounts (one of each mode) and two host ports."""
    var layers = List[Layer]()
    layers.append(Layer.from_host_path("/srv/trees/toolchain"))
    layers.append(Layer.from_image(_pinned("registry.example/sdk:14")))
    var mounts = List[JobMount]()
    mounts.append(_mount("/srv/trees/src", "/work", MountMode.CopyOnWrite))
    var sdk = _mount("/srv/trees/sdk", "/work/sdk", MountMode.ReadOnly)
    sdk.sub_path = Optional[String]("14/lib")
    sdk.no_exec = True
    mounts.append(sdk^)
    mounts.append(_mount("/srv/out/job-1", "/out", MountMode.ReadWrite))
    var host_ports = List[HostPort]()
    host_ports.append(_port(9000))
    host_ports.append(_port(9443, Optional[UInt16](19443)))
    return JobStartSpec(
        "job-1",
        "0123456789abcdef0123456789abcdef",
        BookedResources(2000, 1073741824),
        60000,
        image=_pinned("ubuntu:24.04"),
        command=_words("make", "all"),
        layers=layers^,
        mounts=mounts^,
        host_ports=host_ports^,
    )


def _fault(spec: JobStartSpec) -> Optional[ValidationError]:
    try:
        spec.validate()
        spec.require_pinned()
    except e:
        return Optional[ValidationError](e)
    return None


def _check(spec: JobStartSpec, field: StaticString, rule: Rule, code: StaticString) raises:
    var f = _fault(spec)
    assert_true(Bool(f))
    var e = f.value()
    assert_equal(String(e.field), String(field))
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(code))


def _accepted(spec: JobStartSpec) raises:
    var f = _fault(spec)
    assert_true(not Bool(f))


def _decode_failed(text: String) -> Bool:
    try:
        _ = JobStartSpec.decode(text)
    except:
        return True
    return False


def _rooted(length: Int) -> String:
    return String("/") + String("a") * (length - 1)


def _host_layers(n: Int) -> List[Layer]:
    var out = List[Layer]()
    for i in range(n):
        out.append(Layer.from_host_path(String("/l/") + String(i)))
    return out^


def test_a_layered_start_has_the_documented_wire_form() raises:
    """A start with every new member writes each layer kind under its `type`
    tag, each mode in snake case with read-only left out, a sub path and
    `no_exec`, private propagation and TCP left out, and a host port with and
    one without its own job port; and the text reads back to the same
    text."""
    var expected = (
        '{"job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef","image":"'
        + _pinned("ubuntu:24.04")
        + '","command":["make","all"],"booked":{"cpu_millis":2000,"memory_bytes":1073741824},"wall_ms":60000,'
        '"layers":[{"type":"host_path","path":"/srv/trees/toolchain"},{"type":"image","image":"'
        + _pinned("registry.example/sdk:14")
        + '"}],"mounts":[{"source":{"type":"host_path","path":"/srv/trees/src"},"target":"/work","mode":"copy_on_write"},'
        '{"source":{"type":"host_path","path":"/srv/trees/sdk"},"target":"/work/sdk","sub_path":"14/lib","no_exec":true},'
        '{"source":{"type":"host_path","path":"/srv/out/job-1"},"target":"/out","mode":"read_write"}],'
        '"host_ports":[{"host_port":9000},{"host_port":9443,"container_port":19443}]}'
    )
    var spec = _start()
    assert_equal(spec.encode(), expected)
    assert_equal(JobStartSpec.decode(expected).encode(), expected)
    _accepted(spec)
    assert_true(MountMode.ReadOnly.is_read_only())
    assert_true(Propagation.Private.is_private())
    assert_true(PortProtocol.Tcp.is_tcp())
    assert_equal(Int(_port(9000).job_port()), 9000)
    assert_equal(Int(_port(9443, Optional[UInt16](19443)).job_port()), 19443)


def test_each_new_field_has_a_minimal_form() raises:
    """Each member alone has a minimal form: a root of one host-path layer
    with no image (the `image` key left out, not written empty), one mount
    with no `mode` (read as read-only), and one host port; each reads, passes
    the check and is written back the same."""
    var head = '{"job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef"'
    var tail = ',"booked":{"cpu_millis":2000,"memory_bytes":1073741824},"wall_ms":60000'
    var image = ',"image":"' + _pinned("ubuntu:24.04") + '"'
    var forms = List[String]()
    forms.append(
        String(head) + ',"command":["/usr/bin/make"]' + tail + ',"layers":[{"type":"host_path","path":"/srv/root"}]}'
    )
    forms.append(
        String(head)
        + image
        + tail
        + ',"mounts":[{"source":{"type":"host_path","path":"/srv/sdk"},"target":"/work/sdk"}]}'
    )
    forms.append(String(head) + image + tail + ',"host_ports":[{"host_port":9000}]}')
    for text in forms:
        var spec = JobStartSpec.decode(text)
        _accepted(spec)
        assert_equal(spec.encode(), text)
    assert_true(JobStartSpec.decode(forms[1]).mounts[0].mode == MountMode.ReadOnly)


def _bare(command: List[String]) -> JobStartSpec:
    var s = _start()
    s.image = String()
    s.command = command.copy()
    return s^


def test_an_image_may_be_empty_only_beside_layers() raises:
    """An empty image passes only beside layers: without them it is refused
    `invalid-job` on `image`; with them the command must name an absolute
    program (an empty command, a relative one, one with `..` and one ending
    in `/` are refused `invalid-program` on `command`), and a `run` is
    refused `invalid-image` on `run`; `require_pinned` passes an empty image
    beside layers."""
    _accepted(_bare(_words("/usr/bin/make", "all")))
    var no_layers = _bare(_words("/usr/bin/make", "all"))
    no_layers.layers.clear()
    _check(no_layers, "image", Rule.Empty, INVALID_JOB)
    no_layers.mounts.clear()
    _check(no_layers, "image", Rule.Empty, INVALID_JOB)
    _check(_bare(List[String]()), "command", Rule.Empty, INVALID_PROGRAM)
    _check(_bare(_words("make")), "command", Rule.Escapes, INVALID_PROGRAM)
    _check(_bare(_words("/usr/../bin/make")), "command", Rule.Escapes, INVALID_PROGRAM)
    _check(_bare(_words("/usr/bin/")), "command", Rule.Empty, INVALID_PROGRAM)
    var run = _bare(List[String]())
    run.run = RunSpec("/usr/bin/make")
    _check(run, "run", Rule.Inconsistent, INVALID_IMAGE)


def test_layers_are_bounded_and_held_to_the_path_rules() raises:
    """The cap of layers passes and one more is refused on `layers`; a host
    path that is relative, not in normal form, holds a NUL or a format
    character, or is over the bound is refused on `layers.path`, and one at the
    bound passes; an image layer outside the grammar is refused
    `invalid-image`, and a tag alone passes `validate` but is refused
    `image-digest-required` on `layers.image` by `require_pinned`."""
    var s = _start()
    s.layers = _host_layers(MAX_LAYERS)
    _accepted(s)
    s.layers = _host_layers(MAX_LAYERS + 1)
    _check(s, "layers", Rule.TooMany, INVALID_JOB)
    s.layers = List[Layer]()
    s.layers.append(Layer.from_host_path(_rooted(MAX_PATH_LEN)))
    _accepted(s)
    var bad = List[String]()
    var rules = List[Rule]()
    bad.append(_rooted(MAX_PATH_LEN + 1))
    rules.append(Rule.TooLong)
    bad.append("srv/root")
    rules.append(Rule.Escapes)
    bad.append("/srv/../root")
    rules.append(Rule.Escapes)
    bad.append("/srv/root/")
    rules.append(Rule.Empty)
    bad.append("/srv//root")
    rules.append(Rule.Empty)
    bad.append("/srv/./root")
    rules.append(Rule.Empty)
    bad.append("")
    rules.append(Rule.Empty)
    bad.append("/srv/ro\0ot")
    rules.append(Rule.BadChars)
    bad.append(String("/srv/ro") + chr(0x202E) + "ot")
    rules.append(Rule.BadChars)
    for i in range(len(bad)):
        var t = _start()
        t.layers[0] = Layer.from_host_path(bad[i])
        _check(t, "layers.path", rules[i], INVALID_JOB)
    var grammar = _start()
    grammar.layers[1] = Layer.from_image("oci:ubuntu")
    _check(grammar, "layers.image", Rule.BadChars, INVALID_IMAGE)
    var empty = _start()
    empty.layers[1] = Layer.from_image("")
    _check(empty, "layers.image", Rule.Empty, INVALID_IMAGE)
    var tagged = _start()
    tagged.layers[1] = Layer.from_image("registry.example/sdk:14")
    tagged.validate()
    _check(tagged, "layers.image", Rule.NotPinned, IMAGE_DIGEST_REQUIRED)


def _many_mounts(n: Int) -> List[JobMount]:
    var out = List[JobMount]()
    for i in range(n):
        out.append(_mount("/srv/m", String("/m/") + String(i), MountMode.ReadOnly))
    return out^


def _target(path: String, rule: Rule) raises:
    var s = _start()
    s.mounts[1].target = path.copy()
    _check(s, "mounts.target", rule, INVALID_MOUNT)


def test_path_mounts_are_bounded_and_held_to_the_path_rules() raises:
    """The cap of mounts passes and one more is refused on `mounts`; a
    host-path source is held to a host path's rules on `mounts.source.path`; a
    target of `/`, relative, with `..`, `:`, `,`, `\\`, a non-ASCII letter, at
    or below a place of the runtime, over the bound, or equal to another in
    other case is refused on `mounts.target`, and a target at the bound
    passes."""
    var s = _start()
    s.mounts = _many_mounts(MAX_MOUNTS)
    _accepted(s)
    s.mounts = _many_mounts(MAX_MOUNTS + 1)
    _check(s, "mounts", Rule.TooMany, INVALID_MOUNT)
    var sources = List[String]()
    var rules = List[Rule]()
    sources.append("srv/sdk")
    rules.append(Rule.Escapes)
    sources.append("/srv/sdk/")
    rules.append(Rule.Empty)
    sources.append("/srv/\0")
    rules.append(Rule.BadChars)
    sources.append(_rooted(MAX_PATH_LEN + 1))
    rules.append(Rule.TooLong)
    for i in range(len(sources)):
        var t = _start()
        t.mounts[1].source = MountSource.from_host_path(sources[i])
        _check(t, "mounts.source.path", rules[i], INVALID_MOUNT)
    var wide = _start()
    wide.mounts[1].source = MountSource.from_host_path(_rooted(MAX_PATH_LEN))
    _accepted(wide)
    var deep = _start()
    deep.mounts[1].target = _rooted(MAX_PATH_LEN)
    _accepted(deep)
    _target("/", Rule.Empty)
    _target("work/sdk", Rule.Escapes)
    _target("/work/../proc", Rule.Escapes)
    _target("/work/a:b", Rule.BadChars)
    _target("/work/a,b", Rule.BadChars)
    _target("/work/a\\b", Rule.BadChars)
    _target(String("/work/caf") + chr(0xE9), Rule.BadChars)
    _target(_rooted(MAX_PATH_LEN + 1), Rule.TooLong)
    _target("/WORK", Rule.Duplicate)
    _target("/proc", Rule.RuntimePlace)
    _target("/proc/x", Rule.RuntimePlace)


def _host_ports(ports: List[HostPort], field: StaticString, rule: Rule) raises:
    var s = _start()
    s.host_ports = ports.copy()
    _check(s, field, rule, INVALID_JOB)


def test_host_ports_are_bounded_distinct_and_above_zero() raises:
    """The cap of host ports passes and one more is refused on `host_ports`;
    port 0 is refused and 1 and 65535 pass; a port named twice, and a job port
    that is a declared port's container port, are refused."""
    var most = List[UInt16]()
    for n in range(1, MAX_PORTS + 1):
        most.append(UInt16(n))
    var s = _start()
    s.host_ports = _ports(most)
    _accepted(s)
    most.append(UInt16(MAX_PORTS + 1))
    _host_ports(_ports(most), "host_ports", Rule.TooMany)
    var edges = List[UInt16]()
    edges.append(1)
    edges.append(UInt16.MAX)
    s.host_ports = _ports(edges)
    _accepted(s)
    s.host_ports = List[HostPort]()
    s.host_ports.append(_port(9000, Optional[UInt16](1)))
    s.host_ports.append(_port(9001, Optional[UInt16](UInt16.MAX)))
    _accepted(s)
    s.host_ports = List[HostPort]()
    s.host_ports.append(_port(9000))
    s.host_ports.append(_port(9000, Optional[UInt16](19000)))
    _accepted(s)
    var zero = List[UInt16]()
    zero.append(9000)
    zero.append(0)
    _host_ports(_ports(zero), "host_ports.host_port", Rule.OutOfRange)
    var zero_job = List[HostPort]()
    zero_job.append(_port(9000, Optional[UInt16](0)))
    _host_ports(zero_job, "host_ports.container_port", Rule.OutOfRange)
    var thrice = List[UInt16]()
    thrice.append(9000)
    thrice.append(9443)
    thrice.append(9000)
    _host_ports(_ports(thrice), "host_ports.container_port", Rule.Duplicate)
    var shared = List[HostPort]()
    shared.append(_port(9000, Optional[UInt16](8000)))
    shared.append(_port(9001, Optional[UInt16](8000)))
    _host_ports(shared, "host_ports.container_port", Rule.Duplicate)
    var declared = _start()
    declared.network = JobNetwork.AllowList
    declared.ports.append(PortMap(8080, 80))
    _accepted(declared)
    declared.host_ports = List[HostPort]()
    declared.host_ports.append(_port(9000, Optional[UInt16](80)))
    _check(declared, "host_ports.container_port", Rule.Inconsistent, INVALID_JOB)
    declared.host_ports = List[HostPort]()
    declared.host_ports.append(_port(80))
    _check(declared, "host_ports.container_port", Rule.Inconsistent, INVALID_JOB)
    var wire = _start().encode()
    assert_true(_decode_failed(wire.replace('"container_port":19443', '"container_port":65536')))
    assert_true(_decode_failed(wire.replace('{"host_port":9000}', '{"host_port":65536}')))


def test_a_sub_path_is_relative_and_in_normal_form() raises:
    """A mount's `sub_path` is refused on `mounts.sub_path` when absolute,
    with `..`, not in normal form, with a NUL or over the bound; the bound
    itself, a relative path and the empty path (the source's root) are
    accepted."""
    for good in ["", "lib", "a/b-c.d"]:
        var s = _start()
        s.mounts[1].sub_path = Optional[String](String(good))
        _accepted(s)
    var s = _start()
    s.mounts[1].sub_path = Optional[String](String("a") * MAX_PATH_LEN)
    _accepted(s)
    var bad = List[String]()
    var rules = List[Rule]()
    bad.append("/lib")
    rules.append(Rule.Escapes)
    bad.append("../lib")
    rules.append(Rule.Escapes)
    bad.append("a/../../b")
    rules.append(Rule.Escapes)
    bad.append("a//b")
    rules.append(Rule.Empty)
    bad.append("a/./b")
    rules.append(Rule.Empty)
    bad.append("lib/")
    rules.append(Rule.Empty)
    bad.append("li\0b")
    rules.append(Rule.BadChars)
    bad.append(String("a") * (MAX_PATH_LEN + 1))
    rules.append(Rule.TooLong)
    for i in range(len(bad)):
        var t = _start()
        t.mounts[1].sub_path = Optional[String](bad[i].copy())
        _check(t, "mounts.sub_path", rules[i], INVALID_MOUNT)


def _host_start() -> JobStartSpec:
    var s = _start()
    s.isolation = Isolation.Host
    s.layers.clear()
    s.mounts.clear()
    s.host_ports.clear()
    return s^


def test_a_host_start_names_none_of_the_three() raises:
    """A host start is refused on `isolation` as inconsistent when it has any
    one of layers, mounts or host ports, and passes with none of them."""
    _accepted(_host_start())
    var layers = _host_start()
    layers.layers = _start().layers.copy()
    _check(layers, "isolation", Rule.Inconsistent, INVALID_JOB)
    var mounts = _host_start()
    mounts.mounts = _start().mounts.copy()
    _check(mounts, "isolation", Rule.Inconsistent, INVALID_JOB)
    var ports = _host_start()
    ports.host_ports = _start().host_ports.copy()
    _check(ports, "isolation", Rule.Inconsistent, INVALID_JOB)


def test_an_unknown_layer_kind_or_mount_mode_fails_to_decode() raises:
    """A start whose layer or mount source has a kind this release does not
    know, or no `type`, or is a bare string, or whose mount has a mode or
    propagation it does not know, or whose host port has a protocol it does
    not know, or a `no_exec` that is not a boolean, fails to decode, so an
    agent never runs a job on another root or with another mount than the
    one asked for."""
    var text = _start().encode()
    assert_true(_decode_failed(text.replace('"mode":"copy_on_write"', '"propagation":"receive"')))
    assert_true(_decode_failed(text.replace('{"host_port":9000}', '{"host_port":9000,"protocol":"udp"}')))
    assert_true(_decode_failed(text.replace('"no_exec":true', '"no_exec":"yes"')))
    assert_true(_decode_failed(text.replace('{"type":"host_path","path":"/srv/trees/toolchain"}', '{"type":"overlay","path":"/srv/root"}')))
    assert_true(_decode_failed(text.replace('"source":{"type":"host_path","path":"/srv/trees/src"}', '"source":{"type":"tmpfs","size":1024}')))
    assert_true(_decode_failed(text.replace('"source":{"type":"host_path","path":"/srv/trees/src"}', '"source":{"path":"/srv/trees/src"}')))
    assert_true(_decode_failed(text.replace('"source":{"type":"host_path","path":"/srv/trees/src"}', '"source":"/srv/trees/src"')))
    assert_true(_decode_failed(text.replace('{"type":"host_path","path":"/srv/trees/toolchain"}', '{"path":"/srv/root"}')))
    assert_true(_decode_failed(text.replace('"mode":"copy_on_write"', '"mode":"shared"')))
    assert_true(_decode_failed(text.replace('"mode":"copy_on_write"', '"mode":"read-only"')))


def test_the_messages_grow_additively() raises:
    """A mount, its source and a host port with a member this release does
    not know decode with the member ignored and keep their meaning."""
    var text = _start().encode()
    var grown = text.replace('"target":"/work/sdk"', '"target":"/work/sdk","options":["noexec"],"read_only_recursive":true')
    grown = grown.replace('"host_port":9000', '"host_port":9000,"address":"127.0.0.1"')
    grown = grown.replace('"path":"/srv/trees/sdk"', '"path":"/srv/trees/sdk","uid":1000')
    assert_equal(JobStartSpec.decode(grown).encode(), text)


def test_defaults_spelled_out_are_written_as_left_out() raises:
    """A mount and a host port that spell every option at its default
    (`read_only`, `private`, `no_exec` false, `tcp`) decode, validate and are
    written with the defaults left out; a `container_port` equal to
    `host_port` is kept as given."""
    var s = _start()
    s.mounts.clear()
    s.mounts.append(_mount("/srv/trees/src", "/work", MountMode.ReadOnly))
    s.host_ports = List[HostPort]()
    s.host_ports.append(_port(9000))
    var text = s.encode()
    var spelled = text.replace('"target":"/work"', '"target":"/work","mode":"read_only","propagation":"private","no_exec":false')
    spelled = spelled.replace('{"host_port":9000}', '{"host_port":9000,"protocol":"tcp"}')
    var read = JobStartSpec.decode(spelled)
    _accepted(read)
    assert_equal(read.encode(), text)
    assert_true('"mounts":[{"source":{"type":"host_path","path":"/srv/trees/src"},"target":"/work"}]' in text)
    assert_true('"host_ports":[{"host_port":9000}]' in text)
    s.host_ports = List[HostPort]()
    s.host_ports.append(_port(9000, Optional[UInt16](9000)))
    assert_true('"host_ports":[{"host_port":9000,"container_port":9000}]' in s.encode())


def test_the_shared_fixture_start_decodes_checks_and_encodes_to_its_bytes() raises:
    """The start of the shared fixture `server/dispatch_reply.json` (a
    layers-only root with the device-only FUSE mode) decodes, validates and
    encodes to the fixture's own text."""
    var text = String(
        '{"job_id":"job-3","allocation_id":"00112233445566778899aabbccddeeff","command":["/bin/sh","-c","true"],'
        '"booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":30000,"fuse_device":true,'
        '"layers":[{"type":"host_path","path":"/opt/layers/root"}]}'
    )
    var spec = JobStartSpec.decode(text)
    _accepted(spec)
    assert_true(spec.fuse_device)
    assert_equal(len(spec.layers), 1)
    assert_equal(spec.encode(), text)


def main() raises:
    test_a_layered_start_has_the_documented_wire_form()
    test_each_new_field_has_a_minimal_form()
    test_an_image_may_be_empty_only_beside_layers()
    test_layers_are_bounded_and_held_to_the_path_rules()
    test_path_mounts_are_bounded_and_held_to_the_path_rules()
    test_host_ports_are_bounded_distinct_and_above_zero()
    test_a_sub_path_is_relative_and_in_normal_form()
    test_a_host_start_names_none_of_the_three()
    test_an_unknown_layer_kind_or_mount_mode_fails_to_decode()
    test_the_messages_grow_additively()
    test_defaults_spelled_out_are_written_as_left_out()
    test_the_shared_fixture_start_decodes_checks_and_encodes_to_its_bytes()
    print("test_start_rootfs: PASS")
