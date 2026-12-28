# js_elastic_conformance

The test package of the provider contract's conformance suite, in Mojo (`docs/design/mojo-jobscheduler.md`): the
port of the conformance module of the Rust crate `js-elastic` (`crates/js-elastic/src/conformance.rs` and
`conformance/registered.rs`), over the package `js_elastic`. The module `conformance/live.rs`, which runs cases
against a real provider, is not ported in this step.

A provider's package implements `Rig` over its fake cloud, which puts the cloud in a named state and hands over the
provider under test, and calls `run_all`: the 14 cases of the contract, in order. A case raises an `Error` whose text
starts with the case's name when the provider breaks its rule. A provider that cannot launch, whose machines
register themselves, implements `RegisteredRig` instead and calls `run_all_registered`, which runs the 7 registered
cases and returns how many ran, so that a test can assert that none was skipped.

Every case is also a function of its own, so a package can run one alone. No case reads a clock or sleeps.

The example below is built and run as a test with the package.

## The names the suite fixes

The other scheduler's machine that `Rig.foreign_machine_exists` makes is launched by `OTHER_SCHEDULER` for
`FOREIGN_ACQUIRE`; the registered set has `REGISTERED_CASE_COUNT` cases.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_elastic_conformance import OTHER_SCHEDULER, REGISTERED_CASE_COUNT

assert_equal(REGISTERED_CASE_COUNT, 7)
assert_equal(String(OTHER_SCHEDULER), "another-scheduler")
```
