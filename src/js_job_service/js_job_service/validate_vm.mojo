# =============================================================================
# js_job_service/validate_vm.mojo -- the checks of a job that runs in a VM
# =============================================================================
#
# The port of `vm`, `vm_mounts`, `MAX_VM_READ_ONLY_MOUNTS` and
# `VM_GUEST_PLACES` of crates/js-lease-server/src/job_api/validate.rs
# (`spec.runtime`, `spec.vm`; docs/design/vm-leases-linux.md, section 9).
#
# The VM a job runs in: none for a job of the host's own runtime, else its
# image and the guest paths to copy out. A VM job names a command, and no
# `spec.image`, no layers, no GPU, no accelerator, not the whole host and not
# `isolation` `host`: a VM gives none of them. The mounts of a VM job are
# checked entry by entry in order, each its target and then its mode: a
# target at or below the guest's own mount points (`/inputs`, `/outputs`) is
# refused naming `spec.mounts[i].target`; a `COPY_ON_WRITE` mount, and a
# `READ_WRITE` mount after the first, naming `spec.mounts[i].mode`; the
# `READ_ONLY` mount after the 8th naming `spec.mounts`.
#
# Differences from the Rust code: the `Fault` is raised, and the message
# structs' unset `needs` and `constraints` read as the defaults of
# `validate_host`.
# =============================================================================

from js_jobs import VmJob
from js_proto.job import Isolation as IsolationMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import Runtime as RuntimeMsg
from js_types import MAX_VM_OUTPUTS, VmImage
from js_types.path import absolute, distinct
from js_wire import JobMount, Layer, MountMode

from js_job_service.validate_fault import Fault
from js_job_service.validate_host import default_constraints, default_needs

comptime MAX_VM_READ_ONLY_MOUNTS: Int = 8
"""The most `READ_ONLY` mounts a VM job may name: each is an inputs disk of
its own (`docs/design/vm-leases-linux.md`, section 9.2)."""


def vm(
    spec: JobSpecMsg, layers: List[Layer], mounts: List[JobMount]
) raises Fault -> Optional[VmJob]:
    """The VM a job runs in: none for a job of the host's own runtime, else
    its image and the guest paths to copy out. Raises the `Fault` of the first
    rule a VM job breaks; the rules of its mounts come last."""
    var wants_vm: Bool
    if (
        spec.runtime.value == RuntimeMsg.RUNTIME_UNSPECIFIED
        or spec.runtime.value == RuntimeMsg.RUNTIME_CONTAINER
    ):
        wants_vm = False
    elif spec.runtime.value == RuntimeMsg.RUNTIME_VM:
        wants_vm = True
    else:
        raise Fault.field("spec.runtime")
    if not (wants_vm and Bool(spec.vm)):
        if Bool(spec.vm) or wants_vm:
            raise Fault.field("spec.vm")
        return None
    var given = spec.vm.value().copy()
    var image: VmImage
    try:
        image = VmImage.parse(given.image)
    except:
        raise Fault.field("spec.vm.image")
    var needs = default_needs()
    if spec.needs:
        needs = spec.needs.value().copy()
    var constraints = default_constraints()
    if spec.constraints:
        constraints = spec.constraints.value().copy()
    if not _outputs_ok(given.outputs):
        raise Fault.field("spec.vm.outputs")
    if spec.command.byte_length() == 0:
        raise Fault.field("spec.command")
    if spec.image.byte_length() > 0:
        raise Fault.field("spec.image")
    if len(layers) > 0:
        raise Fault.field("spec.layers")
    if needs.gpus > 0:
        raise Fault.field("spec.needs.gpus")
    if constraints.accelerator:
        raise Fault.field("spec.constraints.accelerator")
    if needs.whole_host:
        raise Fault.field("spec.needs.wholeHost")
    if constraints.isolation.value == IsolationMsg.ISOLATION_HOST:
        raise Fault.field("spec.constraints.isolation")
    vm_mounts(mounts)
    return VmJob(image=image^, outputs=given.outputs.copy())


def vm_mounts(mounts: List[JobMount]) raises Fault:
    """The mounts of a VM job, checked entry by entry in order, each its
    target and then its mode. Raises the `Fault` of the first that breaks a
    rule."""
    var read_only = 0
    var read_write = 0
    for at in range(len(mounts)):
        if _guest_place(mounts[at].target):
            raise Fault.entry("mounts", at, "target")
        if mounts[at].mode == MountMode.ReadOnly:
            read_only += 1
        elif mounts[at].mode == MountMode.ReadWrite:
            read_write += 1
        else:
            raise Fault.entry("mounts", at, "mode")
        if read_write > 1:
            raise Fault.entry("mounts", at, "mode")
        if read_only > MAX_VM_READ_ONLY_MOUNTS:
            raise Fault.field("spec.mounts")


def _guest_place(target: String) -> Bool:
    """Whether `target` is at or below one of the guest's own mount points,
    the inputs disk and the outputs disk (`docs/design/vm-leases-linux.md`,
    section 9.2): the place itself, or the place and a `/` and more."""
    var places: List[String] = ["/inputs", "/outputs"]
    for place in places:
        if target.startswith(place):
            var rest = target.as_bytes()[place.byte_length() :]
            if len(rest) == 0 or rest[0] == UInt8(ord("/")):
                return True
    return False


def _outputs_ok(outputs: List[String]) -> Bool:
    """Whether `outputs` are at most `MAX_VM_OUTPUTS` absolute paths in normal
    form, no two equal."""
    if len(outputs) > MAX_VM_OUTPUTS:
        return False
    try:
        for output in outputs:
            absolute(output)
        distinct(outputs)
    except:
        return False
    return True
