# =============================================================================
# test_release.mojo: what a release does: it deletes an instance only when it is
# ours and reports what a read of it found afterwards.
#
# The port of the five tests of crates/js-provider-gce/tests/offline/release.rs,
# by name. The Rust `Finishing` project (a project whose delete finishes at
# once: the instance is `TERMINATED` by the time it is read back) is
# `Edits.finish_deletes` of the `Edited` project in js_provider_gce/testing.mojo
# (see test_acquire.mojo for the rig): after a delete it sets the deleted
# instance's status to `Terminated`.
#
# The provider's `release(id: HostRef) -> Released`; `Released.Terminating(
# status)`, `.Gone()`, `.Unknown()`, `.Refused(claim)`.
#
# Catches: a release that reports from the delete call alone, one that reads a
# `TERMINATED` instance as gone (which the cloud still holds), "gone" read from
# anything but a `notFound` answer, a failure read as "gone" or as terminated,
# a delete of an instance the provider cannot prove it launched, and a call sent
# for a reference that is no instance of this cloud.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Claim, Held, Hello, HostRef, HostStatus, Observed, Released

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError
from js_provider_gce.launch import InstanceStatus, Label
from js_provider_gce.testing import (
    SCHEDULER,
    Account,
    Edits,
    ask,
    host,
    label,
    live,
    marks,
    name_of,
    rig,
    rig_edited,
    row,
    stranger,
)


def _held(answer: Acquired) raises -> Held:
    assert_true(answer.is_accepted(), "not accepted: " + String(answer))
    return answer.held.value().copy()


def _has(methods: List[Method], method: Method) -> Bool:
    for called in methods:
        if called == method:
            return True
    return False


def test_release_reports_what_it_read_back() raises:
    """An instance of ours that is up is deleted and reported as terminating
    while the cloud shows it stopping, as a later read of it agrees, with one
    delete sent and no more; one the cloud already shows terminated is reported
    as terminated, not as gone; and the supply no longer counts either. It
    catches a release that reports from the delete call alone, and one that
    reads a `TERMINATED` instance as gone, which the cloud still holds."""
    var r = rig(live(2))
    var held = _held(r.provider.acquire(ask("a1")))
    assert_equal(r.provider.capacity().supplied, UInt32(1))
    assert_equal(r.provider.release(held.id), Released.Terminating(HostStatus.Terminating()))
    assert_equal(r.fake.deletes(), 1)
    assert_equal(r.provider.observe(held.id), Observed.Present(HostStatus.Terminating()))
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    assert_true(r.fake.instances()[0].status == InstanceStatus.Stopping())

    var account = Account()
    var edits = Edits()
    edits.finish_deletes = True
    var finishing = rig_edited(account, edits, live(2))
    var done = _held(finishing.provider.acquire(ask("a1")))
    assert_equal(finishing.provider.release(done.id), Released.Terminating(HostStatus.Terminated()))
    assert_equal(account.fake.deletes(), 1)
    assert_true(account.fake.instances()[0].status == InstanceStatus.Terminated())
    assert_equal(finishing.provider.observe(done.id), Observed.Present(HostStatus.Terminated()))
    assert_equal(finishing.provider.capacity().supplied, UInt32(0))


def test_a_release_is_gone_only_on_a_not_found_answer() raises:
    """An instance the cloud says it does not know is released as gone with no
    delete sent, and one the cloud stops knowing right after the delete is gone
    too, the machine being forgotten: it is no longer supplied and a hello by
    its name is matched to nothing. It catches "gone" read from anything but a
    `notFound` answer."""
    var r = rig(live(3))
    var before = _held(r.provider.acquire(ask("a1")))
    var instance = r.fake.instances()[0].copy()
    r.fake.remove_instance(instance.id)
    assert_equal(r.provider.release(before.id), Released.Gone())
    assert_equal(r.fake.deletes(), 0)
    assert_false(_has(r.fake.methods(), Method.DeleteInstance))
    assert_equal(r.provider.capacity().supplied, UInt32(0))

    var after = _held(r.provider.acquire(ask("a2")))
    r.fake.fail_read_after_next_delete(ApiError.answered("notFound"))
    assert_equal(r.provider.release(after.id), Released.Gone())
    assert_equal(r.fake.deletes(), 1)
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    var hello = Hello(name=after.name.value(), instance_id=Optional[String](), identity=None)
    assert_false(Bool(r.provider.verify_instance(hello)))


def test_a_release_that_gets_no_answer_is_unknown_and_keeps_the_machine() raises:
    """A release that gets no answer is `Unknown` and never `Gone`, at the first
    read (throttled), at the delete (a timeout, and a server fault), and at the
    read after the delete (throttled, timed out), and the machine stays supplied
    after each; and a delete whose answer was lost, which took effect, is
    `Unknown` too and is seen as terminating by the next read. It catches a
    failure read as "gone" or as terminated."""
    var r = rig(live(4))
    var held = _held(r.provider.acquire(ask("a1")))
    r.fake.fail_next(Method.GetInstance, ApiError.answered("rateLimitExceeded"))
    assert_equal(r.provider.release(held.id), Released.Unknown())
    assert_equal(r.fake.deletes(), 0)

    var errors = List[ApiError]()
    errors.append(ApiError.Timeout())
    errors.append(ApiError.answered("backendError"))
    for error in errors:
        r.fake.fail_next(Method.DeleteInstance, error.copy())
        assert_equal(r.provider.release(held.id), Released.Unknown())
        assert_equal(r.fake.deletes(), 0)
        assert_true(r.fake.instances()[0].status == InstanceStatus.Provisioning())
        assert_equal(r.provider.capacity().supplied, UInt32(1))

    r.fake.fail_read_after_next_delete(ApiError.answered("rateLimitExceeded"))
    assert_equal(r.provider.release(held.id), Released.Unknown())
    assert_equal(r.fake.deletes(), 1)
    assert_equal(r.provider.capacity().supplied, UInt32(1))

    var timed_out = _held(r.provider.acquire(ask("a2")))
    r.fake.fail_read_after_next_delete(ApiError.Timeout())
    assert_equal(r.provider.release(timed_out.id), Released.Unknown())
    assert_equal(r.fake.deletes(), 2)
    assert_equal(r.provider.capacity().supplied, UInt32(2))

    var lost = _held(r.provider.acquire(ask("a3")))
    r.fake.lose_after_next(Method.DeleteInstance, ApiError.Timeout())
    assert_equal(r.provider.release(lost.id), Released.Unknown())
    assert_equal(r.fake.deletes(), 3)
    assert_equal(r.provider.observe(lost.id), Observed.Present(HostStatus.Terminating()))


def test_a_release_of_what_is_not_ours_sends_no_delete() raises:
    """A release of an instance that is not entirely ours is refused with the
    claim its marks make and nothing is deleted: one with no marks and one of
    another scheduler are foreign, one that carries the scheduler label and no
    acquire label or name is a suspect. It catches a delete of an instance the
    provider cannot prove it launched."""
    var r = rig(live(1))
    var loose = stranger(1)
    var half = stranger(2)
    var other = stranger(3)
    r.fake.add_instance(row(loose, InstanceStatus.Running(), "plain-vm", List[Label]()))
    var only_scheduler = List[Label]()
    only_scheduler.append(label("js-scheduler", SCHEDULER))
    r.fake.add_instance(row(half, InstanceStatus.Running(), "half-vm", only_scheduler^))
    r.fake.add_instance(
        row(other, InstanceStatus.Running(), name_of("sched-two", "a9"), marks("sched-two", "a9"))
    )
    assert_equal(r.provider.release(host(loose)), Released.Refused(Claim.Foreign))
    assert_equal(r.provider.release(host(half)), Released.Refused(Claim.Suspect))
    assert_equal(r.provider.release(host(other)), Released.Refused(Claim.Foreign))
    assert_equal(r.fake.deletes(), 0)
    assert_false(_has(r.fake.methods(), Method.DeleteInstance))
    assert_true(r.fake.instances()[1].status == InstanceStatus.Running())


def test_a_reference_that_is_not_a_zone_and_an_id_is_refused_with_no_call() raises:
    """Text that is not a reference of the form `<zone>/<id>` is released as
    foreign with nothing asked of the cloud, not even a read: no slash, an id
    with a leading zero, a bad zone, and nothing at all. It catches a release
    that sends a call for a reference that is no instance of this cloud, or
    answers it as gone."""
    var r = rig(live(1))
    var texts: List[String] = ["not an id", "42", "region-one-a/042", "Bad/42", "region-one-a/", ""]
    for text in texts:
        assert_equal(r.provider.release(HostRef(text)), Released.Refused(Claim.Foreign), text)
    assert_equal(len(r.fake.calls()), 0)


def main() raises:
    test_release_reports_what_it_read_back()
    test_a_release_is_gone_only_on_a_not_found_answer()
    test_a_release_that_gets_no_answer_is_unknown_and_keeps_the_machine()
    test_a_release_of_what_is_not_ours_sends_no_delete()
    test_a_reference_that_is_not_a_zone_and_an_id_is_refused_with_no_call()
    print("test_release: PASS")
