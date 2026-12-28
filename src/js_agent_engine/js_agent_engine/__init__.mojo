"""`js_agent_engine`: the host agent's container-engine runtime, in Mojo (docs/design/mojo-jobscheduler.md, step J21).

`runtime.CliRuntime` is a `Runtime` of `js_agent_core` over the `docker` or `podman` command line. The rest is what it is
made of: `settings` (the checked container flags), `engine`, `names` and `parse` (the engine found, `CliError`, container
names and ids, the readers of `inspect`), `engine_args` and `logs` (the argv of `create`), `mounts` (the readers of the
JSON the engine prints), `subid` (the subordinate id range and its claim), `seccomp` and `seccomp_profile` (the pinned
profile), `host` (the agent's `/proc` and `chown`), and `fake` and `world` (the engine and the machine in memory, for
tests). Consumers import directly, as in `from js_agent_engine.runtime import CliRuntime`.
"""
