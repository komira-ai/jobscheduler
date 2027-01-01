# js_agent_crun

The crun runtime of the host agent, in Mojo: the port of `crates/js-agent/src/crun` (step J17 of
`docs/design/mojo-jobscheduler.md`). The package holds:

- the sidecar ledger (`Ledger`, `Entry`): one small JSON file for each lease in a private directory of the scratch
  directory, written before the lease is made, rewritten once its supervisor answered and removed after the lease is gone;
- the name and labels of a lease;
- `CrunRuntime`, which makes, starts, reads, stops and removes a lease over `js_contain`, and implements `js_agent_core`'s
  `Runtime`. When it opens it runs the start-up pass (`Adopter`): the runs of an earlier process of the agent that still
  stand (or ended with an exit record while no agent ran) are held, so `poll`, `list_labelled` and `remove` see them, and
  the rest of the agent's leases are removed; `swept()` is what the pass did.

What the runtime asks of the host is behind seams: `Processes` (the supervisors), `LeaseContainers` (the containers `crun`
keeps), `WallClock`, and js_contain's `CrunProcess` and `Chown`. Each has the system's implementation, and the tests give
fakes, so they need no root and no live process; `integration/` holds the one test that runs over a real host.

Images (the image must be in the store already), networking (a lease has its loopback only; a run that records a wired
network is removed at start, and host ports of an adopted run are marked lost), logs, usage, GPUs and the job file system
are later steps. The examples below are built and run as tests with the package.

A lease's name is `js-`, the tag of the agent (16 hex digits of the host id's digest) and the run id:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_crun import NAME_PREFIX, agent_tag, container_name

var name = container_name("host-1", "run-7")
assert_true(name.startswith(NAME_PREFIX))
assert_equal(name, String(NAME_PREFIX) + agent_tag("host-1") + "-run-7")
```
