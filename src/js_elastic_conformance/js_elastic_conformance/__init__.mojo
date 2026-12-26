"""`js_elastic_conformance`: the cases every `js_elastic.CapacityProvider` passes,
one per rule of the contract, generic over a `Rig` that the provider's package
writes: the rig puts the provider's cloud (a fake of it) in a named state and
hands over the provider under test.

The port of `crates/js-elastic/src/conformance.rs` and its `registered.rs`. The
module `conformance/live.rs`, which runs the cases that need no fault injection
against a real provider, is not ported in this step.

A provider that cannot launch (one whose machines register themselves) runs the
registered set instead, `run_all_registered` over a `RegisteredRig`, which
returns how many of `REGISTERED_CASE_COUNT` it ran. The cases of `run_all` do
not apply to it: they assume a `Rig` that scripts a cloud which launches, and a
catalog with offers.

A provider's package runs the suite from one test file: it implements `Rig`
over its fake cloud and calls `run_all`. A new provider package does the same;
the cases do not change. Each case is also a function of its own, so a package
can run one alone, and this package's own tests run a case against a provider
that breaks its rule to show the case fails on it.

A case raises an `Error` when the provider breaks the rule. Every message
starts with the case's name, which is what a test of the case matches. No case
reads a clock or sleeps: a rig whose provider spaces its launches in time sets
the space to nothing. A case awaits the catalog with `js_elastic.block_on`.
"""

from .cases import (
    FOREIGN_ACQUIRE,
    OTHER_SCHEDULER,
    Rig,
    a_failed_list_is_an_error_not_an_empty_list,
    accepted_means_launched_not_ready,
    acquire_is_idempotent_on_the_acquire_id,
    an_acquire_that_did_not_land_launches_once_when_retried,
    capabilities_cover_every_offer_the_catalog_returns,
    capacity_counts_what_it_supplied,
    list_returns_only_machines_tagged_by_this_scheduler,
    observe_says_absent_only_after_an_explicit_not_found,
    refused_codes_are_the_plain_constants,
    release_of_a_foreign_reference_sends_nothing,
    release_terminates_then_reads_back,
    run_all,
    unknown_never_launches_twice_and_never_frees,
    unknown_when_the_answer_did_not_land_does_not_free_a_booking,
    verify_instance_rejects_a_foreign_hello,
)
from .registered import (
    REGISTERED_CASE_COUNT,
    RegisteredRig,
    registered_acquire_is_refused_with_capacity,
    registered_capacity_counts_machines_and_adds_none,
    registered_catalog_is_empty_and_capabilities_follow_the_machines,
    registered_list_holds_every_machine_and_a_failure_is_an_error,
    registered_observe_is_absent_only_after_removal,
    registered_release_refuses_and_changes_nothing,
    registered_verify_instance_matches_only_a_bound_instance,
    run_all_registered,
)
