# =============================================================================
# test_command_job.mojo: what `JobSpec.validate`, `require_pinned` and
# `fits_shape` refuse and accept for a container job: ids, image, arguments,
# mounts, limits, GPU indices, labels, scratch disk, the pin, and the text of
# an error.
#
# The port of the `JobSpec` parts of crates/js-agent-wire/tests/hostile_job.rs,
# hostile_refs.rs, disk.rs, errors.rs and pinned_image.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import TextMap
from js_wire.command import Command, JobSpec
from js_wire.error import Rule, ValidationError
from js_wire.limits import (
    MAX_ARG_LEN,
    MAX_ARGS,
    MAX_ARGS_TOTAL_BYTES,
    MAX_CPU_MILLIS,
    MAX_DISK_BYTES,
    MAX_DNS_LABEL_LEN,
    MAX_GPUS,
    MAX_ID_LEN,
    MAX_IMAGE_LEN,
    MAX_LABEL_KEY_LEN,
    MAX_LABEL_NAME_LEN,
    MAX_LABEL_VALUE_LEN,
    MAX_LABELS,
    MAX_MEMORY_BYTES,
    MAX_MOUNTS,
    MAX_PIDS,
    MAX_REL_LEN,
    MAX_ROOT_NAME_LEN,
    MAX_WALL_MS,
)
from js_wire.refusal import (
    IMAGE_DIGEST_REQUIRED,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_MOUNT,
    LIMITS_EXCEED_SHAPE,
    RESERVED_LABEL,
    WALL_TIME_NOT_POSITIVE,
)
from js_wire.shape import WireShape
from js_wire.vocab import Isolation, Limits, Mount

comptime DIGEST = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _long(n: Int) -> String:
    return String("a") * n


def _hex(n: Int) -> String:
    var digits = String("0123456789abcdef")
    var out = String()
    for i in range(n):
        var k = i % 16
        out += String(digits[byte=k : k + 1])
    return out^


def _map1(key: String, value: String) -> TextMap:
    var m = TextMap()
    _ = m.insert(key.copy(), value.copy())
    return m^


def _mount(root: String, rel: String, ro: Bool = False) -> Mount:
    return Mount(root.copy(), rel.copy(), ro)


def _job() -> JobSpec:
    var args = List[String]()
    args.append("make")
    args.append("all")
    var gpus = List[UInt32]()
    gpus.append(0)
    var mounts = List[Mount]()
    mounts.append(_mount("cache", "inputs/a", True))
    return JobSpec(
        "run-1",
        "1-1",
        Limits(2000, UInt64(1) << 30, None, Optional[UInt64](512), 60000),
        image=String("ubuntu:24.04@") + DIGEST,
        args=args^,
        gpu_indices=gpus^,
        mounts=mounts^,
        isolation=Isolation.Host,
        labels=_map1("team", "infra"),
        heartbeat_seq=7,
    )


def _fault(spec: JobSpec) -> Optional[ValidationError]:
    try:
        spec.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _pin_fault(spec: JobSpec) -> Optional[ValidationError]:
    try:
        spec.require_pinned()
    except e:
        return Optional[ValidationError](e)
    return None


def _shape_fault(spec: JobSpec, shape: WireShape) -> Optional[ValidationError]:
    try:
        spec.fits_shape(shape)
    except e:
        return Optional[ValidationError](e)
    return None


def _mount_fault(mount: Mount) -> Optional[ValidationError]:
    try:
        mount.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _same(f: Optional[ValidationError], field: StaticString, rule: Rule, code: StaticString) raises:
    assert_true(Bool(f))
    var e = f.value()
    assert_equal(String(e.field), String(field))
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(code))


def _refused(spec: JobSpec, field: StaticString, rule: Rule, code: StaticString = INVALID_JOB) raises:
    _same(_fault(spec), field, rule, code)


def _accepted(spec: JobSpec) raises:
    var f = _fault(spec)
    if f:
        print(String(f.value()))
    assert_true(not Bool(f))


def _refused_any(spec: JobSpec, field: StaticString, code: StaticString) raises:
    var f = _fault(spec)
    assert_true(Bool(f))
    assert_equal(String(f.value().field), String(field))
    assert_equal(String(f.value().code), String(code))


def _with_labels(var labels: TextMap) -> JobSpec:
    var j = _job()
    j.labels = labels^
    return j^


def _with_image(image: String) -> JobSpec:
    var j = _job()
    j.image = image.copy()
    return j^


def _with_mount(root: String, rel: String) -> JobSpec:
    var j = _job()
    j.mounts = List[Mount]()
    j.mounts.append(_mount(root, rel))
    return j^


def _label_key_fault(key: String) -> JobSpec:
    return _with_labels(_map1(key, "v"))


# ---- hostile_job.rs ---------------------------------------------------------


def test_reserved_label_on_a_start_is_refused() raises:
    """A label under the scheduler's prefix on a start is refused with its own
    code, for every spelling of the prefix a map can hold; a prefix with the
    wrong case is only a bad key."""
    var keys: List[String] = ["jobscheduler.dev/tenant", "jobscheduler.dev/anything", "jobscheduler.dev/"]
    for key in keys:
        _refused(_label_key_fault(key), "labels", Rule.Reserved, RESERVED_LABEL)
    _refused(_label_key_fault("JobScheduler.dev/tenant"), "labels", Rule.BadChars, INVALID_JOB)


def test_labels_are_bounded() raises:
    """More labels than the cap, an empty, long, upper-case, spaced or NUL
    key, and a long or out-of-alphabet value are refused; the caps themselves
    pass."""
    var many = TextMap()
    for i in range(MAX_LABELS + 1):
        _ = many.insert("k" + String(i), "v")
    _refused(_with_labels(many^), "labels", Rule.TooMany)
    var at_cap = TextMap()
    for i in range(MAX_LABELS):
        _ = at_cap.insert("k" + String(i), "v")
    _accepted(_with_labels(at_cap^))
    var keys: List[String] = ["", "A", "a b", "a" + chr(0) + "b", "-a", "a=b"]
    for key in keys:
        _refused_any(_label_key_fault(key), "labels", INVALID_JOB)
    _refused(_label_key_fault(_long(MAX_LABEL_KEY_LEN + 1)), "labels", Rule.TooLong)
    var key = _long(MAX_DNS_LABEL_LEN) + "." + _long(2) + "/" + _long(MAX_LABEL_KEY_LEN - MAX_DNS_LABEL_LEN - 4)
    _accepted(_with_labels(_map1(key, _long(MAX_LABEL_VALUE_LEN))))
    var values: List[String] = [_long(MAX_LABEL_VALUE_LEN + 1), "", "V", "a b", "a" + chr(0)]
    for value in values:
        _refused(_with_labels(_map1("k", value)), "labels", Rule.BadChars)


def test_run_and_lease_ids_are_bounded_and_path_free() raises:
    """A run id or lease id that is empty, too long, has a path, a NUL, a
    space, a leading dot or dash, or a non-ASCII letter is refused; the cap
    length passes."""
    var bad: List[String] = [
        "",
        "../../etc/cron.d/x",
        "a/b",
        "a" + chr(0),
        "a b",
        ".hidden",
        "-x",
        "_x",
        "\u00e9",
        "a\n",
    ]
    for id in bad:
        var j = _job()
        j.run_id = id.copy()
        _refused_any(j, "run_id", INVALID_JOB)
        var k = _job()
        k.lease_id = id.copy()
        _refused_any(k, "lease_id", INVALID_JOB)
    var long_run = _job()
    long_run.run_id = _long(MAX_ID_LEN + 1)
    _refused(long_run, "run_id", Rule.TooLong)
    var long_lease = _job()
    long_lease.lease_id = _long(MAX_ID_LEN + 1)
    _refused(long_lease, "lease_id", Rule.TooLong)
    var ok = _job()
    ok.run_id = _long(MAX_ID_LEN)
    ok.lease_id = "a.b_c-" + _long(MAX_ID_LEN - 6)
    _accepted(ok^)


def test_image_cannot_be_an_option_or_carry_shell_bytes() raises:
    """An image that starts with `-`, is empty, is too long, or holds a space,
    NUL, newline, quote, `;` or `$` is refused as `invalid-image`; real
    references pass."""
    var bad: List[String] = [
        "--privileged",
        "-v/:/host",
        "-",
        "a b",
        "a" + chr(0),
        "a\n",
        "a;rm",
        "a'b",
        "$x",
        "\u00e9",
    ]
    for image in bad:
        _refused_any(_with_image(image), "image", INVALID_IMAGE)
    _refused(_with_image(""), "image", Rule.Empty, INVALID_IMAGE)
    _refused(_with_image(_long(MAX_IMAGE_LEN + 1)), "image", Rule.TooLong, INVALID_IMAGE)
    var good: List[String] = [
        "ubuntu:24.04",
        "localhost:5000/team/img:1.2-rc_1",
        "ghcr.io/o/i@" + String(DIGEST),
        _long(MAX_IMAGE_LEN),
    ]
    for image in good:
        _accepted(_with_image(image))


def test_args_are_bounded() raises:
    """Argument count, each argument's length, NUL, and the total are bounded;
    the caps pass."""
    var many = _job()
    many.args = List[String]()
    for _ in range(MAX_ARGS + 1):
        many.args.append("a")
    _refused(many, "args", Rule.TooMany)
    var big = _job()
    big.args = List[String]()
    big.args.append(_long(MAX_ARG_LEN + 1))
    _refused(big, "args", Rule.TooLong)
    var nul = _job()
    nul.args = List[String]()
    nul.args.append("a" + chr(0) + "b")
    _refused(nul, "args", Rule.BadChars)
    var per = MAX_ARGS_TOTAL_BYTES // (MAX_ARG_LEN // 2)
    var total = _job()
    total.args = List[String]()
    for _ in range(per + 1):
        total.args.append(_long(MAX_ARG_LEN // 2))
    _refused(total, "args", Rule.TooLong)
    var ok = _job()
    ok.args = List[String]()
    for _ in range(per):
        ok.args.append(_long(MAX_ARG_LEN // 2))
    _accepted(ok)
    var cap = _job()
    cap.args = List[String]()
    for _ in range(MAX_ARGS):
        cap.args.append("a")
    _accepted(cap)
    var one = _job()
    one.args = List[String]()
    one.args.append(_long(MAX_ARG_LEN))
    _accepted(one)


def test_mounts_stay_under_a_named_root() raises:
    """A mount root name that is empty, long, holds `/`, `..`, NUL or a space
    is refused; so is a rel that is empty, absolute, climbing, holding NUL or
    too long; plain, dotted and nested paths pass; through a job the mount
    count is capped."""
    var roots: List[String] = ["", "a/b", "..", "a" + chr(0), "a b", "/etc", ".x"]
    for root in roots:
        _same(_mount_fault(_mount(root, "x")), "mounts.root_name", _rule_of_root(root), INVALID_MOUNT)
    _same(_mount_fault(_mount(_long(MAX_ROOT_NAME_LEN + 1), "x")), "mounts.root_name", Rule.TooLong, INVALID_MOUNT)
    var escapes: List[String] = ["/etc", "/", "../x", "a/../../b", "..", "a/..", "a/../b"]
    for rel in escapes:
        _same(_mount_fault(_mount("cache", rel)), "mounts.rel", Rule.Escapes, INVALID_MOUNT)
    var empties: List[String] = [".", "./", "./.", "./a/b", "a/./b", "a//b", "a/", "a/."]
    for rel in empties:
        _same(_mount_fault(_mount("cache", rel)), "mounts.rel", Rule.Empty, INVALID_MOUNT)
    var chars: List[String] = ["a:b", "a,b", "x:/host:rw", "a\nb", "a\tb", "a\x7f", "a\\b", "\\", "a" + chr(0) + "b"]
    for rel in chars:
        _same(_mount_fault(_mount("cache", rel)), "mounts.rel", Rule.BadChars, INVALID_MOUNT)
    _same(_mount_fault(_mount("cache", "")), "mounts.rel", Rule.Empty, INVALID_MOUNT)
    _same(_mount_fault(_mount("cache", _long(MAX_REL_LEN + 1))), "mounts.rel", Rule.TooLong, INVALID_MOUNT)
    var good: List[String] = ["a", "a/b", "a.b/c", "a..b", "..a", "a.", ".a/b", _long(MAX_REL_LEN)]
    for rel in good:
        assert_true(not Bool(_mount_fault(_mount("cache", rel))))
    _refused(_with_mount("cache", "../x"), "mounts.rel", Rule.Escapes, INVALID_MOUNT)
    var over = _job()
    over.mounts = List[Mount]()
    for i in range(MAX_MOUNTS + 1):
        over.mounts.append(_mount("cache", "m" + String(i)))
    _refused(over, "mounts", Rule.TooMany, INVALID_MOUNT)
    var ok = _job()
    ok.mounts = List[Mount]()
    for i in range(MAX_MOUNTS):
        ok.mounts.append(_mount("cache", "m" + String(i)))
    _accepted(ok)


def _rule_of_root(root: String) -> Rule:
    if root.byte_length() == 0:
        return Rule.Empty
    return Rule.BadChars


def test_limits_have_ranges() raises:
    """Zero cpu or memory, `pids: 0`, and each value above its cap are
    refused, a zero wall time with its own code and a too-long one with the
    generic code; the caps pass."""
    var a = _job()
    a.limits.cpu_millis = 0
    _refused(a, "limits.cpu_millis", Rule.OutOfRange)
    var b = _job()
    b.limits.cpu_millis = MAX_CPU_MILLIS + 1
    _refused(b, "limits.cpu_millis", Rule.OutOfRange)
    var c = _job()
    c.limits.memory_bytes = 0
    _refused(c, "limits.memory_bytes", Rule.OutOfRange)
    var d = _job()
    d.limits.memory_bytes = MAX_MEMORY_BYTES + 1
    _refused(d, "limits.memory_bytes", Rule.OutOfRange)
    var e = _job()
    e.limits.pids = Optional[UInt64](0)
    _refused(e, "limits.pids", Rule.OutOfRange)
    var f = _job()
    f.limits.pids = Optional[UInt64](MAX_PIDS + 1)
    _refused(f, "limits.pids", Rule.OutOfRange)
    var g = _job()
    g.limits.wall_ms = MAX_WALL_MS + 1
    _refused(g, "limits.wall_ms", Rule.OutOfRange)
    var h = _job()
    h.limits.cpu_millis = UInt64(18446744073709551615)
    _refused(h, "limits.cpu_millis", Rule.OutOfRange)
    var zero = _job()
    zero.limits.wall_ms = 0
    _refused(zero, "limits.wall_ms", Rule.OutOfRange, WALL_TIME_NOT_POSITIVE)
    var caps = _job()
    caps.limits.cpu_millis = MAX_CPU_MILLIS
    caps.limits.memory_bytes = MAX_MEMORY_BYTES
    caps.limits.pids = Optional[UInt64](MAX_PIDS)
    caps.limits.wall_ms = MAX_WALL_MS
    _accepted(caps)
    var low = _job()
    low.limits.wall_ms = 1
    low.limits.pids = Optional[UInt64](1)
    low.limits.cpu_millis = 1
    low.limits.memory_bytes = 1
    _accepted(low)
    low.limits.pids = None
    _accepted(low)


def test_caps_leave_room_to_sum() raises:
    """The caps leave room to sum 2^18 hosts' or jobs' values in a `u64`, and
    the disk cap is the 2^46 - 1 the design names."""
    var room = UInt64(18446744073709551615) >> 18
    assert_true(MAX_CPU_MILLIS <= room)
    assert_true(MAX_MEMORY_BYTES <= room)
    assert_true(MAX_WALL_MS <= room)
    assert_true(MAX_DISK_BYTES <= room)
    assert_equal(MAX_DISK_BYTES, (UInt64(1) << 46) - 1)


def test_gpu_indices_are_bounded() raises:
    """Duplicate GPU indices, more indices than the cap and an index above the
    cap are refused; the cap passes."""
    var dup = _job()
    dup.gpu_indices = List[UInt32]()
    dup.gpu_indices.append(1)
    dup.gpu_indices.append(2)
    dup.gpu_indices.append(1)
    _refused(dup, "gpu_indices", Rule.Duplicate)
    var many = _job()
    many.gpu_indices = List[UInt32]()
    for i in range(Int(MAX_GPUS) + 1):
        many.gpu_indices.append(UInt32(i))
    _refused(many, "gpu_indices", Rule.TooMany)
    var indices: List[UInt32] = [UInt32(MAX_GPUS), UInt32(4000000000), UInt32(4294967295)]
    for index in indices:
        var j = _job()
        j.gpu_indices = List[UInt32]()
        j.gpu_indices.append(index)
        _refused(j, "gpu_indices", Rule.OutOfRange)
    var ok = _job()
    ok.gpu_indices = List[UInt32]()
    for i in range(Int(MAX_GPUS)):
        ok.gpu_indices.append(UInt32(i))
    assert_equal(Int(ok.gpu_indices[len(ok.gpu_indices) - 1]), Int(MAX_GPUS) - 1)
    _accepted(ok)
    ok.gpu_indices.clear()
    _accepted(ok)


def _shape(cpu: UInt64, memory: UInt64, gpus: UInt64, disk: UInt64 = 0) -> WireShape:
    return WireShape(cpu, memory, gpus, disk, None, None, None)


def test_limits_are_checked_against_a_shape() raises:
    """A job whose cpu, memory or GPU count exceeds the shape it is checked
    against is refused with the limits-exceed-shape code; equal passes."""
    var spec = _job()
    var cpu = spec.limits.cpu_millis
    var memory = spec.limits.memory_bytes
    assert_true(not Bool(_shape_fault(spec, _shape(cpu, memory, 1))))
    _same(_shape_fault(spec, _shape(cpu - 1, memory, 1)), "limits", Rule.Inconsistent, LIMITS_EXCEED_SHAPE)
    _same(_shape_fault(spec, _shape(cpu, memory - 1, 1)), "limits", Rule.Inconsistent, LIMITS_EXCEED_SHAPE)
    _same(_shape_fault(spec, _shape(cpu, memory, 0)), "limits", Rule.Inconsistent, LIMITS_EXCEED_SHAPE)


def test_fits_shape_disk_refusal_is_limits_exceed_shape() raises:
    """A job that needs more disk than the shape has is refused
    `limits-exceed-shape`, equal disk passes, and a job with no `disk_bytes`
    passes a shape of any disk, including none."""
    var spec = _job()
    spec.limits.disk_bytes = Optional[UInt64](1000)
    var cpu = spec.limits.cpu_millis
    var memory = spec.limits.memory_bytes
    assert_true(not Bool(_shape_fault(spec, _shape(cpu, memory, 1, 1000))))
    assert_true(not Bool(_shape_fault(spec, _shape(cpu, memory, 1, 1001))))
    _same(_shape_fault(spec, _shape(cpu, memory, 1, 999)), "limits", Rule.Inconsistent, LIMITS_EXCEED_SHAPE)
    _same(_shape_fault(spec, _shape(cpu, memory, 1, 0)), "limits", Rule.Inconsistent, LIMITS_EXCEED_SHAPE)
    spec.limits.disk_bytes = None
    assert_true(not Bool(_shape_fault(spec, _shape(cpu, memory, 1, 0))))
    assert_true(not Bool(_shape_fault(spec, _shape(cpu, memory, 1, 5))))


def test_commands_are_validated() raises:
    """A job stop with a bad job id is refused, an unknown command passes, and
    a job stop with a good id passes."""
    var ids: List[String] = ["../x", "", _long(MAX_ID_LEN + 1)]
    for id in ids:
        var failed = False
        try:
            Command.job_stop(id.copy()).validate()
        except e:
            failed = True
            assert_equal(String(e.field), "job_id")
            assert_equal(String(e.code), "invalid-reply")
        assert_true(failed)
    Command.unknown().validate()
    Command.job_stop("j1").validate()


# ---- hostile_refs.rs --------------------------------------------------------


def test_an_image_cannot_name_a_transport() raises:
    """A reference a container tool would read as a local transport and a host
    path is refused, even where the rest would parse as a tag."""
    var images: List[String] = [
        "oci:/var/lib/x",
        "dir:/etc",
        "docker-archive:/tmp/a.tar",
        "docker://x",
        "docker://registry.example.com/x",
        "containers-storage:foo",
        "oci-archive:/a",
        "docker-daemon:img",
        "ostree:x@/y",
        "sif:/x",
        "tarball:/x",
        "docker:x",
        "oci:latest",
        "dir:5000/x",
    ]
    for image in images:
        _refused(_with_image(image), "image", Rule.BadChars, INVALID_IMAGE)


def test_an_image_follows_the_reference_grammar() raises:
    """A bad component, port, tag or digest is refused; each line is a
    different defect."""
    var sha = "sha256:" + _hex(64)
    var images: List[String] = [
        "a//b",
        "a/",
        "/a",
        "a:",
        "a:-1",
        "a:.b",
        "a:b c",
        "a@",
        "a@sha256",
        "a@sha256:",
        "a@sha256:xyz",
        "A_/x",
        "a/B",
        "a/b/C",
        "a/b__",
        "a___b",
        "a-.b",
        "a..b",
        "a.-b",
        "-a",
        "a-",
        ".a",
        "a:b:c",
        "a:b/c",
        "host:/x",
        "host:1:2/x",
        "[::1]:5000/x",
        "ho st/x",
        "\u00e9/x",
        "a/\u00e9",
        "a:" + _long(129),
        "a@sha256:" + _hex(31),
        "a@sha256:" + _hex(64).upper(),
        "a@Sha256:" + _hex(64),
        "a@:" + _hex(64),
        "a@" + sha + "@" + sha,
        "a@sha..256:" + _hex(64),
    ]
    for image in images:
        _refused(_with_image(image), "image", Rule.BadChars, INVALID_IMAGE)


def test_real_image_references_pass() raises:
    """Real references pass: bare names, tags, digests, registries with and
    without a port, an upper-case domain, an IP domain, `_`, `__` and `-` runs
    in a path, and a tag of exactly 128 bytes."""
    var sha = "sha256:" + _hex(64)
    var images: List[String] = [
        "alpine",
        "alpine:3.19",
        "a/b",
        "ghcr.io/org/app:v1",
        "registry.example.com:5000/team/app:v1",
        "localhost:5000/x",
        "localhost/x",
        "Registry.Example.COM/x",
        "192.0.2.1:5000/x",
        "team_a/app__x--y.z",
        "a:_x",
        "a:1.2-rc_1",
        "a.b/c",
        "a-b.c/d",
        "a:" + _long(128),
        "a@sha256:" + _hex(32),
        "a@sha512:" + _hex(128),
        "a@multi+hash.v2_x-y:" + _hex(40),
        "host:5000/a/b/c:tag@" + sha,
        "a:v1@" + sha,
    ]
    for image in images:
        _accepted(_with_image(image))


def test_label_keys_are_a_name_or_prefix_and_name() raises:
    """A key with a doubled or leading `/`, a second `/`, a dotted-out path, a
    prefix that is not a DNS name, or a name that does not start with a letter
    or digit is refused as a malformed key."""
    var keys: List[String] = [
        "/a",
        "a//b",
        "a/../b",
        "a/b/c",
        "a/-b",
        "a/.b",
        ".a/b",
        "a../b",
        "a.b./c",
        "-a.b/c",
        "a-/c",
        "A.b/c",
        "a_b/c",
        "\u00e9/x",
        "a/\u00e9",
        ".",
        "..",
    ]
    for key in keys:
        _refused(_label_key_fault(key), "labels", Rule.BadChars)


def test_label_key_edges_and_the_reserved_prefix() raises:
    """The empty key and a key with nothing after its `/` are empty, a name
    over the cap is too long, and a bare `jobscheduler.dev`, a key under the
    prefix, and one with more path after it are reserved."""
    var empties: List[String] = ["", "a/", "/"]
    for key in empties:
        _refused(_label_key_fault(key), "labels", Rule.Empty)
    _refused(_label_key_fault(_long(MAX_LABEL_KEY_LEN + 1)), "labels", Rule.TooLong)
    var reserved: List[String] = ["jobscheduler.dev", "jobscheduler.dev/", "jobscheduler.dev/tenant", "jobscheduler.dev/a/b"]
    for key in reserved:
        _refused(_label_key_fault(key), "labels", Rule.Reserved, RESERVED_LABEL)


def test_ordinary_label_keys_pass() raises:
    """Plain keys, a prefix and a name, a longer prefix, a key that is exactly
    the cap, and a prefix that merely starts like the reserved one pass."""
    var keys: List[String] = [
        "team",
        "example.com/team",
        "a.b-c.d/e_f.g-h",
        "k8s.io/name",
        "a/b",
        "a-b/c",
        "x1/y",
        "jobscheduler.devx/y",
        "xjobscheduler.dev/y",
        "jobscheduler.dev.example/y",
        _long(MAX_DNS_LABEL_LEN) + "." + _long(2) + "/" + _long(MAX_LABEL_KEY_LEN - MAX_DNS_LABEL_LEN - 4),
    ]
    for key in keys:
        _accepted(_label_key_fault(key))


def test_a_rel_means_the_same_on_every_os() raises:
    """A rel with a backslash is refused wherever it sits, so `a\\..\\..` gets
    the same answer on every OS; the same strings with `/` are refused for
    climbing."""
    var backslashes: List[String] = ["a\\..\\..", "..\\x", "a\\b", "C:\\x", "\\\\host\\share"]
    for rel in backslashes:
        _same(_mount_fault(_mount("cache", rel)), "mounts.rel", Rule.BadChars, INVALID_MOUNT)
    var climbs: List[String] = ["a/../..", "../x", "a/../b"]
    for rel in climbs:
        _same(_mount_fault(_mount("cache", rel)), "mounts.rel", Rule.Escapes, INVALID_MOUNT)


def test_a_rel_refuses_format_characters() raises:
    """A rel with a right-to-left override, a zero-width space, a line
    separator, a bidi isolate or a tag character is refused like free text;
    non-ASCII letters pass."""
    var points: List[Int] = [0x202E, 0x200B, 0x2028, 0x2066, 0xE0041]
    for point in points:
        var rel = "a" + chr(point) + "b"
        _same(_mount_fault(_mount("cache", rel)), "mounts.rel", Rule.BadChars, INVALID_MOUNT)
    assert_true(not Bool(_mount_fault(_mount("cache", "a\u00e9\u4e2d/b"))))


def test_duplicate_mounts_are_refused() raises:
    """The same root and rel twice is refused whether the two differ in `ro`
    or not; the same rel under another root, and another rel under the same
    root, pass."""
    var same = _job()
    same.mounts = List[Mount]()
    same.mounts.append(_mount("cache", "x", True))
    same.mounts.append(_mount("cache", "x", False))
    _refused(same, "mounts", Rule.Duplicate, INVALID_MOUNT)
    var twice = _job()
    twice.mounts = List[Mount]()
    twice.mounts.append(_mount("cache", "x", True))
    twice.mounts.append(_mount("cache", "x", True))
    _refused(twice, "mounts", Rule.Duplicate, INVALID_MOUNT)
    var ok = _job()
    ok.mounts = List[Mount]()
    ok.mounts.append(_mount("cache", "x", True))
    ok.mounts.append(_mount("data", "x", False))
    ok.mounts.append(_mount("cache", "y", False))
    _accepted(ok)


def test_a_label_name_is_at_most_63_bytes() raises:
    """A label name of exactly 63 bytes passes and one of 64 is too long, with
    or without a prefix."""
    var ok = _job()
    ok.labels = TextMap()
    _ = ok.labels.insert(_long(MAX_LABEL_NAME_LEN), "v")
    _ = ok.labels.insert("p/" + _long(MAX_LABEL_NAME_LEN), "v")
    _accepted(ok)
    _refused(_label_key_fault(_long(MAX_LABEL_NAME_LEN + 1)), "labels", Rule.TooLong)
    _refused(_label_key_fault("p/" + _long(MAX_LABEL_NAME_LEN + 1)), "labels", Rule.TooLong)


def test_each_dns_label_of_a_prefix_is_at_most_63_bytes() raises:
    """A prefix label of exactly 63 bytes passes and one of 64 is too long, in
    the first or a later label."""
    var ok = _job()
    ok.labels = TextMap()
    _ = ok.labels.insert(_long(MAX_DNS_LABEL_LEN) + ".example/n", "v")
    _ = ok.labels.insert("example." + _long(MAX_DNS_LABEL_LEN) + "/n", "v")
    _accepted(ok)
    _refused(_label_key_fault(_long(MAX_DNS_LABEL_LEN + 1) + ".example/n"), "labels", Rule.TooLong)
    _refused(_label_key_fault("example." + _long(MAX_DNS_LABEL_LEN + 1) + "/n"), "labels", Rule.TooLong)


# ---- disk.rs ----------------------------------------------------------------


def test_a_job_disk_limit_is_above_zero_and_bounded() raises:
    """Absent is valid, zero is refused as out of range, the maximum is valid,
    one past it is refused, all under `invalid-job`."""
    var spec = _job()
    spec.limits.disk_bytes = Optional[UInt64](MAX_DISK_BYTES)
    _accepted(spec)
    spec.limits.disk_bytes = Optional[UInt64](1)
    _accepted(spec)
    spec.limits.disk_bytes = Optional[UInt64](0)
    _refused(spec, "limits.disk_bytes", Rule.OutOfRange)
    spec.limits.disk_bytes = Optional[UInt64](MAX_DISK_BYTES + 1)
    _refused(spec, "limits.disk_bytes", Rule.OutOfRange)


# ---- errors.rs --------------------------------------------------------------


def test_display_never_echoes_a_megabyte() raises:
    """A megabyte in an id, an image, a label key, a label value, an argument,
    a mount path and a root name gives a short fixed text, not an echo, and
    the code is unchanged."""
    var big = _long(1 << 20)
    var specs = List[JobSpec]()
    var a = _job()
    a.run_id = big.copy()
    specs.append(a^)
    specs.append(_with_image(big))
    var c = _job()
    c.args = List[String]()
    c.args.append(big.copy())
    specs.append(c^)
    specs.append(_label_key_fault(big))
    specs.append(_with_labels(_map1("k", big)))
    var e = _job()
    e.mounts[0].rel = big.copy()
    specs.append(e^)
    var f = _job()
    f.mounts[0].root_name = big.copy()
    specs.append(f^)
    for spec in specs:
        var fault = _fault(spec)
        assert_true(Bool(fault))
        var text = String(fault.value())
        assert_true(text.byte_length() < 100)
        assert_false("aaaa" in text)
        assert_true(String(fault.value().code).byte_length() < 40)
    var rel = _mount_fault(_mount("cache", "../" + big))
    assert_true(String(rel.value()).byte_length() < 100)


def test_display_is_field_and_rule_text() raises:
    """The text of an error is the field name and the rule's fixed text."""
    var f = _fault(_with_image("--privileged"))
    assert_equal(String(f.value()), "image holds a character that is not allowed")
    assert_equal(String(f.value().field), "image")
    assert_true(f.value().rule == Rule.BadChars)


# ---- pinned_image.rs --------------------------------------------------------


def _pinned(image: String) -> Optional[ValidationError]:
    var spec = _with_image(image)
    var f = _fault(spec)
    if f:
        return f
    return _pin_fault(spec)


def test_an_image_without_a_sha256_digest_is_refused() raises:
    """A tag-only image, a bare name, a short digest and other algorithms are
    refused with `image-digest-required` naming `image`."""
    var images: List[String] = [
        "ubuntu:24.04",
        "alpine",
        "ghcr.io/o/i:v1",
        "a@sha256:" + _hex(40),
        "a@sha256:" + _hex(64) + "0",
        "a@sha512:" + _hex(128),
    ]
    for image in images:
        _same(_pinned(image), "image", Rule.NotPinned, IMAGE_DIGEST_REQUIRED)


def test_a_malformed_digest_is_an_invalid_image() raises:
    """Digests that break the grammar itself are refused as `invalid-image`
    before the pin is looked at."""
    var images: List[String] = ["a@sha256:" + _hex(64).upper(), "a@sha256:" + _hex(31), "a@sha256", "a@:abc"]
    for image in images:
        var f = _pinned(image)
        assert_true(Bool(f))
        assert_equal(String(f.value().code), String(INVALID_IMAGE))


def test_a_digest_with_or_without_a_tag_passes() raises:
    """A digest alone, and a tag with a digest, pass."""
    var sha = "sha256:" + _hex(64)
    var images: List[String] = ["a@" + sha, "ghcr.io/o/i:v1@" + sha, "localhost:5000/x/y:1.2-rc_1@" + sha]
    for image in images:
        assert_true(not Bool(_pinned(image)))


def main() raises:
    test_reserved_label_on_a_start_is_refused()
    test_labels_are_bounded()
    test_run_and_lease_ids_are_bounded_and_path_free()
    test_image_cannot_be_an_option_or_carry_shell_bytes()
    test_args_are_bounded()
    test_mounts_stay_under_a_named_root()
    test_limits_have_ranges()
    test_caps_leave_room_to_sum()
    test_gpu_indices_are_bounded()
    test_limits_are_checked_against_a_shape()
    test_fits_shape_disk_refusal_is_limits_exceed_shape()
    test_commands_are_validated()
    test_an_image_cannot_name_a_transport()
    test_an_image_follows_the_reference_grammar()
    test_real_image_references_pass()
    test_label_keys_are_a_name_or_prefix_and_name()
    test_label_key_edges_and_the_reserved_prefix()
    test_ordinary_label_keys_pass()
    test_a_rel_means_the_same_on_every_os()
    test_a_rel_refuses_format_characters()
    test_duplicate_mounts_are_refused()
    test_a_label_name_is_at_most_63_bytes()
    test_each_dns_label_of_a_prefix_is_at_most_63_bytes()
    test_a_job_disk_limit_is_above_zero_and_bounded()
    test_display_never_echoes_a_megabyte()
    test_display_is_field_and_rule_text()
    test_an_image_without_a_sha256_digest_is_refused()
    test_a_malformed_digest_is_an_invalid_image()
    test_a_digest_with_or_without_a_tag_passes()
    print("test_command_job: PASS")
