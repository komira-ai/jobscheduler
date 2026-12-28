# =============================================================================
# vm_fields.mojo: a VM job's own part (`JobSpec.vm`): tag 83 of a job row, a
# list of two items, the guest image (`<name>@sha256:<hex>`, text) and the
# guest paths copied out after the VM stops (a list of texts).
#
# Port of crates/js-jobs/src/codec/vm_fields.rs.
#
# Additive (B8). The tag is written only for a VM job, so the row of every
# other job is the bytes a build before the tag wrote, and a row without it
# reads as a job that runs in the host's own runtime. A build before the tag
# keeps it as a field it does not know and writes it back unchanged.
#
# Differences from the Rust code:
# - The tag is a module-level `comptime` (`VM`), not an item of an inner
#   module.
# - `Fields.opt` with a closure is `take_raw` followed by the reader.
# =============================================================================

from js_types import VmImage

from ..record import VmJob
from .core import (
    Fields,
    Writer,
    items_of,
    list_value,
    text_bytes,
    text_of,
    texts_of,
    texts_value,
)
from .error import DecodeError

# The job's VM: its guest image and its outputs (a list of two items).
comptime VM: UInt16 = 83


def put_spec(mut row: Writer, vm: Optional[VmJob]):
    """Puts `vm` in a job row; nothing for a job that runs in the host's own
    runtime."""
    if not vm:
        return
    var items = List[List[UInt8]]()
    items.append(text_bytes(vm.value().image.as_str()))
    items.append(texts_value(vm.value().outputs))
    row.put(VM, list_value(items))


def take_spec(mut fields: Fields) raises DecodeError -> Optional[VmJob]:
    """The VM of a job row: none when the row lacks the field."""
    var raw = fields.take_raw(VM)
    if not raw:
        return None
    return Optional[VmJob](_vm_of(VM, raw.value()))


def _image_of(tag: UInt16, text: String) raises DecodeError -> VmImage:
    """The guest image `text` names; a text that is no image reference is
    `BadValue`."""
    try:
        return VmImage.parse(text)
    except:
        raise DecodeError.bad_value(tag)


def _vm_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> VmJob:
    """The VM a job row's field holds."""
    var items = items_of(tag, value)
    if len(items) != 2:
        raise DecodeError.bad_value(tag)
    var image_text = text_of(tag, items[0])
    var image = _image_of(tag, image_text)
    var outputs = texts_of(tag, items[1])
    return VmJob(image=image^, outputs=outputs^)
