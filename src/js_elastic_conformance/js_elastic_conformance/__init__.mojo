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
