# =============================================================================
# testing.mojo: the fixtures the tests of this package share.
#
# Not part of the package's API: the places of the Rust crate's `tests/common/mod.rs`. Every file is read from the
# `golden/` directory of the test's working directory, where BUCK stages the files of crates/js-mdm-core
# (`test_data` of the test).
# =============================================================================

from std.pathlib import Path

from ._text import find_byte, lines_of, slice_of
from .acme import Acme
from .config import MdmConfig


def golden(name: String) raises -> String:
    """The text of the staged file `golden/<name>`."""
    return Path("golden/" + name).read_text()


def kbf(path: String) raises -> String:
    """The text of the staged file `golden/kbf/<path>`, a file of the earlier installer's fixtures."""
    return golden("kbf/" + path)


def example() raises -> String:
    """The documented example settings, every key set."""
    return golden("config.example")


def config() raises -> MdmConfig:
    """The example, parsed."""
    try:
        return MdmConfig.parse(example())
    except e:
        raise Error("the example is valid: " + String(e))


def acme() raises -> Acme:
    """The example's ACME settings."""
    try:
        return Acme.parse(example())
    except e:
        raise Error("the example is valid: " + String(e))


def _key_of(line: String) -> String:
    """The part of `line` before its first `=`, or the empty text when it has none."""
    var eq = find_byte(line, 61)
    if eq < 0:
        return String()
    return slice_of(line, 0, eq)


def example_keys() raises -> List[String]:
    """The keys the example sets, in file order."""
    var out = List[String]()
    var all = lines_of(example())
    for i in range(len(all)):
        if all[i].startswith("#") or all[i].byte_length() == 0:
            continue
        var eq = find_byte(all[i], 61)
        if eq >= 0:
            out.append(slice_of(all[i], 0, eq))
    return out^


def with_(key: String, value: String) raises -> String:
    """The example with the line of `key` replaced by `KEY=value`."""
    var out = String()
    var seen = False
    var all = lines_of(example())
    for i in range(len(all)):
        if find_byte(all[i], 61) >= 0 and _key_of(all[i]) == key:
            seen = True
            out += key + "=" + value + "\n"
        else:
            out += all[i] + "\n"
    if not seen:
        raise Error("the example sets " + key)
    return out^


def without(key: String) raises -> String:
    """The example without the line of `key`."""
    var out = String()
    var removed = False
    var all = lines_of(example())
    for i in range(len(all)):
        if find_byte(all[i], 61) >= 0 and _key_of(all[i]) == key:
            removed = True
        else:
            out += all[i] + "\n"
    if not removed:
        raise Error("the example sets " + key)
    return out^


def required_keys() -> List[String]:
    """The keys that have no default: what a site must set."""
    return [
        "MDM_DNS_NAME",
        "MDM_BIND",
        "MDM_LAN_CIDR",
        "MDM_USER",
        "MDM_STATE",
        "MDM_ETC",
        "MDM_BIN",
        "MDM_NANOHUB_PORT",
        "MDM_SCEP_PORT",
        "MDM_DEP_PORT",
        "MDM_MEMORY_MAX",
        "MDM_CPU_QUOTA",
        "MDM_TASKS_MAX",
        "MDM_DEP_NAME",
        "MDM_ORG",
        "MDM_PROFILE_ID",
    ]


def minimal() raises -> String:
    """The example with only the keys that have no default: what a site must set."""
    var required = required_keys()
    var out = String()
    var all = lines_of(example())
    for i in range(len(all)):
        if find_byte(all[i], 61) < 0:
            continue
        var key = _key_of(all[i])
        for j in range(len(required)):
            if required[j] == key:
                out += all[i] + "\n"
    return out^
