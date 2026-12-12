# The VM payload package

`js-vm-payload_<version>_amd64.deb` holds what a Linux host's js-agent runs VM leases with
([docs/design/vm-leases-linux.md](../../docs/design/vm-leases-linux.md), sections 1.4, 2.2 and
2.7): the driver helper the agent starts for each VM, Firecracker and its jailer, and the guest
image. It starts nothing and changes nothing on a host whose agent is not given both VM flags:

```text
--vm-driver /usr/bin/js-vmm --vm-store /var/lib/js-vm
```

| path | what |
|---|---|
| `/usr/bin/js-vmm` | the driver helper (`crates/js-vmm`), the agent's `--vm-driver` |
| `/var/lib/js-vm/base/vmlinux`, `rootfs.ext4`, `manifest.json` | the guest image (`//images/vm-guest:blackbox`, [images/vm-guest/README.md](../../images/vm-guest/README.md)); the hello's `vm.image` is its name and the SHA-256 of its manifest |
| `/var/lib/js-vm/bin/firecracker`, `jailer` | Firecracker v1.18.0's release binaries for x86_64, unchanged |
| `/var/lib/js-vm/bin/manifest.json` | `{"firecracker": "<sha256>", "jailer": "<sha256>"}`, which the agent checks both binaries against when it starts |
| `/usr/share/js-vm-payload/SHA256SUMS` | the SHA-256 of every file of the store, which the postinst checks |
| `/usr/share/doc/js-vm-payload/copyright`, `firecracker/LICENSE`, `NOTICE`, `THIRD-PARTY` | the licences |

The store is `/var/lib/js-vm`, one file system with the `runs/` and `jail/` directories the
helper makes there when a VM starts: the jail holds hard links to the kernel and the root disk. It
is short on purpose. The vsock socket's path in a jail must stay under 108 bytes, which leaves 58
bytes for a VM name (`crates/js-vmm/tests/payload_store.rs`).

Every file is owned by `root`. The store's files can be read by every user, which the VM user
`jsvm` needs of the kernel and the root disk. The js-agent package makes that user
(`packaging/js-agent/deb/sysusers.conf`), so this package installs none. It depends on `e2fsprogs`
alone, whose `mkfs.ext4` makes each run's disks.

## Its planned retirement

This package is what hosts run today, and nothing below changes until the steps named here land. The design
([docs/design/vm-leases-linux.md](../../docs/design/vm-leases-linux.md), sections 1.7 and 2.13, steps I5 and I10)
retires it. A VM job then names an OCI image and the agent builds the root disk from it, so the guest image's root
disk, nearly all of this package's size, leaves the package. What is left (`js-vmm`, Firecracker, the jailer, the
guest kernel and the guest agent) ships in js-agent's own amd64 package under `/usr/lib/js-agent/vm/`. The hosts move
off this package once their agent flags stop naming `/usr/bin/js-vmm`. The release then stops building and
publishing it, its hostkeeper service `js-vm-payload` is dropped, and this directory is removed.

## Checks

- **At install.** The postinst checks every store file against `SHA256SUMS` with `sha256sum` on
  `configure`, and a difference fails the install, naming the file.
- **At the agent's start.** The start check (`crates/js-agent/src/vm/check.rs`) names the first
  file it lacks: the driver, the image's manifest, kernel or root disk, the binaries' manifest,
  Firecracker or the jailer. It also checks both binaries against `bin/manifest.json`. A host that
  fails the check logs the reason and runs its containers without VMs. A missing payload file
  never ends the agent, so a host whose flags are on before the package is installed does not
  restart in a loop.
- **At the build.** `//packaging/js-vm-payload:test` (`js-vm-image payload-check`, built with the package by `:release`) reads the built
  package back. It checks that the package holds exactly the files above, with their modes and
  owned by root; that `bin/manifest.json` and the image's manifest name each file by its SHA-256
  (and size); that `SHA256SUMS` names every store file; and that the control file and postinst
  are the package's. The farm lane (farm.yml) builds `:release` on every pull request.

## Building it

```sh
buck2 build //packaging/js-vm-payload:deb --show-output                            # version 0.0.0
buck2 build //packaging/js-vm-payload:deb -c js_vm_payload.version=1.2.3 --show-output
buck2 build //packaging/js-vm-payload:test                                         # its test
buck2 build //packaging/js-vm-payload:release --show-output                        # the package and its test
```

Every input is pinned or built on the build farm: js-vmm with the release profile, Firecracker's
release archive by URL, SHA-256 and size (`BUCK`), and the guest image from its pinned inputs.
`js-vm-image payload` writes the package
(`crates/js-vm-image/src/payload.rs`). The same inputs give the same bytes: every member and
entry is dated 2026-09-01 and owned by root, in path order. The package's version comes from the
caller, `-c js_vm_payload.version=<X.Y.Z>`, and is 0.0.0 without it.

## How a release publishes it

The package can only be built on the build farm, because the guest image can only be built there.
`//packaging/js-vm-payload:release` builds the package and its test: its default output is the
`.deb` and its other output is the `:test` marker, so a build of it fails when the test fails.

- **Build.** `artifacts.yml`'s job `vm-payload` calls `farm.yml` with the release's version. The
  farm runs `buck2 build //packaging/js-vm-payload:release -c js_vm_payload.version=<X.Y.Z> --out
  <file>` and uploads `js-vm-payload_<X.Y.Z>_amd64.deb` as the artifact `dist-js-vm-payload`. The
  package is amd64 only. While the farm cannot be reached, `sums` does not run and nothing is
  published.
- **Sums and attestation.** `sums` lists the package in `SHA256SUMS`, `attest` attests it and keeps
  its bundle as `js-vm-payload_<X.Y.Z>_amd64.deb.sigstore.json`, and `verify` checks it from the
  bundle. The farm job signs nothing.
- **Apt.** release.yml's apt jobs check the package against `SHA256SUMS` and its bundle, publish it
  into the suite `testing` and then, with js-agent's packages, into `stable`. `check-apt` still
  installs `js-agent` alone.
- **Hosts.** hostkeeper-desired.yml's job `set-desired-vm-payload` sets the version of the
  hostkeeper service `js-vm-payload` for the host group `all-in-one`, only while the repository
  variable `JS_VM_PAYLOAD_SETS_DESIRED` is `true` ([docs/release.md](../../docs/release.md),
  "Deploying through hostkeeper"). Until then no host is ordered the package.
- **Pull requests.** A pull request's farm run builds `:release` and never uploads or publishes it.
- **glibc.** buildrules links the farm's `js-vmm` for `x86_64-linux-gnu.2.34`, so the package needs
  a host with glibc 2.34 or newer. No musl driver is built.
