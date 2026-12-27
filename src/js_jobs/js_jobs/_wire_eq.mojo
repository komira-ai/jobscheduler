# =============================================================================
# _wire_eq.mojo: equality of the js_wire values that have no `__eq__`: the
# job start (`JobStartSpec`), a layer, a mount source, a job mount and a host
# port, and lists of them. Internal to the package (its name starts with an
# underscore); the root re-exports nothing of it.
#
# There is no Rust file this ports: Rust derives `PartialEq` on these types.
#
# Differences from the Rust code: a `JobStartSpec` is equal to another when
# their `encode()` texts are the same bytes. The text writes every field the
# start holds in a fixed order, so two starts with the same text hold the same
# values.
# =============================================================================

from js_wire import HostPort, JobMount, JobStartSpec, Layer, MountSource

from ._eq import _opt_eq


def job_start_spec_eq(a: JobStartSpec, b: JobStartSpec) -> Bool:
    """Whether both starts encode to the same text."""
    return a.encode() == b.encode()


def layer_eq(a: Layer, b: Layer) -> Bool:
    """Whether both layers have the same kind and fields."""
    return (
        a.kind == b.kind
        and a.path == b.path
        and a.image == b.image
        and a.provider == b.provider
        and a.reference == b.reference
    )


def mount_source_eq(a: MountSource, b: MountSource) -> Bool:
    """Whether both mount sources have the same kind and fields."""
    return (
        a.kind == b.kind
        and a.path == b.path
        and a.provider == b.provider
        and a.reference == b.reference
    )


def job_mount_eq(a: JobMount, b: JobMount) -> Bool:
    """Whether both mounts have the same source, target, mode, sub path,
    no-exec flag and propagation."""
    return (
        mount_source_eq(a.source, b.source)
        and a.target == b.target
        and a.mode == b.mode
        and _opt_eq(a.sub_path, b.sub_path)
        and a.no_exec == b.no_exec
        and a.propagation == b.propagation
    )


def host_port_eq(a: HostPort, b: HostPort) -> Bool:
    """Whether both host ports have the same host port, container port and
    protocol."""
    return (
        a.host_port == b.host_port
        and _opt_eq(a.container_port, b.container_port)
        and a.protocol == b.protocol
    )


def layers_eq(a: List[Layer], b: List[Layer]) -> Bool:
    """Whether both lists hold equal layers in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not layer_eq(a[i], b[i]):
            return False
    return True


def job_mounts_eq(a: List[JobMount], b: List[JobMount]) -> Bool:
    """Whether both lists hold equal mounts in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not job_mount_eq(a[i], b[i]):
            return False
    return True


def host_ports_eq(a: List[HostPort], b: List[HostPort]) -> Bool:
    """Whether both lists hold equal host ports in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not host_port_eq(a[i], b[i]):
            return False
    return True
