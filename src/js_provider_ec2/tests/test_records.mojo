# =============================================================================
# test_records.mojo: what the provider knows of its instances, driven through
# `Records` directly: a launch seen twice, a read that moves an instance between
# ours and suspect, a list that lags, and the counts that follow.
#
# New tests of this port (the Rust crate holds these rules inside its provider
# tests; here the record keeper has its own file).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Claim, Held, HostRef, HostStatus

from js_provider_ec2.launch import ImageId
from js_provider_ec2.records import Records, Seen
from js_provider_ec2.rig import host, image
from js_provider_ec2.rig import id as instance


def _held(at: HostRef, status: HostStatus) -> Held:
    return Held(
        id=at.copy(),
        acquire=String("acq"),
        name=Optional[String](),
        offer=String("m7g.large"),
        zone=Optional[String](),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


def _seen(claim: Claim, at: HostRef, status: HostStatus, img: ImageId) -> Seen:
    return Seen(claim, _held(at, status), img)


def test_a_launch_seen_twice_is_held_once_with_its_latest_image() raises:
    """A launch answer that repeats an instance keeps one row, with the image of
    the later answer, and that row counts once."""
    var records = Records()
    var a = host("i-0000000a")
    records.launched(_held(a, HostStatus.Booting()), image("ami-00000001"))
    records.launched(_held(a, HostStatus.Active()), image("ami-00000002"))
    assert_equal(records.counted(), 1)
    assert_true(records.image_of(a).value() == image("ami-00000002"))
    assert_false(Bool(records.image_of(host("i-0000000b"))))


def test_a_read_moves_an_instance_between_ours_and_suspect() raises:
    """A read that shows an instance with only some of our marks takes it out of
    what is ours and keeps it as a suspect, whose status a later read updates;
    a read that shows it with all of them makes it ours again, and a suspect
    that is terminated does not count."""
    var records = Records()
    var a = host("i-0000000a")
    var img = image("ami-00000001")
    records.seen([_seen(Claim.Ours, a, HostStatus.Active(), img)])
    assert_equal(records.counted(), 1)
    records.seen([_seen(Claim.Suspect, a, HostStatus.Active(), img)])
    assert_equal(records.counted(), 1)
    assert_equal(Int(records.capacity(5).supplied), 0)
    records.seen([_seen(Claim.Suspect, a, HostStatus.Terminated(), img)])
    assert_equal(records.counted(), 0)
    records.seen([_seen(Claim.Suspect, a, HostStatus.Booting(), img)])
    assert_equal(records.counted(), 1)
    records.seen([_seen(Claim.Ours, a, HostStatus.Active(), img)])
    assert_equal(records.counted(), 1)
    assert_equal(Int(records.capacity(5).supplied), 1)


def test_a_list_keeps_a_launch_it_does_not_show_yet() raises:
    """A list that lags a launch keeps the launched instance until a read shows
    it, and replaces everything else it held."""
    var records = Records()
    var a = host("i-0000000a")
    var b = host("i-0000000b")
    var img = image("ami-00000001")
    records.launched(_held(a, HostStatus.Booting()), img)
    records.listed([_seen(Claim.Ours, b, HostStatus.Active(), img)])
    assert_equal(records.counted(), 2)
    records.seen([_seen(Claim.Ours, a, HostStatus.Active(), img)])
    records.listed([_seen(Claim.Ours, b, HostStatus.Active(), img)])
    assert_equal(records.counted(), 1)


def test_an_id_that_is_not_one_raises() raises:
    """The rig's helpers raise for text that is not an image id or an instance
    id."""
    var failed = False
    try:
        _ = image("not an image")
    except:
        failed = True
    assert_true(failed)
    failed = False
    try:
        _ = instance("not an instance")
    except:
        failed = True
    assert_true(failed)


def main() raises:
    test_a_launch_seen_twice_is_held_once_with_its_latest_image()
    test_a_read_moves_an_instance_between_ours_and_suspect()
    test_a_list_keeps_a_launch_it_does_not_show_yet()
    test_an_id_that_is_not_one_raises()
    print("test_records: PASS")
