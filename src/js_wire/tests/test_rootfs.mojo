# =============================================================================
# test_rootfs.mojo: the layers, mounts and host ports of a job start
# (rootfs.mojo): their rules at both sides of each bound, and their JSON.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import PortMap

from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.error import Rule, ValidationError
from js_wire.limits import MAX_LAYERS, MAX_MOUNTS, MAX_PORTS, MAX_PROVIDER_NAME_LEN, MAX_PROVIDER_REF_LEN
from js_wire.refusal import (
    IMAGE_DIGEST_REQUIRED,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_MOUNT,
    PROVIDER_REFUSED,
)
from js_wire.rootfs import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
    check_host_ports,
    check_layers,
    check_mounts,
    is_provider_name,
    pin_layers,
)

comptime HEX = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime SENTINEL = "accepted"


def pinned(name: String) -> String:
    return name + "@sha256:" + String(HEX)


def long(n: Int) -> String:
    return String("a") * n


def rooted(n: Int) -> String:
    return "/" + long(n - 1)


def host_layer(path: String) -> Layer:
    return Layer.from_host_path(path)


def one(layer: Layer) -> List[Layer]:
    var out = List[Layer]()
    out.append(layer.copy())
    return out^


def host_mount(path: String, target: String) -> JobMount:
    return JobMount(MountSource.from_host_path(path), target, MountMode.ReadOnly, None, False, Propagation.Private)


def provider_mount(provider: String, reference: String, target: String) -> JobMount:
    return JobMount(
        MountSource.from_provider(provider, reference), target, MountMode.ReadOnly, None, False, Propagation.Private
    )


def mounts_of(first: JobMount) -> List[JobMount]:
    var out = List[JobMount]()
    out.append(first.copy())
    return out^


def port(host: Int, container: Int = -1) -> HostPort:
    var c = Optional[UInt16](None)
    if container >= 0:
        c = UInt16(container)
    return HostPort(UInt16(host), c, PortProtocol.Tcp)


def ports_of(numbers: List[Int]) -> List[HostPort]:
    var out = List[HostPort]()
    for n in numbers:
        out.append(port(n))
    return out^


def layers_error(layers: List[Layer]) -> ValidationError:
    try:
        check_layers(layers)
    except e:
        return e
    return ValidationError("", Rule.Empty, SENTINEL)


def pin_error(layers: List[Layer]) -> ValidationError:
    try:
        pin_layers(layers)
    except e:
        return e
    return ValidationError("", Rule.Empty, SENTINEL)


def mounts_error(mounts: List[JobMount]) -> ValidationError:
    try:
        check_mounts(mounts)
    except e:
        return e
    return ValidationError("", Rule.Empty, SENTINEL)


def ports_error(ports: List[HostPort], declared: List[PortMap]) -> ValidationError:
    try:
        check_host_ports(ports, declared)
    except e:
        return e
    return ValidationError("", Rule.Empty, SENTINEL)


def expect(e: ValidationError, field: String, rule: Rule, code: String) raises:
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, field + ": " + String(e.rule))
    assert_equal(String(e.code), code)


def accepted(e: ValidationError) raises:
    assert_equal(String(e.code), SENTINEL, String(e.field) + ": " + String(e.rule))


def layer_refused(layer: Layer, field: String, rule: Rule, code: String) raises:
    expect(layers_error(one(layer)), field, rule, code)


def mount_refused(m: JobMount, field: String, rule: Rule) raises:
    expect(mounts_error(mounts_of(m)), field, rule, INVALID_MOUNT)


def decode_fails(text: String) -> Bool:
    try:
        _ = Layer.from_json(parse_document(text))
    except:
        return True
    return False


def source_fails(text: String) -> Bool:
    try:
        _ = MountSource.from_json(parse_document(text))
    except:
        return True
    return False


def mount_fails(text: String) -> Bool:
    try:
        _ = JobMount.from_json(parse_document(text))
    except:
        return True
    return False


def port_fails(text: String) -> Bool:
    try:
        _ = HostPort.from_json(parse_document(text))
    except:
        return True
    return False


def layer_text(layer: Layer) -> String:
    var buf = List[UInt8]()
    layer.write_json(buf)
    return text_of(buf)


def mount_text(m: JobMount) -> String:
    var buf = List[UInt8]()
    m.write_json(buf)
    return text_of(buf)


def port_text(p: HostPort) -> String:
    var buf = List[UInt8]()
    p.write_json(buf)
    return text_of(buf)


def test_a_provider_name_is_a_lower_case_letter_then_letters_digits_and_dashes() raises:
    """Which texts are a provider's name: 1 to 32 bytes of lower-case letters,
    digits and `-`, the first a letter; each bound and each excluded byte
    class is judged."""
    for good in ["tierstore", "a", "z9-9", "a-", long(MAX_PROVIDER_NAME_LEN)]:
        assert_true(is_provider_name(good), good)
    var bad: List[String] = [
        long(MAX_PROVIDER_NAME_LEN + 1),
        "",
        "9tier",
        "-tier",
        "Tier",
        "tier.store",
        "tier_store",
        "tier store",
        "tier\u00e9",
        "\u00e9tier",
        "tiER",
    ]
    for name in bad:
        assert_false(is_provider_name(name), name)
    assert_equal(MAX_PROVIDER_NAME_LEN, 32)
    assert_equal(MAX_PROVIDER_REF_LEN, 1024)
    assert_equal(String(PROVIDER_REFUSED), "provider-refused")


def test_provider_layers_and_mounts_are_accepted() raises:
    """A provider's name of 32 bytes and a ref of 1024 bytes pass in a layer
    and a mount, and a ref may hold spaces, slashes and non-ASCII letters,
    because only the provider reads it."""
    var name = long(MAX_PROVIDER_NAME_LEN)
    var reference = long(MAX_PROVIDER_REF_LEN)
    accepted(layers_error(one(Layer.from_provider(name, reference))))
    accepted(mounts_error(mounts_of(provider_mount(name, reference, "/data"))))
    accepted(layers_error(one(Layer.from_provider("tierstore", "a b/../c\u00e9:;,\\"))))
    accepted(mounts_error(mounts_of(provider_mount("tierstore", "a b/../c\u00e9", "/data"))))


def test_a_bad_provider_name_is_refused_on_its_field() raises:
    """A name that is empty, 33 bytes, starts with a digit or dash or holds a
    byte outside `[a-z0-9-]` is refused `bad-chars` on `layers.provider`
    (`invalid-job`) for a layer and `mounts.source.provider`
    (`invalid-mount`) for a mount."""
    var names: List[String] = [
        "",
        long(MAX_PROVIDER_NAME_LEN + 1),
        "1tier",
        "-tier",
        "Tier",
        "tier_store",
        "tier.store",
        "tier" + chr(0),
        "tier\u00e9",
    ]
    for name in names:
        layer_refused(Layer.from_provider(name, "k"), "layers.provider", Rule.BadChars, INVALID_JOB)
        mount_refused(provider_mount(name, "k", "/data"), "mounts.source.provider", Rule.BadChars)


def test_a_bad_provider_ref_is_refused_on_its_field() raises:
    """A ref that is empty, 1025 bytes, or holds a control, NUL or format
    character is refused on `layers.ref` or `mounts.source.ref`, and the name
    is looked at before the ref."""
    var refs: List[String] = ["", long(MAX_PROVIDER_REF_LEN + 1), "a\nb", "a" + chr(0) + "b", "a\u007f", "a\u202eb"]
    var rules: List[Rule] = [Rule.Empty, Rule.TooLong, Rule.BadChars, Rule.BadChars, Rule.BadChars, Rule.BadChars]
    for i in range(len(refs)):
        layer_refused(Layer.from_provider("tierstore", refs[i]), "layers.ref", rules[i], INVALID_JOB)
        mount_refused(provider_mount("tierstore", refs[i], "/data"), "mounts.source.ref", rules[i])
    layer_refused(Layer.from_provider("Bad", ""), "layers.provider", Rule.BadChars, INVALID_JOB)
    mount_refused(provider_mount("Bad", "", "/data"), "mounts.source.provider", Rule.BadChars)


def test_layers_are_bounded_and_held_to_the_path_rules() raises:
    """16 layers pass and 17 are refused `invalid-job` on `layers`; a host
    path that is relative, not in normal form, holds a NUL or a format
    character or is 4097 bytes is refused on `layers.path` and 4096 bytes
    passes; an image layer outside the grammar is refused `invalid-image`; a
    tag-only image passes `check_layers` and is refused `pin_layers`."""
    var many = List[Layer]()
    for n in range(MAX_LAYERS):
        many.append(host_layer("/l/" + String(n)))
    accepted(layers_error(many))
    many.append(host_layer("/l/x"))
    expect(layers_error(many), "layers", Rule.TooMany, INVALID_JOB)
    accepted(layers_error(one(host_layer(rooted(4096)))))
    var paths: List[String] = [
        rooted(4097),
        "srv/root",
        "/srv/../root",
        "/srv/root/",
        "/srv//root",
        "/srv/./root",
        "",
        "/srv/ro" + chr(0) + "ot",
        "/srv/ro\u202eot",
    ]
    var rules: List[Rule] = [
        Rule.TooLong,
        Rule.Escapes,
        Rule.Escapes,
        Rule.Empty,
        Rule.Empty,
        Rule.Empty,
        Rule.Empty,
        Rule.BadChars,
        Rule.BadChars,
    ]
    for i in range(len(paths)):
        layer_refused(host_layer(paths[i]), "layers.path", rules[i], INVALID_JOB)
    layer_refused(Layer.from_image("oci:ubuntu"), "layers.image", Rule.BadChars, INVALID_IMAGE)
    layer_refused(Layer.from_image(""), "layers.image", Rule.Empty, INVALID_IMAGE)
    var mixed = one(host_layer("/srv/root"))
    mixed.append(Layer.from_image(pinned("registry.example/sdk:14")))
    mixed.append(Layer.from_provider("tierstore", "k"))
    accepted(layers_error(mixed))
    accepted(pin_error(mixed))
    var tagged = one(host_layer("/srv/root"))
    tagged.append(Layer.from_image("registry.example/sdk:14"))
    accepted(layers_error(tagged))
    expect(pin_error(tagged), "layers.image", Rule.NotPinned, IMAGE_DIGEST_REQUIRED)


def test_path_mounts_are_bounded_and_held_to_the_path_rules() raises:
    """64 mounts pass and 65 are refused on `mounts`; a host-path source is
    held to a host path's rules on `mounts.source.path`; a target of `/`,
    relative, with `..`, `:`, `,`, `\\`, a non-ASCII letter, at or below each
    of the runtime's places or of 4097 bytes is refused on `mounts.target`
    (4096 passes); two targets equal in different case are a repeat while a
    target below another passes."""
    var many = List[JobMount]()
    for n in range(MAX_MOUNTS):
        many.append(host_mount("/srv/m", "/m/" + String(n)))
    accepted(mounts_error(many))
    many.append(host_mount("/srv/m", "/m/extra"))
    expect(mounts_error(many), "mounts", Rule.TooMany, INVALID_MOUNT)

    var sources: List[String] = ["srv/sdk", "/srv/sdk/", "/srv/" + chr(0), rooted(4097)]
    var source_rules: List[Rule] = [Rule.Escapes, Rule.Empty, Rule.BadChars, Rule.TooLong]
    for i in range(len(sources)):
        mount_refused(host_mount(sources[i], "/work"), "mounts.source.path", source_rules[i])
    accepted(mounts_error(mounts_of(host_mount(rooted(4096), "/work"))))
    accepted(mounts_error(mounts_of(host_mount("/srv/sdk", rooted(4096)))))

    var targets: List[String] = [
        "/",
        "work/sdk",
        "/work/../proc",
        "/work/a:b",
        "/work/a,b",
        "/work/a\\b",
        "/work/caf\u00e9",
        rooted(4097),
        "",
    ]
    var rules: List[Rule] = [
        Rule.Empty,
        Rule.Escapes,
        Rule.Escapes,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.TooLong,
        Rule.Empty,
    ]
    for i in range(len(targets)):
        mount_refused(host_mount("/srv/sdk", targets[i]), "mounts.target", rules[i])
    var places: List[String] = ["/proc", "/dev", "/sys", "/run/js-files", "/scratch", "/root", "/tmp", "/var/tmp", "/run"]
    for place in places:
        mount_refused(host_mount("/srv/sdk", place), "mounts.target", Rule.RuntimePlace)
        mount_refused(host_mount("/srv/sdk", place + "/x"), "mounts.target", Rule.RuntimePlace)

    var pair = mounts_of(host_mount("/srv/a", "/work"))
    pair.append(host_mount("/srv/b", "/WORK"))
    expect(mounts_error(pair), "mounts.target", Rule.Duplicate, INVALID_MOUNT)
    var below = mounts_of(host_mount("/srv/a", "/work"))
    below.append(host_mount("/srv/b", "/work/sdk"))
    accepted(mounts_error(below))


def test_a_sub_path_is_relative_and_in_normal_form() raises:
    """A `sub_path` that is absolute, has `..`, is not in normal form, holds
    a NUL or is 4097 bytes is refused on `mounts.sub_path`; 4096 bytes, a
    relative path and the empty path pass."""
    for good in ["", "lib", "a/b-c.d", long(4096)]:
        var m = host_mount("/srv/sdk", "/work")
        m.sub_path = good
        accepted(mounts_error(mounts_of(m)))
    var bad: List[String] = ["/lib", "../lib", "a/../../b", "a//b", "a/./b", "lib/", "li" + chr(0) + "b", long(4097)]
    var rules: List[Rule] = [
        Rule.Escapes,
        Rule.Escapes,
        Rule.Escapes,
        Rule.Empty,
        Rule.Empty,
        Rule.Empty,
        Rule.BadChars,
        Rule.TooLong,
    ]
    for i in range(len(bad)):
        var m = host_mount("/srv/sdk", "/work")
        m.sub_path = bad[i]
        mount_refused(m, "mounts.sub_path", rules[i])


def test_host_ports_are_bounded_distinct_and_above_zero() raises:
    """16 host ports pass and 17 are refused `invalid-job` on `host_ports`;
    port 0 is refused and 1 and 65535 pass; a job port named twice is refused
    on `host_ports.container_port`; two job ports of one host port are
    allowed."""
    var none = List[PortMap]()
    var numbers = List[Int]()
    for n in range(1, MAX_PORTS + 1):
        numbers.append(n)
    accepted(ports_error(ports_of(numbers), none))
    numbers.append(MAX_PORTS + 1)
    expect(ports_error(ports_of(numbers), none), "host_ports", Rule.TooMany, INVALID_JOB)
    accepted(ports_error(ports_of([1, 65535]), none))
    var edge = List[HostPort]()
    edge.append(port(9000, 1))
    edge.append(port(9001, 65535))
    accepted(ports_error(edge, none))
    var same_host = List[HostPort]()
    same_host.append(port(9000))
    same_host.append(port(9000, 19000))
    accepted(ports_error(same_host, none))
    var own = List[HostPort]()
    own.append(port(9000, 9000))
    own.append(port(9001))
    accepted(ports_error(own, none))

    expect(ports_error(ports_of([9000, 0]), none), "host_ports.host_port", Rule.OutOfRange, INVALID_JOB)
    var zero = List[HostPort]()
    zero.append(port(9000, 0))
    expect(ports_error(zero, none), "host_ports.container_port", Rule.OutOfRange, INVALID_JOB)
    expect(ports_error(ports_of([9000, 9443, 9000]), none), "host_ports.container_port", Rule.Duplicate, INVALID_JOB)
    var shared = List[HostPort]()
    shared.append(port(9000, 8000))
    shared.append(port(9001, 8000))
    expect(ports_error(shared, none), "host_ports.container_port", Rule.Duplicate, INVALID_JOB)
    var crossed = List[HostPort]()
    crossed.append(port(9000))
    crossed.append(port(9001, 9000))
    expect(ports_error(crossed, none), "host_ports.container_port", Rule.Duplicate, INVALID_JOB)


def test_a_host_port_may_not_be_a_declared_container_port() raises:
    """A job port that is the `container` port of a declared port is refused
    `inconsistent` on `host_ports.container_port`, whether given or implied
    by `host_port`; another job port passes."""
    var declared = List[PortMap]()
    declared.append(PortMap(8080, 80))
    var given = List[HostPort]()
    given.append(port(9000, 80))
    expect(ports_error(given, declared), "host_ports.container_port", Rule.Inconsistent, INVALID_JOB)
    expect(ports_error(ports_of([80]), declared), "host_ports.container_port", Rule.Inconsistent, INVALID_JOB)
    accepted(ports_error(ports_of([9000]), declared))
    accepted(ports_error(ports_of([8080]), declared))


def test_a_layered_start_has_the_documented_wire_form() raises:
    """Each layer, mount source, mount and host port is written under its
    `type` tag with snake_case modes, a read-only mode, private propagation,
    TCP and a false `no_exec` left out, `ref` as the provider's field, and
    reads back from that text."""
    assert_equal(layer_text(host_layer("/srv/trees/toolchain")), '{"type":"host_path","path":"/srv/trees/toolchain"}')
    assert_equal(layer_text(Layer.from_image("a@b")), '{"type":"image","image":"a@b"}')
    assert_equal(
        layer_text(Layer.from_provider("tierstore", "toolchains/clang-18")),
        '{"type":"provider","provider":"tierstore","ref":"toolchains/clang-18"}',
    )
    var plain = host_mount("/srv/trees/src", "/work")
    assert_equal(
        mount_text(plain), '{"source":{"type":"host_path","path":"/srv/trees/src"},"target":"/work"}'
    )
    var cow = host_mount("/srv/trees/src", "/work")
    cow.mode = MountMode.CopyOnWrite
    assert_equal(
        mount_text(cow),
        '{"source":{"type":"host_path","path":"/srv/trees/src"},"target":"/work","mode":"copy_on_write"}',
    )
    var rw = provider_mount("tierstore", "datasets/v3", "/data")
    rw.mode = MountMode.ReadWrite
    assert_equal(
        mount_text(rw),
        '{"source":{"type":"provider","provider":"tierstore","ref":"datasets/v3"},"target":"/data","mode":"read_write"}',
    )
    var full = host_mount("/srv/trees/sdk", "/work/sdk")
    full.sub_path = String("14/lib")
    full.no_exec = True
    var text = mount_text(full)
    assert_equal(
        text,
        '{"source":{"type":"host_path","path":"/srv/trees/sdk"},"target":"/work/sdk","sub_path":"14/lib","no_exec":true}',
    )
    var back = JobMount.from_json(parse_document(text))
    assert_equal(back.target, "/work/sdk")
    assert_equal(back.sub_path.value(), "14/lib")
    assert_true(back.no_exec)
    assert_true(back.mode == MountMode.ReadOnly)
    assert_true(back.propagation == Propagation.Private)
    assert_equal(back.source.path, "/srv/trees/sdk")
    assert_equal(port_text(port(9000)), '{"host_port":9000}')
    assert_equal(port_text(port(9443, 19443)), '{"host_port":9443,"container_port":19443}')
    assert_equal(port(9000).job_port(), 9000)
    assert_equal(port(9443, 19443).job_port(), 19443)
    assert_equal(String(MountMode.ReadOnly), "read_only")
    assert_equal(String(MountMode.ReadWrite), "read_write")
    assert_equal(String(MountMode.CopyOnWrite), "copy_on_write")
    assert_equal(String(Propagation.Private), "private")
    assert_equal(String(PortProtocol.Tcp), "tcp")
    assert_true(MountMode.ReadOnly != MountMode.ReadWrite)
    assert_false(MountMode.ReadWrite.is_read_only())
    assert_false(MountMode.CopyOnWrite.is_read_only())
    assert_true(Propagation.Private != Propagation(_v=1))
    assert_true(PortProtocol.Tcp != PortProtocol(_v=1))


def test_each_new_field_has_a_minimal_form() raises:
    """A layer, a mount with only `source` and `target`, and a host port with
    only `host_port` decode, with the defaults (read-only, no `sub_path`,
    `no_exec` false, private, no container port, TCP), and write back the
    same text."""
    var layer = Layer.from_json(parse_document('{"type":"host_path","path":"/srv/root"}'))
    assert_true(layer.kind == Layer.HOST_PATH)
    assert_equal(layer.path, "/srv/root")
    var text = '{"source":{"type":"host_path","path":"/srv/sdk"},"target":"/work/sdk"}'
    var m = JobMount.from_json(parse_document(text))
    assert_true(m.mode == MountMode.ReadOnly)
    assert_false(Bool(m.sub_path))
    assert_false(m.no_exec)
    assert_true(m.propagation == Propagation.Private)
    assert_equal(mount_text(m), text)
    var p = HostPort.from_json(parse_document('{"host_port":9000}'))
    assert_equal(p.host_port, 9000)
    assert_false(Bool(p.container_port))
    assert_true(p.protocol == PortProtocol.Tcp)
    assert_equal(port_text(p), '{"host_port":9000}')


def test_defaults_spelled_out_are_written_as_left_out() raises:
    """A mount and a host port that spell every option at its default decode
    and are written with the defaults left out, except an equal
    `container_port`, which is kept as given."""
    var m = JobMount.from_json(
        parse_document(
            '{"source":{"type":"host_path","path":"/srv/trees/src"},"target":"/work","mode":"read_only",'
            '"propagation":"private","no_exec":false}'
        )
    )
    assert_equal(mount_text(m), '{"source":{"type":"host_path","path":"/srv/trees/src"},"target":"/work"}')
    var p = HostPort.from_json(parse_document('{"host_port":9000,"protocol":"tcp"}'))
    assert_equal(port_text(p), '{"host_port":9000}')
    var q = HostPort.from_json(parse_document('{"host_port":9000,"container_port":9000}'))
    assert_equal(port_text(q), '{"host_port":9000,"container_port":9000}')


def test_a_provider_source_has_the_documented_wire_form() raises:
    """A provider layer and mount source use `ref` and not `reference`; a text
    that spells the field `reference` is not a provider source."""
    var text = '{"type":"provider","provider":"tierstore","ref":"toolchains/clang-18"}'
    var layer = Layer.from_json(parse_document(text))
    assert_true(layer.kind == Layer.PROVIDER)
    assert_equal(layer.provider, "tierstore")
    assert_equal(layer.reference, "toolchains/clang-18")
    assert_equal(layer_text(layer), text)
    var source = MountSource.from_json(parse_document(text))
    assert_true(source.kind == MountSource.PROVIDER)
    assert_equal(source.reference, "toolchains/clang-18")
    var renamed = '{"type":"provider","provider":"tierstore","reference":"k"}'
    assert_true(decode_fails(renamed))
    assert_true(source_fails(renamed))


def test_a_start_without_a_provider_is_the_previous_text() raises:
    """Host-path and image layers and a host-path mount are written with no
    `provider` key anywhere, the text of the release before the provider
    kind."""
    var layers = one(host_layer("/srv/trees/toolchain"))
    layers.append(Layer.from_image(pinned("registry.example/sdk:14")))
    for layer in layers:
        assert_false("provider" in layer_text(layer))
    assert_false("provider" in mount_text(host_mount("/srv/trees/src", "/work")))


def test_an_unknown_layer_kind_or_mount_mode_is_a_decode_error() raises:
    """A layer or source of a kind this version does not know, with no `type`,
    a bare string or a non-string `type`; a mode, propagation or protocol it
    does not know; a `no_exec` that is not a boolean; and a null where a
    default stands are decode errors, with no catch-all value."""
    assert_true(decode_fails('{"type":"overlay","path":"/srv/root"}'))
    assert_true(decode_fails('{"path":"/srv/root"}'))
    assert_true(decode_fails('"/srv/root"'))
    assert_true(decode_fails('{"type":1,"path":"/srv/root"}'))
    assert_true(decode_fails('{"type":"host_path"}'))
    assert_true(decode_fails('{"type":"image"}'))
    assert_true(decode_fails('{"type":"provider","provider":"p"}'))
    assert_true(source_fails('{"type":"tmpfs","size":1024}'))
    assert_true(source_fails('{"path":"/srv/trees/src"}'))
    assert_true(source_fails('"/srv/trees/src"'))
    assert_true(source_fails('{"type":"image","image":"a"}'))
    var head = '{"source":{"type":"host_path","path":"/s"},"target":"/w"'
    assert_false(mount_fails(head + "}"))
    assert_true(mount_fails(head + ',"propagation":"receive"}'))
    assert_true(mount_fails(head + ',"no_exec":"yes"}'))
    assert_true(mount_fails(head + ',"mode":"shared"}'))
    assert_true(mount_fails(head + ',"mode":"read-only"}'))
    assert_true(mount_fails(head + ',"mode":null}'))
    assert_true(mount_fails(head + ',"mode":1}'))
    assert_true(mount_fails('{"target":"/w"}'))
    assert_true(mount_fails('{"source":"/s","target":"/w"}'))
    assert_true(mount_fails("[]"))
    assert_true(port_fails('{"host_port":9000,"protocol":"udp"}'))
    assert_true(port_fails('{"host_port":65536}'))
    assert_true(port_fails('{"host_port":9000,"container_port":65536}'))
    assert_true(port_fails('{"container_port":9000}'))
    assert_true(port_fails("9000"))


def test_the_messages_grow_additively() raises:
    """A mount, its source and a host port with a member this version does
    not know decode with it ignored; a source, a layer and a host port are
    objects, never bare strings or numbers."""
    var m = JobMount.from_json(
        parse_document(
            '{"source":{"type":"host_path","path":"/s","uid":1000},"target":"/w","options":["noexec"],'
            '"read_only_recursive":true}'
        )
    )
    assert_equal(m.source.path, "/s")
    assert_equal(m.target, "/w")
    var p = HostPort.from_json(parse_document('{"host_port":9000,"address":"127.0.0.1"}'))
    assert_equal(p.host_port, 9000)
    assert_true(mount_text(m).startswith('{"source":{'))
    assert_true(port_text(p).startswith("{"))


def test_a_container_port_of_null_is_absent() raises:
    """A `container_port` of `null` reads as absent, as serde reads an
    `Option`."""
    var p = HostPort.from_json(parse_document('{"host_port":9000,"container_port":null}'))
    assert_false(Bool(p.container_port))
    assert_equal(p.job_port(), 9000)


def test_a_sub_path_of_null_is_absent() raises:
    """A `sub_path` of `null` reads as absent."""
    var m = JobMount.from_json(
        parse_document('{"source":{"type":"host_path","path":"/s"},"target":"/w","sub_path":null}')
    )
    assert_false(Bool(m.sub_path))


def main() raises:
    test_a_provider_name_is_a_lower_case_letter_then_letters_digits_and_dashes()
    test_provider_layers_and_mounts_are_accepted()
    test_a_bad_provider_name_is_refused_on_its_field()
    test_a_bad_provider_ref_is_refused_on_its_field()
    test_layers_are_bounded_and_held_to_the_path_rules()
    test_path_mounts_are_bounded_and_held_to_the_path_rules()
    test_a_sub_path_is_relative_and_in_normal_form()
    test_host_ports_are_bounded_distinct_and_above_zero()
    test_a_host_port_may_not_be_a_declared_container_port()
    test_a_layered_start_has_the_documented_wire_form()
    test_each_new_field_has_a_minimal_form()
    test_defaults_spelled_out_are_written_as_left_out()
    test_a_provider_source_has_the_documented_wire_form()
    test_a_start_without_a_provider_is_the_previous_text()
    test_an_unknown_layer_kind_or_mount_mode_is_a_decode_error()
    test_the_messages_grow_additively()
    test_a_container_port_of_null_is_absent()
    test_a_sub_path_of_null_is_absent()
    print("test_rootfs: PASS")
