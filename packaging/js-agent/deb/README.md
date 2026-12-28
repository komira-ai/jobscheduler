# js-agent as a .deb (Linux)

`cargo xtask release deb` builds `js-agent_<version>_amd64.deb` and `js-agent_<version>_arm64.deb`
from the files in this directory and the release's static `js-agent` binary
(`crates/xtask/src/release/deb.rs`, which compiles these texts in). With `--vm <dir>` the amd64
package also carries the VM files, below. The release publishes them to
the apt repository at `https://packages.komira.ai/apt` (pool `pool/jobscheduler/`), and
hostkeeper installs the stable suite's package on a host as the service `js-agent`: its native apt
installer installs the package at `activate`, switches
`/var/lib/hostkeeper/packages/js-agent/current` to the version directory, and runs the agent's
update hook (`/usr/bin/js-agent update-hook`) for every update.

## What the package holds

| file | installed at | |
|---|---|---|
| `js-agent` (the release binary) | `/usr/bin/js-agent` | static, byte for byte what the release builds |
| `js-agent-crun.service` | `/usr/lib/systemd/system/js-agent-crun.service` | the agent, run with crun; the one unit hostkeeper starts, stops and enables |
| `js-agent-crun-gpu.service` | `/usr/lib/systemd/system/js-agent-crun-gpu.service` | the oneshot that writes the GPU drop-in; pulled in by the agent's unit |
| `js-agent-crun-scratch.service` | `/usr/lib/systemd/system/js-agent-crun-scratch.service` | the oneshot that makes and mounts the scratch filesystem, or takes the one there (below, "The scratch filesystem"); the agent's unit requires it and starts after it |
| `jobscheduler-slice.conf` | `/usr/lib/systemd/system/jobscheduler.slice.d/10-js-agent.conf` | the memory settings of `jobscheduler.slice`, the agent's unit's slice: `MemoryMin=512M` for the agent and no memory limit on the jobs (`docs/runbooks/crun-host-setup.md`, "Memory kept for the agent" and "Memory of the jobs together") |
| `tmpfiles.conf` | `/usr/lib/tmpfiles.d/js-agent-crun.conf` | the directories of the unit; the package's one tmpfiles.d file |
| `sysusers.conf` | `/usr/lib/sysusers.d/js-agent.conf` | the job user `jsjob` the unit names with `--job-user`, which the postinst makes (and gives its subordinate ranges), and the VM user `jsvm` that every Firecracker VM runs as (no subordinate ranges, no login) |
| `../js-agent.service` | `/usr/lib/systemd/system/js-agent.service` | the agent run through Docker or Podman, for a host that installs the package by hand; hostkeeper does not start it |
| `../tmpfiles.conf` | `/usr/share/js-agent/tmpfiles.conf` | the directories of that unit, which its `ExecStartPre` applies; outside tmpfiles.d, so boot does not read it |
| `../crun_host_setup.sh` | `/usr/share/js-agent/crun_host_setup.sh` | the host setup script, mode 0755 |
| `LICENSE` | `/usr/share/doc/js-agent/copyright` | |

With `--vm <dir>`, which is allowed for the amd64 package only, the package also holds the VM files
that `//packaging/js-agent-vm:files` builds on the build farm (`packaging/js-agent-vm/README.md`),
each at the path the host's VM flags name (`--vm-driver /usr/bin/js-vmm --vm-store /var/lib/js-vm`):

| file | installed at | mode | |
|---|---|---|---|
| the driver helper (`crates/js-vmm`) | `/usr/bin/js-vmm` | 0755 | |
| the guest image `//images/vm-guest:blackbox` | `/var/lib/js-vm/base/manifest.json`, `rootfs.ext4`, `vmlinux` | 0644 | |
| Firecracker v1.18.0 and its jailer | `/var/lib/js-vm/bin/firecracker`, `jailer` | 0755 | the release binaries, unchanged |
| the SHA-256 of those two | `/var/lib/js-vm/bin/manifest.json` | 0644 | `{"firecracker": "<sha256>", "jailer": "<sha256>"}` |
| the SHA-256 of every store file | `/usr/share/js-agent/vm/SHA256SUMS` | 0644 | the `postinst` checks it (below) |
| Firecracker's licence files | `/usr/share/js-agent/licenses/firecracker/LICENSE`, `NOTICE`, `THIRD-PARTY` | 0644 | not under `/usr/share/doc`, where Ubuntu's minimized images install only `copyright` files and changelogs |

The arm64 package carries none of them (Firecracker's pinned archive and the guest image are x86_64):
an arm64 agent given the VM flags fails the start check's driver item, which names the missing
`/usr/bin/js-vmm`, and serves containers only. The release passes `--vm` for the amd64 package, which
its job `deb-amd64` makes from the farm's directory (`docs/release.md`); the pull request check
`.github/workflows/js-agent-deb.yml` has no farm and builds the amd64 package without it, js-agent alone.
After writing a package made with `--vm`, the verb checks its VM files
(`js_vm_image::payload_read::check`): the control fields below, the `postinst` line below, every
entry root-owned, exactly these files with these modes, and each file's SHA-256 against the two
manifests and `SHA256SUMS`.

The package has one maintainer script, `postinst`, which acts at `configure` (and, for the first
two items, at the abort steps that put a configured package back):

1. `systemd-sysusers js-agent.conf` makes the job user `jsjob` (a system account with a group of
   the same name, a uid and gid from the system range, home `/nonexistent`, shell
   `/usr/sbin/nologin`) and keeps an account of that name that exists already, as one the setup
   script or an operator made. The same file makes the VM user `jsvm`, the one account every
   Firecracker VM of the host runs as through the jailer (`docs/design/vm-leases-linux.md`, 2.2),
   in the same way (a system account with its own group, home `/nonexistent`, shell
   `/usr/sbin/nologin`); it gets no subordinate range and no login.
2. It gives `jsjob` a subordinate range in each of `/etc/subuid` and `/etc/subgid` that has none.
   A file that has one is left as it is: a line naming the user (or its uid) with a first id
   above 0 and 65536 ids or more that end below 2^32, the range the agent reads, as the
   `jsjob:296608:65536` a host set up by the setup script has. The new range is
   `jsjob:<first>:65536`, the same in both files, where `<first>` is the setup script's choice:
   the first id from 200000 that starts 65536 ids overlapping no range of either file and holding
   no uid of `/etc/passwd` and no gid of `/etc/group`. When no such block ends below 2^32 the
   postinst writes nothing, warns on standard error and the install goes on; the agent's start
   check then names the missing range.
3. When `/usr/share/js-agent/vm/SHA256SUMS` exists (the amd64 package with the VM files), on
   `configure` only, it checks every store file against it, with `sha256sum --check --strict --quiet`
   run in `/var/lib/js-vm`. A difference fails the install and names the file.
4. On `configure` only, it takes over the old ordering drop-in of the agent's unit, which a held
   operator step wrote on old nodes,
   `/etc/systemd/system/js-agent-crun.service.d/20-tierstore-fs.conf`: when that path is a
   regular file holding exactly the bytes that step wrote (compared by SHA-256 with the text the
   postinst carries), the file is removed, the removal is said on standard error, and
   `systemctl daemon-reload` runs, which restarts nothing. A file there with any other text is
   left, and its SHA-256 is named on standard error; a link or a directory there is left and
   named. None of these fails the install, and neither does a reload that fails nor a host
   without `systemctl` (each is said on standard error). No other file is touched, the drop-in
   directory included, and a second install finds nothing to do. The unit's own `After=` on both
   instances takes the drop-in's place, with no `Wants=` (below, "The order on tierstore").
5. On `configure` only, on a host booted with systemd (`/run/systemd/system` exists), it runs
   `systemctl daemon-reload`, so systemd holds the slice drop-in, which sets `jobscheduler.slice`
   no memory limit, and then `systemctl set-property --runtime jobscheduler.slice MemoryMax=infinity`,
   which clears the `MemoryMax=85%` an older package's drop-in gave the running slice (it writes
   `/run/systemd/system.control/jobscheduler.slice.d/50-MemoryMax.conf`, gone at the next boot,
   when the drop-in alone applies). A call that fails, or a host without `systemctl`, is said on
   standard error and fails nothing; a limit left is gone at the next boot. A root not booted with
   systemd gets no call.

A first install through hostkeeper also makes the same accounts and ranges in the update
hook's `prepare` (`crates/js-agent/src/update_hook/step/package_setup.rs`), with the same rules:
`systemd-sysusers` on the staged package's own sysusers file
(`tree/usr/lib/sysusers.d/js-agent.conf` in the staged release, the file the package installs at
`/usr/lib/sysusers.d/js-agent.conf`), then step 2 in Rust (`step/subids.rs`), which
`crates/xtask/tests/js_agent_postinst.rs` holds to the postinst on the same hosts, byte for byte.
The postinst keeps its own copy, since a forced install runs it and no `prepare`. Where no
block is free below 2^32, `prepare` defers (`host_setup_missing`) with the postinst's warning as
its detail, where the postinst only warns. Only the `.deb`'s tree is set up this way (an
archive release carries no sysusers file). A host group's list can then install tierstore, whose first install reads
`jsjob`'s ranges, while js-agent's install still waits for tierstore's mount root (below).

Its
`Depends`, `systemd | systemd-standalone-sysusers`, is what provides `systemd-sysusers`; every
host that runs the package's units has `systemd`, so it adds nothing to install there. The amd64
package with the VM files adds `e2fsprogs` to `Depends` (`mkfs.ext4` makes each run's disks), and has
`Conflicts: js-vm-payload` and `Replaces: js-vm-payload`: it supersedes that retired package whole, so dpkg
removes one if it is installed and the overlapping store files move to `js-agent`. No host has it
(hostkeeper refused it, having no run unit or hook command to install it for). Removing
or purging the package leaves the account and its ranges. The package has no conffile and enables no unit: the
install changes nothing a running agent reads until hostkeeper restarts the unit.

## What the host provides

The agent's start check of the crun runtime (`js-agent-crun.service` exits 2 and
`journalctl -u js-agent-crun` lists each missing piece) needs more than the package carries. The
package makes the job user and its subordinate ranges; the rest is the host's, and is placed before hostkeeper starts the
unit, by `crun_host_setup.sh` (`docs/runbooks/crun-host-setup.md`), by the machine image, by
hostkeeper's prerequisites (the distribution's packages), or by hand.

A first install through hostkeeper waits for the first two rows: after making the accounts and
the ranges, its `prepare` defers (exit 75, `host_setup_missing`, no record written and no cordon,
hostkeeper orders the host again) and names the first missing piece, in this order: `crun` (at
`/usr/bin/crun`, 1.14 or newer), then `newuidmap` and `newgidmap` (`uidmap`), each as the start
check judges it for `jsjob`, then a mount root or mount provider the flags file names that the
agent's start would refuse (tierstore's mount on the farm). It installs no package itself. It does
not wait for the other rows: the cgroup delegation comes with the package's own unit, the
scratch filesystem with its oneshot where the flags file sets a scratch image (and is the host's
otherwise), and the AppArmor profile with the distribution's packages. An update does
not make the accounts or look for these programs; it still defers, before it reads or writes
anything, on a mount root or mount provider the agent's start would refuse.

| piece the check names | what the host needs | why the package does not provide it |
|---|---|---|
| `crun`, `crun version` | the distribution's `crun` package, 1.14 or newer, at `/usr/bin/crun` | not a `Depends`: hostkeeper's install must find nothing to install but the package, and the program must be the distribution's file, which its AppArmor profile attaches to |
| `newuidmap`, `newgidmap` | the `uidmap` package | not a `Depends`, as for `crun` |
| (the scratch oneshot) `mkfs.xfs` | the `xfsprogs` package, where the flags file sets a scratch image that is not there yet: the oneshot fails naming `/usr/sbin/mkfs.xfs` without it | not a `Depends`, as for `crun`; a host that sets no image, or whose image exists, does not run it |
| `apparmor profile` | where `kernel.apparmor_restrict_unprivileged_userns` is 1, the distribution's profile for `/usr/bin/crun` loaded (`apparmor`) | the profile is the distribution's |
| `scratch root`, `path permissions` | the scratch filesystem mounted at `/var/lib/js-agent/scratch` (the unit starts only on a mount point there), XFS with project quotas (`prjquota`): each job's `/tmp` and `/var/tmp` is a directory there bounded by a project quota (`--job-tmp-gib`), and an agent whose scratch filesystem has no `prjquota` starts no job (each start is refused `quota-unavailable`, and the finding `quota-unhealthy` says why) | the package's oneshot makes and mounts it when the flags file sets a scratch image, and takes the host's own mount when it sets a scratch device (below, "The scratch filesystem"); a host whose flags set neither provides the mount itself, as before |
| `cgroup v2 delegation` | cgroup v2 and systemd 254 or newer | the unit asks for it (`Delegate=yes`, `DelegateSubgroup=supervisor`) |

The directories are the package's tmpfiles file's, applied at boot: `/etc/js-agent` and the
state root 0700, `/var/lib/js-agent`, the scratch mount and its `runs` directory 0711. It is the
package's one file in a tmpfiles.d directory, so no other line of the package names these paths
(systemd-tmpfiles applies the first line it reads for a path and ignores the rest). The engine
unit's file (`/usr/share/js-agent/tmpfiles.conf`, mode 0700 for the same paths) is applied only by
that unit's `ExecStartPre`, so starting `js-agent.service` on a crun host closes the directories
again and the crun unit then refuses to start. The unit runs no tmpfiles
step: the agent makes its state root (mode 0700) and its scratch root (mode 0711) itself at each
start when they are missing, the leaf only (a missing parent is a miss its start check reports),
and never changes one that exists.

The unit's `ExecStopPost=` runs `js-agent crun-start-refused --result ${SERVICE_RESULT}` after
every stop. On systemd 258 or newer a start with runs left in the unit's cgroup is refused (result
`resources`: the first process is placed in the unit's own cgroup, which the runs' controllers
forbid), and only then does the step end those runs, supervisors first and then the lease cgroups,
so that the restart (`Restart=always`) places the agent. On any other result, and on systemd 257 or
older, it does nothing.

`js-agent-crun.service` is `packaging/js-agent/js-agent-crun.service`, the unit of the setup script
(`crun_host_setup.sh`), with two differences of substance: the server and pool are not in the unit
but read from a flags file, and the unit passes `--health-listen 127.0.0.1:7311`, the route
hostkeeper probes as the package's `healthUrl` (below). The setup script, its unit and its machine
image stay for hosts that are not on hostkeeper yet. `crates/xtask/tests/js_agent_deb_units.rs`
pins the units against the farm unit and the hook's params.

The unit is in `/usr/lib/systemd/system`, so an operator's override is a drop-in in
`/etc/systemd/system/js-agent-crun.service.d` (`systemctl edit js-agent-crun`), and the GPU oneshot
reads that directory for the `ExecStart=` it extends (`--dropin-dir`).

## The order on tierstore

On a farm node the flags file's mount roots are in tierstore's FUSE mount (`--mount-root
put=/run/tierstore/fs/put`, `--mount-root-ro trees=/run/tierstore/fs/trees`), and the agent's
start check exits 2 when a root is not an existing directory (`--mount-root put: not an existing
directory`). So the unit starts after both instances of tierstore's update hook,
`After=tierstore@a.service tierstore@b.service`. The order holds the agent's start job while a
start job of either instance is queued: at boot, where both instances are enabled (tierstore's
template `tierstore@.service` has `WantedBy=multi-user.target`), multi-user.target starts both
instances and the agent in one transaction, so the agent starts once each instance has finished
starting. A start of the agent at another time is held only by an instance that is starting then. A start of
tierstore's unit is finished at the `READY=1` its process sends once the mount is served only when
the unit is `Type=notify`; a `Type=simple` unit's start is finished when its process runs, before the
mount, and the agent's first start can then still find no root and wait for `Restart=always`.

The unit names the instances in no other line. `Wants=` would pull the idle instance in at every
start of the agent (a restart by `Restart=always` among them), and a start of the idle instance is,
to tierstore, the start of a hand-over: tierstore's template has no start condition, and either
instance may be started at any time and takes the sockets and the mount of the one that serves
(its header in tierstore's `packaging/hostkeeper/units/tierstore@.service`; the old drop-in's
"only the one whose marker exists starts" was of the template before it). `Requires=`, `BindsTo=` and `PartOf=` would stop the agent,
and drain its jobs, when an instance stops at the end of a hand-over. `RequiresMountsFor=/run/tierstore/fs`
would wait for nothing: systemd knows a mount that a process makes only once it is there, as a mount
with no unit file, and makes no unit wait for such a mount. On a host without tierstore the two names
are of no unit and order nothing. `crates/js-agent/tests/crun_supervisor/tierstore_order.rs` applies
the order in real systemd, against a stand-in tierstore template that reports its start finished once
it has made the root.

## The scratch filesystem

`js-agent-crun-scratch.service` is a oneshot (`RemainAfterExit=yes`) that runs
`js-agent crun-scratch` as root. `js-agent-crun.service` has `Requires=` and `After=` on it, so it
runs before the agent at every boot, and at the first start of the agent's unit after an install,
whatever installed the package (hostkeeper or a forced install). A restart of the agent's unit
does not run it again. It mounts the scratch itself (`mount -t xfs -o loop,prjquota`); the package
carries no mount unit, since a mount unit is a static file that cannot name the image path a host's
setting names.

Its setting is the host's agent flags, `/etc/js-agent/flags`, which the group's config package
places, read as the agent reads them (the agent takes the flags and does nothing with them; with
`--no-jobs` it refuses them, as every flag of a runtime):

| flags | the scratch |
|---|---|
| `--scratch-image <path>` and `--scratch-image-gib <n>` | an image file of `<n>` GiB: made (sparse, `mkfs.xfs`) when no file is at `<path>`, and mounted `loop,prjquota` at `/var/lib/js-agent/scratch` |
| `--scratch-device <path>` | the host's own partition, which it mounts at `/var/lib/js-agent/scratch` itself (its fstab, such as a network install's extra partition with `prjquota` in its options): never mounted or formatted |
| neither | nothing is done; the agent's unit starts only on a mount at `/var/lib/js-agent/scratch` (the old nodes and the machine image) |

`--scratch-image` needs `--scratch-image-gib` and the size needs the image; neither goes with
`--scratch-device`; each path is absolute and plain, and the size is from 1. The config hook parses
the flags file the package places as the agent does, so its `cutover` ends `bad_config`, with
nothing restarted, for a flags file with an image and no size.

At every start, with an image setting, in this order:

1. A hand-made scratch is taken over. When the scratch is mounted from
   `/var/lib/js-agent-scratch-q.img` (the unit's `--hand-image`, the image of a build server's
   hand-made scratch), or the hand mount unit `/etc/systemd/system/var-lib-js\x2dagent-scratch.mount`
   holds the known text for that image, the image is renamed to the configured path (the loop
   device keeps it open under its new name, so a rename that fails leaves everything as it was),
   the hand unit and its link in `local-fs.target.wants` are removed and `systemctl daemon-reload`
   run, and the scratch is unmounted; rule 3 then mounts the configured image. It fails, with
   nothing changed, when the hand unit holds other bytes (naming the file and its SHA-256), when a
   file is at the configured path already, or when the hand image is not the setting's size or not
   a regular file. While the agent's unit still holds processes (runs left after a crash), the
   scratch is not unmounted: the mount is taken as it is, and a later start, with no process
   there, unmounts it and mounts the configured image.
2. A mount at `/var/lib/js-agent/scratch` that is XFS with `prjquota` is taken as it is. An XFS
   mount without `prjquota`, or a mount that is not XFS, fails the unit: nothing is mounted again
   under jobs that may run on it. A hand mount unit that holds the known text for the configured
   image (an old node's) is then removed with its link, and systemd reloaded; the mount stays. One
   that holds other bytes is left, and its SHA-256 named.
3. With nothing mounted, the image is made when no file is at its path: a sparse file of the size
   at `<path>.new`, formatted with `/usr/sbin/mkfs.xfs -q` (xfsprogs, which the host must
   have: the package does not depend on it, and the unit fails naming the program when it is
   missing and an image must be made), then renamed into place. A `mkfs.xfs` that fails removes
   the `<path>.new` that start made. An existing image of another size fails the unit, and so does
   a `<path>.new` found at the start of a run (a start that stopped part way), which is left. The image is
   mounted `loop,prjquota`, the mount point made (0711) when it is missing, and the mount the
   kernel then shows must be XFS with `prjquota`. A hand unit of other bytes at the mount point
   fails the unit here, since nothing is mounted beside a unit it does not know.

No file that was there before the start is resized, formatted again or deleted; only a hand unit
that holds a known text, and its link, are removed. The known text, for an image `<path>`, is the unit that
`crun_host_setup.sh` leaves when it adds `prjquota` to a scratch mount unit's `Options=loop`
(`js_agent::crun_scratch::HAND_UNIT`; `crates/xtask/tests/crun_host_setup.rs` holds the script's
output to it):

```ini
[Unit]
Description=js-agent scratch

[Mount]
What=<path>
Where=/var/lib/js-agent/scratch
Type=xfs
Options=loop,prjquota

[Install]
WantedBy=local-fs.target
```

With `--scratch-device`, the mount at `/var/lib/js-agent/scratch` must be of that device (links
followed) and XFS with `prjquota`, or the unit fails. Each thing found or done is one line on
standard output (`journalctl -u js-agent-crun-scratch`), and a failure is one line on standard
error; the agent's unit then does not start.

A machine image (`docs/runbooks/machine-images.md`) has its own scratch mount unit,
`/etc/systemd/system/var-lib-js\x2dagent-scratch.mount` mounting `/var/lib/js-agent-scratch.xfs`,
and no scratch setting. The package installs no unit of that name, so nothing overrides another,
and with no setting the oneshot changes nothing: the image's unit is never removed and never fails
the oneshot. Where the setup script installed its crun unit, at
`/etc/systemd/system/js-agent-crun.service`, that unit overrides the package's and does not require
the oneshot.

## What the operator places

A package is public and the same on every host, so it can place neither a secret nor a host's
own settings. The flags file is the operator's (or the machine image's), root's, in
`/etc/js-agent`, which the package's tmpfiles file makes mode 0700:

| file | holds | mode |
|---|---|---|
| `/etc/js-agent/flags` | the host's own agent flags, one per line (below) | root-owned, not writable by group or others |

The flags file is read by `js-agent --flags-file /etc/js-agent/flags`, which the unit passes, and
by the update hook. One argument word per line; empty lines and lines that start with `#` are
skipped:

```
--server=https://js.example.com:8443
--pool=farm
--host-id=node-5
--host-cert=/var/lib/hostkeeper/identity/host.crt
--host-key=/var/lib/hostkeeper/identity/host.key
--ca-cert=/etc/js-agent/ca.pem
```

`--server`, `--pool`, `--host-cert` and `--host-key` are required; the others are optional. The
paths of the two certificate flags above are the ones hostkeeper keeps on a host it manages. A
unit or flags file written for an earlier release may still carry `--token-file` or
`--instance-file`: the agent accepts them, warns once for each and never reads the files. The agent refuses a flags file
that is not a regular file owned by root (or the user running the agent), is writable by group or
others, or holds a line that is not a flag.

A host that belongs to a host group does not name its id here: a host-group config package puts
`--host-id-from-facts=/var/lib/hostkeeper/facts.json` in the flags file in place of `--host-id`
(the two together are refused). The agent registers under the `host_id` of that file, which
hostkeeper's daemon writes; the update hook reads the same file, so it finds the host under the
same id. The facts file must be a regular file owned by root (or the user running the agent),
not writable by group or others, at most 64 KiB, JSON with `"schema":1` and a `host_id` the hello
accepts; a file that is missing or refused stops the agent (it never falls back to the machine
id).

After the package setup above, the first install of a host defers (the hook reports `join_token_missing`, a reason name kept
from the time a host joined with a token, and hostkeeper retries) until the host has its
certificate and key, which are its only identity. hostkeeper keeps them at fixed paths
(`/var/lib/hostkeeper/identity/host.crt` and `host.key`), renews both in place before the
certificate expires, and the host group's config package names them in `/etc/js-agent/flags`
with `--host-cert PATH` and `--host-key PATH` (both are required). The key is mode 0640, owned by
root, in a group that the agent's account belongs to; after following links it must be a regular
file owned by root or by the user running the agent, with no access for others and not writable
by its group (0600, 0400, 0640 and 0440 pass). The hook goes on when the certificate file is
there and the key passes that rule, and the agent presents the certificate to the lease server
(which needs `--agent-client-ca`) and sends no bearer. Otherwise the install defers and the detail
names the file; a flags file that names neither flag, or cannot be read, defers it too. Place the
files first, then let hostkeeper install `js-agent`.

## The hook manifest

hostkeeper's native entries carry the manifest in the order that sets the desired version, not in
the package: `cargo xtask release desired` writes it into the `targets` that
`.github/workflows/hostkeeper-desired.yml` hands to hostkeeper. Its shape, for each platform:

```
"manifest": {
  "package": "js-agent",
  "hook": {
    "command": ["/usr/bin/js-agent", "update-hook"],
    "drain": "drain",
    "resume": "resume",
    "timeoutSecs": {"prepare": "3900", "cutover": "4320", "verify": "615", "rollback": "8220", "cleanup": "120"},
    "verifyDeadlineSecs": "9000",
    "cleanupRetries": 3
  },
  "run": ["js-agent-crun.service"],
  "healthUrl": "http://127.0.0.1:7311/healthz",
  "params": { ... },
  "minHostkeeper": "0.1.225",
  "installerBounds": {"stageSecs": "600", "activateSecs": "300", "removeSecs": "300"}
}
```

- `healthUrl` is the route the agent answers on at the address of `--health-listen` in the unit
  (a test holds the two equal). hostkeeper probes it once per round over plain HTTP to the
  loopback and reports the service unhealthy unless it answers `2xx`, which holds a rollout's bake.
  `GET /healthz` answers `200` and `placeable` while the agent holds a welcome of the lease server
  and neither the agent (its marker) nor the lease server (the `host_taint` of its last reply)
  holds a taint on the host, and `503` and `not placeable: <reason>` otherwise; `journalctl -u
  js-agent-crun` has one `health:` line for each change. The same route answers `GET /version`
  with `200` and two lines, `version <agent version>` and `started <unix seconds>` (`started
  unknown` when the host's clock gave no time), whatever the verdict: `curl
  http://127.0.0.1:7311/version` on the host says which version of the agent program runs. The
  route has no authentication, so the agent refuses an address that is not a loopback one. The
  Mac package's entry has no `healthUrl`, and the Mac agent has no listener: it is started
  without the flag, so it has no `/version` either (its start line and `js host list` say the
  version).
- `hook.command` is the program of every step. hostkeeper runs the update steps (prepare,
  cutover, verify, rollback, cleanup) as `/usr/bin/js-agent update-hook <step> [<dir>] --params
  <file>`.
- `hook.drain` and `hook.resume` name the two maintenance steps, run as `/usr/bin/js-agent
  update-hook drain|resume --params <file>` around a hostkeeper run that needs the host quiet.
  `drain` writes the hold file in the agent's state root, cordons the host and returns once it is
  idle; it has no bound unless the run gives a deadline, past which it puts the host back and
  exits 75 (`drain_deadline`). The hold lapses six hours after `drain` last wrote it (its
  `expires_unix` line), so a run that never reaches `resume` gives the host back by itself.
  `resume` restarts the agent when the host's facts changed, removes
  the hold file and lifts the cordon; without a `drain` before it, it changes nothing. A
  hostkeeper coordinator older than komira-ai/hostkeeper#468 refuses a manifest with these fields,
  so that hostkeeper release is deployed first.
- The bounds: `prepare` 3900 s (the step waits for the agent's running jobs to be cordoned and
  drained, up to 3600 s, plus a margin), `cutover` 4320 s (the stop of the agent, a drain of up to
  3600 s and 120 s to stop jobs, the wait for the unit's cgroup to empty, and the start), `verify`
  615 s (the new agent runs and is registered), `rollback` 8220 s (the stop and start back to the
  previous release), `cleanup` 120 s. `verifyDeadlineSecs` is at least verify plus rollback
  (615 + 8220), so a failed verify can still be rolled back. Each bound is mirrored in `params`
  for the hook. They cover the drain, which an update still makes on a host that cannot hand its
  jobs over. One that can (a running agent whose `js-agent --version` prints `stops: drain
  handover`, the unit unchanged or changed only in keys the new agent takes up at its start, and
  with an `--egress` in the flags file `egress-handover` on the
  `stops:` line of both the running and the staged agent, and with `--vm-driver` in it `vm-stop` on
  the running agent's or no VM job running) is neither cordoned nor drained:
  `prepare` returns at once, and `cutover` writes the handover file in the state root and stops
  the unit, which takes seconds, the agent leaving its jobs running, and under an `--egress`
  ceiling their network wiring and their records in the state root's `egress` directory, for the
  new agent to adopt. A VM job is never adopted: with `--vm-driver` in the flags file the agent
  stops its VM jobs at the hand-over (`killed`, `host-stop`: the server runs them again) and
  no other job
  (docs/runbooks/crun-host-setup.md, "Agent updates while jobs run"). `rollback` hands them back
  the same way. The hand-over is in place when both agents list `in-place` on the `stops:` line:
  `cutover` writes the handover file, sends the agent SIGHUP (`systemctl kill --kill-whom=main`)
  and waits until the new process has taken the file, and the unit is not stopped, so systemd
  starts nothing. Otherwise, on systemd 258 or newer, or when its version cannot be read, the
  update drains instead of handing over, because the start after a stop is refused while runs are
  left. A unit that changes only in `LimitNOFILE=`, `MemoryMin=`, `MemoryLow=`, `MemoryHigh=` or
  `MemoryMax=`, or in `ExecStart=` only by `--supervisor-memory-min` and its value, is handed over by the stop and
  start, never in place, with no wait for the unit's cgroup to empty; any other unit change drains
  (the hook's `Drain::UnitChanges`) whatever the agents list, as the first update after the unit
  lost its `ExecStartPre=` and gained its `ExecStopPost=` did (docs/runbooks/crun-host-setup.md,
  "Agent updates while jobs run", says which keys and why).
- There is no `uninstall` bound: hostkeeper refuses an uninstall order for this package.
- `params` is what the hook reads, as the `--params` file hostkeeper writes: the unit it
  restarts (`js-agent-crun.service`), its state directory, hostkeeper's `current` link, the flags
  file, the agent's state root and runtime (`crun`), the cordon and drain bounds
  and the step bounds above. The keys are `js_agent::update_hook::params::KEYS`;
  the tests of `cargo xtask release desired` check that the manifest carries exactly those.

The hook reads the release directory hostkeeper passes it. A package installed by apt keeps its
files below `tree/` in that directory (`tree/usr/bin/js-agent`,
`tree/usr/lib/systemd/system/js-agent-crun.service`), and the hook reads that layout; a directory
without `tree/` is an archive release of the earlier format (`bin/js-agent`, `units/<unit>`),
which the first update of a host that ran one still compares the units with.

## Config packages: `js-agent config-hook`

A host group's flags file and certificate come in a config package, `js-agent-config-<group>`,
which installs `/etc/js-agent/flags` and the `ca.pem` the flags name and runs no service of its
own. The agent reads its flags once, at its start, so the package's hook hands the new files
over by running the agent's program again: in place when the agent the unit runs can (below), so
that the unit is not stopped, the running jobs are adopted and the host stays in service; else by
restarting the unit, which drains the host. When every file the package places is as it was before
the update (a package re-versioned with the same files), it restarts nothing. Its manifest names

```
"hook": {
  "command": ["/usr/bin/js-agent", "config-hook"],
  "timeoutSecs": {"prepare": "60", "cutover": "420", "verify": "300", "rollback": "420", "cleanup": "60", "uninstall": "60"}
}
```

and hostkeeper runs `/usr/bin/js-agent config-hook <step> [<dir>] --params <file>`, with the same
exit statuses, last line and lock as the update hook above. The installer has put the new files in
place before `cutover`. For an update it puts the previous version's back before `rollback`; a first
install has no previous version, so the installer has replaced whatever was at the package's paths
(a flags file placed by hand) and removes the package only after `rollback`. The hook therefore keeps
those files itself (the kept copy, below) and puts them back in `rollback`.

- `prepare` reads and checks the params, keeps the kept copy, and deletes the record an earlier
  update left when its `cleanup` did not run, so the update it begins restarts the agent again. A
  path it cannot keep (a directory where the package places a file, a file it cannot read) ends it
  `keep_failed` (class environment) before the installer replaces anything. A copy it finds from
  an earlier update that neither verified nor rolled back is kept as it is and marked as that
  update's (`kept/earlier`), so `cutover` never compares the files in place with it.
- `cutover` checks that the flags file now in place parses as the agent's flags and names a host
  id (a facts file read included). If it does not, the step ends `bad_config` (reversible) with
  nothing restarted, and hostkeeper rolls the files back. When every path of this update's kept
  copy holds what was kept (a file with the same bytes, mode, owner and group, a link with the same
  target, nothing where nothing was), the package placed the files that were already there: a
  config package re-versioned with the same files. The step then restarts nothing, records that
  the files are unchanged and succeeds, without asking the lease server. A copy it cannot compare
  counts as a change. Otherwise it notes the session the lease
  server shows for the host (none when the server does not know the host or shows it in no
  session); a server that cannot be reached or refuses the question defers the step
  (`lease_unreachable`, retried after 60 s) before anything is restarted. Then it hands the files
  over in place when the agent the unit runs can take them so. The hook reads the agent off the
  unit's main process (`systemctl show --property=MainPID`): the program it runs
  (`/proc/<pid>/exe`) must list `handover` and `in-place` on the `stops:` line of its
  `--version`, the program its command line names (the one that runs again) `in-place`, both
  `egress-handover` when the flags set an `--egress` ceiling, and the program it runs
  `vm-handover` when the flags turn the VM backend on (`--vm-driver`); and its command line
  (`/proc/<pid>/cmdline`), its flags file read as it is now, must run the jobs on crun (neither
  `--no-jobs` nor `--allow-container-engine`) with `--state-root` the `state_root` of the params.
  In place, the hook writes the handover file in the state root and sends the agent SIGHUP
  (`systemctl kill --kill-whom=main`), as an update of the agent's own package
  does, but without asking for the VM jobs to be stopped: the agent
  takes no new job, waits until no start, stop or post-job check is under way (seconds) and no
  VM job runs, and runs its command line again in the same process, which reads the new flags
  file, adopts every running job and removes the handover file; the step waits for that. A VM
  job is never adopted (the program run again destroys a VM it finds), so the agent waits for
  each to end, by itself or at its wall limit, however long that takes, and its result reaches
  the server as any result does: a config change never ends a VM job. The unit is not stopped,
  and the host is out of service only while the agent waits for its VM jobs. A signal
  `systemctl` refuses while the unit is active, or a request not taken within what is left of
  the bound after the start wait, fails the step (`stop_failed`, class environment) with the
  request left, and a rerun signals again; when the agent's flags turn the VM backend on, a
  request not taken within the bound defers the step instead (`stop_failed`, retried after
  60 s), since the agent may be waiting for a long VM job. A unit that is not active meanwhile
  is started and waited for. Otherwise the hook stops the unit,
  waits for it to be down, starts it and waits for it to be active, and the detail of the success
  says why it was not in place. That restart is not preceded by a cordon or a drain: the stop
  drains as any stop of the agent does. A run after the hand-over was recorded does not hand
  over again, and a rerun keeps the way the first run chose. The stopping agent leaves its
  process id in its state root (`handover-process`) and the started one says hello as that
  process, so the lease server takes that hello at once instead of refusing it `host-live` until
  the old session's grace has run out: the host stays `live` through the restart, as through a
  hand-over in place.
- `verify` waits until the unit is active and the lease server shows the host `live` in a session
  other than the noted one: `no_hello` when none comes in `verify_timeout_secs` less 15 s,
  `lease_unreachable` (class environment) when the server could not be asked, `start_failed` when
  the unit is down. When `cutover` found the files unchanged there is no restart to wait for: it
  waits until the unit is active and the lease server shows the host `live` in any session, the
  agent that runs on the files in place, which a healthy agent passes at the first look. It fails
  `agent_down` at once when the unit is down and `agent_not_live` when the server does not show
  the host `live` within the same bound, both class environment, and `lease_unreachable` as above.
  Once it has seen the hello (or the agent that runs) it removes the kept copy; a copy it cannot
  remove is told in its detail and left for `cleanup`.
- `rollback` first puts the kept files back: each path that holds other than what was there before
  the update is written back, bytes, mode, owner and group; one that already holds it (an update's
  previous version, which the installer put back) is not written; one where nothing was is left to
  the installer. Its detail says which were put back, which were already as before and where
  nothing was. A copy it cannot put back fails it (`restore_failed`, class environment) before the
  unit is touched. Then it hands those files over as `cutover` does, in place when the agent can
  take them so and else by restarting the unit; before such a restart it removes a handover file
  a `cutover` in place left, so that the stop drains (`stop_failed`, class environment, when it
  cannot). When the flags file names the host's certificate and key it also waits up to 60 s for
  the agent's hello, and tells in its detail when none came: a missing hello never fails a
  rollback. A `cutover` that restarted nothing leaves the unit alone.
- `cleanup` deletes the kept copy, if `verify` left one, and the hook's record once `verify`
  succeeded (`not_verified`, reversible, before).
- `uninstall` does nothing to the service: the files go with the package, and the agent keeps
  running on what it read.

`params` is a flat table of exactly these keys (the updater's `updater.*` keys are ignored, any
other key is refused, except the retired `token_file`, which a manifest issued before hosts were
identified by their certificate alone still carries and which is ignored; paths are absolute and
plain):

```
unit = "js-agent-crun.service"
flags_file = "/etc/js-agent/flags"
state_root = "/var/lib/js-agent/state"
state_dir = "/var/lib/js-agent-config"
cutover_timeout_secs = 420
verify_timeout_secs = 300
rollback_timeout_secs = 420
```

`state_dir` is the hook's lock and record, root's, mode 0700 (the hook makes it). Of the updater's
keys the hook reads `updater.previous_version`, which is absent on a first install.

The kept copy is `kept/` in `state_dir`: `kept/index.json` says what was at each path (a regular
file's mode, owner and group, a link's target, owner and group, or nothing) and `kept/<n>` holds the
bytes of the file of the entry at position `n` of its `entries` (counted from 0, links and paths
where nothing was included). The paths are every file and link below `tree/` of the staged release
directory `prepare` is given, at the same path below `/`, and the flags file. An empty file
`kept/earlier` marks a copy `prepare` kept as it was from an earlier update that did not finish;
`cutover` compares the files in place only with a copy without it. The copy is written
as `kept.making` and renamed to `kept` when whole, and is removed the same way. It is removed after
a `verify` that succeeded (or by `cleanup`), and at the end of a `rollback`, except a first install's
whose copy holds a file or link: hostkeeper removes a first install's package after its hook's
`rollback`, and that removal (`dpkg --purge`, or the receipt's files on a Mac) deletes every file the
package placed, the one just put back among them. The agent keeps running on the files put back, and
the copy stays in `kept/`, as the rollback's detail says, for an operator to copy back
(`cp -p /var/lib/js-agent-config/kept/<n> <path>`, where `<path>` is the `path` of the entry at
position `n`) or for the
next install's `prepare`. A `prepare` that finds a copy keeps it as it is unless the record beside
it says `verify` succeeded: the copy is then of an update that neither took nor rolled back, whose
files may be the ones in place. The bounds must
exceed what the steps wait for: `cutover` 180 s (the wait for the start and a margin) plus the
wait for the agent to stop (or to take the request of a hand-over in place), which is what is
left of it, so 420 s allows 240 s; `verify` 15 s; `rollback` 240 s plus its wait for the stop (or
the request), so 420 s allows 180 s. The hook refuses shorter
values (`bad_params`). The agent's own stop takes up to 120 s to stop its jobs.

## Moving a host from the setup script's unit

hostkeeper's installer does not replace a file of the host's, so remove the setup script's copy of
`/etc/systemd/system/js-agent-crun.service`, of `/etc/systemd/system/js-agent-crun-gpu.service` and
of `/etc/tmpfiles.d/js-agent-crun.conf` first (they would override the package's units), and any
`/etc/systemd/system/js-agent-crun.service.d` override that sets `ExecStart=`. Move `--server` and `--pool` into `/etc/js-agent/flags`, then let hostkeeper install
`js-agent`. The setup script's `/opt/js-agent` release layout is not used by the package.
