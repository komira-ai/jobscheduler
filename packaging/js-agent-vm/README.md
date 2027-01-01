# The VM files of js-agent's amd64 package

js-agent's amd64 package, `js-agent_<version>_amd64.deb`, carries what a Linux host's agent runs
VM leases with ([docs/design/vm-leases-linux.md](../../docs/design/vm-leases-linux.md), sections
1.4, 2.2 and 2.7): the driver helper the agent starts for each VM, Firecracker and its jailer, and
the guest image. They start nothing and change nothing on a host whose agent is not given both VM
flags:

```text
--vm-driver /usr/bin/js-vmm --vm-store /var/lib/js-vm
```

| path | what |
|---|---|
| `/usr/bin/js-vmm` | the driver helper (`crates/js-vmm`), the agent's `--vm-driver` |
| `/var/lib/js-vm/base/vmlinux`, `rootfs.ext4`, `manifest.json` | the guest image (`//images/vm-guest:blackbox`, [images/vm-guest/README.md](../../images/vm-guest/README.md)); the hello's `vm.image` is its name and the SHA-256 of its manifest |
| `/var/lib/js-vm/bin/firecracker`, `jailer` | Firecracker v1.18.0's release binaries for x86_64, unchanged |
| `/var/lib/js-vm/bin/manifest.json` | `{"firecracker": "<sha256>", "jailer": "<sha256>"}`, which the agent checks both binaries against when it starts |
| `/usr/share/js-agent/vm/SHA256SUMS` | the SHA-256 of every file of the store, which the postinst checks |
| `/usr/share/js-agent/licenses/firecracker/LICENSE`, `NOTICE`, `THIRD-PARTY` | Firecracker's licence files |

The arm64 package carries none of them: Firecracker's pinned archive and the guest image are
x86_64's. An arm64 agent given the VM flags fails the start check's first item, which names the
missing `/usr/bin/js-vmm`, and runs its containers without VMs.

The store is `/var/lib/js-vm`, one file system with the `runs/` and `jail/` directories the
helper makes there when a VM starts: the jail holds hard links to the kernel and the root disk. It
is short on purpose. The vsock socket's path in a jail must stay under 108 bytes, which leaves 58
bytes for a VM name (`crates/js-vmm/tests/payload_store.rs`).

Every file is owned by `root`. The store's files can be read by every user, which the VM user
`jsvm` needs of the kernel and the root disk; the package makes that user
(`packaging/js-agent/deb/sysusers.conf`). With the VM files the amd64 package also depends on
`e2fsprogs`, whose `mkfs.ext4` makes each run's disks, and conflicts with and replaces
`js-vm-payload`, the separate package these files shipped in before. hostkeeper installs only a
package that has a unit to run or a hook command, so it refused that package, and no host has it;
should one ever have it, dpkg removes it when js-agent's package comes, and the files it held
belong to js-agent's. A host group that still lists `js-vm-payload` keeps the version last set for
it, which its hosts refused, and the coordinator raises `failed_update` (`manifest_invalid`) for
each of them; the remedy is in
[docs/release.md](../../docs/release.md), Recovery.

## Checks

- **At install.** js-agent's postinst checks every store file against `SHA256SUMS` with
  `sha256sum` on `configure`, when the package carries the file, and a difference fails the
  install, naming the file.
- **At the agent's start.** The start check (`crates/js-agent/src/vm/check.rs`) names the first
  file it lacks: the driver, the image's manifest, kernel or root disk, the binaries' manifest,
  Firecracker or the jailer. It also checks both binaries against `bin/manifest.json`. A host that
  fails the check logs the reason and runs its containers without VMs. A missing VM file never
  ends the agent.
- **At the build.** `cargo xtask release deb --vm <dir>` reads the package it wrote back
  (`js_vm_image::payload_read::check`, `crates/js-vm-image/src/payload_read.rs`). It checks that
  the package holds every VM file above, with its mode, and no other file in the store, beside
  `SHA256SUMS` or among Firecracker's licences; that every entry is owned by root; that
  `bin/manifest.json` and the image's manifest name each file by its SHA-256 (and size); that
  `SHA256SUMS` names every store file; that the control file names `e2fsprogs` in `Depends` and
  `js-vm-payload` in `Conflicts` and `Replaces`; and that the postinst runs the store's check. A
  package that fails it fails the release.

## Building them

```sh
buck2 build //packaging/js-agent-vm:files --out <dir>    # the directory of the VM files
cargo xtask release deb --binary <js-agent> --version <X.Y.Z> --platform linux-x86_64 --vm <dir> --out <out>
```

Every input is pinned or built on the build farm: js-vmm with the release profile, Firecracker's
release archive by URL, SHA-256 and size (`BUCK`), and the guest image from its pinned inputs.
`js-vm-image payload` writes the directory (`crates/js-vm-image/src/payload.rs`). The same inputs
give the same files.

## How a release publishes them

The files can only be built on the build farm, because the guest image can only be built there,
and js-agent's package is made on a hosted runner, where the release's js-agent binary is.

- **Build.** `artifacts.yml`'s job `vm-files` calls `farm.yml` with `vm_files: true`. The farm
  runs `buck2 build //packaging/js-agent-vm:files --out <dir>` and uploads the directory as the
  artifact `js-agent-vm-files`, which is no release file. While the farm cannot be reached, the
  amd64 package is not made, `sums` does not run and nothing is published.
- **The package.** The job `deb-amd64` needs `build` and `vm-files`: it unpacks the js-agent
  binary from the release's x86_64 archive and runs `cargo xtask release deb ... --platform
  linux-x86_64 --vm vm --out dist`, which makes `js-agent_<X.Y.Z>_amd64.deb` and checks it. `build`'s
  arm64 leg makes the arm64 package as before. The package is then summed, attested, verified and
  published in the apt suites as the arm64 one is.
- **Hosts.** hostkeeper's service `js-agent` installs the package; there is no service of its own
  for the VM files.
- **Pull requests.** A pull request's farm run builds `:files` and uploads nothing. The pull
  request check of the package (`.github/workflows/js-agent-deb.yml`) has no farm files, so it
  makes the amd64 package without `--vm`: js-agent alone, as the arm64 package.
- **glibc.** buildrules links the farm's `js-vmm` for `x86_64-linux-gnu.2.34`, so the VM files need
  a host with glibc 2.34 or newer. No musl driver is built.
- **CPU.** buildrules compiles the farm's Rust for x86-64-v3, so `js-vmm`, and `kbf-guest` and
  `js-vm-overlay-init` in the guest image, need a host whose CPU has that level (AVX2, BMI1, BMI2, FMA,
  MOVBE). The js-agent program of the package comes from the release's
  cargo build and does not need it.
