# =============================================================================
# test_edges.mojo: the refusals and failures of the program that the other tests do not reach: the command lines clap
# would refuse in a way the goldens do not hold, a failed write to standard output, an index that lacks what it must,
# the file-system calls of the program on paths that fail, and the helpers of `js_bundle_cli.testing` on the inputs
# they refuse. Each one runs in process over `run_with` or over the module it names.
# =============================================================================

from std.sys import argv
from std.testing import assert_equal, assert_false, assert_true

from oci import FakeOciRegistry

from js_bundle_cli import MemoryOutput, program_args, run_with
from js_bundle_cli._fs import (
    make_dir,
    make_dirs,
    read_regular,
    read_whole,
    remove_dir,
    remove_tree,
    rename,
    write_file,
)
from js_bundle_cli._layout_out import _staged_name
from js_bundle_cli.services import read_file_text
from js_bundle_cli.testing import (
    REGISTRY_HOST,
    Edit,
    FakeServices,
    Scratch,
    edit_json_file,
    fs_exists,
    fs_mkdir,
    fs_mkfifo,
    fs_remove,
    fs_snapshot,
    fs_write,
    fs_write_bytes,
    json_has,
    json_string,
    packed,
    rewrite,
    run,
    verify_args,
    words,
)


def _refused(args: List[String], text: String) raises:
    """Exit 2, nothing on stdout, `text` in the message on stderr."""
    var ran = run(args)
    assert_equal(ran.status, 2, ran.err)
    assert_equal(ran.out, "")
    assert_true(ran.err.find(text).or_else(-1) >= 0, text + ": " + ran.err)


def _failed(args: List[String], text: String) raises:
    """Exit 1, nothing on stdout, `js-bundle: ` and `text` on stderr."""
    var ran = run(args)
    assert_equal(ran.status, 1, ran.err)
    assert_equal(ran.out, "")
    assert_true(ran.err.startswith("js-bundle: "), ran.err)
    assert_true(ran.err.find(text).or_else(-1) >= 0, text + ": " + ran.err)


def test_a_command_line_clap_refuses_exits_2_with_its_reason() raises:
    """A stray word, a flag given a value it does not take, an unknown top-level flag, and a verb without its layout
    are each refused on stderr with the text clap prints, and nothing on stdout."""
    _refused(words("pack", "stray"), "unexpected argument 'stray' found")
    _refused(words("pack", "--system-path=x"), "unexpected value 'x' for '--system-path' found; no more were expected")
    _refused(words("pack", "-x"), "unexpected argument '-x' found")
    _refused(words("-x"), "unexpected argument '-x' found")
    _refused(words("verify", "--scratch", "s"), "<LAYOUT>")
    _refused(words("push", "--to", String(REGISTRY_HOST) + "/team/bundle:1"), "<LAYOUT>")
    _refused(words("pack", "--env", "foo"), "invalid value 'foo' for '--env <OP:NAME=VALUE>': expected OP:NAME=VALUE")
    _refused(words("pack", "--env", "set=x"), "invalid value 'set=x' for '--env <OP:NAME=VALUE>': expected OP:NAME=VALUE")


def test_a_flag_that_names_no_tree_is_refused_by_its_least_name() raises:
    """With two licences that name no tree, the refusal names the one that sorts first."""
    var work = Scratch()
    var tree = work.join("tree")
    fs_mkdir(tree)
    var args = words(
        "pack", "--out", work.join("out"), "--name", "n", "--bundle-version", "1.0.0", "--os-version", "14.0",
        "--tree", "main=" + tree, "--license", "main=MIT", "--source-url", "main=https://example.invalid/m",
        "--license", "zeta=MIT", "--license", "alpha=MIT",
    )
    _failed(args, "--license names \"alpha\", which is no --tree")
    assert_false(fs_exists(work.join("out")))
    work.remove()


def test_an_os_version_that_is_not_dotted_is_refused() raises:
    """`--os-version` that is not a dotted version exits 1 and writes nothing."""
    var work = Scratch()
    var tree = work.join("tree")
    fs_mkdir(tree)
    var args = words(
        "pack", "--out", work.join("out"), "--name", "n", "--bundle-version", "1.0.0", "--os-version", "fourteen",
        "--tree", "main=" + tree, "--license", "main=MIT", "--source-url", "main=https://example.invalid/m",
    )
    var ran = run(args)
    assert_equal(ran.status, 1, ran.err)
    assert_true(ran.err.startswith("js-bundle: "), ran.err)
    assert_false(fs_exists(work.join("out")))
    work.remove()


def test_a_layout_with_a_trailing_slash_is_named_without_a_doubled_separator() raises:
    """A layout directory without an index, given as `out/` is reported as `out/index.json`, as Rust's `Path::join` words it."""
    var work = Scratch()
    var made = packed(work, "out", "edges")
    fs_remove(made.layout + "/index.json")
    var layout = made.layout + "/"
    var ran = run(words("inspect", layout))
    assert_equal(ran.status, 1, ran.err)
    assert_equal(ran.err, "js-bundle: " + layout + "index.json: No such file or directory (os error 2)\n")
    work.remove()


def test_an_index_without_what_the_reader_needs_is_refused_with_the_missing_field() raises:
    """An index.json with no `manifests`, with `manifests` not a list, and with an entry without a digest each exit 1
    naming the field."""
    var work = Scratch()
    var made = packed(work, "out", "edges")
    fs_write(made.layout + "/index.json", "{}")
    _failed(words("inspect", made.layout), "missing field `manifests`")
    fs_write(made.layout + "/index.json", '{"manifests": 1}')
    _failed(words("inspect", made.layout), "invalid type: expected a sequence for `manifests`")
    fs_write(made.layout + "/index.json", '{"manifests": [{}]}')
    _failed(words("inspect", made.layout), "missing field `digest`")
    work.remove()


def test_a_layer_of_an_unknown_media_type_is_refused_by_verify() raises:
    """A manifest whose layer has a media type no bundle layer has exits 1 before any layer is read."""
    var work = Scratch()
    var made = packed(work, "out", "edges")
    var edits = List[Edit]()
    edits.append(Edit.set("layers/0/mediaType", '"application/x.unknown"'))
    rewrite(made.layout, edits, List[Edit]())
    var ran = run(verify_args(made.layout, work.join("scratch")))
    assert_equal(ran.status, 1, ran.err)
    assert_true(ran.err.startswith("js-bundle: "), ran.err)
    assert_false(fs_exists(work.join("scratch")))
    work.remove()


def test_a_closed_standard_output_fails_inspect_verify_and_push_with_its_reason() raises:
    """Each command whose last act is its line on stdout exits 1 with `js-bundle: <reason>` when that write fails."""
    var work = Scratch()
    var made = packed(work, "out", "edges")
    var services = FakeServices()
    var inspect = words("inspect", made.layout)
    var err = MemoryOutput()
    assert_equal(run_with(inspect, MemoryOutput.closed("stdout is closed"), err.copy(), services), 1)
    assert_equal(err.text(), "js-bundle: stdout is closed\n")

    var verify = verify_args(made.layout, work.join("scratch"))
    var err_verify = MemoryOutput()
    assert_equal(run_with(verify, MemoryOutput.closed("stdout is closed"), err_verify.copy(), services), 1)
    assert_equal(err_verify.text(), "js-bundle: stdout is closed\n")

    var push = words("push", made.layout, "--to", String(REGISTRY_HOST) + "/team/bundle:1", "--plain-http")
    services.serve(FakeOciRegistry(String(REGISTRY_HOST)))
    var err_push = MemoryOutput()
    assert_equal(run_with(push, MemoryOutput.closed("stdout is closed"), err_push.copy(), services), 1)
    assert_equal(err_push.text(), "js-bundle: stdout is closed\n")
    work.remove()


def test_push_refuses_a_target_that_is_no_location_and_a_registry_that_cannot_be_opened() raises:
    """A `--to` that names no registry exits 1; so does a push when the services have no registry to open."""
    var work = Scratch()
    var made = packed(work, "out", "edges")
    _failed(words("push", made.layout, "--to", "no spaces allowed:1"), "")
    var ran = run(words("push", made.layout, "--to", String(REGISTRY_HOST) + "/team/bundle:1", "--plain-http"))
    assert_equal(ran.status, 1, ran.err)
    assert_equal(ran.err, "js-bundle: no registry is served\n")
    work.remove()


def _utf8_reason(path: String) -> String:
    try:
        _ = read_file_text(path)
    except e:
        return String(e)
    return String()


def test_a_password_file_that_is_not_utf8_is_refused_whichever_way_it_is_broken() raises:
    """Bytes that are not UTF-8 raise `stream did not contain valid UTF-8`, both when the replacement characters are
    longer than the bytes they replace and when they are as long."""
    var work = Scratch()
    var longer = work.join("longer")
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    fs_write_bytes(longer, bytes)
    var same = work.join("same")
    var truncated = List[UInt8]()
    truncated.append(UInt8(0xF0))
    truncated.append(UInt8(0x90))
    truncated.append(UInt8(0x80))
    fs_write_bytes(same, truncated)
    assert_equal(_utf8_reason(longer), "stream did not contain valid UTF-8")
    assert_equal(_utf8_reason(same), "stream did not contain valid UTF-8")
    work.remove()


def test_the_file_calls_name_the_path_that_failed() raises:
    """A directory under a file, a rename of nothing, a directory that exists, a write into a missing directory and a
    read of a link each fail with the path and the words of the system."""
    var work = Scratch()
    var file = work.join("file")
    fs_write(file, "x")

    var raised = String()
    try:
        make_dirs(file + "/below/deeper")
    except e:
        raised = String(e)
    assert_equal(raised, file + "/below: Not a directory (os error 20)")

    raised = String()
    try:
        rename(work.join("missing"), work.join("to"))
    except e:
        raised = String(e)
    assert_equal(raised, work.join("to") + ": No such file or directory (os error 2)")

    raised = String()
    try:
        make_dir(work.path())
    except e:
        raised = String(e)
    assert_equal(raised, work.path() + ": File exists (os error 17)")

    var empty = List[UInt8]()
    raised = String()
    try:
        write_file(work.join("missing/below"), Span(empty))
    except e:
        raised = String(e)
    assert_equal(raised, work.join("missing/below") + ": No such file or directory (os error 2)")

    raised = String()
    try:
        _ = read_whole(work.join("missing"))
    except e:
        raised = String(e)
    assert_equal(raised, "No such file or directory (os error 2)")

    raised = String()
    try:
        _ = read_regular(work.path(), 10)
    except e:
        raised = String(e)
    assert_equal(raised, work.path() + " is not a regular file")

    assert_false(remove_tree(work.join("missing")))
    assert_false(remove_dir(work.join("missing")))
    work.remove()


def test_the_staging_name_of_a_layout_is_a_dotted_partial_beside_it() raises:
    """`out/` stages as `.out.partial` in its parent, a bare name in the current directory, and a path keeps its
    directory."""
    assert_equal(_staged_name("a/b/out"), "a/b/.out.partial")
    assert_equal(_staged_name("a/b/out//"), "a/b/.out.partial")
    assert_equal(_staged_name("out"), ".out.partial")


def test_the_program_arguments_leave_out_the_program_name() raises:
    """`program_args` is the process arguments after the first."""
    assert_equal(len(program_args()) + 1, len(argv()))


def test_the_test_helpers_report_what_they_find() raises:
    """`fs_exists` answers False for nothing, `fs_mkfifo` raises for a path it cannot make, `fs_snapshot` lists files
    in order, `json_has` answers False beyond the end of an array and below a string, and `edit_json_file` rebuilds
    an array around the element it edits."""
    var work = Scratch()
    assert_false(fs_exists(work.join("nothing")))
    fs_write(work.join("plain"), "x")
    assert_false(fs_exists(work.join("plain/below")))
    var raised = String()
    try:
        fs_mkfifo(work.join("missing/fifo"))
    except e:
        raised = String(e)
    assert_equal(raised, "mkfifo " + work.join("missing/fifo") + " failed")
    fs_mkfifo(work.join("fifo"))
    assert_true(fs_exists(work.join("fifo")))

    fs_write(work.join("b"), "two")
    fs_write(work.join("a"), "one")
    var snapshot = fs_snapshot(work.path())
    assert_true(snapshot.startswith("a "), snapshot)
    assert_true(snapshot.find("\nb ").or_else(-1) > 0, snapshot)

    var doc = work.join("doc.json")
    fs_write(doc, '{"list": [1, 2], "text": "x"}')
    assert_true(json_has(doc, "/list/1"))
    assert_false(json_has(doc, "/list/2"))
    assert_false(json_has(doc, "/text/inner"))
    assert_false(json_has(doc, "/missing"))
    var edits = List[Edit]()
    edits.append(Edit.set("list/0", "9"))
    edit_json_file(doc, edits)
    assert_equal(json_string(doc, "/text"), "x")
    assert_true(json_has(doc, "/list/0"))
    var again = List[Edit]()
    again.append(Edit.push_copy("list", 0))
    edit_json_file(doc, again)
    assert_true(json_has(doc, "/list/2"))
    work.remove()


def test_packing_that_fails_raises_with_the_reason() raises:
    """`packed` into a directory that exists raises the program's refusal."""
    var work = Scratch()
    fs_mkdir(work.join("out"))
    var raised = String()
    try:
        _ = packed(work, "out", "edges")
    except e:
        raised = String(e)
    assert_true(raised.startswith("pack failed: js-bundle: "), raised)
    work.remove()


def main() raises:
    test_a_layout_with_a_trailing_slash_is_named_without_a_doubled_separator()
    test_a_command_line_clap_refuses_exits_2_with_its_reason()
    test_a_flag_that_names_no_tree_is_refused_by_its_least_name()
    test_an_os_version_that_is_not_dotted_is_refused()
    test_an_index_without_what_the_reader_needs_is_refused_with_the_missing_field()
    test_a_layer_of_an_unknown_media_type_is_refused_by_verify()
    test_a_closed_standard_output_fails_inspect_verify_and_push_with_its_reason()
    test_push_refuses_a_target_that_is_no_location_and_a_registry_that_cannot_be_opened()
    test_a_password_file_that_is_not_utf8_is_refused_whichever_way_it_is_broken()
    test_the_file_calls_name_the_path_that_failed()
    test_the_staging_name_of_a_layout_is_a_dotted_partial_beside_it()
    test_the_program_arguments_leave_out_the_program_name()
    test_the_test_helpers_report_what_they_find()
    test_packing_that_fails_raises_with_the_reason()
    print("test_edges: PASS")
