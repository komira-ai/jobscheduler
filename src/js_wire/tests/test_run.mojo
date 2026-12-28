# =============================================================================
# test_run.mojo: the body of a run and the legacy native body (`RunSpec`,
# `NativeSpec`): wire forms, defaults, every rule of `validate` and the two
# conversions.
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


# ---- wire forms --------------------------------------------------------------


def test_native_spec_wire_form() raises:
    """A native body with every field set is written as exactly this JSON (a
    renamed field, `args` not `argv`, a lost `snake_case` or a changed input
    tag would show), reads back as itself and passes its checks."""
    var text = (
        '{"program":"/usr/bin/clang","args":["-c","a.c"],"env":{"PATH":"/usr/bin"},"cwd":"src",'
        + '"inputs":[{"type":"stage","stage_id":"'
        + STAGE
        + '","dest":"src","placement":"writable"},'
        + '{"type":"mount","root_name":"cache","rel":"sdk/14","dest":"sdk"}],'
        + '"outputs":[{"path":"out/a.o","kind":"file"},{"path":"out/logs","kind":"dir"}],'
        + '"network":"loopback"}'
    )
    var n = _native()
    assert_equal(_native_text(n), text)
    assert_true(_native_from(text) == n)
    _ok(_nerr(n))
    assert_equal(_run_text(RunSpec.from_native(n)), text)


def test_a_body_asking_for_unix_sockets_and_local_mounts_has_its_own_words() raises:
    """A native body that asks for `loopback_unix` and `local_mounts` writes
    the level as that word and the option as `local_mounts: true`, reads back
    as itself and passes the body's checks."""
    var body = _unix_and_mounts()
    _ok(_nerr(body))
    var text = _native_text(body)
    assert_true('"network":"loopback_unix","local_mounts":true' in text)
    assert_true(_native_from(text) == body)


def test_local_mounts_is_false_when_absent_and_left_out_when_false() raises:
    """A body without `local_mounts` reads it as false, and a body that does
    not ask is written without the member, for the native body and the run
    body alike, so a start that asks for neither is the text it was before the
    field."""
    var minimal = _native_from('{"program": "/bin/true"}')
    assert_false(minimal.local_mounts)
    var run = _run_from('{"program": "/bin/true"}')
    assert_false(run.local_mounts)
    var text = '{"program":"/bin/true","args":[],"env":{},"cwd":"","inputs":[],"outputs":[],"network":"off"}'
    assert_equal(_native_text(minimal), text)
    assert_equal(_run_text(run), text)
    var body = _unix_and_mounts()
    body.local_mounts = False
    var written = _native_text(body)
    assert_false("local_mounts" in written)
    assert_true('"network":"loopback_unix"' in written)


def test_both_conversions_keep_the_option_and_the_level() raises:
    """The two conversions between the native body and the run body keep
    `local_mounts` and the level in both directions, and the run body writes
    the member as the native body does."""
    var body = _unix_and_mounts()
    var run = RunSpec.from_native(body)
    assert_true(run.local_mounts)
    assert_true(run.network == NetworkLevel.LoopbackUnix)
    _ok(_rerr(run))
    assert_true('"local_mounts":true' in _run_text(run))
    assert_true(NativeSpec.from_run(run) == body)


def test_a_populated_run_keeps_every_field_through_conversion() raises:
    """A run with every field set keeps every field through both conversions
    (to the native body and back) and the same JSON either way."""
    var args: List[String] = ["-c", "a.c"]
    var env = _env1("LANG", "C")
    _ = env.insert("CC_FLAGS", "-O2")
    var outputs = List[OutputSpec]()
    outputs.append(_out("out/a.o", OutputKind.File))
    outputs.append(_out("out/logs", OutputKind.Dir))
    var run = RunSpec(
        "@bundle/cc",
        args^,
        env^,
        "src",
        _ins2(InputRef.stage(STAGE, "src", Placement.Writable), InputRef.mount("cache", "sdk/14", "sdk")),
        outputs^,
        NetworkLevel.Loopback,
    )
    var native = NativeSpec.from_run(run)
    assert_equal(native.program, run.program)
    assert_true(native.args == run.args)
    assert_true(native.env == run.env)
    assert_equal(native.cwd, run.cwd)
    assert_true(native.inputs == run.inputs)
    assert_true(native.outputs == run.outputs)
    assert_true(native.network == run.network)
    assert_true(RunSpec.from_native(native) == run)
    assert_equal(_native_text(native), _run_text(run))
    _ok(_rerr(run))
    assert_equal(
        _run_text(run),
        '{"program":"@bundle/cc","args":["-c","a.c"],"env":{"CC_FLAGS":"-O2","LANG":"C"},"cwd":"src",'
        + '"inputs":[{"type":"stage","stage_id":"'
        + STAGE
        + '","dest":"src","placement":"writable"},'
        + '{"type":"mount","root_name":"cache","rel":"sdk/14","dest":"sdk"}],'
        + '"outputs":[{"path":"out/a.o","kind":"file"},{"path":"out/logs","kind":"dir"}],"network":"loopback"}',
    )


def test_a_run_has_no_ports_and_a_native_body_declares_them() raises:
    """The conversion from a native body drops its ports (a run has no
    field for them) and the one back declares none; a native body writes
    `ports` after `local_mounts` only when it has some and reads them back;
    a run body ignores a `ports` member."""
    var body = _native()
    body.ports.append(PortMap(8080, 80))
    body.ports.append(PortMap(9090, 90))
    var text = _native_text(body)
    assert_true(text.endswith('"network":"loopback","ports":[{"host":8080,"container":80},{"host":9090,"container":90}]}'))
    assert_true(_native_from(text) == body)
    assert_equal(len(RunSpec.from_native(body).inputs), 2)
    assert_equal(len(NativeSpec.from_run(RunSpec.from_native(body)).ports), 0)
    assert_true(NativeSpec.from_run(RunSpec.from_native(body)) != body)
    assert_false('"ports"' in _run_text(RunSpec.from_native(body)))
    var run = _run_from(text)
    assert_equal(run.program, "/usr/bin/clang")
    var mounts = _unix_and_mounts()
    mounts.ports.append(PortMap(80, 80))
    assert_true('"local_mounts":true,"ports":[' in _native_text(mounts))
    _native_refused('{"program":"/bin/true","ports":null}')
    _native_refused('{"program":"/bin/true","ports":[{"host":1}]}')


def test_minimal_native_start_takes_defaults() raises:
    """A native body with only `program` decodes with no arguments, no
    environment, the exec root as working directory, no inputs or outputs, no
    ports and no network."""
    var native = _native_from('{"program": "/bin/echo"}')
    assert_equal(native.program, "/bin/echo")
    assert_true(len(native.args) == 0 and native.env.is_empty() and native.cwd == "")
    assert_true(len(native.inputs) == 0 and len(native.outputs) == 0 and len(native.ports) == 0)
    assert_true(native.network == NetworkLevel.Off)
    _ok(_nerr(native))


def test_unknown_fields_in_a_native_spec_are_ignored() raises:
    """Fields a newer sender adds, at every level of the body, are ignored
    and a round trip drops them."""
    var n = _native()
    var text = _native_text(n)
    var wire = String('{"extra":1,') + String(text[byte=1:])
    var decoded = _native_from(wire)
    assert_true(decoded == n)
    assert_false("extra" in _native_text(decoded))
    var run = _run_from('{"program":"/bin/true","field_from_the_future":{"nested":[1]}}')
    assert_true(run == _run_from('{"program":"/bin/true"}'))


def test_an_unknown_confinement_value_is_refused() raises:
    """A network level, input type, placement, output kind or tree
    `unavailable` value this version does not know makes the body unreadable
    (so inside a reply it reads as an unknown command); an unknown value is
    never read as a default. A known `job_stages` decodes."""
    var head = '{"program":"/bin/true",'
    _run_refused(head + '"network":"bridge"}')
    _run_refused(head + '"network":"wide"}')
    _run_refused(head + '"inputs":[{"type":"volume","dest":"a"}]}')
    _run_refused(head + '"inputs":[{"type":"stage","stage_id":"' + STAGE + '","dest":"a","placement":"shared"}]}')
    _run_refused(head + '"outputs":[{"path":"a","kind":"socket"}]}')
    _run_refused(head + '"outputs":[{"path":"a","kind":"link"}]}')
    _run_refused(head + '"inputs":[{"type":"tree","digest":"' + STAGE + '","dest":"src","unavailable":"retry"}]}')
    var known = _run_from(
        head + '"inputs":[{"type":"tree","digest":"' + STAGE + '","dest":"src","unavailable":"job_stages"}]}'
    )
    assert_true(known.inputs[0].unavailable == TreeUnavailable.JobStages)


def test_a_run_body_decodes_its_defaults_and_refuses_what_it_cannot_read() raises:
    """A run body with only `program` takes every default (no arguments,
    environment, working directory, inputs or outputs, network `off`), and a
    body with no program, a malformed value or a body that is not an object
    fails to decode."""
    var minimal = _run_from('{"program": "/bin/true"}')
    assert_true(minimal == RunSpec("/bin/true"))
    _run_refused('{"args": []}')
    _run_refused('{"program": "/bin/true", "args": "make"}')
    _run_refused('{"program": "/bin/true", "env": []}')
    _run_refused('{"program": "/bin/true", "cwd": null}')
    _run_refused('{"program": "/bin/true", "inputs": {}}')
    _run_refused('{"program": "/bin/true", "outputs": 1}')
    _run_refused('{"program": "/bin/true", "network": null}')
    _run_refused('{"program": "/bin/true", "local_mounts": "yes"}')
    _run_refused('{"program": 5}')
    _run_refused('"make"')
    _native_refused('"make"')
    _native_refused('{"args": []}')


# ---- the program -------------------------------------------------------------


def test_program_rules() raises:
    """The program must be an absolute path with clean parts and a bounded
    length, under `invalid-program`: a relative name, a `..`, an empty or `.`
    part, a trailing `/`, `/` alone, control characters and a path over the
    cap are refused; a path at the cap passes."""
    var f = "native.program"
    var c = INVALID_PROGRAM
    var cases: List[String] = [
        "",
        _long(MAX_PROGRAM_LEN + 1),
        "/usr/bi" + chr(0) + "n",
        "/usr/bi\nn",
        "clang",
        "usr/bin/clang",
        "/usr/../bin/clang",
        "/usr//bin",
        "/usr/bin/",
        "/",
        "/usr/./bin",
    ]
    var rules: List[Rule] = [
        Rule.Empty,
        Rule.TooLong,
        Rule.BadChars,
        Rule.BadChars,
        Rule.Escapes,
        Rule.Escapes,
        Rule.Escapes,
        Rule.Empty,
        Rule.Empty,
        Rule.Empty,
        Rule.Empty,
    ]
    for i in range(len(cases)):
        var n = _native()
        n.program = cases[i].copy()
        _expect(_nerr(n), f, rules[i], c)
        var r = RunSpec.from_native(_native())
        r.program = cases[i].copy()
        _expect(_rerr(r), "run.program", rules[i], c)
    var at_cap = _native()
    at_cap.program = "/" + _long(MAX_PROGRAM_LEN - 1)
    _ok(_nerr(at_cap))


def test_a_bundle_entrypoint_program_is_accepted() raises:
    """Entrypoint names are accepted: letters, digits and `. _ + -`, the
    first a letter or digit, up to the cap, so the entrypoint of a real tool
    (`c++`, `clang-18`, `ld.lld`) is not refused."""
    assert_equal(String(BUNDLE_PROGRAM_PREFIX) + _long(BUNDLE_ENTRYPOINT_MAX), "@bundle/" + _long(64))
    var names: List[String] = [
        "@bundle/clang",
        "@bundle/c++",
        "@bundle/clang-18",
        "@bundle/ld.lld",
        "@bundle/Tool_1",
        "@bundle/0",
        String(BUNDLE_PROGRAM_PREFIX) + _long(BUNDLE_ENTRYPOINT_MAX),
    ]
    for program in names:
        var n = _native()
        n.program = program.copy()
        _ok(_nerr(n))
        var r = _run()
        r.program = program.copy()
        _ok(_rerr(r))


def test_a_malformed_bundle_entrypoint_is_refused() raises:
    """Entrypoint names are refused `invalid-program` under `native.program`:
    empty, a path, a climb, a leading dot, dash or plus, a space, a NUL, a
    name over the cap, so an entrypoint cannot reach outside the bundle's
    table or smuggle a separator."""
    var cases: List[String] = [
        "@bundle/",
        "@bundle/a/b",
        "@bundle/..",
        "@bundle/../x",
        "@bundle/.hidden",
        "@bundle/-x",
        "@bundle/+x",
        "@bundle/a b",
        "@bundle/a" + chr(0) + "b",
        String(BUNDLE_PROGRAM_PREFIX) + _long(BUNDLE_ENTRYPOINT_MAX + 1),
    ]
    var rules: List[Rule] = [
        Rule.Empty,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.BadChars,
        Rule.TooLong,
    ]
    for i in range(len(cases)):
        var n = _native()
        n.program = cases[i].copy()
        _expect(_nerr(n), "native.program", rules[i], INVALID_PROGRAM)


def test_bundle_without_the_slash_is_an_ordinary_relative_path() raises:
    """`@bundle` without the slash is an ordinary relative path, refused as
    one (`Escapes`)."""
    var n = _native()
    n.program = "@bundle"
    _expect(_nerr(n), "native.program", Rule.Escapes, INVALID_PROGRAM)


# ---- arguments and environment --------------------------------------------


def test_native_args_are_bounded() raises:
    """Arguments are bounded as a container job's are, under `invalid-job`:
    count, each length, the total and no NUL; the caps pass."""
    var f = "native.args"
    var many = _native()
    for _ in range(MAX_ARGS + 1):
        many.args.append("a")
    _expect(_nerr(many), f, Rule.TooMany, INVALID_JOB)
    var big = _native()
    big.args = [_long(MAX_ARG_LEN + 1)]
    _expect(_nerr(big), f, Rule.TooLong, INVALID_JOB)
    var nul = _native()
    nul.args = ["a" + chr(0)]
    _expect(_nerr(nul), f, Rule.BadChars, INVALID_JOB)
    var total = _native()
    total.args = List[String]()
    for _ in range(MAX_ARGS_TOTAL_BYTES // MAX_ARG_LEN + 1):
        total.args.append(_long(MAX_ARG_LEN))
    _expect(_nerr(total), f, Rule.TooLong, INVALID_JOB)
    var ok = _native()
    ok.args = List[String]()
    for _ in range(MAX_ARGS_TOTAL_BYTES // MAX_ARG_LEN):
        ok.args.append(_long(MAX_ARG_LEN))
    _ok(_nerr(ok))
    var run = RunSpec.from_native(many)
    _expect(_rerr(run), "run.args", Rule.TooMany, INVALID_JOB)


def test_env_rules() raises:
    """Environment names and values are bounded and clean, and the names the
    loader, the sandbox and the agent read are refused, under `invalid-env`,
    for a native body (`native.env`) and a run (`run.env`)."""
    var f = "native.env"
    var many = _native()
    many.env = TextMap()
    for i in range(MAX_ENV + 1):
        _ = many.env.insert("K" + String(i), "")
    _expect(_nerr(many), f, Rule.TooMany, INVALID_ENV)
    _expect(_rerr(RunSpec.from_native(many)), "run.env", Rule.TooMany, INVALID_ENV)

    def one(key: String, value: String) -> NativeSpec:
        var n = _native()
        n.env = _env1(key, value)
        return n^

    _expect(_nerr(one("", "v")), f, Rule.Empty, INVALID_ENV)
    _expect(_nerr(one(_long(MAX_ENV_KEY_LEN + 1), "v")), f, Rule.TooLong, INVALID_ENV)
    var bad_keys: List[String] = ["1A", "A-B", "A=B", "A B", "A" + chr(0), "\u00e9"]
    for key in bad_keys:
        _expect(_nerr(one(key, "v")), f, Rule.BadChars, INVALID_ENV)
    var reserved: List[String] = [
        "DYLD_INSERT_LIBRARIES",
        "DYLD_",
        "LD_PRELOAD",
        "SANDBOX_X",
        "JS_AGENT_RUN",
        "__XPC_DYLD_LIBRARY_PATH",
        "MALLOC_CONF",
        "MALLOCX",
        "MallocStackLogging",
        "MallocLogFile",
        "OBJC_PRINT_IMAGES",
        "OBJC_DEBUG",
        "__XPC_X",
        "JS_FOO",
        "HOME",
        "TMPDIR",
        "BASH_FUNC_ulimit",
    ]
    for key in reserved:
        _expect(_nerr(one(key, "v")), f, Rule.Reserved, INVALID_ENV)
    _expect(_nerr(one("A", _long(MAX_ENV_VALUE_LEN + 1))), f, Rule.TooLong, INVALID_ENV)
    _expect(_nerr(one("A", "x" + chr(0) + "y")), f, Rule.BadChars, INVALID_ENV)
    var ok = _native()
    ok.env = _env1("_A9", "line one\nline two \u202e")
    _ = ok.env.insert("LDX", "")
    _ = ok.env.insert("__X", "")
    _ = ok.env.insert("MALLO", "")
    _ = ok.env.insert("OBJC", "")
    _ = ok.env.insert("dyld_lower", _long(MAX_ENV_VALUE_LEN))
    _ok(_nerr(ok))


# ---- paths -------------------------------------------------------------------


def test_paths_are_relative_and_clean() raises:
    """The working directory, an input `dest` and an output path are relative
    paths below the exec root as a mount's `rel` is, under `invalid-job`; only
    the working directory may be empty."""
    var c = INVALID_JOB

    def cwd(value: String) -> Optional[ValidationError]:
        var n = _native()
        n.cwd = value.copy()
        return _nerr(n)

    _expect(cwd(_long(MAX_REL_LEN + 1)), "native.cwd", Rule.TooLong, c)
    var chars: List[String] = ["a:b", "a,b", "a\\b", "a" + chr(0) + "b", "a\u202e"]
    for bad in chars:
        _expect(cwd(bad), "native.cwd", Rule.BadChars, c)
    var escapes: List[String] = ["/abs", "..", "a/../b", "a/.."]
    for bad in escapes:
        _expect(cwd(bad), "native.cwd", Rule.Escapes, c)
    var empties: List[String] = ["a//b", "a/", ".", "a/./b"]
    for bad in empties:
        _expect(cwd(bad), "native.cwd", Rule.Empty, c)
    var goods: List[String] = ["", "a", "a/b.c/d"]
    for good in goods:
        _ok(cwd(good))
    var dest_empty = _native()
    dest_empty.inputs = _ins(_stage(""))
    _expect(_nerr(dest_empty), "native.inputs", Rule.Empty, c)
    var dest_up = _native()
    dest_up.inputs = _ins(_stage("../x"))
    _expect(_nerr(dest_up), "native.inputs", Rule.Escapes, c)
    var out_empty = _native()
    out_empty.outputs = _outs([""])
    _expect(_nerr(out_empty), "native.outputs", Rule.Empty, c)
    var out_abs = _native()
    out_abs.outputs = _outs(["/etc"])
    _expect(_nerr(out_abs), "native.outputs", Rule.Escapes, c)


def test_stage_ids_and_mount_inputs_are_checked() raises:
    """A stage id is `sha256:` and 64 lower case hex digits (a short, long,
    upper-case, other-algorithm, bare or empty one is refused `invalid-job`
    on the inputs), and a mount input follows the mount rules
    (`invalid-mount`)."""
    var bare = String(_sid()[byte=7:])
    var bad: List[String] = [
        "sha256:" + bare.upper(),
        String(_sid()[byte = 0 : _sid().byte_length() - 1]),
        _sid() + "0",
        "sha512:" + bare,
        bare,
        "",
    ]
    for id in bad:
        var n = _native()
        n.inputs = _ins(InputRef.stage(id, "d", Placement.ReadOnly))
        _expect(_nerr(n), "native.inputs", Rule.BadChars, INVALID_JOB)
    var climb = _native()
    climb.inputs = _ins(InputRef.mount("cache", "../x", "d"))
    _expect(_nerr(climb), "mounts.rel", Rule.Escapes, INVALID_MOUNT)
    var no_root = _native()
    no_root.inputs = _ins(InputRef.mount("", "x", "d"))
    _expect(_nerr(no_root), "mounts.root_name", Rule.Empty, INVALID_MOUNT)
    var fine = _native()
    fine.inputs = _ins(InputRef.mount("cache", "x/y", "d"))
    _ok(_nerr(fine))


def test_inputs_do_not_overlap() raises:
    """Two inputs may not share a `dest` or nest one inside the other, and
    two outputs may not name one path; a sibling that only shares a name
    prefix is fine."""
    var f = "native.inputs"

    def at(dests: List[String]) -> Optional[ValidationError]:
        var n = _native()
        n.inputs = _dests(dests)
        return _nerr(n)

    _expect(at(["a", "a"]), f, Rule.Duplicate, INVALID_JOB)
    _expect(at(["a", "a/b"]), f, Rule.Inconsistent, INVALID_JOB)
    _expect(at(["a/b", "a"]), f, Rule.Inconsistent, INVALID_JOB)
    _ok(at(["a", "ab", "a.b", "b/a"]))
    var dup = _native()
    dup.outputs.append(_out("out/a.o", OutputKind.Dir))
    _expect(_nerr(dup), "native.outputs", Rule.Duplicate, INVALID_JOB)


def test_inputs_and_outputs_are_counted() raises:
    """The input and output counts are capped under `invalid-job`; the caps
    pass."""
    var inputs = List[InputRef]()
    var outputs = List[OutputSpec]()
    for i in range(MAX_INPUTS):
        inputs.append(_stage("d" + String(i)))
    for i in range(MAX_OUTPUTS):
        outputs.append(OutputSpec("o" + String(i), OutputKind.File))
    var ok = _native()
    ok.inputs = inputs.copy()
    ok.outputs = outputs.copy()
    _ok(_nerr(ok))
    var over_in = _native()
    over_in.inputs = inputs.copy()
    over_in.inputs.append(_stage("extra"))
    _expect(_nerr(over_in), "native.inputs", Rule.TooMany, INVALID_JOB)
    var over_out = _native()
    over_out.outputs = outputs.copy()
    over_out.outputs.append(OutputSpec("extra", OutputKind.File))
    _expect(_nerr(over_out), "native.outputs", Rule.TooMany, INVALID_JOB)


def test_paths_that_collide_on_a_case_insensitive_volume_are_refused() raises:
    """Paths that APFS treats as one name are one name here: they differ by
    case, or by Unicode normalisation. Input dests and output paths take
    ASCII only, so a composed and a decomposed `e` with an accent are refused
    outright, and the case fold of the rest is exact."""
    var c = INVALID_JOB
    var dup = _native()
    dup.inputs = _dests(["A", "a"])
    _expect(_nerr(dup), "native.inputs", Rule.Duplicate, c)
    var nested = _native()
    nested.inputs = _dests(["Src", "sRC/x"])
    _expect(_nerr(nested), "native.inputs", Rule.Inconsistent, c)
    var out_dup = _native()
    out_dup.inputs = List[InputRef]()
    out_dup.outputs = _outs(["A", "a"])
    _expect(_nerr(out_dup), "native.outputs", Rule.Duplicate, c)
    var out_nested = _native()
    out_nested.inputs = List[InputRef]()
    out_nested.outputs = _outs(["A", "a/b"])
    _expect(_nerr(out_nested), "native.outputs", Rule.Inconsistent, c)
    var forms: List[String] = ["caf\u00e9", "cafe\u0301"]
    for dest in forms:
        var i = _native()
        i.inputs = _dests([dest])
        _expect(_nerr(i), "native.inputs", Rule.BadChars, c)
        var o = _native()
        o.inputs = List[InputRef]()
        o.outputs = _outs([dest])
        _expect(_nerr(o), "native.outputs", Rule.BadChars, c)
        var w = _native()
        w.cwd = dest.copy()
        _expect(_nerr(w), "native.cwd", Rule.BadChars, c)


def test_outputs_do_not_overlap_each_other_or_the_inputs() raises:
    """An output may not nest in, contain or equal another output or an input
    `dest`: `out` beside `out/a.o`, and a job writing into a staged input, are
    refused; siblings that share a name prefix pass."""
    var c = INVALID_JOB
    var f = "native.outputs"
    var nested = _native()
    nested.outputs = [_out("out", OutputKind.Dir), _out("out/a.o", OutputKind.File)]
    _expect(_nerr(nested), f, Rule.Inconsistent, c)
    var reversed = _native()
    reversed.outputs = [_out("out/a.o", OutputKind.File), _out("out", OutputKind.Dir)]
    _expect(_nerr(reversed), f, Rule.Inconsistent, c)
    var same = _native()
    same.outputs = [_out("src", OutputKind.Dir)]
    _expect(_nerr(same), f, Rule.Duplicate, c)
    var inside = _native()
    inside.outputs = [_out("src/gen.o", OutputKind.File)]
    _expect(_nerr(inside), f, Rule.Inconsistent, c)
    var over = _native()
    over.inputs = _ins(_stage("a/b"))
    over.outputs = [_out("a", OutputKind.Dir)]
    _expect(_nerr(over), f, Rule.Inconsistent, c)
    var siblings = _native()
    siblings.outputs = [_out("out", OutputKind.Dir), _out("outer", OutputKind.File), _out("srcs", OutputKind.File)]
    _ok(_nerr(siblings))


def main() raises:
    test_native_spec_wire_form()
    test_a_body_asking_for_unix_sockets_and_local_mounts_has_its_own_words()
    test_local_mounts_is_false_when_absent_and_left_out_when_false()
    test_both_conversions_keep_the_option_and_the_level()
    test_a_populated_run_keeps_every_field_through_conversion()
    test_a_run_has_no_ports_and_a_native_body_declares_them()
    test_minimal_native_start_takes_defaults()
    test_unknown_fields_in_a_native_spec_are_ignored()
    test_an_unknown_confinement_value_is_refused()
    test_a_run_body_decodes_its_defaults_and_refuses_what_it_cannot_read()
    test_program_rules()
    test_a_bundle_entrypoint_program_is_accepted()
    test_a_malformed_bundle_entrypoint_is_refused()
    test_bundle_without_the_slash_is_an_ordinary_relative_path()
    test_native_args_are_bounded()
    test_env_rules()
    test_paths_are_relative_and_clean()
    test_stage_ids_and_mount_inputs_are_checked()
    test_inputs_do_not_overlap()
    test_inputs_and_outputs_are_counted()
    test_paths_that_collide_on_a_case_insensitive_volume_are_refused()
    test_outputs_do_not_overlap_each_other_or_the_inputs()
    print("test_run: PASS")
