# =============================================================================
# test_native.mojo: the parts of a native job (`NetworkLevel`, `Placement`,
# `OutputKind`, `TreeUnavailable`, `InputRef`, `OutputSpec`).
#
# The port of the wire-form tests of crates/js-agent-wire/tests/native_job.rs
# and native_old_agent.rs that do not need a body or a job.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.native import (
    BUNDLE_ENTRYPOINT_MAX,
    BUNDLE_PROGRAM_PREFIX,
    INPUT_MOUNT,
    INPUT_STAGE,
    INPUT_TREE,
    InputRef,
    NetworkLevel,
    OutputKind,
    OutputSpec,
    Placement,
    TreeUnavailable,
)

comptime STAGE = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _input_text(i: InputRef) -> String:
    var buf = List[UInt8]()
    i.write_json(buf)
    return text_of(buf)


def _output_text(o: OutputSpec) -> String:
    var buf = List[UInt8]()
    o.write_json(buf)
    return text_of(buf)


def _input(text: String) raises -> InputRef:
    return InputRef.from_json(parse_document(text))


def _input_refused(text: String) raises:
    try:
        _ = _input(text)
    except e:
        return
    assert_true(False, "decoded: " + text)


def _output_refused(text: String) raises:
    try:
        _ = OutputSpec.from_json(parse_document(text))
    except e:
        return
    assert_true(False, "decoded: " + text)


def test_the_bundle_constants() raises:
    """The program prefix is `@bundle/` and an entrypoint is at most 64
    bytes."""
    assert_equal(String(BUNDLE_PROGRAM_PREFIX), "@bundle/")
    assert_equal(BUNDLE_ENTRYPOINT_MAX, 64)


def test_open_level_round_trips() raises:
    """Every level a native body can ask for is written as its own word and
    reads back as itself: `off`, `loopback`, `loopback_unix`, `on` and
    `open`, none written as another."""
    var levels: List[NetworkLevel] = [
        NetworkLevel.Off,
        NetworkLevel.Loopback,
        NetworkLevel.LoopbackUnix,
        NetworkLevel.On,
        NetworkLevel.Open,
    ]
    var words: List[String] = ["off", "loopback", "loopback_unix", "on", "open"]
    for i in range(len(levels)):
        var buf = List[UInt8]()
        levels[i].write_json(buf)
        assert_equal(text_of(buf), '"' + words[i] + '"')
        assert_equal(String(levels[i].name()), words[i])
        assert_equal(String(levels[i]), words[i])
        assert_true(NetworkLevel.from_json(parse_document('"' + words[i] + '"')) == levels[i])
        for j in range(len(levels)):
            assert_equal(levels[i] == levels[j], i == j)
            assert_equal(levels[i] != levels[j], i != j)


def test_an_unknown_level_is_refused() raises:
    """A level this version does not know, a wrong case and a JSON type that
    is not a string are decode errors, never a default."""
    var bad: List[String] = ['"wide"', '"Open"', '"bridge"', "1", "null", "[]"]
    for text in bad:
        try:
            _ = NetworkLevel.from_json(parse_document(text))
        except e:
            continue
        assert_true(False, "decoded: " + text)


def test_placement_words_and_unknowns() raises:
    """A placement is `read_only` or `writable`; another word is refused."""
    assert_true(Placement.from_json(parse_document('"read_only"')) == Placement.ReadOnly)
    assert_true(Placement.from_json(parse_document('"writable"')) == Placement.Writable)
    assert_true(Placement.ReadOnly != Placement.Writable)
    assert_true(Placement.ReadOnly == Placement.ReadOnly)
    assert_equal(String(Placement.ReadOnly), "read_only")
    assert_equal(String(Placement.Writable.name()), "writable")
    var buf = List[UInt8]()
    Placement.Writable.write_json(buf)
    assert_equal(text_of(buf), '"writable"')
    var refused = False
    try:
        _ = Placement.from_json(parse_document('"shared"'))
    except e:
        refused = True
    assert_true(refused)


def test_output_kind_words_and_unknowns() raises:
    """An output kind is `file` or `dir`; another word is refused."""
    assert_true(OutputKind.from_json(parse_document('"file"')) == OutputKind.File)
    assert_true(OutputKind.from_json(parse_document('"dir"')) == OutputKind.Dir)
    assert_true(OutputKind.File != OutputKind.Dir)
    assert_true(OutputKind.File == OutputKind.File)
    assert_equal(String(OutputKind.File), "file")
    assert_equal(String(OutputKind.Dir.name()), "dir")
    var buf = List[UInt8]()
    OutputKind.Dir.write_json(buf)
    assert_equal(text_of(buf), '"dir"')
    var refused = False
    try:
        _ = OutputKind.from_json(parse_document('"socket"'))
    except e:
        refused = True
    assert_true(refused)


def test_tree_unavailable_words_and_unknowns() raises:
    """A tree's `unavailable` is `fail` or `job_stages`; another word is
    refused, so a start never reads as a guess."""
    assert_true(TreeUnavailable.from_json(parse_document('"fail"')) == TreeUnavailable.Fail)
    assert_true(TreeUnavailable.from_json(parse_document('"job_stages"')) == TreeUnavailable.JobStages)
    assert_true(TreeUnavailable.Fail != TreeUnavailable.JobStages)
    assert_true(TreeUnavailable.Fail == TreeUnavailable.Fail)
    assert_equal(String(TreeUnavailable.Fail), "fail")
    assert_equal(String(TreeUnavailable.JobStages.name()), "job_stages")
    var buf = List[UInt8]()
    TreeUnavailable.JobStages.write_json(buf)
    assert_equal(text_of(buf), '"job_stages"')
    var refused = False
    try:
        _ = TreeUnavailable.from_json(parse_document('"retry"'))
    except e:
        refused = True
    assert_true(refused)


def test_input_and_output_defaults_are_the_narrow_ones() raises:
    """An input with no placement is read-only and an output with no kind is
    a file; a tree with no `dest` has the exec root's empty one and fails
    when unavailable. A default never grants write access or a directory."""
    var stage = _input('{"type": "stage", "stage_id": "' + STAGE + '", "dest": "d"}')
    assert_true(stage.is_stage() and not stage.is_mount() and not stage.is_tree())
    assert_true(stage.placement == Placement.ReadOnly)
    var output = OutputSpec.from_json(parse_document('{"path": "p"}'))
    assert_true(output.kind == OutputKind.File)
    var tree = _input('{"type": "tree", "digest": "' + STAGE + '"}')
    assert_true(tree.is_tree())
    assert_equal(tree.dest, "")
    assert_true(tree.placement == Placement.ReadOnly)
    assert_true(tree.unavailable == TreeUnavailable.Fail)


def test_every_input_has_its_wire_form() raises:
    """Each input is an object tagged by `type`, written with the members of
    its variant in declaration order, every default written out, and read
    back as itself."""
    var stage = InputRef.stage(STAGE, "src", Placement.Writable)
    var stage_text = '{"type":"stage","stage_id":"' + STAGE + '","dest":"src","placement":"writable"}'
    assert_equal(_input_text(stage), stage_text)
    assert_true(_input(stage_text) == stage)
    var mount = InputRef.mount("cache", "sdk/14", "sdk")
    var mount_text = '{"type":"mount","root_name":"cache","rel":"sdk/14","dest":"sdk"}'
    assert_equal(_input_text(mount), mount_text)
    assert_true(_input(mount_text) == mount)
    assert_true(mount.is_mount() and mount.kind == INPUT_MOUNT)
    var tree = InputRef.tree(STAGE, "src", Placement.ReadOnly, TreeUnavailable.JobStages)
    var tree_text = (
        '{"type":"tree","digest":"' + STAGE + '","dest":"src","placement":"read_only","unavailable":"job_stages"}'
    )
    assert_equal(_input_text(tree), tree_text)
    assert_true(_input(tree_text) == tree)
    assert_true(stage.kind == INPUT_STAGE and tree.kind == INPUT_TREE)
    var default_tree = InputRef.tree(STAGE, "")
    assert_equal(
        _input_text(default_tree),
        '{"type":"tree","digest":"' + STAGE + '","dest":"","placement":"read_only","unavailable":"fail"}',
    )


def test_an_output_has_its_wire_form() raises:
    """An output is `{"path":..,"kind":..}`, the kind written even when it is
    a file, and reads back as itself."""
    var file = OutputSpec("out/a.o", OutputKind.File)
    assert_equal(_output_text(file), '{"path":"out/a.o","kind":"file"}')
    var dir = OutputSpec("out/logs", OutputKind.Dir)
    assert_equal(_output_text(dir), '{"path":"out/logs","kind":"dir"}')
    assert_true(OutputSpec.from_json(parse_document('{"path":"out/logs","kind":"dir"}')) == dir)


def test_unknown_members_of_inputs_and_outputs_are_ignored() raises:
    """A member a newer sender adds to an input or an output is ignored and a
    round trip drops it."""
    var stage = _input('{"type":"stage","stage_id":"' + STAGE + '","dest":"d","extra":true}')
    assert_false("extra" in _input_text(stage))
    var mount = _input('{"type":"mount","root_name":"c","rel":"r","dest":"d","extra":[1]}')
    assert_false("extra" in _input_text(mount))
    var out = OutputSpec.from_json(parse_document('{"path":"p","extra":{"a":1}}'))
    assert_false("extra" in _output_text(out))


def test_an_input_that_cannot_be_read_is_refused() raises:
    """An unknown input type, a missing or non-text type, an unknown
    placement or `unavailable` value, a missing required member, a null
    default member and a body that is not an object are decode errors."""
    _input_refused('{"type": "volume", "dest": "a"}')
    _input_refused('{"dest": "a"}')
    _input_refused('{"type": 1}')
    _input_refused('"stage"')
    _input_refused('{"type":"stage","stage_id":"' + STAGE + '","dest":"d","placement":"shared"}')
    _input_refused('{"type":"stage","stage_id":"' + STAGE + '","dest":"d","placement":null}')
    _input_refused('{"type":"stage","dest":"d"}')
    _input_refused('{"type":"stage","stage_id":"' + STAGE + '"}')
    _input_refused('{"type":"mount","rel":"r","dest":"d"}')
    _input_refused('{"type":"mount","root_name":"c","dest":"d"}')
    _input_refused('{"type":"mount","root_name":"c","rel":"r"}')
    _input_refused('{"type":"tree","dest":"src"}')
    _input_refused('{"type":"tree","digest":"' + STAGE + '","dest":"src","unavailable":"retry"}')
    _input_refused('{"type":"tree","digest":"' + STAGE + '","dest":null}')


def test_an_output_that_cannot_be_read_is_refused() raises:
    """An output with no path, an unknown kind or a body that is not an
    object is a decode error."""
    _output_refused("{}")
    _output_refused('{"path":"a","kind":"socket"}')
    _output_refused('{"path":"a","kind":null}')
    _output_refused('"a"')


def test_inputs_and_outputs_compare_by_every_field() raises:
    """Two inputs (or outputs) are equal only when every field is, the
    variant included."""
    var a = InputRef.stage(STAGE, "d", Placement.ReadOnly)
    assert_true(a == InputRef.stage(STAGE, "d", Placement.ReadOnly))
    assert_false(a != InputRef.stage(STAGE, "d", Placement.ReadOnly))
    assert_true(a != InputRef.stage("x", "d", Placement.ReadOnly))
    assert_true(a != InputRef.stage(STAGE, "e", Placement.ReadOnly))
    assert_true(a != InputRef.stage(STAGE, "d", Placement.Writable))
    assert_true(a != InputRef.tree(STAGE, "d"))
    var m = InputRef.mount("r", "p", "d")
    assert_true(m != InputRef.mount("s", "p", "d"))
    assert_true(m != InputRef.mount("r", "q", "d"))
    var t = InputRef.tree("x", "d")
    assert_true(t != InputRef.tree("y", "d"))
    assert_true(t != InputRef.tree("x", "d", Placement.ReadOnly, TreeUnavailable.JobStages))
    var o = OutputSpec("p", OutputKind.File)
    assert_true(o == OutputSpec("p", OutputKind.File))
    assert_true(o != OutputSpec("q", OutputKind.File))
    assert_true(o != OutputSpec("p", OutputKind.Dir))
    assert_false(o != OutputSpec("p", OutputKind.File))


def main() raises:
    test_the_bundle_constants()
    test_open_level_round_trips()
    test_an_unknown_level_is_refused()
    test_placement_words_and_unknowns()
    test_output_kind_words_and_unknowns()
    test_tree_unavailable_words_and_unknowns()
    test_input_and_output_defaults_are_the_narrow_ones()
    test_every_input_has_its_wire_form()
    test_an_output_has_its_wire_form()
    test_unknown_members_of_inputs_and_outputs_are_ignored()
    test_an_input_that_cannot_be_read_is_refused()
    test_an_output_that_cannot_be_read_is_refused()
    test_inputs_and_outputs_compare_by_every_field()
    print("test_native: PASS")
