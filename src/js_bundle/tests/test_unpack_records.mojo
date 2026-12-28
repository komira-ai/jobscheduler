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
from js_bundle._testing import Entry, Scratch, Tar, b, extract, limits, pax_record, rep, snapshot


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
    first.pax(["path", "dir/a"])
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
    third.pax(["linkpath", "y"])
    var link = Entry("l", "2")
    link.set_link(b("x"))
    third.entry(link)
    assert_true(_refused_with(third.end(), UnpackError.DISAGREE))

    # a long name and a PAX path that differ
    var fourth = Tar()
    fourth.long_name(b(long))
    fourth.pax(["path", "other"])
    fourth.entry(_file(long, "x"))
    assert_true(_refused_with(fourth.end(), UnpackError.DISAGREE))

    # a link path on a file
    var fifth = Tar()
    fifth.pax(["linkpath", "y"])
    fifth.entry(_file("f", "x"))
    assert_true(_refused_with(fifth.end(), UnpackError.DISAGREE))


def test_a_pax_path_is_the_effective_path() raises:
    # a `..` in a PAX path whose header holds only the first 100 bytes is caught
    var path = rep("a", 99) + "/../x"
    var tar = Tar()
    tar.pax(["path", path])
    tar.entry(_file(path, "x"))
    var refusal = extract(tar.end()).tree_refusal()
    assert_true(refusal.kind == TreeRefusal.PATH)
    assert_true(refusal.name_defect == NameDefect.DotComponent)


def test_pax_records_that_carry_more_than_a_name_are_refused() raises:
    for key in [
        "SCHILY.xattr.user.k", "GNU.sparse.map", "LIBARCHIVE.creationtime", "SCHILY.acl.access", "size"
    ]:
        var tar = Tar()
        tar.pax([key, "1"])
        tar.file("f", "x")
        var err = extract(tar.end()).err()
        assert_true(err.kind == UnpackError.EXTENSION, key)
        assert_equal(err.key, key)
    var twice = Tar()
    twice.pax(["path", "f", "path", "f"])
    twice.file("f", "x")
    assert_true(_refused_with(twice.end(), UnpackError.EXTENSION))


def test_harmless_pax_records_are_accepted() raises:
    var tar = Tar()
    tar.pax(["mtime", "1.5", "uid", "0", "gid", "0", "uname", "x", "path", "f"])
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


def _pax_entry(body: List[UInt8]) -> List[UInt8]:
    var tar = Tar()
    tar.record("x", body)
    tar.file("f", "x")
    return tar.end()


def _text_entry(body: String) -> List[UInt8]:
    return _pax_entry(b(body))


def test_a_pax_body_ends_at_its_first_empty_line() raises:
    # the records after an empty line are never read: a refused key there is not seen
    var refused = pax_record("mtime", b("0"))
    refused.append(0x0A)
    refused.extend(Span(pax_record("xattr.a", b("b"))))
    _ = extract(_pax_entry(refused)).ok()
    # a path there is not the effective path either
    var path = pax_record("mtime", b("0"))
    path.append(0x0A)
    path.extend(Span(pax_record("path", b("../x"))))
    _ = extract(_pax_entry(path)).ok()


def test_a_pax_line_must_declare_its_own_length() raises:
    assert_true(_refused_with(_text_entry("1 mtime=0\n"), UnpackError.TAR))
    assert_true(_refused_with(_text_entry("99 mtime=0\n"), UnpackError.TAR))
    assert_true(_refused_with(_text_entry("x1 mtime=0\n"), UnpackError.TAR))
    assert_true(_refused_with(_text_entry("-11 mtime=0\n"), UnpackError.TAR))
    assert_true(_refused_with(_text_entry(" mtime=0\n"), UnpackError.TAR))
    assert_true(_refused_with(_text_entry("+ mtime=0\n"), UnpackError.TAR))
    assert_true(
        _refused_with(_text_entry("99999999999999999999999 mtime=0\n"), UnpackError.TAR)
    )
    # the right length, but no `=`
    assert_true(_refused_with(_text_entry("9 mtime0\n"), UnpackError.TAR))
    # a record without its newline at the end of the body is read as it is
    _ = extract(_text_entry("11 mtime=0")).ok()
    # a length with a plus sign is read as Rust's number parser reads it
    _ = extract(_text_entry("+12 mtime=0\n")).ok()


def _with_field(tar: List[UInt8], offset: Int, field: List[UInt8], checksum: Bool) -> List[UInt8]:
    """`tar` with `field` written at `offset` of its first header, and, when
    `checksum`, the checksum rewritten in octal to match."""
    var out = tar.copy()
    for i in range(len(field)):
        out[offset + i] = field[i]
    if checksum:
        var sum = 0
        for i in range(512):
            if i >= 148 and i < 156:
                sum += 0x20
            else:
                sum += Int(out[i])
        for i in range(6):
            out[148 + 5 - i] = UInt8(0x30 + (sum >> (3 * i)) % 8)
        out[154] = 0
        out[155] = 0x20
    return out^


def _one_file() -> List[UInt8]:
    var tar = Tar()
    tar.file("f", "x")
    return tar.end()


def test_the_mode_and_checksum_are_octal_text_only() raises:
    var wide = List[UInt8]()
    wide.append(0x80)
    for _ in range(6):
        wide.append(0)
    wide.append(0o111)
    var mode = _with_field(_one_file(), 100, wide, True)
    var mode_err = extract(mode).err()
    assert_true(mode_err.kind == UnpackError.TAR)
    assert_equal(mode_err.why, "invalid numeric field in the header")
    # the checksum written as a big-endian number
    var plain = _one_file()
    var sum = 0
    for i in range(512):
        sum += 0x20 if (i >= 148 and i < 156) else Int(plain[i])
    var number = List[UInt8]()
    number.append(0x80)
    for i in range(7):
        number.append(UInt8((sum >> (8 * (6 - i))) & 0xFF))
    var cksum_err = extract(_with_field(plain, 148, number, False)).err()
    assert_true(cksum_err.kind == UnpackError.TAR)
    assert_equal(cksum_err.why, "invalid numeric field in the header")


def test_a_size_given_as_a_number_reads_its_last_eight_bytes() raises:
    var field = List[UInt8]()
    field.append(0x80)
    for _ in range(3):
        field.append(0xFF)  # the first four bytes of a 12 byte field are not read
    for _ in range(7):
        field.append(0)
    field.append(1)
    var tar = Tar()
    tar.file("f", "x")
    _ = extract(_with_field(tar.end(), 124, field, True)).ok()


def test_a_size_that_overflows_is_refused_as_the_tar_crate_does() raises:
    var huge = List[UInt8]()
    huge.append(0x80)
    for _ in range(3):
        huge.append(0)
    for _ in range(8):
        huge.append(0xFF)
    for flag in ["0", "5", "x"]:
        var e = Entry("f", flag)
        var tar = Tar()
        tar.entry(e)
        var err = extract(_with_field(tar.end(), 124, huge, True)).err()
        assert_true(err.kind == UnpackError.TAR)
        assert_equal(err.why, "size overflow")
    # a size whose blocks fit but whose end does not
    var edge = List[UInt8]()
    edge.append(0x80)
    for _ in range(3):
        edge.append(0)
    for _ in range(6):
        edge.append(0xFF)
    edge.append(0xFE)
    edge.append(0)
    var tar = Tar()
    tar.file("f", "x")
    var err = extract(_with_field(tar.end(), 124, edge, True)).err()
    assert_true(err.kind == UnpackError.TAR)
    assert_equal(err.why, "size overflow")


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
    for cut in [0, 1, 511, 512, 513, 1024, 1029, 1536]:
        cuts.append(cut)
    for back in [1024, 513, 512, 511, 1]:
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
    test_a_pax_body_ends_at_its_first_empty_line()
    test_a_pax_line_must_declare_its_own_length()
    test_the_mode_and_checksum_are_octal_text_only()
    test_a_size_given_as_a_number_reads_its_last_eight_bytes()
    test_a_size_that_overflows_is_refused_as_the_tar_crate_does()
    test_a_second_end_block_that_is_not_zero_is_refused()
    test_a_truncated_archive_is_refused_wherever_it_is_cut()
    test_an_existing_path_is_never_overwritten()
    test_the_messages_of_the_unpack_errors()
    print("test_unpack_records: PASS")
