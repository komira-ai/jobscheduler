# =============================================================================
# test_effects_defaults.mojo: what an `Effects` implementor gets without writing
# it.
#
# New tests for crates/js-lease-server/src/scaler/effects.rs, whose trait has
# default bodies for `listed_by`, `later_offers`, `catalog_fetches`, `pass_two`
# and `events` (a world with one provider, no job tables to tell and no notices
# keeps them). The implementor here writes only the calls the trait requires, and
# aborts in each of them, so a default that called one would stop the test.
#
# Catches: a default that is not empty (a machine listed as a later provider's, a
# later provider with offers, a catalog fetch counted that never ran), a default
# that calls a required method, and an `events` that is not none (a pool would
# read a stream that has no end).
# =============================================================================

from std.os import abort
from std.testing import assert_equal, assert_false

from js_elastic import (
    AcquireId,
    Acquired,
    Demand,
    HostRef,
    Held,
    NoEvents,
    ProviderError,
    Released,
)
from js_jobs import JobStoreError
from js_registry import Busy, HostView
from js_scaler import AcquirePlan, Records
from js_scaler.fixtures import at
from js_scaler_shell.effects import Call, Checked, Effects, JobTables, SaveError
from js_scaler_shell.jobs import JobOutcome


struct _Minimal(Effects):
    """The effects of a world that has nothing: every required call aborts."""

    comptime Events = NoEvents

    def __init__(out self):
        pass

    def hosts(self) -> List[HostView]:
        abort("hosts is not what a default calls")

    def jobs(self) raises JobStoreError -> JobTables:
        abort("jobs is not what a default calls")

    def whole_host(self) -> Demand:
        abort("whole_host is not what a default calls")

    def holds_work(self, host: String) -> Bool:
        abort("holds_work is not what a default calls")

    def checks(self) -> Checked:
        abort("checks is not what a default calls")

    def list(self) raises ProviderError -> List[Held]:
        abort("list is not what a default calls")

    def unresolved(self) -> List[AcquireId]:
        abort("unresolved is not what a default calls")

    def is_gone(self, id: HostRef) -> Bool:
        abort("is_gone is not what a default calls")

    def save(self, records: Records) raises SaveError:
        abort("save is not what a default calls")

    def acquire(self, plan: AcquirePlan) -> Acquired:
        abort("acquire is not what a default calls")

    def release(self, id: HostRef) -> Released:
        abort("release is not what a default calls")

    def save_unremoved(self, hosts: List[String]) raises SaveError:
        abort("save_unremoved is not what a default calls")

    def remove(self, host: String) raises Busy:
        abort("remove is not what a default calls")

    def forget(self, host: String):
        abort("forget is not what a default calls")

    def call(self, call: Call, host: String):
        abort("call is not what a default calls")


def test_no_provider_listed_a_machine_unless_the_effects_say() raises:
    """(new) By default no machine is listed by a later provider: every machine
    the list shows is the first provider's."""
    var effects = _Minimal()
    assert_equal(len(effects.listed_by()), 0)


def test_no_later_provider_has_offers_unless_the_effects_say() raises:
    """(new) By default a later provider offers nothing, at any time."""
    var effects = _Minimal()
    assert_equal(len(effects.later_offers(at(0))), 0)
    assert_equal(len(effects.later_offers(at(86_400_000))), 0)


def test_no_catalog_fetch_is_counted_unless_the_effects_say() raises:
    """(new) By default no catalog fetch has completed, so the input's
    `catalog_refreshed` stays false."""
    var effects = _Minimal()
    assert_equal(effects.catalog_fetches(), 0)


def test_pass_two_is_ignored_unless_the_effects_say() raises:
    """(new) By default the outcomes of pass two are dropped without a call to
    anything the effects require: handing none or many does not stop the
    tick."""
    var effects = _Minimal()
    effects.pass_two(List[JobOutcome]())


def test_no_notices_are_read_unless_the_effects_say() raises:
    """(new) By default the effects have no stream of notices, so a reclaim shows
    in the list instead."""
    var effects = _Minimal()
    assert_false(Bool(effects.events()))


def main() raises:
    test_no_provider_listed_a_machine_unless_the_effects_say()
    print("test_no_provider_listed_a_machine_unless_the_effects_say: PASS")
    test_no_later_provider_has_offers_unless_the_effects_say()
    print("test_no_later_provider_has_offers_unless_the_effects_say: PASS")
    test_no_catalog_fetch_is_counted_unless_the_effects_say()
    print("test_no_catalog_fetch_is_counted_unless_the_effects_say: PASS")
    test_pass_two_is_ignored_unless_the_effects_say()
    print("test_pass_two_is_ignored_unless_the_effects_say: PASS")
    test_no_notices_are_read_unless_the_effects_say()
    print("test_no_notices_are_read_unless_the_effects_say: PASS")
