# =============================================================================
# test_ids.mojo: the launch side's records: the ids of instances, images and
# capacity reservations, the states, the tags that mark what this scheduler
# launched, the client token, the user data and the request.
#
# The port of the eight unit tests of crates/js-provider-ec2/src/launch.rs and of
# the_marking_tags_are_spelled_as_documented (crates/js-provider-ec2/tests/
# offline/launch.rs).
#
# The API these tests assume (js_provider_ec2/launch.mojo, model.mojo):
#   SCHEDULER_TAG, ACQUIRE_TAG, NAME_TAG, BLOCK_END_TAG, LABEL_PREFIX: comptime
#     String constants.
#   InstanceId.new(text) -> Optional[InstanceId] (None when not an id);
#     InstanceId.numbered(n: UInt64) -> InstanceId; as_str(); host_ref() -> HostRef;
#     Writable as its text. ImageId.new, CapacityReservationId.new (+ numbered)
#     likewise.
#   InstanceState comptime values Pending, Running, ShuttingDown, Terminated,
#     Stopping, Stopped; InstanceState.parse(text) -> Optional[InstanceState];
#     name(); status() -> js_elastic.HostStatus.
#   ReservationState static constructors Active() ... Unsupported() and
#     Other(text); ReservationState.parse(text) -> ReservationState (never
#     raises); name().
#   Tag(key, value); Instance(id, state, tags, instance_type, zone, image) with
#     tag(key) -> Optional[String] (the first tag of that key).
#   ClientToken.derive(acquire: AcquireId, scheduler: SchedulerId); as_str().
#   UserData.new(bytes: List[UInt8]); expose() -> List[UInt8]; len(); is_empty();
#     Writable as `UserData(<n> bytes)`.
#   LaunchPurchase static constructors OnDemand(), Spot(), CapacityBlock(id);
#     RunRequest(image, instance_type, zone, purchase, user_data, tags,
#     client_token), Writable and Equatable (its text holds the user data's text,
#     never its bytes); DescribeFilter.Tags(tags) / DescribeFilter.Ids(ids).
#   InstanceType(name) and Zone(name) are in model.mojo, with `.name`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostRef, HostStatus, SchedulerId

from js_provider_ec2.launch import (
    ACQUIRE_TAG,
    BLOCK_END_TAG,
    LABEL_PREFIX,
    NAME_TAG,
    SCHEDULER_TAG,
    CapacityReservationId,
    ClientToken,
    DescribeFilter,
    ImageId,
    Instance,
    InstanceId,
    InstanceState,
    LaunchPurchase,
    ReservationState,
    RunRequest,
    Tag,
    UserData,
)
from js_provider_ec2.model import InstanceType, Zone


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _instance(pairs: List[Tag]) raises -> Instance:
    return Instance(
        id=InstanceId.new("i-0123456789abcdef0").value(),
        state=InstanceState.Pending,
        tags=pairs.copy(),
        instance_type=InstanceType("m7.large"),
        zone=Zone("zone-a1"),
        image=ImageId.new("ami-0123456789abcdef0").value(),
    )


def _request(var data: UserData) raises -> RunRequest:
    return RunRequest(
        image=ImageId.new("ami-01234567").value(),
        instance_type=InstanceType("m7.large"),
        zone=Zone("zone-a1"),
        purchase=LaunchPurchase.Spot(),
        user_data=data^,
        tags=List[Tag](),
        client_token=ClientToken.derive(AcquireId.new("a"), SchedulerId.new("s")),
    )


def test_the_marking_tags_are_spelled_as_documented() raises:
    """The tags that mark an instance are spelled as in the accounts that
    already hold instances this scheduler launched: renaming one would make
    those instances look foreign."""
    assert_equal(SCHEDULER_TAG, "js-scheduler")
    assert_equal(ACQUIRE_TAG, "js-acquire-id")
    assert_equal(NAME_TAG, "Name")
    assert_equal(BLOCK_END_TAG, "js-block-end")
    assert_equal(LABEL_PREFIX, "js-label:")


def test_an_instance_id_is_i_and_8_or_17_hex_digits() raises:
    """`i-` and 8 or 17 lower-case hexadecimal digits is an id and reads back
    as given, as text, as a host reference and as a display; a short, an
    in-between, a long, an upper-case, a non-hex, an empty and a wrongly
    prefixed text is not an id."""
    var good: List[String] = ["i-01234567", "i-0123456789abcdef0"]
    for text in good:
        var id = InstanceId.new(text).value()
        assert_equal(id.as_str(), text)
        assert_equal(String(id), text)
        assert_true(id.host_ref() == HostRef(text))
    assert_true(InstanceId.numbered(255) == InstanceId.new("i-000000000000000ff").value())
    assert_equal(InstanceId.numbered(0).as_str(), "i-00000000000000000")
    var bad: List[String] = [
        "",
        "i-",
        "i-0123456",
        "i-012345678",
        "i-0123456789abcdef01",
        "i-0123456G",
        "i-0123456A",
        "x-01234567",
        "ami-01234567",
    ]
    for text in bad:
        assert_false(Bool(InstanceId.new(text)), text)
    assert_true(InstanceId.new("i-01234567").value() != InstanceId.new("i-01234568").value())


def test_an_image_id_is_ami_and_8_to_17_hex_digits() raises:
    """`ami-` and 8 to 17 lower-case hexadecimal digits is an image id, at the
    edges of that range and nowhere outside it; other text is refused."""
    var good: List[String] = ["ami-01234567", "ami-0123456789abcdef0"]
    for text in good:
        var id = ImageId.new(text).value()
        assert_equal(id.as_str(), text)
        assert_equal(String(id), text)
    var bad: List[String] = [
        "",
        "ami-",
        "ami-0123456",
        "ami-0123456789abcdef01",
        "ami-0123456Z",
        "ami-0123456A",
        "i-01234567",
    ]
    for text in bad:
        assert_false(Bool(ImageId.new(text)), text)


def test_instance_states_parse_name_and_map_to_statuses() raises:
    """Every instance state parses from the name the cloud gives it and names
    itself the same; an unknown name does not parse; the status of each state
    is: pending booting, running active, shutting-down and stopping
    terminating, terminated and stopped terminated."""
    var names: List[String] = ["pending", "running", "shutting-down", "terminated", "stopping", "stopped"]
    var states: List[InstanceState] = [
        InstanceState.Pending,
        InstanceState.Running,
        InstanceState.ShuttingDown,
        InstanceState.Terminated,
        InstanceState.Stopping,
        InstanceState.Stopped,
    ]
    var statuses = List[HostStatus]()
    statuses.append(HostStatus.Booting())
    statuses.append(HostStatus.Active())
    statuses.append(HostStatus.Terminating())
    statuses.append(HostStatus.Terminated())
    statuses.append(HostStatus.Terminating())
    statuses.append(HostStatus.Terminated())
    for i in range(len(names)):
        assert_true(InstanceState.parse(names[i]).value() == states[i], names[i])
        assert_equal(states[i].name(), names[i])
        assert_true(states[i].status() == statuses[i], names[i])
    assert_false(Bool(InstanceState.parse("Running")))
    assert_false(Bool(InstanceState.parse("")))


def test_an_instance_answers_the_value_of_a_tag() raises:
    """A tag is found by its key; the first of two with one key wins; a key the
    instance does not carry has no value."""
    var tags = List[Tag]()
    tags.append(Tag("a", "1"))
    tags.append(Tag("b", "2"))
    tags.append(Tag("a", "3"))
    var one = _instance(tags)
    assert_equal(one.tag("a").value(), "1")
    assert_equal(one.tag("b").value(), "2")
    assert_false(Bool(one.tag("c")))
    assert_false(Bool(_instance(List[Tag]()).tag("a")))


def test_a_client_token_is_a_hash_of_the_scheduler_and_the_acquire() raises:
    """A token is the 64 lower-case hexadecimal digits of the SHA-256 of the
    scheduler id, a newline and the acquire id (pinned against a known digest
    of `one`, a newline and `a`); the same acquire and scheduler always give
    the same token, another acquire or another scheduler another. It catches a
    token that ignores the scheduler, which would join two schedulers' launches
    of one acquire id."""
    var one = SchedulerId.new("one")
    var two = SchedulerId.new("two")
    var a = AcquireId.new("a")
    var b = AcquireId.new("b")
    var token = ClientToken.derive(a, one)
    var text = token.as_str()
    assert_equal(text.byte_length(), 64)
    for byte in text.as_bytes():
        assert_true((byte >= 0x30 and byte <= 0x39) or (byte >= 0x61 and byte <= 0x66), text)
    assert_true(token == ClientToken.derive(a, one))
    assert_true(token != ClientToken.derive(b, one))
    assert_true(token != ClientToken.derive(a, two))
    assert_equal(text, "53f9f86cb55c999698c3dd42e68b1331d89092e472b2dc13d140cc13b2d29634")


def test_user_data_debug_names_the_size_and_never_the_bytes() raises:
    """User data hands back the bytes it was given and their count; its text,
    and that of a request that holds it, says how many bytes there are and
    never what they are; requests and filters compare by value."""
    var data = UserData.new(_bytes("join-token=hunter2"))
    assert_true(data.expose() == _bytes("join-token=hunter2"))
    assert_equal(data.len(), 18)
    assert_false(data.is_empty())
    assert_true(UserData.new(List[UInt8]()).is_empty())
    assert_equal(String(data), "UserData(18 bytes)")
    var request = _request(data^)
    var printed = String(request)
    assert_true("UserData(18 bytes)" in printed, printed)
    assert_false("hunter2" in printed, printed)
    assert_true(request == request.copy())
    assert_true(DescribeFilter.Ids(List[InstanceId]()) == DescribeFilter.Ids(List[InstanceId]()))
    assert_true(DescribeFilter.Tags(List[Tag]()) != DescribeFilter.Ids(List[InstanceId]()))
    assert_true(LaunchPurchase.Spot() != LaunchPurchase.OnDemand())
    var other = _request(UserData.new(_bytes("other")))
    assert_true(request != other)


def test_a_capacity_reservation_id_is_cr_and_17_hex_digits() raises:
    """`cr-` and exactly 17 lower-case hexadecimal digits is a reservation id
    and reads back as given and as a display; every other text is refused."""
    var good = "cr-0123456789abcdef0"
    var id = CapacityReservationId.new(good).value()
    assert_equal(id.as_str(), good)
    assert_equal(String(id), good)
    assert_true(
        CapacityReservationId.numbered(255) == CapacityReservationId.new("cr-000000000000000ff").value()
    )
    var bad: List[String] = [
        "",
        "cr-",
        "cr-0123456789abcdef",
        "cr-0123456789abcdef01",
        "cr-0123456789abcdeF0",
        "i-0123456789abcdef0",
    ]
    for text in bad:
        assert_false(Bool(CapacityReservationId.new(text)), text)


def test_reservation_states_parse_and_name_themselves() raises:
    """Every documented reservation state parses from the name the cloud gives
    it and names itself the same; a name this release does not know is kept as
    it was spelled and names itself the same."""
    var names: List[String] = [
        "active",
        "expired",
        "cancelled",
        "pending",
        "failed",
        "scheduled",
        "payment-pending",
        "payment-failed",
        "assessing",
        "delayed",
        "unsupported",
    ]
    var states = List[ReservationState]()
    states.append(ReservationState.Active())
    states.append(ReservationState.Expired())
    states.append(ReservationState.Cancelled())
    states.append(ReservationState.Pending())
    states.append(ReservationState.Failed())
    states.append(ReservationState.Scheduled())
    states.append(ReservationState.PaymentPending())
    states.append(ReservationState.PaymentFailed())
    states.append(ReservationState.Assessing())
    states.append(ReservationState.Delayed())
    states.append(ReservationState.Unsupported())
    for i in range(len(names)):
        assert_true(ReservationState.parse(names[i]) == states[i], names[i])
        assert_equal(states[i].name(), names[i])
    var unknown = ReservationState.parse("Active")
    assert_true(unknown == ReservationState.Other("Active"))
    assert_true(unknown != ReservationState.Active())
    assert_equal(unknown.name(), "Active")


def main() raises:
    test_the_marking_tags_are_spelled_as_documented()
    test_an_instance_id_is_i_and_8_or_17_hex_digits()
    test_an_image_id_is_ami_and_8_to_17_hex_digits()
    test_instance_states_parse_name_and_map_to_statuses()
    test_an_instance_answers_the_value_of_a_tag()
    test_a_client_token_is_a_hash_of_the_scheduler_and_the_acquire()
    test_user_data_debug_names_the_size_and_never_the_bytes()
    test_a_capacity_reservation_id_is_cr_and_17_hex_digits()
    test_reservation_states_parse_and_name_themselves()
    print("test_ids: PASS")
