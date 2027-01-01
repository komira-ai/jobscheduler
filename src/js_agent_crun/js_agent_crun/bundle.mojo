# =============================================================================
# bundle.mojo: the bundle of a contained lease: `config.json` and the `hosts`,
# `hostname` and `resolv.conf` files it binds.
#
# The port of `Oci::create_loopback` with `write_bundle` and `write_config`
# (`crates/js-contain/src/oci/lease.rs`), for a container that has no network
# but its loopback: the `resolv.conf` is the one of a namespace with loopback
# only, and the init waits for no route.
#
# Differences from the Rust:
# - Only the contained container is written: a host container, and a wired
#   one (the operator's resolvers and the route wait), are the steps that bring
#   host jobs and egress.
# - The files are written with Mojo's `open` and their mode set with
#   `fchmodat` afterwards (`0644`, the directory `0755`), as the Rust does.
# - A failure is a `BundleError` with `<path>: <reason>`; a config that cannot
#   be built keeps the text of its `SpecError`.
# =============================================================================

from std.os import makedirs

from libc.at_calls import at_cwd, fchmodat

from js_contain import (
    ContainerSpec,
    DaemonIds,
    HOSTNAME,
    Placement,
    action_config,
    limits_for,
    write_config,
)

comptime HOSTS: StaticString = "127.0.0.1 localhost\n::1 localhost\n"
"""The `hosts` file of every job's container."""
comptime RESOLV_CONF: StaticString = "nameserver 127.0.0.1\noptions timeout:1 attempts:1\n"
"""The `resolv.conf` of a container that has the loopback only: the one
nameserver such a namespace has, which nothing listens on, so a name that is
not in `hosts` fails at once."""


struct BundleError(Copyable, Movable, Writable):
    """Why a bundle was not written."""

    var message: String
    """The text."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _open_dir(path: String) raises BundleError:
    """Makes `path` (and its parents) if it is not there and sets it `0755`."""
    try:
        makedirs(path, exist_ok=True)
        fchmodat(at_cwd(), path, 0o755)
    except e:
        raise BundleError(path + ": " + String(e))


def _write_open(path: String, text: String) raises BundleError:
    """Writes `text` to `path`, readable by others."""
    try:
        with open(path, "w") as f:
            f.write(text)
        fchmodat(at_cwd(), path, 0o644)
    except e:
        raise BundleError(path + ": " + String(e))


def write_loopback_bundle(
    spec: ContainerSpec,
    rootfs: String,
    ids: DaemonIds,
    arch: String,
    init: String,
    init_dest: String,
    nproc_hard: Optional[UInt64],
    nofile_hard: Optional[UInt64],
) raises BundleError:
    """Writes the bundle of the contained container `spec` in
    `<spec.dir>/bundle` and the files it binds in `<spec.dir>/etc`, over the
    unpacked image `rootfs`: the process and open-file limits cut to the
    daemon's own hard limits.

    Raises:
        `BundleError`: a directory or a file cannot be written, or the config
        cannot be built (the text is the `SpecError`'s).
    """
    _open_dir(spec.dir)
    var etc = spec.dir + "/etc"
    _open_dir(etc)
    _write_open(etc + "/hosts", String(HOSTS))
    _write_open(etc + "/hostname", String(HOSTNAME) + "\n")
    _write_open(etc + "/resolv.conf", String(RESOLV_CONF))
    var job = spec.copy()
    job.limits = limits_for(spec.limits, nproc_hard, nofile_hard)
    var placement = Placement(rootfs.copy(), spec.cgroup_parent.copy(), ids.copy(), arch.copy(), init.copy(), init_dest.copy(), 0)
    try:
        write_config(spec.dir + "/bundle", action_config(job, placement))
    except e:
        raise BundleError(String(e))
