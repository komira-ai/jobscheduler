# =============================================================================
# secret.mojo: the kit's secret files: `KEY=VALUE` lines in 0600 files of root's under `MDM_ETC` (`install` makes the API
# keys and the SCEP challenge; the operator makes `dns.env`). A value read from one is a `Secret`, which is never printed.
#
# The port of crates/js-mdm/src/secret.rs.
# =============================================================================

from js_host_step import Host
from js_mdm_core import is_control, lines_of

from ._host import read_of, stat_of
from ._text import is_blank, lossy
from .error import MdmError


struct Secret(Copyable, Movable, Writable):
    """A value from a secret file. Writing it as text hides it (`Secret(..)`); `expose` is the one way to the value."""

    var _value: String

    def __init__(out self, value: String):
        """A secret of `value`."""
        self._value = value

    def expose(self) -> String:
        """The value, for the one place it goes."""
        return self._value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Secret(..)`."""
        writer.write("Secret(..)")


def secret_check_mode(path: String, mode: Int, uid: Int) raises MdmError:
    """Refuse a secret file that is not mode 0600 or not root's."""
    if mode != 0o600 or uid != 0:
        raise MdmError.secret_mode(path, mode, uid)


def secret_has_value(bytes: List[UInt8], key: String) -> Bool:
    """A `KEY=<value>` line with a value is in `bytes`."""
    var prefix = key + "="
    var all = lines_of(lossy(bytes))
    for i in range(len(all)):
        if all[i].startswith(prefix) and all[i].byte_length() > prefix.byte_length():
            return True
    return False


def secret_holds_other_lines(bytes: List[UInt8], key: String) -> Bool:
    """Whether `bytes` holds a line other than `KEY=` lines of `key` and blank ones."""
    var prefix = key + "="
    var all = lines_of(lossy(bytes))
    for i in range(len(all)):
        if not is_blank(all[i]) and not all[i].startswith(prefix):
            return True
    return False


def secret_read[H: Host & Deinitable](host: H, path: String, key: String) raises MdmError -> Secret:
    """The value of `key` in the secret file at `path`: refused unless the file is a 0600 file of root's holding a
    `key=` line with a value without control characters."""
    var meta = stat_of(host, path)
    if not meta:
        raise MdmError.no_secret(path, key)
    secret_check_mode(path, meta.value().mode, meta.value().uid)
    var bytes = read_of(host, path)
    if not bytes:
        raise MdmError.no_secret(path, key)
    var prefix = key + "="
    var all = lines_of(lossy(bytes.value()))
    for i in range(len(all)):
        if all[i].startswith(prefix):
            var value = String(all[i][byte = prefix.byte_length() : all[i].byte_length()])
            if value.byte_length() == 0:
                break
            for c in value.codepoints():
                if is_control(Int(c.to_u32())):
                    raise MdmError.secret_value(path, key)
            return Secret(value)
    raise MdmError.no_secret(path, key)
