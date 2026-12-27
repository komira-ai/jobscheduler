# =============================================================================
# apply.mojo: what applying a profile inside a process takes: the text and the parameters as strings without a NUL.
#
# The port of crates/js-mac-pool/src/seatbelt/apply.rs. The Darwin call that applies the profile (`sandbox_init_with_
# parameters`) is not here: it is the caller's, through the macOS system-call package.
#
# What differs from the Rust crate: Rust holds the strings as `CString`s; here they are `String`s, which `SandboxInit`
# checks for a NUL byte when it is made. `params()` answers the names and values flat, each name then its value.
# =============================================================================

from .param import Param

comptime _TEXT_NUL: UInt8 = 0
comptime _PARAM_NUL: UInt8 = 1


struct InitError(Copyable, Equatable, Movable, Writable):
    """Why a profile cannot be applied in the run's own process. It writes the message of the Rust crate's
    `InitError`."""

    var _kind: UInt8
    var _name: String

    def __init__(out self, *, _kind: UInt8, _name: String = String()):
        self._kind = _kind
        self._name = _name

    @staticmethod
    def text_nul() -> Self:
        """The profile text holds a NUL byte."""
        return Self(_kind=_TEXT_NUL)

    @staticmethod
    def param_nul(name: String) -> Self:
        """The name or the value of the parameter `name` holds a NUL byte (a NUL in `name` is written `\\0`)."""
        return Self(_kind=_PARAM_NUL, _name=name)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _TEXT_NUL:
            writer.write("the profile text holds a NUL byte")
        else:
            writer.write("the profile parameter ", self._name, " holds a NUL byte")


def _has_nul(text: String) -> Bool:
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 0:
            return True
    return False


def _escaped(name: String) -> String:
    var out = String()
    var bytes = name.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 0:
            out += "\\0"
        else:
            out += chr(Int(bytes[i]))
    return out^


struct SandboxInit(Copyable, Equatable, Movable):
    """The strings `sandbox_init_with_parameters` takes, each checked for a NUL byte: the profile text, and the
    parameters flat (each name, then its value)."""

    var _text: String
    var _params: List[String]

    def __init__(out self, *, _text: String, _params: List[String]):
        self._text = _text
        self._params = _params.copy()

    @staticmethod
    def new(text: String, params: List[Param]) raises InitError -> Self:
        """The strings of `text` and `params`; raises `text_nul` or `param_nul` for a NUL byte."""
        if _has_nul(text):
            raise InitError.text_nul()
        var flat = List[String]()
        for i in range(len(params)):
            if _has_nul(params[i].name) or _has_nul(params[i].value):
                raise InitError.param_nul(_escaped(params[i].name))
            flat.append(params[i].name)
            flat.append(params[i].value)
        return Self(_text=text, _params=flat)

    def text(self) -> String:
        """The profile text."""
        return self._text

    def params(self) -> List[String]:
        """The parameters, each name then its value."""
        return self._params.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text and self._params == other._params

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
