# js_contain

The container layer of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, sections 2.2 and 2.3, step J17): the
port of parts of the Rust crate `js-contain` and of the lease driver in `crates/js-agent/src/crun`.

- **The spec writer** (`spec`, `container`, `devices`, `hardening`, `seccomp_profile`): `action_config` and `host_config`
  make the OCI `Spec` of a contained or a host job, `config_text` its `config.json` bytes (the golden files of
  `crates/js-contain/tests/fixtures/` are the same in both languages). The seccomp profile is the pinned one, embedded as
  data and checked against `PROFILE_SHA256`.
- **The lease cgroup** (`cgroup`): `LeaseCgroup` over komira's `cgroup`. It books CPU weight and never writes a memory
  limit (`memory.max`, `memory.high`, `memory.swap.max`, `memory.zswap.*`).
- **The crun driver** (`crun`): `CrunDriver` over komira's `oci_runtime` argument lists and the `CrunProcess` seam.
- **The init install** (`init`): the bytes of the container init are given by the caller; the init itself stays Rust.
- **The supervisor start** (`supervise`), **the CPU ceiling** (`cpu_ceiling`) and **the report words** (`words`).

What differs from Rust: time and sleeping are injected (komira `Clock` and `Sleeper`), errors are typed structs with a
kind and a message, and where komira words an OS error its way the text reads `(errno N)` where Rust's reads
`(os error N)`. Images, networking, logs, usage, GPUs, the job file system, NUMA and memory policies are later steps.

The example below is built and run as a test with the package.

## The CPU ceiling

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_contain import cpu_max, cpu_quota_us

assert_equal(cpu_max(1500).value(), "150000 100000")
assert_equal(cpu_max(1).value(), "1000 100000")
assert_false(Bool(cpu_quota_us(0)))
```
