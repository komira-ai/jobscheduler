# =============================================================================
# test_unpack_records.mojo: the extractor against hostile records and a hostile
# stream: GNU long-name and long-link records, PAX records, the end marker,
# truncation, and a path that already exists.
#
# Ports the "records" and "the stream" sections of
# crates/js-bundle/tests/unpack_hostile.rs:
#   a_header_and_its_records_must_agree, a_pax_path_is_the_effective_path,
#   pax_records_that_carry_more_than_a_name_are_refused,
#   harmless_pax_records_are_accepted, malformed_record_sequences_are_refused,
#   a_malformed_pax_record_is_refused,
#   a_second_end_block_that_is_not_zero_is_refused,
#   a_truncated_archive_is_refused_wherever_it_is_cut and
#   an_existing_path_is_never_overwritten.
#
# Not ported: `a_reader_that_fails_is_refused` drives a failing `Read`; Mojo
# takes the bytes in memory, so there is no reader to fail. The failing source
# is the blob file that cannot be read, in test_unpack_zstd.mojo.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import NameDefect, StreamError, TreeRefusal, UnpackError, unpack_tar
from js_bundle._testing import Entry, Scratch, Tar, b, extract, limits, rep, snapshot


def _refused_with(tar: List[UInt8], kind: UInt8) raises -> Bool:
    var run = extract(tar)
    var err = run.err()
    return err.kind == kind


def _file(name: String, text: String) -> Entry:
    var entry = Entry(name, "0")
    entry.set_data(b(text))
    return entry^


def test_a_header_and_its_records_must_agree() raises:
    # a PAX path that differs from the header's
    var first = Tar()
    first.dir("dir")
    first.pax(List[String]("path", "dir/a"))
    first.entry(_file("dir/b", "x"))
    assert_true(_refused_with(first.end(), UnpackError.DISAGREE))

    # a long name that does not extend the header's
    var long = rep("a", 150) + "/f"
    var second = Tar()
    second.long_name(b(long))
    second.entry(_file("zzz", "x"))
    assert_true(_refused_with(second.end(), UnpackError.DISAGREE))

    # a PAX link path that differs
    var third = Tar()
    third.pax(List[String]("linkpath", "y"))
    var link = Entry("l", "2")
    link.set_link(b("x"))
    third.entry(link)
    assert_true(_refused_with(third.end(), UnpackError.DISAGREE))

    # a long name and a PAX path that differ
    var fourth = Tar()
    fourth.long_name(b(long))
    fourth.pax(List[String]("path", "other"))
    fourth.entry(_file(long, "x"))
    assert_true(_refused_with(fourth.end(), UnpackError.DISAGREE))

    # a link path on a file
    var fifth = Tar()
    fifth.pax(List[String]("linkpath", "y"))
    fifth.entry(_file("f", "x"))
    assert_true(_refused_with(fifth.end(), UnpackError.DISAGREE))


def test_a_pax_path_is_the_effective_path() raises:
    # a `..` in a PAX path whose header holds only the first 100 bytes is caught
    var path = rep("a", 99) + "/../x"
    var tar = Tar()
    tar.pax(List[String]("path", path))
    tar.entry(_file(path, "x"))
    var refusal = extract(tar.end()).tree_refusal()
    assert_true(refusal.kind == TreeRefusal.PATH)
    assert_true(refusal.name_defect == NameDefect.DotComponent)


def test_pax_records_that_carry_more_than_a_name_are_refused() raises:
    for key in List[String](
        "SCHILY.xattr.user.k", "GNU.sparse.map", "LIBARCHIVE.creationtime", "SCHILY.acl.access", "size"
    ):
        var tar = Tar()
        tar.pax(List[String](key, "1"))
        tar.file("f", "x")
        var err = extract(tar.end()).err()
        assert_true(err.kind == UnpackError.EXTENSION, key)
        assert_equal(err.key, key)
    var twice = Tar()
    twice.pax(List[String]("path", "f", "path", "f"))
    twice.file("f", "x")
    assert_true(_refused_with(twice.end(), UnpackError.EXTENSION))


def test_harmless_pax_records_are_accepted() raises:
    var tar = Tar()
    tar.pax(List[String]("mtime", "1.5", "uid", "0", "gid", "0", "uname", "x", "path", "f"))
    tar.file("f", "x")
    _ = extract(tar.end()).ok()


def test_malformed_record_sequences_are_refused() raises:
    # a record over 8 KiB
    var big = List[UInt8](length=8193, fill=UInt8(ord("a")))
    var over = Tar()
    over.record("x", big)
    over.file("f", "x")
    var over_err = extract(over.end()).err()
    assert_true(over_err.kind == UnpackError.RECORD)
    assert_equal(over_err.why, "it is over 8192 bytes")
    # two records of one kind for one entry
    var twice = Tar()
    twice.long_name(b("f"))
    twice.long_name(b("f"))
    twice.file("f", "x")
    var twice_err = extract(twice.end()).err()
    assert_true(twice_err.kind == UnpackError.RECORD)
    assert_equal(twice_err.why, "two of one kind describe one entry")
    # a record at the end of the archive that describes nothing
    var dangling = Tar()
    dangling.file("f", "x")
    dangling.long_name(b("g"))
    var dangling_err = extract(dangling.end()).err()
    assert_true(dangling_err.kind == UnpackError.RECORD)
    assert_equal(dangling_err.why, "it describes no entry")
    # a long name without its NUL is read as it is
    var bare = Tar()
    bare.record("L", b("f"))
    bare.file("f", "x")
    _ = extract(bare.end()).ok()


def test_a_malformed_pax_record_is_refused() raises:
    var tar = Tar()
    tar.record("x", b("not a record\n"))
    tar.file("f", "x")
    assert_true(_refused_with(tar.end(), UnpackError.TAR))


def test_a_second_end_block_that_is_not_zero_is_refused() raises:
    var tar = Tar()
    tar.file("f", "x")
    var bytes = tar.body()
    bytes.extend(Span(List[UInt8](length=512, fill=0)))
    bytes.extend(Span(List[UInt8](length=512, fill=1)))
    assert_true(_refused_with(bytes, UnpackError.END_MARKER))


def test_a_truncated_archive_is_refused_wherever_it_is_cut() raises:
    var tar = Tar()
    tar.dir("a")
    tar.file("a/f", "hello")
    tar.file_bytes("a/g", List[UInt8](length=700, fill=9))
    var bytes = tar.end()
    var cuts = List[Int]()
    var at = 0
    while at < len(bytes):
        cuts.append(at)
        at += 37
    for cut in List[Int](0, 1, 511, 512, 513, 1024, 1029, 1536):
        cuts.append(cut)
    for back in List[Int](1024, 513, 512, 511, 1):
        cuts.append(len(bytes) - back)
    for cut in cuts:
        var short = List[UInt8](Span(bytes)[0:cut])
        var run = extract(short)
        assert_true(run.stream_error() == StreamError.truncated(), "cut at " + String(cut))
    _ = extract(bytes).ok()


def test_an_existing_path_is_never_overwritten() raises:
    var scratch = Scratch()
    with open(scratch.root() + "/f", "w") as f:
        f.write("mine")
    var tar = Tar()
    tar.file("f", "theirs")
    var bytes = tar.end()
    var failed = Optional[UnpackError](None)
    try:
        _ = unpack_tar(Span(bytes), scratch.root_raw(), limits())
    except e:
        failed = Optional[UnpackError](e.copy())
    assert_true(Bool(failed))
    assert_true(failed.value().kind == UnpackError.CREATE)
    assert_equal(failed.value().path, "f")
    with open(scratch.root() + "/f", "r") as f:
        assert_equal(f.read(), "mine")


def test_the_messages_of_the_unpack_errors() raises:
    assert_equal(
        String(UnpackError.entry_type("n", "3")), 'entry "n" has the type \'3\', which a layer does not hold'
    )
    assert_equal(
        String(UnpackError.extension("f", "size")), 'entry "f" carries the extension record "size"'
    )
    assert_equal(
        String(UnpackError.record("it describes no entry")), "a long-name or PAX record is refused: it describes no entry"
    )
    assert_equal(
        String(UnpackError.disagree("f")), 'entry "f": the header and its long-name record disagree'
    )
    assert_equal(String(UnpackError.size_on_non_file("d")), 'entry "d" is not a file but has a size')
    assert_equal(String(UnpackError.too_many_entries(3)), "the layer has more than 3 entries")
    assert_equal(String(UnpackError.too_many_bytes(9)), "the layer's files hold more than 9 bytes")
    assert_equal(
        String(UnpackError.end_marker()), "the first end block of the archive is not followed by a second"
    )
    assert_equal(
        String(UnpackError.diff_id("sha256:a", "sha256:b")),
        "the stream's diff id is sha256:b, the config's is sha256:a",
    )
    assert_equal(String(UnpackError.tar("bad")), "tar: bad")
    assert_equal(String(UnpackError.create("f", "File exists")), 'creating "f": File exists')
    assert_equal(String(UnpackError.stream(StreamError.truncated())), "the stream ended early")
    assert_equal(
        String(UnpackError.tree(TreeRefusal.path("a b", NameDefect.ForbiddenByte))),
        'path "a b" has a byte outside 0x21..=0x7e',
    )
    assert_true(UnpackError.too_many_entries(1) != UnpackError.too_many_entries(2))
    assert_true(UnpackError.end_marker() == UnpackError.end_marker())


def main() raises:
    test_a_header_and_its_records_must_agree()
    test_a_pax_path_is_the_effective_path()
    test_pax_records_that_carry_more_than_a_name_are_refused()
    test_harmless_pax_records_are_accepted()
    test_malformed_record_sequences_are_refused()
    test_a_malformed_pax_record_is_refused()
    test_a_second_end_block_that_is_not_zero_is_refused()
    test_a_truncated_archive_is_refused_wherever_it_is_cut()
    test_an_existing_path_is_never_overwritten()
    test_the_messages_of_the_unpack_errors()
    print("test_unpack_records: PASS")
