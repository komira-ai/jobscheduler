# js_job_conformance

The job-service conformance suite, in Mojo (`docs/design/mojo-jobscheduler.md`, step J28): the port of the suite of
`crates/js-conformance/src/jobs` (the 15 scenarios of `Scenario::ALL`, same order, same assertions, same texts), run
against the Mojo job service of `js_job_service`. It is a test package: nothing builds on it.

A scenario is a function over a `JobHarness` (`js_job_conformance.scenarios`, `scenarios_retry`) that makes every
observation and raises `<ScenarioName>: <note>; <note>...` when any did not hold. A harness gives the scenarios a
client (`call`, by path with the request's bytes) and the hooks that do what no client can: `step` (the scheduler
placing a job, the agent starting and ending it, a host lost, a start failed, a callback delivered), `advance` (the
service's clock), `sweep` (the retention sweep). `ServiceHarness` is the port of `Real` of
`crates/js-lease-server/src/job_api/conformance_tests.rs`; `Flawed[D]` is the same harness with one hook broken, which
shows the scenarios can fail.

| Module | What it holds |
|---|---|
| `js_job_conformance.harness` | `JobHarness`, `Step`, the specs the scenarios submit |
| `js_job_conformance.client` | `Notes`, and the calls a scenario makes |
| `js_job_conformance.scenarios`, `scenarios_retry` | the 15 scenarios |
| `js_job_conformance.suite` | `scenario_names`, `run_all`, `Report` |
| `js_job_conformance.service_harness` | `ServiceHarness` |
| `js_job_conformance.flawed` | `Flawed[D]` |

The example below is built and run as a test with the package.

## The scenarios

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_job_conformance.suite import SCENARIO_COUNT, scenario_names

var names = scenario_names()
assert_equal(len(names), SCENARIO_COUNT)
assert_equal(names[0], "SubmitIsIdempotent")
assert_equal(names[14], "CallbackOnceAfterRetries")
```
