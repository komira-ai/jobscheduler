# =============================================================================
# test_launch.mojo: the records of the launch side: names, ids, references,
# images, statuses, labels, payloads, request ids and operations.
#
# The port of the sixteen tests of crates/js-provider-gce/tests/offline/
# launch.rs and of the_grammar_predicates_hold_at_their_edges
# (tests/offline/grammar.rs). The rig helpers those tests call (`zone`, `id`,
# `row`, `label`) are the small functions at the top of this file: the rig of
# the package is built later, on top of these records. The two error tests of
# launch.rs (only the cloud's reason says not found, the launch calls' method
# names) are in test_error.mojo.
#
# Catches: a marking name renamed (which makes launched instances look
# foreign), a label value cut instead of hashed, a grammar off by one at an
# edge, an id a number cannot hold, a host reference that reads back as
# another instance, a status mapped to the wrong word, a payload that can
# print what it holds, a request id that changes between retries or is shared
# by two acquires, and an operation read as failed before it ends.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostRef, HostStatus, SchedulerId

from js_provider_gce.error import ErrorReason
from js_provider_gce.launch import (
    ACQUIRE_LABEL,
    LABEL_PREFIX,
    PAYLOAD_KEY,
    SCHEDULER_LABEL,
    HostMaintenance,
    ImagePath,
    Instance,
    InstanceId,
    InstanceKey,
    InstanceName,
    InstanceStatus,
    Label,
    Operation,
    OperationRef,
    OperationStatus,
    Payload,
    ProvisioningModel,
    RequestId,
    TerminationAction,
    host_ref,
    is_label_key,
    is_label_value,
    is_resource_name,
    label_value,
    parse_host_ref,
)
from js_provider_gce.model import MachineTypeName, Project, Zone

comptime _ZONE = "region-one-a"
comptime _PROJECT = "sample-project"


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _zone(text: String) raises -> Zone:
    return Zone.new(text)


def _id(text: String) raises -> InstanceId:
    var made = InstanceId.new(text)
    assert_true(Bool(made), "an instance id is expected: " + text)
    return made.value().copy()


def _label(key: String, value: String) -> Label:
    return Label(key=key, value=value)


def _row(id: String, status: InstanceStatus, name: String, var labels: List[Label]) raises -> Instance:
    return Instance(
        id=_id(id),
        name=name,
        status=status.copy(),
        labels=labels^,
        machine_type=MachineTypeName("n2-standard-2"),
        zone=_zone(_ZONE),
    )


def _operation(status: OperationStatus, codes: List[String]) raises -> Operation:
    var errors = List[ErrorReason]()
    for code in codes:
        errors.append(ErrorReason.new(code))
    return Operation(
        reference=OperationRef(project=Project.new(_PROJECT), zone=_zone(_ZONE), name="operation-1"),
        status=status,
        target_id=Optional[InstanceId](),
        error_codes=errors^,
    )


def test_the_marking_names_are_spelled_as_documented() raises:
    """The scheduler label, the acquire label, the prefix of an acquire's own
    labels and the metadata key of the payload are spelled as they are on the
    instances that already exist."""
    assert_equal(SCHEDULER_LABEL, "js-scheduler")
    assert_equal(ACQUIRE_LABEL, "js-acquire-id")
    assert_equal(LABEL_PREFIX, "js-label-")
    assert_equal(PAYLOAD_KEY, "user-data")


def test_a_label_value_is_the_id_or_a_hash_of_it() raises:
    """A label value is the id itself when the id is at most 63 lower-case
    letters, digits and dashes, otherwise `_` and the first 62 hexadecimal
    digits of the SHA-256 of the id (pinned for one id); a hashed value is 63
    characters of the label grammar, and no hashed value equals a plain one."""
    assert_equal(label_value("sched-one"), "sched-one")
    assert_equal(label_value(""), "")
    var longest = _rep("a", 63)
    assert_equal(label_value(longest), longest)
    assert_equal(
        label_value("Sched-One"),
        "_4e800461ecea78c889e2e3f36a9cd2423e6b53995aac7087bb65454b9d5e9e",
    )
    var hashed: List[String] = [
        label_value("Sched-One"),
        label_value(_rep("a", 64)),
        label_value("has_underscore"),
        label_value("é"),
    ]
    for value in hashed:
        assert_true(value.startswith("_"), value)
        assert_equal(value.byte_length(), 63)
        assert_true(is_label_value(value))
    assert_true(label_value("has_underscore") != label_value("has-underscore"))
    assert_true(label_value(_rep("a", 64)) != label_value(_rep("a", 65)))


def _edge(text: String, value: Bool, key: Bool, name: Bool) raises:
    assert_equal(is_label_value(text), value, "value " + text)
    assert_equal(is_label_key(text), key, "key " + text)
    assert_equal(is_resource_name(text), name, "name " + text)


def test_the_grammars_have_their_edges_where_the_cloud_has_them() raises:
    """A label value may be empty and holds lower-case letters, digits, `_`
    and `-` up to 63; a label key is the same but non-empty and starts with a
    letter; a resource name is non-empty, starts with a letter, does not end
    with `-` and has no `_`."""
    _edge("", True, False, False)
    _edge("a", True, True, True)
    _edge("a_b", True, True, False)
    _edge("a-b", True, True, True)
    _edge("a-", True, True, False)
    _edge("-a", True, False, False)
    _edge("_a", True, False, False)
    _edge("1a", True, False, False)
    _edge("A", False, False, False)
    _edge("a b", False, False, False)
    _edge("é", False, False, False)
    _edge(_rep("a", 63), True, True, True)
    _edge(_rep("a", 64), False, False, False)


def test_an_instance_name_is_a_resource_name() raises:
    """An instance name is accepted exactly when it is a resource name, and
    reads back as the text it was made from."""
    var name = InstanceName.new("js-abc-0123")
    assert_true(Bool(name))
    assert_equal(name.value().as_str(), "js-abc-0123")
    assert_equal(String(name.value()), "js-abc-0123")
    var bad: List[String] = ["", "Js", "js-", "1js", "js_abc"]
    for text in bad:
        assert_false(Bool(InstanceName.new(text)), text)


def test_an_instance_id_is_a_decimal_number_of_64_bits() raises:
    """An instance id is 1 to 20 decimal digits with no leading zero that fit
    64 bits: the largest 64-bit number is accepted and one more is not, nor
    are 21 digits, a leading zero, a sign, a letter, a space or nothing."""
    var good: List[String] = ["1", "42", "9000001", "18446744073709551615"]
    for text in good:
        var parsed = InstanceId.new(text)
        assert_true(Bool(parsed), text)
        assert_equal(parsed.value().as_str(), text)
        assert_equal(String(parsed.value()), text)
    var bad: List[String] = [
        "",
        "0",
        "012",
        "-1",
        "+1",
        "12a",
        "1 2",
        "18446744073709551616",
        "99999999999999999999",
        "123456789012345678901",
    ]
    for text in bad:
        assert_false(Bool(InstanceId.new(text)), text)
    assert_equal(InstanceId.numbered(UInt64(7)).as_str(), "7")
    assert_equal(InstanceId.numbered(UInt64(0)).as_str(), "1")
    assert_true(InstanceId.new("1").value() == InstanceId.new("1").value())
    assert_true(InstanceId.new("1").value() != InstanceId.new("2").value())


def test_an_instance_key_writes_the_name_or_the_id() raises:
    """A key names the instance by its name or by its id and writes it as a
    call's path does."""
    var by_name = InstanceKey.Name(InstanceName.new("js-abc-0123").value().copy())
    var by_id = InstanceKey.Id(_id("42"))
    assert_equal(by_name.as_str(), "js-abc-0123")
    assert_equal(by_id.as_str(), "42")
    assert_true(by_name != by_id)
    assert_true(by_id == InstanceKey.Id(_id("42")))
    assert_true(by_id != InstanceKey.Id(_id("43")))


def test_a_host_reference_is_the_zone_and_the_id() raises:
    """The scheduler's reference is the zone and the id joined by `/`, reads
    back as the same pair, and text of any other form is no reference: no
    `/`, an empty zone or id, an id with a leading zero or letters, a second
    `/`, a zone that is not a zone name."""
    var reference = host_ref(_zone(_ZONE), _id("42"))
    assert_equal(reference.as_str(), "region-one-a/42")
    var parsed = parse_host_ref(reference)
    assert_true(Bool(parsed))
    assert_true(parsed.value()[0] == _zone(_ZONE))
    assert_true(parsed.value()[1] == _id("42"))
    var bad: List[String] = [
        "region-one-a",
        "/42",
        "region-one-a/",
        "region-one-a/042",
        "region-one-a/abc",
        "region-one-a/4/2",
        "Bad/42",
        "nodash/42",
        "42",
        "",
    ]
    for text in bad:
        assert_false(Bool(parse_host_ref(HostRef(text))), text)


def test_an_image_path_is_an_image_or_a_family_of_a_project() raises:
    """An image path is `projects/<project>/global/images/<image>` or the
    same with `family/` before the name, reads back as written, and each part
    is checked: a missing `projects/`, a project that is not a project id,
    another middle, a name that is not a resource name, an empty image or
    family."""
    var good: List[String] = [
        "projects/image-project/global/images/js-agent-x86",
        "projects/image-project/global/images/family/js-agent-arm",
    ]
    for text in good:
        var parsed = ImagePath.new(text)
        assert_true(Bool(parsed), text)
        assert_equal(parsed.value().as_str(), text)
        assert_equal(String(parsed.value()), text)
    var bad: List[String] = [
        "global/images/js-agent",
        "projects/image-project",
        "projects/x/global/images/js-agent",
        "projects/image-project/regional/images/js-agent",
        "projects/image-project/global/images/",
        "projects/image-project/global/images/Js-Agent",
        "projects/image-project/global/images/family/",
        "projects/image-project/global/images/family/Js-Agent",
        "",
    ]
    for text in bad:
        assert_false(Bool(ImagePath.new(text)), text)


def _reads(text: String, status: InstanceStatus, host: HostStatus) raises:
    var parsed = InstanceStatus.parse(text)
    assert_true(parsed == status, text)
    assert_equal(status.status(), host, text)
    assert_equal(parsed.status(), host, text)


def test_a_status_reads_as_the_scheduler_reads_it() raises:
    """Each of the nine statuses the cloud documents parses to its own value
    and reads as the scheduler's status it is documented to be; a status this
    release does not know, a known one in another case among them, is kept as
    printable ASCII cut to 40 characters and reads as the scheduler's
    unknown."""
    _reads("PROVISIONING", InstanceStatus.Provisioning(), HostStatus.Booting())
    _reads("STAGING", InstanceStatus.Staging(), HostStatus.Booting())
    _reads("REPAIRING", InstanceStatus.Repairing(), HostStatus.Booting())
    _reads("RUNNING", InstanceStatus.Running(), HostStatus.Active())
    _reads("STOPPING", InstanceStatus.Stopping(), HostStatus.Terminating())
    _reads("SUSPENDING", InstanceStatus.Suspending(), HostStatus.Terminating())
    _reads("TERMINATED", InstanceStatus.Terminated(), HostStatus.Terminated())
    _reads("STOPPED", InstanceStatus.Stopped(), HostStatus.Terminated())
    _reads("SUSPENDED", InstanceStatus.Suspended(), HostStatus.Terminated())
    assert_true(InstanceStatus.parse("running") == InstanceStatus.Other("running"))
    assert_true(InstanceStatus.parse("running") != InstanceStatus.Running())
    var noisy = "a b\n" + _rep("c", 60)
    var kept = InstanceStatus.parse(noisy)
    assert_true(kept == InstanceStatus.Other("ab" + _rep("c", 38)))
    assert_equal(kept.status(), HostStatus.Unknown("ab" + _rep("c", 38)))
    assert_equal(InstanceStatus.parse("WEIRD").status(), HostStatus.Unknown("WEIRD"))
    assert_equal(InstanceStatus.parse("").status(), HostStatus.Unknown(""))
    assert_true(InstanceStatus.Running() != InstanceStatus.Staging())


def test_an_instance_answers_its_labels_and_its_reference() raises:
    """An instance answers the value of a label it has, nothing for one it
    lacks, and the scheduler's reference made of its zone and id."""
    var labels = List[Label]()
    labels.append(_label("k", "v"))
    labels.append(_label("k2", "v2"))
    var instance = _row("42", InstanceStatus.Running(), "js-abc-0123", labels^)
    assert_equal(instance.label("k").value(), "v")
    assert_equal(instance.label("k2").value(), "v2")
    assert_false(Bool(instance.label("missing")))
    assert_false(Bool(instance.label("")))
    assert_equal(instance.host_ref(), host_ref(_zone(_ZONE), _id("42")))
    assert_true(_label("a", "b") == _label("a", "b"))
    assert_true(_label("a", "b") != _label("a", "c"))
    assert_true(_label("a", "b") != _label("c", "b"))
    assert_true(_label("a", "b") < _label("b", "a"))


def test_the_scheduling_words_are_the_apis() raises:
    """The provisioning model, the host maintenance setting and the
    termination action are spelled as the API takes them."""
    assert_equal(ProvisioningModel.Standard.name(), "STANDARD")
    assert_equal(ProvisioningModel.Spot.name(), "SPOT")
    assert_equal(HostMaintenance.Terminate.name(), "TERMINATE")
    assert_equal(TerminationAction.Delete.name(), "DELETE")
    assert_true(ProvisioningModel.Standard != ProvisioningModel.Spot)


def test_a_payload_never_prints_what_it_holds() raises:
    """A payload hands back the text it was made from, counts its bytes,
    knows when it is empty, and writes how many bytes there are and never what
    they are."""
    var payload = Payload("join-token-123")
    assert_equal(payload.expose(), "join-token-123")
    assert_equal(payload.len(), 14)
    assert_false(payload.is_empty())
    assert_equal(String(payload), "Payload(14 bytes)")
    assert_true(Payload("").is_empty())
    assert_equal(Payload("").len(), 0)
    assert_equal(String(Payload("")), "Payload(0 bytes)")
    assert_equal(Payload("é").len(), 2)
    assert_equal(String(Payload("é")), "Payload(2 bytes)")


def test_a_request_id_is_derived_from_the_scheduler_and_the_acquire() raises:
    """A request id is the first 16 bytes of the SHA-256 of the scheduler id,
    a newline and the acquire id, as a version 8 UUID (pinned for one pair):
    36 characters in the groups 8-4-4-4-12, the version digit 8 and a variant
    digit of 8, 9, a or b; the same pair gives the same id and another
    scheduler or another acquire gives another."""
    var scheduler = SchedulerId.new("one")
    var acquire = AcquireId.new("a1")
    var derived = RequestId.derive(acquire, scheduler)
    assert_equal(derived.as_str(), "1baffed8-0255-8930-8b60-e70b6aaccd36")
    var text = derived.as_str()
    var bytes = text.as_bytes()
    assert_equal(len(bytes), 36)
    assert_equal(bytes[14], UInt8(0x38))
    # The variant digit is 8, 9, a or b.
    assert_true(bytes[19] == 0x38 or bytes[19] == 0x39 or bytes[19] == 0x61 or bytes[19] == 0x62)
    for dash in [8, 13, 18, 23]:
        assert_equal(bytes[dash], UInt8(0x2D))
    assert_true(derived == RequestId.derive(acquire, scheduler))
    assert_true(derived != RequestId.derive(acquire, SchedulerId.new("two")))
    assert_true(derived != RequestId.derive(AcquireId.new("a2"), scheduler))


def test_an_operation_status_parses_three_words() raises:
    """An operation's status parses from the three words the cloud uses and
    from nothing else: not another case, not empty, not a neighbour."""
    assert_true(OperationStatus.parse("PENDING").value() == OperationStatus.Pending)
    assert_true(OperationStatus.parse("RUNNING").value() == OperationStatus.Running)
    assert_true(OperationStatus.parse("DONE").value() == OperationStatus.Done)
    var bad: List[String] = ["done", "Done", "", "FINISHED", "DONE "]
    for text in bad:
        assert_false(Bool(OperationStatus.parse(text)), text)


def test_an_operation_has_failed_only_when_it_is_done_with_an_error() raises:
    """An operation has failed only when it is done and carries an error code:
    a running operation with a code has not finished, and a done one with none
    went through."""
    var quota: List[String] = ["QUOTA_EXCEEDED"]
    var none = List[String]()
    assert_true(_operation(OperationStatus.Done, quota).failed())
    assert_false(_operation(OperationStatus.Done, none).failed())
    assert_false(_operation(OperationStatus.Running, quota).failed())
    assert_false(_operation(OperationStatus.Pending, none).failed())
    assert_false(_operation(OperationStatus.Pending, quota).failed())


def test_the_grammar_predicates_hold_at_their_edges() raises:
    """A label value is at most 63 lower-case letters, digits, `_` and `-` and
    may be empty; a label key is the same but starts with a letter and is not
    empty; a resource name is 1 to 63 lower-case letters, digits and `-`,
    starts with a letter and does not end with `-`; and an instance name is a
    resource name."""
    var rows_value: List[String] = [
        "", "a", "a1", "1a", "_a", "-a", "a-", "a_b", "a--b", "a-b_c9",
        "A", "aB", "a.b", "a b", "é", _rep("a", 63), _rep("a", 64),
    ]
    var value: List[Bool] = [
        True, True, True, True, True, True, True, True, True, True,
        False, False, False, False, False, True, False,
    ]
    var key: List[Bool] = [
        False, True, True, False, False, False, True, True, True, True,
        False, False, False, False, False, True, False,
    ]
    var name: List[Bool] = [
        False, True, True, False, False, False, False, False, True, False,
        False, False, False, False, False, True, False,
    ]
    for i in range(len(rows_value)):
        var text = rows_value[i]
        assert_equal(is_label_value(text), value[i], "value " + text)
        assert_equal(is_label_key(text), key[i], "key " + text)
        assert_equal(is_resource_name(text), name[i], "name " + text)
        assert_equal(Bool(InstanceName.new(text)), name[i], "instance " + text)
    assert_equal(InstanceName.new("a-b").value().as_str(), "a-b")
    assert_equal(String(InstanceName.new("a-b").value()), "a-b")


def main() raises:
    test_the_marking_names_are_spelled_as_documented()
    test_a_label_value_is_the_id_or_a_hash_of_it()
    test_the_grammars_have_their_edges_where_the_cloud_has_them()
    test_an_instance_name_is_a_resource_name()
    test_an_instance_id_is_a_decimal_number_of_64_bits()
    test_an_instance_key_writes_the_name_or_the_id()
    test_a_host_reference_is_the_zone_and_the_id()
    test_an_image_path_is_an_image_or_a_family_of_a_project()
    test_a_status_reads_as_the_scheduler_reads_it()
    test_an_instance_answers_its_labels_and_its_reference()
    test_the_scheduling_words_are_the_apis()
    test_a_payload_never_prints_what_it_holds()
    test_a_request_id_is_derived_from_the_scheduler_and_the_acquire()
    test_an_operation_status_parses_three_words()
    test_an_operation_has_failed_only_when_it_is_done_with_an_error()
    test_the_grammar_predicates_hold_at_their_edges()
    print("test_launch: PASS")
