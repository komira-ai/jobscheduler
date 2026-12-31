# =============================================================================
# test_acquire_refusals.mojo: what a failed insert means for its acquire, what
# a provider that is not enabled or in dry run does, the boot payload, and the
# cloud's grammar for names and labels at the provider level.
#
# The port of three tests of crates/js-provider-gce/tests/offline/refusal.rs
# (the fourth, every_listed_cloud_error_maps_to_its_constant, is
# test_refusal.mojo), the one test of payload.rs and four of the five tests of
# grammar.rs (the_grammar_predicates_hold_at_their_edges is
# test_launch.mojo). The five tests of accelerators.rs are
# test_acquire_accelerators.mojo, the file of this one split in two.
#
# The rig is described in test_acquire.mojo (js_provider_gce/testing.mojo); the
# rest it assumes:
#   config(max_machines: Int) -> GceConfig: disabled and in dry-run mode;
#     config.enable() and config.live() return changed copies. images() ->
#     Images, network() -> NetworkInterface, ask_as(scheduler, acquire).
#   PAYLOAD_LIMIT (js_provider_gce.provider): 262144, the 256 KiB the cloud
#     takes as one metadata value; `payload_limit()` of the provider is the same.
#   The log of the rig (`r.log.lines()`) keeps every level. A dry run says
#     `INFO dry run: an insert would be sent ...` the first time and `DEBUG dry
#     run: an insert would be sent ...` after; an insert sent says `... inserting
#     one instance ...`; no line carries the payload or any word of it.
#
# Catches: a refusal that holds a room, an unknown that frees it, a provider
# that sends something while not enabled, a dry run that sends or logs more than
# once at info level, a payload that is trimmed, re-encoded or logged, a limit
# that is off by one, an id written into a name or label as it is (which the
# cloud would refuse), a lookup that cannot find what the insert labelled, a
# hash cut so short that long ids collide, a plain value that could be mistaken
# for a hashed one, a lookup that takes one acquire's instance for another's,
# and a scheduler label that two ids share.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_not_equal, assert_true

from js_elastic import (
    AcquireId,
    Acquired,
    BootPayload,
    Reason,
    Refusal,
    RefusalCode,
    SchedulerId,
)

from js_provider_gce.api import Method
from js_provider_gce.config import GceConfig
from js_provider_gce.error import ApiError
from js_provider_gce.identity import GoogleIdentityVerifier
from js_provider_gce.launch import is_label_key, is_label_value, is_resource_name, label_value
from js_provider_gce.model import Project
from js_provider_gce.provider import PAYLOAD_LIMIT
from js_provider_gce.testing import (
    PROJECT,
    Account,
    Rig,
    ask,
    ask_as,
    config,
    images,
    live,
    marks,
    name_of,
    network,
    rig,
    rig_over,
)


def _denied(var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=RefusalCode.Denied, reason=reason^))


def _refused(code: RefusalCode, text: String) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=Reason.Api(text)))


def _count(lines: List[String], fragment: String) -> Int:
    var n = 0
    for line in lines:
        if fragment in line:
            n += 1
    return n


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _unknown_after(error: ApiError) raises -> Rig[GoogleIdentityVerifier]:
    """A rig whose first insert fails with `error`, and whose acquire `a1` has
    been tried."""
    var lab = rig(live(1))
    lab.fake.fail_next(Method.InsertInstance, error.copy())
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    return lab^


def test_a_refused_insert_frees_the_room_and_an_unknown_one_keeps_it() raises:
    """An acquire whose insert the cloud refuses with a reason of the table is
    refused with the table's constant and the reason as the text, inserts
    nothing, leaves the acquire resolved and the room free, and a missing
    credential is denied; and a reason the table does not list, a server fault
    and a timeout are unknown and leave the acquire unresolved, named by
    `unresolved`, holding its room. It catches a refusal that holds a room, or
    an unknown that frees it."""
    var reasons: List[String] = [
        "ZONE_RESOURCE_POOL_EXHAUSTED",
        "QUOTA_EXCEEDED",
        "quotaExceeded",
        "INVALID_FIELD_VALUE",
        "forbidden",
    ]
    var constants: List[RefusalCode] = [
        RefusalCode.Capacity,
        RefusalCode.Quota,
        RefusalCode.Quota,
        RefusalCode.Shape,
        RefusalCode.Denied,
    ]
    for n in range(len(reasons)):
        var lab = rig(live(1))
        lab.fake.fail_next(Method.InsertInstance, ApiError.answered(reasons[n]))
        assert_equal(lab.provider.acquire(ask("a1")), _refused(constants[n], reasons[n]), reasons[n])
        assert_equal(lab.fake.inserted(), 0)
        assert_equal(Int(lab.provider.capacity().can_add.value()), 1)
        assert_equal(len(lab.provider.unresolved()), 0)
    var credentialless = rig(live(1))
    credentialless.fake.fail_next(Method.InsertInstance, ApiError.NoCredential())
    assert_equal(credentialless.provider.acquire(ask("a1")), _refused(RefusalCode.Denied, "NoCredential"))
    assert_equal(Int(credentialless.provider.capacity().can_add.value()), 1)
    var errors = List[ApiError]()
    errors.append(ApiError.answered("SomethingNew"))
    errors.append(ApiError.answered("backendError"))
    errors.append(ApiError.Timeout())
    for error in errors:
        var lab = _unknown_after(error.copy())
        assert_equal(Int(lab.provider.capacity().can_add.value()), 0)
        var unresolved = lab.provider.unresolved()
        assert_equal(len(unresolved), 1)
        assert_true(unresolved[0] == AcquireId.new("a1"))


def test_a_provider_that_is_not_enabled_refuses_and_sends_nothing() raises:
    """A provider that is not enabled refuses every acquire as denied, and
    nothing is sent to the cloud."""
    var lab = rig(config(1).live())
    assert_equal(lab.provider.acquire(ask("a1")), _denied(Reason.Disabled()))
    assert_equal(len(lab.fake.methods()), 0)


def test_a_dry_run_logs_the_insert_once_and_sends_nothing() raises:
    """A dry run builds the insert, logs it once at info level and after that at
    debug level, refuses it as denied with the dry-run reason, and sends
    nothing; and no log line carries the payload."""
    var lab = rig(config(1).enable())
    assert_equal(lab.provider.acquire(ask("a1")), _denied(Reason.DryRun()))
    assert_equal(lab.provider.acquire(ask("a1")), _denied(Reason.DryRun()))
    var lines = lab.log.lines()
    assert_equal(_count(lines, "INFO dry run: an insert would be sent"), 1)
    assert_equal(_count(lines, "DEBUG dry run: an insert would be sent"), 1)
    assert_equal(_count(lines, "dry run: an insert would be sent"), 2)
    assert_equal(_count(lines, "user-data"), 0)
    assert_equal(len(lab.fake.methods()), 0)


def test_the_boot_payload_is_delivered_as_rendered() raises:
    """The metadata item of the insert is the payload byte for byte, a
    join-token line and a multi-byte character included; no line of the log
    carries any of it; its text says how many bytes there are and nothing else;
    the limit is 256 KiB, one metadata value; a payload of exactly the limit is
    inserted and one byte more is refused as a shape error naming its size and
    the limit, with nothing sent. It catches a payload that is trimmed,
    re-encoded or logged, and a limit that is off by one."""
    var rendered = String('#!/bin/sh\nJS_JOIN_TOKEN=join-MARKER-9f3a\necho "é"\n')
    var lab = rig(live(2))
    var request = ask("a1")
    request.payload = BootPayload(rendered)
    var answer = lab.provider.acquire(request)
    assert_true(answer.is_accepted(), String(answer))
    var sent = lab.fake.inserts()
    assert_equal(sent[0].payload.expose(), rendered)
    assert_equal(sent[0].payload.len(), len(rendered.as_bytes()))
    var lines = lab.log.lines()
    assert_true(_count(lines, "inserting one instance") > 0)
    var secrets: List[String] = ["MARKER", "JS_JOIN_TOKEN", "#!/bin/sh"]
    for secret in secrets:
        assert_equal(_count(lines, secret), 0, secret)
    assert_equal(String(sent[0].payload), "Payload(" + String(len(rendered.as_bytes())) + " bytes)")

    assert_equal(PAYLOAD_LIMIT, 256 * 1024)
    assert_equal(lab.provider.payload_limit(), 256 * 1024)
    var over = ask("a2")
    over.payload = BootPayload(_rep("x", PAYLOAD_LIMIT + 1))
    assert_equal(
        lab.provider.acquire(over),
        Acquired.Refused(
            Refusal(code=RefusalCode.Shape, reason=Reason.PayloadTooLarge(PAYLOAD_LIMIT + 1, PAYLOAD_LIMIT))
        ),
    )
    assert_equal(lab.fake.inserted(), 1)
    var exact = ask("a3")
    exact.payload = BootPayload(_rep("x", PAYLOAD_LIMIT))
    assert_true(lab.provider.acquire(exact).is_accepted())
    assert_equal(lab.fake.inserts()[1].payload.len(), PAYLOAD_LIMIT)


def _live_for(scheduler: String, machines: Int) raises -> GceConfig:
    """The config of a live provider for the scheduler `scheduler`, with room
    for `machines`."""
    return GceConfig.new(
        SchedulerId.new(scheduler), Project.new(PROJECT), images(), network(), machines
    ).enable().live()


def test_the_name_and_labels_fit_the_cloud_grammar() raises:
    """For scheduler ids and acquire ids of every length from one character to
    the longest an id has, and of every character an id may hold (upper case,
    `.`, `_`, `-` and a digit first), the name of the insert is a name of the
    cloud's grammar, every label key and value of it is one of the label
    grammar, the labels are the marks of the scheduler and the acquire, and a
    second acquire of the same id finds the instance again by those labels and
    inserts nothing. It catches an id written into a name or label as it is,
    which the cloud would refuse, and a lookup that cannot find what the insert
    labelled."""
    var schedulers: List[String] = [
        "s",
        "A",
        "9lives",
        "Sched.One_two-three",
        _rep("x", 64),
        _rep("Y", 64),
    ]
    var acquires: List[String] = [
        "a",
        "9",
        "A",
        "Up.per_Case-1",
        _rep("q", 63),
        _rep("q", 64),
        _rep("q", 128),
        _rep("Z", 128),
        _rep("0", 128),
    ]
    for scheduler in schedulers:
        for acquire in acquires:
            var lab = rig_over(Account(), _live_for(scheduler, 1))
            var request = ask_as(scheduler, acquire)
            var first = lab.provider.acquire(request)
            assert_true(first.is_accepted(), scheduler + " " + acquire + ": not accepted: " + String(first))
            var held = first.held.value().copy()
            var insert = lab.fake.inserts()[0].copy()
            assert_true(is_resource_name(insert.name.as_str()), insert.name.as_str())
            assert_equal(insert.name.as_str(), name_of(scheduler, acquire))
            var want = marks(scheduler, acquire)
            assert_equal(len(insert.labels), len(want))
            for i in range(len(want)):
                assert_true(insert.labels[i] == want[i])
            for found in insert.labels:
                assert_true(is_label_key(found.key), found.key)
                assert_true(is_label_value(found.value), found.value)
            var again = lab.provider.acquire(request)
            assert_true(again.is_accepted(), scheduler + " " + acquire + ": the repeat is not accepted")
            assert_true(again.held.value().id == held.id, scheduler + " " + acquire)
            assert_equal(lab.fake.inserted(), 1, scheduler + " " + acquire)


def test_label_values_stay_distinct_per_id() raises:
    """The label value of an id that is at most 63 lower-case letters, digits
    and `-` is the id; any other id (upper case, `.`, `_`, 64 characters or
    more) has a value that starts with `_`, is 63 characters, and is of the
    label grammar; no two of a set of ids that differ only in case, in their
    last character past a shared 63 character prefix, or in being the hashed
    text of another share a value; and the value of a value is a third value.
    It catches a hash cut so short that long ids collide, and a plain value that
    could be mistaken for a hashed one."""
    var plain: List[String] = ["a", "a1", "abc-123", "9", "-", _rep("a", 63)]
    for text in plain:
        assert_equal(label_value(text), text)
    var hashed_of_a1 = label_value("A1")
    var ids: List[String] = [
        "a1",
        "A1",
        "a.1",
        "a_1",
        _rep("a", 63),
        _rep("a", 64),
        _rep("a", 128),
        _rep("p", 63) + "1",
        _rep("p", 63) + "2",
        hashed_of_a1,
        label_value(hashed_of_a1),
    ]
    var values = List[String]()
    for text in ids:
        values.append(label_value(text))
    for i in range(len(values)):
        for j in range(i + 1, len(values)):
            assert_not_equal(values[i], values[j], ids[i] + " and " + ids[j])
    for i in range(2, len(ids)):
        var value = label_value(ids[i])
        assert_true(is_label_value(value), value)
        if ids[i] != _rep("a", 63):
            assert_true(value.startswith("_"), ids[i] + ": " + value)
            assert_equal(len(value.as_bytes()), 63, ids[i] + ": " + value)
    assert_not_equal(label_value(hashed_of_a1), hashed_of_a1)


def test_ids_that_differ_only_in_case_are_different_acquires() raises:
    """Acquires whose ids differ only in case, and one whose id is the hashed
    text another id has as its label value, are three acquires: three instances
    are inserted, each with a name of its own, and a list shows all three. It
    catches a lookup that takes one acquire's instance for another's."""
    var lab = rig(live(5))
    var acquires: List[String] = ["a1", "A1", label_value("A1")]
    for acquire in acquires:
        assert_true(lab.provider.acquire(ask(acquire)).is_accepted(), acquire)
    assert_equal(lab.fake.inserted(), 3)
    var listed = lab.provider.list()
    var names = List[String]()
    for held in listed:
        var name = held.name.value()
        var seen = False
        for known in names:
            if known == name:
                seen = True
        if not seen:
            names.append(name)
    assert_equal(len(names), 3)


def test_schedulers_that_differ_only_in_case_do_not_see_each_other() raises:
    """Two schedulers whose ids differ only in case, working in one project,
    each launch their own instance for the acquire `a1` and list only their
    own. It catches a scheduler label that two ids share."""
    var account = Account()
    var lower = rig_over(account.copy(), _live_for("sched", 2))
    var upper = rig_over(account.copy(), _live_for("SCHED", 2))
    assert_true(lower.provider.acquire(ask_as("sched", "a1")).is_accepted())
    assert_true(upper.provider.acquire(ask_as("SCHED", "a1")).is_accepted())
    assert_equal(account.fake.inserted(), 2)
    var lower_listed = lower.provider.list()
    assert_equal(len(lower_listed), 1, "sched")
    assert_equal(lower_listed[0].name.value(), name_of("sched", "a1"))
    var upper_listed = upper.provider.list()
    assert_equal(len(upper_listed), 1, "SCHED")
    assert_equal(upper_listed[0].name.value(), name_of("SCHED", "a1"))


def main() raises:
    test_a_refused_insert_frees_the_room_and_an_unknown_one_keeps_it()
    test_a_provider_that_is_not_enabled_refuses_and_sends_nothing()
    test_a_dry_run_logs_the_insert_once_and_sends_nothing()
    test_the_boot_payload_is_delivered_as_rendered()
    test_the_name_and_labels_fit_the_cloud_grammar()
    test_label_values_stay_distinct_per_id()
    test_ids_that_differ_only_in_case_are_different_acquires()
    test_schedulers_that_differ_only_in_case_do_not_see_each_other()
    print("test_acquire_refusals: PASS")
