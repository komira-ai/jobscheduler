# =============================================================================
# test_hello_wire.mojo: how a hello, a welcome, a refusal and a hello reply
# read and write JSON (the golden texts are the compact serde JSON of the Rust
# types), and the checks of a welcome, a refusal and a reply (hello.mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import TextMap

from js_wire.codec import DecodeError, parse_document
from js_wire.error import Rule, ValidationError
from js_wire.held import HeldRun
from js_wire.hello import Hello, HelloReply, InstanceIdentity, Refused, Welcome
from js_wire.identity import SignedIdentity
from js_wire.limits import (
    MAX_GRACE_MS,
    MAX_HEARTBEAT_INTERVAL_MS,
    MAX_SESSION_LEN,
    MAX_SILENCE_LIMIT_MS,
    MIN_HEARTBEAT_INTERVAL_MS,
    MIN_SILENCE_LIMIT_MS,
    MAX_CODE_LEN,
    MAX_CAPABILITY_KEY_LEN,
)
from js_wire.protocol import ProtocolRange
from js_wire.refusal import INVALID_HELLO, INVALID_WELCOME
from js_wire.shape import GpuDevice, WireAccelerator, WireShape
from js_wire.vocab import HeldState, Phase


def fx_hello() -> String:
    return '{"protocol":{"min":1,"max":1},"host_id":"builder-01","pool":"builders","agent_version":"0.1.0","instance":{"provider":"aws","instance_id":"i-0abc123def"},"shape":{"cpu_millis":16000,"memory_bytes":68719476736,"gpus":2,"disk_bytes":536870912000,"gpu_class":"nvidia-a100-sxm4-80gb","max_leases":8,"accelerator":{"vendor":"nvidia","model":"nvidia-a100","variant_spelling":"nvidia-a100-sxm4-80gb","count":2,"memory_per_device_bytes":85899345920}},"capabilities":{"arch":"x86_64","dispatch-poll":"true","egress":"allow-list","egress-ports":"80,443,8000-8100","egress-target":"true","exec":"container","held-beat":"true","host-jobs":"true","load-admission":"true","log-upload":"true","os":"linux","per-job":"true","runtime":"container","silence-bound":"true","start-fence":"true"},"gpu_devices":[{"index":0,"uuid":"GPU-00000000-0000-0000-0000-000000000001","model":"NVIDIA A100-SXM4-80GB","memory_bytes":85899345920},{"index":1,"uuid":"GPU-00000000-0000-0000-0000-000000000002","model":"NVIDIA A100-SXM4-80GB","memory_bytes":85899345920}],"labels":{"example.com/zone":"zone-a","rack":"r1"},"phase":"serving","held":[{"run_id":"run-1","state":"starting"},{"run_id":"run-2","state":"running"},{"run_id":"run-3","state":"exited_unacked"},{"run_id":"run-4","state":"unknown"}],"identity":{"document":"{\\"instanceId\\":\\"i-0abc123def\\"}\\n","signature":"c2lnbmF0dXJl"},"agent_process":"proc-0a1b2c3d","swap_bytes":8589934592,"zswap":true,"compressor":false,"agent_start_secs":1000000}'


def fx_hello_minimal() -> String:
    return '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0","shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],"labels":{},"phase":"serving","held":[]}'


def fx_hello_native() -> String:
    return '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"macs","agent_version":"0.1.0","shape":{"cpu_millis":10000,"memory_bytes":17179869184,"gpus":1,"disk_bytes":536870912000,"gpu_class":"apple-m","max_leases":2,"accelerator":{"vendor":"apple","model":"apple-m","count":1}},"capabilities":{"arch":"arm64","bundle":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","egress":"none","exec":"sandbox-exec","log-upload":"true","os":"macos","run-files":"true","runtime":"sandbox-exec","xcode":"16A100,16B200"},"gpu_devices":[],"labels":{"rack":"r2"},"phase":"serving","held":[{"run_id":"run-9","state":"running"}],"agent_process":"proc-4d5e6f70","compressor":true,"agent_start_secs":1000000}'


def fx_refused() -> String:
    return '{"type":"refused","code":"host-contract","supported":{"min":2,"max":3},"field":"runtime","reason":"no-runtime"}'


def fx_refused_minimal() -> String:
    return '{"type":"refused","code":"host-live"}'


def fx_welcome() -> String:
    return '{"type":"welcome","protocol":1,"epoch":9,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"builders","session":"session-0001","dispatch_poll":true,"silence_limit_ms":600000}'


def fx_welcome_minimal() -> String:
    return '{"type":"welcome","protocol":1,"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"builders","session":"session-0001"}'


def fx_v0135() -> String:
    return '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0","instance":{"provider":"aws","instance_id":"i-0abc"},"shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":1,"gpu_class":"nvidia-a100","max_leases":4},"capabilities":{"os":"macos"},"gpu_devices":[{"index":0,"uuid":"GPU-1","model":"A100","memory_bytes":68719476736}],"labels":{"rack":"r1"},"phase":"serving","held":[{"run_id":"run-1","state":"running"}]}'


def fx_default_hello() -> String:
    return '{"agent_version":"0.1.0","capabilities":{"arch":"arm64","os":"macos","os_version":"26"},"gpu_devices":[],"held":[],"host_id":"build-1","labels":{"rack":"r1"},"phase":"serving","pool":"macs","protocol":{"max":1,"min":1},"shape":{"accelerator":{"count":1,"model":"apple-m","vendor":"apple"},"cpu_millis":10000,"gpu_class":"apple-m","gpus":1,"memory_bytes":17179869184}}'


def fx_v0208_per_job() -> String:
    return '{"protocol":{"min":1,"max":1},"host_id":"builder-01","pool":"builders","agent_version":"0.1.208","shape":{"cpu_millis":16000,"memory_bytes":68719476736,"gpus":0,"disk_bytes":536870912000},"capabilities":{"arch":"x86_64","egress":"none","exec":"container","log-upload":"true","os":"linux","per-job":"true","run-files":"true","runtime":"container","scratch-default-gib":"20","scratch-quota":"project","start-fence":"true"},"gpu_devices":[],"labels":{"rack":"r1"},"phase":"serving","held":[]}'


def fx_v0208_native() -> String:
    return '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.208","shape":{"cpu_millis":16000,"memory_bytes":68719476736,"gpus":0,"disk_bytes":536870912000},"capabilities":{"arch":"aarch64","egress":"none","exec":"sandbox-exec","log-upload":"true","os":"macos","run-files":"true","runtime":"sandbox-exec"},"gpu_devices":[],"labels":{"rack":"r1"},"phase":"serving","held":[{"run_id":"run-1","state":"running"}]}'


def head_of(text: String) -> String:
    return String(text[byte=0 : text.byte_length() - 1])


def fails(text: String) -> Bool:
    try:
        _ = Hello.decode(text)
    except e:
        return True
    return False


def reply_fails(text: String) -> Bool:
    try:
        _ = HelloReply.decode(text)
    except e:
        return True
    return False


def welcome() -> Welcome:
    return Welcome(1, 9, 5000, 15000, "builders", "s3cret-0", False, None)


def refusal_of(w: Welcome) -> ValidationError:
    try:
        w.validate()
    except e:
        return e
    return ValidationError("", Rule.Empty, "accepted")


def expect_welcome(w: Welcome, field: String, rule: Rule) raises:
    var e = refusal_of(w)
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, field + ": " + String(e.rule))
    assert_equal(e.code, INVALID_WELCOME)


def refused_error(r: Refused) -> ValidationError:
    try:
        r.validate()
    except e:
        return e
    return ValidationError("", Rule.Empty, "accepted")


def expect_refused(r: Refused, field: String, rule: Rule) raises:
    var e = refused_error(r)
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, field + ": " + String(e.rule))
    assert_equal(e.code, INVALID_WELCOME)


def test_the_fixture_hellos_round_trip_to_their_exact_text() raises:
    """The full hello (every optional member set), the minimal hello and the
    native hello of the shared fixtures decode, validate and encode back to
    the same text, member for member in declaration order."""
    for text in [fx_hello(), fx_hello_minimal(), fx_hello_native()]:
        var h = Hello.decode(text)
        h.validate()
        assert_equal(h.encode(), text)


def test_the_full_hello_reads_every_member() raises:
    """Every member of the full fixture hello reads into its field: the
    instance, the shape and its accelerator, the devices, the held runs in
    each state, the identity and the four optional facts."""
    var h = Hello.decode(fx_hello())
    assert_true(h.protocol == ProtocolRange(1, 1))
    assert_equal(h.host_id, "builder-01")
    assert_equal(h.pool, "builders")
    assert_true(h.instance.value() == InstanceIdentity("aws", "i-0abc123def"))
    assert_equal(h.shape.gpus, 2)
    assert_equal(h.shape.max_leases.value(), 8)
    assert_equal(h.shape.accelerator.value().variant_spelling.value(), "nvidia-a100-sxm4-80gb")
    assert_equal(len(h.gpu_devices), 2)
    assert_equal(h.gpu_devices[1].index, 1)
    assert_equal(len(h.held), 4)
    assert_true(h.held[2].state == HeldState.ExitedUnacked)
    assert_true(h.held[3].state == HeldState.Unknown)
    assert_equal(h.identity.value().document, '{"instanceId":"i-0abc123def"}\n')
    assert_equal(h.identity.value().signature, "c2lnbmF0dXJl")
    assert_equal(h.agent_process.value(), "proc-0a1b2c3d")
    assert_equal(h.swap_bytes.value(), 8589934592)
    assert_true(h.zswap.value())
    assert_false(h.compressor.value())
    assert_equal(h.agent_start_secs.value(), 1000000)
    assert_true(h.phase == Phase.Serving)
    assert_equal(h.labels.get("rack").value(), "r1")


def test_hello_wire_form() raises:
    """A hello with an instance, a shape with a class and a lease cap, and a
    device writes exactly the members the Rust type writes, in order, with no
    `disk_bytes`, `accelerator`, `identity` or optional fact."""
    var devices = List[GpuDevice]()
    devices.append(GpuDevice(0, "GPU-1", "A100", UInt64(1) << 36))
    var runs = List[HeldRun]()
    runs.append(HeldRun("run-1", HeldState.Running))
    var caps = TextMap()
    _ = caps.insert("os", "macos")
    var labels = TextMap()
    _ = labels.insert("rack", "r1")
    var h = Hello(
        ProtocolRange(1, 1),
        "mac-01",
        "builders",
        "0.1.0",
        Optional[InstanceIdentity](InstanceIdentity("aws", "i-0abc")),
        WireShape(8000, UInt64(1) << 34, 1, 0, Optional[String]("nvidia-a100"), Optional[UInt64](4), None),
        caps^,
        devices^,
        labels^,
        Phase.Serving,
        runs^,
        None,
        None,
        None,
        None,
        None,
        None,
    )
    assert_equal(
        h.encode(),
        '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0",'
        '"instance":{"provider":"aws","instance_id":"i-0abc"},'
        '"shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":1,"gpu_class":"nvidia-a100","max_leases":4},'
        '"capabilities":{"os":"macos"},'
        '"gpu_devices":[{"index":0,"uuid":"GPU-1","model":"A100","memory_bytes":68719476736}],'
        '"labels":{"rack":"r1"},"phase":"serving","held":[{"run_id":"run-1","state":"running"}]}',
    )
    var back = Hello.decode(h.encode())
    assert_equal(back.encode(), h.encode())
    h.validate()


def test_minimal_hello_takes_defaults() raises:
    """A hello with only its required fields decodes with no capabilities,
    devices, labels, held runs, instance or lease cap, the protocol range of
    major 1 alone and every optional fact none."""
    var h = Hello.decode(
        '{"host_id":"a","pool":"p","agent_version":"1","shape":{"cpu_millis":1,"memory_bytes":2,"gpus":0},"phase":"serving"}'
    )
    assert_true(len(h.capabilities) == 0 and len(h.labels) == 0)
    assert_true(len(h.held) == 0 and len(h.gpu_devices) == 0)
    assert_false(Bool(h.shape.gpu_class))
    assert_false(Bool(h.shape.max_leases))
    assert_false(Bool(h.shape.accelerator))
    assert_false(Bool(h.accelerator()))
    assert_false(Bool(h.instance))
    assert_false(Bool(h.identity))
    assert_false(Bool(h.agent_process) or Bool(h.swap_bytes) or Bool(h.zswap) or Bool(h.compressor))
    assert_false(Bool(h.agent_start_secs))
    assert_true(h.protocol == ProtocolRange(1, 1))
    h.validate()


def test_unknown_members_are_ignored_and_malformed_ones_refused() raises:
    """A member the type does not name is ignored at the top and inside the
    shape and the protocol range; a `null` for a member that has a default,
    a member of the wrong type, a missing required member and a repeated
    member are refused."""
    var base = fx_hello_minimal()
    var h = Hello.decode(
        '{"future":{"any":["thing"]},' + String(base[byte=1:])
    )
    assert_equal(h.encode(), base)
    h = Hello.decode(base.replace('"gpus":0', '"gpus":0,"future":1').replace('"max":1', '"max":1,"future":[]'))
    assert_equal(h.encode(), base)
    assert_true(fails(base.replace('"capabilities":{}', '"capabilities":null')))
    assert_true(fails(base.replace('"held":[]', '"held":null')))
    assert_true(fails(base.replace('"gpu_devices":[]', '"gpu_devices":{}')))
    assert_true(fails(base.replace('"protocol":{"min":1,"max":1}', '"protocol":null')))
    assert_true(fails(base.replace('"labels":{}', '"labels":{"a":1}')))
    assert_true(fails(base.replace('"phase":"serving"', '"phase":1')))
    assert_true(fails(base.replace('"host_id":"mac-01",', "")))
    assert_true(fails(base.replace('"pool":"builders",', "")))
    assert_true(fails(base.replace('"shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},', "")))
    assert_true(fails(base.replace('"phase":"serving"', "")))
    assert_true(fails(base.replace('"pool":"builders",', '"pool":"builders","pool":"x",')))
    assert_true(fails("[]"))
    assert_true(fails('{"host_id":'))
    assert_true(fails(base.replace('"held":[]', '"held":[1]')))
    assert_true(fails(base.replace('"gpus":0', '"gpus":0,"accelerator":{"vendor":"v"}')))
    assert_true(fails(head_of(base) + ',"instance":{"provider":"aws"}}'))
    assert_true(fails(head_of(base) + ',"identity":{"document":"d"}}'))
    assert_true(fails(head_of(base) + ',"swap_bytes":-1}'))
    assert_true(fails(head_of(base) + ',"zswap":"y"}'))


def test_an_unknown_phase_reads_quarantined() raises:
    """A phase text this version does not know reads as quarantined in a
    hello, so the hello still decodes."""
    var h = Hello.decode(fx_hello_minimal().replace('"phase":"serving"', '"phase":"hibernating"'))
    assert_true(h.phase == Phase.Quarantined)
    assert_true(Hello.decode(fx_hello_minimal().replace('"phase":"serving"', '"phase":"tainted"')).phase == Phase.Tainted)


def test_old_wire_fixtures_still_decode() raises:
    """The hellos of the releases before the identity and the swap facts (one
    written by the agent's default flags) decode, validate, have no identity
    and none of the later members, and encode to text that reads back the
    same."""
    for text in [fx_v0135(), fx_default_hello(), fx_v0208_per_job()]:
        var h = Hello.decode(text)
        h.validate()
        assert_false(Bool(h.identity))
        assert_false(Bool(h.swap_bytes) or Bool(h.zswap) or Bool(h.compressor) or Bool(h.agent_process))
        var out = h.encode()
        assert_false("identity" in out or "swap_bytes" in out or "zswap" in out or "compressor" in out)
        assert_equal(Hello.decode(out).encode(), out)
    var old = Hello.decode(fx_v0135())
    assert_equal(old.instance.value().instance_id, "i-0abc")
    assert_equal(old.shape.max_leases.value(), 4)
    var derived = Hello.decode(fx_default_hello())
    assert_equal(derived.shape.accelerator.value().model, "apple-m")
    assert_equal(derived.capabilities.get("os_version").value(), "26")


def test_the_identity_wire_form() raises:
    """A hello's identity is written as the object `{"document","signature"}`
    beside the other members, both texts as given (a document over several
    lines, an empty signature), and reads back the same."""
    var h = Hello.decode(fx_hello_minimal())
    h.identity = Optional[SignedIdentity](SignedIdentity('{\n  "instanceId" : "i-0abc"\n}', ""))
    var text = h.encode()
    assert_true('"identity":{"document":"{\\n  \\"instanceId\\" : \\"i-0abc\\"\\n}","signature":""}' in text)
    var back = Hello.decode(text)
    assert_true(back.identity.value() == h.identity.value())
    assert_equal(back.encode(), text)


def test_a_malformed_identity_does_not_decode() raises:
    """An identity without its `signature` or `document`, whose fields are not
    texts, or that is not an object is a decode error; a `null` identity
    reads as none."""
    var base = fx_hello_minimal()
    var head = head_of(base)
    for bad in [
        '{"document":"d"}',
        '{"signature":"s"}',
        '{"document":1,"signature":"s"}',
        '"d"',
    ]:
        assert_true(fails(head + ',"identity":' + String(bad) + "}"), bad)
    assert_false(Bool(Hello.decode(head + ',"identity":null}').identity))


def test_the_optional_facts_are_left_out_when_none_and_written_when_set() raises:
    """A hello without the swap size, zswap, compressor, agent process or
    start time writes none of those keys; with each set (zero and `false`
    included) it writes the key and reads back the same value."""
    var h = Hello.decode(fx_hello_minimal())
    var text = h.encode()
    assert_false("swap_bytes" in text or "zswap" in text or "compressor" in text)
    assert_false("agent_process" in text or "agent_start_secs" in text or "instance" in text)
    h.swap_bytes = Optional[UInt64](0)
    h.zswap = Optional[Bool](False)
    h.compressor = Optional[Bool](False)
    h.agent_start_secs = Optional[UInt64](0)
    text = h.encode()
    assert_true('"swap_bytes":0,"zswap":false,"compressor":false,"agent_start_secs":0}' in text)
    var back = Hello.decode(text)
    assert_equal(back.swap_bytes.value(), 0)
    assert_false(back.zswap.value())
    assert_false(back.compressor.value())
    assert_equal(back.agent_start_secs.value(), 0)
    h.zswap = Optional[Bool](True)
    h.compressor = Optional[Bool](True)
    assert_true('"zswap":true,"compressor":true' in h.encode())
    assert_true(Hello.decode(h.encode()).zswap.value())


def test_a_previous_release_hello_gives_a_shape_and_validates() raises:
    """The previous release's hello (no swap facts, a native Mac) decodes and
    validates; with `full-disk-access` added in each of its three states it
    still validates and round-trips with the entry kept."""
    var old = Hello.decode(fx_v0208_native())
    old.validate()
    assert_false(old.capabilities.contains("full-disk-access"))
    assert_equal(old.to_shape().capabilities().get("os").value(), "macos")
    for state in ["granted", "not-granted", "undetermined"]:
        var h = old.copy()
        _ = h.capabilities.insert("full-disk-access", String(state))
        h.validate()
        var back = Hello.decode(h.encode())
        assert_equal(back.capabilities.get("full-disk-access").value(), state)
        assert_true(back.capabilities.get("arch").value() == old.capabilities.get("arch").value())


def test_old_hello_with_gpu_class_still_registers() raises:
    """A hello from an agent that predates `shape.accelerator` decodes and
    validates, and `accelerator()` derives the family, the count and the
    variant's nominal 80 GiB for a class the table knows, and the least device
    memory for a class it does not."""
    var gib = UInt64(1) << 30
    var known = Hello.decode(old_gpu_hello("nvidia-a100-sxm4-80gb", 80 * gib, 79 * gib))
    assert_false(Bool(known.shape.accelerator))
    known.validate()
    var found = known.accelerator().value().copy()
    assert_equal(found.vendor.as_str(), "nvidia")
    assert_equal(found.model.as_str(), "nvidia-a100")
    assert_equal(found.variant.value().as_str(), "nvidia-a100-sxm4-80gb")
    assert_equal(found.count, 2)
    assert_equal(found.memory_per_device.value(), 80 * gib)
    var unknown = Hello.decode(old_gpu_hello("nvidia-zz9000", 48 * gib, 40 * gib))
    unknown.validate()
    found = unknown.accelerator().value().copy()
    assert_equal(found.model.as_str(), "nvidia-zz9000")
    assert_false(Bool(found.variant))
    assert_equal(found.count, 2)
    assert_equal(found.memory_per_device.value(), 40 * gib)
    var sent = WireAccelerator("nvidia", "nvidia-zz9000", None, 2, Optional[UInt64](40 * gib))
    assert_true(unknown.shape.wire_accelerator(unknown.gpu_devices).value() == sent)


def old_gpu_hello(class_: String, first: UInt64, second: UInt64) -> String:
    return (
        '{"host_id":"a","pool":"p","agent_version":"1",'
        '"shape":{"cpu_millis":1,"memory_bytes":2,"gpus":2,"gpu_class":"'
        + class_
        + '"},"gpu_devices":[{"index":0,"uuid":"GPU-0","model":"X","memory_bytes":'
        + String(first)
        + '},{"index":1,"uuid":"GPU-1","model":"X","memory_bytes":'
        + String(second)
        + '}],"phase":"serving"}'
    )


def test_a_welcome_reads_and_writes_its_members() raises:
    """A welcome writes the members in order and reads them back; the fixture
    texts (with and without `dispatch_poll` and the silence limit) decode as a
    reply, and the reply writes the same text."""
    var w = welcome()
    assert_equal(
        w.encode(),
        '{"protocol":1,"epoch":9,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"builders","session":"s3cret-0"}',
    )
    assert_true(Welcome.decode(w.encode()) == w)
    assert_equal(HelloReply.decode(fx_welcome()).encode(), fx_welcome())
    assert_equal(HelloReply.decode(fx_welcome_minimal()).encode(), fx_welcome_minimal())
    var full = HelloReply.decode(fx_welcome()).welcome.value().copy()
    assert_true(full.dispatch_poll)
    assert_equal(full.silence_limit_ms.value(), 600000)
    assert_equal(full.epoch, 9)
    full.validate()


def test_minimal_welcome_takes_defaults() raises:
    """A welcome with no `protocol` names major 1, with no `session` an empty
    one (which `validate` then refuses), no `dispatch_poll` is false and no
    silence limit is none; `null` for an optional limit is none."""
    var w = Welcome.decode('{"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p"}')
    assert_equal(w.protocol, 1)
    assert_equal(w.session, "")
    assert_false(w.dispatch_poll)
    assert_false(Bool(w.silence_limit_ms))
    expect_welcome(w, "session", Rule.Empty)
    assert_false(Bool(Welcome.decode('{"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p","silence_limit_ms":null}').silence_limit_ms))
    for bad in [
        '{"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p"}',
        '{"epoch":1,"grace_ms":15000,"pool":"p"}',
        '{"epoch":1,"heartbeat_interval_ms":5000,"pool":"p"}',
        '{"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000}',
        '{"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p","protocol":null}',
        '{"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p","session":null}',
        '{"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p","dispatch_poll":null}',
        '{"epoch":-1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"p"}',
        "[]",
    ]:
        var got = False
        try:
            _ = Welcome.decode(String(bad))
        except e:
            got = True
        assert_true(got, bad)


def test_a_welcome_with_a_limit_carries_it_by_name() raises:
    """A silence limit is written under its name after the other members and
    reads back as itself, bare and inside a reply."""
    var w = welcome()
    w.silence_limit_ms = Optional[UInt64](1800000)
    assert_true(w.encode().endswith('"session":"s3cret-0","silence_limit_ms":1800000}'))
    assert_equal(Welcome.decode(w.encode()).silence_limit_ms.value(), 1800000)
    var reply = HelloReply.of_welcome(w.copy())
    assert_true('"silence_limit_ms":1800000' in reply.encode())
    assert_equal(HelloReply.decode(reply.encode()).welcome.value().silence_limit_ms.value(), 1800000)
    w.dispatch_poll = True
    assert_true('"session":"s3cret-0","dispatch_poll":true,"silence_limit_ms":1800000}' in w.encode())


def test_a_welcome_never_prints_its_session() raises:
    """The `{:?}` text of a welcome, bare and inside a reply, names every
    field but shows the session as `..`; text in the pool is escaped as Rust
    escapes it."""
    var w = welcome()
    w.silence_limit_ms = Optional[UInt64](1800000)
    var text = String(w)
    assert_equal(
        text,
        'Welcome { protocol: 1, epoch: 9, heartbeat_interval_ms: 5000, grace_ms: 15000, pool: "builders", '
        'session: "..", dispatch_poll: false, silence_limit_ms: Some(1800000) }',
    )
    assert_false("s3cret" in text)
    assert_false("s3cret" in String(HelloReply.of_welcome(w.copy())))
    assert_true(String(HelloReply.of_welcome(w.copy())).startswith("Welcome(Welcome { protocol: 1"))
    var odd = welcome()
    odd.pool = 'a"b\\c\nd\re\tf\x01g\x1fh\x7fi\u00e9'
    odd.dispatch_poll = True
    assert_equal(
        String(odd),
        'Welcome { protocol: 1, epoch: 9, heartbeat_interval_ms: 5000, grace_ms: 15000, '
        'pool: "a\\"b\\\\c\\nd\\re\\tf\\u{1}g\\u{1f}h\\u{7f}i\u00e9", session: "..", dispatch_poll: true, silence_limit_ms: None }',
    )


def test_a_welcome_is_checked_before_the_agent_acts_on_it() raises:
    """A welcome with a protocol the agent does not speak, an interval outside
    its range, a grace outside its range or not above two intervals, a bad
    pool or session, or a silence limit outside its range is refused naming
    the field; the edges pass."""
    welcome().validate()
    var w = welcome()
    w.protocol = 0
    expect_welcome(w, "protocol", Rule.OutOfRange)
    w.protocol = 2
    expect_welcome(w, "protocol", Rule.OutOfRange)
    w = welcome()
    w.heartbeat_interval_ms = MIN_HEARTBEAT_INTERVAL_MS - 1
    expect_welcome(w, "heartbeat_interval_ms", Rule.OutOfRange)
    w.heartbeat_interval_ms = MAX_HEARTBEAT_INTERVAL_MS + 1
    expect_welcome(w, "heartbeat_interval_ms", Rule.OutOfRange)
    w.heartbeat_interval_ms = MIN_HEARTBEAT_INTERVAL_MS
    w.grace_ms = 0
    expect_welcome(w, "grace_ms", Rule.OutOfRange)
    w.grace_ms = MAX_GRACE_MS + 1
    expect_welcome(w, "grace_ms", Rule.OutOfRange)
    w.grace_ms = MAX_GRACE_MS
    w.validate()
    w = welcome()
    w.grace_ms = 10000
    expect_welcome(w, "grace_ms", Rule.Inconsistent)
    w.grace_ms = 10001
    w.validate()
    w = welcome()
    w.pool = "a b"
    expect_welcome(w, "pool", Rule.BadChars)
    w = welcome()
    w.session = String("s") * (MAX_SESSION_LEN + 1)
    expect_welcome(w, "session", Rule.TooLong)
    w.session = String("s") * MAX_SESSION_LEN
    w.validate()
    w.session = "a b"
    expect_welcome(w, "session", Rule.BadChars)


def test_a_limit_out_of_its_range_is_refused() raises:
    """The silence limit's floor and cap pass, one millisecond past either is
    refused naming the field, as is a zero; no limit passes."""
    var w = welcome()
    w.silence_limit_ms = Optional[UInt64](MIN_SILENCE_LIMIT_MS)
    w.validate()
    w.silence_limit_ms = Optional[UInt64](MAX_SILENCE_LIMIT_MS)
    w.validate()
    for bad in [UInt64(0), MIN_SILENCE_LIMIT_MS - 1, MAX_SILENCE_LIMIT_MS + 1]:
        w.silence_limit_ms = Optional[UInt64](bad)
        expect_welcome(w, "silence_limit_ms", Rule.OutOfRange)
    assert_equal(MIN_SILENCE_LIMIT_MS, 600000)
    assert_equal(MAX_SILENCE_LIMIT_MS, 604800000)


def test_welcome_equality_compares_every_field() raises:
    """Two welcomes are equal exactly when every field is."""
    assert_true(welcome() == welcome())
    var w = welcome()
    w.protocol = 2
    assert_true(w != welcome())
    w = welcome()
    w.epoch = 1
    assert_true(w != welcome())
    w = welcome()
    w.heartbeat_interval_ms = 1
    assert_true(w != welcome())
    w = welcome()
    w.grace_ms = 1
    assert_true(w != welcome())
    w = welcome()
    w.pool = "x"
    assert_true(w != welcome())
    w = welcome()
    w.session = "x"
    assert_true(w != welcome())
    w = welcome()
    w.dispatch_poll = True
    assert_true(w != welcome())
    w = welcome()
    w.silence_limit_ms = Optional[UInt64](1)
    assert_true(w != welcome())


def full_refusal() -> Refused:
    return Refused("host-contract", Optional[ProtocolRange](ProtocolRange(2, 3)), Optional[String]("runtime"), Optional[String]("no-runtime"))


def test_a_refusal_reads_and_writes_its_members() raises:
    """The full and the minimal refusal fixtures decode and write back to the
    same text, a refusal written bare has no `type`, and every optional member
    left out reads as none."""
    assert_equal(HelloReply.decode(fx_refused()).encode(), fx_refused())
    assert_equal(HelloReply.decode(fx_refused_minimal()).encode(), fx_refused_minimal())
    var r = full_refusal()
    assert_equal(r.encode(), '{"code":"host-contract","supported":{"min":2,"max":3},"field":"runtime","reason":"no-runtime"}')
    assert_true(Refused.decode(r.encode()) == r)
    var bare = Refused.decode('{"code":"host-live","supported":null,"field":null,"reason":null}')
    assert_false(Bool(bare.supported) or Bool(bare.field) or Bool(bare.reason))
    assert_equal(bare.encode(), '{"code":"host-live"}')
    assert_true(bare != r)
    var got = False
    try:
        _ = Refused.decode('{"supported":{"min":1,"max":1}}')
    except e:
        got = True
    assert_true(got)


def test_a_refusal_is_checked() raises:
    """A refusal with a code, field or reason that is empty, too long or not
    an id, or a protocol range that is empty, is refused naming the field; a
    good one passes."""
    full_refusal().validate()
    Refused("host-live", None, None, None).validate()
    var r = Refused("", None, None, None)
    expect_refused(r, "code", Rule.Empty)
    r.code = String("c") * (MAX_CODE_LEN + 1)
    expect_refused(r, "code", Rule.TooLong)
    r.code = "a b"
    expect_refused(r, "code", Rule.BadChars)
    r = full_refusal()
    r.field = Optional[String](String("f") * (MAX_CAPABILITY_KEY_LEN + 1))
    expect_refused(r, "field", Rule.TooLong)
    r = full_refusal()
    r.reason = Optional[String](String("f") * (MAX_CODE_LEN + 1))
    expect_refused(r, "reason", Rule.TooLong)
    r = full_refusal()
    r.supported = Optional[ProtocolRange](ProtocolRange(3, 2))
    expect_refused(r, "supported", Rule.OutOfRange)
    r.supported = Optional[ProtocolRange](ProtocolRange(0, 1))
    expect_refused(r, "supported", Rule.OutOfRange)
    assert_true(full_refusal() != Refused("host-contract", Optional[ProtocolRange](ProtocolRange(2, 4)), Optional[String]("runtime"), Optional[String]("no-runtime")))
    assert_true(full_refusal() != Refused("host-contract", Optional[ProtocolRange](ProtocolRange(2, 3)), Optional[String]("exec"), Optional[String]("no-runtime")))
    assert_true(full_refusal() != Refused("host-contract", Optional[ProtocolRange](ProtocolRange(2, 3)), Optional[String]("runtime"), Optional[String]("x")))


def test_welcome_and_hello_reply_wire_forms() raises:
    """A welcome is written bare; as a reply it is the same members after
    `"type":"welcome"`; a refusal with the supported range is `"type":"refused"`
    and its members, and a bare refusal only the code."""
    assert_equal(
        HelloReply.of_welcome(welcome()).encode(),
        '{"type":"welcome","protocol":1,"epoch":9,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"builders","session":"s3cret-0"}',
    )
    var refused = Refused("unsupported-protocol", Optional[ProtocolRange](ProtocolRange(2, 3)), None, None)
    assert_equal(
        HelloReply.of_refused(refused.copy()).encode(),
        '{"type":"refused","code":"unsupported-protocol","supported":{"min":2,"max":3}}',
    )
    assert_equal(HelloReply.of_refused(Refused("host-live", None, None, None)).encode(), '{"type":"refused","code":"host-live"}')
    var back = HelloReply.decode(HelloReply.of_refused(refused.copy()).encode())
    assert_true(back.kind == HelloReply.REFUSED)
    assert_true(back.refused.value() == refused)
    assert_false(Bool(back.welcome))
    var w = HelloReply.decode(HelloReply.of_welcome(welcome()).encode())
    assert_true(w.kind == HelloReply.WELCOME)
    assert_true(w.welcome.value() == welcome())
    assert_false(Bool(w.refused))


def test_hello_reply_of_unknown_type_is_an_error() raises:
    """A hello reply of an unknown `type`, with no `type`, with a `type` that
    is not a text, or that is not an object fails to decode; extra members are
    ignored."""
    assert_true(reply_fails('{"type":"maybe"}'))
    assert_true(reply_fails('{"epoch":1}'))
    assert_true(reply_fails('{"type":1,"epoch":1}'))
    assert_true(reply_fails("[]"))
    assert_true(reply_fails('{"type":"welcome"}'))
    assert_true(reply_fails('{"type":"refused"}'))
    var ok = HelloReply.decode(fx_welcome().replace('"type":"welcome"', '"type":"welcome","future":[1]'))
    assert_equal(ok.encode(), fx_welcome())
    var message = String()
    try:
        _ = HelloReply.decode('{"type":"maybe"}')
    except e:
        message = String(e)
    assert_true("maybe" in message)


def test_a_reply_is_checked_as_whichever_answer_it_is() raises:
    """`validate` of a reply checks a welcome as a welcome and a refusal as a
    refusal, each under its own field and the welcome code."""
    HelloReply.of_welcome(welcome()).validate()
    HelloReply.of_refused(full_refusal()).validate()
    var w = welcome()
    w.pool = "a b"
    var got = False
    try:
        HelloReply.of_welcome(w^).validate()
    except e:
        got = True
        assert_equal(String(e.field), "pool")
    assert_true(got)
    got = False
    try:
        HelloReply.of_refused(Refused("", None, None, None)).validate()
    except e:
        got = True
        assert_equal(String(e.field), "code")
        assert_equal(e.code, INVALID_WELCOME)
    assert_true(got)


def test_a_refusal_prints_its_fields() raises:
    """A refused reply prints its code, supported range, field and reason as
    Rust's `{:?}` does, and a bare refusal prints `None` for each."""
    assert_equal(
        String(HelloReply.of_refused(full_refusal())),
        'Refused(Refused { code: "host-contract", supported: Some(ProtocolRange { min: 2, max: 3 }), '
        'field: Some("runtime"), reason: Some("no-runtime") })',
    )
    assert_equal(
        String(HelloReply.of_refused(Refused("host-live", None, None, None))),
        'Refused(Refused { code: "host-live", supported: None, field: None, reason: None })',
    )


def test_an_instance_identity_reads_and_writes() raises:
    """An instance identity writes `provider` then `instance_id`, reads back,
    and a missing member or a non-text one is refused."""
    var id = InstanceIdentity("aws", "i-0abc")
    var buf = List[UInt8]()
    id.write_json(buf)
    assert_equal(String(unsafe_from_utf8=Span(buf)), '{"provider":"aws","instance_id":"i-0abc"}')
    assert_true(InstanceIdentity.from_json(parse_document('{"instance_id":"i","provider":"p","x":1}')) == InstanceIdentity("p", "i"))
    for bad in ['{"provider":"aws"}', '{"instance_id":"i"}', '{"provider":1,"instance_id":"i"}', "1"]:
        var got = False
        try:
            _ = InstanceIdentity.from_json(parse_document(String(bad)))
        except e:
            got = True
        assert_true(got, bad)


def test_a_held_run_reads_unknown_states_as_unknown() raises:
    """A held run in a hello whose state text this version does not know reads
    as `Unknown` and the hello still decodes."""
    var text = fx_hello_minimal().replace('"held":[]', '"held":[{"run_id":"a","state":"paused"},{"run_id":"b","state":"starting"}]')
    var h = Hello.decode(text)
    assert_true(h.held[0].state == HeldState.Unknown)
    assert_true(h.held[1].state == HeldState.Starting)
    assert_true('{"run_id":"a","state":"unknown"}' in h.encode())
    assert_true(fails(text.replace('"state":"starting"', '"state":3')))
    assert_true(fails(text.replace('"run_id":"b",', "")))


def main() raises:
    test_the_fixture_hellos_round_trip_to_their_exact_text()
    test_the_full_hello_reads_every_member()
    test_hello_wire_form()
    test_minimal_hello_takes_defaults()
    test_unknown_members_are_ignored_and_malformed_ones_refused()
    test_an_unknown_phase_reads_quarantined()
    test_old_wire_fixtures_still_decode()
    test_the_identity_wire_form()
    test_a_malformed_identity_does_not_decode()
    test_the_optional_facts_are_left_out_when_none_and_written_when_set()
    test_a_previous_release_hello_gives_a_shape_and_validates()
    test_old_hello_with_gpu_class_still_registers()
    test_a_welcome_reads_and_writes_its_members()
    test_minimal_welcome_takes_defaults()
    test_a_welcome_with_a_limit_carries_it_by_name()
    test_a_welcome_never_prints_its_session()
    test_a_welcome_is_checked_before_the_agent_acts_on_it()
    test_a_limit_out_of_its_range_is_refused()
    test_welcome_equality_compares_every_field()
    test_a_refusal_reads_and_writes_its_members()
    test_a_refusal_is_checked()
    test_welcome_and_hello_reply_wire_forms()
    test_hello_reply_of_unknown_type_is_an_error()
    test_a_reply_is_checked_as_whichever_answer_it_is()
    test_a_refusal_prints_its_fields()
    test_an_instance_identity_reads_and_writes()
    test_a_held_run_reads_unknown_states_as_unknown()
    print("test_hello_wire: PASS")
