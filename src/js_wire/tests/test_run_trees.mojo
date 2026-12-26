# =============================================================================
# test_run_trees.mojo: the tree inputs of a body, and a run body held to the
# native bounds under its own names, the native body's ports and the equality
# of bodies.
#
# The port of crates/js-agent-wire/tests/native_job.rs, bundle_program.rs,
# one_job.rs, native_old_agent.rs, and the run and native parts of env.rs. The
# Rust tests reach a body through a `JobSpec`; here each rule runs on
# `RunSpec.validate` or `NativeSpec.validate` directly.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import PortMap, TextMap
from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.error import Rule, ValidationError
from js_wire.limits import (
    MAX_ARG_LEN,
    MAX_ARGS,
    MAX_ARGS_TOTAL_BYTES,
    MAX_ENV,
    MAX_ENV_KEY_LEN,
    MAX_ENV_VALUE_LEN,
    MAX_INPUTS,
    MAX_OUTPUTS,
    MAX_PORTS,
    MAX_PROGRAM_LEN,
    MAX_REL_LEN,
)
from js_wire.native import (
    BUNDLE_ENTRYPOINT_MAX,
    BUNDLE_PROGRAM_PREFIX,
    InputRef,
    NetworkLevel,
    OutputKind,
    OutputSpec,
    Placement,
    TreeUnavailable,
)
from js_wire.refusal import INVALID_ENV, INVALID_JOB, INVALID_MOUNT, INVALID_PROGRAM
from js_wire.run import NATIVE, RUN, NativeSpec, RunSpec

comptime STAGE = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _sid() -> String:
    return String(STAGE)


def _long(n: Int) -> String:
    return String("a") * n


def _env1(key: String, value: String) -> TextMap:
    var m = TextMap()
    _ = m.insert(key.copy(), value.copy())
    return m^


def _stage(dest: String) -> InputRef:
    return InputRef.stage(STAGE, dest, Placement.ReadOnly)


def _tree(digest: String, dest: String, placement: Placement) -> InputRef:
    return InputRef.tree(digest, dest, placement, TreeUnavailable.Fail)


def _ins(var a: InputRef) -> List[InputRef]:
    var l = List[InputRef]()
    l.append(a^)
    return l^


def _ins2(var a: InputRef, var b: InputRef) -> List[InputRef]:
    var l = List[InputRef]()
    l.append(a^)
    l.append(b^)
    return l^


def _dests(dests: List[String]) -> List[InputRef]:
    var l = List[InputRef]()
    for d in dests:
        l.append(_stage(d))
    return l^


def _out(path: String, kind: OutputKind) -> OutputSpec:
    return OutputSpec(path.copy(), kind)


def _outs(paths: List[String]) -> List[OutputSpec]:
    var l = List[OutputSpec]()
    for p in paths:
        l.append(OutputSpec(p.copy(), OutputKind.File))
    return l^


def _native() -> NativeSpec:
    """The body of native_job.rs's `spec()`."""
    var args: List[String] = ["-c", "a.c"]
    var inputs = _ins2(InputRef.stage(STAGE, "src", Placement.Writable), InputRef.mount("cache", "sdk/14", "sdk"))
    var outputs = List[OutputSpec]()
    outputs.append(_out("out/a.o", OutputKind.File))
    outputs.append(_out("out/logs", OutputKind.Dir))
    return NativeSpec(
        "/usr/bin/clang",
        args^,
        _env1("PATH", "/usr/bin"),
        "src",
        inputs^,
        outputs^,
        NetworkLevel.Loopback,
        False,
        List[PortMap](),
    )


def _run() -> RunSpec:
    """The body of one_job.rs's `run()`."""
    var args: List[String] = ["--version"]
    return RunSpec("@bundle/tool", args^, _env1("LANG", "C"))


def _unix_and_mounts() -> NativeSpec:
    var n = _native()
    n.network = NetworkLevel.LoopbackUnix
    n.local_mounts = True
    return n^


def _nerr(n: NativeSpec) -> Optional[ValidationError]:
    try:
        n.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _rerr(r: RunSpec) -> Optional[ValidationError]:
    try:
        r.validate()
    except e:
        return Optional[ValidationError](e)
    return None


def _expect(got: Optional[ValidationError], field: String, rule: Rule, code: StaticString) raises:
    assert_true(Bool(got), "expected a refusal of " + field)
    var e = got.value()
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, "rule of " + field + ": " + String(e.rule))
    assert_equal(String(e.code), String(code))


def _ok(got: Optional[ValidationError]) raises:
    if got:
        assert_true(False, "refused: " + String(got.value()))


def _run_text(r: RunSpec) -> String:
    var buf = List[UInt8]()
    r.write_json(buf)
    return text_of(buf)


def _native_text(n: NativeSpec) -> String:
    var buf = List[UInt8]()
    n.write_json(buf)
    return text_of(buf)


def _run_from(text: String) raises -> RunSpec:
    return RunSpec.from_json(parse_document(text))


def _native_from(text: String) raises -> NativeSpec:
    return NativeSpec.from_json(parse_document(text))


def _run_refused(text: String) raises:
    try:
        _ = _run_from(text)
    except e:
        return
    assert_true(False, "decoded: " + text)


def _native_refused(text: String) raises:
    try:
        _ = _native_from(text)
    except e:
        return
    assert_true(False, "decoded: " + text)


# ---- tree inputs -------------------------------------------------------------


def test_a_tree_digest_is_sha256_and_64_lower_case_hex_digits() raises:
    """A tree's digest is `sha256:` and exactly 64 lower case hex digits, in
    a run body as in a native one, each refused `invalid-job` on the body's
    `inputs` as a bad stage id is."""
    var bare = String(_sid()[byte=7:])
    var bad: List[String] = [
        String(_sid()[byte = 0 : _sid().byte_length() - 1]),
        _sid() + "0",
        "sha256:" + bare.upper(),
        String(_sid()[byte = 0 : _sid().byte_length() - 1]) + "A",
        bare,
        "sha512:" + bare,
        "",
    ]
    for digest in bad:
        var run = RunSpec("/usr/bin/cc", inputs=_ins(_tree(digest, "src", Placement.ReadOnly)))
        _expect(_rerr(run), "run.inputs", Rule.BadChars, INVALID_JOB)
        var native = _native()
        native.inputs = _ins(_tree(digest, "src", Placement.ReadOnly))
        _expect(_nerr(native), "native.inputs", Rule.BadChars, INVALID_JOB)
    _ok(_rerr(RunSpec("/usr/bin/cc", inputs=_ins(_tree(STAGE, "src", Placement.ReadOnly)))))


def test_only_one_writable_tree_is_the_exec_root() raises:
    """Only a writable tree may be the exec root (an empty `dest`), and only
    one input may: a read-only tree, a stage or a mount there is refused as
    empty, and a second exec root as a duplicate. A read-only tree beside a
    writable exec root, and an output beside it, pass; a non-empty `dest`
    follows the rules of every input's."""
    var f = "run.inputs"

    def refused(var inputs: List[InputRef]) -> Optional[ValidationError]:
        return _rerr(RunSpec("/usr/bin/cc", inputs=inputs^))

    _ok(refused(_ins(_tree(STAGE, "", Placement.Writable))))
    _expect(refused(_ins(_tree(STAGE, "", Placement.ReadOnly))), f, Rule.Empty, INVALID_JOB)
    _expect(refused(_ins(InputRef.stage(STAGE, "", Placement.Writable))), f, Rule.Empty, INVALID_JOB)
    _expect(refused(_ins(InputRef.mount("cache", "sdk", ""))), f, Rule.Empty, INVALID_JOB)
    _expect(
        refused(_ins2(_tree(STAGE, "", Placement.Writable), _tree(STAGE, "", Placement.Writable))),
        f,
        Rule.Duplicate,
        INVALID_JOB,
    )
    _ok(refused(_ins2(_tree(STAGE, "a", Placement.ReadOnly), _tree(STAGE, "", Placement.Writable))))
    var with_output = RunSpec(
        "/usr/bin/cc", inputs=_ins2(_tree(STAGE, "a", Placement.ReadOnly), _tree(STAGE, "", Placement.Writable))
    )
    with_output.outputs = [_out("out", OutputKind.File)]
    _ok(_rerr(with_output))
    var native = _native()
    native.inputs = _ins(_tree(STAGE, "", Placement.ReadOnly))
    _expect(_nerr(native), "native.inputs", Rule.Empty, INVALID_JOB)
    _expect(refused(_ins(_tree(STAGE, "../x", Placement.Writable))), f, Rule.Escapes, INVALID_JOB)
    _expect(refused(_ins(_tree(STAGE, "a,b", Placement.Writable))), f, Rule.BadChars, INVALID_JOB)
    _expect(refused(_ins(_tree(STAGE, ".", Placement.Writable))), f, Rule.Empty, INVALID_JOB)


def test_trees_do_not_overlap() raises:
    """Two trees may not share a `dest` or lie one below the other, compared
    without regard to case, as for every input; siblings that share a name
    prefix pass."""

    def at(dests: List[String]) -> Optional[ValidationError]:
        var inputs = List[InputRef]()
        for d in dests:
            inputs.append(_tree(STAGE, d, Placement.ReadOnly))
        return _rerr(RunSpec("/usr/bin/cc", inputs=inputs^))

    _expect(at(["a/b", "a"]), "run.inputs", Rule.Inconsistent, INVALID_JOB)
    _expect(at(["a", "A/b"]), "run.inputs", Rule.Inconsistent, INVALID_JOB)
    _expect(at(["a", "A"]), "run.inputs", Rule.Duplicate, INVALID_JOB)
    _ok(at(["a", "ab", "b/a"]))


def test_tree_inputs_are_counted() raises:
    """A body holds at most `MAX_INPUTS` inputs, trees counted with the
    others: 256 pass and 257 are refused."""
    assert_equal(MAX_INPUTS, 256)
    var inputs = List[InputRef]()
    for i in range(MAX_INPUTS):
        inputs.append(_tree(STAGE, "d" + String(i), Placement.ReadOnly))
    _ok(_rerr(RunSpec("/usr/bin/cc", inputs=inputs.copy())))
    inputs.append(_tree(STAGE, "extra", Placement.ReadOnly))
    _expect(_rerr(RunSpec("/usr/bin/cc", inputs=inputs^)), "run.inputs", Rule.TooMany, INVALID_JOB)


# ---- a run body under its own names ---------------------------------------


def test_a_run_body_is_held_to_the_native_bounds_under_its_own_names() raises:
    """A run body is refused for each bound of the native body, under `run.*`
    and the same codes: a relative program, a program over its cap, too many
    arguments, an argument with a NUL, a reserved and a bad environment name,
    too many variables, a working directory that climbs, two inputs at one
    place, an output inside an input and a stage id that is not a digest; a
    program, arguments and environment at their caps pass."""
    var j = INVALID_JOB

    var a = _run()
    a.program = "bin/tool"
    _expect(_rerr(a), "run.program", Rule.Escapes, INVALID_PROGRAM)
    var b = _run()
    b.program = "/" + _long(MAX_PROGRAM_LEN)
    _expect(_rerr(b), "run.program", Rule.TooLong, INVALID_PROGRAM)
    var c = _run()
    c.args = List[String]()
    for _ in range(MAX_ARGS + 1):
        c.args.append("")
    _expect(_rerr(c), "run.args", Rule.TooMany, j)
    var d = _run()
    d.args = ["a" + chr(0) + "b"]
    _expect(_rerr(d), "run.args", Rule.BadChars, j)
    var e = _run()
    _ = e.env.insert("DYLD_INSERT_LIBRARIES", "x")
    _expect(_rerr(e), "run.env", Rule.Reserved, INVALID_ENV)
    var f = _run()
    _ = f.env.insert("1X", "x")
    _expect(_rerr(f), "run.env", Rule.BadChars, INVALID_ENV)
    var g = _run()
    g.env = TextMap()
    for n in range(MAX_ENV + 1):
        _ = g.env.insert("V" + String(n), "")
    _expect(_rerr(g), "run.env", Rule.TooMany, INVALID_ENV)
    var h = _run()
    h.cwd = "a/../.."
    _expect(_rerr(h), "run.cwd", Rule.Escapes, j)
    var i = _run()
    i.inputs = _ins2(_stage("in"), _stage("IN"))
    _expect(_rerr(i), "run.inputs", Rule.Duplicate, j)
    var k = _run()
    k.inputs = _ins(_stage("in"))
    k.outputs = [_out("in/out", OutputKind.File)]
    _expect(_rerr(k), "run.outputs", Rule.Inconsistent, j)
    var l = _run()
    l.inputs = _ins(InputRef.stage("sha256:abc", "in", Placement.ReadOnly))
    _expect(_rerr(l), "run.inputs", Rule.BadChars, j)
    var caps = _run()
    caps.program = "/" + _long(MAX_PROGRAM_LEN - 1)
    caps.args = List[String]()
    for _ in range(MAX_ARGS):
        caps.args.append("")
    caps.env = TextMap()
    for n in range(1, MAX_ENV + 1):
        _ = caps.env.insert("V" + String(n), "")
    _ok(_rerr(caps))
    _ok(_rerr(_run()))


def test_native_ports_are_checked_under_their_own_names() raises:
    """A native body's declared ports are checked as a container job's are,
    under `native.ports` (`invalid-job`): at most `MAX_PORTS`, none zero, no
    host port twice; the cap passes."""
    var over = _native()
    for n in range(MAX_PORTS + 1):
        over.ports.append(PortMap(UInt16(1000 + n), UInt16(80)))
    _expect(_nerr(over), "native.ports", Rule.TooMany, INVALID_JOB)
    var at_cap = _native()
    for n in range(MAX_PORTS):
        at_cap.ports.append(PortMap(UInt16(1000 + n), UInt16(80)))
    _ok(_nerr(at_cap))
    var zero = _native()
    zero.ports.append(PortMap(0, 80))
    _expect(_nerr(zero), "native.ports[0].host", Rule.OutOfRange, INVALID_JOB)
    var twice = _native()
    twice.ports.append(PortMap(8080, 80))
    twice.ports.append(PortMap(8080, 81))
    _expect(_nerr(twice), "native.ports[1].host", Rule.Duplicate, INVALID_JOB)


def test_the_names_of_each_body() raises:
    """The field names a body reports under are `run.*` for a run and
    `native.*` for a native body."""
    assert_equal(String(RUN.program), "run.program")
    assert_equal(String(RUN.args), "run.args")
    assert_equal(String(RUN.env), "run.env")
    assert_equal(String(RUN.cwd), "run.cwd")
    assert_equal(String(RUN.inputs), "run.inputs")
    assert_equal(String(RUN.outputs), "run.outputs")
    assert_equal(String(NATIVE.program), "native.program")
    assert_equal(String(NATIVE.outputs), "native.outputs")


def test_bodies_compare_by_every_field() raises:
    """Two bodies are equal only when every field is, the ports of a native
    body included."""
    var base = _native()
    assert_true(base == _native())
    assert_false(base != _native())
    var changes = List[NativeSpec]()
    var p = _native()
    p.program = "/x"
    changes.append(p^)
    var a = _native()
    a.args = ["z"]
    changes.append(a^)
    var e = _native()
    e.env = _env1("Q", "1")
    changes.append(e^)
    var c = _native()
    c.cwd = "other"
    changes.append(c^)
    var i = _native()
    i.inputs = List[InputRef]()
    changes.append(i^)
    var o = _native()
    o.outputs = List[OutputSpec]()
    changes.append(o^)
    var n = _native()
    n.network = NetworkLevel.On
    changes.append(n^)
    var m = _native()
    m.local_mounts = True
    changes.append(m^)
    var q = _native()
    q.ports.append(PortMap(1, 1))
    changes.append(q^)
    for changed in changes:
        assert_true(base != changed)
        assert_true(RunSpec.from_native(base) != RunSpec.from_native(changed) or len(changed.ports) == 1)
    assert_true(RunSpec.from_native(base) == RunSpec.from_native(_native()))
    assert_false(RunSpec.from_native(base) != RunSpec.from_native(_native()))


def main() raises:
    test_a_tree_digest_is_sha256_and_64_lower_case_hex_digits()
    test_only_one_writable_tree_is_the_exec_root()
    test_trees_do_not_overlap()
    test_tree_inputs_are_counted()
    test_a_run_body_is_held_to_the_native_bounds_under_its_own_names()
    test_native_ports_are_checked_under_their_own_names()
    test_the_names_of_each_body()
    test_bodies_compare_by_every_field()
    print("test_run_trees: PASS")
