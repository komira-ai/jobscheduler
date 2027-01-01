# =============================================================================
# test_read_only.mojo: tripwires for the watcher's read-only design.
#
# The port of crates/js-watch/tests/read_only.rs. The guarantee itself is
# structural: a `Watcher` is built from, and holds, only a `CloudView`, a
# `StatusSource` and an `AlertSink`, and none of those traits has a call that
# makes, changes or ends anything at a cloud. These tests do not prove that;
# they fail loudly when someone changes the shape that makes it true (a method
# added to one of the traits, a spend call named in a module the watch path
# runs through).
#
# The Rust tests read the sources under crates/. These read the Mojo sources
# of the three packages the watcher is made of (src/js_watch, src/js_alert and
# src/js_provider_lambdalabs), which the package's `test_data` stages under
# `mojo/<package>/`. The scan of where `Aborter` is named covers those three
# packages only, not the whole repository: a package outside them is not
# staged here. A Mojo string literal is not a call, so the scan reads each
# file without its comments, docstrings and string literals; the Rust scan
# reads without comments. `__init__.mojo` of js_watch only re-exports the
# abort side and is read as part of it.
# =============================================================================

from std.os import listdir
from std.os.path import isdir
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from runtime_paths import test_tmpdir

from js_alert import FakeSink
from js_watch import CloudView, FakeStatus, Seen, Settings, Status, Stray, ViewError, Watcher

# Where the BUCK file stages the sources of each package.
comptime _ROOT: String = "mojo"


# --- a cloud that can only read ---------------------------------------------------


struct ReadsOnly(CloudView, Copyable, Movable):
    """A cloud that can only read: it has the three calls of `CloudView` and
    nothing else, no client and no terminate."""

    def __init__(out self):
        pass

    def cloud(self) -> String:
        return "reads-only"

    def instances(self) raises ViewError -> List[Seen]:
        return List[Seen]()

    def strays(self) raises ViewError -> List[Stray]:
        return List[Stray]()


def test_a_watcher_runs_on_a_cloud_that_can_only_read() raises:
    """The test compiles only while `CloudView` needs no more than that: add a
    required spend call to the trait and `ReadsOnly` stops satisfying it."""
    var status = FakeStatus(Status())
    var settings = Settings(60_000_000_000, 1, 60_000_000_000, 60_000_000_000)
    var watcher = Watcher(ReadsOnly(), status^, FakeSink(), settings)
    var report = watcher.tick(0)
    assert_equal(report.instances, 0)
    assert_equal(report.alerts, 0)


# --- the scan -----------------------------------------------------------------------


def _calls() -> List[String]:
    """The words that mean a call that makes, changes or ends something at a
    cloud."""
    return [
        "terminate",
        "release",
        "launch",
        "create_",
        "delete",
        "stop",
        "kill",
        "destroy",
        "cancel",
        "shutdown",
        ".post(",
        ".delete(",
        ".put(",
    ]


def _holders() -> List[String]:
    """The names of the types that have such calls, and of the handles that
    hold them. Built from parts, so that this file does not name the
    provider's raw API either."""
    return [
        String("Lambda", "Api"),
        String("LambdaProvider"),
        String("Http", "Api"),
        String("CapacityProvider"),
        String("Aborter"),
        String("LambdaTarget"),
        String("client.aborter"),
        String("aborter("),
    ]


def _spend_side() -> List[String]:
    """The files of the package that hold the spend side, by name: the abort
    and the handle it uses, the client builder, the fake abort target and the
    re-exports. Every other file of the package is the watch path and is
    scanned."""
    return ["abort.mojo", "client.mojo", "fake.mojo", "__init__.mojo"]


def _spends(text: String, types: Bool) -> List[String]:
    """The spend words in `text` (code only); with `types`, the holders too."""
    var found = List[String]()
    var calls = _calls()
    for i in range(len(calls)):
        if calls[i] in text:
            found.append(calls[i].copy())
    if types:
        var holders = _holders()
        for i in range(len(holders)):
            if holders[i] in text:
                found.append(holders[i].copy())
    return found^


def _words(found: List[String]) -> String:
    var text = String()
    for i in range(len(found)):
        if i > 0:
            text += "|"
        text += found[i]
    return text^


def _code_of(text: String) -> String:
    """`text` without its comments (from `#` to the end of the line) and with
    every string literal, triple-quoted ones included, cut to `""`."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var i = 0
    var n = len(bytes)
    while i < n:
        var c = bytes[i]
        if c == 35:  # '#'
            while i < n and bytes[i] != 10:
                i += 1
            continue
        if c == 34 or c == 39:  # '"' or "'"
            var triple = i + 2 < n and bytes[i + 1] == c and bytes[i + 2] == c
            i += 3 if triple else 1
            while i < n:
                if bytes[i] == 92:  # '\\'
                    i += 2
                    continue
                if bytes[i] == c:
                    if not triple:
                        i += 1
                        break
                    if i + 2 < n and bytes[i + 1] == c and bytes[i + 2] == c:
                        i += 3
                        break
                i += 1
            out.append(34)
            out.append(34)
            continue
        out.append(c)
        i += 1
    return String(unsafe_from_utf8=Span(out))


def _routes_to_abort(name: String, code: String) -> Bool:
    """Whether the code of the file `name` of the watch path reaches the abort
    module: only `cli.mojo`, which dispatches the `abort` command, and
    `__init__.mojo`, which re-exports it, may."""
    if name == "cli.mojo" or name == "__init__.mojo":
        return False
    return "from .abort" in code or "js_watch.abort" in code or "import abort" in code


def test_the_scan_finds_a_spend_word_and_only_then() raises:
    assert_equal(_words(_spends("api.terminate(id)", False)), "terminate")
    assert_equal(_words(_spends("agent.post(url)", False)), ".post(")
    assert_equal(_words(_spends("client.cancel()", False)), "cancel")
    var raw = String("Lambda", "Api")
    var typed = String("var x: ", raw, "[T]")
    assert_equal(_words(_spends(typed, True)), raw)
    assert_equal(_words(_spends("client.aborter(t)", True)), "client.aborter|aborter(")
    assert_equal(len(_spends(typed, False)), 0)
    assert_equal(len(_spends("self.reader.tagged()", True)), 0)
    var hidden = String('keep # terminate\n"""doc stop"""\nx """kill\n stop """ y "s stop" w')
    assert_equal(_code_of(hidden), 'keep \n""\nx "" y "" w')
    assert_equal(len(_spends(_code_of(hidden), True)), 0)
    assert_equal(_code_of("a 'it\\'s stop' b # c"), 'a "" b ')
    # The way onto the spend side: the abort module and its target.
    assert_true(_routes_to_abort("watcher.mojo", "from .abort import command"))
    assert_true(_routes_to_abort("view.mojo", "from js_watch.abort import abort"))
    assert_false(_routes_to_abort("cli.mojo", "from .abort import command"))
    assert_false(_routes_to_abort("__init__.mojo", "from .abort import abort"))
    assert_false(_routes_to_abort("watcher.mojo", "from .status import read_all"))
    assert_equal(_words(_spends("from .abort import LambdaTarget", True)), "LambdaTarget")


# --- the staged sources -------------------------------------------------------------


def _mojo_files(dir: String) raises -> List[String]:
    """Every `.mojo` file under `dir`, found by walking it."""
    var found = List[String]()
    var names = listdir(dir)
    for i in range(len(names)):
        var path = dir + "/" + names[i]
        if isdir(path):
            var inner = _mojo_files(path)
            for j in range(len(inner)):
                found.append(inner[j].copy())
        elif path.endswith(".mojo"):
            found.append(path.copy())
    return found^


def _require_files(dir: String) raises -> List[String]:
    """The `.mojo` files under `dir`; raises when it holds none, so a source
    list that was not staged cannot pass a scan by being empty."""
    var found = _mojo_files(dir)
    if len(found) == 0:
        raise Error(String("no source is staged under ", dir))
    return found^


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _name_of(path: String) -> String:
    var at = path.rfind("/").or_else(-1)
    return String(path[byte = at + 1 : path.byte_length()])


def _is_spend_side(name: String) -> Bool:
    var side = _spend_side()
    for i in range(len(side)):
        if side[i] == name:
            return True
    return False


def test_the_watch_path_names_no_spend_call() raises:
    var all = _require_files(_ROOT + "/js_watch")
    assert_true(len(all) >= 9, String("the scan found ", len(all), " files"))
    var watch = List[String]()
    var spend = 0
    for i in range(len(all)):
        if _is_spend_side(_name_of(all[i])):
            spend += 1
        else:
            watch.append(all[i].copy())
    assert_equal(spend, len(_spend_side()))
    # The read side of the Lambda client implements the reads for every client,
    # so it names the trait of the client; it names no call that spends.
    var read = _ROOT + "/js_provider_lambdalabs/js_provider_lambdalabs/read.mojo"
    var read_code = _code_of(_read(read))
    assert_equal(_words(_spends(read_code, False)), "", read)
    for i in range(len(watch)):
        var watch_code = _code_of(_read(watch[i]))
        assert_equal(_words(_spends(watch_code, True)), "", watch[i])
        assert_false(_routes_to_abort(_name_of(watch[i]), watch_code), String(watch[i], " reaches the abort module"))


def test_an_empty_staged_list_fails_the_scan() raises:
    var dir = test_tmpdir() + "/watch_read_only_empty"
    _ = mkdirat(at_cwd(), dir, 0o700)
    var failed = False
    try:
        _ = _require_files(dir)
    except e:
        failed = True
        assert_true("no source is staged" in String(e))
    assert_true(failed)


# --- the methods of the traits --------------------------------------------------------


def _methods(text: String, header: String) raises -> List[String]:
    """The names of the methods the trait `header` declares in `text`, found
    by reading the block from its opening line to the first line that starts at
    column 0, in either spelling of a declaration (`def`, `fn`). Names come
    back in the order of the file."""
    var start = text.find(header).or_else(-1)
    if start < 0:
        raise Error(String(header, " not found"))
    var names = List[String]()
    var lines = String(text[byte = start : text.byte_length()]).split("\n")
    for i in range(1, len(lines)):
        var line = String(lines[i])
        if line.byte_length() > 0 and line.as_bytes()[0] != 32 and line.as_bytes()[0] != 9:
            break
        var rest = String(line.lstrip())
        var declaration = String()
        if rest.startswith("def "):
            declaration = String(rest[byte=4 : rest.byte_length()])
        elif rest.startswith("fn "):
            declaration = String(rest[byte=3 : rest.byte_length()])
        else:
            continue
        var end = 0
        var bytes = declaration.as_bytes()
        while end < len(bytes) and bytes[end] != 40 and bytes[end] != 91 and bytes[end] != 32:
            end += 1
        names.append(String(declaration[byte=0:end]))
    return names^


def _same(got: List[String], want: List[String], what: String) raises:
    """Asserts that `got` and `want` hold the same names, whatever the order."""
    assert_equal(len(got), len(want), what)
    for i in range(len(want)):
        var found = False
        for j in range(len(got)):
            if got[j] == want[i]:
                found = True
        assert_true(found, String(what, ": ", want[i], " is not declared"))


def test_the_traits_the_watcher_is_built_from_have_exactly_their_methods() raises:
    var lambda_api = _read(_ROOT + "/js_provider_lambdalabs/js_provider_lambdalabs/api.mojo")
    _same(_methods(lambda_api, "trait LambdaRead"), ["read_instances", "read_instance_types"], "LambdaRead")
    var view = _read(_ROOT + "/js_watch/js_watch/view.mojo")
    _same(_methods(view, "trait CloudView"), ["cloud", "instances", "strays"], "CloudView")
    var status = _read(_ROOT + "/js_watch/js_watch/status.mojo")
    _same(_methods(status, "trait StatusSource"), ["read"], "StatusSource")
    var sink = _read(_ROOT + "/js_alert/js_alert/sink.mojo")
    _same(_methods(sink, "trait AlertSink"), ["send"], "AlertSink")


def test_the_reader_of_the_methods_sees_every_spelling_of_a_declaration() raises:
    var text = String(
        "trait T:\n"
        '    """A doc that says def x(self) in words."""\n'
        "    def a(self):\n"
        "        ...\n"
        "    def b[X: Int](self):\n"
        "        ...\n"
        "    fn c(\n"
        "        self,\n"
        "    ):\n"
        "        ...\n"
        "    @staticmethod\n"
        "    def d() -> Int:\n"
        "        ...\n"
        "\n"
        "def not_in_the_trait():\n"
        "    pass\n"
    )
    var found = _methods(text, "trait T")
    assert_equal(len(found), 4)
    _same(found, ["a", "b", "c", "d"], "T")
    var absent = False
    try:
        _ = _methods(text, "trait Missing")
    except e:
        absent = True
    assert_true(absent)


# --- where Aborter may be named -------------------------------------------------------


def _aborter_leaks(paths: List[String], texts: List[String]) -> List[String]:
    """The files of `paths` (path from the staged root, with the text at the
    same index) that name `Aborter` where it may not be named: it is for
    operator tooling, so only the provider package that defines it and the
    abort side of `js_watch` (and the tests of both) may."""
    var allowed: List[String] = [
        "js_provider_lambdalabs/",
        "js_watch/js_watch/abort.mojo",
        "js_watch/js_watch/client.mojo",
        "js_watch/tests/test_abort_lambda.mojo",
        "js_watch/tests/test_read_only.mojo",
    ]
    var leaks = List[String]()
    for i in range(len(paths)):
        if "Aborter" not in texts[i]:
            continue
        var permitted = False
        for j in range(len(allowed)):
            if paths[i].startswith(allowed[j]):
                permitted = True
        if not permitted:
            leaks.append(paths[i].copy())
    return leaks^


def test_the_aborter_is_named_only_where_operator_tooling_lives() raises:
    var paths: List[String] = [
        "js_lease_server/js_lease_server/x.mojo",
        "js_watch/js_watch/watcher.mojo",
        "js_watch/js_watch/abort.mojo",
        "js_provider_lambdalabs/js_provider_lambdalabs/y.mojo",
        "js_watch/js_watch/view.mojo",
    ]
    var texts: List[String] = ["import Aborter", "Aborter", "Aborter", "Aborter", "nothing"]
    var sample = _aborter_leaks(paths, texts)
    assert_equal(len(sample), 2)
    assert_equal(sample[0], "js_lease_server/js_lease_server/x.mojo")
    assert_equal(sample[1], "js_watch/js_watch/watcher.mojo")

    var found_paths = List[String]()
    var found_texts = List[String]()
    var packages: List[String] = ["js_watch", "js_alert", "js_provider_lambdalabs"]
    for p in range(len(packages)):
        var files = _require_files(_ROOT + "/" + packages[p])
        for i in range(len(files)):
            found_paths.append(String(files[i][byte = _ROOT.byte_length() + 1 : files[i].byte_length()]))
            found_texts.append(_read(files[i]))
    assert_true(len(found_paths) > 20, String("the scan found ", len(found_paths), " files"))
    assert_equal(len(_aborter_leaks(found_paths, found_texts)), 0)


def main() raises:
    test_a_watcher_runs_on_a_cloud_that_can_only_read()
    test_the_scan_finds_a_spend_word_and_only_then()
    test_the_watch_path_names_no_spend_call()
    test_an_empty_staged_list_fails_the_scan()
    test_the_traits_the_watcher_is_built_from_have_exactly_their_methods()
    test_the_reader_of_the_methods_sees_every_spelling_of_a_declaration()
    test_the_aborter_is_named_only_where_operator_tooling_lives()
    print("test_read_only: PASS")
