# =============================================================================
# real_run.mojo: a program run with no shell, no environment and no standard
# input, and what it printed read as text.
#
# komira's `supervisor.ChildSpec` has no empty environment (an empty list means
# "inherit"), so the program is started through `/usr/bin/env -i`, which clears
# it. A program that is not there, is not a file or is not executable is found
# first, because `env` would report it as an exit status (126, 127); a program
# path with an `=` in it is refused, because `env` would read it as an
# assignment. `run_with_timeout` is given a limit of a
# year and an output cap that no program reaches: the Rust host waits for the
# program however long it takes and keeps all of its output.
#
# What a program printed is decoded as Rust's `String::from_utf8_lossy` does:
# each maximal run of bytes that is not valid UTF-8 becomes one U+FFFD.
# =============================================================================

from std.os import stat
from std.os.path import exists, isfile

from supervisor import ChildSpec, run_with_timeout

from .host import Cmd, HostError, RunOutput

# A year, in milliseconds.
comptime _LIMIT_MS: Int = 365 * 24 * 3600 * 1000
# More output than a program of this layer prints.
comptime _CAP: Int = 1 << 40


def _in(b: UInt8, low: Int, high: Int) -> Bool:
    """Whether `b` is from `low` to `high`."""
    return Int(b) >= low and Int(b) <= high


def _replace(mut out: List[UInt8]):
    """Appends U+FFFD, the replacement character, as UTF-8."""
    out.append(0xEF)
    out.append(0xBF)
    out.append(0xBD)


def lossy_utf8(bytes: Span[UInt8, _]) -> String:
    """`bytes` as text, each maximal run of bytes that is not valid UTF-8
    replaced by one U+FFFD."""
    var out = List[UInt8]()
    var n = len(bytes)
    var i = 0
    while i < n:
        var b = bytes[i]
        if b < 0x80:
            out.append(b)
            i += 1
            continue
        # How many continuation bytes follow, and the range the first one has.
        var need = 0
        var low = 0x80
        var high = 0xBF
        if _in(b, 0xC2, 0xDF):
            need = 1
        elif b == 0xE0:
            need = 2
            low = 0xA0
        elif b == 0xED:
            need = 2
            high = 0x9F
        elif _in(b, 0xE1, 0xEF):
            need = 2
        elif b == 0xF0:
            need = 3
            low = 0x90
        elif b == 0xF4:
            need = 3
            high = 0x8F
        elif _in(b, 0xF1, 0xF3):
            need = 3
        if need == 0:
            _replace(out)
            i += 1
            continue
        var j = i + 1
        var complete = True
        for k in range(need):
            if j >= n or not _in(bytes[j], low if k == 0 else 0x80, high if k == 0 else 0xBF):
                complete = False
                break
            j += 1
        if complete:
            out.extend(bytes[i:j])
        else:
            _replace(out)
        i = j
    return String(unsafe_from_utf8=Span(out))


def run_program(cmd: Cmd) raises HostError -> RunOutput:
    """Runs `cmd` to its end: no shell, an empty environment, no standard
    input. A program that cannot be started raises `cannot start PROGRAM: why`;
    one that ran and failed is a `RunOutput`, with the code -1 when a signal
    ended it."""
    if not exists(cmd.program):
        raise HostError.other("cannot start " + cmd.program + ": no such file")
    if "=" in cmd.program:
        raise HostError.other("cannot start " + cmd.program + ": the path has an '='")
    var executable = False
    if isfile(cmd.program):
        try:
            executable = (stat(cmd.program).st_mode & 0o111) != 0
        except:
            executable = False
    if not executable:
        raise HostError.other("cannot start " + cmd.program + ": permission denied")
    var spec = ChildSpec("/usr/bin/env")
    spec.with_arg("-i")
    spec.with_arg(cmd.program)
    for a in cmd.arguments:
        spec.with_arg(a)
    try:
        var done = run_with_timeout(spec^, _LIMIT_MS, _CAP)
        var code = Int(done.exit.exit_code)
        if done.exit.signal >= 0:
            code = -1
        return RunOutput(code, lossy_utf8(done.stdout.as_bytes()), lossy_utf8(done.stderr.as_bytes()))
    except e:
        raise HostError.other("cannot start " + cmd.program + ": " + String(e))
