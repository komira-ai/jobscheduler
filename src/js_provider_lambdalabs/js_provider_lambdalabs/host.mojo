# =============================================================================
# host.mojo: what a machine on Lambda's stock image needs before the agent
# starts, as boot steps.
#
# The port of `host.rs` of the Rust crate js-provider-lambdalabs. The steps are
# data: each is one program and its arguments, with no shell line in them, and
# the service's renderer runs them first, before the agent's unit exists. A
# step that fails ends the script, so the agent never starts on a machine
# these steps did not finish: the machine says no hello and the scheduler
# releases it at the boot timeout.
#
# In order:
#
# 1. `nvidia-smi` exits 0: the image carries a working GPU driver.
# 2. The container program exists at `CONTAINER_BIN`.
# 3. A scratch file system of its own is made under `SCRATCH_ROOT`. The machine
#    has one disk, and the agent refuses to start when its state root and its
#    scratch root share a device, so the scratch root is an ext4 image file of
#    the configured size, allocated in full and mounted `nodev,nosuid,noatime`
#    on the loop device. It is not a tmpfs, which would take the memory the GPU
#    jobs need. A line in `/etc/fstab` (`loop,nodev,nosuid,noatime,nofail`)
#    makes the mount come back after a reboot.
#
# Nothing is installed: a missing piece fails its step. If the disk of the offer
# cannot hold the image and the reserve, the steps log why and fail, rather
# than fill the disk.
# =============================================================================

from js_elastic import BootStep, CONTAINER_BIN, SCRATCH_ROOT

comptime SCRATCH_IMAGE: StaticString = "/var/lib/js-agent/scratch.img"
"""Where the scratch file system's image file lives, on the machine's own
disk."""

comptime DISK_RESERVE_GIB: UInt32 = 50
"""The GiB of the disk that must stay free beyond the scratch image, for the
system, the container images and the agent's state."""

# The options of the scratch mount in `/etc/fstab`: those of the mount step, and
# `nofail` so that a machine whose image is gone still boots.
comptime _FSTAB_OPTIONS: StaticString = "loop,nodev,nosuid,noatime,nofail"


def _run(argv: List[String]) -> BootStep:
    return BootStep.Run(argv.copy())


def steps(scratch_gib: UInt32, disk_bytes: UInt64) -> List[BootStep]:
    """The steps for a machine with `disk_bytes` of disk and a scratch file
    system of `scratch_gib` GiB."""
    var needed = UInt64(scratch_gib) + UInt64(DISK_RESERVE_GIB)
    var disk_gib = disk_bytes >> 30
    var out = List[BootStep]()
    if disk_gib < needed:
        var why = String(
            "the disk is ",
            disk_gib,
            " GiB; the scratch image needs ",
            scratch_gib,
            " GiB and ",
            DISK_RESERVE_GIB,
            " GiB must stay free",
        )
        out.append(_run(["logger", "-p", "user.err", "-t", "js-bootstrap", why]))
        out.append(_run(["false"]))
        return out^
    var size = String(scratch_gib, "G")
    var image = String(SCRATCH_IMAGE)
    var root = String(SCRATCH_ROOT)
    var fstab = String("$a ", image, " ", root, " ext4 ", _FSTAB_OPTIONS, " 0 0")
    out.append(_run(["nvidia-smi"]))
    out.append(_run(["test", "-x", String(CONTAINER_BIN)]))
    out.append(_run(["install", "-d", "-m", "0700", "--", root]))
    out.append(_run(["fallocate", "-l", size, "--", image]))
    out.append(_run(["chmod", "0600", "--", image]))
    out.append(_run(["mkfs.ext4", "-q", "-F", "-m", "0", "-L", "js-scratch", image]))
    # A line in /etc/fstab, so that the mount comes back after a reboot (the unit
    # of the agent requires it); `nofail` lets the machine boot without it. GNU
    # sed appends the line, and a final line without a newline gets one first.
    out.append(_run(["sed", "-i", "-e", fstab, "/etc/fstab"]))
    out.append(_run(["mount", "-o", "loop,nodev,nosuid,noatime", image, root]))
    out.append(_run(["chmod", "0700", "--", root]))
    return out^
