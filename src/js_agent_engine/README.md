# js_agent_engine

The host agent's container-engine runtime, in Mojo: the port of `crates/js-agent/src/cli_runtime` (step J21 of
`docs/design/mojo-jobscheduler.md`). `CliRuntime` is a `Runtime` of `js_agent_core` over the `docker` or `podman`
command line.

The runtime starts the program of `--container-bin` through komira's `CommandRunner`, by its absolute path and with an
environment of its own (the pinned `PATH`, and `DOCKER_HOST` and `CONTAINER_HOST` when `--container-host` is given).
Every job runs in a container with no network, a read-only root, no capability, a pinned seccomp profile, the limits it
booked and the user of its slot, in a user namespace mapped onto the subordinate range of `--container-subuid`. After
`create` the runtime reads the mounts back from the engine and compares them with the resolved ones, and after `start`
it requires that the container's process is in the agent's own `/proc`; a failed step removes the container again.

| Module | What it holds |
| --- | --- |
| `runtime` | `CliRuntime`: open, start, poll, stop, stop of several containers, remove, list, logs, control group. |
| `settings` | `Settings` and `Flags`: the checked container flags, and the user of every slot. |
| `engine`, `names`, `parse` | The engine found by `--version`, `CliError`, container names and ids, and the readers of `inspect`. |
| `engine_args`, `logs` | The argv of `create`: limits, mounts, hardening, labels, user and the bounded log. |
| `mounts` | The readers of the JSON `inspect` and `info` print. |
| `subid` | The subordinate id range of a user, and its host-wide claim. |
| `seccomp`, `seccomp_profile` | The pinned seccomp profile and the file it is kept in. |
| `host` | `HostView`: the agent's `/proc` and `chown`, and `SystemHost`. |
| `fake`, `world` | The engine and the machine in memory, for tests. |

Not ported: the job's environment and run files (a `RunSpec` of `js_agent_core` carries neither), the native body, the
crun runtime, `system_runner` and paths that are not UTF-8.

The runtime is built over a `CommandRunner`, so the package's scripted engine (`js_agent_engine.fake`) stands for the
`docker` command in a test. The example starts a run, polls it, reads the `create` the engine was called with, and
removes the container again.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_engine.fake import docker, open_docker, spec

var world = docker()
var rt = open_docker(world)
var id = rt.create_and_start(spec("r1"))
assert_true(rt.poll(id).is_running())

# The engine was asked to create the container of run `r1`, named after the agent and the run.
var create = world.calls_of("create")[0].copy()
assert_equal(create[0], "create")
assert_true(len(world.ids()) == 1)
assert_true(("--name") in create)

rt.remove(id)
assert_equal(String(" ").join(world.calls_of("rm")[0]), "rm --force --volumes -- " + id.id)
assert_equal(len(world.ids()), 0)
```
