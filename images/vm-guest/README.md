# The Linux VM guest image

The image a VM lease on a Linux host boots (docs/design/vm-leases-linux.md, section 2.7). It is
built on the build farm and is one directory:

| file | what |
|---|---|
| `vmlinux` | Linux 6.18.62, configured from Firecracker's published x86_64 guest config for 6.18 with `fragment.config` over it |
| `rootfs.ext4` | the root file system: the Ubuntu 24.04 minimal cloud image's root (systemd 255) with crun, `kbf-guest` and its unit, and `js-vm-overlay-init` |
| `manifest.json` | both files by SHA-256 and size, and the image's name |

The image's digest is the SHA-256 of `manifest.json`, and its reference is
`blackbox@sha256:<digest>`.

```sh
buck2 build //images/vm-guest:blackbox --show-output             # the image directory
buck2 build //images/vm-guest:blackbox[reference] --show-output  # its reference
buck2 build //images/vm-guest:test                               # its test; farm.yml builds it
```

Every input is pinned by URL, SHA-256 and size: the kernel's source tarball, Firecracker's config at
a commit, the base root, and the Ubuntu 24.04 packages in `debs.bzl` (the kernel's toolchain,
e2fsprogs, and crun with the library it needs). Every action is a command of `js-vm-image`
(`crates/js-vm-image`); `defs.bzl` writes the command lines.

## The kernel

The toolchain is gcc 13 and binutils from the Ubuntu packages, unpacked into one directory
(`:toolchain`), so the build needs nothing of the farm's image but its C library and `/bin/sh`. The build puts
`fragment.config` over Firecracker's config, runs `make olddefconfig` and `make vmlinux`, and fails
when the resolved config does not set an option of the fragment to its value. `:vmlinux[config]`
is the built `.config`.

The fragment holds cgroup v2 with the memory, cpu and pids controllers, `CONFIG_OVERLAY_FS`,
`CONFIG_FUSE_FS`, `CONFIG_USER_NS`, `CONFIG_VSOCKETS` and `CONFIG_VIRTIO_VSOCKETS`, and
`CONFIG_EXT4_FS`, which Firecracker's config already sets. It also holds what that config does not
set: a built-in command line, `quiet`, and the nf_tables options of an `inet` table, `fib`, `reject`
and `masquerade`, so that a js-agent running in the guest can load the firewall of its egress
allow-list (`crates/js-agent/src/egress/ruleset.rs`).

The kernel has what that firewall needs; the root file system does not have the `nft` program that
loads it. Neither the base nor the packages of `debs.bzl` hold one, so a test that runs an agent with
egress in the guest puts `nft` onto it, as the tests of `crates/js-blackbox/BUCK` put `newuidmap`
and `mkfs.xfs`.

## The root file system

`mkfs.ext4 -d` makes the image from a directory, with no root, no mount and no loop device. A
build without root cannot give that directory's files their owners, device nodes or extended
attributes, so `js-vm-image` writes them into the image with `debugfs` afterwards, from the base
archive and the packages. The file system has no journal: it is only ever mounted read-only.
`resize2fs -M` then shrinks it to the smallest size that holds it (the
root is read-only, and its writes go to the overlay), and `e2fsck -fn` checks the result. The
packages are unpacked over the base without dpkg: their files are in the image, and dpkg's database does not list them.

What the image adds over the base:

- `/usr/local/bin/kbf-guest` and `/etc/systemd/system/kbf-guest.service`, enabled. The unit starts
  `kbf-guest serve --root-guest --vsock-port 5002` with the seed, inputs and outputs disks
  (`/dev/vdc`, `/dev/vdd`, `/dev/vde`, named by their places among the drives the host lists in
  `vm.json`, `js_guest::mounts::DRIVES`; Firecracker shows the guest no drive id, so
  `/dev/disk/by-id` names none of them): the agent reads its token from
  the seed disk, mounts the inputs disk read-only at `/inputs`, formats the outputs disk and mounts
  it at `/outputs`, dials the host over vsock and, when it gets the one command of the boot, makes
  the job's mounts from `/inputs/mounts.json` and the directory `/work` that `--workdir /work`
  names, runs the command there and, once it has reported the run, unmounts the mounts and
  `/outputs` and reboots (design sections 2.4 and 9.4). `--root-guest` is what lets the agent run
  as root; `kbf-guest` refuses root without it. The test checks that the unit passes that flag;
  `--workdir` is not checked by it.
- `/usr/sbin/js-vm-overlay-init`, the program the kernel runs first when the VMM passes
  `init=/usr/sbin/js-vm-overlay-init -- --overlay <device>`: it mounts the writable layer, puts an
  overlay of it over the read-only root, moves the root there and runs `/sbin/init`
  (`crates/js-vm-image/src/overlay.rs`). `/overlay` and `/rom` are its mount points.
- `/inputs` and `/outputs`, the mount points of the run's disks. `/work`, the command's working
  directory, is made by the agent when no mount of the job gives it, on the overlay root.
- A quiet console: the kernel's `quiet`, systemd's `ShowStatus=no`, and no getty on the console.
- No cloud-init, snapd or wait for a network: the guest has no network device. snapd's units are
  masked and its programs (`/usr/lib/snapd`) left out.

What the image leaves out of the base, which a VM with only virtio devices, booted from `vmlinux`
with no initrd, never uses: `/boot/microcode.cpio`, `/usr/lib/firmware` and `/usr/lib/snapd`.

## The test

`:test` checks the built image and writes a marker when it passed:

- every option of `fragment.config` is set to its value in `:vmlinux[config]`;
- every nftables expression of js-agent's egress ruleset has the option that registers it set to `y`
  there. The ruleset is `crates/js-agent/src/egress/ruleset.nft`, which a test of js-agent holds to
  the text the agent renders. The test reads the options from it (`crates/js-vm-image/src/nft.rs`)
  and refuses an expression it has no option for, so a ruleset that gains one fails here first;
- `manifest.json` names `vmlinux` and `rootfs.ext4`, and nothing else, by the SHA-256 and size of
  the files beside it, and is written in its one canonical form;
- the reference is the image's name and the SHA-256 of `manifest.json`;
- the unit in `rootfs.ext4`, read with `debugfs`, passes `--root-guest` on its `ExecStart=` line.

No VM is started.
