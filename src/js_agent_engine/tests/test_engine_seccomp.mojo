# The seccomp profile every contained job runs under and the file it is kept in, ported from
# crates/js-agent/src/cli_runtime/seccomp.rs and the profile tests of
# crates/js-agent/tests/agent/cli_runtime/runtime/create.rs: the bytes are the pinned Rust file's (its SHA-256
# is spelled out here, not computed from a copy, so an edit of the profile fails this test until the pin is
# changed on purpose), the file is written once and left alone while it is right, and a changed or shorter
# file is replaced through a temporary file and a rename.
#
# Not ported: a directory whose name is not UTF-8 (a Mojo `String` cannot hold one).
#
# Catches: a profile that differs from the pin by one byte, a profile named but never written, a copy that
# differs from the pin and is trusted because it exists, a file written half-way (a leftover temporary
# file), a profile directory with a comma (Docker would read the path as more than a file name), and a
# profile file the engine, which runs as another user, cannot read.

from std.os import listdir, mkdir
from std.os.path import exists, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from libc.path_calls import lstat

from js_agent_engine.seccomp import PROFILE_FILE, ProfileErrorKind, install_profile, profile

comptime PROFILE_SHA256 = "e2bbdceda151ab5482a7ffeca6a8650ab5d111c8ed65ba7fb8f5ca2b95bcef67"


def _sha256_of(text: String) -> String:
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    var sum = sha256(Span(bytes))
    return hex_lower(Span(sum))


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def test_the_profile_is_the_pinned_file_byte_for_byte() raises:
    assert_equal(_sha256_of(profile()), String(PROFILE_SHA256))
    assert_equal(profile().byte_length(), 19_543)
    assert_true(profile().startswith('{\n\t"defaultAction": "SCMP_ACT_ERRNO",'), "a default-deny filter")
    assert_equal(String(PROFILE_FILE), "seccomp+pinned.json")
    assert_false("/" in String(PROFILE_FILE), "a file name, whose `+` no run id has")


def test_install_writes_the_pinned_profile_and_names_it() raises:
    var dir = realpath(mkdtemp())
    var path = install_profile(dir)
    assert_equal(path, dir + "/" + String(PROFILE_FILE))
    assert_equal(_sha256_of(_read(path)), String(PROFILE_SHA256))
    assert_equal(lstat(path).value().mode & 0o777, 0o644, "the engine, another user, can read it")
    var names = listdir(dir)
    assert_equal(len(names), 1, "no temporary file is left behind")
    assert_equal(names[0], String(PROFILE_FILE))


def test_a_file_that_is_right_is_left_alone() raises:
    var dir = realpath(mkdtemp())
    var path = install_profile(dir)
    var before = lstat(path).value().inode
    assert_equal(install_profile(dir), path)
    assert_equal(lstat(path).value().inode, before, "a rewrite goes through a rename, which is another file")
    assert_equal(len(listdir(dir)), 1)


def test_a_changed_or_shorter_file_is_written_again() raises:
    var dir = realpath(mkdtemp())
    var path = dir + "/" + String(PROFILE_FILE)
    _write(path, '{"defaultAction":"SCMP_ACT_ALLOW"}')
    assert_equal(install_profile(dir), path)
    assert_equal(_sha256_of(_read(path)), String(PROFILE_SHA256), "a file that exists is not trusted")
    var whole = profile()
    _write(path, String(whole[byte=0 : whole.byte_length() - 1]))
    var before = lstat(path).value().inode
    assert_equal(install_profile(dir), path)
    assert_equal(_sha256_of(_read(path)), String(PROFILE_SHA256), "one byte short is not the pin")
    assert_true(lstat(path).value().inode != before)
    _write(path, profile() + "\n")
    _ = install_profile(dir)
    assert_equal(_sha256_of(_read(path)), String(PROFILE_SHA256), "one byte more is not the pin")
    assert_equal(len(listdir(dir)), 1)


def test_a_directory_with_a_comma_is_refused_and_nothing_is_written() raises:
    var parent = realpath(mkdtemp())
    var dir = parent + "/a,b"
    # The directory exists, so the refusal is the comma and not a missing path.
    mkdir(dir)
    var said = String("accepted")
    var kind = ProfileErrorKind.IO
    try:
        _ = install_profile(dir)
    except e:
        said = e.message.copy()
        kind = e.kind
    assert_true(kind == ProfileErrorKind.INVALID_INPUT)
    assert_equal(said, "the directory must be UTF-8 without a comma")
    assert_false(exists(dir + "/" + String(PROFILE_FILE)))
    assert_equal(len(listdir(dir)), 0)


def test_a_directory_that_is_not_there_is_an_io_error() raises:
    var parent = realpath(mkdtemp())
    var said = String("accepted")
    var kind = ProfileErrorKind.INVALID_INPUT
    try:
        _ = install_profile(parent + "/no/such/root")
    except e:
        said = e.message.copy()
        kind = e.kind
    assert_true(kind == ProfileErrorKind.IO)
    assert_false(said == "accepted")
    assert_false(exists(parent + "/no"))


def main() raises:
    test_the_profile_is_the_pinned_file_byte_for_byte()
    test_install_writes_the_pinned_profile_and_names_it()
    test_a_file_that_is_right_is_left_alone()
    test_a_changed_or_shorter_file_is_written_again()
    test_a_directory_with_a_comma_is_refused_and_nothing_is_written()
    test_a_directory_that_is_not_there_is_an_io_error()
    print("test_engine_seccomp: PASS")
