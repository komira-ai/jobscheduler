# The subordinate id range every contained job runs in, ported from
# crates/js-agent/tests/agent/cli_runtime/subid.rs: what is read from the four id files, what is refused,
# the users the post-job checks look for, and the host-wide claim that keeps two agents out of each
# other's range (an `flock` on a file of a private directory). The id files come from js_agent_host's
# FakeFiles; the claim directories are fresh scratch directories.
#
# Not ported: `take_released`, the Rust retry that waits out a descriptor another test's forked child still
# holds; the Mojo test process starts no child, so a dropped claim is free at once.
#
# Catches: a range taken from the wrong user or the wrong file, a gid range taken from the uid file, an
# entry that is accepted and then maps a container id onto a host id (range from 0, past the largest id,
# one id of a host user or another user's range), a missing id file taken for an empty one, an off-by-one
# at the edge of a range, a Docker allocation that is larger than the 65536 ids the checks watch, two
# agents mapping their jobs onto one range, a leftover claim file that locks a range for good, and a claim
# directory or file that another user could replace (a link, a group-writable directory).

from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat, symlinkat
from libc.path_calls import lstat

from js_agent_host.fake import FakeFiles
from js_agent_engine.fake import fake_settings
from js_agent_engine.subid import (
    RANGE_LEN,
    IdRange,
    JobUsers,
    Mapping,
    RangeClaim,
    SubidError,
    SubidErrorKind,
)

comptime SUBUID = "alice:100000:65536\njobmap:231072:65536\njobmap:900000:65536\n"
comptime SUBGID = "alice:100000:65536\njobmap:462144:65536\n"
comptime PASSWD = "root:x:0:0:root:/root:/bin/sh\nalice:x:1000:1000::/home/alice:/bin/sh\n+::::::\nbroken:x:abc:abc::/:/bin/sh\n"
comptime GROUP = "root:x:0:\nalice:x:1000:\n"
comptime U = "/etc/subuid"
comptime G = "/etc/subgid"


def _files(subuid: String, subgid: String, passwd: String, group: String) -> FakeFiles:
    return (
        FakeFiles()
        .with_file("/etc/subuid", subuid)
        .with_file("/etc/subgid", subgid)
        .with_file("/etc/passwd", passwd)
        .with_file("/etc/group", group)
    )


def _host() -> FakeFiles:
    return _files(String(SUBUID), String(SUBGID), String(PASSWD), String(GROUP))


def _ids(subuid: String, subgid: String) -> FakeFiles:
    return _files(subuid, subgid, String(PASSWD), String(GROUP))


@fieldwise_init
struct _Said(Copyable, Movable):
    var kind: SubidErrorKind
    var message: String
    var ok: Bool


def _read(files: FakeFiles, user: String) -> _Said:
    try:
        _ = Mapping.read(user, files)
    except e:
        return _Said(e.kind, e.message.copy(), False)
    return _Said(SubidErrorKind.UNRESOLVED, String("accepted"), True)


def _exact(files: FakeFiles, user: String) -> _Said:
    try:
        _ = Mapping.read_exact(user, files)
    except e:
        return _Said(e.kind, e.message.copy(), False)
    return _Said(SubidErrorKind.UNRESOLVED, String("accepted"), True)


def _no_entry(user: String, file: String) -> String:
    return "--container-subuid: " + file + " has no entry for " + user


def _overlap(user: String, file: String, start: UInt32, database: String, id: UInt32) -> String:
    return (
        "--container-subuid: "
        + file
        + ": the range of "
        + user
        + " (from "
        + String(start)
        + ") holds the id "
        + String(id)
        + " of "
        + database
        + ", so a container id would be that host id"
    )


def test_the_range_is_the_first_entry_of_the_user() raises:
    var mapping = Mapping.read("jobmap", _host())
    assert_true(mapping == Mapping(231_072, 462_144))
    assert_equal(mapping.uid().start(), UInt32(231_072))
    assert_equal(mapping.gid().start(), UInt32(462_144))
    var args = mapping.podman_args()
    var want: List[String] = ["--uidmap", "0:231072:65536", "--gidmap", "0:462144:65536"]
    assert_equal(len(args), 4)
    for i in range(4):
        assert_equal(args[i], want[i])
    assert_true(Mapping.read("alice", _host()) == Mapping(100_000, 100_000))


def test_an_entry_the_agent_cannot_use_is_refused_with_its_user_and_file() raises:
    var some = _read(_ids("alice:1:65536\n", String(SUBGID)), "jobmap")
    assert_true(some.kind == SubidErrorKind.NO_ENTRY)
    assert_equal(some.message, _no_entry("jobmap", U))
    var malformed = String("--container-subuid: /etc/subuid: the entry for jobmap is not name:start:count")
    var bad: List[String] = ["jobmap:231072:65536:1\n", "jobmap:abc:65536\n", "jobmap\n"]
    for text in bad:
        var said = _read(_ids(text, String(SUBGID)), "jobmap")
        assert_true(said.kind == SubidErrorKind.MALFORMED, text)
        assert_equal(said.message, malformed, text)
    var small = _read(_ids("jobmap:231072:65535\n", String(SUBGID)), "jobmap")
    assert_true(small.kind == SubidErrorKind.TOO_SMALL)
    assert_equal(small.message, "--container-subuid: /etc/subuid: jobmap has 65535 ids, at least 65536 are needed")
    var identity = _read(_ids("jobmap:0:65536\n", String(SUBGID)), "jobmap")
    assert_true(identity.kind == SubidErrorKind.IDENTITY)
    assert_equal(
        identity.message,
        "--container-subuid: /etc/subuid: the range of jobmap begins at 0, so a container id would be a host id",
    )
    var past = _read(_ids("jobmap:4294901760:65536\n", String(SUBGID)), "jobmap")
    assert_true(past.kind == SubidErrorKind.PAST_THE_END)
    assert_equal(
        past.message,
        "--container-subuid: /etc/subuid: the range of jobmap (from 4294901760) runs past the largest id",
    )
    var gid_identity = _read(_ids(String(SUBUID), "jobmap:0:65536\n"), "jobmap")
    assert_true(gid_identity.kind == SubidErrorKind.IDENTITY)
    assert_true("/etc/subgid" in gid_identity.message)
    var gid_missing = _read(_ids(String(SUBUID), "alice:1:65536\n"), "jobmap")
    assert_equal(gid_missing.message, _no_entry("jobmap", G))
    var last = Mapping.read("jobmap", _ids("jobmap:4294901759:65536\n", String(SUBGID)))
    assert_true(last.uid() == IdRange.of_job(4_294_901_759), "ids up to 4294967294 are valid")


def test_a_range_that_holds_a_host_id_is_refused_at_its_first_and_last_id() raises:
    var uid_start = UInt32(231_072)
    var gid_start = UInt32(462_144)
    for id in [uid_start, uid_start + 1, uid_start + 65_535]:
        var passwd = String(PASSWD) + "u" + String(id) + ":x:" + String(id) + ":1000::/:/bin/sh\n"
        var said = _read(_files(String(SUBUID), String(SUBGID), passwd, String(GROUP)), "jobmap")
        assert_true(said.kind == SubidErrorKind.OVERLAPS)
        assert_equal(said.message, _overlap("jobmap", U, uid_start, "/etc/passwd", id), "uid " + String(id))
    for id in [gid_start, gid_start + 65_535]:
        var group = String(GROUP) + "g" + String(id) + ":x:" + String(id) + ":\n"
        var by_group = _read(_files(String(SUBUID), String(SUBGID), String(PASSWD), group), "jobmap")
        assert_equal(by_group.message, _overlap("jobmap", G, gid_start, "/etc/group", id), "gid " + String(id))
        var passwd = String(PASSWD) + "g" + String(id) + ":x:1000:" + String(id) + "::/:/bin/sh\n"
        var by_primary = _read(_files(String(SUBUID), String(SUBGID), passwd, String(GROUP)), "jobmap")
        assert_equal(
            by_primary.message, _overlap("jobmap", G, gid_start, "/etc/passwd", id), "primary gid " + String(id)
        )
    # Ids beside the ranges, and ids of the other id space, are not in the way.
    var users = String(PASSWD)
    var other_ids: List[UInt32] = [uid_start - 1, uid_start + 65_536, gid_start]
    for id in other_ids:
        users += "u" + String(id) + ":x:" + String(id) + ":1000::/:/bin/sh\n"
    users += "g" + String(uid_start) + ":x:1000:" + String(uid_start) + "::/:/bin/sh\n"
    var groups = String(GROUP)
    var group_ids: List[UInt32] = [gid_start - 1, gid_start + 65_536, uid_start]
    for id in group_ids:
        groups += "g" + String(id) + ":x:" + String(id) + ":\n"
    var outside = _read(_files(String(SUBUID), String(SUBGID), users, groups), "jobmap")
    assert_true(outside.ok, outside.message)


def test_an_unreadable_id_file_is_refused_naming_it() raises:
    var paths: List[String] = ["/etc/subuid", "/etc/subgid", "/etc/passwd", "/etc/group"]
    for path in paths:
        var files = FakeFiles()
        if path != "/etc/subuid":
            files = files^.with_file("/etc/subuid", String(SUBUID))
        if path != "/etc/subgid":
            files = files^.with_file("/etc/subgid", String(SUBGID))
        if path != "/etc/passwd":
            files = files^.with_file("/etc/passwd", String(PASSWD))
        if path != "/etc/group":
            files = files^.with_file("/etc/group", String(GROUP))
        var said = _read(files, "jobmap")
        assert_true(said.kind == SubidErrorKind.UNREADABLE, path)
        assert_equal(
            said.message,
            "--container-subuid: cannot read the id files: " + path + ": No such file or directory",
        )


def test_a_run_of_ids_has_exact_edges() raises:
    var one = IdRange.single(5)
    assert_true(one.contains(5) and not one.contains(4) and not one.contains(6))
    var job = IdRange.of_job(10)
    var last = 10 + RANGE_LEN - 1
    assert_true(job.contains(10) and job.contains(last))
    assert_true(not job.contains(9) and not job.contains(last + 1))
    assert_true(job.overlaps(IdRange.of_job(last)))
    assert_true(IdRange.of_job(last).overlaps(job))
    assert_false(job.overlaps(IdRange.of_job(last + 1)), "two runs that touch share nothing")
    assert_false(IdRange.of_job(last + 1).overlaps(job))
    assert_true(job.overlaps(IdRange.single(10)))
    var top = IdRange.of_job(UInt32.MAX - 10)
    assert_true(top.contains(UInt32.MAX) and top.overlaps(IdRange.single(UInt32.MAX)), "a run at the top does not wrap")
    assert_false(top.overlaps(job))
    assert_equal(RANGE_LEN, UInt32(65_536))


def test_the_job_users_are_the_uid_range_or_the_one_uid_and_unresolved_is_an_error() raises:
    assert_true(JobUsers.of_uid(65534).range() == IdRange.single(65534))
    assert_false(JobUsers.of_uid(65534).is_mapped())
    var mapped = JobUsers.resolved(Mapping(231_072, 462_144))
    assert_true(mapped.is_mapped())
    assert_true(mapped.range() == IdRange.of_job(231_072))
    var unresolved = fake_settings().with_subuid("jobmap").uid()
    var said = String("accepted")
    var kind = SubidErrorKind.IDENTITY
    try:
        _ = unresolved.range()
    except e:
        said = e.message.copy()
        kind = e.kind
    assert_true(kind == SubidErrorKind.UNRESOLVED)
    assert_equal(
        said, "--container-subuid: the id range has not been resolved: the runtime did not open"
    )


def test_docker_needs_exactly_one_entry_of_exactly_65536_ids_and_podman_takes_more() raises:
    var ok = Mapping.read_exact("jobmap", _ids("jobmap:231072:65536\n", "jobmap:462144:65536\n"))
    assert_true(ok == Mapping(231_072, 462_144))
    var larger = _ids("jobmap:231072:65537\n", "jobmap:462144:65536\n")
    var second = _ids("jobmap:231072:65536\njobmap:900000:65536\n", String(SUBGID))
    var gid_larger = _ids("jobmap:231072:65536\n", "jobmap:462144:131072\n")
    var gid_second = _ids("jobmap:231072:65536\n", "jobmap:462144:65536\njobmap:1:65536\n")
    var cases: List[FakeFiles] = [larger^, second^, gid_larger^, gid_second^]
    var files: List[String] = [U, U, G, G]
    for i in range(len(cases)):
        var said = _exact(cases[i], "jobmap")
        assert_true(said.kind == SubidErrorKind.NOT_EXACT)
        assert_equal(
            said.message,
            "--container-subuid: " + files[i] + ": Docker maps the whole allocation of jobmap, so jobmap needs"
            " exactly one entry of exactly 65536 ids",
        )
        assert_true("exactly one entry" in said.message)
        assert_true(_read(cases[i], "jobmap").ok, "Podman takes it")
    var small = _exact(_ids("jobmap:231072:65535\n", String(SUBGID)), "jobmap")
    assert_true(small.kind == SubidErrorKind.TOO_SMALL)


def test_a_range_that_shares_ids_with_another_user_is_refused() raises:
    var uid = "jobmap:231072:65536\n"
    var gid = "jobmap:462144:65536\n"
    var first = _read(_ids(uid + "alice:231071:2\n", gid), "jobmap")
    assert_equal(first.message, _overlap("jobmap", U, 231_072, U, 231_072))
    var last = _read(_ids(uid + "alice:296607:5\n", gid), "jobmap")
    assert_equal(last.message, _overlap("jobmap", U, 231_072, U, 296_607))
    var whole = _read(_ids(uid + "alice:1:4294967295\n", gid), "jobmap")
    assert_equal(whole.message, _overlap("jobmap", U, 231_072, U, 231_072))
    var gid_first = _read(_ids(uid, gid + "alice:462143:2\n"), "jobmap")
    assert_equal(gid_first.message, _overlap("jobmap", G, 462_144, G, 462_144))
    var gid_last = _read(_ids(uid, gid + "alice:527679:1\n"), "jobmap")
    assert_equal(gid_last.message, _overlap("jobmap", G, 462_144, G, 527_679))
    var fine = uid + "alice:231071:1\nalice:296608:10\njobmap:231072:100\ngarbage\nalice:x:y\n"
    var fine_gid = gid + "alice:462143:1\nalice:527680:10\n# comment\n"
    assert_true(_read(_ids(fine, fine_gid), "jobmap").ok, "touching ranges, the user's own entries and non-entries")


def test_an_entry_may_name_the_user_by_uid() raises:
    var passwd = String(PASSWD) + "jobmap:x:1500:1500::/:/bin/sh\n"
    var numeric = _files(
        "1500:231072:65536\njobmap:900000:65536\n", "jobmap:462144:65536\n1500:700000:65536\n", passwd, String(GROUP)
    )
    assert_true(
        Mapping.read("jobmap", numeric) == Mapping(231_072, 462_144),
        "the numeric entry is first in one file, the named one in the other",
    )
    var other = _files(
        "1501:231000:65536\njobmap:231072:65536\n", String(SUBGID), passwd, String(GROUP)
    )
    var said = _read(other, "jobmap")
    assert_true(said.kind == SubidErrorKind.OVERLAPS)
    assert_true(String(231_072) in said.message)


# ---- the claim -------------------------------------------------------------


def _scratch() raises -> String:
    return realpath(mkdtemp())


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)
    try:
        fchmodat(at_cwd(), path, 0o600)
    except e:
        raise Error("test: chmod failed for '" + path + "': " + String(e))


def _private_dir(path: String) raises:
    try:
        fchmodat(at_cwd(), path, 0o700)
    except e:
        raise Error("test: chmod failed for '" + path + "': " + String(e))


def _link(target: String, link: String) raises:
    try:
        symlinkat(target, at_cwd(), link)
    except e:
        raise Error("test: symlink failed for '" + link + "': " + String(e))


def _take(dir: String, mapping: Mapping) -> _Said:
    try:
        var claim = RangeClaim.take(dir, mapping)
        _ = claim^
    except e:
        return _Said(e.kind, e.message.copy(), False)
    return _Said(SubidErrorKind.UNRESOLVED, String("accepted"), True)


def _claimed(name: String) -> String:
    return (
        "--container-subuid: the id range "
        + name
        + " is claimed by another agent on this host (or its claim cannot be locked)"
    )


def test_a_range_is_claimed_by_one_agent_at_a_time_in_a_private_directory() raises:
    var claims = _scratch() + "/run/claims"
    var mapping = Mapping(100_000, 100_000)
    var first = RangeClaim.take(claims, mapping)
    assert_equal(lstat(claims).value().mode & 0o777, 0o700)
    var again = _take(claims, mapping)
    assert_true(again.kind == SubidErrorKind.CLAIMED)
    assert_equal(again.message, _claimed("100000-100000"))
    _ = first^
    assert_true(_take(claims, mapping).ok, "the range is free again once the claim is dropped")


def test_overlapping_ranges_are_refused_and_neighbours_and_leftovers_are_not() raises:
    var root = _scratch()
    var held_at = Mapping(100_000, 400_000)
    var cases: List[Mapping] = [
        Mapping(100_001, 900_000),
        Mapping(100_000 + 65_535, 900_000),
        Mapping(100_000 - 65_535, 900_000),
        Mapping(900_000, 400_001),
        Mapping(900_000, 400_000 - 65_535),
    ]
    for i in range(len(cases)):
        var claims = root + "/case-" + String(i)
        var held = RangeClaim.take(claims, held_at)
        var said = _take(claims, cases[i])
        assert_true(said.kind == SubidErrorKind.CLAIMED, String(i))
        assert_equal(said.message, _claimed("100000-400000"), String(i))
        _ = held^

    var claims = root + "/claims"
    var held = RangeClaim.take(claims, held_at)
    var below = RangeClaim.take(claims, Mapping(100_000 + 65_536, 900_000))
    var above = RangeClaim.take(claims, Mapping(100_000 - 65_536, 400_000 + 65_536))
    _write(claims + "/notes.txt", "x")
    _write(claims + "/1-x", "x")
    _write(claims + "/300000-300000", "")
    var stale = RangeClaim.take(claims, Mapping(300_010, 700_000))
    _ = held^
    _ = below^
    _ = above^
    _ = stale^
    assert_true(_take(claims, Mapping(100_001, 400_001)).ok, "every lock is released with its claim")


def test_a_claim_directory_that_cannot_be_made_is_an_error() raises:
    var root = _scratch()
    var file = root + "/file"
    _write(file, "x")
    var said = _take(file + "/claims", Mapping(100_000, 100_000))
    assert_true(said.kind == SubidErrorKind.CLAIM)
    assert_true(said.message.startswith("--container-subuid: cannot claim the id range: "))


def test_the_claim_directory_and_files_must_be_private_and_not_links() raises:
    var root = _scratch()
    var mapping = Mapping(100_000, 100_000)
    var open_dir = root + "/open"
    _ = _take(open_dir, mapping)
    try:
        fchmodat(at_cwd(), open_dir, 0o755)
    except e:
        raise Error(String(e))
    var shared = _take(open_dir, mapping)
    assert_true(shared.kind == SubidErrorKind.CLAIM, "a directory others can enter is refused")
    assert_true("mode 0700" in shared.message)

    var real = root + "/real"
    _ = _take(real, Mapping(1, 1))
    _private_dir(real)
    _link(real, root + "/link")
    var linked = _take(root + "/link", mapping)
    assert_true(linked.kind == SubidErrorKind.CLAIM, "a link to a directory is refused")

    var own = root + "/own"
    _ = _take(own, Mapping(2, 2))
    _private_dir(own)
    _write(root + "/elsewhere", "x")
    _link(root + "/elsewhere", own + "/100000-100000")
    var own_link = _take(own, mapping)
    assert_true(own_link.kind == SubidErrorKind.CLAIM)
    assert_true("a link is not accepted" in own_link.message)

    var theirs = root + "/theirs"
    _ = _take(theirs, Mapping(3, 3))
    _private_dir(theirs)
    _link(root + "/elsewhere", theirs + "/100010-100010")
    var their_link = _take(theirs, mapping)
    assert_true(their_link.kind == SubidErrorKind.CLAIM)
    assert_true("a link is not accepted" in their_link.message)
    assert_true(_take(real, mapping).ok, "a private directory of the agent's user is used")


def main() raises:
    test_the_range_is_the_first_entry_of_the_user()
    test_an_entry_the_agent_cannot_use_is_refused_with_its_user_and_file()
    test_a_range_that_holds_a_host_id_is_refused_at_its_first_and_last_id()
    test_an_unreadable_id_file_is_refused_naming_it()
    test_a_run_of_ids_has_exact_edges()
    test_the_job_users_are_the_uid_range_or_the_one_uid_and_unresolved_is_an_error()
    test_docker_needs_exactly_one_entry_of_exactly_65536_ids_and_podman_takes_more()
    test_a_range_that_shares_ids_with_another_user_is_refused()
    test_an_entry_may_name_the_user_by_uid()
    test_a_range_is_claimed_by_one_agent_at_a_time_in_a_private_directory()
    test_overlapping_ranges_are_refused_and_neighbours_and_leftovers_are_not()
    test_a_claim_directory_that_cannot_be_made_is_an_error()
    test_the_claim_directory_and_files_must_be_private_and_not_links()
    print("test_engine_subid: PASS")
