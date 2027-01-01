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

The ledger keeps one sidecar for each lease: written before the lease is made, read back, and forgotten once the lease
is gone.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.os.path import realpath
from std.tempfile import mkdtemp
from js_agent_crun import Entry, Ledger, ReadKind, container_name
from js_agent_crun.paths import removed
from js_types import TextMap

var scratch = realpath(mkdtemp())
var ledger = Ledger.open(scratch, "host-1")
var name = container_name("host-1", "run-7")
ledger.record(Entry.new("host-1", "run-7", name, TextMap()))
var read = ledger.read(name).value().copy()
assert_true(read.kind == ReadKind.MINE)
assert_equal(read.entry.value().run_id, "run-7")
ledger.forget(name)
assert_false(Bool(ledger.read(name)))
_ = removed(scratch)
```

`CrunRuntime` is opened with `CrunRuntime.open` over a `CrunSettings` (the scratch directory, the cgroup layout, the
daemon's ids and the `CrunDriver`) and the seams above. The fakes of `js_agent_crun.crun_fake` open one over plain
directories, with no root and no `crun`: a run is made and started, runs until its exit record is written, and is removed.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_agent_crun.crun_fake import CrunWorld, Node, end_run
from js_agent_crun.make import parse_u64
from js_supervise import SupervisorId
from libc.path_calls import readlink

var me = SupervisorId.of(UInt32(parse_u64(readlink("/proc/self")).value())).value()
var node = Node()
var world = CrunWorld(me)
var runtime = node.runtime(world)
world.delete_clears(node.cgroup_dir("r1"))
var id = runtime.create_and_start(node.spec("r1"))
assert_true(runtime.poll(id).is_running())
end_run(node.lease_dir("r1"), 3)
var status = runtime.poll(id)
assert_true(status.is_exited())
assert_equal(status.exit.code, Int32(3))
runtime.remove(id)
assert_true(runtime.poll(id).is_gone())
node.finish()
```
