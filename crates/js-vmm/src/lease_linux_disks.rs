//! The files of one Linux VM: where they are, how the per-run disks are made, the
//! configuration Firecracker starts from (`vm.json`) and the jailer's command line. The
//! store layout is described in [`crate::lease_linux`].

use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use js_guest::mounts::{DRIVES, drive_id};
use js_vm_lease::{VmMount, VmMountMode, VmName, VmSize};
use serde_json::{Value, json};

use crate::lease_linux_host::VmUser;
use crate::lease_system::EXEC_PORT;

/// The size of the writable layer of a VM's root: sparse, so only what the guest writes
/// takes space.
pub const OVERLAY_BYTES: u64 = 4 << 30;

/// The size of the outputs disk: sparse, and formatted by the guest.
pub const OUTPUTS_BYTES: u64 = 1 << 30;

/// The size of the inputs image: sparse. `mkfs.ext4 -d` fails when the inputs do not fit.
/// It holds the mount table of the job when the job has mounts, and nothing else of them.
pub const INPUTS_BYTES: u64 = 256 << 20;

/// The size of the seed disk: one block.
pub const SEED_BYTES: usize = 4096;

/// The guest's CID on the vsock device.
pub const GUEST_CID: u32 = 3;

/// The kernel command line: no token is on it, any guest process reads it.
pub const BOOT_ARGS: &str = "console=ttyS0 reboot=k panic=1 pci=off quiet loglevel=1 root=/dev/vda ro init=/usr/sbin/js-vm-overlay-init -- --overlay /dev/vdb";

/// The kernel's name inside the jail, which is the root of Firecracker's file system.
pub const KERNEL: &str = "vmlinux";
/// The base root disk, shared by every VM and read-only.
pub const ROOTFS: &str = "rootfs.ext4";
/// The writable layer of the root.
pub const OVERLAY: &str = "overlay.ext4";
/// The seed disk holding the token.
pub const SEED: &str = "seed.img";
/// The inputs image.
pub const INPUTS_IMAGE: &str = "inputs.ext4";
/// The outputs disk.
pub const OUTPUTS: &str = "outputs.ext4";

/// The image of the `READ_ONLY` mount `index`, in the run's directory and in the jail.
#[must_use]
pub fn image_name(index: u32) -> String {
    format!("{}.ext4", drive_id(index))
}
/// The configuration file Firecracker starts from.
pub const VM_JSON: &str = "vm.json";
/// The vsock device's Unix socket, as Firecracker is told it.
pub const VSOCK: &str = "v.sock";
/// The file the jailer writes Firecracker's pid in, in the jail's root.
pub const PID_FILE: &str = "firecracker.pid";
/// The directory of a run's inputs, in the run's directory.
pub const INPUTS_DIR: &str = "inputs";
/// The jailer's standard error, in the run's directory.
pub const JAILER_LOG: &str = "jailer.log";
/// Firecracker's standard output, which carries the guest's console (`console=ttyS0`), beside
/// [`JAILER_LOG`] in the run's directory.
pub(crate) const CONSOLE_LOG: &str = "console.log";

/// The paths of one VM in a store.
#[derive(Debug, Clone)]
pub struct Layout {
    store: PathBuf,
    name: String,
}

impl Layout {
    /// The layout of `vm` in `store`.
    #[must_use]
    pub fn new(store: &Path, vm: &VmName) -> Self {
        Self {
            store: store.to_owned(),
            name: vm.as_str().to_owned(),
        }
    }

    /// `<store>/runs`.
    #[must_use]
    pub fn runs(store: &Path) -> PathBuf {
        store.join("runs")
    }

    /// `<store>/jail/firecracker`: where the jailer makes its jails.
    #[must_use]
    pub fn jails(store: &Path) -> PathBuf {
        store.join("jail").join("firecracker")
    }

    /// `<store>/jail`, the jailer's `--chroot-base-dir`.
    #[must_use]
    pub fn chroot_base(&self) -> PathBuf {
        self.store.join("jail")
    }

    /// `<store>/runs/<name>`.
    #[must_use]
    pub fn run(&self) -> PathBuf {
        Self::runs(&self.store).join(&self.name)
    }

    /// A file of the run's directory.
    #[must_use]
    pub fn run_file(&self, name: &str) -> PathBuf {
        self.run().join(name)
    }

    /// `<store>/jail/firecracker/<name>`.
    #[must_use]
    pub fn jail(&self) -> PathBuf {
        Self::jails(&self.store).join(&self.name)
    }

    /// The jail's root, `<store>/jail/firecracker/<name>/root`.
    #[must_use]
    pub fn root(&self) -> PathBuf {
        self.jail().join("root")
    }

    /// A file of the jail's root.
    #[must_use]
    pub fn root_file(&self, name: &str) -> PathBuf {
        self.root().join(name)
    }

    /// `<store>/base`: the guest image directory.
    #[must_use]
    pub fn base_file(&self, name: &str) -> PathBuf {
        self.store.join("base").join(name)
    }

    /// `<store>/bin/<name>`.
    #[must_use]
    pub fn bin(&self, name: &str) -> PathBuf {
        self.store.join("bin").join(name)
    }
}

/// A new sparse file of `len` bytes. An existing file is an error.
///
/// # Errors
///
/// The file exists or cannot be made.
pub fn make_sparse(path: &Path, len: u64) -> io::Result<()> {
    let file = OpenOptions::new().write(true).create_new(true).open(path)?;
    file.set_len(len)
}

/// The seed disk's content: the token as hex, a newline, then zeros up to one block.
#[must_use]
pub fn seed_block(token: &[u8]) -> Vec<u8> {
    let mut block = hex::encode(token).into_bytes();
    block.push(b'\n');
    block.resize(SEED_BYTES, 0);
    block
}

/// Writes the seed disk, readable by its owner only.
///
/// # Errors
///
/// The file exists or cannot be written.
pub fn write_seed(path: &Path, token: &[u8]) -> io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let mut file: File = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(&seed_block(token))
}

/// `vm.json`: what Firecracker starts from. The five drives of [`DRIVES`], in its order, then
/// one read-only drive `inputs-<index>` for each `READ_ONLY` mount of `mounts`, in their
/// order; the machine, the vsock device, and neither a network interface nor a balloon. The
/// guest finds each drive by its place in this list, never by its id, which Firecracker does
/// not show the guest ([`js_guest::mounts`], "How the guest finds a disk").
#[must_use]
pub fn vm_config(size: VmSize, mounts: &[VmMount]) -> Value {
    let drive = |id: &str, file: &str, root: bool, read_only: bool| {
        json!({
            "drive_id": id,
            "path_on_host": file,
            "is_root_device": root,
            "is_read_only": read_only,
        })
    };
    let [rootfs, overlay, seed, inputs, outputs] = DRIVES;
    let mut drives = vec![
        drive(rootfs, ROOTFS, true, true),
        drive(overlay, OVERLAY, false, false),
        drive(seed, SEED, false, true),
        drive(inputs, INPUTS_IMAGE, false, true),
        drive(outputs, OUTPUTS, false, false),
    ];
    for mount in mounts {
        if matches!(mount.mode, VmMountMode::ReadOnly { .. }) {
            let (id, file) = (drive_id(mount.index), image_name(mount.index));
            drives.push(drive(&id, &file, false, true));
        }
    }
    json!({
        "boot-source": {
            "kernel_image_path": KERNEL,
            "boot_args": BOOT_ARGS,
        },
        "drives": drives,
        "machine-config": {
            "vcpu_count": size.cpus,
            "mem_size_mib": size.memory_mib,
        },
        "vsock": {
            "guest_cid": GUEST_CID,
            "uds_path": VSOCK,
        },
    })
}

/// The jailer's command line for `vm`, `argv[0]` being the jailer.
///
/// # Errors
///
/// A path of the store is not UTF-8.
pub fn jailer_argv(layout: &Layout, vm: &VmName, user: VmUser) -> Result<Vec<String>, String> {
    let text = |p: PathBuf| {
        p.into_os_string()
            .into_string()
            .map_err(|p| format!("{p:?} is not UTF-8"))
    };
    Ok([
        text(layout.bin("jailer"))?,
        "--id".to_owned(),
        vm.as_str().to_owned(),
        "--exec-file".to_owned(),
        text(layout.bin("firecracker"))?,
        "--uid".to_owned(),
        user.uid.to_string(),
        "--gid".to_owned(),
        user.gid.to_string(),
        "--chroot-base-dir".to_owned(),
        text(layout.chroot_base())?,
        "--cgroup-version".to_owned(),
        "2".to_owned(),
        "--new-pid-ns".to_owned(),
        "--".to_owned(),
        "--no-api".to_owned(),
        "--config-file".to_owned(),
        VM_JSON.to_owned(),
    ]
    .to_vec())
}

/// The longest `--id` the jailer accepts.
pub const JAILER_ID_MAX: usize = 64;

/// The size of `sun_path` of a Unix socket address, whose path and closing zero must fit.
pub const SUN_PATH_LEN: usize = 108;

/// Whether a VM called `vm` can be started in `store`: the jailer takes `--id` of 1 to
/// [`JAILER_ID_MAX`] bytes of `[A-Za-z0-9-]`, and the path of the vsock socket the helper
/// listens on must be shorter than [`SUN_PATH_LEN`].
///
/// # Errors
///
/// The text names the rule the name or the store breaks.
pub fn check_name(store: &Path, vm: &VmName) -> Result<(), String> {
    let name = vm.as_str();
    let id_ok =
        name.len() <= JAILER_ID_MAX && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-');
    if !id_ok {
        return Err(format!(
            "the jailer takes a name of at most {JAILER_ID_MAX} bytes of A-Z, a-z, 0-9 and '-', \
             not {name:?}"
        ));
    }
    let socket = Layout::new(store, vm).root_file(&format!("{VSOCK}_{EXEC_PORT}"));
    let len = socket.as_os_str().len();
    if len >= SUN_PATH_LEN {
        return Err(format!(
            "the socket path {} is {len} bytes, and a Unix socket path must be shorter than \
             {SUN_PATH_LEN}",
            socket.display()
        ));
    }
    Ok(())
}

/// The pid in the text of a pid file.
#[must_use]
pub fn parse_pid(text: &str) -> Option<u32> {
    text.trim().parse().ok().filter(|pid| *pid > 0)
}
