# =============================================================================
# test_start_class.mojo: the two classes a start carries: the egress class of a
# job of the class `target` and the principal class of the client that
# submitted the job.
#
# The port of crates/js-lease-server/src/job_start_class_tests.rs: the tests
# `a_target_job_at_allow_list_in_a_container_carries_the_target_egress_class`,
# `a_target_job_at_allow_list_is_not_sent_to_a_host_that_does_not_report_the_class`,
# `a_target_job_at_open_or_none_carries_no_egress_class`,
# `a_job_of_another_class_at_allow_list_carries_no_egress_class`,
# `a_native_target_job_carries_no_egress_class`,
# `every_start_carries_the_principal_class_of_the_jobs_client` and
# `a_native_start_carries_the_principal_class`.
#
# Differences from the Rust tests: the cases of a loop are built in the body of
# a loop over indices; the host of a start is `classed_host` of the shared
# helpers (the host of a native start has the allow-list ceiling).
# Catches: a target job sent without its class, which would run with the
# host's own allow-list; a class sent for a level that has no list, and a job
# at such a level refused for what it never uses; the class set for a job that
# did not come from a build target; the class set for a bundle run, which no
# Mac agent reads; a class that is not sent, trust read as the default, and a
# job with no client taken for a trusted one; the class sent only with
# container starts.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, ClientName, JobClass, JobRecord, NetworkPolicy
from js_jobs._ordered import OrderedSet
from js_types import JobNetwork
from js_wire import EgressClass, JobStartSpec, PrincipalClass

from js_server_passes.start import Unsendable
from js_server_passes.testing_start import (
    allow_list,
    build_with,
    classed,
    classed_host,
    client,
    native_records,
    refused_with,
)


def _no_clients() -> OrderedSet[ClientName]:
    """The configuration marks no client trusted."""
    return OrderedSet[ClientName]()


def _trusting(name: String) raises -> OrderedSet[ClientName]:
    """The configuration marks the client `name` trusted."""
    var out = OrderedSet[ClientName]()
    _ = out.insert(client(name))
    return out^


def _build_classed(
    job: JobRecord,
    allocation: AllocationRecord,
    egress_target: Bool,
    var trusted: OrderedSet[ClientName],
) raises -> JobStartSpec:
    """The start of `job` for `allocation` to `host-a`, whose agent gives every
    network level and reports the egress class `target` when `egress_target`,
    the configuration marking `trusted` trusted."""
    return build_with(job, allocation, classed_host(egress_target, trusted^, False))


def _build_native(
    job: JobRecord, allocation: AllocationRecord, var trusted: OrderedSet[ClientName]
) raises -> JobStartSpec:
    """The start of the native `job` for `allocation` to `host-a`, whose agent
    reports the layered root file system and no egress class, the
    configuration marking `trusted` trusted."""
    var host = classed_host(False, trusted^, True)
    host.ceiling = allow_list()
    return build_with(job, allocation, host)


def test_a_target_job_at_allow_list_in_a_container_carries_the_target_egress_class() raises:
    var made = classed(JobClass.Target, NetworkPolicy.AllowList)
    var start = _build_classed(made[0], made[1], True, _no_clients())
    assert_true(start.egress_class.value() == EgressClass.Target)
    assert_true(start.network == JobNetwork.AllowList)


def test_a_target_job_at_allow_list_is_not_sent_to_a_host_that_does_not_report_the_class() raises:
    var made = classed(JobClass.Target, NetworkPolicy.AllowList)
    var refusal = refused_with(made[0], made[1], classed_host(False, _trusting("ci"), False))
    assert_equal(refusal, Unsendable.egress_target_not_reported())
    assert_equal(
        String(refusal),
        "the job is of the class target at allow-list and the host does not report egress-target",
    )


def test_a_target_job_at_open_or_none_carries_no_egress_class() raises:
    for level in range(2):
        var policy = NetworkPolicy.Open
        if level == 1:
            policy = NetworkPolicy.Nothing
        var made = classed(JobClass.Target, policy)
        for reported in range(2):
            var start = _build_classed(made[0], made[1], reported == 1, _no_clients())
            assert_false(Bool(start.egress_class), msg=String(level) + " " + String(reported))


def test_a_job_of_another_class_at_allow_list_carries_no_egress_class() raises:
    for which in range(3):
        var class_ = JobClass.Default
        if which == 1:
            class_ = JobClass.PrCheck
        elif which == 2:
            class_ = JobClass.Release
        var made = classed(class_, NetworkPolicy.AllowList)
        for reported in range(2):
            var start = _build_classed(made[0], made[1], reported == 1, _no_clients())
            assert_false(Bool(start.egress_class), msg=String(which) + " " + String(reported))


def test_a_native_target_job_carries_no_egress_class() raises:
    var made = native_records("reg/kbf-task")
    var job = made[0].copy()
    job.class_ = JobClass.Target
    job.spec.network = NetworkPolicy.AllowList
    var start = _build_native(job, made[1], _no_clients())
    assert_true(Bool(start.run))
    assert_false(Bool(start.egress_class))


def _principal_of(
    job: JobRecord,
    allocation: AllocationRecord,
    trusted: OrderedSet[ClientName],
    named: Optional[String],
    wants: PrincipalClass,
) raises:
    """Asserts that the job, whose client is `named`, starts as `wants`."""
    var with_client = job.copy()
    if named:
        with_client.client = Optional[ClientName](client(named.value()))
    else:
        with_client.client = None
    var start = _build_classed(with_client, allocation, False, trusted.copy())
    assert_true(start.principal.value() == wants, msg=named.or_else("none"))


def test_every_start_carries_the_principal_class_of_the_jobs_client() raises:
    var made = classed(JobClass.Default, NetworkPolicy.AllowList)
    var trusted = _trusting("trunk")
    _principal_of(made[0], made[1], trusted, Optional[String]("trunk"), PrincipalClass.Trusted)
    _principal_of(made[0], made[1], trusted, Optional[String]("pr"), PrincipalClass.Untrusted)
    _principal_of(made[0], made[1], trusted, Optional[String]("gone"), PrincipalClass.Untrusted)
    _principal_of(made[0], made[1], trusted, None, PrincipalClass.Untrusted)
    # The trust is the configuration's now: a job of a client that was trusted
    # is sent as untrusted once the configuration marks none.
    _principal_of(
        made[0], made[1], _no_clients(), Optional[String]("trunk"), PrincipalClass.Untrusted
    )


def test_a_native_start_carries_the_principal_class() raises:
    var made = native_records("reg/kbf-task")
    var job = made[0].copy()
    job.client = Optional[ClientName](client("trunk"))
    var start = _build_native(job, made[1], _trusting("trunk"))
    assert_true(Bool(start.run))
    assert_true(start.principal.value() == PrincipalClass.Trusted)


def main() raises:
    test_a_target_job_at_allow_list_in_a_container_carries_the_target_egress_class()
    test_a_target_job_at_allow_list_is_not_sent_to_a_host_that_does_not_report_the_class()
    test_a_target_job_at_open_or_none_carries_no_egress_class()
    test_a_job_of_another_class_at_allow_list_carries_no_egress_class()
    test_a_native_target_job_carries_no_egress_class()
    test_every_start_carries_the_principal_class_of_the_jobs_client()
    test_a_native_start_carries_the_principal_class()
    print("test_start_class: PASS")
