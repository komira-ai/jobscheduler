# Shared sidecar fixtures of the crun ledger

The sidecar of a lease (`<scratch>/oci-labels/<lease name>.json`) is the form a Rust agent and a
Mojo agent each read and each write, so an agent started after the other finds the leases of the
one before it. These files are that form, byte for byte. Two tests agree on them:

- Rust: `src/crun/ledger_fixture_tests.rs` builds the entries with the Rust ledger and asserts
  that the bytes it writes are the bytes of `rust-starting.json`, `rust-running.json` and
  `v1.json`, and that it reads every file here as the entry it is (`mojo-running.json`
  included, which it also writes again as the same bytes).
- Mojo: `src/js_agent_crun/tests/test_ledger_fixtures.mojo` does the same with the Mojo ledger
  (the bytes of `mojo-running.json`, and a read of every file as the entry the Rust test made).
- Adoption, both ways: `src/js_agent_crun/tests/test_adopt_fixtures.mojo` stages the files in a
  scratch ledger (`@ROOT@` replaced by the scratch root), makes the lease directory, cgroup
  directory and exit record each names, and runs the Mojo start-up pass over them: the Rust
  agent's `rust-running.json` is adopted, `rust-starting.json`, `v1.json` and `torn.json` are
  removed with the reasons the Rust agent gives, and `mojo-running.json` is adopted too. The
  Rust test `the_rust_agent_adopts_a_lease_the_mojo_agent_wrote`
  (`tests/crun_stand_in/mojo_ledger.rs`) stages `mojo-running.json` the same way and opens a
  Rust runtime over it, which adopts it.

Each file is one line: compact JSON, no trailing newline. The agent of every file is `agent-a`,
whose tag is `9c3f6a8a5ba885b0`, so a lease of run `<run>` is named `js-9c3f6a8a5ba885b0-<run>`.

| file | made by | what it is |
|---|---|---|
| `rust-starting.json` | the Rust ledger | version 2, state `starting`, run `r2`: the sidecar written before the lease is made |
| `rust-running.json` | the Rust ledger | version 2, state `running`, run `r1`, every member set (a disk, two GPUs) |
| `mojo-running.json` | the Mojo ledger | version 2, state `running`, run `m1`, with no disk (`disk_bytes` left out), no GPU (`gpus` written as `[]`), a 40-bit memory, the largest pid, and a label whose value needs the escapes of JSON (a quote, a backslash, a tab, an accent, a control character) |
| `v1.json` | the Rust ledger | version 1, as an agent from before the form gained its version 2 members wrote it: none of them |
| `torn.json` | a host's stop | the first half of the bytes of a version 2 sidecar of run `t1`: a file whose name reached the disk and whose body did not |

`rust-running.json` and `mojo-running.json` are consistent with what a restarted agent checks
before it takes a run over: the labels say what the members say (run, lease id, agent, wall-time
limit, CPU, memory, disk, GPUs, slot), the lease directory is `.lease-<lease name>` beside the
run's scratch directory (`<root>/runs/<run>`), the cgroup is `<actions>/<lease name>` under a
directory named `actions`, and the exit record is `<lease directory>/exit.json`.

## The `@ROOT@` placeholder

Every absolute path inside a sidecar (`lease_dir`, `cgroup`, `scratch`, `exit_record`) starts with
the literal text `@ROOT@`. The writing tests build their entries with that literal in the paths and
compare the bytes as they are. A test that reads a file replaces every `@ROOT@` in its text by the
root of its own scratch directory (an absolute path of plain characters) before it puts the text in
a ledger, and expects the entry with the same replacement made. No file is read at a fixed path.

## Changing a file

A change of a fixture is a change of the form (rule B8): only a new optional member, and the
previous release must read what the new one writes and the new one what the previous one wrote. Each
test above names the file it covers; both languages change in the same pull request.
