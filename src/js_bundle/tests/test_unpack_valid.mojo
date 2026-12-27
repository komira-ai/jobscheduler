# =============================================================================
# test_unpack_valid.mojo: what a good layer extracts to.
#
# Ports crates/js-bundle/tests/unpack_valid.rs:
#   a_layer_extracts_to_the_tree_it_describes, an_empty_layer_extracts_to_nothing,
#   a_long_name_record_gives_the_path and a_pax_path_record_gives_the_path.
# =============================================================================

from libc.path_calls import FileKind, lstat
from std.testing import assert_equal, assert_true

from js_bundle._testing import (
    SEEN_DIR,
    SEEN_FILE,
    SEEN_LINK,
    Tar,
    b,
    deep_dir,
    diff_id_of,
    extract,
    mode_of,
    rep,
    seen_at,
    snapshot,
)


def test_a_layer_extracts_to_the_tree_it_describes() raises:
    var tar = Tar()
    tar.dir("bin")
    tar.exec("bin/tool", "#!/bin/sh\n")
    tar.symlink("bin/alias", "tool")
    tar.dir("lib")
    tar.file("lib/data.txt", "hello\n")
    tar.file("lib/empty", "")
    tar.symlink("lib/up", "../bin")
    tar.dir("share")
    var bytes = tar.end()
    var run = extract(bytes)
    var done = run.ok()
    assert_equal(done.entries, UInt64(8))
    assert_equal(done.file_bytes, UInt64(16))
    assert_equal(done.stream_bytes, UInt64(len(bytes)))
    assert_true(done.diff_id == diff_id_of(Span(bytes)))

    var seen = snapshot(run.root())
    assert_equal(len(seen), 8)
    assert_equal(seen_at(seen, "bin").kind, SEEN_DIR)
    var tool = seen_at(seen, "bin/tool")
    assert_equal(tool.kind, SEEN_FILE)
    assert_true(tool.exec)
    assert_true(tool.bytes == b("#!/bin/sh\n"))
    var alias = seen_at(seen, "bin/alias")
    assert_equal(alias.kind, SEEN_LINK)
    assert_equal(alias.link, "tool")
    var data = seen_at(seen, "lib/data.txt")
    assert_true(not data.exec)
    assert_true(data.bytes == b("hello\n"))
    var empty = seen_at(seen, "lib/empty")
    assert_equal(empty.kind, SEEN_FILE)
    assert_equal(len(empty.bytes), 0)
    assert_equal(seen_at(seen, "lib/up").link, "../bin")
    assert_equal(seen_at(seen, "share").kind, SEEN_DIR)
    assert_equal(mode_of(run.root() + "/bin"), 0o755)
    assert_equal(mode_of(run.root() + "/bin/tool"), 0o755)
    assert_equal(mode_of(run.root() + "/lib/data.txt"), 0o644)
    run.scratch.assert_contained()


def test_an_empty_layer_extracts_to_nothing() raises:
    var run = extract(Tar().end())
    assert_equal(run.ok().entries, UInt64(0))
    assert_equal(len(snapshot(run.root())), 0)


def test_a_long_name_record_gives_the_path() raises:
    var dir = deep_dir()
    var tar = Tar()
    var prefix = String("")
    for part in dir.split("/"):
        prefix = String(part) if prefix.byte_length() == 0 else prefix + "/" + String(part)
        if prefix.byte_length() > 100:
            tar.long_name(b(prefix))
        tar.dir(prefix)
    var file = dir + "/file.txt"
    tar.long_file(file, "deep\n")
    var run = extract(tar.end())
    _ = run.ok()
    var seen = seen_at(snapshot(run.root()), file)
    assert_true(seen.bytes == b("deep\n"))


def test_a_pax_path_record_gives_the_path() raises:
    var path = rep("a", 120)
    var tar = Tar()
    tar.pax(List[String]("path", path))
    tar.file(path, "x")
    var run = extract(tar.end())
    _ = run.ok()
    var stat = lstat(run.root() + "/" + path)
    assert_true(Bool(stat) and stat.value().kind == FileKind.REGULAR)


def main() raises:
    test_a_layer_extracts_to_the_tree_it_describes()
    test_an_empty_layer_extracts_to_nothing()
    test_a_long_name_record_gives_the_path()
    test_a_pax_path_record_gives_the_path()
    print("test_unpack_valid: PASS")
