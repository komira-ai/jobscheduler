# What js-agent runs as when jobs go through the rootless crun runner

Status: **decided: option B** (the owner's ruling): js-agent stays root and runs each job's
`crun` container as a dedicated non-root job user. Option A (a non-root agent with a root helper)
is kept below as the hardening path for later. This document shows both with what the kernel does
for each duty, proven by tests that run in CI. It changes no behaviour of the podman path.

## 1. The question

Today `js-agent` is root. Podman is rootful, the agent hands each run's scratch directory to
the job's mapped ids, it reads `/proc/1/ns`, it sets the scratch quota, it reads root-only
watch directories, and it refuses to start when it is not root (`--container-subuid`:
"the agent must run as root"). The container runner of `js-contain` (`crates/js-contain/src/oci`)
is built the other way: "nothing running as root", every container made by `crun` from a
user's own account, with the job's ids mapped onto that user's subordinate ids.

When the agent launches jobs through that runner, two shapes are possible:

- **A. A non-root agent.** It runs as its own user with an explicit capability set, held
  ambient, and gets what it cannot have from a small root helper unit.
- **B. A root agent, with the jobs run as a dedicated non-root job user.** The agent keeps the
  privileges it has today; `crun` and everything that parses job-controlled data run as the job
  user, which is the account whose subordinate ids the jobs are mapped onto.

The shape changes who may do each duty below. The directory layout (section 5, duty 4) is the
same under both, and is implemented in this change.

## 2. How the claims are proven

`crates/js-agent/tests/privilege/` is an `#[ignore]`d test target. The `agent-privilege` job of
`ci.yml` builds it as the runner user and runs it under `sudo`, after mounting a loop-backed XFS
volume with `prjquota` (the volume is made by the workflow and only read by the tests; a missing
`JS_PRIV_XFS_ROOT` fails a test, never skips it).

For shape A a test starts the test binary again as uid 2000 with gid 2000, no supplementary
groups, and exactly the capabilities the test names: the bounding, permitted, effective,
inheritable and ambient sets are all that list (`harness.rs`). The child runs one probe against
the real kernel and prints what happened; the parent also reads the child's own `CapEff` and
`CapAmb` and fails the test unless they equal the requested set, so a test cannot pass because the
child silently got more. For shape B the test runs in the (root) test process.

Every test name says what it proves. Where a result below is marked **proven**, the test is named
in that row. Where it is marked **UNVERIFIED**, CI cannot show it (it needs the farm's kernel,
AppArmor policy or a systemd unit) and a named later PR or the canary host must.

## 3. Capabilities are not a small privilege here

The tests show that every capability shape A would need is, in practice, root:

| Duty | Capability A needs | What that capability allows |
|---|---|---|
| read `/proc/1/ns` | `CAP_SYS_PTRACE` | ptrace any process of the same user namespace, including root's: a compromised agent injects code into a root process and is root |
| set and read project quota | `CAP_SYS_ADMIN` | mount, namespaces, `quotactl`, and most of root |
| read root-only watch directories | `CAP_DAC_READ_SEARCH` | read any file on the host; `open_by_handle_at` reaches files outside any mount namespace |
| read the firewall, in the egress check | `CAP_NET_ADMIN` | also change it |
| set a project id on a directory the agent gave away | `CAP_FOWNER` | act as the owner of any file |

So "A with ambient capabilities" does not separate privilege: the agent that talks to the lease
server and parses its commands would hold the keys to root, with extra moving parts. A separates
anything only in its **helper** form: the agent holds no capability at all, and a root helper
does the five things above for it. The rest of the document compares B with that form of A.

## 4. Duties, option by option

"A" below means the agent with no capability and a root helper unit; "A (caps)" the agent with
the capability named. The last column names the tests.

### Duty 1. The start check that the agent sees the host (`/proc/1/ns/{pid,mnt}`)

`integrity::require_host_namespaces` reads the namespace links of pid 1 and of itself, and
pid 2's `stat` and pid 1's `cgroup`.

| | Needs | Proven by |
|---|---|---|
| B | nothing (root) | `init_ns::a_root_agent_passes_the_init_namespace_check` |
| A (caps) | exactly `CAP_SYS_PTRACE`, ambient; no other capability stands in for it (`DAC_READ_SEARCH`, `DAC_OVERRIDE`, `SYS_ADMIN`, `CHOWN`, `FOWNER` together fail) | `init_ns::a_non_root_agent_with_only_ambient_cap_sys_ptrace_passes_the_init_namespace_check`, `init_ns::no_other_capability_stands_in_for_cap_sys_ptrace_on_the_init_namespace_check` |
| A (no cap) | the unprivileged agent reads its own links but not pid 1's, and the start check refuses with "cannot tell whether the agent sees the host" | `init_ns::a_non_root_agent_without_capabilities_cannot_read_the_init_namespace_links` |

For A without a capability the helper writes the two link targets of pid 1 once at its own start
to a root-owned, world-readable file, and the agent compares them with `/proc/self/ns/*`. That
file replaces the read, not the other checks (pid 2, pid 1's control group, which need nothing).
This is design only: the code change belongs to the PR that lands the helper.

The same tests establish that the process table, mount table, user and group databases, module list,
pid 2's `stat` and pid 1's `cgroup` all read without any capability
(`init_ns::a_non_root_agent_reads_every_other_host_input_without_a_capability`). A host that
mounts `/proc` with `hidepid=2` shows an unprivileged agent only its own processes, with no
error, which would blind the process checks (they would see no stray process of another user);
nothing here tests for that, and the farm's mount options are UNVERIFIED. A start check on
`/proc`'s mount options belongs with the PR that lands A.

### Duty 2. Post-job watch directories

`SUGGESTED_WATCH_DIRS` names `/root/.ssh`, `/etc/sudoers.d` and others a non-root user cannot
enter. The code path is `ProcHost::watched` through `Integrity`.

| Property | Result | Proven by |
|---|---|---|
| An unreadable watch directory is an **error**, never an empty listing | `Permission denied` is returned | `watch::a_non_root_agent_without_a_capability_gets_an_error_for_a_root_only_watch_dir` |
| At start an unreadable directory stops the baseline: the agent does not start, naming `watch-unreadable` | yes | `watch::an_unreadable_watch_dir_stops_the_agent_from_taking_its_baseline` |
| A directory readable at the baseline and unreadable after a job is a **note** with code `watch-unreadable` (the check passes and the directory's value is taken as the baseline's: no contained job can write a watch directory, so the host is not tainted), run against the real `/proc` | yes | `watch::a_watch_dir_closed_after_the_baseline_is_noted_and_taints_nothing` |
| Under B | root lists a directory that belongs to another user with mode 0 | `watch::a_root_agent_reads_a_closed_watch_dir_of_another_user` |
| Under A (caps) | `CAP_DAC_READ_SEARCH` alone lists a root-only directory; `CAP_FOWNER` and `CAP_CHOWN` do not | `watch::cap_dac_read_search_alone_reads_a_root_only_watch_dir` |
| The real `/root` (parent of `/root/.ssh`) on the runner | closed without the capability, open with it | `watch::the_real_root_home_needs_cap_dac_read_search_for_a_non_root_agent` |

So under A a stock watch list makes the agent **refuse to start**; it is never a silent
degradation. The remedy is the capability (A caps), an ACL that gives the agent search and read on
each watched directory, or (A helper) a helper that watches the root-only directories and answers
"changed or not". One quiet gap exists in the code already, and shape A makes it reachable: a
directory the agent may **list but not search** (`r` without `x`, as a group or other ACL
grant that forgets `x`) is not an error. Its entries cannot be examined, so they are digested by name
only and a rewrite of a file in it is not seen
(`watch::a_watch_dir_the_agent_may_list_but_not_search_is_digested_by_names_only`; with
`CAP_DAC_READ_SEARCH` the same rewrite changes the digest). Any ACL route therefore grants `rx`,
and a follow-up should make a listing whose entries cannot be examined a `watch-unreadable` note.

### Duty 3. The per-run scratch quota

The quota is optional (`--scratch-quota`), and the farm does not set it: its pools book no disk
per job, and the tierstore on each node is the cache (jobscheduler-design.md, section 5.7). The
duty below applies only to an agent run with the flag, except for the job's temporary directory:
every crun agent bounds each contained job's `/tmp` and `/var/tmp` (`.tmp-<lease>` beside the run's
directory) with a project of its own, the slot's temporary id (`base + MAX_SLOTS + 1 + slot`), to
`--job-tmp-gib`, with the same calls, in the same order, as for the run's directory, and an agent
whose scratch root cannot enforce a project quota starts no run until it can.

Today the lifecycle applies an XFS project quota to the empty run directory before it is given to
the job, reads the usage when it claims a slot, and takes the limits off after the tree is removed
(`quota/mod.rs`). Measured on a loop-mounted prjquota XFS volume:

| Call | Kernel interface | A without a capability | A with `CAP_SYS_ADMIN` | B |
|---|---|---|---|---|
| set project id and inherit flag on the run directory | `FS_IOC_FSSETXATTR` | allowed to the directory's owner (the probe does it) | allowed (owner) | root |
| set the limits | `quotactl Q_XSETQLIM` | **EPERM** | allowed | root |
| read a project's usage (`claim`) | `quotactl Q_XGETQUOTA` | **EPERM** | allowed | root |
| take the limits off after the run (`clear`) | `quotactl Q_XSETQLIM` | **EPERM** | allowed | root |
| set the project id on a directory the agent does not own (already given to the job's ids) | `FS_IOC_FSSETXATTR` | EPERM | **EPERM** | root |

The last row needs `CAP_FOWNER` as well. The first row is shown by the agent's own probe, which
reads the quota state, makes a directory and sets a project id on it, and reports `project` to a
non-root agent with no capability.

Proven by `quota::a_non_root_agent_without_a_capability_cannot_set_the_limits_of_its_own_directory`,
`quota::cap_sys_admin_alone_bounds_a_directory_the_agent_owns`,
`quota::reading_the_usage_of_a_project_needs_cap_sys_admin`,
`quota::removing_the_limits_after_the_run_needs_cap_sys_admin`,
`quota::setting_the_project_of_a_directory_the_agent_does_not_own_needs_cap_fowner`, and, for B,
`quota::a_root_agent_bounds_and_clears_a_directory_that_belongs_to_the_job`. Each asserts the limits
the file system holds afterwards, read as root, so a call that returned an error but changed
something would fail it.

Consequences: the whole quota duty needs `CAP_SYS_ADMIN` at **both ends** of every run, not only
at its start, so A means a root helper that takes `(slot, limits)` and applies, reads and clears
them for directories directly below the scratch root (the helper checks that, as `XfsQuota` does);
and the ordering rule of the quota module (apply before the directory is given away) is a
requirement under A, not a nicety: after the give, the project id cannot be set without
`CAP_FOWNER`. Under B nothing changes.

### Duty 4. Directory layout

`ScratchRoot` and `FilesRoot` accept only a root with no permission for group or others
(`mode & 0o077 == 0`), and `js-contain`'s `Oci::new` accepts a scratch path only if **every**
ancestor is searchable by others (`mode & 0o001`), because `crun` makes the bind mounts as the
job's host id, which is not the agent's. Both cannot hold. The kernel's side:

- Before: below a `0700` root the job's ids cannot even `stat` a directory the agent gave them
  (`layout::below_a_private_root_the_job_ids_cannot_reach_their_own_directory`).
- After: below a `0711` root with `0711` lease directories they reach and write their own
  directory, and cannot list the root, cannot list the lease, and cannot read a `0700` directory
  of the agent's in the lease
  (`layout::below_a_searchable_root_the_job_ids_reach_their_directory_and_nothing_else`).

**The rule (implemented here as `DirLayout`).** `Private` is the podman rule, unchanged and the
default. `Searchable` accepts a root that the agent owns, whose mode has no read or write bit for
group or others and the search bit for others (`mode & 0o066 == 0 && mode & 0o001 != 0 && mode & 0o700 == 0o700`, in
practice `0711`: the owner keeps `rwx`, so a `0311` or `0611` root the agent cannot use itself is refused), and whose every ancestor is searchable by others; the agent checks that itself at
start, naming the closed directory, instead of failing at `Oci::new`. The ancestor check
(`require_reachable`) reads mode bits only, as `Oci::new`'s own `search_check` does: it sees no ACL and
no mount flag (`noexec`, `nosuid`, a read-only mount), so a path that the bits allow but an ACL or a
mount denies is found only when `crun` fails. Each run's directory
(`ScratchRoot::create`) is `0711`, the agent's, and holds the subdirectories the agent hands to the job's
ids; the job cannot list the root, so it does not learn the name of another lease, and the other
leases' contents are not visible in its mount namespace anyway. The state root keeps the private
rule (it is not bound into a job).

**Run files (the secrets).** A `Searchable` `FilesRoot` is `0711` and writes each run's directory
`0700` and its files `0400`, the agent's, so a job that has not been handed its files, and every
other user, reads nothing: it fails **closed**. `FilesRoot::hand_over(run, uid, gid)` gives the
directory and files to the job's ids and closes the directory to `0500`. The hand-over is by path:
`lchown` on each entry (which does not follow a link in the last component), then `chmod` and `lchown`
of the directory. That is safe because the root is `0711` and the run's directory is `0700` and the
agent's until the final `lchown`, so no other user can put a link or swap a component while it runs;
it is not a descriptor-relative walk and does not claim to be. After the hand-over the job owns the
directory and can plant links in it, so the removal and the sweep are the places that must not follow
them: they walk by descriptor and unlink the link itself. Proven by
`layout::run_files_are_unreadable_until_handed_over_and_then_readable_by_the_job_alone` (the job's
ids get `EACCES` before the hand-over, read the contents after, a different user gets `EACCES`
after, and nobody lists the root), and
`layout::links_planted_by_the_job_in_its_run_files_are_removed_and_never_followed` (after the
hand-over the job, as its owner, reopens the directory and plants links to a root-owned file, to a
root-owned directory with a file in it, and to `..`, one level down as well; `remove` and `sweep` as
root delete them and the targets keep their content, owner and mode). A 0700 secrets directory therefore stays 0700, and is bound from
a path the job's ids can reach.

The modes keep out other users, not another run: every crun run is handed its files as the same
job ids (the job user's first subordinate id plus the container's user), so a run that could name
another run's file would own it. What keeps one run's secret from another is that each container
is bound its own run's directory at `/run/js-files` and nothing else of the files root, the files
root lies in no mount root, and each container has a pid namespace of its own, so
`/proc/<pid>/root` reaches no other container's mounts. Proven over a real `crun` by
`crun_runtime::files::secret_of_job_a_unreadable_by_job_b` (two runs at once; the second reads its
own secret, lists only its own file, finds neither the first run's directory nor the files root by
their host paths, and the first run's secret is in nothing it printed). A per-run user is not built
(see "Residual risk").

Shape differences: B calls `hand_over` itself (it is root). A cannot give files to a subordinate
id without `CAP_CHOWN`; A hands the directory over through `js-contain`'s give helper (the same
helper container that gives the lease directories) and removes it through `Oci::remove_dir`,
because an agent that is not the owner of a `0500` directory cannot remove it. `FilesRoot::remove`
in B is unchanged (root restores the mode as it does now); under A it is expected to fail on a
handed-over directory (the agent neither owns it nor can restore its mode) and must not be used
for it. The unit test `a_handed_over_run_directory_is_removed_and_swept` covers the owner case only. The change to the removal belongs to the PR that lands the
crun runtime (P12a).

**Gate.** Nothing selects `Searchable` yet. `ScratchRoot::open` and `FilesRoot::open` mean
`Private`, exactly as before; the `Lifecycle` construction sites are untouched. The crun runtime
(P12a) and its unit (P14) choose `open_with(.., DirLayout::Searchable)` with the runtime, so a host
on podman is never opened with the wider rule. The before/after unit tests in
`tests/agent/lifecycle/layout.rs` pin both rules:
`the_default_layout_still_refuses_a_root_others_can_search`,
`the_searchable_layout_takes_0711_and_refuses_every_listable_writable_or_closed_mode`,
`a_searchable_root_below_a_directory_others_cannot_search_is_refused_by_name`,
`a_private_scratch_root_makes_each_runs_directory_0700`,
`a_searchable_scratch_root_makes_each_runs_directory_0711`,
`a_private_files_root_writes_a_job_readable_closed_directory`,
`a_searchable_files_root_keeps_the_run_closed_until_it_is_handed_over`,
`a_handed_over_run_directory_is_removed_and_swept`.

### Duty 5. Ownership of the state directory

`StateRoot::open` (and every `private_dir` root) requires a directory the **running user** owns,
with no permission for group or others.

| | Result | Proven by |
|---|---|---|
| B on today's root-owned directory | opens | `state_dir::a_root_agent_opens_a_root_owned_state_dir_and_refuses_the_agents` |
| A on that same directory | refused: "not owned by the user running the agent" | `state_dir::a_non_root_agent_refuses_the_state_dir_of_a_root_agent` |
| A after the directory is handed to its user (mode 0700 kept) | opens | `state_dir::a_non_root_agent_opens_a_state_dir_handed_to_its_user` |
| B on a directory the A-era user owns (a rollback) | refused | same test as the first row |

A is therefore a one-time migration: the unit's `StateDirectory=` (which hands the directory to the
unit's user) or a held script does the chown, and a rollback from A to B hands it back. The scratch
root, run-files root and image store are the same: owned by the agent's user, with the layout above.
The image store (`<scratch>/oci-images`) is made by the daemon user either way, and so is the
directory of its leases' pins (`<scratch>/oci-image-pins` and its `leases`, `0700`, refused if
another user could write them), which every agent sharing the store reads and locks.

### Duty 6. Egress

Today, with `--egress allow-list` or `open` on the `crun` runtime, the agent loads its own firewall
tables (`inet js_crun_egress`, `ip js_crun_egress_nat`) and reads them back (`nft -j list table`)
before every create of a wired (`allow-list` or `open`) job, refusing the job when they changed; a
`none` job is not checked. A job on the container-engine fallback gets
network none, so there is nothing to read.

- Read side: without `CAP_NET_ADMIN` a non-root user cannot read the firewall at all
  (`egress::a_non_root_agent_without_cap_net_admin_cannot_read_the_firewall`); with only
  `CAP_NET_ADMIN` it can (`egress::cap_net_admin_alone_reads_the_firewall`); root can
  (`egress::a_root_agent_reads_the_firewall`). The same capability allows rewriting the rules.
- Set-up side: **UNVERIFIED.** What the crun runner needs (a network namespace the job joins, or
  `pasta`, with a rule set the job cannot edit) is the question of the egress spike (P5). Both
  shapes need host privilege for it; A needs it in the helper.

### Duty 7. Running js-contain's `Oci` from a root daemon (option B)

js-contain was written for a non-root daemon. `root_daemon.rs` (js-contain, run under sudo in the
`agent-privilege` job) shows its `Oci` working when the daemon is root and starts every program as
a dedicated job user, with a real `crun` and `newuidmap`:
`a_root_daemon_runs_a_container_mapped_onto_the_job_users_subordinate_ids`, and the privilege drop and
the AppArmor control below. The first proves:

- the user namespace maps container ids `0..65536` onto the **job user's** subordinate range
  (`/proc/self/uid_map` inside reads `0 <first id of that range> 65536`, one line, root unmapped),
  the job is the unprivileged id 1000 with no capability (`CapEff` zero), and the files `crun`
  makes for the lease belong to the job user;
- `Oci::new` accepts a root-owned scratch root of mode `0711` and refuses a `0700` one
  (`NotSearchable`); and a root daemon without the new `OciConfig::job_user` is refused explicitly
  (`SubidError::Root`) rather than by the accident of root having no `subuid` entry. The refusal is
  made in `subids::user_ids` for uid 0 or gid 0 whatever the files hold, and `Oci::new` reaches it for
  `job_user: None` as a root process and for `Some((0, 0))`, `Some((uid, 0))` and `Some((0, gid))`.
  Unit tests: `subids::tests::root_is_refused_as_the_user_whatever_the_files_hold` (the files give root a
  range by name and by number) and `oci::tests::a_root_daemon_or_a_root_job_user_is_refused`.

**The privilege drop is production code, not a test hook.** When `OciConfig::job_user` is set and the
daemon is root, every `crun` the backend starts (the async spawner for `run`, `kill` and the helper
run, and the blocking `delete`, `state` and helper run) is started with `setgroups([])`, then
`setresgid`, then `setresuid` (real, effective and saved) in `pre_exec`, from `/`, with the environment
cleared to `PATH` (`OciConfig::id_tool_path`, where `newuidmap` is found) and `HOME=/`. `XDG_RUNTIME_DIR`
and the rest of the daemon's environment are not inherited. The caller's `scrub_env` still runs first
and a non-root daemon never drops. `every_crun_command_of_a_root_daemon_runs_as_the_job_user_with_a_clean_environment`
runs a stand-in `crun` as a root daemon and reads, from the stand-in itself (`/proc/self/status`), the
ids, groups and environment each of `kill`, `delete` and the helper run had: the job user's three ids
each, no supplementary group, `HOME` and `PATH` only; the unpack helper is one more of those helper
runs (the test also calls `Oci::unpack_layers`). The lease's keeper is not started through `Crun`, so
`Keeper::watch_as` applies the same `JobDrop` (`Oci::job_drop`) to the keeper's command line:
`the_keeper_of_a_root_daemon_runs_as_the_job_user_with_a_clean_environment` starts a recording keeper as root
with and without it and reads the ids, groups, working directory and environment the program had.

**The runtime is the configured path, never a copy.** js-contain execs exactly `OciConfig::runtime`
(default `/usr/bin/crun`) and makes no copy of it: AppArmor attaches the profile that grants the job user a
user namespace to the path, and a copy is refused it (the control below). Refusing a path that no loaded
profile covers is the agent's start check (`--crun-bin`), not js-contain's. Unit test:
`crun::tests::the_configured_runtime_path_is_what_runs_and_no_copy_is_made`.

**One cgroup hand-over: the agent runtime's.** The cgroups are handed to the job user in one place,
`CrunRuntime` (`crates/js-agent/src/crun/mod.rs`; its module docs are the authority), by descriptor
(`hand_over_no_follow`: no-follow open, `fchown`, `fchmod`; an empty file name is the directory itself). The
job user owns exactly: the agent root's `cgroup.procs`, the `helpers` cgroup the helper containers are made in
(`JOB_OWNED_FILES`), and each lease's own cgroup (`JOB_OWNED_FILES`: the directory, `cgroup.procs`,
`cgroup.threads`, `cgroup.subtree_control`). It owns nothing of `actions`. `cgroup.kill` is given to nobody:
the root agent writes the lease's `cgroup.kill` itself, and `crun` owns `ctr/cgroup.kill`. js-contain has no
second hand-over (`delegate()` chowns nothing, there is no `delegate_for_job`); the root test
(`root_daemon`) hands the same files over by hand, as its stand-in for the runtime.

**Every site of js-contain that assumes a non-root daemon:**

| Site | Assumption | Root daemon | Status |
|---|---|---|---|
| `subids::daemon_ids`, `check_daemon_user` (`getuid`) | the daemon user owns the subordinate range | read the job user's range instead: `OciConfig::job_user` (new, `user_ids`) | proven (the test) |
| `crun` and every helper command (`EnvScrub` hook, `Crun::*`) | the daemon user is the one that runs `crun` | `OciConfig::job_user` makes `Crun` drop to the job user (groups, gid, uid, then a clean environment) in `pre_exec` for every command | proven (`every_crun_command_of_a_root_daemon_...`) |
| `Oci::new` `search_check` | every ancestor of scratch is searchable by others (the container's ids are not the daemon's) | holds with a `0711` root; `0700` is refused | proven; the layout rule (`DirLayout::Searchable`) is the minimal change |
| `newuidmap`/`newgidmap` (`id_tool`) | `crun`, running as an unprivileged user, maps its ids through the setuid tools | `crun` runs as the job user, so it does exactly that | proven (the test runs them) |
| Lease directory ownership; the "give" helper container (`helper::give_job`, `Mapping::Setup`) | files the daemon user owns are given to the job's ids from a user namespace that maps both | root `chown`s the lease directories to the job user and the job-written directories to subordinate id 1000 directly; no helper container is needed. The give/clean helpers stay usable | proven for the give (the test does it); the clean (`remove_dir`) is root `unlinkat`, unchanged |
| Cgroup delegation (`delegate::delegate`, `cgroup`) | the daemon owns its delegated subtree and `crun` (the same user) moves the container into `<lease>/ctr`; the kernel needs write on the common ancestor's `cgroup.procs` | the job user needs the agent root's `cgroup.procs`, the helpers' cgroup and each lease's cgroup (`JOB_OWNED_FILES`), not `cgroup.kill`, and a root daemon sits in a leaf. A unit's `Delegate=yes` gives the subtree to the unit's `User=`, root here; `delegate()` chowns nothing, `CrunRuntime` does the hand-over (above) | proven by the stand-in tests of the agent (`opening_gives_the_job_user_only_the_cgroup_file_crun_moves_processes_with` and the lease's file set in `runs`); the container test here chowns by hand |
| Keeper (`keeper.rs`) | a process of the daemon's own binary, run as the daemon user, writes `cgroup.kill` of the lease when the daemon dies | started with `Keeper::watch_as(.., Oci::job_drop())` it runs as the job user, and then can write only a `kill` file the caller gave it; nothing in js-contain or the agent gives `cgroup.kill`, and `CrunRuntime` starts no keeper | the drop is proven (`the_keeper_of_a_root_daemon_...`); a keeper that kills a lease the agent no longer lives to kill needs its caller to hand over that one file, an open item of whoever wires it |
| Unpack and helper containers (`helper::unpack_job`, `Mapping::Setup`) | id 0 of the helper namespace is the daemon user | id 0 is the job user, because they are started through the same hook; the helpers' working directory is given to the job user by descriptor (`give_to_job_user`); the root daemon makes the stage `0700`, sets `0755` and gives it by descriptor to the helper's id (the first id of the job user's subordinate range), in a `0711` store directory, so no other account can write it | the pull is proven (`crun_root` `pull`: the published directory belongs to that id and a stranger can neither list the store nor change the image directory); the drop is proven for the helper run (`every_crun_command_of_a_root_daemon_...` calls `unpack_layers`) and for the keeper (`the_keeper_of_a_root_daemon_...`) |
| `AppArmor` user-namespace restriction | an unconfined unprivileged `crun` may not create a user namespace on newer kernels | **applies**: under B-as-built `crun` runs as the non-root job user, so the restriction hits it. See below | CI control with the restriction ON; the farm's policy is UNVERIFIED |

**AppArmor: the restriction applies to B.** On kernels with `kernel.apparmor_restrict_unprivileged_userns=1`
(Ubuntu 24.04's default, and the hosted runner's) a process that is not root and holds no
`CAP_SYS_ADMIN` gets a user namespace without capabilities unless the AppArmor profile it is confined by grants
`userns`. This contradicts the argument of the egress spike (P5/P10) that a root `crun` is exempt:
under B-as-built `crun` runs as the non-root job user, and the restriction does apply on the farm.

- An earlier revision of this change switched the restriction off in the CI job. A green
  `root_daemon` run in that state is **not** evidence for a host with the restriction on, and the job
  no longer does it: the restriction stays on for the whole job (the runner's default), and the two
  sides are asserted in `root_daemon.rs`.
- Control (a), `a_root_daemon_runs_a_container_mapped_onto_the_job_users_subordinate_ids`: the job
  user runs the distribution's `/usr/bin/crun` and the container starts. Control (b),
  `a_copy_of_crun_is_refused_the_user_namespace_while_the_distribution_path_is_not`: the same binary
  copied to another path fails with the container never run. What CI showed (kernel and profile of
  the Ubuntu 24.04 runner): the copy is unconfined, so the restriction lets it create the namespace
  but strips its capabilities in it, and `crun` stops at its first privileged step with
  `setresuid to \`0\`: Operation not permitted` (exit 1, empty container output); the test asserts that
  message. The distribution's profile on that runner is `profile crun /usr/bin/crun flags=(unconfined)`
  with `userns,`, so it covers our case and no minimal profile of ours is needed there; it first asserts the sysctl reads
  `1`, so it cannot pass on a host where the restriction is off. AppArmor attaches a profile by the
  path of the executable, not by user, which is why (a) passes where (b) fails.
- What the attribution rests on, proven and not inferred. Three further facts are checked, each by
  a test or a CI step that fails otherwise: (1) `the_distribution_crun_has_a_loaded_apparmor_profile_and_no_file_capabilities`
  reads `/sys/kernel/security/apparmor/profiles` and asserts a `crun` profile is loaded (the path
  `/usr/bin/crun` is what its attachment names; that a copy is outside it is control (b) itself); (2) the same
  test asserts `/usr/bin/crun` has no `security.capability` extended attribute (`getxattr` answers
  `ENODATA`), so file capabilities cannot be what lets the distribution path map ids and a copy not; (3) the
  counter-run `counter_run_a_copy_of_crun_starts_the_container_when_the_restriction_is_off` sets the sysctl
  to `0` in a separate CI step after the main tests, runs only the copy with the same container, which then
  starts and exits 0, and the step puts the sysctl back to `1` (checked by a following step). So with the
  sysctl on the copy fails and with it off the same copy runs: the restriction, and the profile that is
  exempt from it, are what separate (a) from (b). The counter-run is skipped by name in the main step, where
  the restriction is on.
- What js-contain execs: `OciConfig::runtime`, default `/usr/bin/crun`, an absolute path used as given
  (`Oci::new` only checks it is a file). The path the setuid `newuidmap`/`newgidmap` are looked up on is
  `OciConfig::id_tool_path`, which defaults to the daemon's own `PATH`: it is trusted as the operator's, and
  is also the `PATH` every `crun` command starts with. It must stay the distribution's path, never a copy: a copy is
  unconfined by that profile. The test asserts `JS_B_CRUN` is that path.
- The farm still needs, before P12a, either the distribution's `crun` profile (with `userns`) loaded for
  the binary it execs, or a minimal profile for the pinned `crun` path, which P14's held host set-up
  installs, or, as a last resort and a decision for the owner, relaxing the sysctl, which weakens every
  process on the node.

**Residual risk: one identity for all jobs.** Every job runs as the same host user with the same
subordinate id range. Two host uids are involved. The files `hand_over` gives away (the run directory and
its files) are owned by the **job user's own uid** (`OciConfig::job_user`), and the container's processes
run as **`sub_uid + 1000`** of the job user's range (container id 1000, the `ACTION_ID`), a different host
uid that exists in no password file. Both are the same for every job, so `hand_over` and the `0500`
mode protect a run's files from other host users, but not from another concurrent job that escapes its mount
namespace: that job has the same host uids. What bounds the damage then is the path a job would have to guess:
run ids are not random. The lease server mints them as `run-<term>-<count>` (`mint_run_id`,
`crates/js-lease-server/src/agents.rs`), a boot counter and a count that only grows, so they are guessable
and are no secret; the root's `0711` mode (no listing) and the job's mount namespace are the only things that
hide another run's name. Jobs on one host share this one user by decision, whatever their slot: they are kept apart
by their mounts (each job's mount namespace holds its own root, its mounts and its scratch, and no other job's), and
no per-job user or per-job subordinate range is built. Container ids of their own for the jobs of each slot were built
once (komira-ai/jobscheduler#1391) and removed: a job outside slot 0 could not enter a put directory of `tierstore fs`,
which only its `fs.owner` may, and a uid of its own adds nothing meaningful beside the mounts. Stronger isolation
between jobs would be virtual machines, which are not planned.

Besides these: the pulls (`js-oci`) run as the job user, not in the root process. The image store's
source in the agent and in `js-agent image-pull` is `JobFetch` (`crates/js-agent/src/image/fetch.rs`):
for each image it starts the agent's own hidden verb `__image-fetch` with the same `JobDrop`
(`Oci::job_drop`'s inputs: `OciConfig::job_user` and `id_tool_path`; its steps and environment,
`JobDrop::in_child` and `JobDrop::environment`, through the agent's one spawner,
`js_mac_session::disclaim::Program::with_steps`), hands it the request on its
standard input (the allow-list carries registry credentials, which a command line would show every
user), and gives it the blobs directory by descriptor for the fetch. The network, the registry's
answers and every digest check run in that process. The root process then takes the directory back
before it reads anything in it, opens each layer it was told of without following a link (a regular
file named `<n>.tar` or `<n>.tar.gz`, in order), gives it back to itself by descriptor, and copies the
kept config, at most the config limit, to the agent's directory of configs. What stays root is what
needs root: the stage handed to the subordinate id, the publish, the removals. Tests:
`the_fetch_of_a_root_pull_runs_as_the_job_user_with_a_clean_environment` (`pull_root`, under sudo)
reads from the fetch process itself the ids, groups, working directory and environment it was started
with, and that the root process asked the registry nothing; the unit tests of `tests/image/fetch.rs`
cover the hand-over, the checks of the names and files, and the verb.

## 5. Which later pull request takes which option

The owner chose B: take the right-hand column. The left one is the hardening path.

| PR | Under A (agent with no capability, root helper) | Under B (root agent, job-user `crun`) |
|---|---|---|
| P4 spec parameters and hardening | Same for both: the resolved bundle, caps, `noNewPrivileges`, `/tmp` options. `RLIMIT_NPROC` above the daemon's own hard limit is settable only through the unit's `LimitNPROC=` (a non-root process cannot raise its own hard limit) | Same; `RLIMIT_NPROC` set by the root parent before the uid drop, so the per-cgroup `pids.max` is the only bound |
| P7 quota ordering | Helper does `apply`/`usage`/`clear` (needs `CAP_SYS_ADMIN`, and `CAP_FOWNER` unless applied before the give); the agent passes `(slot, limits)` over a socket | In process, as today; apply before the give |
| P10 egress | Helper creates the network and checks the firewall for the agent | In process as root, once P5 picks the mechanism |
| P12a CrunRuntime core | Runs `Oci` in the agent; hand-over and removal through the helper container; no `chown` in the agent | **Taken (B).** `OciConfig::job_user` and the drop in `Crun` (done in this change); the keeper and the unpack helper still need the same drop; the agent chowns the lease directories, calls `hand_over` and `FilesRoot::remove` directly; chown of the cgroup subtree |
| P14 packaging | Two units (agent, helper), `StateDirectory=`, `Delegate=yes`, the helper's socket and policy | One unit; a job-user account with a subordinate id block; cgroup `chown`; state directory kept root-owned |
| Directory layout | The same `Searchable` layout | The same `Searchable` layout |

## 6. Decision and recommendation

**Option B**, decided. The evidence for it, and for keeping A as the later hardening:

1. **The capability route to A is not a privilege reduction.** `CAP_SYS_PTRACE`,
   `CAP_SYS_ADMIN`, `CAP_DAC_READ_SEARCH`, `CAP_NET_ADMIN` and `CAP_FOWNER` are each root in
   practice (section 3). Only the no-capability agent plus helper is a real separation.
2. **That form costs a new privileged program before the first no-preload job can run**: five
   duties behind request interfaces an unprivileged agent can send arbitrary arguments to, each
   needing its own argument policy.
3. **B is a reduction from today and is shown to work.** The agent is root today with a root
   container engine; under B nothing runs as root for a job, and `crun` and everything it runs
   (helper containers, the unpacker) run as the job user. js-contain's `Oci` runs under a root
   daemon with one config field that makes the backend drop privilege (section 4, duty 7); the quota, watch,
   init-namespace and state-directory duties need nothing new.
4. **B makes the give and the clean simpler**: root `chown`s and `unlinkat`s directly.

Open item for B (section 4, duty 7): the farm's AppArmor policy (a `crun`
profile or a sysctl decision before P12a). The keeper, the unpack helper and the pull as the job user are done (duty 7); the cgroup hand-over is
`CrunRuntime`'s; the `crun` path check is the agent's start check.

**Hardening path (A).** What A would still give is that an agent compromise (it handles the lease
server's commands) does not become root. Buy it later by moving the five duties behind helper
interfaces one at a time. To keep that open the PRs that follow put quota, egress, the
init-namespace check, watch reads and the files hand-over behind traits that the root and helper
forms both implement (`ScratchQuota` already is one). The A tests in this change fix what each
call needs; the cost to plan for is the helper, the unit pair, and a watch list that gets `rx`
ACLs or goes through the helper.

## 7. What is proven and what is not

Proven in CI (the `agent-privilege` job and the `test` job):

- Duty 1: A needs exactly `CAP_SYS_PTRACE`; nothing else stands in; B passes; every other host input
  needs no capability.
- Duty 2: unreadable watch directory is an error, a refused start, and a note after a
  job; `CAP_DAC_READ_SEARCH` suffices; the list-without-search gap is real.
- Duty 3: which quota call needs which capability, with the limits read back as root.
- Duty 4: the before/after kernel behaviour of the layout, the unit tests of both rules, and the
  fail-closed run files and hand-over.
- Duty 5: the state directory ownership in both directions.
- Duty 6 (read side): `CAP_NET_ADMIN` is the cost of reading the firewall.

- The keeper as the job user (`root_daemon`, under sudo).
- The pull's registry fetch as the job user, in a process of its own (`pull_root`, under sudo).
- Option B end to end with a real `crun`, with the AppArmor restriction on: the namespace maps onto the
  job user's subordinate range, the job is unprivileged, `Oci::new`'s search check against a `0711`
  root, and the control that a copy of `crun` is refused (duty 7). The privilege drop of every `crun`
  command, and the explicit refusal of a root job user.

**The tests, by what they do.** The `privilege` target has 28 tests plus the `child` harness entry
(not a test of its own); `root_daemon` has 6. Those that **discriminate the feature** (they fail if the
change is wrong): `layout::below_a_searchable_root_the_job_ids_reach_their_directory_and_nothing_else`,
`layout::run_files_are_unreadable_until_handed_over_and_then_readable_by_the_job_alone`,
`layout::links_planted_by_the_job_in_its_run_files_are_removed_and_never_followed`, all three of
`root_daemon`, and the unit tests named above (`DirLayout::allows`, the refusal of root, the drop's
environment, the lifecycle layout tests). Those that **characterize the kernel or existing behaviour**
(they show what each shape needs and would pass whatever this change does): `layout::below_a_private_root_...`,
every test of `init_ns`, `watch`, `quota`, `egress` and `state_dir`.

UNVERIFIED (left to the later PRs, P5/P10 and the canary host): an unpack of a real image under the
root daemon; the farm's AppArmor policy (CI shows only that the distribution's profile admits `/usr/bin/crun` on the runner); the
unit's `Delegate=` and `AmbientCapabilities=` (A); a `hidepid` process
table; the egress set-up; the `--scratch-quota` flag (the farm does not set it, so Duty 3 does not
arise there); the farm's kernel and AppArmor policy against any of the above
(hosted runners differ).

## 8. The FUSE device (`--allow-fuse-jobs`, `--allow-fuse-device`)

A kernel test of a FUSE file system must mount one. The farm's privileged-test environment gives a
contained job `/dev/fuse` and `CAP_SYS_ADMIN` when the host's operator opted in
(`docs/runbooks/fuse-jobs.md`). The job's start carries `fuse`; the agent refuses it unless it
was started with `--allow-fuse-jobs` (`fuse-jobs-not-allowed`).

**Why it is not `isolation = host`.** A host job taints the host for good, shares its network and
runs as root with every capability and no seccomp filter (`docs/runbooks/host-jobs.md`). A FUSE
test needs none of that, and a farm cannot spend a host on each. The FUSE job stays a contained
job: its network is `none`, it is not tainted, it runs in the job's namespaces, and `fuse` with
`isolation = host` is refused.

**The argument.** `CAP_SYS_ADMIN` is a capability of the container's own user namespace, not of
the host's: `crun` runs as the non-root job user, and the job's ids map to that user's subordinate
ids, so it never passes a check the kernel makes against the host's user namespace (loading a
module, most sysctls, a mount in the host's namespace). The kernel lets a user namespace's root
mount FUSE (the file system type carries `FS_USERNS_MOUNT`), and the mount is then in the job's
mount namespace and goes with it. `noNewPrivileges` stays set, so the setuid `fusermount3` is not
the route: the job mounts with `mount(2)` and an `fd=` option naming the descriptor it opened on
`/dev/fuse`. The seccomp filter is the pinned profile resolved for `CAP_SYS_ADMIN` (the file and
its hash do not change), plus `io_uring_setup`, `io_uring_enter` and `io_uring_register`, so FUSE
over io_uring is usable. The network namespace (loopback only) and the cgroup limits are the same
as for any contained job, and the masked and read-only paths are set up the same way.

**What the job gains beyond FUSE.** The capability is not limited to FUSE. Inside its own
namespaces the job can do what a user namespace's root can: mount and unmount any file system type
the kernel allows there (tmpfs, proc, overlay, FUSE); unmount or remount the masked and read-only
paths, which `crun` makes inside the job's user namespace so the kernel does not lock them (a
masked `/proc` entry is then read as the kernel's own check on the job's ids allows); change the
settings of its own network namespace; and make the calls the profile allows for `CAP_SYS_ADMIN`
alone (`bpf`, `fanotify_init`, `lookup_dcookie`, `perf_event_open`, `quotactl`, `setdomainname`,
`sethostname`), each still under the kernel's own checks and sysctls such as
`kernel.unprivileged_bpf_disabled` and `kernel.perf_event_paranoid`. So a FUSE job reaches more of
the kernel with a capability than a plain job does, and a kernel bug in that code is a way to the
host. That is why the device is offered per host, by the operator's flag, and placed only by the
`fuse-jobs` key: a host that runs code its operator does not trust is not started with
`--allow-fuse-jobs`.

**What is proven and what is not.** The unit tests show the bundle: the capability sets, the
device node and its cgroup rule, the exact set of system calls the filter allows beyond the
default, and the refusal with host isolation. UNVERIFIED in CI: that the kernel lets the job's
namespace mount FUSE and that the first request on the descriptor is `FUSE_INIT`, that
`NoNewPrivs` is set and that the job sees only `lo`. The smoke test
`a_fuse_job_mounts_fuse_in_its_own_namespace_and_reads_init` shows them on a real `crun`; it is
verified on the farm by running it on a node (hosted runners have `/dev/fuse` and run it too), and
the kernel's behaviour before 6.14 and with `fuse.enable_uring` is shown only there.

**The device alone (`--allow-fuse-device`).** A test that only needs to mount a FUSE file system,
such as a black-box test of a FUSE client, needs the device and not the capability. A start with
`fuse_device`, on an agent started with `--allow-fuse-device` (key `fuse-device`, refusal
`fuse-device-not-allowed`), gives the job the `/dev/fuse` node and its device-cgroup rule and
nothing else: its capability sets are empty and its seccomp filter is a plain job's. The job makes
a user and a mount namespace of its own with `unshare(2)`, which the plain filter allows without a
capability, opens `/dev/fuse` inside it (the kernel accepts a FUSE mount only from a descriptor
opened in the user namespace that mounts) and mounts with `fd=`. The kernel has let a user
namespace mount FUSE since 4.18, so that is the mode's kernel floor, and the agent reports the key
only on such a kernel with the device in place. The job server sends it for a job whose
`Constraints.fuse_device` is set, records it as the job's requirement of the key (so the job is
placed only on a host that reports it), and refuses it at submit for a host or native job.

The job gains a FUSE file system that only its own processes see. Any unprivileged process on a
host whose distribution ships `fusermount3` can do as much, so the kernel code the job reaches is
FUSE's own, not the wider surface `CAP_SYS_ADMIN` opens above. The device alone may therefore be
offered on a general pool's hosts, where the capability mode may not.

The mode sits beside the capability mode and does not replace it, for three reasons. `fuse` and
`fuse-jobs` are shipped names that other repositories read, and re-meaning them is a format change
that is not additive. An agent of an earlier release started with `--allow-fuse-jobs` would go on
giving the capability to a job that asked for the device alone, and the server could not tell the
two apart; a new key and a new start field keep that agent from being chosen, since it reports
neither. And the trust the two modes ask of a host differs, so an operator opts in to each with its
own flag. A start that names both is refused as invalid; `js-contain`, given both, builds the
capability mode with one device node.

The unit tests show the bundle (no capability in any set, the one device node and its rule, the
plain filter, the golden file of the configuration). UNVERIFIED in CI beyond the hosted runner:
the smoke test `a_device_only_job_mounts_fuse_in_a_namespace_of_its_own_without_a_capability`
shows the mount on a real `crun`, and a farm kernel and its AppArmor policy on user namespaces
are shown only by running it on a node.
