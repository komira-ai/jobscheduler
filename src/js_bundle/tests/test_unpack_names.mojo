# =============================================================================
# test_unpack_names.mojo: the extractor against hostile names, paths, links and
# entry types: every refusal of the format's hostile-content table that is
# about what an entry is called or is, each with the archive that provokes it,
# and the check that nothing was created outside the target directory.
#
# Ports the "names", "symlinks" and "entry types and modes" sections of
# crates/js-bundle/tests/unpack_hostile.rs:
#   absolute_paths_are_refused, dot_dot_components_are_refused,
#   names_outside_the_allowed_bytes_are_refused,
#   special_and_over_long_names_are_refused,
#   duplicate_and_case_colliding_paths_are_refused,
#   a_child_before_its_parent_is_refused,
#   a_symlink_made_earlier_in_the_archive_is_not_written_through,
#   a_symlink_that_leaves_the_tree_is_refused,
#   a_symlink_that_stays_inside_is_admitted,
#   a_symlink_chain_that_climbs_through_another_symlink_is_refused,
#   bad_symlink_targets_are_refused,
#   the_walker_follows_the_kernel_through_dangling_files_and_loops,
#   hardlinks_are_refused, devices_fifos_sockets_and_unknown_types_are_refused,
#   set_id_and_sticky_bits_never_reach_the_disk,
#   a_directory_or_symlink_with_a_size_is_refused and
#   mixed_case_volume_names_are_refused_as_entries.
# The limits are in test_unpack_limits.mojo, the records and the stream in
# test_unpack_records.mojo.
# =============================================================================

from libc.path_calls import readlink
from std.testing import assert_equal, assert_true

from js_bundle import EntryDefect, LinkDefect, NameDefect, TreeRefusal, UnpackError
from js_bundle._testing import Entry, Run, Tar, b, extract, mode_of, rep, snapshot


def _path_defect(run: Run) raises -> NameDefect:
    var refusal = run.tree_refusal()
    assert_true(refusal.kind == TreeRefusal.PATH, String(refusal))
    return refusal.name_defect


def _target_defect(tar: List[UInt8]) raises -> NameDefect:
    var refusal = extract(tar).tree_refusal()
    assert_true(refusal.kind == TreeRefusal.TARGET, String(refusal))
    return refusal.name_defect


def _link_defect(tar: List[UInt8]) raises -> LinkDefect:
    var refusal = extract(tar).tree_refusal()
    assert_true(refusal.kind == TreeRefusal.LINK, String(refusal))
    return refusal.link_defect


def _entry_defect_is(run: Run, defect: EntryDefect) raises -> Bool:
    var refusal = run.tree_refusal()
    return refusal.kind == TreeRefusal.ENTRY and refusal.entry_defect == defect


def _link_defect_is(run: Run, defect: LinkDefect) raises -> Bool:
    var refusal = run.tree_refusal()
    return refusal.kind == TreeRefusal.LINK and refusal.link_defect == defect


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


# ---- names ----


def test_absolute_paths_are_refused() raises:
    var tar = Tar()
    tar.file("/etc/passwd", "x")
    var run = extract(tar.end())
    assert_true(_path_defect(run) == NameDefect.Absolute)
    run.scratch.assert_contained()


def test_dot_dot_components_are_refused() raises:
    for name in List[String]("../outside/x", "a/../../outside/x", "a/..", ".."):
        var tar = Tar()
        tar.dir("a")
        tar.file(name, "x")
        var run = extract(tar.end())
        assert_true(_path_defect(run) == NameDefect.DotComponent, name)
        run.scratch.assert_contained()


def test_names_outside_the_allowed_bytes_are_refused() raises:
    var names = List[List[UInt8]]()
    names.append(_bytes(0xFF, 0xFE))
    names.append(b("caf\u00e9"))
    names.append(b("a b"))
    names.append(b("a\tb"))
    names.append(_bytes(0x61, 0x7F, 0x62))
    for name in names:
        var entry = Entry.raw(name, "0")
        entry.set_data(b("x"))
        var tar = Tar()
        tar.entry(entry)
        assert_true(_path_defect(extract(tar.end())) == NameDefect.ForbiddenByte)


def test_special_and_over_long_names_are_refused() raises:
    for name in List[String](".fseventsd", ".Spotlight-V100", ".Trashes", ".metadata_never_index"):
        var tar = Tar()
        tar.dir(name)
        assert_true(_path_defect(extract(tar.end())) == NameDefect.RootReserved, name)
    var apple = Tar()
    apple.dir("d")
    apple.file("d/._x", "x")
    assert_true(_path_defect(extract(apple.end())) == NameDefect.AppleDouble)

    var component = Tar()
    component.long_file(rep("a", 256), "x")
    assert_true(_path_defect(extract(component.end())) == NameDefect.ComponentTooLong)

    var path = Tar()
    path.long_file(rep("a", 255) + "/" + rep("a", 254) + "/ab", "x")
    assert_true(_path_defect(extract(path.end())) == NameDefect.TooLong)

    var deep = Tar()
    deep.long_file(rep("a/", 64) + "a", "x")
    assert_true(_path_defect(extract(deep.end())) == NameDefect.TooDeep)


def test_duplicate_and_case_colliding_paths_are_refused() raises:
    var twice = Tar()
    twice.file("a", "1")
    twice.file("a", "2")
    assert_true(_entry_defect_is(extract(twice.end()), EntryDefect.Duplicate))
    var dir_then_file = Tar()
    dir_then_file.dir("a")
    dir_then_file.file("a", "2")
    assert_true(_entry_defect_is(extract(dir_then_file.end()), EntryDefect.Duplicate))
    var case = Tar()
    case.file("a", "1")
    case.file("A", "2")
    assert_true(_entry_defect_is(extract(case.end()), EntryDefect.CaseCollision))
    var nested = Tar()
    nested.dir("d")
    nested.file("d/X", "1")
    nested.file("d/x", "2")
    assert_true(_entry_defect_is(extract(nested.end()), EntryDefect.CaseCollision))


def test_a_child_before_its_parent_is_refused() raises:
    var first = Tar()
    first.file("d/f", "x")
    first.dir("d")
    assert_true(_entry_defect_is(extract(first.end()), EntryDefect.ParentMissing))
    var second = Tar()
    second.dir("a")
    second.file("a/b/c", "x")
    assert_true(_entry_defect_is(extract(second.end()), EntryDefect.ParentMissing))


# ---- symlinks ----


def test_a_symlink_made_earlier_in_the_archive_is_not_written_through() raises:
    var tar = Tar()
    tar.symlink("link", "../outside")
    tar.file("link/pwned", "x")
    var run = extract(tar.end())
    assert_true(_entry_defect_is(run, EntryDefect.ParentNotDirectory))
    run.scratch.assert_contained()


def test_a_symlink_that_leaves_the_tree_is_refused() raises:
    var rows = List[(String, String)]()
    rows.append(("link", "../outside"))
    rows.append(("d/link", "../.."))
    rows.append(("d/up", "../../x"))
    for row in rows:
        var tar = Tar()
        tar.dir("d")
        tar.symlink(row[0], row[1])
        var run = extract(tar.end())
        assert_true(_link_defect_is(run, LinkDefect.Escapes), row[0])
        run.scratch.assert_contained()


def test_a_symlink_that_stays_inside_is_admitted() raises:
    var tar = Tar()
    tar.dir("d")
    tar.file("f", "x")
    tar.symlink("d/up", "..")
    tar.symlink("d/f", "../f")
    var run = extract(tar.end())
    _ = run.ok()
    assert_equal(readlink(run.root() + "/d/up"), "..")
    assert_equal(readlink(run.root() + "/d/f"), "../f")


def test_a_symlink_chain_that_climbs_through_another_symlink_is_refused() raises:
    # `d/s -> ..` then `t -> d/s/..` looks inside when read as text; resolved the way the kernel does it,
    # it lands above the tree. The first link alone is fine.
    var first = Tar()
    first.dir("d")
    first.symlink("d/s", "..")
    _ = extract(first.end()).ok()
    var tar = Tar()
    tar.dir("d")
    tar.symlink("d/s", "..")
    tar.symlink("t", "d/s/..")
    var refusal = extract(tar.end()).tree_refusal()
    assert_true(refusal == TreeRefusal.link("t", LinkDefect.Escapes), String(refusal))


def test_bad_symlink_targets_are_refused() raises:
    var absolute = Tar()
    absolute.symlink("abs", "/etc/passwd")
    assert_true(_target_defect(absolute.end()) == NameDefect.Absolute)
    var empty = Tar()
    empty.symlink("empty", "")
    assert_true(_target_defect(empty.end()) == NameDefect.Empty)
    var long = rep("b", 1000) + "/" + rep("c", 25)
    var long_tar = Tar()
    long_tar.long_link(b(long))
    long_tar.symlink("long", long)
    assert_true(_target_defect(long_tar.end()) == NameDefect.TooLong)
    var nul = List[UInt8](length=120, fill=UInt8(ord("a")))
    nul.append(0)
    nul.append(UInt8(ord("b")))
    var entry = Entry("nul", "2")
    entry.set_link(nul)
    var nul_tar = Tar()
    nul_tar.long_link(nul)
    nul_tar.entry(entry)
    assert_true(_target_defect(nul_tar.end()) == NameDefect.ForbiddenByte)


def test_the_walker_follows_the_kernel_through_dangling_files_and_loops() raises:
    var dangling = Tar()
    dangling.symlink("a", "missing/x")
    _ = extract(dangling.end()).ok()
    var to_file = Tar()
    to_file.file("f", "x")
    to_file.symlink("s", "f")
    _ = extract(to_file.end()).ok()
    var here = Tar()
    here.symlink("here", ".")
    _ = extract(here.end()).ok()

    var climbs = Tar()
    climbs.symlink("a", "missing/..")
    assert_true(_link_defect(climbs.end()) == LinkDefect.Dangling)
    var through_file = Tar()
    through_file.file("f", "x")
    through_file.symlink("s", "f/x")
    assert_true(_link_defect(through_file.end()) == LinkDefect.NotDirectory)
    var loop = Tar()
    loop.symlink("a", "b")
    loop.symlink("b", "a")
    assert_true(_link_defect(loop.end()) == LinkDefect.TooManyHops)

    # l0 -> l1 -> ... -> f: nine links pass (eight hops), ten do not
    _ = extract(_chain(9)).ok()
    assert_true(_link_defect(_chain(10)) == LinkDefect.TooManyHops)


def _chain(hops: Int) -> List[UInt8]:
    var tar = Tar()
    tar.file("f", "x")
    for i in range(hops):
        var next = String("f")
        if i + 1 != hops:
            next = "l" + String(i + 1)
        tar.symlink("l" + String(i), next)
    return tar.end()


# ---- entry types and modes ----


def test_hardlinks_are_refused() raises:
    for target in List[String]("f", "../outside/x"):
        var entry = Entry("h", "1")
        entry.set_link(b(target))
        var tar = Tar()
        tar.file("f", "x")
        tar.entry(entry)
        var err = extract(tar.end()).err()
        assert_true(err.kind == UnpackError.ENTRY_TYPE and err.entry_kind == "1", String(err))


def test_devices_fifos_sockets_and_unknown_types_are_refused() raises:
    for flag in List[String]("3", "4", "6", "7", "g", "S", "s"):
        var tar = Tar()
        tar.entry(Entry("n", flag))
        var run = extract(tar.end())
        var err = run.err()
        assert_true(err.kind == UnpackError.ENTRY_TYPE, flag)
        assert_equal(err.entry_kind, flag)
        assert_equal(len(snapshot(run.root())), 0)


def test_set_id_and_sticky_bits_never_reach_the_disk() raises:
    var tar = Tar()
    var suid = Entry("suid", "0")
    suid.mode = 0o4755
    suid.set_data(b("x"))
    tar.entry(suid)
    var sgid = Entry("sgid", "0")
    sgid.mode = 0o2755
    sgid.set_data(b("x"))
    tar.entry(sgid)
    var sticky = Entry("sticky", "0")
    sticky.mode = 0o1644
    sticky.set_data(b("x"))
    tar.entry(sticky)
    var plain = Entry("plain", "0")
    plain.mode = 0o600
    plain.set_data(b("x"))
    tar.entry(plain)
    var other_x = Entry("other-x", "0")
    other_x.mode = 0o001
    other_x.set_data(b("x"))
    tar.entry(other_x)
    var dir = Entry("dir", "5")
    dir.mode = 0o4777
    tar.entry(dir)
    var run = extract(tar.end())
    _ = run.ok()
    var modes = List[(String, Int)]()
    modes.append(("suid", 0o755))
    modes.append(("sgid", 0o755))
    modes.append(("sticky", 0o644))
    modes.append(("plain", 0o644))
    modes.append(("other-x", 0o755))
    modes.append(("dir", 0o755))
    for row in modes:
        assert_equal(mode_of(run.root() + "/" + row[0]), row[1], row[0])


def test_a_directory_or_symlink_with_a_size_is_refused() raises:
    var dir = Entry("d", "5")
    dir.set_data(b("junk"))
    var dir_tar = Tar()
    dir_tar.entry(dir)
    assert_true(extract(dir_tar.end()).err().kind == UnpackError.SIZE_ON_NON_FILE)
    var link = Entry("l", "2")
    link.set_link(b("x"))
    link.set_data(b("junk"))
    var link_tar = Tar()
    link_tar.entry(link)
    assert_true(extract(link_tar.end()).err().kind == UnpackError.SIZE_ON_NON_FILE)


def test_mixed_case_volume_names_are_refused_as_entries() raises:
    for name in List[String](".FSEVENTSD", ".spotlight-v100", ".TRASHES", ".Metadata_Never_Index"):
        var tar = Tar()
        tar.dir(name)
        assert_true(_path_defect(extract(tar.end())) == NameDefect.RootReserved, name)


def main() raises:
    test_absolute_paths_are_refused()
    test_dot_dot_components_are_refused()
    test_names_outside_the_allowed_bytes_are_refused()
    test_special_and_over_long_names_are_refused()
    test_duplicate_and_case_colliding_paths_are_refused()
    test_a_child_before_its_parent_is_refused()
    test_a_symlink_made_earlier_in_the_archive_is_not_written_through()
    test_a_symlink_that_leaves_the_tree_is_refused()
    test_a_symlink_that_stays_inside_is_admitted()
    test_a_symlink_chain_that_climbs_through_another_symlink_is_refused()
    test_bad_symlink_targets_are_refused()
    test_the_walker_follows_the_kernel_through_dangling_files_and_loops()
    test_hardlinks_are_refused()
    test_devices_fifos_sockets_and_unknown_types_are_refused()
    test_set_id_and_sticky_bits_never_reach_the_disk()
    test_a_directory_or_symlink_with_a_size_is_refused()
    test_mixed_case_volume_names_are_refused_as_entries()
    print("test_unpack_names: PASS")
