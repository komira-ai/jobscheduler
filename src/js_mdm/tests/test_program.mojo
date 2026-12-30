# =============================================================================
# test_program.mojo: the program: its exit codes, its version and its random
# source.
#
# Ports crates/js-mdm/tests/main_binary.rs: the_program_exits_as_documented and
# the_system_random_source_fills_the_buffer_with_fresh_bytes.
#
# The Rust test runs the built binary. A Mojo test binary cannot run the program
# `js-mdm`, so `the_program_exits_as_documented` runs the library's `cli_run`
# with the program's real parts (`RealHost`, `Net`, `SystemRandom`), on the
# three command lines that refuse before they touch anything, whoever runs the
# test: `--help`, no arguments, and `fetch --dir relative/dir` (a relative
# directory, or root, is refused first). `main.mojo` forwards to
# `main_program`, which is `cli_run` over the same parts and `exit`, and holds
# nothing else.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import RealHost
from js_mdm import Env, Net, StringOutput, SystemRandom, VERSION, cli_run
from js_mdm.fixtures import all_zero, argv, bytes_equal


struct _Ran(Movable):
    var code: Int
    var out: String
    var err: String

    def __init__(out self, code: Int, var out_: String, var err: String):
        self.code = code
        self.out = out_^
        self.err = err^


def _program(words: List[String]) -> _Ran:
    """The program's real parts on the command line `words`."""
    var env = Env(RealHost(), Net(True), SystemRandom(), 0)
    var out = StringOutput()
    var err = StringOutput()
    var code = cli_run(words, env, out, err)
    return _Ran(code, out.text(), err.text())


def test_the_program_exits_as_documented() raises:
    """Help exits 0 on stdout, a command line the parser refuses exits 2 with
    nothing on stdout, and a refused verb exits 2 with REFUSED on stderr."""
    var help = _program(argv("--help"))
    assert_equal(help.code, 0)
    assert_true("Usage: js-mdm" in help.out, help.out)
    var bare = _program(List[String]())
    assert_equal(bare.code, 2)
    assert_equal(bare.out, "")
    assert_true(bare.err.byte_length() > 0, "no reason for a bare js-mdm")
    var relative = _program(argv("fetch", "--dir", "relative/dir"))
    assert_equal(relative.code, 2)
    assert_true(relative.err.startswith("REFUSED: "), relative.err)


def test_the_version_is_the_name_and_the_workspace_version() raises:
    """`--version` prints `js-mdm <version>` on stdout and exits 0. (No Rust
    counterpart: clap prints it in Rust and the test binary never asked.)"""
    var ran = _program(argv("--version"))
    assert_equal(ran.code, 0)
    assert_equal(ran.err, "")
    assert_equal(ran.out, "js-mdm " + VERSION + "\n")
    assert_equal(VERSION, "0.1.0")


def test_the_system_random_source_fills_the_buffer_with_fresh_bytes() raises:
    """Two fills of 32 bytes differ and are not all zero: a secret made from the
    source would otherwise be guessable."""
    var source = SystemRandom()
    var a = List[UInt8](length=32, fill=UInt8(0))
    var b = List[UInt8](length=32, fill=UInt8(0))
    source.fill(a)
    source.fill(b)
    assert_true(not all_zero(a), "the first fill is all zero")
    assert_true(not bytes_equal(a, b), "two fills are the same bytes")


def main() raises:
    test_the_program_exits_as_documented()
    test_the_version_is_the_name_and_the_workspace_version()
    test_the_system_random_source_fills_the_buffer_with_fresh_bytes()
