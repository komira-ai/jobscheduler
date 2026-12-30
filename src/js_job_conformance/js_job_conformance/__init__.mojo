"""`js_job_conformance`: the job-service conformance suite, in Mojo
(docs/design/mojo-jobscheduler.md, step J28): the port of the suite of
crates/js-conformance/src/jobs, run against the Mojo job service.

The modules: `harness` (`JobHarness`, `Step`, the spec builders), `client` (the
calls a scenario makes and `Notes`, the observations that did not hold),
`scenarios` and `scenarios_retry` (the 15 scenarios, one function each),
`suite` (`scenario_names`, `run_all`, `Report`), `service_harness`
(`ServiceHarness`, the real service on a fake store with the hooks of
job_api/conformance_tests.rs) and `flawed` (harnesses that each break one rule,
which show the scenarios can fail). Import from the modules."""
