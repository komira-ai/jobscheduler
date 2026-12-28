# =============================================================================
# test_archive.mojo: reading one member of a pinned archive, in memory.
#
# Ports crates/js-mdm/tests/archive.rs:
# a_zip_member_is_found_by_exact_name_stored_or_deflated,
# a_missing_or_empty_member_is_refused, a_damaged_zip_is_unreadable,
# a_tar_gz_member_is_found_by_exact_path and
# a_member_above_the_limit_is_an_error_not_a_short_read.
#
# The zips are built by `js_mdm.fixtures.zip_raw`, which writes the central and
# local headers by hand and a CRC-32 of 0, as the Rust tests' writer does: the
# reader checks the structure and the sizes, not the CRC. The tar.gz files are
# written with komira's `tar` and `zlib`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mdm import ArchiveError, ArchiveErrorKind, MAX_MEMBER, member, member_with_limit
from js_mdm.fixtures import Tweak, Entry, argv, bytes_of, assert_bytes, tar_gz_of, zip_of, zip_raw
from js_mdm_core import Packing


def _one(name: String, body: List[UInt8]) -> List[Entry]:
    var out = List[Entry]()
    out.append(Entry(name, body.copy()))
    return out^


def _zip_err(bytes: List[UInt8]) raises -> String:
    """The reason `bin/tool` cannot be read from `bytes` as a zip."""
    try:
        _ = member("a.zip", Packing.Zip, bytes, "bin/tool")
    except e:
        assert_true(e.kind == ArchiveErrorKind.UNREADABLE, e.text())
        return e.why
    raise Error("expected Unreadable, the member was read")


def _tool_zip(tweak: Tweak, deflate: Bool) -> List[UInt8]:
    """A zip with the one member `bin/tool` holding `tool bytes`, damaged as
    `tweak` says."""
    return zip_raw(_one("bin/tool", bytes_of("tool bytes")), deflate, tweak)


def test_a_zip_member_is_found_by_exact_name_stored_or_deflated() raises:
    """The member named `bin/tool` is read from among members named `other`
    and `bin/tool2`, in a deflated zip and in a stored one; a 100,000 byte
    member of one repeated byte is read whole."""
    var members = List[Entry]()
    members.append(Entry("other", bytes_of("zzz")))
    members.append(Entry("bin/tool", bytes_of("tool bytes")))
    members.append(Entry("bin/tool2", bytes_of("x")))
    for k in range(2):
        var zip = zip_raw(members, k == 0, Tweak())
        var got = member("a.zip", Packing.Zip, zip, "bin/tool")
        assert_bytes(got, bytes_of("tool bytes"), "the member of a zip, deflate=" + String(k == 0))
    var big = List[UInt8](length=100_000, fill=UInt8(7))
    var zip = zip_of(_one("big", big))
    assert_bytes(member("a.zip", Packing.Zip, zip, "big"), big, "a big member")


def test_a_missing_or_empty_member_is_refused() raises:
    """A member that is empty and one that is absent are both `NoMember`,
    whose text names the archive and the member."""
    var members = List[Entry]()
    members.append(Entry("empty", List[UInt8]()))
    members.append(Entry("x", bytes_of("1")))
    var zip = zip_of(members)
    var names = argv("empty", "absent")
    for k in range(len(names)):
        var name = names[k]
        var refused = False
        try:
            _ = member("a.zip", Packing.Zip, zip, name)
        except e:
            refused = True
            assert_true(e.kind == ArchiveErrorKind.NO_MEMBER, e.text())
            assert_equal(e.text(), "a.zip has no " + name + ", or it is empty")
        assert_true(refused, name + " was read")


def test_a_damaged_zip_is_unreadable() raises:
    """Each way the structure of a zip can be wrong is refused with a reason,
    and none reads outside the bytes."""
    var short = List[UInt8]()
    short.append(1)
    short.append(2)
    short.append(3)
    assert_equal(_zip_err(short), "malformed zip")

    var central = Tweak()
    central.central_sig = Optional[Int](1)
    assert_equal(_zip_err(_tool_zip(central, True)), "malformed zip")

    var local = Tweak()
    local.local_sig = Optional[Int](1)
    assert_equal(_zip_err(_tool_zip(local, True)), "malformed zip")

    var name_len = Tweak()
    name_len.name_len = Optional[Int](60_000)
    assert_equal(_zip_err(_tool_zip(name_len, True)), "malformed zip")

    var packed = Tweak()
    packed.packed = Optional[Int](1_000_000)
    assert_equal(_zip_err(_tool_zip(packed, True)), "malformed zip")

    var method = Tweak()
    method.method = Optional[Int](99)
    assert_equal(_zip_err(_tool_zip(method, True)), "compression method 99 is not supported")

    var plain = Tweak()
    plain.plain = Optional[Int](3)
    var why = _zip_err(_tool_zip(plain, True))
    assert_true(why.startswith("member is "), why)

    # A deflate stream that is not one: stored bytes listed as method 8.
    var junk = Tweak()
    junk.method = Optional[Int](8)
    assert_true(_zip_err(_tool_zip(junk, False)).byte_length() > 0)

    var lie = Tweak()
    lie.plain = Optional[Int](99)
    assert_true(_zip_err(_tool_zip(lie, False)).startswith("member is 10 bytes"))


def test_a_tar_gz_member_is_found_by_exact_path() raises:
    """A member is matched by its whole path, not a suffix; an absent path is
    `NoMember`; bytes that are not gzip are `Unreadable` with the packing's
    name in the text."""
    var members = List[Entry]()
    members.append(Entry("lego", bytes_of("lego bytes")))
    members.append(Entry("sub/lego", bytes_of("nested")))
    var tgz = tar_gz_of(members)
    assert_bytes(member("l.tar.gz", Packing.TarGz, tgz, "lego"), bytes_of("lego bytes"), "lego")
    assert_bytes(member("l.tar.gz", Packing.TarGz, tgz, "sub/lego"), bytes_of("nested"), "sub/lego")

    var absent = False
    try:
        _ = member("l.tar.gz", Packing.TarGz, tgz, "go")
    except e:
        absent = True
        assert_true(e.kind == ArchiveErrorKind.NO_MEMBER, e.text())
    assert_true(absent, "`go` was found by its suffix")

    var unreadable = False
    try:
        _ = member("l.tar.gz", Packing.TarGz, bytes_of("not gzip at all"), "lego")
    except e:
        unreadable = True
        assert_true(e.kind == ArchiveErrorKind.UNREADABLE, e.text())
        assert_true(
            e.text().startswith("l.tar.gz is not a readable TarGz archive: "), e.text()
        )
    assert_true(unreadable, "bytes that are not gzip were read")


def test_a_member_above_the_limit_is_an_error_not_a_short_read() raises:
    """A member longer than the limit is an error in a zip (stored or
    deflated) and in a tar.gz, and one exactly the limit is read whole."""
    var body = List[UInt8](length=10, fill=UInt8(9))
    for k in range(2):
        var zip = zip_raw(_one("m", body), k == 0, Tweak())
        var refused = False
        try:
            _ = member_with_limit("a.zip", Packing.Zip, zip, "m", 5)
        except e:
            refused = True
            assert_true(e.kind == ArchiveErrorKind.UNREADABLE, e.text())
        assert_true(refused, "a member of 10 bytes was read at a limit of 5")
        assert_bytes(member_with_limit("a.zip", Packing.Zip, zip, "m", 10), body, "at the limit")

    var tgz = tar_gz_of(_one("m", body))
    var refused = False
    try:
        _ = member_with_limit("a.tar.gz", Packing.TarGz, tgz, "m", 5)
    except e:
        refused = True
        assert_true("member is larger than 5 bytes" in e.text(), e.text())
    assert_true(refused, "a tar member of 10 bytes was read at a limit of 5")
    assert_bytes(member_with_limit("a.tar.gz", Packing.TarGz, tgz, "m", 10), body, "tar at the limit")


def test_the_member_limit_is_512_mebibytes() raises:
    """`member` reads at most `MAX_MEMBER` bytes: the constant is the Rust
    crate's 512 MiB. (No Rust counterpart: Rust asserts it by use only.)"""
    assert_equal(MAX_MEMBER, 512 * 1024 * 1024)


def main() raises:
    test_a_zip_member_is_found_by_exact_name_stored_or_deflated()
    test_a_missing_or_empty_member_is_refused()
    test_a_damaged_zip_is_unreadable()
    test_a_tar_gz_member_is_found_by_exact_path()
    test_a_member_above_the_limit_is_an_error_not_a_short_read()
    test_the_member_limit_is_512_mebibytes()
