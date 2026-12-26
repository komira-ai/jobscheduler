# A Linux job's open files

Status: Built. A Linux job's `RLIMIT_NOFILE` is the agent's own hard limit, and the crun units set the agent's limit to
1,048,576 (`LimitNOFILE=1048576`).

This page says what open-file limit a job on a Linux host starts with, where that number comes from, and what bounds all of
a job's open files together once the limit is high. [mac-runtime.md](mac-runtime.md) section 4a says the same for a Mac,
where the answer is different.

Labels:
- **READ**: read in the code on main or in the kernel's or systemd's sources, with the file.
- **MEASURED**: read on the farm, with the figure.
- **INFERRED**: reasoned, not run.

## 1. What a job gets

- **Before.** Every job container got `RLIMIT_NOFILE` 65,536, soft and hard, from the constant
  `ContainerLimits::DEFAULT` of `js-contain` (MEASURED on every Linux build server). The agent's own unit set no
  `LimitNOFILE=`, so the agent ran at systemd's default for a service, 1024 soft and 524,288 hard (READ: systemd's
  NEWS for v240). A new server got whatever its operating system gave.
- **Now.** A job's processes start with `RLIMIT_NOFILE`, soft and hard, equal to the agent's own hard limit, read with
  `getrlimit` when the job's bundle is written (READ: `crates/js-contain/src/oci/lease.rs`, `write_config`). The default
  of `ContainerLimits` is `NOFILE_HIGH`, the kernel's largest `fs.nr_open`, and `ContainerLimits::within_nofile` cuts it
  to the agent's hard limit, as `within_nproc` does for `RLIMIT_NPROC`. A caller that sets a lower limit keeps it.
- **The agent's limit comes from its package.** Both crun units, the `.deb`'s
  (`packaging/js-agent/deb/js-agent-crun.service`) and the setup script's (`packaging/js-agent/js-agent-crun.service`),
  set `LimitNOFILE=1048576`, so every host of the host group gets it from the package, a new one included.

Why the agent's hard limit, and why 1,048,576:
- **The most a job can be given.** The agent is root, but it runs the `crun` of every contained job as the job user. Raising a hard limit
  takes `CAP_SYS_RESOURCE` in the initial user namespace, so the job user's `crun` can give a job no more than the hard
  limit it inherited from the agent; a container that asked for more would fail in `crun`'s `setrlimit` (READ:
  `kernel/sys.c`, `do_prlimit`).
- **The kernel's own ceiling.** The kernel refuses an open-file hard limit above `fs.nr_open` (READ: `kernel/sys.c`), so
  the agent's hard limit is never above it, and "no limit" is never an open-file hard limit. `NOFILE_HIGH` is
  `sysctl_nr_open_max`, 2,147,483,584 on a 64-bit machine (READ: `fs/file.c`): the cut always lands on the agent's limit.
- **The lowest `fs.nr_open` of the hosts.** `fs.nr_open` is 2,147,483,584 on the newer build servers and 1,048,576 (the
  kernel's default, 1024 * 1024) on the older storage nodes (MEASURED). One value in the package must be one every host
  can give, so the units set the lowest.
- **Soft equal to hard,** as before (65,536 both). A program that uses `select()` cannot use a descriptor of 1024 or
  more whatever its limit; that was already so at 65,536.

A host job (`isolation = host`) is different only in who runs `crun`: the daemon, as root, which could raise the limit.
It gets the same limit all the same, because its bundle is written by the same step, which cuts it to the agent's hard
limit.

## 2. What bounds a job's open files together

The limit is per process. A job can open files in many processes at once: up to its lease's `pids.max` (the run's own, else the
agent's default of 32,768) times 1,048,576, which is no bound at all. Linux has no count of open files per user or per cgroup, and its
system-wide table, `fs.file-max`, is effectively unlimited on every Linux host (MEASURED; systemd sets it to `LONG_MAX`
at boot, READ: `src/core/main.c`), so unlike a Mac's `kern.maxfiles` there is no table for the jobs to fill.

What an open file uses is kernel memory, and on cgroup v2 that memory is charged to the job (READ):
- each `struct file` comes from the `filp` cache, made with `SLAB_ACCOUNT` (`fs/file_table.c`, `files_init`);
- a process's descriptor table is allocated with `GFP_KERNEL_ACCOUNT` (`fs/file.c`, `alloc_fdtable`), and its
  `files_struct` from a cache made with `SLAB_ACCOUNT` (`kernel/fork.c`);
- the cgroup v2 memory controller tracks kernel data structures with the rest of a cgroup's memory, and
  `memory.current` counts the cgroup and its descendants (`Documentation/admin-guide/cgroup-v2.rst`). Kernel memory
  accounting is on unless the kernel is booted with `cgroup.memory=nokmem`
  (`Documentation/admin-guide/kernel-parameters.txt`); the hosts' boot lines were not read for it.

A file costs a few hundred bytes of the `filp` cache and 8 bytes of descriptor table, so one process at the full
1,048,576 holds about a quarter of a GiB (INFERRED). That memory is in the lease cgroup's `memory.current` and
`memory.peak`, so:
- it is in the run's peak memory the agent reports (`peak_memory_bytes`, read from the lease's `memory.peak`, READ:
  `crates/js-agent/src/crun/spec.rs`) and in its memory series, so its class learns it and the next placement of the
  class books it, as any other memory of the job;
- it counts against `jobscheduler.slice`, whose `MemoryMax=85%` the kernel enforces on all the jobs together, so the
  jobs' open files cannot take the memory the rest of the host keeps.

**Is a job bounded by its memory booking?** No, and no other memory of a job is either: the booking is not a limit. A
lease has no `memory.max` or `memory.high` (rule B14, `LeasePolicy::TrackedMemory`); a job above its booking runs on,
and its class books more next time ([memory-over-time.md](memory-over-time.md)). Open files are memory of the job like
the rest: booked by what its class used, and held, with every job of the host, by the slice. When the slice is full,
the kernel's OOM killer picks the task with the most RSS, swap and page tables, weighed by its `oom_score_adj` (READ:
`mm/oom_kill.c`, `oom_badness`),
which counts no kernel memory, and ends that task's whole job (`memory.oom.group`). So a job whose memory is mostly open
files is not the one the kernel picks first; another job is ended until the memory frees (INFERRED). The same is true of
any kernel memory a job holds, and it is the slice's backstop, not a per-job bound.

**Why no share of a host limit, as on a Mac.** A Mac's agent books each job a share of half of `kern.maxfiles`, and
stops a job past it, because a Mac has one table of open files for the whole system: once it is full, every `open` on
the Mac fails, the agent's and the system's included, and the memory of those files is no job's. A Linux host has
neither problem: its table has no practical size, so a share of it would bound nothing, and the resource many open files
use up is memory, which is already the job's and bounded by the slice. A share of some other number would be a cap of
our choosing, not a host's real limit. So the Linux agent books no open files, and a Linux host reports none of the
`js_caps::HostOpenFiles` capabilities.

## 3. How the agent's limit takes effect

systemd sets `LimitNOFILE=` on the agent's process when it starts it, and a process keeps its limits across `execve`
(READ: `getrlimit(2)`). So every start of the unit gives the agent the package's limit: a stop and start, a restart
after a crash (`Restart=always`), a boot, and a forced install followed by a restart, with no step of the update hook.
- **The update that brings it.** The update hook compares the staged unit with the installed one, and never hands the
  jobs over in place when they differ: the program it would run again in place keeps its old process, limits included
  (`crates/js-agent/src/update_hook/step/prepare.rs`). `LimitNOFILE=` is one of the keys a start takes up with the
  jobs left running (`START_KEYS`, `crates/js-agent/src/update_hook/unit_files.rs`): systemd sets it on the new agent's
  process, and the runs left in the unit's cgroup keep the limits they started with. So that update hands the jobs over
  by stop and start on systemd older than 258, and drains on a newer one, as for `MemoryMin=`.
- **Later updates in place** keep the limit: the agent runs its program again in the same process, which keeps it.
- **Jobs running across the update** keep the 65,536 they started with until they end; the jobs the new agent starts get
  its hard limit.

## 4. Tests

- `js-contain`, `oci::rlimit_tests`: with a stand-in for `getrlimit`, a job's bundle holds the agent's hard limit
  (`a_job_starts_with_the_agents_hard_open_file_limit`), the kernel's largest `fs.nr_open` for an agent with no limit
  (`an_agent_with_no_open_file_limit_gives_the_kernels_largest`), a lower limit the caller set
  (`a_lower_open_file_limit_the_caller_sets_is_kept`), and the process limit cut by the same reading
  (`the_process_limit_is_cut_to_the_agents_hard_limit`).
- `js-contain`, `oci::parity_tests`: `the_open_file_limit_is_the_daemons_hard_limit`,
  `the_default_open_file_limit_is_the_kernels_largest_nr_open`, `the_ceilings_are_the_daemons_hard_limits`.
- `js-contain`, `crun_root` (real `crun` as root, run by `cargo xtask crun-tests --job-user`):
  `the_job_starts_with_the_daemons_hard_open_file_limit`.
- `xtask`, `js_agent_deb_units`: `both_units_give_the_agent_the_lowest_nr_open_as_its_open_file_limit`.
- `js-agent`, `update_hook::steps_unit_keys`: the cases `open-file-limit`, `open-file-limit-value`,
  `open-file-limit-and-memory` and `process-limit` of
  `each_unit_change_hands_over_only_when_every_key_is_one_a_start_takes_up`.
