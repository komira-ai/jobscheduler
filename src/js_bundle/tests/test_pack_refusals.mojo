# =============================================================================
# test_pack_refusals.mojo: what the packer refuses, so that it never writes
# what the extractor would refuse.
#
# Ports crates/js-bundle/tests/pack.rs:
#   files_with_set_id_or_sticky_bits_are_refused, hard_linked_files_are_refused,
#   sockets_and_fifos_are_refused, names_outside_the_rules_are_refused,
#   symlinks_are_held_to_the_walker,
#   names_that_differ_only_in_case_are_refused,
#   a_directory_that_cannot_be_read_is_an_io_error,
#   finder_leftovers_are_refused, a_symlinked_root_is_refused and
#   a_symlinked_root_is_refused_with_a_trailing_slash_too.
#
# What differs from Rust:
#   - The socket is bound at a path of at most 107 bytes: the farm's temporary
#     directory is too deep for a socket's path (the reason the Rust lane does
#     not run `sockets_and_fifos_are_refused` there), so a scratch path that is
#     too long is reached through `/proc/self/fd/<descriptor of root>/s`; where
#     there is neither a short path nor `/proc`, the test says it is skipped and
#     why.
#   - A name whose bytes are not UTF-8 is refused as `ForbiddenByte` at the
#     directory's path (the listing cannot give the name); the Rust test has no
#     such case, because Rust lists the raw name.
# =============================================================================

from libc.dir_walk import list_dir
from libc.owned_fd import OwnedFd
from libc.path_calls import link_create_only
from libc.unix_socket import unix_listen
from std.os.path import exists
from std.testing import assert_equal, assert_true

from js_bundle import (
    EntryDefect,
    LinkDefect,
    NameDefect,
    PackError,
    TreeRefusal,
    pack_tar,
)
from js_bundle._testing import Scratch, link, make_fifo, remove_file, write_text


def _pack_error(root: String) raises -> PackError:
    """The refusal of `pack_tar`; raises `Error` when it packs."""
    try:
        _ = pack_tar(root)
    except e:
        return e.copy()
    raise Error("packed " + root)


def _tree_refusal(error: PackError) raises -> TreeRefusal:
    assert_true(error.kind == PackError.TREE, String(error))
    return error.refusal.value().copy()


def test_files_with_set_id_or_sticky_bits_are_refused() raises:
    for mode in List[Int](0o4755, 0o2755, 0o1644):
        var scratch = Scratch()
        write_text(scratch.root(), "f", "x", mode)
        var got = _pack_error(scratch.root())
        assert_true(got == PackError.set_id("f", mode), String(got))


def test_a_file_with_another_name_is_refused() raises:
    var scratch = Scratch()
    write_text(scratch.root(), "a", "x", 0o644)
    _ = link_create_only(scratch.root() + "/a", scratch.root() + "/b")
    var got = _pack_error(scratch.root())
    assert_true(got.kind == PackError.HARD_LINKED, String(got))
    assert_equal(got.links, 2)


def _bind_in(scratch: Scratch, name: String) raises -> Optional[OwnedFd]:
    """A listening socket named `name` below the scratch root, or none when no
    path short enough can name it (the reason is printed)."""
    var direct = scratch.root() + "/" + name
    if direct.byte_length() < 100:
        return Optional[OwnedFd](unix_listen(direct))
    var through = "/proc/self/fd/" + String(Int(scratch.root_raw())) + "/" + name
    if exists("/proc/self/fd"):
        return Optional[OwnedFd](unix_listen(through))
    print(
        "test_pack_refusals: SKIPPED the socket case: the scratch path is "
        + String(direct.byte_length())
        + " bytes, over what a socket's path holds, and this host has no /proc to shorten it"
    )
    return Optional[OwnedFd](None)


def test_sockets_and_fifos_are_refused() raises:
    var scratch = Scratch()
    var listener = _bind_in(scratch, "s")
    if listener:
        var got = _pack_error(scratch.root())
        assert_true(got == PackError.special("s"), String(got))
        listener = Optional[OwnedFd](None)
        remove_file(scratch.root() + "/s")
    make_fifo(scratch.root() + "/p")
    var fifo = _pack_error(scratch.root())
    assert_true(fifo == PackError.special("p"), String(fifo))


def test_names_outside_the_rules_are_refused() raises:
    var cases = List[(String, NameDefect)]()
    cases.append(("caf\u00e9", NameDefect.ForbiddenByte))
    cases.append(("a b", NameDefect.ForbiddenByte))
    cases.append((".Trashes", NameDefect.RootReserved))
    cases.append(("._x", NameDefect.AppleDouble))
    for case in cases:
        var scratch = Scratch()
        write_text(scratch.root(), case[0], "x", 0o644)
        var refusal = _tree_refusal(_pack_error(scratch.root()))
        assert_true(refusal.kind == TreeRefusal.PATH, case[0])
        assert_true(refusal.name_defect == case[1], case[0])


def test_a_name_that_is_not_utf8_is_refused_as_a_forbidden_byte() raises:
    var scratch = Scratch()
    var bad = List[UInt8](Span(String("a").as_bytes()))
    bad.append(0xFF)
    bad.append(UInt8(ord("b")))
    var name = String(unsafe_from_utf8=Span(bad))
    write_text(scratch.root(), name, "x", 0o644)
    var refusal = _tree_refusal(_pack_error(scratch.root()))
    assert_true(refusal.kind == TreeRefusal.PATH)
    assert_true(refusal.name_defect == NameDefect.ForbiddenByte)
    # the scratch directory cannot list the name either, so the test removes the file itself
    remove_file(scratch.root() + "/" + name)


def test_symlinks_are_held_to_the_walker() raises:
    var up = Scratch()
    link(up.root(), "up", "..")
    var escapes = _tree_refusal(_pack_error(up.root()))
    assert_true(escapes.kind == TreeRefusal.LINK)
    assert_true(escapes.link_defect == LinkDefect.Escapes)
    var absolute = Scratch()
    link(absolute.root(), "abs", "/etc")
    var target = _tree_refusal(_pack_error(absolute.root()))
    assert_true(target.kind == TreeRefusal.TARGET)
    assert_true(target.name_defect == NameDefect.Absolute)
    var inside = Scratch()
    write_text(inside.root(), "d/f", "x", 0o644)
    link(inside.root(), "d/ok", "../d/f")
    _ = pack_tar(inside.root())


def test_names_that_differ_only_in_case_are_refused() raises:
    var scratch = Scratch()
    write_text(scratch.root(), "a", "1", 0o644)
    write_text(scratch.root(), "A", "2", 0o644)
    var listed = len(_names(scratch.root()))
    if listed != 2:
        print("test_pack_refusals: SKIPPED the case-collision case: this volume is case-insensitive and holds one of `a` and `A`")
        return
    var refusal = _tree_refusal(_pack_error(scratch.root()))
    assert_true(refusal.kind == TreeRefusal.ENTRY)
    assert_true(refusal.entry_defect == EntryDefect.CaseCollision)


def _names(dir: String) raises -> List[String]:
    var out = List[String]()
    var entries = list_dir(dir)
    for i in range(len(entries)):
        out.append(entries[i].path)
    return out^


def test_a_directory_that_cannot_be_read_is_an_io_error() raises:
    var scratch = Scratch()
    assert_true(_pack_error(scratch.root() + "/missing").kind == PackError.IO)
    write_text(scratch.root(), "f", "x", 0o644)
    assert_true(_pack_error(scratch.root() + "/f").kind == PackError.IO)


def test_finder_leftovers_are_refused() raises:
    for name in List[String](".DS_Store", "__MACOSX"):
        var scratch = Scratch()
        write_text(scratch.root(), "d/f", "x", 0o644)
        write_text(scratch.root(), "d/" + name, "x", 0o644)
        var got = _pack_error(scratch.root())
        assert_true(got == PackError.excluded("d/" + name), String(got))


def test_a_symlinked_root_is_refused() raises:
    var scratch = Scratch()
    write_text(scratch.root(), "f", "x", 0o644)
    link(scratch.outside(), "root-link", scratch.root())
    var path = scratch.outside() + "/root-link"
    assert_true(_pack_error(path).kind == PackError.ROOT_SYMLINK)
    _ = pack_tar(scratch.root())


def test_a_symlinked_root_is_refused_with_a_trailing_slash_too() raises:
    # a trailing slash makes the system resolve a link, so the check cannot be a plain lstat
    var scratch = Scratch()
    write_text(scratch.root(), "f", "x", 0o644)
    link(scratch.outside(), "root-link", scratch.root())
    for suffix in List[String]("/", "/.", "/./", "//"):
        var spelled = scratch.outside() + "/root-link" + suffix
        assert_true(_pack_error(spelled).kind == PackError.ROOT_SYMLINK, suffix)


def test_the_messages_of_the_pack_errors() raises:
    assert_equal(
        String(PackError.special("s")), '"s" is neither a directory, a regular file nor a symlink'
    )
    assert_equal(
        String(PackError.set_id("f", 0o4755)), '"f" has the mode 4755, which sets a set-id or sticky bit'
    )
    assert_equal(String(PackError.hard_linked("a", 2)), '"a" has 2 hard links; a layer holds none')
    assert_equal(String(PackError.excluded("d/.DS_Store")), '"d/.DS_Store" is a Finder leftover; remove it before packing')
    assert_equal(String(PackError.root_symlink("r")), '"r" is a symlink; name the directory it points to')
    assert_equal(String(PackError.io("p", "No such file or directory")), "p: No such file or directory")
    assert_equal(String(PackError.write("disk full")), "writing the archive: disk full")
    assert_equal(
        String(PackError.tree(TreeRefusal.path("a b", NameDefect.ForbiddenByte))),
        'path "a b" has a byte outside 0x21..=0x7e',
    )
    assert_true(PackError.special("a") != PackError.special("b"))
    assert_true(PackError.special("a") != PackError.excluded("a"))


def main() raises:
    test_files_with_set_id_or_sticky_bits_are_refused()
    test_a_file_with_another_name_is_refused()
    test_sockets_and_fifos_are_refused()
    test_names_outside_the_rules_are_refused()
    test_a_name_that_is_not_utf8_is_refused_as_a_forbidden_byte()
    test_symlinks_are_held_to_the_walker()
    test_names_that_differ_only_in_case_are_refused()
    test_a_directory_that_cannot_be_read_is_an_io_error()
    test_finder_leftovers_are_refused()
    test_a_symlinked_root_is_refused()
    test_a_symlinked_root_is_refused_with_a_trailing_slash_too()
    test_the_messages_of_the_pack_errors()
    print("test_pack_refusals: PASS")
